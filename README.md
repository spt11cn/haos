# haos — 自建 HAOS generic-aarch64 镜像的 OTA 构建

官方每发一版 `haos_generic-aarch64-*.raucb`，这里自动把它和我的镜像增量（overlay）
合成为一个可直接 `rauc install` 的包，发到 Release。设备用一条 curl 就能升级。

## 它做什么

```
官方 raucb ──unsquashfs──> rootfs.img + kernel.img
                                 │
                        fsck.erofs 解出 rootfs
                                 │
                   套 overlay（130 文件 + 28 目录 + 28 软链 + 6 个 setuid 修正）
                                 │
                    verify：193 条逐项比对（权限/属主/sha256/软链）
                                 │
                    keyring = 官方证书 + SPT 自签 CA
                                 │
                    mkfs.erofs -zlz4hc,8 → 槽位守卫 256 MiB
                                 │
                    rauc bundle 签名 → rauc extract 验签
                                 │
                          Release（raucb + sha256 + latest.txt）
```

> 不用 `rauc extract` 解上游包：rauc 1.11+ 强制要 keyring，而官方 CA 我们手上没有。
> raucb 本体就是 squashfs，`unsquashfs` 更直接。验签那步才用 rauc（配我们自己的 CA）。

任何一步失败就中止，不会发出半成品。

## 仓库结构

```
.github/workflows/build.yml   每天 UTC 03:17 检查上游，有新就构建
.github/workflows/supervisor.yml  每月一次 / 手动：派生 Supervisor 镜像（改 const.py 一个常量）
scripts/build.sh              主流程（可本地跑：sudo bash scripts/build.sh ...）
scripts/patch-supervisor.py   改 URL_HASSIO_VERSION + 语法自检
scripts/apply-overlay.sh      把增量铺到 rootfs
scripts/verify.sh             逐条校验
panel-seed/usr/               面板固化素材（sup_app_patch + 侧边栏入口 + 最小配置），
                              由 build.sh 铺进 rootfs，开机由 unit 补进 /config
rauc/ca.crt                   验签根（公开，自签 CA 证书）
rauc/dev.crt                  签名证书（公开）
data/overlay-18.5.tar.xz      镜像增量数据包（26 MB）
os-version.txt                包版本（纯数字点分）
```

配套另有一个仓 `spt11cn/haos-meta`：GitHub Pages 上的 `stable.json`，
管版本号（`hassos`、`supervisor`）和下载模板（`ota`）。Supervisor 只读这一个文件。

签名私钥 `rauc/dev.key` **不在仓库里**，存在 repository secret `RAUC_DEV_KEY_B64`（base64）。

## 上游版本怎么选

不是看 `stable.json`。官方对 generic-aarch64 的 stable 长期停在 18.4，
而 18.5 只有 RC 有制品。所以 workflow 直接扫 GitHub Releases，
取**第一个带 `haos_generic-aarch64-<tag>.raucb` 资产的 tag**，RC 也算。

要指定版本就手动触发，把 tag 填进 `upstream`。

包版本（Release tag）来自 `os-version.txt`，必须是纯数字点分（`18.7`），
因为 Supervisor 用 `AwesomeVersion` 比较版本才会显示升级卡片，
带 `-wg.N` 这类后缀有解析风险。

- 上游 tag 本身是纯数字且比 `os-version.txt` 新 → **自动跟随**，用上游号（如 18.8）
- 上游只有 RC（`18.5.rc1`）→ 退回 `os-version.txt`
- 手动触发时填 `version` 输入框可直接指定，优先于以上两者

## 接管 Supervisor：让 HA 里出现原生升级卡片

官方 Supervisor 的版本源写死在它自己镜像的 `supervisor/const.py`：

```python
URL_HASSIO_VERSION = "https://version.home-assistant.io/stable.json"
```

这一个常量同时管三件事，所以只改它一个就够：

| 用途 | 代码位置 |
|---|---|
| OS 有没有新版本 | `updater.py` → `self.version_hassos` |
| **Supervisor 自己**有没有新版本 | `updater.py:268` → `URL_HASSIO_VERSION.format(channel=...)` |
| 升级卡片里那个「版本号」 | `hassos` 实体 |

接管要做三层，缺一层就会在某个环节退回官方：

