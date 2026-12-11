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
scripts/build.sh              主流程（可本地跑：sudo bash scripts/build.sh ...）
scripts/apply-overlay.sh      把增量铺到 rootfs
scripts/verify.sh             逐条校验
rauc/ca.crt                   验签根（公开，自签 CA 证书）
rauc/dev.crt                  签名证书（公开）
data/overlay-18.5.tar.xz      镜像增量数据包（26 MB）
```

签名私钥 `rauc/dev.key` **不在仓库里**，存在 repository secret `RAUC_DEV_KEY_B64`（base64）。

## 上游版本怎么选

不是看 `stable.json`。官方对 generic-aarch64 的 stable 长期停在 18.4，
而 18.5 只有 RC 有制品。所以 workflow 直接扫 GitHub Releases，
取**第一个带 `haos_generic-aarch64-<tag>.raucb` 资产的 tag**，RC 也算。

要指定版本就手动触发，把 tag 填进 `upstream`。

## 发布

tag 形如 `18.5.rc1-wg.3`。每次构建附三个资产：

| 资产 | 用途 |
|---|---|
| `haos_generic-aarch64-<ver>.raucb` | OTA 包（约 200 MB） |
| `*.raucb.sha256` | 校验 |
| `latest.txt` | 两行：版本号、文件名。设备只读这个 |

如果是同一个上游版本重复构建（改了 overlay），`-wg.N` 的 N 会递增，
设备凭 `/etc/wg-version` 判断是否需要升级。

## 设备升级

设备上（ttyd 或 SSH）：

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

链路已于 2026-12-11 跑通（run `48811069330`，1 分 07 秒）：

| 项 | 值 |
|---|---|
| 首个发布 | `18.5.rc1-wg.3` |
| 上游 | `18.5.rc1`（自动选中） |
| 解出 rootfs | 8612 条目 / 563 MB |
| overlay 校验 | **PASS**（193/193） |
| keyring | 官方 4 张 → 最终 6 张 |
| system.img | 263,753,728 B（251 MiB，余量 4 MiB） |
| raucb | 210,077,274 B（200 MiB） |
| 验签 | `Verified detached signature by 'O = SPT Self, CN = SPT HAOS Development'` |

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
- **A 槽仍是 18.5 时代的 final20**，keyring 里没有自签 CA，滚回 A 之后就装不了新包。
  用本仓库的包刷一次 A 槽即可解除（装到 A、重启从 A 起、Supervisor mark-good）。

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

