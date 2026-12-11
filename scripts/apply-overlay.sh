#!/bin/bash
# apply-overlay.sh <target-rootfs> [--dry-run]
#
# 把本包内容铺到目标 rootfs 上，复现「冬瓜自建镜像」的增量部分。
# 目标应当是一份**未改动**的上游 HAOS rootfs（解开的 system 镜像目录）。
#
# 顺序：删除 → 解包 → 权限修正
set -euo pipefail

SRC="${OV_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
DRY=0
DST=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    -*) echo "unknown option: $a" >&2; exit 2 ;;
    *) DST="$a" ;;
  esac
done

[ -n "$DST" ] || { echo "usage: $0 <target-rootfs> [--dry-run]" >&2; exit 2; }
[ -d "$DST" ] || { echo "not a directory: $DST" >&2; exit 2; }
DST=$(cd "$DST" && pwd)

for m in etc usr; do
  [ -d "$DST/$m" ] || { echo "REFUSE: $DST 不像 rootfs（缺 $m/）" >&2; exit 3; }
done
[ -s "$SRC/overlay.paths" ] || { echo "REFUSE: 缺 overlay.paths" >&2; exit 5; }
[ -s "$SRC/overlay.manifest" ] || { echo "REFUSE: 缺 overlay.manifest" >&2; exit 5; }

if [ "$DRY" = 0 ] && [ "$(id -u)" != 0 ]; then
  echo "REFUSE: 需要 root（要写属主、权限位与 setuid）" >&2; exit 4
fi

ndel=0; nskip=0; nadd=0; nfix=0

# ── 1. 删 ──
while IFS= read -r p; do
  case "$p" in ''|\#*) continue ;; esac
  p="/${p#/}"
  if [ -e "$DST$p" ] || [ -L "$DST$p" ]; then
    sz=$(du -sh "$DST$p" 2>/dev/null | cut -f1)
    echo "DEL  $p ($sz)"
    [ "$DRY" = 0 ] && rm -rf -- "$DST$p"
    ndel=$((ndel+1))
  else
    echo "SKIP $p (不存在)"
    nskip=$((nskip+1))
  fi
done < "$SRC/DELETED.txt"

# ── 2. 铺：按显式清单解包，不动既有父目录属性 ──
nadd=$(grep -vc '^#' "$SRC/overlay.manifest" 2>/dev/null || echo 0)
if [ "$DRY" = 1 ]; then
  echo "ADD  rootfs/ → $DST  ($(wc -l < "$SRC/overlay.paths") 条目，按 overlay.paths 解包)"
else
  tar -C "$SRC/rootfs" -cf - --no-recursion --numeric-owner -T "$SRC/overlay.paths" \
    | tar -C "$DST" -xpf - --numeric-owner
  echo "ADD  rootfs/ → $DST  ($(wc -l < "$SRC/overlay.paths") 条目)"
fi

# ── 3. 权限位按 manifest 精确重置（对抗 umask / 默认 ACL 干扰）──
nperm=0
while IFS='|' read -r t md u g sz hx rel; do
  case "$t" in f|d) ;; *) continue ;; esac
  full="$DST/$rel"
  [ -e "$full" ] || continue
  cur=$(stat -c %a -- "$full")
  if [ "$cur" != "$md" ]; then
    [ "$DRY" = 0 ] && chmod "$md" -- "$full"
    nperm=$((nperm+1))
  fi
done < "$SRC/overlay.manifest"
echo "PERM 已归位 $nperm 条（其余原本相符）"

# ── 4. 权限修正（setuid 位）──
while IFS='|' read -r t md u g sz hx rel; do
  [ "$t" = m ] || continue
  full="$DST/$rel"
  if [ ! -e "$full" ]; then
    echo "WARN modefix 目标缺失: $rel"
    continue
  fi
  cur=$(stat -c %a -- "$full")
  if [ "$cur" = "$md" ]; then
    echo "OK   $rel (已是 $md)"
  else
    echo "FIX  $rel  $cur -> $md"
    [ "$DRY" = 0 ] && chmod "$md" -- "$full"
    nfix=$((nfix+1))
  fi
done < "$SRC/overlay.manifest"

echo
echo "deleted=$ndel skipped=$nskip added=$nadd modefix=$nfix"
echo
if [ "$DRY" = 1 ]; then
  echo "dry-run 结束，未写入任何内容。"
else
  echo "已应用。建议接着跑： ./verify.sh $DST --strict-modefix"
fi
