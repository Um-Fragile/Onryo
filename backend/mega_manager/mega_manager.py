"""
Onryo – MEGA sync manager (MEGAcmd).

Wraps MEGAcmd's `mega-*` commands (login/whoami/sync) and manages the files in
the configured local sync folder. MEGAcmd is what Onryo installs (see the
"Optional components" section); it is run as the unprivileged `onryo` user and
keeps its login session / sync list in that user's home (/opt/onryo).

Design rules:
  * Syncing is OFF until the operator turns it on (config `enabled`, default false).
  * Passwords are passed to `mega-login` once and never stored or logged by Onryo.
  * The file browser is confined to the sync folder: every path is resolved and
    must stay inside it (symlinks pointing outside are refused).
  * The MEGAcmd server runs as `onryo-megacmd.service` so syncs resume after a
    reboot; starting/stopping that unit goes through the privileged helper.
"""

from __future__ import annotations

import json
import logging
import os
import re
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any

logger = logging.getLogger("onryo.mega")

CONFIG_FILE = Path(os.environ.get("ONRYO_MEGA_CONFIG", "/etc/onryo/mega.json"))
HELPER_BIN = os.environ.get("ONRYO_HELPER", "/opt/onryo/backend/privileged_helper/helper.sh")
DEFAULT_SYNC_PATH = "/opt/onryo/mega"
MAX_UPLOAD_BYTES = int(os.environ.get("ONRYO_MEGA_MAX_UPLOAD_MB", "2048")) * 1024 * 1024
MAX_LIST_ENTRIES = 2000

# A sync root must never be (or contain) any of these.
_FORBIDDEN = [
    "/", "/etc", "/proc", "/sys", "/dev", "/boot", "/usr", "/bin", "/sbin", "/lib",
    "/lib64", "/run", "/root", "/var/lib", "/opt/onryo/backend", "/opt/onryo/frontend",
    "/opt/onryo/venv", "/opt/onryo/onryo.db", "/etc/onryo",
]


class MegaError(Exception):
    """Operator-facing error; `status` is the HTTP status the API should use."""

    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


# --------------------------------------------------------------------------- #
# config
# --------------------------------------------------------------------------- #
def load_config() -> dict[str, Any]:
    cfg = {"sync_path": DEFAULT_SYNC_PATH, "remote_path": "/", "enabled": False}
    try:
        cfg.update(json.loads(CONFIG_FILE.read_text()))
    except FileNotFoundError:
        pass
    except Exception as exc:
        logger.warning("Could not read %s (%s) - using defaults", CONFIG_FILE, exc)
    cfg["enabled"] = bool(cfg.get("enabled"))
    return cfg


def save_config(cfg: dict[str, Any]) -> None:
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = CONFIG_FILE.with_name(CONFIG_FILE.name + ".tmp")
    tmp.write_text(json.dumps(cfg, indent=2))
    os.replace(tmp, CONFIG_FILE)


def validate_sync_path(raw: str) -> Path:
    if not raw or "\x00" in raw or "\n" in raw:
        raise MegaError("Sync path is empty or invalid")
    p = Path(raw)
    if not p.is_absolute():
        raise MegaError("Sync path must be an absolute path (e.g. /opt/onryo/mega)")
    norm = os.path.normpath(str(p))
    if norm == "/":
        raise MegaError("The filesystem root cannot be a sync folder")
    for bad in _FORBIDDEN:
        if bad == "/":
            continue
        if norm == bad or norm.startswith(bad + "/"):
            raise MegaError(f"{norm} is a protected system location and cannot be a sync folder")
        if bad.startswith(norm + "/"):      # norm is an ancestor of a protected path (/, /opt, /var, ...)
            raise MegaError(f"{norm} contains a protected system location ({bad}) and cannot be a sync folder")
    return Path(norm)


