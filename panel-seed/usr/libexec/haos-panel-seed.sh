#!/bin/sh
# haos-panel-seed.sh — 把「官方原版 Supervisor 系统页」的依赖补进 /config
#
# 背景
#   Core 2026.11 / 2026.12 收紧了 hassio 的 allowlist（hassio/http.py）：
#     PATHS_NO_AUTH  只有 (store/)?addons/<slug>/(logo|icon)
#     PATHS_ADMIN    只有 backups / logs / changelog / documentation
#   官方原版面板的 iframe 入口 /api/hassio/app/entrypoint.js 两条都不匹配 -> 401，
#   所以侧边栏那个 Supervisor 面板在官方 HAOS 上一直是打不开的。
#   冬瓜 HAOS 是直接 patch 这两条白名单才让它继续可用；本镜像用 custom_component
#   sup_app_patch 做同一件事（每次 Core 启动重新 patch，升级不丢）。
#
# 为什么需要这个脚本
#   custom_component 必须落在 /config/custom_components 才会被加载，而 /config 在
#   data 分区，不随 system.img 换槽、也不进 OTA 包。镜像里放一份副本，每次启动
#   补进 /config —— 重刷、恢复出厂、换槽之后都还在。
#
# 原则
#   只补缺失。用户删掉的、改过的文件一律不动（除非他连 configuration.yaml 都删了）。
#   关掉：touch /mnt/data/haos-panel-seed.disabled
set -u

SEED=/usr/share/haos-panel
H=/mnt/data/supervisor/homeassistant
FLAG=/mnt/data/haos-panel-seed.disabled

log() { echo "haos-panel-seed: $*"; }

[ -f "$FLAG" ] && { log "disabled by $FLAG"; exit 0; }
[ -f "$SEED/configuration.yaml" ] || { log "seed 缺失: $SEED"; exit 0; }
mountpoint -q /mnt/data 2>/dev/null || { log "/mnt/data 未挂载，跳过"; exit 0; }

n=0

# put <相对 /config 的路径>：目标已存在就跳过
put() {
    src="$SEED/$1"
    dst="$H/$1"
    [ -f "$src" ] || return 0
    [ -e "$dst" ] && return 0
    mkdir -p "${dst%/*}" 2>/dev/null || return 1
    cp "$src" "$dst" 2>/dev/null || return 1
    n=$((n + 1))
}

if [ ! -d "$H" ]; then
    # 全新数据分区：先铺最小配置。Core 见到 configuration.yaml 已存在，
    # 就不会再生成官方默认版，面板首启即生效。
    mkdir -p "$H" 2>/dev/null || exit 0
    if cp "$SEED/configuration.yaml" "$H/configuration.yaml" 2>/dev/null; then
        n=$((n + 1))
    fi
fi

put www/supervisor-entry.js
put custom_components/sup_app_patch/__init__.py
put custom_components/sup_app_patch/manifest.json

# ── sup_app_patch 内容升级（老设备上文件已存在，put 不会覆盖）──
# 18.4.8 起这个组件多做了「showAdvanced」修复：官方 2026.6 删掉了个人资料里的
# 高级模式开关，而 Supervisor 面板的「日志提供方」下拉还在按它判断，所以下拉
# 从所有新装 2026.12 上消失了。18.4.11 又修了事件循环里的阻塞 listdir 和
# 「等 Core 启动超时」的假告警（ADV_FLAG_VERSION 1 → 2），18.4.12 再修
# STARTED 回调线程告警与重复注销的报错（2 → 3）。
# 判据是文件里的 ADV_FLAG_VERSION 数字：镜像里的比现有的大就整份换掉
# （这是我们自己的组件，用户不会手改）。只升不降 —— 设备上被手工修过的
# 版本号更大时不会被旧镜像覆盖回去。
SEED_COMP="$SEED/custom_components/sup_app_patch/__init__.py"
LIVE_COMP="$H/custom_components/sup_app_patch/__init__.py"
if [ -f "$SEED_COMP" ] && [ -f "$LIVE_COMP" ]; then
    SEED_VER=$(sed -n 's/^ADV_FLAG_VERSION = \([0-9][0-9]*\).*/\1/p' "$SEED_COMP" 2>/dev/null)
    LIVE_VER=$(sed -n 's/^ADV_FLAG_VERSION = \([0-9][0-9]*\).*/\1/p' "$LIVE_COMP" 2>/dev/null)
    if [ -n "$SEED_VER" ] && { [ -z "$LIVE_VER" ] || [ "$SEED_VER" -gt "$LIVE_VER" ]; }; then
        if cp "$SEED_COMP" "$LIVE_COMP" 2>/dev/null; then
            chmod 644 "$LIVE_COMP" 2>/dev/null || true
            n=$((n + 1))
            log "sup_app_patch 升级：ADV_FLAG_VERSION ${LIVE_VER:-无} -> $SEED_VER"
        else
            log "警告: sup_app_patch 升级失败，日志提供方下拉仍会缺失"
        fi
    fi
