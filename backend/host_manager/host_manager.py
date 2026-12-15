"""
Onryo - host power + OS update (System page).

Everything privileged goes through the sudo helper (`host-power`, `host-update`).
Both are OFF until the operator switches on "Allow power & update actions"
(config `allow_actions`, default false) - the API refuses with 403 otherwise.
"""
from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path
from typing import Any

CONFIG_FILE = Path(os.environ.get("ONRYO_HOST_CONFIG", "/etc/onryo/host.json"))
HELPER_BIN = os.environ.get("ONRYO_HELPER", "/opt/onryo/backend/privileged_helper/helper.sh")
UPDATE_LOG = Path(os.environ.get("ONRYO_HOST_UPDATE_LOG", "/var/log/onryo/host-update.log"))
UPDATE_UNIT = "onryo-host-update"
REBOOT_REQUIRED = Path("/var/run/reboot-required")


class HostError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def load_config() -> dict[str, Any]:
    cfg = {"allow_actions": False}
    try:
        cfg.update(json.loads(CONFIG_FILE.read_text()))
    except Exception:
        pass
    cfg["allow_actions"] = bool(cfg.get("allow_actions"))
    return cfg


def set_allow_actions(value: bool) -> dict[str, Any]:
    cfg = load_config()
    cfg["allow_actions"] = bool(value)
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = CONFIG_FILE.with_name(CONFIG_FILE.name + ".tmp")
    tmp.write_text(json.dumps(cfg, indent=2))
    os.replace(tmp, CONFIG_FILE)
    return cfg


def _need_enabled() -> None:
    if not load_config()["allow_actions"]:
        raise HostError("Power and update actions are disabled. Switch on 'Allow power & update actions' first.", 403)


def _helper(*args: str, timeout: int = 30) -> str:
    try:
        r = subprocess.run(["sudo", HELPER_BIN, *args], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise HostError("The helper timed out", 504)
    except OSError as exc:
        raise HostError(f"Could not run the privileged helper: {exc}", 500)
    if r.returncode != 0:
        raise HostError((r.stderr.strip() or r.stdout.strip() or "helper failed")[-400:], 500)
    return r.stdout.strip()


def power(action: str) -> None:
    """Schedule a reboot/poweroff a few seconds out so the HTTP response can be delivered first."""
    if action not in ("reboot", "poweroff"):
        raise HostError("Action must be 'reboot' or 'poweroff'")
    _need_enabled()
    _helper("host-power", action)


def start_update() -> None:
    _need_enabled()
    if update_running():
        raise HostError("An update is already running", 409)
    _helper("host-update")


def update_running() -> bool:
    try:
        r = subprocess.run(["systemctl", "is-active", UPDATE_UNIT], capture_output=True, text=True, timeout=10)
        return r.stdout.strip() in ("active", "activating")
    except Exception:
        return False


def update_status(tail: int = 60) -> dict[str, Any]:
    lines: list[str] = []
    try:
        with open(UPDATE_LOG, "rb") as fh:
            fh.seek(0, 2)
            fh.seek(max(0, fh.tell() - 64 * 1024))
            lines = fh.read().decode("utf-8", "replace").splitlines()[-tail:]
    except OSError:
        pass
    result = None
    for ln in reversed(lines):
        if ln.startswith("== update finished"):
            result = ln
            break
    return {"running": update_running(), "log": "\n".join(lines), "result": result,
            "reboot_required": REBOOT_REQUIRED.exists()}


def info() -> dict[str, Any]:
    return {**load_config(), **update_status(tail=40)}