```
① OS 层   /usr/sbin/haos-supervisor   SUPERVISOR_IMAGE → ghcr.io/spt11cn/<arch>-hassio-supervisor
                                      （以及镜像缺失时回退读的 STABLE_JSON → 我们的 meta）
              ↓ 启动容器
② 镜像层   ghcr.io/spt11cn/aarch64-hassio-supervisor:<ver>
              const.py: URL_HASSIO_VERSION → https://spt11cn.github.io/haos-meta/stable.json
              ↓ 拉版本数据
③ 数据层   spt11cn/haos-meta/stable.json（GitHub Pages 托管）
              hassos.generic-aarch64 = 18.7
              ota        = github.com/spt11cn/haos/releases/download/{version}/haos_{board}-{version}.raucb
              supervisor = 2026.12.2   ← 冻结成「我们真正推上去的那个版本」
              images.supervisor = ghcr.io/spt11cn/{arch}-hassio-supervisor
```

①③ 由本仓负责，② 由 `spt11cn/haos` 的 `supervisor.yml` 负责：

```bash
# 官方 Supervisor 升到 2026.12.3 之后
gh workflow run supervisor.yml -R spt11cn/haos -f version=2026.12.3
# 再改 haos-meta 的 supervisor-version.txt 为 2026.12.3 并 commit
```

两件事必须**同时**做。只推镜像不改 meta，meta 里的 `supervisor` 还是旧值，
卡片显示「已是最新」，永远不会升；只改 meta 不推镜像，
`haos-supervisor` 会去拉一个不存在的 tag，开机卡在 Starting Supervisor。

反向的好处：meta 里 `supervisor` 冻结在当前版本，Supervisor 的
`version_latest == version`，`auto_update` 开着也不会去装官方镜像 —— 补丁不会被打掉。

> 别在设备上去改 `/usr/sbin/haos-supervisor`：root 是 erofs（`ro`），改不动，
> 而且换槽就没了。这条必须走在 `build.sh` 第 5b 段里。

## 固化原版 Supervisor 面板（sup_app_patch）

侧边栏那个 Supervisor 面板是 **Supervisor 自带的官方前端**，通过 `panel_custom`
+ iframe 加载 `/api/hassio/app/entrypoint.js`。Core 2026.11 / 2026.12 的
`hassio/http.py` 把两条 allowlist 都收紧了：

```
PATHS_NO_AUTH  只有 (store/)?addons/<slug>/(logo|icon)
PATHS_ADMIN    只有 backups / logs / changelog / documentation
```

`app/entrypoint.js` 两条都不匹配 → 401（任何身份）。**这不是升级改坏的**：官方
2026.11.0 与 2026.12.2 这两条逐字相同，官方 HAOS 本来就不给旧 iframe 面板开门
（Supervisor 侧一直是好的，`supervisor/api/panel/entrypoint.js` 和前端都还在，
它自己的 `SecurityMiddleware` 早把 `/app/*.js` 列成 passthrough）。

冬瓜 HAOS 的做法就是 patch 这两条白名单（实测它 131 上 `/api/hassio/app/*` 免认证
200，而 `/api/hassio/supervisor/info` 带 admin token 仍 401，说明它的 admin 名单比
我们更窄）。我们的等价物是 custom_component `sup_app_patch`。

**为什么还要往镜像里放一份**：custom_component 必须落在 `/config/custom_components`
才会被加载，而 `/config` 在 data 分区 —— 换槽、OTA 都不受影响，但**重刷镜像 /
恢复出厂会让它消失**。所以镜像自带素材，开机补进去。

`panel-seed/usr/` 三个东西（`build.sh` 第 5c 段铺进 rootfs）：

| 路径 | 作用 |
|---|---|
| `usr/share/haos-panel/custom_components/sup_app_patch/` | 补 allowlist 的组件（每次 Core 启动重新 patch，升级不丢） |
| `usr/share/haos-panel/www/supervisor-entry.js` | 侧边栏入口，一跳落到 `/hassio/system` |
| `usr/share/haos-panel/configuration.yaml` | 最小配置（`default_config` + 两条 `panel_custom` + `sup_app_patch:`） |
| `usr/libexec/haos-panel-seed.sh` | 播种脚本（`haos-panel-seed.service` 的 ExecStart） |

