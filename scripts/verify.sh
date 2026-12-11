#!/bin/bash
# verify.sh <target-rootfs> [--strict-modefix] [-q]
#
# 逐条校验目标 rootfs 与 overlay.manifest 是否一致：
#   类型 / 权限位 / 属主 / 大小 / sha256 / 软链目标
# 并确认 DELETED.txt 中的路径确实不存在。
#
# m 条目（setuid 权限修正）默认只报告「待修正」而不判失败，
# 用于对未修正的源目录做自检；加 --strict-modefix 则要求已修正。
#
# 退出码：0 PASS；1 FAIL
set -uo pipefail

SRC="${OV_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
QUIET=0
STRICT=0
DST=""
for a in "$@"; do
  case "$a" in
    -q|--quiet) QUIET=1 ;;
    --strict-modefix) STRICT=1 ;;
    -*) echo "unknown option: $a" >&2; exit 2 ;;
    *) DST="$a" ;;
  esac
done

[ -n "$DST" ] || { echo "usage: $0 <target-rootfs> [--strict-modefix] [-q]" >&2; exit 2; }
[ -d "$DST" ] || { echo "not a directory: $DST" >&2; exit 2; }
DST=$(cd "$DST" && pwd)
[ -s "$SRC/overlay.manifest" ] || { echo "REFUSE: 缺 overlay.manifest" >&2; exit 5; }

ok=0; bad=0; miss=0; pending=0
BADF="/tmp/.ov_bad.$$"
PENDF="/tmp/.ov_pend.$$"
: > "$BADF"; : > "$PENDF"
trap 'rm -f "$BADF" "$PENDF"' EXIT

while IFS='|' read -r t md u g sz hx rel; do
  case "$t" in ''|\#*) continue ;; esac
  full="$DST/$rel"
  fail=""

  case "$t" in
    m)
      if [ ! -e "$full" ] && [ ! -L "$full" ]; then
        miss=$((miss+1)); printf 'm      %s  ← 目标不存在\n' "$rel" >> "$BADF"
        continue
      fi
      cur=$(stat -c %a -- "$full")
      if [ "$cur" = "$md" ]; then
        ok=$((ok+1))
      elif [ "$STRICT" = 1 ]; then
        bad=$((bad+1)); printf 'm      %s  ← mode 期望 %s 实际 %s\n' "$rel" "$md" "$cur" >> "$BADF"
      else
        pending=$((pending+1)); printf '%s (现在 %s，应为 %s)\n' "$rel" "$cur" "$md" >> "$PENDF"
      fi
      continue
      ;;
    l)
      if [ ! -L "$full" ]; then fail="缺失/非链接"
      else
        act=$(readlink -- "$full")
        [ "$act" = "$hx" ] || fail="target 期望 [$hx] 实际 [$act]"
      fi
      ;;
    d)
      [ -d "$full" ] && [ ! -L "$full" ] || fail="缺失/非目录"
      ;;
    f)
      if [ ! -f "$full" ] || [ -L "$full" ]; then
        fail="缺失/非普通文件"
      else
        act_sz=$(stat -c %s -- "$full")
        if [ "$act_sz" != "$sz" ]; then
          fail="size 期望 $sz 实际 $act_sz"
        else
          act_hx=$(sha256sum -- "$full" | cut -d' ' -f1)
          [ "$act_hx" = "$hx" ] || fail="sha256 不符"
        fi
      fi
      ;;
    *)
      fail="未知 type $t"
      ;;
  esac

  if [ -z "$fail" ] && [ "$t" != l ]; then
    read -r am au ag < <(stat -c '%a %u %g' -- "$full" 2>/dev/null)
    if [ "${am:-}" != "$md" ]; then
      fail="mode 期望 $md 实际 ${am:-?}"
    elif [ "${au:-}" != "$u" ]; then
      fail="uid 期望 $u 实际 ${au:-?}"
    elif [ "${ag:-}" != "$g" ]; then
      fail="gid 期望 $g 实际 ${ag:-?}"
    fi
  fi

  if [ -z "$fail" ]; then
    ok=$((ok+1))
  else
    if [ -e "$full" ] || [ -L "$full" ]; then bad=$((bad+1)); else miss=$((miss+1)); fi
    printf '%-6s %s  ← %s\n' "$t" "$rel" "$fail" >> "$BADF"
  fi
done < "$SRC/overlay.manifest"

delok=0; delbad=0
while IFS= read -r p; do
  case "$p" in ''|\#*) continue ;; esac
  p="/${p#/}"
  if [ -e "$DST$p" ] || [ -L "$DST$p" ]; then
    delbad=$((delbad+1))
    printf 'DELETE %s  ← 应不存在但存在\n' "$p" >> "$BADF"
  else
    delok=$((delok+1))
  fi
done < "$SRC/DELETED.txt"

total=$((ok+bad+miss+pending))
[ "$QUIET" = 1 ] || echo "──────── overlay verify ────────"
printf '一致        %d / %d\n' "$ok" "$total"
printf '内容差      %d\n' "$bad"
printf '缺失        %d\n' "$miss"
printf '删除项     正确 %d / 错误 %d\n' "$delok" "$delbad"
[ "$pending" -gt 0 ] && printf '权限待修正  %d%s\n' "$pending" "$([ "$STRICT" = 1 ] && echo ' ← strict 模式计为失败')"
if [ -s "$BADF" ]; then
  echo "──────── 明细 ────────"; cat "$BADF"
fi
if [ -s "$PENDF" ]; then
  echo "──────── 待修正 modefix ────────"; cat "$PENDF"
fi

if [ "$bad" -eq 0 ] && [ "$miss" -eq 0 ] && [ "$delbad" -eq 0 ]; then
  echo "结果：PASS"
  exit 0
fi
echo "结果：FAIL"
exit 1