def validate_remote_path(raw: str) -> str:
    raw = (raw or "/").strip()
    if not raw.startswith("/") or "\x00" in raw or "\n" in raw or ".." in raw.split("/"):
        raise MegaError("Remote path must start with '/' (e.g. / or /backup/onryo)")
    return os.path.normpath(raw) if raw != "/" else "/"


# --------------------------------------------------------------------------- #
# MEGAcmd plumbing
# --------------------------------------------------------------------------- #
def _bin(name: str) -> str | None:
    return shutil.which(name)


def installed() -> bool:
    return bool(_bin("mega-sync") and _bin("mega-login"))


def _mega(name: str, *args: str, timeout: int = 60) -> tuple[int, str]:
    exe = _bin(name)
    if not exe:
        raise MegaError("MEGAcmd is not installed (System page > Optional components)", 409)
    env = dict(os.environ)
    env.setdefault("HOME", "/opt/onryo")
    try:
        r = subprocess.run([exe, *args], capture_output=True, text=True, timeout=timeout, env=env)
    except subprocess.TimeoutExpired:
        raise MegaError(f"{name} timed out after {timeout}s (is the MEGAcmd server running?)", 504)
    return r.returncode, ((r.stdout or "") + (r.stderr or "")).strip()


def _helper(*args: str, timeout: int = 60) -> tuple[bool, str]:
    r = subprocess.run(["sudo", HELPER_BIN, *args], capture_output=True, text=True, timeout=timeout)
    return r.returncode == 0, (r.stderr.strip() or r.stdout.strip())


def server_active() -> bool:
    try:
        r = subprocess.run(["systemctl", "is-active", "onryo-megacmd.service"],
                           capture_output=True, text=True, timeout=5)
        return r.stdout.strip() == "active"
    except Exception:
        return False


def ensure_server() -> None:
    """Start the MEGAcmd server unit if it is not running (needed for login/sync)."""
    if server_active():
        return
    ok, msg = _helper("mega-service", "on")
    if not ok:
        raise MegaError(f"Could not start the MEGAcmd server: {msg}", 500)
    for _ in range(20):                 # give it a few seconds to open its socket
        if server_active():
            time.sleep(1.5)
            return
        time.sleep(0.5)


_EMAIL_RE = re.compile(r"e-?mail:\s*(\S+@\S+)", re.I)


def whoami() -> str | None:
    """Account e-mail when logged in, else None."""
    try:
        rc, out = _mega("mega-whoami", timeout=20)
    except MegaError:
        return None
    if rc != 0:
        return None
    m = _EMAIL_RE.search(out)
    return m.group(1) if m else (out.strip() or None)


# `mega-sync` listing. Columns are separated by 2+ spaces; the local and remote
# paths are the first two absolute-path columns, whatever the MEGAcmd version's
# extra columns (active/state/error/size...) are.
_SYNC_LINE = re.compile(r"^\s*(\S+)\s+(/\S.*?)\s{2,}(/\S*.*?)(?:\s{2,}(.*))?$")


def parse_sync_list(text: str) -> list[dict[str, Any]]:
    syncs = []
    for line in text.splitlines():
        m = _SYNC_LINE.match(line)
        if not m or m.group(1).upper() == "ID":
            continue
        extra = [c for c in re.split(r"\s{2,}", (m.group(4) or "").strip()) if c]
        syncs.append({
            "id": m.group(1),
            "local": m.group(2).strip(),
            "remote": m.group(3).strip(),
            "details": extra,
            "state": " / ".join(extra) if extra else "",
        })
    return syncs


def sync_listing() -> tuple[bool, str]:
    """(ok, raw text) of `mega-sync` - the raw text is kept so a failure can show what MEGAcmd really said."""
    try:
        rc, out = _mega("mega-sync", timeout=30)
    except MegaError as exc:
        return False, str(exc)
    return rc == 0, out


def list_syncs() -> list[dict[str, Any]]:
    ok, out = sync_listing()
    return parse_sync_list(out) if ok else []