开机时序：`haos-data.service` → `haos-overlay.service` → **`haos-panel-seed.service`**
→ `haos-supervisor.service`。必须早于 Supervisor，否则它会先写一份官方默认
`configuration.yaml`，这一轮就白跑了。

**原则是只补缺失**，四种情况都实测过：

| 数据分区状态 | 行为 |
|---|---|
| 全新（`/config` 不存在） | 铺完整最小配置 + 三个文件（4 项） |
| 已有配置、缺 `sup_app_patch:` | 只补组件两文件 + 追加一行，用户改过的 `configuration.yaml` / JS 一律不动 |
| 全都齐备 | 零改动 |
| `/mnt/data/haos-panel-seed.disabled` 存在 | 整体跳过 |

关掉：
```bash
touch /mnt/data/haos-panel-seed.disabled     # 下次开机起不再播种
rm -rf /config/custom_components/sup_app_patch
sed -i '/^sup_app_patch:/d' /config/configuration.yaml
```

验证（设备上）：
```bash
systemctl status haos-panel-seed          # 应为 active (exited)
journalctl -u haos-panel-seed -b          # 有「已补 N 项」或直接无输出（已齐备）
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8123/api/hassio/app/entrypoint.js   # 期望 200
```

## 发布

tag 就是包版本，形如 `18.7`。每次构建附三个资产：

| 资产 | 用途 |
|---|---|
| `haos_generic-aarch64-<ver>.raucb` | OTA 包（约 200 MB） |
| `*.raucb.sha256` | 校验 |
| `latest.txt` | 两行：版本号、文件名。设备只读这个 |

## 设备升级

**常规做法：HA 界面点。** 接管 Supervisor 之后，「设置 → 更新」里的
`Home Assistant OS` 卡片就是我们的包，点「安装」→ 自动下到非运行槽 →
提示重启 → 重启进新槽。和官方 HAOS 一模一样的体验，不用碰命令行。

命令行等价操作（Supervisor 原生流程）：

```bash
ha os update --version 18.8   # 下载 + rauc install 到非运行槽
ha os info | grep version_pending
reboot
```

也可以完全绕过 Supervisor 手工装（离线、修砖时用）：

```bash
BASE=https://github.com/spt11cn/haos/releases/latest/download
cd /data
curl -fsSL "$BASE/latest.txt" -o lt
VER=$(sed -n 1p lt); FILE=$(sed -n 2p lt)
[ "$VER" = "$(cat /etc/wg-version 2>/dev/null)" ] && { echo "已是最新 $VER"; exit 0; }
echo "升级 $VER"
curl -fL -C - --retry 5 --retry-delay 5 -o "$FILE" "$BASE/$FILE"
curl -fL -o "$FILE.sha256" "$BASE/$FILE.sha256"
sha256sum -c "$FILE.sha256" || { echo "校验失败"; exit 1; }
rauc install "$FILE"
rm -f "$FILE" "$FILE.sha256" lt
reboot
```

`rauc install` 写非运行槽，重启后 grub 按 `OK==1 && TRY<3` 切过去，
Supervisor 起来自动 `mark-good`。失败会自动回滚到旧槽。

手工切回旧槽：

```bash
grub-editenv /boot/grubenv set ORDER='A B'
reboot
```

## 当前状态

链路 2026-12-11 首次跑通（run `48811069330`，1 分 07 秒）。
2026-12-12 设备完成首次**原生 OTA**：Supervisor 自己从本仓 Release 下载 18.7、
`rauc install` 进非运行槽，重启换槽成功。

| 项 | 值 |
|---|---|
| 线上版本 | `18.7`（`os-version.txt`） |
| 上游 | `18.6` / `18.7`（自动选中，纯数字） |
| 解出 rootfs | 8612 条目 / 563 MB |
| overlay 校验 | **PASS**（193/193） |
| keyring | 官方 4 张 → 最终 6 张 |
| system.img | 251 MiB（上限 256 MiB，余量 4 MiB） |
| raucb | 约 200 MiB |
| 验签 | `Verified detached signature by 'O = SPT Self, CN = SPT HAOS Development'` |
| 设备 `.86` | boot A = 18.7（good），B = 18.6（good） |
| Supervisor | `ghcr.io/spt11cn/aarch64-hassio-supervisor:latest` = 2026.12.2，`version_latest` 同值 |