fi

# configuration.yaml 里的面板段。
# 从官方盘升级上来的设备，/config 已存在且只含 `default_config:`（Supervisor 生成的
# 官方默认），不会走上面「铺整份」的分支 —— 只补 custom_component 是不够的，
# 侧边栏仍然没有入口，所以这里按需补 panel_custom 项。
C="$H/configuration.yaml"
if [ -f "$C" ]; then
    if ! grep -q 'url_path:[[:space:]]*supervisor' "$C" 2>/dev/null; then
        if grep -q '^panel_custom:[[:space:]]*$' "$C" 2>/dev/null; then
            # 已有 panel_custom（标准「空值 + 列表」形式）：把 supervisor 项插到
            # 列表开头。不能 append —— panel_custom 后面通常还有别的顶层键
            # （如 sup_app_patch:），append 会落到文件末尾，YAML 结构就坏了。
            if awk '
                { print }
                /^panel_custom:[[:space:]]*$/ && done == 0 {
                    print "  - name: supervisor-entry"
                    print "    url_path: supervisor"
                    print "    sidebar_title: Supervisor"
                    print "    sidebar_icon: mdi:home-assistant"
                    print "    module_url: /local/supervisor-entry.js"
                    print "    require_admin: true"
                    done = 1
                }
            ' "$C" > "$C.tmp" 2>/dev/null && mv "$C.tmp" "$C" 2>/dev/null; then
                n=$((n + 1))
            fi
        elif grep -q '^panel_custom:' "$C" 2>/dev/null; then
            log "panel_custom 不是标准形式，跳过自动追加（需手工加 supervisor 项）"
        else
            cat >> "$C" 2>/dev/null <<'YAML'

panel_custom:
  # 官方 Supervisor 自带前端，iframe 嵌 entrypoint（靠 sup_app_patch 放行）
  - name: hassio-main
    url_path: hassio
    sidebar_icon: mdi:home-assistant
    module_url: /api/hassio/app/entrypoint.js
    embed_iframe: true
    trust_external_script: false
    require_admin: true

  # 侧边栏上唯一可见的入口，一跳就落在 /hassio/system
  - name: supervisor-entry
    url_path: supervisor
    sidebar_title: Supervisor
    sidebar_icon: mdi:home-assistant
    module_url: /local/supervisor-entry.js
    require_admin: true
YAML
            n=$((n + 1))
        fi
    fi
fi

# configuration.yaml 里没有 sup_app_patch: 就补一行（幂等，不重写整文件）
if [ -f "$C" ] && ! grep -q '^sup_app_patch:' "$C" 2>/dev/null; then
    if cat >> "$C" 2>/dev/null <<'YAML'

sup_app_patch:
YAML
    then
        n=$((n + 1))
    fi
fi

chmod 644 "$C" 2>/dev/null || true
[ "$n" -gt 0 ] && log "已补 $n 项到 $H"