def _same_path(a: str, b: str) -> bool:
    """Equal after normalising slashes and resolving symlinks (MEGAcmd lists the real path)."""
    na, nb = os.path.normpath(a), os.path.normpath(b)
    if na == nb:
        return True
    try:
        return os.path.realpath(a) == os.path.realpath(b)
    except OSError:
        return False


def find_sync(local: str, text: str | None = None) -> dict[str, Any] | None:
    """The sync for *local*, or None. Falls back to a plain text search when the listing
    format of this MEGAcmd version is not understood, so a working sync is never reported as off."""
    if text is None:
        ok, text = sync_listing()
        if not ok:
            return None
    for s in parse_sync_list(text):
        if _same_path(s["local"], local):
            return s
    for cand in {os.path.normpath(local), os.path.realpath(local)}:
        for line in text.splitlines():
            if cand and cand in line and not line.strip().upper().startswith("ID"):
                parts = line.split()
                return {"id": parts[0] if parts else "", "local": cand, "remote": "", "details": [], "state": "(listing format not recognised)"}
    return None


def _find_sync(local: str) -> dict[str, Any] | None:
    return find_sync(local)


# --------------------------------------------------------------------------- #
# status / account
# --------------------------------------------------------------------------- #
def status() -> dict[str, Any]:
    cfg = load_config()
    out: dict[str, Any] = {
        "installed": installed(),
        "config": cfg,
        "server_running": False,
        "logged_in": False,
        "email": None,
        "sync": None,
        "syncs": [],
        "path": _path_info(cfg["sync_path"]),
    }
    if not out["installed"]:
        return out
    out["server_running"] = server_active()
    if out["server_running"]:
        email = whoami()
        out["logged_in"] = bool(email)
        out["email"] = email
        if email:
            ok, raw = sync_listing()
            out["syncs"] = parse_sync_list(raw) if ok else []
            out["sync"] = find_sync(cfg["sync_path"], raw) if ok else None
            out["sync_raw"] = raw[-1500:]
            if not ok:
                out["sync_error"] = raw[-300:] or "mega-sync failed"
            elif cfg["enabled"] and out["sync"] is None:
                out["sync_error"] = "Sync is switched on, but MEGAcmd does not list a sync for this folder."
    out["sync_active"] = out["sync"] is not None
    return out


def _path_info(path: str) -> dict[str, Any]:
    p = Path(path)
    info = {"path": path, "exists": p.is_dir(), "writable": False, "free_gb": None}
    if info["exists"]:
        info["writable"] = os.access(p, os.W_OK | os.X_OK)
        try:
            info["free_gb"] = round(shutil.disk_usage(p).free / 1024 ** 3, 1)
        except OSError:
            pass
    return info


def login(email: str, password: str, auth_code: str | None = None) -> str:
    if not email or not password:
        raise MegaError("E-mail and password are required")
    if "\x00" in email + password or email.startswith("-"):
        raise MegaError("Invalid credentials")
    ensure_server()
    args = ["mega-login"]
    if auth_code:
        if not re.fullmatch(r"\d{6}", auth_code.strip()):
            raise MegaError("The 2FA code must be 6 digits")
        args.append(f"--auth-code={auth_code.strip()}")
    args += [email, password]
    rc, out = _mega(*args, timeout=90)
    # never echo the password back, whatever MEGAcmd printed
    out = out.replace(password, "***")
    if rc != 0:
        if "factor" in out.lower() or "auth" in out.lower() and "code" in out.lower():
            raise MegaError("This account uses 2-step verification: enter the 6-digit code too")
        raise MegaError(f"MEGA login failed: {out or 'unknown error'}", 401)
    return whoami() or email


def logout() -> None:
    cfg = load_config()
    if cfg["enabled"]:
        disable()
    if server_active():
        try:
            _mega("mega-logout", timeout=30)
        except MegaError:
            pass
    _helper("mega-service", "off")


