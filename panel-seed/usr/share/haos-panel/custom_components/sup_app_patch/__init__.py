"""Restore the legacy Supervisor (Waxgourd-style) panel allowlist in Core.

Why this exists
---------------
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

Patched values
--------------
  PATHS_NO_AUTH : addons logo/icon  +  app(?:/.*)?
  PATHS_ADMIN   : .*   (an HA admin can already do all of this via the
                        supervisor WebSocket API, so this adds no new power)

Remove: delete /config/custom_components/sup_app_patch and the `sup_app_patch:`
line in configuration.yaml, then restart Core.
"""

from __future__ import annotations

import logging
import re

from homeassistant.components.hassio import http as hassio_http
from homeassistant.core import HomeAssistant
from homeassistant.helpers.typing import ConfigType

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


async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    """Patch the HassIOView allowlists for this process."""
    # 这是「锦上添花」的补丁：任何时候都不能因为这里出错而拖垮 Core 启动
    # （配置错在 custom_component 里会让整个 HA 起不来，代价太大）。
    try:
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
            return True

        current = getattr(hassio_http.PATHS_NO_AUTH, "pattern", "")
        if "app" in current:
            _LOGGER.info("Supervisor panel allowlist already patched")
            return True

        hassio_http.PATHS_NO_AUTH = NO_AUTH_PATTERN
        hassio_http.PATHS_ADMIN = ADMIN_PATTERN
        _LOGGER.warning(
            "Supervisor legacy panel allowlist restored: app/ is now readable "
            "without credentials and admins can use the full Supervisor REST API"
        )
    except Exception:  # noqa: BLE001 — 绝不能把异常冒泡到 Core 的 setup
        _LOGGER.exception("补丁未生效，Core 继续启动")
    return True