产物与设备在跑的 final21 **内容一致**（同样 8612 条目、同样 193 条增量、同样 251 MiB 量级），
但字节数差 57,344 B —— CI 用 erofs-utils 1.7.1，NAS 上是 1.8.x，压缩器版本不同所致，
不影响可安装性（内容一致性由 `verify.sh` 保证，不靠哈希）。

## 首次部署要做的事

1. 把 `rauc/dev.key` 的内容做 base64，存进 Settings → Secrets → `RAUC_DEV_KEY_B64` ✅ 已完成
2. `data/overlay-18.5.tar.xz` 必须存在（缺了 workflow 第一步就会报错退出）✅ 已完成
3. 手动触发一次 `workflow_dispatch` 验证 ✅ 已完成
4. 公开仓 60 天无活动会被停用 schedule，记得定期有提交

## 换基线 / 改增量

改 `overlay` 内容后重新打数据包，只放这五项：

```bash
cd <overlay目录>
tar -cJf overlay-18.5.tar.xz \
  rootfs overlay.manifest overlay.paths DELETED.txt CHANGED.txt
```

替换 `data/` 下的同名文件即可。数据包不含脚本 —— 脚本在 `scripts/`，
两者可以独立演进。

## 已知边界

- **槽位余量只剩 4 MiB**。256 MiB 上限，当前 251 MiB。overlay 再加东西很容易撞墙，
  撞了构建会直接失败（故意的，装不进去的包不该发出去）。真要扩容得改分区表，风险大。
- **overlay 是按 18.5 做的**。换到 18.6 时，若官方删改了软链指向的文件，
  `verify.sh` 会报缺失并让构建失败 —— 这是有意的，需要人看一眼再决定。
- **自研二进制没有重新编译**。它们动态链接 aarch64 glibc，向上兼容没问题；
  但若上游换了 glibc 主版本，需要重编（waxgourd-assistant、wacd、webhookd、
  websocketd、ha-port-follow、doh-client、container-hooks-runtime）。
- **两个槽现在都是本仓的包**（A=18.7、B=18.6），keyring 都含自签 CA，随便从哪槽起都能继续装新包。
- **别为了「干净」去点官方 18.4**。官方对 generic-aarch64 的 stable 长期停在 18.4，
  接管前那个 18.4 按钮是唯一能一键抹掉定制化的操作（会装回官方原版，wacd/doh/wgha-utils 全没）。
  接管后按钮只会指到我们的 Release，但**滚回旧槽到 18.5 时代镜像时又会看到 18.4**。

## 踩过的坑（都已在代码里修掉，别改回去）

| 坑 | 症状 | 处置 |
|---|---|---|
| Windows 端 Git 转 CRLF | CI 里 `bash\r: bad interpreter` | `.gitattributes` 全量 `eol=lf` |
| 脚本丢执行位 | `build.sh` 直接调用 `apply-overlay.sh` 时 Permission denied | `git update-index --chmod=+x` |
| 匿名调 api.github.com | 共享 runner IP 撞 60 次/小时限流 → `curl: (22) 403` | 带 `Authorization: Bearer $GH_TOKEN` |
| 发布步骤引用未声明的 `TAG` | `set -u` 报 `TAG: unbound variable` | 补进该 step 的 `env` |
| `rauc info` 在受限环境验签失败 | `unable to find mounted device for bundle` | 改 `rauc extract --trust-environment --keyring=ca.crt` |
| `mkfs.erofs --version` | `unrecognized option` | 用 `dpkg-query -W -f='${Version}' erofs-utils` |
| overlay 目录带 default ACL | `0700` 被抬成 `0755` | 解包后按 manifest 精确 `chmod` 归位 |
| `version.home-assistant.io` 写死两份 | 只改 `URL_HASSIO_VERSION` 会漏掉启动脚本的回退读取，镜像缺失时又回官方 | `build.sh` 5b 段两处都换 |
| os-release 只改 `VERSION_ID` | `ha os info` 仍显示旧版本、卡片一直「有更新」 | `CPE_NAME` + `PRETTY_NAME` 一起改，改完硬校验 |
| 在 x86 runner 上 `docker pull` arm64 镜像 | 拉到 amd64 变体 / `exec format error` | `--platform linux/arm64`；派生只用 `COPY`，不在镜像里 `RUN` |