# --------------------------------------------------------------------------- #
# enable / disable / configure
# --------------------------------------------------------------------------- #
def _ensure_dir(path: Path) -> None:
    try:
        path.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise MegaError(f"Cannot create {path}: {exc}", 400)
    if not os.access(path, os.W_OK | os.X_OK):
        raise MegaError(f"{path} is not writable by the onryo service user "
                        f"(fix: sudo chown -R onryo:onryo {path})", 400)


def _add_sync(local: str, remote: str) -> None:
    if remote != "/":
        _mega("mega-mkdir", "-p", remote, timeout=30)
    rc, out = _mega("mega-sync", local, remote, timeout=60)
    if rc != 0 and "already" not in out.lower():
        time.sleep(3)                       # right after login MEGAcmd can still be fetching the account: retry once
        rc, out = _mega("mega-sync", local, remote, timeout=60)
    if rc != 0 and "already" not in out.lower():
        raise MegaError(f"Could not start the sync: {out or 'unknown error'}", 500)
    # make sure it really shows up (the add can return before the sync is registered)
    last = out
    for _ in range(12):
        ok, listing = sync_listing()
        if ok and find_sync(local, listing):
            return
        last = listing or last
        time.sleep(1)
    raise MegaError("MEGAcmd accepted the sync but it does not appear in its sync list. "
                    f"What `mega-sync` says: {(last or '(nothing)').strip()[-400:]}", 500)


def _remove_sync(local: str) -> None:
    s = _find_sync(local)
    if not s:
        return
    rc, out = _mega("mega-sync", "-d", s["id"], timeout=60)
    if rc != 0:
        rc, out = _mega("mega-sync", "-d", local, timeout=60)     # older MEGAcmd: by path
        if rc != 0:
            raise MegaError(f"Could not stop the sync: {out}", 500)


def enable() -> dict[str, Any]:
    if not installed():
        raise MegaError("MEGAcmd is not installed (System page > Optional components)", 409)
    cfg = load_config()
    path = validate_sync_path(cfg["sync_path"])
    remote = validate_remote_path(cfg["remote_path"])
    ensure_server()
    if not whoami():
        raise MegaError("Not logged in to MEGA - log in first", 409)
    _ensure_dir(path)
    _add_sync(str(path), remote)
    cfg["enabled"] = True
    save_config(cfg)
    return status()


def disable() -> dict[str, Any]:
    cfg = load_config()
    if installed() and server_active() and whoami():
        _remove_sync(cfg["sync_path"])      # removes the sync only; files stay on disk
    cfg["enabled"] = False
    save_config(cfg)
    return status()


def configure(sync_path: str, remote_path: str) -> dict[str, Any]:
    new_path = validate_sync_path(sync_path)
    new_remote = validate_remote_path(remote_path)
    cfg = load_config()
    changed = (os.path.normpath(cfg["sync_path"]) != str(new_path)) or cfg["remote_path"] != new_remote
    _ensure_dir(new_path)
    if cfg["enabled"] and changed:
        # re-point the live sync: drop the old one, add the new one
        if installed() and server_active() and whoami():
            _remove_sync(cfg["sync_path"])
            _add_sync(str(new_path), new_remote)
    cfg["sync_path"], cfg["remote_path"] = str(new_path), new_remote
    save_config(cfg)
    return status()


# --------------------------------------------------------------------------- #
# files inside the sync folder
# --------------------------------------------------------------------------- #
def _root() -> Path:
    root = validate_sync_path(load_config()["sync_path"])
    if not root.is_dir():
        raise MegaError(f"Sync folder {root} does not exist yet - configure or enable sync first", 404)
    return root.resolve()


def _inside(root: Path, p: Path) -> bool:
    try:
        p.relative_to(root)
        return True
    except ValueError:
        return False


def _safe(rel: str, must_exist: bool = True) -> tuple[Path, Path]:
    """(root, resolved target) for a path relative to the sync folder."""
    if "\x00" in (rel or ""):
        raise MegaError("Invalid path")
    root = _root()
    target = (root / (rel or "").lstrip("/")).resolve()
    if not _inside(root, target):
        raise MegaError("Path is outside the sync folder", 400)
    if must_exist and not target.exists():
        raise MegaError("No such file or folder", 404)
    return root, target


