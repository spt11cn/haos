#!/bin/bash
# build.sh — 官方 raucb + overlay 增量 → 可 OTA 的 raucb
#
#   sudo bash build.sh <官方.raucb> <overlay数据包.tar.xz|tar.gz> <输出目录> <包版本>
#
# 环境变量：
#   DEV_KEY     签名私钥（默认 <repo>/rauc/dev.key）
#   DEV_CRT     签名证书（默认 <repo>/rauc/dev.crt）
#   CA_CRT      验签根证书（默认 <repo>/rauc/ca.crt）
#   SLOT_LIMIT  system.img 上限字节数（默认 268435456 = 256 MiB）
#   KEEP_WORK   调试用，设为 1 保留临时目录
#
# 产物：<输出目录>/haos_<board>-<包版本>.raucb
set -Eeuo pipefail

SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SELF/.." && pwd)

BASE=${1:?用法: build.sh <官方.raucb> <overlay包> <输出目录> <包版本>}
OVL=${2:?}
OUT=${3:?}
VER=${4:?}

# 版本号必须是纯数字点分（如 18.6）。Supervisor 用 AwesomeVersion 比较
# 「当前 < 最新」，带 -wg.N 这类后缀会有解析风险，所以这里硬性拦下。
printf '%s' "$VER" | grep -qE '^[0-9]+(\.[0-9]+)+$' \
    || { echo "包版本必须形如 18.6，当前是 '$VER'" >&2; exit 1; }

DEV_KEY=${DEV_KEY:-$REPO/rauc/dev.key}
DEV_CRT=${DEV_CRT:-$REPO/rauc/dev.crt}
CA_CRT=${CA_CRT:-$REPO/rauc/ca.crt}
SLOT_LIMIT=${SLOT_LIMIT:-268435456}
KEEP_WORK=${KEEP_WORK:-0}

[ "$(id -u)" -eq 0 ] || { echo "必须 root 运行（要保属主与 setuid）" >&2; exit 1; }
for f in "$BASE" "$OVL" "$DEV_KEY" "$DEV_CRT" "$CA_CRT"; do
    [ -f "$f" ] || { echo "缺文件: $f" >&2; exit 1; }
done

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "错误: $*"; exit 1; }

WORK=$(mktemp -d /tmp/wgbuild.XXXXXX)
cleanup() { [ "$KEEP_WORK" = 1 ] && { log "保留工作目录 $WORK"; return; }; rm -rf "$WORK"; }
trap cleanup EXIT

# ── 1. 解官方 bundle ──
# raucb 本体就是 squashfs。不用 rauc extract：1.13 版强制要求 keyring（官方 CA 我们手上没有），
# --trust-environment 也绕不过。上游包来自官方 GitHub Release，信任边界在下载环节。
log "解 bundle: $(basename "$BASE")"
mkdir -p "$WORK/ext"
unsquashfs -q -f -d "$WORK/ext" "$BASE" >/dev/null 2>&1 || true
[ -f "$WORK/ext/manifest.raucm" ] || die "unsquashfs 解 bundle 失败"
sed -n '1,6p' "$WORK/ext/manifest.raucm" | sed 's/^/    /'

