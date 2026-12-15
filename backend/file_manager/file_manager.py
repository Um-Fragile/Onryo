"""
Onryo - general filesystem browser (independent of MEGA).

Runs as the service user, so it can only see what that user can see. Browsing and
downloading are always available; changing anything (new folder / upload / delete)
is OFF until switched on (config `allow_write`). Paths are absolute and resolved.
"""
from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
from typing import Any

CONFIG_FILE = Path(os.environ.get("ONRYO_FILES_CONFIG", "/etc/onryo/files.json"))
MAX_UPLOAD_BYTES = int(os.environ.get("ONRYO_FILES_MAX_UPLOAD_MB", "2048")) * 1024 * 1024
MAX_LIST_ENTRIES = 2000
# Never deletable/writable even with writes enabled
_PROTECTED = ["/", "/etc", "/proc", "/sys", "/dev", "/boot", "/usr", "/bin", "/sbin", "/lib", "/lib64",
              "/run", "/root", "/var", "/opt", "/home", "/opt/onryo", "/etc/onryo"]


class FileError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def load_config() -> dict[str, Any]:
    cfg = {"allow_write": False}
    try:
        cfg.update(json.loads(CONFIG_FILE.read_text()))
    except FileNotFoundError:
        pass
    except Exception:
        pass
    cfg["allow_write"] = bool(cfg.get("allow_write"))
    return cfg


def set_allow_write(value: bool) -> dict[str, Any]:
    cfg = load_config()
    cfg["allow_write"] = bool(value)
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = CONFIG_FILE.with_name(CONFIG_FILE.name + ".tmp")
    tmp.write_text(json.dumps(cfg, indent=2))
    os.replace(tmp, CONFIG_FILE)
    return cfg


def _norm(raw: str) -> Path:
    if "\x00" in (raw or ""):
        raise FileError("Invalid path")
    raw = (raw or "/").strip() or "/"
    if not raw.startswith("/"):
        raw = "/" + raw
    return Path(os.path.normpath(raw))


def _need_write() -> None:
    if not load_config()["allow_write"]:
        raise FileError("Changes are disabled. Switch on 'Allow changes' in the Files page first.", 403)


def _safe_name(name: str) -> str:
    n = os.path.basename((name or "").replace("\\", "/"))
    if not n or n in (".", "..") or "\x00" in n or len(n.encode()) > 255:
        raise FileError(f"Invalid file name: {name!r}")
    return n


def list_dir(path: str = "/") -> dict[str, Any]:
    p = _norm(path)
    try:
        real = p.resolve()
    except OSError as exc:
        raise FileError(str(exc))
    if not real.exists():
        raise FileError("No such file or folder", 404)
    if not real.is_dir():
        raise FileError("Not a folder", 400)
    entries, truncated = [], False
    try:
        children = sorted(real.iterdir(), key=lambda c: (not c.is_dir(), c.name.lower()))
    except PermissionError:
        raise FileError("Permission denied (the onryo user cannot read this folder)", 403)
    for i, child in enumerate(children):
        if i >= MAX_LIST_ENTRIES:
            truncated = True
            break
        try:
            st = child.lstat()
            is_dir = child.is_dir()
        except OSError:
            continue
        entries.append({"name": child.name,
                        "type": "link" if child.is_symlink() and not is_dir else ("dir" if is_dir else "file"),
                        "size": None if is_dir else st.st_size, "mtime": int(st.st_mtime)})
    return {"path": str(real), "parent": str(real.parent) if real != Path("/") else None,
            "entries": entries, "truncated": truncated, "allow_write": load_config()["allow_write"]}


def make_dir(path: str, name: str) -> None:
    _need_write()
    parent = _norm(path).resolve()
    if not parent.is_dir():
        raise FileError("Not a folder")
    new = parent / _safe_name(name)
    if new.exists():
        raise FileError("Already exists", 409)
    new.mkdir()


def save_upload(path: str, filename: str, stream, overwrite: bool = False) -> dict[str, Any]:
    _need_write()
    parent = _norm(path).resolve()
    if not parent.is_dir():
        raise FileError("Upload target is not a folder")
    name = _safe_name(filename)
    dest = parent / name
    if dest.is_symlink():
        raise FileError("Refusing to write through a symlink")
    if dest.exists() and not overwrite:
        raise FileError(f"{name} already exists (tick 'overwrite' to replace it)", 409)
    if dest.is_dir():
        raise FileError(f"{name} is a folder", 409)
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
                    raise FileError(f"File exceeds the {MAX_UPLOAD_BYTES // 1024 // 1024} MB upload limit", 413)
                fh.write(chunk)
        os.replace(tmp, dest)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    return {"name": name, "size": written}


def file_for_download(path: str) -> Path:
    p = _norm(path).resolve()
    if not p.is_file():
        raise FileError("Only files can be downloaded")
    return p


def delete_path(path: str, recursive: bool = False) -> None:
    _need_write()
    p = _norm(path)
    if str(p) in _PROTECTED:
        raise FileError(f"{p} is protected and cannot be deleted")
    p = p.parent.resolve() / p.name           # resolve the parent only: a symlink is removed, never followed
    if str(p) in _PROTECTED:
        raise FileError(f"{p} is protected and cannot be deleted")
    if not (p.exists() or p.is_symlink()):
        raise FileError("No such file or folder", 404)
    if p.is_symlink() or p.is_file():
        p.unlink()
    elif p.is_dir():
        if any(p.iterdir()):
            if not recursive:
                raise FileError("Folder is not empty (confirm recursive delete)", 409)
            shutil.rmtree(p)
        else:
            p.rmdir()
    else:
        p.unlink()
