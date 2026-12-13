"""Restore the legacy Supervisor (Waxgourd-style) panel in Core.

Two独立的小补丁，都在每次 Core 启动时重新应用，卸载方式见文末。

补丁 1 · Supervisor 面板白名单
------------------------------
Home Assistant Core 2026.11/2026.12 tightened `HassIOView` in
`homeassistant/components/hassio/http.py`:

  * PATHS_NO_AUTH only allows `(store/)?addons/<slug>/(logo|icon)`
  * PATHS_ADMIN only allows backups / logs / changelog / documentation

The legacy Supervisor web UI is served by the Supervisor itself at
`/app/entrypoint.js` and loaded in an iframe, i.e. via `/api/hassio/app/...`.
With the tightened allowlists that load returns 401, so the iframe panel is
dead. Supervisor 2026.12 still ships `supervisor/api/panel/entrypoint.js` and
its own SecurityMiddleware already treats `/app/*.js` as a passthrough path —
only Core blocks it.

Waxgourd HAOS (冬瓜 HAOS) patches this same allowlist, which is why its
sidebar Supervisor panel keeps working. This integration re-applies the exact
same patch as a custom component, so it survives Core updates (it is applied
again on every boot) and can be removed by deleting this folder.

  PATHS_NO_AUTH : addons logo/icon  +  app(?:/.*)?
  PATHS_ADMIN   : .*   (an HA admin can already do all of this via the
                        supervisor WebSocket API, so this adds no new power)

补丁 2 · showAdvanced（「日志提供方」下拉）
------------------------------------------
Supervisor 面板的日志卡片里有这一段（chunk 1583，官方构建）：

    this.hass.userData?.showAdvanced
      ? html`<ha-select .label="日志提供方">Supervisor/Core/Host/DNS/…</ha-select>`
      : ""

也就是说「日志提供方」下拉只在 userData.showAdvanced === true 时渲染。
但 Core 2026.6–2026.8 已经把「高级模式」开关从个人资料页删掉了（管理员角色
取代它），前端再也没有任何地方把这个标记设为 true —— 于是新装的 2026.12 上
下拉永久消失，而升级上来的老账号因为旧标记还留在 user_data 里，依然能看到。
冬瓜（131）就是这种情况。

hass.userData 的内容就是 `frontend/set_user_data` 里 key 为 "core" 的那份，
落在 `.storage/frontend.user_data_<user_id>`。这里直接用 Core 自己的
`frontend.storage.async_user_store()` 把这标记补成 true（幂等：已经是 true
就不写），走官方 Store API，格式/并发都由 Core 自己保证。

关闭补丁 2：`touch /mnt/data/sup_app_patch.no_advanced`
关闭全部：删 /config/custom_components/sup_app_patch 和 configuration.yaml 里的
`sup_app_patch:` 一行，重启 Core。
"""

from __future__ import annotations

import logging
import os
import re

from homeassistant.components.hassio import http as hassio_http
from homeassistant.const import EVENT_HOMEASSISTANT_STARTED
from homeassistant.core import HomeAssistant
from homeassistant.helpers.typing import ConfigType

# EVENT_USER_ADDED / EVENT_USER_UPDATED 定义在 homeassistant.auth（__init__.py），
# 不是 homeassistant.const。用 try 兜底：拿不到就退回字符串字面量（事件名稳定不变）。
try:
    from homeassistant.auth import EVENT_USER_ADDED as _EVT_USER_ADDED
except Exception:  # noqa: BLE001
    _EVT_USER_ADDED = "user_added"

ADV_FLAG_VERSION = 4  # 种子里判断"要不要覆盖旧版 __init__.py"的标记，别删（改代码就 +1）

_LOGGER = logging.getLogger(__name__)

DOMAIN = "sup_app_patch"

# Unauthenticated paths: add-on icons/logos (official) + the Supervisor panel
# assets. `<script src>` requests in the iframe cannot carry an auth header,
# so this prefix has to be readable without credentials.
NO_AUTH_PATTERN = re.compile(
    r"^(?:"
    r"|(store/)?addons/[^/]+/(logo|icon)"
    r"|app(?:/.*)?"
    r")$"
)

# Admin paths: the panel UI calls the Supervisor REST API with the HA access
# token (same origin, read from localStorage). Anything an admin can already
# do over the `supervisor/api` WebSocket is allowed here as well.
ADMIN_PATTERN = re.compile(r".*")

# 补丁 2 的关闭开关
ADV_SKIP_FILE = "/mnt/data/sup_app_patch.no_advanced"


def _patch_hassio_allowlist() -> None:
    """Patch the HassIOView allowlists for this process."""
    missing = [
        name
        for name in ("PATHS_NO_AUTH", "PATHS_ADMIN")
        if not hasattr(hassio_http, name)
    ]
    if missing:
        _LOGGER.warning(
            "hassio.http 已没有 %s，跳过补丁（Core 结构变了，面板可能打不开）",
            "/".join(missing),
        )
        return

    current = getattr(hassio_http.PATHS_NO_AUTH, "pattern", "")
    if "app" in current:
        _LOGGER.info("Supervisor panel allowlist already patched")
        return

    hassio_http.PATHS_NO_AUTH = NO_AUTH_PATTERN
    hassio_http.PATHS_ADMIN = ADMIN_PATTERN
    _LOGGER.warning(
        "Supervisor legacy panel allowlist restored: app/ is now readable "
        "without credentials and admins can use the full Supervisor REST API"
    )