# 镜像文件名从 manifest 读：官方叫 rootfs.img，我们自己打的叫 system.img
getimg() {
    awk -v want="[image.$1]" '
        $0 == want { f = 1; next }
        /^\[/      { f = 0 }
        f && /^filename=/ { sub(/^filename=/, ""); print; exit }
    ' "$WORK/ext/manifest.raucm"
}
ROOTFS_IMG=$(getimg rootfs)
KERNEL_IMG=$(getimg kernel)
[ -n "$ROOTFS_IMG" ] || die "manifest 里找不到 [image.rootfs] filename"
[ -n "$KERNEL_IMG" ] || die "manifest 里找不到 [image.kernel] filename（不切槽，不能用）"
[ -f "$WORK/ext/$ROOTFS_IMG" ] || die "bundle 里没有 $ROOTFS_IMG"
log "镜像: rootfs=$ROOTFS_IMG kernel=$KERNEL_IMG"

# ── 2. 解 erofs ──
log "fsck.erofs 提取 rootfs"
mkdir -p "$WORK/rootfs"
fsck.erofs --extract="$WORK/rootfs" "$WORK/ext/$ROOTFS_IMG" 2>/dev/null \
    || die "fsck.erofs 失败（rootfs 不是 erofs？）"
N_ENT=$(find "$WORK/rootfs" | wc -l)
log "rootfs: $N_ENT 个条目，$(du -sh "$WORK/rootfs" | cut -f1)"
[ -f "$WORK/rootfs/etc/rauc/system.conf" ] || die "解出来的不像 rootfs"

# ── 3. 备份官方 keyring（换基线时不能把官方新证书覆盖掉）──
cp "$WORK/rootfs/etc/rauc/keyring.pem" "$WORK/keyring.official.pem"

# ── 4. 套 overlay ──
log "解开 overlay 增量"
mkdir -p "$WORK/ov"
tar -xf "$OVL" -C "$WORK/ov"
[ -f "$WORK/ov/overlay.manifest" ] || die "overlay 包里没有 overlay.manifest"

log "应用 overlay"
OV_DIR="$WORK/ov" "$SELF/apply-overlay.sh" "$WORK/rootfs" | sed 's/^/    /'

log "校验 overlay"
OV_DIR="$WORK/ov" "$SELF/verify.sh" "$WORK/rootfs" --strict-modefix | sed 's/^/    /'

# ── 5. keyring：官方为底 + 我们的 CA ──
# overlay 版 keyring 一定已含 SPT CA（PEM 是 base64，不能靠 grep 中间文本判断）。
# 只有官方比 overlay 更新（说明上游加了新证书）时，才以官方为底重建并补入我们的 CA。
N_OFF=$(grep -c 'BEGIN CERTIFICATE' "$WORK/keyring.official.pem" || true)
N_OVL=$(grep -c 'BEGIN CERTIFICATE' "$WORK/rootfs/etc/rauc/keyring.pem" || true)
log "keyring: 官方 $N_OFF 张 / overlay 版 $N_OVL 张"
if [ "$N_OVL" -lt "$N_OFF" ]; then
    log "→ 官方 keyring 更新，以官方为底重建"
    cp "$WORK/keyring.official.pem" "$WORK/rootfs/etc/rauc/keyring.pem"
    if openssl crl2pkcs7 -nocrl -certfile "$CA_CRT" >/dev/null 2>&1; then
        log "→ 补入 SPT 自签 CA"
        cat "$CA_CRT" >> "$WORK/rootfs/etc/rauc/keyring.pem"
    fi
else
    log "→ overlay 版已含自签 CA，保留"
fi
N_FIN=$(grep -c 'BEGIN CERTIFICATE' "$WORK/rootfs/etc/rauc/keyring.pem" || true)
log "keyring 最终 $N_FIN 张"
[ "$N_FIN" -ge 1 ] || die "keyring 为空"

# ── 5b. 接管 Supervisor 与版本号 ──
# Supervisor 读版本源的 URL 写死在它自己镜像的 const.py 里，所以 HA 的
# 原生升级卡片只认「我们派生过的那个镜像」。这里让 OS 每次启动都拉自建镜像。
SUP_REGISTRY=${SUP_REGISTRY:-ghcr.io/spt11cn}
LAUNCHER="$WORK/rootfs/usr/sbin/haos-supervisor"
[ -f "$LAUNCHER" ] || die "找不到 $LAUNCHER"
if grep -q "SUPERVISOR_IMAGE=\"ghcr.io/home-assistant/" "$LAUNCHER"; then
    sed -i "s|^SUPERVISOR_IMAGE=\"ghcr.io/home-assistant/\${SUPERVISOR_ARCH}-hassio-supervisor\"$|SUPERVISOR_IMAGE=\"${SUP_REGISTRY}/\${SUPERVISOR_ARCH}-hassio-supervisor\"|" "$LAUNCHER"
    log "Supervisor 镜像 → ${SUP_REGISTRY}/\${SUPERVISOR_ARCH}-hassio-supervisor"
else
    grep -q "SUPERVISOR_IMAGE=\"${SUP_REGISTRY}/" "$LAUNCHER" \
        || die "launcher 里的 SUPERVISOR_IMAGE 格式不认识，拒绝继续"
    log "Supervisor 镜像已是自建源"
fi
grep -m1 '^SUPERVISOR_IMAGE=' "$LAUNCHER" | sed 's/^/    /'

# 启动脚本在镜像缺失时会去官方 stable.json 取 Supervisor 版本号，再去我们的
# registry 拉同名 tag —— 官方一升级 tag 就不存在了，会卡死在这个环节。
# 一并改成指向我们的版本源。
META_URL=${META_URL:-https://spt11cn.github.io/haos-meta/stable.json}
if grep -q 'https://version.home-assistant.io/stable.json' "$LAUNCHER"; then
    sed -i "s|https://version.home-assistant.io/stable.json|${META_URL}|g" "$LAUNCHER"
    log "launcher 版本源 → $META_URL"
fi
grep -qF "$META_URL" "$LAUNCHER" || die "launcher 没能指向我们的版本源"

# 版本号对齐：Supervisor 判断「当前版本」读的不是 VERSION_ID，而是
# os-release 里的 CPE_NAME（cpe:2.3:o:home-assistant:haos:<版本>:...）。
# 只改 VERSION_ID 会让它在 18.5.rc1 上原地不动、永远提示有更新。
OSREL="$WORK/rootfs/etc/os-release"
CUR=$(sed -n 's/^VERSION="\([^"]*\)"$/\1/p' "$OSREL" | head -1)
OSNAME=$(printf '%s' "$CUR" | sed -n 's/^[^ ]* (\(.*\))$/\1/p')
[ -n "$OSNAME" ] || OSNAME="Generic aarch64"
sed -i -E "s|^VERSION=.*|VERSION=\"${VER} (${OSNAME})\"|;
           s|^VERSION_ID=.*|VERSION_ID=${VER}|;
           s|^PRETTY_NAME=.*|PRETTY_NAME=\"Home Assistant OS ${VER}\"|;
           s|^(CPE_NAME=cpe:2\.3:o:home-assistant:haos:)[^:]+:|\1${VER}:|" "$OSREL"
log "os-release → $VER ($OSNAME)"
grep -E '^(VERSION|VERSION_ID|PRETTY_NAME|CPE_NAME)=' "$OSREL" | sed 's/^/    /'
grep -q "^CPE_NAME=cpe:2.3:o:home-assistant:haos:${VER}:" "$OSREL" \
    || die "CPE_NAME 没改成 $VER，Supervisor 会判断错版本"

# ── 5c. 固化原版 Supervisor 面板（重刷 / 恢复出厂后依然自带）──
# Core 2026.11/2026.12 的 hassio allowlist 不含 app/，官方 iframe 面板
# /api/hassio/app/entrypoint.js 被挡成 401；冬瓜 HAOS 是 patch 这两条白名单才好用。
# 我们的等价物是 custom_component `sup_app_patch`，但它必须落在 /config
# (data 分区) 才会被加载，换槽/重刷后可能不在。所以镜像里放一份素材，由
# haos-panel-seed.service 每次启动补进 /config（只补缺失，不覆盖用户改动）。
SEEDDIR="$REPO/panel-seed"
[ -d "$SEEDDIR/usr" ] || die "缺 panel-seed/usr（面板固化素材）"
cp -a "$SEEDDIR/usr/." "$WORK/rootfs/usr/"
chmod 0755 "$WORK/rootfs/usr/libexec/haos-panel-seed.sh"
chmod 0644 "$WORK/rootfs/usr/lib/systemd/system/haos-panel-seed.service"
find "$WORK/rootfs/usr/share/haos-panel" -type d -exec chmod 0755 {} +
find "$WORK/rootfs/usr/share/haos-panel" -type f -exec chmod 0644 {} +
chown 0:0 "$WORK/rootfs/usr/libexec/haos-panel-seed.sh" \
           "$WORK/rootfs/usr/lib/systemd/system/haos-panel-seed.service"
chown -R 0:0 "$WORK/rootfs/usr/share/haos-panel"
SEED_WANTS="$WORK/rootfs/etc/systemd/system/multi-user.target.wants"
mkdir -p "$SEED_WANTS"
ln -sfn /usr/lib/systemd/system/haos-panel-seed.service \
        "$SEED_WANTS/haos-panel-seed.service"
# symlink 是绝对路径（/usr/lib/systemd/system/...），在 $WORK/rootfs 里看是断链，
# 所以这里必须用 -e OR -L 判断 —— 设备上真根挂起来后目标才存在。
for f in usr/share/haos-panel/configuration.yaml \
         usr/share/haos-panel/www/supervisor-entry.js \
         usr/share/haos-panel/custom_components/sup_app_patch/__init__.py \
         usr/share/haos-panel/custom_components/sup_app_patch/manifest.json \
         usr/libexec/haos-panel-seed.sh \
         usr/lib/systemd/system/haos-panel-seed.service \
         etc/systemd/system/multi-user.target.wants/haos-panel-seed.service; do
    if [ ! -e "$WORK/rootfs/$f" ] && [ ! -L "$WORK/rootfs/$f" ]; then
        die "面板固化缺 $f"
    fi
done
[ -L "$SEED_WANTS/haos-panel-seed.service" ] || die "seed unit 没进 multi-user.target.wants"
[ "$(readlink "$SEED_WANTS/haos-panel-seed.service")" = "/usr/lib/systemd/system/haos-panel-seed.service" ] \
    || die "seed unit 软链指向不对"
[ -x "$WORK/rootfs/usr/libexec/haos-panel-seed.sh" ] || die "haos-panel-seed.sh 不可执行"
log "面板固化: $(find "$WORK/rootfs/usr/share/haos-panel" -type f | wc -l) 个素材文件 + seed unit（已断言齐备）"

# ── 5d. 端口策略：Core 用 8123，不抢 :80 ──
# 冬瓜 overlay 默认 port80_owner=core，会把 Home Assistant Core 放到 :80，
# 8123 只剩重定向，所有按 8123 配置的书签 / App / 证书全部失效。
# 全新安装时由这里改镜像默认值；已有设备由 haos-panel-seed.sh 在启动时兜底。
HTTPPORT="$WORK/rootfs/etc/config/haos-http-port.yaml"
if [ -f "$HTTPPORT" ]; then
    if grep -q '^port80_owner:[[:space:]]*core' "$HTTPPORT"; then
        sed -i 's|^port80_owner:.*|port80_owner: free|' "$HTTPPORT"
        log "端口策略（镜像默认）core -> free"
    fi
    grep -m1 '^port80_owner:' "$HTTPPORT" | sed 's/^/    /'
else
    log "警告: 没找到 $HTTPPORT，端口策略未改"
fi

# ── 5e. 面板「OS 版本 / HA Core」检测源指向自己的 GitHub ──
# 冬瓜面板与 wgsys 都从 http://fw.wghaos.com/ha-factory/waxgourd/system.json
# 读版本清单（hassos.tags / core.tags）。把面板二进制里的这个地址换成
# haos-meta 仓库里的 wg/manifest.json，面板显示的「当前 / 最新 / 可选版本」
# 就来自我们自己发布过的版本，不再跟着冬瓜服务器走。
# 注意：Go 字符串长度是编译期常量，替换必须严格等长（52 → 52 字节），
# 否则运行时会读到相邻 rodata，面板直接崩。
PANELBIN="$WORK/rootfs/usr/bin/waxgourd-assistant"
WG_OLD='http://fw.wghaos.com/ha-factory/waxgourd/system.json'
WG_NEW='https://spt11cn.github.io/haos-meta/wg/manifest.json'
if [ ! -f "$PANELBIN" ]; then
    log "警告: 没有 $PANELBIN，跳过面板版本源重定向"
elif ! grep -aqF "$WG_OLD" "$PANELBIN"; then
    die "面板二进制里找不到 $WG_OLD，版本源无法重定向（冬瓜换了实现？）"
else
    python3 - "$PANELBIN" "$WG_OLD" "$WG_NEW" <<'PY'
import sys
path, old, new = sys.argv[1], sys.argv[2].encode(), sys.argv[3].encode()
if len(old) != len(new):
    sys.exit(f"长度不等: {len(old)} vs {len(new)}，Go 字符串不能变长/变短")
data = open(path, 'rb').read()
n = data.count(old)
if n != 1:
    sys.exit(f"预期出现 1 次，实际 {n} 次")
open(path, 'wb').write(data.replace(old, new))
print(f"    等长替换 {len(new)} 字节: {old.decode()} -> {new.decode()}")
PY
    grep -aqF "$WG_NEW" "$PANELBIN" || die "替换后校验失败"
    if grep -aqF "$WG_OLD" "$PANELBIN"; then
        die "旧地址仍存在，替换不彻底"
    fi
    log "面板版本源 → $WG_NEW"
fi

# ── 5f. 面板「系统升级」改走自建 GitHub，并放开首次配置向导 ──
# 面板点「升级」最终落到 `wgsys os -U <版本>`，那条路径下的是冬瓜自家固件
# （compatible 对不上，装了等于换系统）。这里把 wgsys 换成包装脚本：
#   os 子命令 → /usr/libexec/wg-ota（拉 spt11cn/haos 的 Release，rauc install）
#   其余子命令 → 原版 /usr/bin/wgsys.real 原样透传
OTADIR="$REPO/os-ota"
[ -f "$OTADIR/wg-ota" ] || die "缺 $OTADIR/wg-ota"
[ -f "$OTADIR/wgsys-wrapper" ] || die "缺 $OTADIR/wgsys-wrapper"
WGSYS="$WORK/rootfs/usr/bin/wgsys"
[ -f "$WGSYS" ] || die "镜像里没有 /usr/bin/wgsys，无法接管系统升级"
# 原版留一份（abe 加密脚本，改名不影响执行：shebang 会把自身路径交给 /usr/bin/abe）
if [ ! -f "$WGSYS.real" ]; then
    mv "$WGSYS" "$WGSYS.real"
fi
install -m 0755 "$OTADIR/wgsys-wrapper" "$WGSYS"
install -m 0755 "$OTADIR/wg-ota" "$WORK/rootfs/usr/libexec/wg-ota"
chown 0:0 "$WGSYS" "$WGSYS.real" "$WORK/rootfs/usr/libexec/wg-ota"
[ -x "$WGSYS" ] && [ -x "$WGSYS.real" ] || die "wgsys 包装/原版权限不对"
grep -q '/usr/libexec/wg-ota' "$WGSYS" || die "wgsys 包装脚本没指向 wg-ota"
grep -q 'wgsys.real' "$WGSYS" || die "wgsys 包装脚本没透传原版"
log "系统升级 → wg-ota（自建 GitHub）；原版保留为 /usr/bin/wgsys.real"

# 冬瓜「预初始化镜像」seed：开机把 setup.store 写成「已完成」，导致 8124 首次
# 配置向导永不出现。要保留向导就必须把这个 ExecStartPre 去掉。
SEEDCONF="$WORK/rootfs/usr/lib/systemd/system/waxgourd-wacd.service.d/seed.conf"
if [ -f "$SEEDCONF" ]; then
    rm -f "$SEEDCONF"
    rmdir "$(dirname "$SEEDCONF")" 2>/dev/null || true
fi
if [ -f "$SEEDCONF" ]; then
    die "seed.conf 没删掉，向导仍会被跳过"
fi
log "已移除冬瓜预初始化 seed（8124 首次配置向导恢复）"

# ── 5g. 8124 面板前置代理：把「系统升级」按钮换成我们自己的 GitHub OTA ──
# 面板的升级按钮在 wacd 内部拼地址、依赖冬瓜固件标识（OS_SUBID），我们的
# 自建镜像上永远报「未找到OS_SUBID」，换 wgsys 也救不了。所以让 wacd 退到 8125，
# 由 wg-panel-proxy 占 8124：普通请求（含 WebSocket）反代，升级两个接口自己接管。
PROXY_BIN="$OTADIR/wg-panel-proxy"
[ -f "$PROXY_BIN" ] || die "缺 $PROXY_BIN（由 CI 交叉编译；本地构建请先 GOOS=linux GOARCH=arm64 go build）"
MAGIC=$(dd if="$PROXY_BIN" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
MACH=$(dd if="$PROXY_BIN" bs=1 skip=18 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')
[ "$MAGIC" = "7f454c46" ] || die "wg-panel-proxy 不是 ELF 文件"
[ "$MACH" = "b700" ] || die "wg-panel-proxy 不是 aarch64（e_machine=$MACH）"
install -m 0755 "$PROXY_BIN" "$WORK/rootfs/usr/bin/wg-panel-proxy"
install -m 0644 "$OTADIR/panel-proxy.service" \
        "$WORK/rootfs/usr/lib/systemd/system/wg-panel-proxy.service"
chown 0:0 "$WORK/rootfs/usr/bin/wg-panel-proxy" \
          "$WORK/rootfs/usr/lib/systemd/system/wg-panel-proxy.service"
ln -sfn /usr/lib/systemd/system/wg-panel-proxy.service \
        "$SEED_WANTS/wg-panel-proxy.service"
[ -L "$SEED_WANTS/wg-panel-proxy.service" ] || die "面板代理 unit 没进 multi-user.target.wants"

# wacd 让出 8124（镜像默认值；已初始化设备由 haos-panel-seed.sh 在启动时改）
WACD_YAML="$WORK/rootfs/etc/config/waxgourd-wacd.yaml"
if [ -f "$WACD_YAML" ]; then
    if grep -qE '^[[:space:]]+port:[[:space:]]*8124[[:space:]]*$' "$WACD_YAML"; then
        sed -i -E 's/^([[:space:]]+)port:[[:space:]]*8124[[:space:]]*$/\1port: 8125/' "$WACD_YAML"
    fi
    grep -qE '^[[:space:]]+port:[[:space:]]*8125[[:space:]]*$' "$WACD_YAML" \
        || die "wacd 端口没改到 8125，会和面板代理抢 8124"
    log "wacd 端口 → 8125（8124 交给 wg-panel-proxy）"
fi

# ── 6. 版本标记（设备据此判断是否需要升级）──
printf '%s\n' "$VER" > "$WORK/rootfs/etc/wg-version"
chmod 644 "$WORK/rootfs/etc/wg-version"

# ── 6b. 精简内核模块 ──
# 官方 generic-aarch64 为了兼容所有 ARM 板子，镜像里塞了 1759 个 .ko（93.8 MiB），
# 其中大半是别的 SoC 平台（高通/联发科/Tegra）和桌面/服务器硬件（nouveau、mlx5、
# bnx2x、mpt3sas）的驱动，我们这台 rk3566 永远用不到。system.img 已经贴着 256 MiB
# 槽位上限（余 1.4 MiB），所以按 scripts/prune-modules.txt 删掉一批，给后续改动留空间。
#
# 安全性：ext4/vfat/overlay/squashfs/loop/virtio_*/usb-storage/xhci/nvme/usbhid 都是
# built-in（在 modules.builtin 里、不在 modules.dep 里），不在这批 .ko 中；删完必须
# 重跑 depmod 重建 modules.dep/alias，并断言没有悬空依赖。
PRUNE_LIST="$SELF/prune-modules.txt"
if [ -s "$PRUNE_LIST" ]; then
    KVER=$(ls -1 "$WORK/rootfs/usr/lib/modules" 2>/dev/null | head -1)
    [ -n "$KVER" ] || die "rootfs 里没有 /usr/lib/modules/<kver>"
    KROOT="$WORK/rootfs/usr/lib/modules/$KVER"
    [ -d "$KROOT/kernel" ] || die "找不到 $KROOT/kernel"
    N_KO_BEFORE=$(find "$KROOT/kernel" -name '*.ko' | wc -l)
    SZ_KO_BEFORE=$(du -sb "$KROOT/kernel" | cut -f1)
    N_DEL=0
    while IFS= read -r p || [ -n "$p" ]; do
        p=${p%%#*}
        p=$(printf '%s' "$p" | tr -d '[:space:]')
        [ -n "$p" ] || continue
        case "$p" in
            *'*'*)
                for f in "$KROOT"/kernel/$p; do
                    [ -e "$f" ] || continue
                    rm -f "$f"; N_DEL=$((N_DEL + 1))
                done
                ;;
            *)
                if [ -e "$KROOT/kernel/$p" ]; then
                    rm -rf "$KROOT/kernel/$p"; N_DEL=$((N_DEL + 1))
                fi
                ;;
        esac
    done < "$PRUNE_LIST"
    N_KO_AFTER=$(find "$KROOT/kernel" -name '*.ko' | wc -l)
    SZ_KO_AFTER=$(du -sb "$KROOT/kernel" | cut -f1)
    [ "$N_KO_AFTER" -lt "$N_KO_BEFORE" ] \
        || die "模块精简没生效（.ko $N_KO_BEFORE → $N_KO_AFTER），拒绝继续"
    command -v depmod >/dev/null || die "缺 depmod（CI 里需要 apt install kmod）"
    depmod -b "$WORK/rootfs/usr" "$KVER" || die "depmod 失败"
    A="$N_KO_BEFORE" B="$N_KO_AFTER" SA="$SZ_KO_BEFORE" SB="$SZ_KO_AFTER" \
    python3 - "$KROOT" <<'PY'
import os, sys
K = sys.argv[1]
have = set()
for root, _, files in os.walk(K):
    for f in files:
        if f.endswith('.ko'):
            have.add(os.path.relpath(os.path.join(root, f), K))
dangling = []
for line in open(os.path.join(K, 'modules.dep')):
    if ':' not in line:
        continue
    mod, deps = line.split(':', 1)
    if mod.strip() not in have:
        continue
    for d in deps.split():
        if d not in have:
            dangling.append((mod.strip(), d))
if dangling:
    for m, d in dangling[:10]:
        print(f"  悬空: {m} -> {d}", file=sys.stderr)
    sys.exit(f"删除后仍有 {len(dangling)} 条悬空依赖")
a, b = int(os.environ['A']), int(os.environ['B'])
sa, sb = int(os.environ['SA']), int(os.environ['SB'])
print(f"    模块 {a} -> {b} 个 .ko，{sa/1048576:.1f} -> {sb/1048576:.1f} MiB，悬空依赖 0")
PY
    # 断言本机板型必需的驱动还在（rockchip 显示、板载网口、virtio）
    for f in drivers/gpu/drm/rockchip/drm-rockchip.ko \
             drivers/net/ethernet/stmicro/stmmac/stmmac.ko \
             drivers/net/ethernet/stmicro/stmmac/dwmac-rk.ko; do
        [ -f "$KROOT/kernel/$f" ] || die "精简误删了必需模块 $f"
    done
    log "内核模块精简: $N_KO_BEFORE → $N_KO_AFTER 个 .ko（删了 $N_DEL 条路径）"
else
    log "没有 prune-modules.txt（或为空），跳过模块精简"
fi

# ── 7. 打 erofs ──
log "mkfs.erofs -zlz4hc,8"
mkdir -p "$WORK/stage"
mkfs.erofs -zlz4hc,8 "$WORK/stage/system.img" "$WORK/rootfs" >/dev/null 2>&1 \
    || die "mkfs.erofs 失败"
SIZE=$(stat -c %s "$WORK/stage/system.img")
log "system.img = $SIZE 字节 ($((SIZE / 1048576)) MiB)"
if [ "$SIZE" -gt "$SLOT_LIMIT" ]; then
    die "超过槽上限 $((SLOT_LIMIT / 1048576)) MiB，装不进去"
fi
[ $((SLOT_LIMIT - SIZE)) -lt 5242880 ] && log "警告: 距上限只剩 $(((SLOT_LIMIT - SIZE) / 1048576)) MiB"

cp "$WORK/ext/$KERNEL_IMG" "$WORK/stage/kernel.img"

# ── 8. manifest ──
COMPAT=$(grep -m1 '^compatible=' "$WORK/rootfs/etc/rauc/system.conf" | cut -d= -f2-)
BOARD=${COMPAT#haos-}
[ -n "$COMPAT" ] || die "读不到 compatible"
log "compatible=$COMPAT  board=$BOARD"

cat > "$WORK/stage/manifest.raucm" <<EOF
[update]
compatible=$COMPAT
version=$VER
description=SPT self-built HAOS $VER ($BOARD)

[bundle]
format=plain

[image.kernel]
filename=kernel.img

[image.rootfs]
filename=system.img
EOF

# ── 9. 签名 ──
log "rauc bundle 签名"
BUNDLE_NAME="haos_${BOARD}-${VER}.raucb"
mkdir -p "$OUT"
rm -f "$OUT/$BUNDLE_NAME"
rauc bundle --cert="$DEV_CRT" --key="$DEV_KEY" "$WORK/stage" "$OUT/$BUNDLE_NAME" \
    || die "rauc bundle 失败"
rm -rf "$WORK/stage/.rauc-workdir"

# ── 10. 验签 ──
# rauc info 在容器/受限环境里会因 bundle access check 失败（"unable to find mounted device"），
# info 也没有 --trust-environment。extract 有这个开关，且同样会做签名校验，
# 所以用 extract 到临时目录来验 —— 输出目录必须不存在。
log "验签（rauc extract --trust-environment）"
VERIFY_OUT="$WORK/verify-out"
INFO=$(rauc extract --trust-environment --keyring="$CA_CRT" \
        "$OUT/$BUNDLE_NAME" "$VERIFY_OUT" 2>&1) || true
rm -rf "$VERIFY_OUT"
if ! echo "$INFO" | grep -q 'Verified detached signature'; then
    echo "$INFO" | tail -10 >&2
    die "签名校验未通过"
fi
echo "$INFO" | grep 'Verified detached signature' | sed 's/^/    /'

INFO2=$(rauc info --no-verify "$OUT/$BUNDLE_NAME" 2>&1) || true
echo "$INFO2" | grep -E "Compatible|Version|Bundle Format" | sed 's/^/    /'

BSIZE=$(stat -c %s "$OUT/$BUNDLE_NAME")
log "完成: $OUT/$BUNDLE_NAME ($((BSIZE / 1048576)) MiB)"
printf '%s\n' "$BUNDLE_NAME"
