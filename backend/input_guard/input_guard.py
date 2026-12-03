"""
Onryo – Input lockout guard.

Grabs keyboards / mice / touchpads with evdev EVIOCGRAB so nothing can type on
the physical console, and releases them again when the lockout should end.
Run as root by onryo-input-guard.service.

Config (/etc/onryo/input-lockout.json, re-read every cycle, so changes from the
web GUI apply without a restart):

  enabled                 bool  master switch (default true). While false the
                                daemon stays alive and idle, so switching it
                                back on works without restarting the service.
                                The lock is engaged ONLY while no external display
                                is connected. As soon as one is connected the
                                keyboard/mouse/touchpad are released; unplug it and
                                they are locked again.
  ignore_internal_displays bool  (default true) a laptop's built-in panel (eDP,
                                LVDS, DSI) reports "connected" even with the lid
                                shut, which would make "no display connected"
                                never true on a laptop used as a headless server.
  grab_all_input          bool  (default false) also grab non-keyboard/mouse
                                event devices. Left off so power/lid/sleep
                                buttons keep working (grabbing the lid switch
                                or power button breaks logind handling).
  grace_period_seconds    int   delay after service start before first lock.

Live state for diagnostics (read by `onryo -status`):
  /run/onryo-input-guard/state.json
"""

from __future__ import annotations

import json
import logging
import os
import re
import signal
import time
from pathlib import Path

logger = logging.getLogger("onryo.input_guard")
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)

CONFIG_FILE   = os.environ.get("ONRYO_LOCKOUT_CONFIG", "/etc/onryo/input-lockout.json")
STATE_FILE    = os.environ.get("ONRYO_LOCKOUT_STATE", "/run/onryo-input-guard/state.json")
DRM_DIR       = Path(os.environ.get("ONRYO_DRM_DIR", "/sys/class/drm"))
DEV_INPUT_DIR = Path(os.environ.get("ONRYO_DEV_INPUT", "/dev/input"))
SYS_INPUT_DIR = Path(os.environ.get("ONRYO_SYS_INPUT", "/sys/class/input"))
GRACE_DEFAULT = 5
POLL_SECONDS  = 2
EVIOCGRAB     = 0x40044590   # _IOW('E', 0x90, int)

# Held open file descriptors for grabbed devices: {path: fd}
_grabbed: dict[str, int] = {}
_names: dict[str, str] = {}

_INTERNAL_PANEL = re.compile(r"-(eDP|LVDS|DSI)-", re.I)


# --------------------------------------------------------------------------- #
# config
# --------------------------------------------------------------------------- #
def _load_config() -> dict:
    cfg = {
        "enabled": True,
        "ignore_internal_displays": True,
        "grab_all_input": False,
        "grace_period_seconds": GRACE_DEFAULT,
    }
    try:
        cfg.update(json.loads(Path(CONFIG_FILE).read_text()))
    except FileNotFoundError:
        pass
    except Exception as exc:                      # corrupt file: keep defaults
        logger.warning("Could not read %s (%s) – using defaults", CONFIG_FILE, exc)
    cfg.pop("mode", None)        # legacy key: an external display ALWAYS releases the lock
    return cfg


# --------------------------------------------------------------------------- #
# display detection
# --------------------------------------------------------------------------- #
def _display_connected(ignore_internal: bool = True) -> bool:
    """True if any (external, when ignore_internal) DRM connector is connected."""
    if not DRM_DIR.exists():
        return False
    for conn in DRM_DIR.iterdir():
        if "-" not in conn.name or not conn.name.startswith("card"):
            continue                              # skip 'card1', 'renderD128', 'version'
        if ignore_internal and _INTERNAL_PANEL.search(conn.name):
            continue
        status = conn / "status"
        try:
            if status.read_text().strip() == "connected":
                return True
        except OSError:
            pass
    return False


# --------------------------------------------------------------------------- #
# input device discovery
# --------------------------------------------------------------------------- #
def _cap_bits(path: Path) -> set[int]:
    """Parse a sysfs capability bitmap ('hex hex hex', most significant first)."""
    try:
        words = path.read_text().split()
    except OSError:
        return set()
    bits: set[int] = set()
    word_bits = 64 if os.uname().machine.endswith("64") else 32
    for i, w in enumerate(reversed(words)):
        try:
            v = int(w, 16)
        except ValueError:
            continue
        for b in range(word_bits):
            if v >> b & 1:
                bits.add(i * word_bits + b)
    return bits


def _device_kind(event_name: str) -> str | None:
    """'keyboard' | 'mouse' | 'touchpad' | None for /sys/class/input/<eventN>."""
    dev = SYS_INPUT_DIR / event_name / "device"
    key = _cap_bits(dev / "capabilities" / "key")
    rel = _cap_bits(dev / "capabilities" / "rel")
    absb = _cap_bits(dev / "capabilities" / "abs")
    if {16, 30, 28} <= key:                       # KEY_Q, KEY_A, KEY_ENTER
        return "keyboard"
    if {0, 1} <= rel and 272 in key:              # REL_X, REL_Y, BTN_LEFT
        return "mouse"
    if {0, 1} <= absb and (325 in key or 330 in key):   # BTN_TOOL_FINGER / BTN_TOUCH
        return "touchpad"
    return None


def _device_name(event_name: str) -> str:
    try:
        return (SYS_INPUT_DIR / event_name / "device" / "name").read_text().strip()
    except OSError:
        return event_name