async def _async_user_ids(hass: HomeAssistant) -> list[str]:
    """所有账号 id：优先问 Core，拿不到就退回 .storage 里已有的文件名。"""
    ids: set[str] = set()
    try:
        for user in await hass.auth.async_get_users():
            ids.add(user.id)
    except Exception:  # noqa: BLE001 — 退回文件枚举即可
        _LOGGER.debug("读用户列表失败，退回 storage 文件名", exc_info=True)
    try:
        prefix = "frontend.user_data_"
        # 必须走 executor：listdir 是阻塞调用，直接在事件循环里跑会被 Core
        # 记成 "Detected blocking call to listdir" 并在严格模式下报警告。
        names = await hass.async_add_executor_job(
            os.listdir, hass.config.path(".storage")
        )
        for name in names:
            if name.startswith(prefix):
                ids.add(name[len(prefix) :])
    except Exception:  # noqa: BLE001
        _LOGGER.debug("列 .storage 失败", exc_info=True)
    return sorted(ids)


async def _async_enable_advanced_mode(hass: HomeAssistant) -> None:
    """把每个账号 userData 里的 showAdvanced 补成 true（已经是 true 就不动）。"""
    if await hass.async_add_executor_job(os.path.exists, ADV_SKIP_FILE):
        _LOGGER.info("showAdvanced 修复已关闭（%s 存在）", ADV_SKIP_FILE)
        return

    try:
        from homeassistant.components.frontend.storage import async_user_store
    except Exception:  # noqa: BLE001
        _LOGGER.warning(
            "frontend.storage 不可用，跳过 showAdvanced 修复（「日志提供方」下拉不会出现）"
        )
        return

    user_ids = await _async_user_ids(hass)
    if not user_ids:
        _LOGGER.warning("没找到任何用户，跳过 showAdvanced 修复")
        return

    changed = 0
    for user_id in user_ids:
        try:
            store = await async_user_store(hass, user_id)
            core = dict(store.data.get("core") or {})
            if core.get("showAdvanced") is True:
                continue
            core["showAdvanced"] = True
            await store.async_set_item("core", core)
            changed += 1
        except Exception:  # noqa: BLE001 — 一个账号失败不影响其他账号
            _LOGGER.exception("修复账号 %s 的 showAdvanced 失败", user_id)

    if changed:
        _LOGGER.warning(
            "已为 %d 个账号开启 userData.showAdvanced —— Supervisor 面板"
            "「日志提供方」下拉依赖它（官方 2026.6 删掉了前端开关）",
            changed,
        )


def _schedule_advanced_fix(hass: HomeAssistant) -> None:
    """等 Core 完全启动之后再改 frontend storage。

    以前这里是「最多等 30 秒」的 wait_for，慢机（rk3566 + 152 个集成）启动
    常常超时就打出 "等 Core 启动超时" 的警告，然后仍然在 Core 还没起来的
    情况下抢写 storage。现在改成纯事件驱动：只听 STARTED，不设超时。

    竞态处理：注册监听之后再看一次 hass.is_running —— 如果 STARTED 已经
    播放完（或刚好在我们注册前播放），监听不会再触发，此时直接执行。

    补丁 2 的一个坑（2026-12-13 实测）：
    STARTED 那次遍历的是「当时已存在」的账号。但全新镜像首启后，owner 是
    用户手动登录时才创建的，晚于 STARTED —— 于是 owner 的 showAdvanced 没被
    补上，「日志提供方」下拉对 owner 依然不显示（system 账号却有）。
    所以除了 STARTED 跑一次，还要常驻监听 user_added：新账号一出现就补。
    幂等保证：_async_enable_advanced_mode 对已 true 的账号不写。

    注意：单次监听器被触发后由 Core 自行注销，所以这里绝不能再调 unsub()
    ——那会打出 "Unable to remove unknown job listener"。重复触发由 done
    标记挡住（两条路径都可能在，第二次直接返回）。
    """
    done = False

    async def _run() -> None:
        nonlocal done
        if done:
            return
        done = True
        await _async_enable_advanced_mode(hass)

    def _on_started(_event: object = None) -> None:
        # 事件总线的回调未必跑在事件循环线程上（Core 2026.12 会直接抛
        # "calls hass.async_create_task from a thread other than the event
        # loop"）。call_soon_threadsafe 是 asyncio 自身的线程安全入口，
        # 协程对象只被创建、真正的执行一定回到 loop 里。
        hass.loop.call_soon_threadsafe(hass.async_create_task, _run())

    # 常驻监听：新账号创建（首次登录）也补 showAdvanced。这样 owner 晚于
    # STARTED 登录也不会漏。只针对新增的单个用户，代价极小。
    async def _on_user_added(event: object) -> None:
        user_id = (event.data or {}).get("user_id")
        if not user_id:
            return
        await _async_enable_advanced_mode(hass)

    hass.bus.async_listen_once(EVENT_HOMEASSISTANT_STARTED, _on_started)
    hass.bus.async_listen(_EVT_USER_ADDED, _on_user_added)
    if hass.is_running:  # 本函数总在 async_setup 里调用，直接建任务即可
        hass.async_create_task(_run())


async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    """Apply both patches. 任何失败都不能拖垮 Core 启动。"""
    try:
        _patch_hassio_allowlist()
    except Exception:  # noqa: BLE001 — 绝不能把异常冒泡到 Core 的 setup
        _LOGGER.exception("面板白名单补丁未生效，Core 继续启动")

    try:
        _schedule_advanced_fix(hass)
    except Exception:  # noqa: BLE001
        _LOGGER.exception("showAdvanced 修复未能排程，Core 继续启动")

    return True
