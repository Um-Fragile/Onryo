"""
Onryo – REST + WebSocket API (FastAPI).
Serves the frontend SPA and all backend operations.
Runs as the non-root 'onryo' user on port 8080.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import sys
from pathlib import Path

from fastapi import FastAPI, HTTPException, WebSocket, WebSocketDisconnect, Depends, Request, UploadFile, File
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from db.database import get_db, log_event, init_db
from scanner.scanner import run_scan
from service_manager.service_manager import (
    enable_service, disable_service, start_service, stop_service,
    service_status, write_unit, restart_service,
)
from network_manager.network_manager import (
    list_adapters, set_role, bridge_add, bridge_remove,
    list_bridge_members, bridge_status, load_wifi_networks, add_wifi_network, remove_wifi_network,
    discover_adapters, discover_and_autofill, set_friendly_name,
    detect_missing_drivers,
)
from network_manager.ap_manager import APManager, DEFAULT_NET
from pentest_net import pentest_net as _pt
from vpn_manager import vpn_manager as _vpn
from mgmt_ap import mgmt_ap as _mgmt
from docker_manager.docker_manager import (
    list_containers, start_container, stop_container,
    restart_container, remove_container, container_logs, pull_image, list_images,
    status as docker_status, get_client as docker_get_client)
from mega_manager import mega_manager as mega
from file_manager import file_manager as fsm
from host_manager import host_manager as host
from package_manager.package_manager import (
    get_status as pkg_get_status,
    install_docker, remove_docker, install_megacmd, remove_megacmd,
    install_wifi_drivers, repair_wifi_drivers,
)
from auth.auth import (
    router as auth_router, require_auth, verify_ws_token, request_token,
    _verify_token, _AUTH_ENABLED, _OPEN_API_PATHS,
)
from system_resources.resources import get_all as get_system_info, get_top_processes as get_process_list

logger = logging.getLogger("onryo.api")
logging.basicConfig(level=logging.INFO)

FRONTEND_DIR = os.environ.get("ONRYO_FRONTEND", "/opt/onryo/frontend")

app = FastAPI(title="Onryo", version="1.0.0")


@app.middleware("http")
async def _revalidate_static(request: Request, call_next):
    """The GUI has no build step / hashed filenames: make browsers revalidate JS/CSS/HTML on every load
    so an update is never masked by a stale cached copy."""
    response = await call_next(request)
    if request.url.path == "/" or request.url.path.startswith("/static/"):
        response.headers["Cache-Control"] = "no-cache"
    return response


app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)
app.include_router(auth_router)


@app.middleware("http")
async def auth_gate(request: Request, call_next):
    """Require a valid token for every /api/* route except the open ones
    (login). Static files, the SPA, and /docs are left open; WebSocket
    endpoints authenticate themselves. Controlled by ONRYO_AUTH_ENABLED."""
    path = request.url.path
    if (
        not _AUTH_ENABLED
        or request.method == "OPTIONS"            # CORS preflight
        or not path.startswith("/api/")
        or path in _OPEN_API_PATHS
    ):
        return await call_next(request)

    token = request_token(request)
    if not token or not _verify_token(token):
        return JSONResponse(
            {"detail": "Not authenticated"},
            status_code=401,
            headers={"WWW-Authenticate": "Bearer"},
        )
    return await call_next(request)


@app.on_event("startup")
async def startup():
    init_db()
    run_scan()
    asyncio.create_task(_vpn_watchdog())


async def _vpn_watchdog():
    """Keeps the uplink VPN matched to whichever adapter carries the default route (it can change
    when a link drops or comes up). Does nothing - one small file read - while the VPN is off."""
    await asyncio.sleep(10)
    while True:
        try:
            await asyncio.to_thread(_vpn.reconcile_uplink)
        except Exception as exc:            # noqa: BLE001
            logger.warning("VPN watchdog: %s", exc)
        await asyncio.sleep(15)


# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------

def _live_status(svc: dict) -> str:
    try:
        return service_status(svc["name"], svc.get("path"), svc.get("type"))
    except Exception:
        return svc.get("status") or "unknown"


@app.get("/api/services")
def get_services():
    """Services with their LIVE status (systemd unit state, or the containers'
    state for Docker services) -- not the stale value cached at scan time."""
    with get_db() as db:
        rows = db.execute(
            "SELECT * FROM services ORDER BY type, name"
        ).fetchall()
        out = []
        for r in rows:
            svc = dict(r)
            if svc["status"] != "missing":
                live = _live_status(svc)
                if live != svc["status"]:
                    db.execute("UPDATE services SET status=? WHERE id=?", (live, svc["id"]))
                    svc["status"] = live
            out.append(svc)
        return out


@app.get("/api/services/{service_id}")
def get_service(service_id: int):
    with get_db() as db:
        row = db.execute("SELECT * FROM services WHERE id=?", (service_id,)).fetchone()
        if not row:
            raise HTTPException(404, "Service not found")
        return dict(row)


class ToggleRequest(BaseModel):
    enabled: bool


@app.post("/api/services/{service_id}/toggle")
def toggle_service(service_id: int, body: ToggleRequest):
    with get_db() as db:
        row = db.execute("SELECT * FROM services WHERE id=?", (service_id,)).fetchone()
        if not row:
            raise HTTPException(404, "Service not found")
        svc = dict(row)

    # Do the privileged work FIRST and only record the new state if it worked;
    # previously the DB flipped to enabled even when systemd refused, leaving the
    # toggle and reality out of step with no error shown.
    try:
        if body.enabled:
            write_unit(svc["name"], svc["path"], svc["entrypoint"], svc["log_location"], svc["type"])
            enable_service(svc["name"])
        else:
            disable_service(svc["name"])
    except RuntimeError as exc:
        raise HTTPException(500, str(exc))

    with get_db() as db:
        db.execute("UPDATE services SET enabled=? WHERE id=?", (int(body.enabled), service_id))
        log_event("start" if body.enabled else "stop", svc["name"], service_id, db=db)
    return {"ok": True, "status": _live_status(svc)}


@app.post("/api/services/{service_id}/restart")
def restart_service_endpoint(service_id: int):
    """Restart a service (re-writes its unit first). For the Minecraft stack this
    re-reads settings.yaml and recreates the container with the new values."""
    with get_db() as db:
        row = db.execute("SELECT * FROM services WHERE id=?", (service_id,)).fetchone()
        if not row:
            raise HTTPException(404, "Service not found")
        svc = dict(row)
    if not svc["enabled"]:
        raise HTTPException(409, "Service is disabled - enable it first")
    try:
        write_unit(svc["name"], svc["path"], svc["entrypoint"], svc["log_location"], svc["type"])
        restart_service(svc["name"])
    except RuntimeError as exc:
        raise HTTPException(500, str(exc))
    log_event("start", f"Restarted {svc['name']}", service_id)
    return {"ok": True, "status": _live_status(svc)}


@app.get("/api/services/{service_id}/status")
def get_service_status(service_id: int):
    with get_db() as db:
        row = db.execute("SELECT name, path, type FROM services WHERE id=?", (service_id,)).fetchone()
        if not row:
            raise HTTPException(404)
        status = service_status(row["name"], row["path"], row["type"])
        db.execute("UPDATE services SET status=? WHERE id=?", (status, service_id))
        return {"status": status}


# ---------------------------------------------------------------------------
# Settings editor
# ---------------------------------------------------------------------------

def _settings_path(row) -> Path | None:
    """Absolute settings file of a service. info.json gives a path RELATIVE to
    the service directory ('settings.yaml'); resolving it against the process
    CWD (as was done before) pointed at /opt/onryo/settings.yaml, so the editor
    showed nothing and Save wrote the wrong file. Must stay inside the service dir."""
    sf = (row["settings_file"] or "").strip()
    if not sf:
        return None
    base = Path(row["path"]).resolve()
    p = (base / sf).resolve() if not Path(sf).is_absolute() else Path(sf).resolve()
    try:
        p.relative_to(base)
    except ValueError:
        raise HTTPException(400, "settings_file must be inside the service directory")
    return p


@app.get("/api/services/{service_id}/settings")
def get_settings(service_id: int):
    with get_db() as db:
        row = db.execute("SELECT path, settings_file FROM services WHERE id=?", (service_id,)).fetchone()
    if not row:
        raise HTTPException(404, "Service not found")
    sf = _settings_path(row)
    if sf is None:
        return {"raw": "", "format": "unknown"}
    fmt = sf.suffix.lstrip(".") or "text"
    if not sf.exists():
        return {"raw": "", "format": fmt, "path": str(sf), "exists": False}
    return {"raw": sf.read_text(), "format": fmt, "path": str(sf), "exists": True}


class SettingsSaveRequest(BaseModel):
    content: str


@app.post("/api/services/{service_id}/settings")
def save_settings(service_id: int, body: SettingsSaveRequest):
    with get_db() as db:
        row = db.execute("SELECT path, settings_file, name FROM services WHERE id=?", (service_id,)).fetchone()
    if not row or not row["settings_file"]:
        raise HTTPException(400, "No settings file defined for this service")
    sf = _settings_path(row)
    # Refuse content that would break the service on its next (re)start.
    try:
        if sf.suffix.lower() in (".yaml", ".yml"):
            import yaml
            yaml.safe_load(body.content)
        elif sf.suffix.lower() == ".json":
            json.loads(body.content)
    except Exception as exc:
        raise HTTPException(400, f"Invalid {sf.suffix.lstrip('.').upper()}: {exc}")
    backup = sf.with_suffix(sf.suffix + ".bak")
    try:
        if sf.exists():
            sf.replace(backup)
        sf.write_text(body.content)
    except Exception as exc:
        if backup.exists() and not sf.exists():
            backup.replace(sf)
        raise HTTPException(500, f"Failed to write {sf}: {exc}")
    log_event("settings", f"Saved settings for {row['name']}", service_id)
    return {"ok": True, "path": str(sf)}


# ---------------------------------------------------------------------------
# Scanner
# ---------------------------------------------------------------------------

@app.post("/api/scan")
def trigger_scan():
    count = run_scan()
    return {"discovered": count}


# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------

@app.get("/api/network/adapters")
def network_adapters():
    return list_adapters()


@app.get("/api/network/missing-drivers")
def network_missing_drivers():
    """USB wireless adapters this install KNOWS about (TP-Link Archer T3U/
    Nano, ALFA AWUS036ACH/AC, ALFA AWUS036AXML) that are plugged in but have
    no kernel module bound -- the #1 cause of an adapter never showing up
    in 'Discover Devices'. Fix is driver_setup.sh / the install-drivers
    endpoint below."""
    return {"missing_drivers": detect_missing_drivers()}


@app.post("/api/network/install-drivers")
async def network_install_drivers(_token: str = Depends(require_auth)):
    """Install/update the out-of-tree wireless drivers (88x2bu, 88XXau) and
    check mt7921u kernel/firmware support. This is the ONLY place in Onryo
    (base project, not a plugin) that installs wireless adapter drivers."""
    ok, msg = install_wifi_drivers()
    if not ok:
        raise HTTPException(500, msg)
    return {"ok": True, "message": msg}


@app.post("/api/network/repair-drivers")
async def network_repair_drivers(_token: str = Depends(require_auth)):
    """Detect wireless adapters and repair any without a working driver."""
    ok, msg = repair_wifi_drivers()
    if not ok:
        raise HTTPException(500, msg)
    return {"ok": True, "message": msg}


@app.post("/api/network/discover")
def network_discover(assign_roles: bool = False):
    """
    Enumerate every physical adapter, assign a default friendly name to
    any adapter that doesn't have one yet, and (optionally) auto-assign
    suggested roles to unassigned *wireless* adapters only. Ethernet
    adapters are never auto-assigned a role here -- they stay
    'unassigned' until the operator configures them explicitly, since
    this deployment is wireless-first.
    """
    adapters = discover_and_autofill(assign_roles=assign_roles)
    return {"adapters": adapters}


class FriendlyNameRequest(BaseModel):
    mac: str
    name: str


@app.post("/api/network/name")
def api_set_friendly_name(body: FriendlyNameRequest):
    set_friendly_name(body.mac, body.name)
    return {"ok": True}


class RoleRequest(BaseModel):
    mac: str
    role: str


@app.post("/api/network/role")
def assign_role(body: RoleRequest):
    try:
        set_role(body.mac, body.role)
        return {"ok": True}
    except (ValueError, PermissionError) as exc:
        raise HTTPException(400, str(exc))


class BridgeRequest(BaseModel):
    iface: str
    bridge: str = "br0"


@app.post("/api/network/bridge/add")
def api_bridge_add(body: BridgeRequest):
    try:
        bridge_add(body.iface, body.bridge)
        return {"ok": True}
    except PermissionError as exc:
        raise HTTPException(403, str(exc))
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except RuntimeError as exc:           # the helper's reason (e.g. "Wi-Fi client mode cannot be bridged")
        raise HTTPException(400, str(exc).split("[helper]")[-1].strip() or str(exc))


@app.post("/api/network/bridge/remove")
def api_bridge_remove(body: BridgeRequest):
    try:
        bridge_remove(body.iface, body.bridge)
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except RuntimeError as exc:
        raise HTTPException(400, str(exc).split("[helper]")[-1].strip() or str(exc))
    return {"ok": True}


@app.get("/api/network/bridge")
def api_bridge_members():
    st = bridge_status()
    return {"members": [m["name"] for m in st["members"]], "details": st["members"],
            "exists": st["exists"], "bridge": st["bridge"], "saved": st["saved"]}


@app.get("/api/network/wifi")
def api_wifi_list():
    networks = load_wifi_networks()
    # Redact PSKs from the response
    return [{"ssid": n["ssid"], "priority": n.get("priority", 0), "enabled": n.get("enabled", True)}
            for n in networks]


class WifiAddRequest(BaseModel):
    ssid: str
    psk: str
    priority: int = 0


@app.post("/api/network/wifi")
def api_wifi_add(body: WifiAddRequest):
    add_wifi_network(body.ssid, body.psk, body.priority)
    return {"ok": True}


@app.delete("/api/network/wifi/{ssid}")
def api_wifi_remove(ssid: str):
    remove_wifi_network(ssid)
    return {"ok": True}


# ---------------------------------------------------------------------------
# Docker
# ---------------------------------------------------------------------------

def _docker(fn, *args, **kwargs):
    """Run a docker_manager call and map failures to clean HTTP errors:
    daemon/SDK/permission problems -> 503 with an actionable message,
    unknown container/image -> 404, other daemon API errors -> 502."""
    try:
        return fn(*args, **kwargs)
    except RuntimeError as exc:
        raise HTTPException(503, str(exc))
    except Exception as exc:
        try:
            import docker.errors as _de
        except ImportError:
            raise
        if isinstance(exc, _de.NotFound):
            raise HTTPException(404, str(exc))
        if isinstance(exc, _de.DockerException):
            raise HTTPException(502, f"Docker error: {exc}")
        raise


@app.get("/api/docker/status")
async def api_docker_status(_token: str = Depends(require_auth)):
    """Live Docker health (SDK, binary, socket, daemon reachable, error hint)."""
    return docker_status()


@app.get("/api/docker/containers")
def api_containers(all: bool = True):
    return _docker(list_containers, all=all)


@app.post("/api/docker/containers/{name}/start")
def api_container_start(name: str):
    _docker(start_container, name)
    return {"ok": True}


@app.post("/api/docker/containers/{name}/stop")
def api_container_stop(name: str):
    _docker(stop_container, name)
    return {"ok": True}


@app.post("/api/docker/containers/{name}/restart")
def api_container_restart(name: str):
    _docker(restart_container, name)
    return {"ok": True}


@app.get("/api/docker/containers/{name}/logs")
def api_container_logs(name: str, tail: int = 200):
    return {"logs": _docker(container_logs, name, tail)}


@app.get("/api/docker/images")
def api_images():
    return _docker(list_images)


class PullRequest(BaseModel):
    image: str


@app.post("/api/docker/images/pull")
def api_pull(body: PullRequest):
    return _docker(pull_image, body.image)


# ---------------------------------------------------------------------------
# MEGA sync (MEGAcmd) - configure, enable/disable, manage the synced files
# ---------------------------------------------------------------------------

def _mega(fn, *args, **kwargs):
    """Run a mega_manager call, mapping MegaError to its HTTP status."""
    try:
        return fn(*args, **kwargs)
    except mega.MegaError as exc:
        raise HTTPException(exc.status, str(exc))
    except OSError as exc:
        raise HTTPException(500, f"File system error: {exc}")


@app.get("/api/mega/status")
def api_mega_status(_token: str = Depends(require_auth)):
    return _mega(mega.status)


class MegaLoginRequest(BaseModel):
    email: str
    password: str
    auth_code: str | None = None


@app.post("/api/mega/login")
def api_mega_login(body: MegaLoginRequest, _token: str = Depends(require_auth)):
    email = _mega(mega.login, body.email, body.password, body.auth_code)
    log_event("system", f"Logged in to MEGA as {email}")
    return {"ok": True, "email": email}


@app.post("/api/mega/logout")
def api_mega_logout(_token: str = Depends(require_auth)):
    _mega(mega.logout)
    log_event("system", "Logged out of MEGA (sync disabled)")
    return {"ok": True}


class MegaConfigRequest(BaseModel):
    sync_path: str
    remote_path: str = "/"


@app.post("/api/mega/config")
def api_mega_config(body: MegaConfigRequest, _token: str = Depends(require_auth)):
    st = _mega(mega.configure, body.sync_path, body.remote_path)
    log_event("system", f"MEGA sync folder set to {st['config']['sync_path']} <-> {st['config']['remote_path']}")
    return st


class MegaEnabledRequest(BaseModel):
    enabled: bool


@app.post("/api/mega/enabled")
def api_mega_enabled(body: MegaEnabledRequest, _token: str = Depends(require_auth)):
    st = _mega(mega.enable if body.enabled else mega.disable)
    log_event("start" if body.enabled else "stop", "MEGA sync")
    return st


@app.get("/api/mega/files")
def api_mega_files(path: str = "", _token: str = Depends(require_auth)):
    return _mega(mega.list_files, path)


class MegaMkdirRequest(BaseModel):
    path: str = ""
    name: str


@app.post("/api/mega/files/mkdir")
def api_mega_mkdir(body: MegaMkdirRequest, _token: str = Depends(require_auth)):
    _mega(mega.make_dir, body.path, body.name)
    return {"ok": True}


@app.post("/api/mega/files/upload")
def api_mega_upload(path: str = "", overwrite: bool = False, files: list[UploadFile] = File(...),
                    _token: str = Depends(require_auth)):
    done = []
    for f in files:
        done.append(_mega(mega.save_upload, path, f.filename or "", f.file, overwrite))
    log_event("system", f"MEGA folder: uploaded {len(done)} file(s) to /{path}")
    return {"ok": True, "uploaded": done}


@app.get("/api/mega/files/download")
def api_mega_download(path: str, _token: str = Depends(require_auth)):
    f = _mega(mega.file_for_download, path)
    return FileResponse(str(f), filename=f.name)


@app.delete("/api/mega/files")
def api_mega_delete(path: str, recursive: bool = False, _token: str = Depends(require_auth)):
    _mega(mega.delete_path, path, recursive)
    log_event("system", f"MEGA folder: deleted /{path}")
    return {"ok": True}


# ---------------------------------------------------------------------------
# Filesystem browser (independent of MEGA; changes are opt-in)
# ---------------------------------------------------------------------------

def _fs(fn, *args, **kwargs):
    try:
        return fn(*args, **kwargs)
    except fsm.FileError as exc:
        raise HTTPException(exc.status, str(exc))
    except PermissionError as exc:
        raise HTTPException(403, f"Permission denied: {exc.filename or ''}")
    except OSError as exc:
        raise HTTPException(500, f"File system error: {exc}")


@app.get("/api/files")
def api_fs_list(path: str = "/", _token: str = Depends(require_auth)):
    return _fs(fsm.list_dir, path)


@app.get("/api/files/config")
def api_fs_config(_token: str = Depends(require_auth)):
    return fsm.load_config()


class FsConfigRequest(BaseModel):
    allow_write: bool


@app.post("/api/files/config")
def api_fs_set_config(body: FsConfigRequest, _token: str = Depends(require_auth)):
    cfg = _fs(fsm.set_allow_write, body.allow_write)
    log_event("system", f"Filesystem browser changes {'enabled' if body.allow_write else 'disabled'}")
    return cfg


class FsMkdirRequest(BaseModel):
    path: str = "/"
    name: str


@app.post("/api/files/mkdir")
def api_fs_mkdir(body: FsMkdirRequest, _token: str = Depends(require_auth)):
    _fs(fsm.make_dir, body.path, body.name)
    return {"ok": True}


@app.post("/api/files/upload")
def api_fs_upload(path: str = "/", overwrite: bool = False, files: list[UploadFile] = File(...),
                  _token: str = Depends(require_auth)):
    done = [_fs(fsm.save_upload, path, f.filename or "", f.file, overwrite) for f in files]
    log_event("system", f"Files: uploaded {len(done)} file(s) to {path}")
    return {"ok": True, "uploaded": done}


@app.get("/api/files/download")
def api_fs_download(path: str, _token: str = Depends(require_auth)):
    f = _fs(fsm.file_for_download, path)
    return FileResponse(str(f), filename=f.name)


@app.delete("/api/files")
def api_fs_delete(path: str, recursive: bool = False, _token: str = Depends(require_auth)):
    _fs(fsm.delete_path, path, recursive)
    log_event("system", f"Files: deleted {path}")
    return {"ok": True}


# ---------------------------------------------------------------------------
# Host power + OS update (opt-in)
# ---------------------------------------------------------------------------

def _host(fn, *args, **kwargs):
    try:
        return fn(*args, **kwargs)
    except host.HostError as exc:
        raise HTTPException(exc.status, str(exc))
    except OSError as exc:
        raise HTTPException(500, f"File system error: {exc}")


@app.get("/api/system/host")
def api_host_info(_token: str = Depends(require_auth)):
    return _host(host.info)


class HostConfigRequest(BaseModel):
    allow_actions: bool


@app.post("/api/system/host/config")
def api_host_config(body: HostConfigRequest, _token: str = Depends(require_auth)):
    cfg = _host(host.set_allow_actions, body.allow_actions)
    log_event("system", f"Host power/update actions {'enabled' if body.allow_actions else 'disabled'}")
    return cfg


class HostPowerRequest(BaseModel):
    action: str          # "reboot" | "poweroff"


@app.post("/api/system/host/power")
def api_host_power(body: HostPowerRequest, _token: str = Depends(require_auth)):
    _host(host.power, body.action)
    log_event("system", f"Host {body.action} requested from the GUI")
    return {"ok": True, "action": body.action}


@app.post("/api/system/host/update")
def api_host_update(_token: str = Depends(require_auth)):
    _host(host.start_update)
    log_event("system", "Host OS update started from the GUI")
    return {"ok": True}


@app.get("/api/system/host/update")
def api_host_update_status(_token: str = Depends(require_auth)):
    return _host(host.update_status)


# ---------------------------------------------------------------------------
# Optional packages (Docker / MEGAcmd) – install or remove after the fact
# ---------------------------------------------------------------------------

@app.get("/api/system/packages")
async def api_packages_status(_token: str = Depends(require_auth)):
    return pkg_get_status()


@app.post("/api/system/packages/docker/install")
async def api_packages_install_docker(_token: str = Depends(require_auth)):
    ok, msg = install_docker()
    if not ok:
        raise HTTPException(500, msg)
    log_event("system", f"Docker installed: {msg}")
    return {"ok": True, "message": msg}


@app.post("/api/system/packages/docker/remove")
async def api_packages_remove_docker(_token: str = Depends(require_auth)):
    ok, msg = remove_docker()
    if not ok:
        raise HTTPException(500, msg)
    log_event("system", f"Docker removed: {msg}")
    return {"ok": True, "message": msg}


@app.post("/api/system/packages/megacmd/install")
async def api_packages_install_megacmd(_token: str = Depends(require_auth)):
    ok, msg = install_megacmd()
    if not ok:
        raise HTTPException(500, msg)
    log_event("system", f"MEGAcmd installed: {msg}")
    return {"ok": True, "message": msg}


@app.post("/api/system/packages/megacmd/remove")
async def api_packages_remove_megacmd(_token: str = Depends(require_auth)):
    ok, msg = remove_megacmd()
    if not ok:
        raise HTTPException(500, msg)
    log_event("system", f"MEGAcmd removed: {msg}")
    return {"ok": True, "message": msg}


# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------

@app.get("/api/dashboard/widgets")
def dashboard_widgets():
    with get_db() as db:
        # Self-heal: cards added in newer versions appear without needing a restart / DB re-init.
        db.execute("INSERT OR IGNORE INTO dashboard_widgets (widget_key, label, enabled, position) "
                   "VALUES ('network_adapters', 'Network Adapters', 1, 7)")
        rows = db.execute("SELECT * FROM dashboard_widgets ORDER BY position").fetchall()
        return [dict(r) for r in rows]


class WidgetUpdateRequest(BaseModel):
    enabled: bool
    position: int | None = None


_DEFAULT_WIDGET_ORDER = ["battery", "system_resources", "docker_status", "network_status",
                         "service_health", "temperature", "disk_space", "network_adapters"]


class LayoutItem(BaseModel):
    widget_key: str
    position: int
    enabled: bool | None = None     # shown / hidden
    w: int | None = None            # width in columns of a 12-column grid (2-12)
    h: int | None = None            # minimum height in 60px rows (0 = fit the content)
    scale: float | None = None      # size of the card's contents (0.6-2.0)


@app.put("/api/dashboard/layout")
def dashboard_layout(items: list[LayoutItem], _token: str = Depends(require_auth)):
    """Save the whole dashboard layout (order, visibility, size, content scale) in one transaction."""
    if len(items) > 64:
        raise HTTPException(400, "Too many widgets")
    for it in items:
        if it.w is not None and not 2 <= it.w <= 12:
            raise HTTPException(400, f"{it.widget_key}: width must be 2-12 columns")
        if it.h is not None and not 0 <= it.h <= 12:
            raise HTTPException(400, f"{it.widget_key}: height must be 0-12 rows")
        if it.scale is not None and not 0.6 <= it.scale <= 2.0:
            raise HTTPException(400, f"{it.widget_key}: content scale must be 0.6-2.0")
        if it.position < 0 or it.position > 1000:
            raise HTTPException(400, f"{it.widget_key}: bad position")
    with get_db() as db:
        known = {r["widget_key"]: r["config"] for r in db.execute("SELECT widget_key, config FROM dashboard_widgets")}
        for it in items:
            if it.widget_key not in known:
                raise HTTPException(404, f"Unknown widget {it.widget_key}")
            try:
                cfg = json.loads(known[it.widget_key] or "{}")
            except ValueError:
                cfg = {}
            for k in ("w", "h"):
                v = getattr(it, k)
                if v is not None:
                    cfg[k] = v
            if it.scale is not None:
                cfg["scale"] = round(it.scale, 2)
            db.execute(
                "UPDATE dashboard_widgets SET position=?, config=?, enabled=COALESCE(?, enabled) WHERE widget_key=?",
                (it.position, json.dumps(cfg), None if it.enabled is None else int(it.enabled), it.widget_key),
            )
    return {"ok": True}


@app.post("/api/dashboard/layout/reset")
def dashboard_layout_reset(_token: str = Depends(require_auth)):
    """Back to the default order and sizes. Which cards are shown is left as it is."""
    with get_db() as db:
        for i, key in enumerate(_DEFAULT_WIDGET_ORDER):
            db.execute("UPDATE dashboard_widgets SET position=?, config='{}' WHERE widget_key=?", (i, key))
        db.execute("UPDATE dashboard_widgets SET config='{}' WHERE widget_key NOT IN (%s)"
                   % ",".join("?" * len(_DEFAULT_WIDGET_ORDER)), _DEFAULT_WIDGET_ORDER)
    return {"ok": True}


@app.patch("/api/dashboard/widgets/{widget_key}")
def update_widget(widget_key: str, body: WidgetUpdateRequest):
    with get_db() as db:
        updates = {"enabled": int(body.enabled)}
        if body.position is not None:
            updates["position"] = body.position
        db.execute(
            "UPDATE dashboard_widgets SET enabled=?, position=COALESCE(?,position) WHERE widget_key=?",
            (updates["enabled"], body.position, widget_key),
        )
    return {"ok": True}


@app.get("/api/dashboard/activity")
def activity_feed(limit: int = 50):
    with get_db() as db:
        rows = db.execute(
            "SELECT * FROM activity_log ORDER BY created_at DESC LIMIT ?", (limit,)
        ).fetchall()
        return [dict(r) for r in rows]


# ---------------------------------------------------------------------------
# System / settings
# ---------------------------------------------------------------------------

# Secret/internal settings that must never be exposed to clients. The admin
# password hash lives in app_settings; dumping the whole table would leak it.
_SETTINGS_HIDDEN = {"admin_pw_hash"}


def _is_secret_setting(key: str) -> bool:
    k = key.lower()
    return (key in _SETTINGS_HIDDEN
            or k.endswith("_hash") or "secret" in k or "password" in k or "token" in k)


_LOCKOUT_CFG = Path(os.environ.get("ONRYO_LOCKOUT_CONFIG", "/etc/onryo/input-lockout.json"))


def _read_lockout_config() -> dict:
    try:
        return json.loads(_LOCKOUT_CFG.read_text())
    except Exception:
        return {"enabled": True, "grace_period_seconds": 5}


def _write_lockout_config(enabled: bool) -> None:
    """The Input Lockout switch in the GUI used to be saved only to the app_settings
    table, which the input-guard daemon never reads (it reads this JSON file), so
    the switch did nothing. Write the file the daemon watches (it re-reads it
    every couple of seconds, no restart needed)."""
    cfg = _read_lockout_config()
    cfg["enabled"] = bool(enabled)
    try:
        tmp = _LOCKOUT_CFG.with_name(_LOCKOUT_CFG.name + ".tmp")
        tmp.write_text(json.dumps(cfg, indent=2))
        tmp.replace(_LOCKOUT_CFG)
    except OSError as exc:
        raise HTTPException(500, f"Could not write {_LOCKOUT_CFG}: {exc}")


@app.get("/api/system/settings")
def system_settings():
    with get_db() as db:
        rows = db.execute("SELECT key, value FROM app_settings").fetchall()
        out = {r["key"]: r["value"] for r in rows if not _is_secret_setting(r["key"])}
    # The lockout config FILE is the source of truth for the toggle.
    out["input_lockout"] = "1" if _read_lockout_config().get("enabled", True) else "0"
    return out


@app.get("/api/system/input-lockout")
def input_lockout_state():
    """Config + live state of the input guard (written by the daemon)."""
    state = {}
    try:
        state = json.loads(Path(os.environ.get(
            "ONRYO_LOCKOUT_STATE", "/run/onryo-input-guard/state.json")).read_text())
    except Exception:
        pass
    return {"config": _read_lockout_config(), "state": state}


class SystemSettingRequest(BaseModel):
    value: str


@app.put("/api/system/settings/{key}")
def update_system_setting(key: str, body: SystemSettingRequest):
    if _is_secret_setting(key):
        # Don't let the generic settings PUT write the password hash etc.
        # (use /api/auth/change-password for credentials).
        raise HTTPException(403, "This setting cannot be modified here")
    with get_db() as db:
        db.execute(
            "INSERT INTO app_settings (key, value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (key, body.value),
        )
    if key == "input_lockout":
        _write_lockout_config(body.value in ("1", "true", "yes", "on"))
    return {"ok": True}


# ---------------------------------------------------------------------------
# WebSocket – live log streaming
# ---------------------------------------------------------------------------

def _ws_token(websocket: WebSocket) -> str | None:
    return websocket.query_params.get("token") or websocket.cookies.get("session_token")


def _tail_lines(path: Path, n: int = 200) -> list[str]:
    """Last *n* lines of a file (reads only the final chunk)."""
    try:
        with open(path, "rb") as fh:
            fh.seek(0, 2)
            size = fh.tell()
            fh.seek(max(0, size - 256 * 1024))
            data = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return []
    return data.splitlines()[-n:]


def _compose_containers(svc_path: str | None):
    """Containers of the compose project living in *svc_path* (running or not)."""
    client = docker_get_client()
    found = {}
    if svc_path:
        real = os.path.realpath(svc_path)
        for c in client.containers.list(all=True):
            wd = (c.labels or {}).get("com.docker.compose.project.working_dir")
            if wd and os.path.realpath(wd) == real:
                found[c.id] = c
        if not found:      # fall back to the default project name (directory name)
            proj = os.path.basename(real.rstrip("/")).lower().replace(" ", "")
            for c in client.containers.list(all=True, filters={"label": f"com.docker.compose.project={proj}"}):
                found[c.id] = c
    return list(found.values())


@app.websocket("/ws/logs/{service_id}")
async def log_stream(websocket: WebSocket, service_id: int):
    if not verify_ws_token(_ws_token(websocket)):
        await websocket.close(code=1008)  # policy violation
        return
    await websocket.accept()
    with get_db() as db:
        row = db.execute("SELECT name, type, path, log_location FROM services WHERE id=?", (service_id,)).fetchone()
    if not row:
        await websocket.send_text("Unknown service.")
        await websocket.close()
        return

    loop = asyncio.get_running_loop()
    queue: asyncio.Queue = asyncio.Queue()
    stops = []                      # container log streams to close on exit
    tasks = []

    def pump(container):
        """Thread: push a container's log lines (history + follow) into the queue."""
        label = container.name
        try:
            stream = container.logs(stream=True, follow=True, tail=200, timestamps=False)
            stops.append(stream)
            buf = b""
            for chunk in stream:
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    loop.call_soon_threadsafe(queue.put_nowait, f"[{label}] " + line.decode("utf-8", "replace").rstrip())
        except Exception as exc:
            loop.call_soon_threadsafe(queue.put_nowait, f"[{label}] (log stream ended: {exc})")

    async def follow_file(log_path: Path):
        notified = False
        while not log_path.exists():
            if not notified:
                await queue.put(f"(waiting for log output at {log_path} ...)")
                notified = True
            await asyncio.sleep(1.0)
        for line in _tail_lines(log_path):
            await queue.put(line)
        with open(log_path, "r", errors="replace") as fh:
            fh.seek(0, 2)
            while True:
                line = fh.readline()
                if line:
                    await queue.put(line.rstrip())
                else:
                    await asyncio.sleep(0.5)

    try:
        if row["type"] == "docker":
            # A compose launcher's own log only holds `docker compose up` output; the real
            # output (e.g. the Minecraft server) is in the containers, so stream those.
            try:
                containers = await asyncio.to_thread(_compose_containers, row["path"])
            except Exception as exc:
                containers = []
                await queue.put(f"(Docker unavailable: {exc})")
            if containers:
                await queue.put(f"--- container logs: {', '.join(c.name for c in containers)} ---")
                for c in containers:
                    loop.run_in_executor(None, pump, c)
            elif row["path"]:
                await queue.put("(no containers found for this service yet; showing the launcher log)")
            if row["log_location"]:
                lp = Path(row["log_location"])
                if lp.exists():
                    await queue.put(f"--- launcher log ({lp}) ---")
                    for line in _tail_lines(lp, 50):
                        await queue.put(line)
        elif row["log_location"]:
            tasks.append(asyncio.create_task(follow_file(Path(row["log_location"]))))
        else:
            await websocket.send_text("No log file configured.")
            return
        while True:
            await websocket.send_text(await queue.get())
    except (WebSocketDisconnect, RuntimeError):
        pass
    finally:
        for t in tasks:
            t.cancel()
        for st in stops:
            try:
                st.close()
            except Exception:
                pass


# ---------------------------------------------------------------------------
# Auth routes
# ---------------------------------------------------------------------------
# Provided by auth.auth's router (included above): POST /api/auth/login,
# POST /api/auth/logout, POST /api/auth/change-password, GET /api/auth/me.


# ---------------------------------------------------------------------------
# System resource routes
# ---------------------------------------------------------------------------

@app.get("/api/system/resources")
async def api_system_resources(_token: str = Depends(require_auth)):
    return get_system_info()

@app.get("/api/system/processes")
async def api_system_processes(_token: str = Depends(require_auth)):
    return {"processes": get_process_list()}


# ---------------------------------------------------------------------------
# AP routes
# ---------------------------------------------------------------------------

_ap = APManager()

class APConfigBody(BaseModel):
    ssid: str = ""
    password: str = ""
    channel: int = 6
    band: str = "bg"           # "bg" = 2.4 GHz, "a" = 5 GHz
    width: int = 20            # 20 | 40 | 80
    ieee80211ac: bool = True   # enable VHT on 5 GHz
    country: str = "US"
    ap_fallback: bool = True   # retry with 2.4 GHz ch6 HT20 if the configured radio settings fail
    channel_hop: bool = False
    channel_hop_interval: int = 30
    channel_hop_list: list[int] = []

class APNetBody(BaseModel):
    ap_ip: str = "192.168.42.1"
    ap_prefix: int = 24
    dhcp_enabled: bool = True
    dhcp_start: str = "192.168.42.10"
    dhcp_end: str = "192.168.42.100"
    dhcp_lease: str = "24h"
    dns_servers: list[str] = ["1.1.1.1", "1.0.0.1"]
    dns_mode: str = "relay"
    dns_domain: str = ""
    dhcp_reservations: list[dict] = []
    share_internet: bool = True        # NAT AP clients out through the uplink (default route)
    isolate_ap_clients: bool = True    # AP clients: only each other + the public internet (no server/LAN/Docker)
    ap_allow_gui: bool = False         # when isolating, still let AP clients reach the Onryo web GUI port
    apply: bool = False        # also restart a running AP so the change takes effect now

class ChannelHopBody(BaseModel):
    channel_list: list[int] = []
    interval: int = 30

@app.get("/api/network/ap")
async def api_ap_get(_token: str = Depends(require_auth)):
    return _ap.get_config()

@app.post("/api/network/ap")
async def api_ap_save(body: APConfigBody, _token: str = Depends(require_auth)):
    try:
        _ap.save_config(body.dict(exclude_unset=True))   # only the fields the form sent
    except OSError as exc:
        raise HTTPException(500, f"Could not save AP config: {exc}")
    return {"ok": True}

@app.get("/api/network/ap/network")
async def api_ap_net_get(_token: str = Depends(require_auth)):
    return {"settings": _ap.get_net_settings(), "defaults": DEFAULT_NET}

@app.post("/api/network/ap/network")
async def api_ap_net_save(body: APNetBody, _token: str = Depends(require_auth)):
    data = body.dict()
    apply = data.pop("apply", False)
    ok, msg, settings = _ap.save_net_settings(data, apply=apply)
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg, "settings": settings}

# ---- Management AP: optional hidden, host-only access point (role "mgmt"); no internet, no VPN ----------
class MgmtAPBody(BaseModel):
    ssid: str | None = None
    password: str | None = None
    hidden: bool | None = None
    band: str | None = None
    channel: int | None = None
    width: int | None = None
    ieee80211ac: bool | None = None
    country: str | None = None
    ap_fallback: bool | None = None
    client_isolation: bool | None = None
    ap_ip: str | None = None
    ap_prefix: int | None = None
    dhcp_start: str | None = None
    dhcp_end: str | None = None
    dhcp_lease: str | None = None
    allow_gui: bool | None = None
    allow_ssh: bool | None = None
    ssh_port: int | None = None
    apply: bool = False

@app.get("/api/network/mgmt-ap")
async def api_mgmt_get(_token: str = Depends(require_auth)):
    return {"config": _mgmt.get_config(), "status": await asyncio.to_thread(_mgmt.status),
            "clients": _mgmt.clients(), "defaults": _mgmt.DEFAULTS}

@app.post("/api/network/mgmt-ap")
async def api_mgmt_save(body: MgmtAPBody, _token: str = Depends(require_auth)):
    data = body.dict(exclude_none=True)
    apply = data.pop("apply", False)
    try:
        ok, msg, cfg = await asyncio.to_thread(_mgmt.save_and_apply, data, apply)
    except OSError as exc:
        raise HTTPException(500, f"Could not save the management AP settings: {exc}")
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg, "config": cfg}

@app.post("/api/network/mgmt-ap/start")
async def api_mgmt_start(_token: str = Depends(require_auth)):
    ok, msg = await asyncio.to_thread(_mgmt.start)
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg}

@app.post("/api/network/mgmt-ap/stop")
async def api_mgmt_stop(_token: str = Depends(require_auth)):
    ok, msg = await asyncio.to_thread(_mgmt.stop)
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg}

@app.post("/api/network/mgmt-ap/regen-password")
async def api_mgmt_regen(_token: str = Depends(require_auth)):
    try:
        return {"password": _mgmt.regen_password()}
    except OSError as exc:
        raise HTTPException(500, f"Could not save the management AP settings: {exc}")

# ---- VPN (WireGuard): per-uplink-adapter tunnel + optional tunnel for the AP's clients -------------------
class VPNProfileBody(BaseModel):
    name: str
    config: str

class VPNConfigBody(BaseModel):
    uplink_enabled: bool = False
    uplink_killswitch: bool = True
    uplinks: dict[str, str] = {}       # {adapter MAC: profile name, "" = no VPN}
    ap_enabled: bool = False
    ap_profile: str = ""
    ap_killswitch: bool = True

@app.get("/api/vpn")
async def api_vpn_get(_token: str = Depends(require_auth)):
    return {
        "config": _vpn.load_config(),
        "profiles": await asyncio.to_thread(_vpn.list_profiles),
        "adapters": await asyncio.to_thread(_vpn.eligible_adapters),
        "status": await asyncio.to_thread(_vpn.status),
    }

@app.post("/api/vpn/profiles")
async def api_vpn_profile_add(body: VPNProfileBody, _token: str = Depends(require_auth)):
    try:
        info = _vpn.add_profile(body.name, body.config)
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except OSError as exc:
        raise HTTPException(500, f"Could not save the profile: {exc}")
    # a profile that is in use was replaced: re-apply so the new keys/endpoint take effect
    cfg = _vpn.load_config()
    if body.name in cfg["uplinks"].values() and cfg["uplink_enabled"]:
        await asyncio.to_thread(_vpn.reconcile_uplink, True)
    if cfg["ap_profile"] == body.name and cfg["ap_enabled"] and _ap_running():
        await asyncio.to_thread(_ap.apply_vpn)
    return {"ok": True, "profile": info}

@app.delete("/api/vpn/profiles/{name}")
async def api_vpn_profile_delete(name: str, _token: str = Depends(require_auth)):
    try:
        _vpn.delete_profile(name)
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except FileNotFoundError:
        raise HTTPException(404, "No such profile")
    return {"ok": True}

def _ap_running() -> bool:
    import subprocess
    return subprocess.run(["systemctl", "is-active", "--quiet", "onryo-hostapd"]).returncode == 0

@app.post("/api/vpn/config")
async def api_vpn_config(body: VPNConfigBody, _token: str = Depends(require_auth)):
    cfg, errs = _vpn.save_config(body.dict(exclude_unset=True))
    if errs:
        raise HTTPException(400, " ".join(errs))
    notes, failed = [], []
    ok_up, msg_up = await asyncio.to_thread(_vpn.reconcile_uplink, True)
    if not ok_up:
        failed.append("uplink VPN: " + msg_up)
    elif cfg["uplink_enabled"] or "removed" in msg_up:
        notes.append("Uplink: " + msg_up)
    if _ap_running():
        ok_ap, msg_ap = await asyncio.to_thread(_ap.apply_vpn)
        if not ok_ap:
            failed.append("AP VPN: " + msg_ap)
        else:
            notes.append("AP: " + (msg_ap or "VPN off"))
    else:
        notes.append("AP is not running: its VPN setting is used the next time it starts.")
    if failed:
        raise HTTPException(400, "Saved, but applying failed - " + "; ".join(failed))
    return {"ok": True, "config": cfg, "message": " | ".join(notes) or "Saved."}

@app.post("/api/vpn/reapply")
async def api_vpn_reapply(_token: str = Depends(require_auth)):
    ok, msg = await asyncio.to_thread(_vpn.reconcile_uplink, True)
    if _ap_running():
        ok2, msg2 = await asyncio.to_thread(_ap.apply_vpn)
        ok, msg = ok and ok2, f"{msg} | AP: {msg2}"
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg}

# ---- pentest: monitor-mode adapter with every uplink function stripped ------------------------------
class PentestCaptureBody(BaseModel):
    filter: str = ""
    snaplen: int = 262144
    ring_mb: int = 50
    ring_files: int = 10

class PentestBody(BaseModel):
    enabled: bool = False
    autostart: bool = False
    auto_capture: bool = False
    channel: int = 0
    width: str = "HT20"
    hop_enabled: bool = False
    hop_channels: list | str = [1, 6, 11]      # validated in pentest_net (readable error messages)
    hop_interval: int = 2
    timeout_min: int = 0
    capture: PentestCaptureBody = PentestCaptureBody()

@app.get("/api/pentest")
async def api_pentest_get(_token: str = Depends(require_auth)):
    return {"config": _pt.public_config(), "status": _pt.status()}

@app.post("/api/pentest/config")
async def api_pentest_config(body: PentestBody, _token: str = Depends(require_auth)):
    ok, msg, cfg = _pt.save_config(body.dict())
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg, "config": cfg}

def _pt_result(res):
    ok, msg = res
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg}

@app.post("/api/pentest/up")
async def api_pentest_up(_token: str = Depends(require_auth)):
    return _pt_result(await asyncio.to_thread(_pt.up))

@app.post("/api/pentest/down")
async def api_pentest_down(_token: str = Depends(require_auth)):
    return _pt_result(await asyncio.to_thread(_pt.down))

@app.post("/api/pentest/capture/start")
async def api_pentest_cap_start(_token: str = Depends(require_auth)):
    return _pt_result(await asyncio.to_thread(_pt.capture_start))

@app.post("/api/pentest/capture/stop")
async def api_pentest_cap_stop(_token: str = Depends(require_auth)):
    return _pt_result(await asyncio.to_thread(_pt.capture_stop))

@app.post("/api/pentest/peek")
async def api_pentest_peek(_token: str = Depends(require_auth)):
    ok, out = await asyncio.to_thread(_pt.peek)
    if not ok:
        raise HTTPException(400, out)
    return {"ok": True, "output": out}

@app.get("/api/pentest/captures/{name}")
async def api_pentest_cap_download(name: str, _token: str = Depends(require_auth)):
    p = _pt.capture_path(name)
    if not p:
        raise HTTPException(404, "No such capture")
    return FileResponse(p, media_type="application/vnd.tcpdump.pcap", filename=name)

@app.delete("/api/pentest/captures/{name}")
async def api_pentest_cap_delete(name: str, _token: str = Depends(require_auth)):
    if not _pt.delete_capture(name):
        raise HTTPException(404, "No such capture")
    return {"ok": True}

@app.post("/api/network/ap/start")
async def api_ap_start(_token: str = Depends(require_auth)):
    ok, msg = _ap.start()
    if not ok:
        raise HTTPException(status_code=500, detail=msg)
    return {"ok": True, "message": msg}

@app.post("/api/network/ap/stop")
async def api_ap_stop(_token: str = Depends(require_auth)):
    ok, msg = _ap.stop()
    if not ok:
        raise HTTPException(status_code=500, detail=msg)
    return {"ok": True, "message": msg}

@app.post("/api/network/ap/regen-password")
async def api_ap_regen_password(_token: str = Depends(require_auth)):
    try:
        pw = _ap.regen_password()
    except OSError as exc:
        raise HTTPException(500, f"Could not save AP config: {exc}")
    return {"password": pw}

@app.get("/api/network/ap/clients")
async def api_ap_clients(_token: str = Depends(require_auth)):
    return {"clients": _ap.connected_clients()}


@app.get("/api/network/ap/channels")
async def api_ap_channels(_token: str = Depends(require_auth)):
    """Return phy-supported channels for both bands plus VHT capability flag."""
    return _ap.get_available_channels()


@app.post("/api/network/ap/best-channel")
async def api_ap_best_channel(_token: str = Depends(require_auth)):
    """Scan the air and return the least-congested channel for the current band."""
    ch = _ap.auto_best_channel()
    return {"best_channel": ch}


@app.post("/api/network/ap/hop/start")
async def api_ap_hop_start(body: ChannelHopBody, _token: str = Depends(require_auth)):
    """Start channel hopping with the given list and interval."""
    _ap.start_channel_hopping(body.channel_list, body.interval)
    return {"ok": True, "status": _ap.get_hop_status()}


@app.post("/api/network/ap/hop/stop")
async def api_ap_hop_stop(_token: str = Depends(require_auth)):
    """Stop channel hopping and stay on the current channel."""
    _ap.stop_channel_hopping()
    return {"ok": True}


@app.get("/api/network/ap/hop/status")
async def api_ap_hop_status(_token: str = Depends(require_auth)):
    """Return current channel-hopper state."""
    return _ap.get_hop_status()


# ---------------------------------------------------------------------------
# Purge missing plugins/containers from DB
# ---------------------------------------------------------------------------

@app.post("/api/scan/purge-missing")
async def api_purge_missing(_token: str = Depends(require_auth)):
    """Remove DB entries whose base directory no longer exists on disk."""
    removed = []
    with get_db() as conn:
        rows = conn.execute("SELECT id, name, path FROM services").fetchall()
        for row in rows:
            if not Path(row["path"]).exists():
                conn.execute("DELETE FROM services WHERE id=?", (row["id"],))
                removed.append(row["name"])
    log_event("purge_missing", json.dumps({"removed": removed}))
    return {"removed": removed}


# ---------------------------------------------------------------------------
# Vision plugin API
# ---------------------------------------------------------------------------

_VISION_CONFIG = Path("/etc/onryo/plugins/vision/config.json")
_VISION_SETTINGS = Path("/opt/onryo/plugins/vision/settings.yaml")
_VISION_HELPER = "/opt/onryo/backend/privileged_helper/helper.sh"

def _vision_cfg() -> dict:
    if _VISION_CONFIG.exists():
        return json.loads(_VISION_CONFIG.read_text())
    return {}

def _vision_save(cfg: dict):
    _VISION_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    _VISION_CONFIG.write_text(json.dumps(cfg, indent=2))

class VisionAPBody(BaseModel):
    enabled: bool | None = None
    ssid: str | None = None
    password: str | None = None
    interface: str | None = None
    band: str | None = None
    channel: int | None = None
    channel_width: int | None = None
    hidden: bool | None = None
    wpa_mode: str | None = None
    mac_filter_mode: str | None = None
    mac_allowlist: list[str] | None = None
    mac_denylist: list[str] | None = None
    max_clients: int | None = None
    channel_hop: bool | None = None
    channel_hop_interval: int | None = None
    channel_hop_list: list[int] | None = None

class VisionScannerBody(BaseModel):
    enabled: bool | None = None
    interface: str | None = None
    scan_interval: int | None = None
    active_scan: bool | None = None
    band: str | None = None
    hop_dwell_ms: int | None = None
    save_pcap: bool | None = None

@app.get("/api/plugins/vision/config")
async def vision_get_config(_t: str = Depends(require_auth)):
    return _vision_cfg()

@app.post("/api/plugins/vision/ap")
async def vision_set_ap(body: VisionAPBody, _t: str = Depends(require_auth)):
    """Save Vision AP config. Does NOT start/stop the AP; use /ap/start and /ap/stop."""
    cfg = _vision_cfg()
    ap = cfg.setdefault("ap", {})
    for field, val in body.model_dump(exclude_none=True).items():
        ap[field] = val
    _vision_save(cfg)
    return {"ok": True, "ap": ap}

@app.post("/api/plugins/vision/ap/start")
async def vision_ap_start(_t: str = Depends(require_auth)):
    import subprocess
    r = subprocess.run(["sudo", _VISION_HELPER, "start", "onryo-plugin-vision-ap.service"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise HTTPException(500, r.stderr.strip())
    return {"ok": True}

@app.post("/api/plugins/vision/ap/stop")
async def vision_ap_stop(_t: str = Depends(require_auth)):
    import subprocess
    r = subprocess.run(["sudo", _VISION_HELPER, "stop", "onryo-plugin-vision-ap.service"],
                       capture_output=True, text=True)
    return {"ok": r.returncode == 0}

@app.post("/api/plugins/vision/scanner")
async def vision_set_scanner(body: VisionScannerBody, _t: str = Depends(require_auth)):
    cfg = _vision_cfg()
    sc = cfg.setdefault("scanner", {})
    for field, val in body.model_dump(exclude_none=True).items():
        sc[field] = val
    _vision_save(cfg)
    return {"ok": True, "scanner": sc}

@app.get("/api/plugins/vision/status")
async def vision_status(_t: str = Depends(require_auth)):
    import subprocess
    results = {}
    for unit in ("onryo-plugin-vision-scanner",
                 "onryo-plugin-vision-ap",
                 "onryo-plugin-vision-gui"):
        r = subprocess.run(["systemctl", "is-active", f"{unit}.service"],
                           capture_output=True, text=True)
        results[unit.replace("onryo-plugin-vision-", "")] = r.stdout.strip()
    return results

@app.websocket("/ws/plugins/vision/logs")
async def ws_vision_logs(websocket: WebSocket):
    if not verify_ws_token(_ws_token(websocket)):
        await websocket.close(code=1008)
        return
    await websocket.accept()
    proc = await asyncio.create_subprocess_exec(
        "journalctl",
        "-u", "onryo-plugin-vision-scanner.service",
        "-u", "onryo-plugin-vision-ap.service",
        "-u", "onryo-plugin-vision-gui.service",
        "-f", "--no-pager", "-n", "50",
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    try:
        while True:
            line = await proc.stdout.readline()
            if not line:
                break
            await websocket.send_text(line.decode("utf-8", errors="replace").rstrip())
    except WebSocketDisconnect:
        pass
    finally:
        proc.kill()
        try:
            await websocket.close()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Docker WebSocket – live log stream
# ---------------------------------------------------------------------------

@app.websocket("/ws/docker/{container_id}/logs")
async def ws_docker_logs(websocket: WebSocket, container_id: str):
    if not verify_ws_token(_ws_token(websocket)):
        await websocket.close(code=1008)
        return
    await websocket.accept()
    try:
        client = docker_get_client()
        container = client.containers.get(container_id)
        for chunk in container.logs(stream=True, follow=True, tail=100):
            line = chunk.decode("utf-8", errors="replace").rstrip()
            await websocket.send_text(line)
    except Exception as exc:
        await websocket.send_text(f"ERROR: {exc}")
    finally:
        try:
            await websocket.close()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Serve frontend SPA
# ---------------------------------------------------------------------------

frontend_path = Path(FRONTEND_DIR)
if frontend_path.exists():
    app.mount("/static", StaticFiles(directory=str(frontend_path / "static")), name="static")

    @app.get("/{full_path:path}", include_in_schema=False)
    async def serve_spa(full_path: str):
        # Stamp every /static/... URL with the newest file mtime so a browser holding stale cached JS/CSS
        # (cached before revalidation headers existed) fetches the current files.
        import re as _re
        from fastapi.responses import HTMLResponse
        index = frontend_path / "index.html"
        try:
            ver = str(int(max(f.stat().st_mtime for f in (frontend_path / "static").rglob("*") if f.is_file())))
            html = _re.sub(r'(src|href)="(/static/[^"?]+)"', lambda m: f'{m.group(1)}="{m.group(2)}?v={ver}"',
                           index.read_text(encoding="utf-8"))
            return HTMLResponse(html, headers={"Cache-Control": "no-cache"})
        except OSError:
            return FileResponse(str(index))