def _input_devices(grab_all: bool = False) -> dict[str, str]:
    """{/dev/input/eventN: 'name (kind)'} for the devices to lock."""
    out: dict[str, str] = {}
    for node in sorted(DEV_INPUT_DIR.glob("event*")):
        kind = "any" if grab_all else _device_kind(node.name)
        if kind:
            out[str(node)] = f"{_device_name(node.name)} ({kind})"
    return out


# --------------------------------------------------------------------------- #
# grab / release
# --------------------------------------------------------------------------- #
def _grab_all(grab_all: bool = False) -> None:
    """Grab every matching device not already grabbed; forget vanished ones.
    Safe to call every cycle, so devices hot-plugged while locked get grabbed."""
    import fcntl
    present = _input_devices(grab_all)
    for dev_path in list(_grabbed):
        if dev_path not in present:               # unplugged
            try:
                os.close(_grabbed[dev_path])
            except OSError:
                pass
            del _grabbed[dev_path]
            _names.pop(dev_path, None)
            logger.info("Device gone: %s", dev_path)
    for dev_path, label in present.items():
        if dev_path in _grabbed:
            continue
        try:
            fd = os.open(dev_path, os.O_RDWR | os.O_NONBLOCK)
        except OSError as exc:
            logger.warning("Could not open %s (%s): %s", dev_path, label, exc)
            continue
        try:
            fcntl.ioctl(fd, EVIOCGRAB, 1)
        except OSError as exc:
            os.close(fd)
            logger.warning("Could not grab %s (%s): %s", dev_path, label, exc)
            continue
        _grabbed[dev_path] = fd
        _names[dev_path] = label
        logger.info("Grabbed %s – %s", dev_path, label)


def _release_all() -> None:
    import fcntl
    for dev_path, fd in list(_grabbed.items()):
        try:
            fcntl.ioctl(fd, EVIOCGRAB, 0)
            logger.info("Released %s", dev_path)
        except OSError as exc:
            logger.warning("Could not release %s: %s", dev_path, exc)
        finally:
            try:
                os.close(fd)
            except OSError:
                pass
            _grabbed.pop(dev_path, None)
            _names.pop(dev_path, None)


# --------------------------------------------------------------------------- #
# state file (for `onryo -status`)
# --------------------------------------------------------------------------- #
_last_state: str = ""


def _write_state(cfg: dict, locked: bool, display: bool, note: str = "") -> None:
    global _last_state
    state = {
        "enabled": bool(cfg.get("enabled", True)),
        "locked": locked,
        "display_connected": display,
        "ignore_internal_displays": bool(cfg.get("ignore_internal_displays", True)),
        "grabbed": [f"{p}: {n}" for p, n in sorted(_names.items())],
        "note": note,
        "pid": os.getpid(),
    }
    blob = json.dumps(state, sort_keys=True)
    if blob == _last_state:
        return
    _last_state = blob
    try:
        p = Path(STATE_FILE)
        p.parent.mkdir(parents=True, exist_ok=True)
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_text(json.dumps({**state, "updated": int(time.time())}, indent=2))
        os.chmod(tmp, 0o644)
        os.replace(tmp, p)
    except OSError as exc:
        logger.debug("state file not written: %s", exc)


# --------------------------------------------------------------------------- #
# main loop
# --------------------------------------------------------------------------- #
def _should_lock(cfg: dict) -> tuple[bool, bool]:
    """(lock?, display_connected)"""
    display = _display_connected(bool(cfg.get("ignore_internal_displays", True)))
    if not cfg.get("enabled", True):
        return False, display
    return (not display), display


def run() -> None:
    def _handle_term(sig, frame):
        logger.info("Signal %s received – releasing all grabs and exiting", sig)
        _release_all()
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _handle_term)
    signal.signal(signal.SIGINT,  _handle_term)
    # udev/DRM hotplug nudges us with SIGUSR1; the default action would KILL the
    # daemon, so swallow it (the 2-second poll re-evaluates anyway).
    signal.signal(signal.SIGUSR1, lambda *_: None)

    cfg = _load_config()
    grace = int(cfg.get("grace_period_seconds", GRACE_DEFAULT))
    logger.info("Input guard started (enabled=%s ignore_internal_displays=%s grace=%ds)",
                cfg["enabled"], cfg["ignore_internal_displays"], grace)
    _write_state(cfg, False, _display_connected(cfg["ignore_internal_displays"]),
                 f"grace period ({grace}s)")
    time.sleep(grace)

    locked = False
    try:
        while True:
            cfg = _load_config()
            want_lock, display = _should_lock(cfg)

            if want_lock:
                if not locked:
                    logger.info("Engaging input lockout (no external display detected)")
                _grab_all(bool(cfg.get("grab_all_input", False)))
                locked = True
                note = "" if _grabbed else "locked, but no keyboard/mouse devices were grabbed (see log)"
            else:
                if locked:
                    why = ("disabled in config" if not cfg.get("enabled", True)
                           else "external display connected")
                    logger.info("Releasing input lockout (%s)", why)
                    _release_all()
                    locked = False
                note = ("disabled in config" if not cfg.get("enabled", True)
                        else "external display connected" if display else "")
            _write_state(cfg, locked, display, note)
            time.sleep(POLL_SECONDS)
    finally:
        _release_all()


if __name__ == "__main__":
    run()