# ── 端口策略：Core 回到 8123 ──
# 冬瓜 overlay 默认 `port80_owner: core`，让 Home Assistant Core 抢占 :80，
# 8123 只剩 ha-port-follow 的重定向（302 到去掉端口的同路径），
# 结果所有按 8123 写的书签 / Companion App / 证书配置全部失效。
# 本镜像统一改成 free：Core 用 8123，Edge Admin 用 8080，:80 空出来。
HP=/etc/config/haos-http-port.yaml
if [ -f "$HP" ] && grep -q '^port80_owner:[[:space:]]*core' "$HP" 2>/dev/null; then
    if sed -i 's|^port80_owner:.*|port80_owner: free|' "$HP" 2>/dev/null; then
        log "端口策略 core -> free（Core 回到 8123）"
        systemctl try-restart ha-port-follow.service 2>/dev/null || true
    fi
fi

# ── 面板「OS 版本 / HA Core」检测源指向自己的 GitHub ──
# 冬瓜面板把版本清单 URL 硬编码在 Go 二进制里，而且真正被执行的不是
# /usr/bin/waxgourd-assistant，而是开机时 bind-mount 过来的
# /mnt/data/waxgourd/bin/waxgourd-assistant（同一个 inode）——
# 所以只改镜像里 /usr/bin 那份不生效，必须在启动时改 data 分区这份。
#
# 做法：Go 字符串长度是编译期常量，只能等长替换。已知该版本二进制里
# 旧串位于偏移 8291171，写入前先回读 52 字节比对；不匹配就跳过
# （vendor 换版本时宁可不动，也不能写坏 rodata 让面板起不来）。
WG_PB=/mnt/data/waxgourd/bin/waxgourd-assistant
WG_OLD='http://fw.wghaos.com/ha-factory/waxgourd/system.json'
WG_NEW='https://spt11cn.github.io/haos-meta/wg/manifest.json'
WG_OFF=8291171
if [ -f "$WG_PB" ]; then
    if grep -qF 'spt11cn.github.io/haos-meta/wg/manifest.json' "$WG_PB" 2>/dev/null; then
        log "面板版本源已是自己的清单"
    else
        wg_hit=$(dd if="$WG_PB" bs=1 skip=$WG_OFF count=52 2>/dev/null)
        if [ "$wg_hit" = "$WG_OLD" ]; then
            wg_restart=0
            if systemctl is-active --quiet waxgourd-wacd 2>/dev/null; then
                systemctl stop waxgourd-wacd 2>/dev/null || true
                wg_restart=1
            fi
            if printf '%s' "$WG_NEW" | dd of="$WG_PB" bs=1 seek=$WG_OFF conv=notrunc 2>/dev/null; then
                log "面板版本源 -> $WG_NEW"
            else
                log "警告: 面板版本源写入失败（占用或只读）"
            fi
            if [ "$wg_restart" = "1" ]; then
                systemctl start waxgourd-wacd 2>/dev/null || true
            fi
        else
            log "跳过面板版本源：偏移处内容与预期不符（wacd 版本变了）"
        fi
    fi
fi

# ── wacd 让出 8124：面板升级按钮由 wg-panel-proxy 接管 ──
# 已经在用的设备，/etc/config 是持久化副本（老的是 port: 8124），不跟着镜像改，
# 所以这里每次开机（本单元 Before=waxgourd-wacd.service）把它挪到 8125，
# 否则 wacd 会和代理抢 8124，代理起不来、面板整页打不开。
WACD_YAML=/etc/config/waxgourd-wacd.yaml
if [ -f "$WACD_YAML" ]; then
    if grep -qE '^[[:space:]]+port:[[:space:]]*8124[[:space:]]*$' "$WACD_YAML" 2>/dev/null; then
        if sed -i -E 's/^([[:space:]]+)port:[[:space:]]*8124[[:space:]]*$/\1port: 8125/' "$WACD_YAML" 2>/dev/null; then
            log "wacd 端口 8124 -> 8125（8124 交给 wg-panel-proxy）"
        else
            log "警告: wacd 端口迁移失败，面板代理可能占不到 8124"
        fi
    fi
fi

exit 0
