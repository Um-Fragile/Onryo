"""
Onryo – optional package manager.

Docker and MEGAcmd (MEGA's CLI sync client) are optional components.
install.sh can skip either at setup time, and this module lets the web
GUI install or remove them afterward -- all privileged apt/systemctl
work goes through the narrow-scope privileged_helper, same pattern as
network_manager and ap_manager.
"""

from __future__ import annotations

import logging
import shutil
import subprocess

logger = logging.getLogger("onryo.package_manager")

HELPER_BIN = "/opt/onryo/backend/privileged_helper/helper.sh"

# Install/removal can take minutes (apt-get update + package download),
# unlike the other narrow helper actions which are near-instant.
_INSTALL_TIMEOUT = 600


def _helper(action: str, *args: str, timeout: int = 30) -> tuple[bool, str]:
    result = subprocess.run(
        ["sudo", HELPER_BIN, action, *args],
        capture_output=True, text=True, timeout=timeout,
    )
    if result.returncode != 0:
        logger.warning("helper %s failed: %s", action, result.stderr.strip())
        return False, (result.stderr.strip() or result.stdout.strip())
    return True, result.stdout.strip()


def _is_installed(binary: str) -> bool:
    return shutil.which(binary) is not None


def _docker_usable() -> bool:
    """Installed AND the daemon is reachable by the service user right now."""
    try:
        from docker_manager.docker_manager import status as _st
        return bool(_st().get("available"))
    except Exception:
        return False


def get_status() -> dict:
    """Return install status for every optional package this GUI manages."""
    return {
        "docker": {
            "installed": _is_installed("docker"),
            "usable": _docker_usable(),
            "label": "Docker",
            "description": "Container runtime used for plugin/container services.",
        },
        "megacmd": {
            "installed": _is_installed("mega-cmd"),
            "label": "MEGAcmd",
            "description": "MEGA's command-line client for MEGA cloud sync.",
        },
    }


def install_docker() -> tuple[bool, str]:
    ok, msg = _helper("install-docker", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("Docker installed" if ok else "Docker install failed")


def remove_docker() -> tuple[bool, str]:
    ok, msg = _helper("remove-docker", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("Docker removed" if ok else "Docker removal failed")


def install_megacmd() -> tuple[bool, str]:
    ok, msg = _helper("install-megacmd", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("MEGAcmd installed" if ok else "MEGAcmd install failed")


def remove_megacmd() -> tuple[bool, str]:
    ok, msg = _helper("remove-megacmd", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("MEGAcmd removed" if ok else "MEGAcmd removal failed")


def install_wifi_drivers() -> tuple[bool, str]:
    """Install/update the out-of-tree wireless adapter drivers (88x2bu,
    88XXau) and check the in-kernel one (mt7921u). Driver builds (git clone
    + dkms) can take a while, so use the same long timeout as package
    installs. All chipset detection/driver installation for Vision and any
    other plugin lives here in the base project -- plugins never do this
    themselves."""
    ok, msg = _helper("install-wifi-drivers", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("Wireless driver setup finished" if ok else "Wireless driver setup failed")


def repair_wifi_drivers() -> tuple[bool, str]:
    """Detect every wireless adapter and fix any that has no working driver
    (in-kernel driver unblocked/loaded first, DKMS only as a last resort), then
    verify nothing that worked before was broken. Same long timeout as installs."""
    ok, msg = _helper("install-wifi-drivers", "--repair", "--no-purge", timeout=_INSTALL_TIMEOUT)
    return ok, msg or ("Wireless driver repair finished" if ok else "Wireless driver repair failed")