def _safe_name(name: str) -> str:
    n = os.path.basename((name or "").replace("\\", "/"))
    if not n or n in (".", "..") or "\x00" in n or len(n.encode()) > 255:
        raise MegaError(f"Invalid file name: {name!r}")
    return n


def list_files(rel: str = "") -> dict[str, Any]:
    root, target = _safe(rel)
    if not target.is_dir():
        raise MegaError("Not a folder", 400)
    entries = []
    truncated = False
    for i, child in enumerate(sorted(target.iterdir(), key=lambda c: (not c.is_dir(), c.name.lower()))):
        if i >= MAX_LIST_ENTRIES:
            truncated = True
            break
        try:
            st = child.lstat()
        except OSError:
            continue
        is_link = child.is_symlink()
        entries.append({
            "name": child.name,
            "type": "link" if is_link else ("dir" if child.is_dir() else "file"),
            "size": None if child.is_dir() else st.st_size,
            "mtime": int(st.st_mtime),
        })
    rel_clean = str(target.relative_to(root)) if target != root else ""
    return {"path": "" if rel_clean == "." else rel_clean, "root": str(root),
            "entries": entries, "truncated": truncated}


def make_dir(rel: str, name: str) -> None:
    root, parent = _safe(rel)
    if not parent.is_dir():
        raise MegaError("Not a folder", 400)
    new = parent / _safe_name(name)
    if new.exists():
        raise MegaError("Already exists", 409)
    new.mkdir()


def save_upload(rel: str, filename: str, stream, overwrite: bool = False) -> dict[str, Any]:
    """Stream *stream* (file-like) into the folder *rel* under a sanitised name."""
    root, parent = _safe(rel)
    if not parent.is_dir():
        raise MegaError("Upload target is not a folder", 400)
    name = _safe_name(filename)
    dest = parent / name
    if dest.is_symlink():
        raise MegaError("Refusing to write through a symlink", 400)
    if dest.exists() and not overwrite:
        raise MegaError(f"{name} already exists (tick 'overwrite' to replace it)", 409)
    if dest.is_dir():
        raise MegaError(f"{name} is a folder", 409)
    tmp = parent / f".{name}.onryo-part"
    written = 0
    try:
        with open(tmp, "wb") as fh:
            while True:
                chunk = stream.read(1024 * 1024)
                if not chunk:
                    break
                written += len(chunk)
                if written > MAX_UPLOAD_BYTES:
                    raise MegaError(f"File exceeds the {MAX_UPLOAD_BYTES // 1024 // 1024} MB upload limit", 413)
                fh.write(chunk)
        os.replace(tmp, dest)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    return {"name": name, "size": written}


def file_for_download(rel: str) -> Path:
    _, target = _safe(rel)
    if not target.is_file():
        raise MegaError("Only files can be downloaded", 400)
    return target


def delete_path(rel: str, recursive: bool = False) -> None:
    """Delete a file/folder inside the sync folder (a symlink is removed, never followed)."""
    if not (rel or "").strip("/"):
        raise MegaError("Refusing to delete the sync folder itself", 400)
    root = _root()
    p = root / rel.lstrip("/")
    if not _inside(root, p.parent.resolve()) or p.name in ("", ".", ".."):
        raise MegaError("Path is outside the sync folder", 400)
    if not (p.exists() or p.is_symlink()):
        raise MegaError("No such file or folder", 404)
    if p.is_symlink() or p.is_file():
        p.unlink()
    elif p.is_dir():
        if any(p.iterdir()):
            if not recursive:
                raise MegaError("Folder is not empty (confirm recursive delete)", 409)
            shutil.rmtree(p)
        else:
            p.rmdir()
    else:
        p.unlink()
