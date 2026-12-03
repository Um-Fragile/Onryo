"""
Onryo – Docker manager.
Thin wrapper around the Docker Engine API via the Unix socket.
Never exposes the socket directly to the frontend; all Docker operations
go through this module called by the backend API.

The Docker client is created LAZILY and re-validated on every call. It used
to be created once at import time, so if Docker was missing/stopped (or the
service user wasn't allowed to use the socket yet) when Onryo started, the
client stayed None for the life of the process: installing Docker from the
GUI could never fix it, only restarting Onryo could.
"""

from __future__ import annotations

import logging
import os
import shutil
import threading
from typing import Any

logger = logging.getLogger("onryo.docker_manager")

_lock = threading.Lock()
_client: Any = None


def _socket_path() -> str:
    host = os.environ.get("DOCKER_HOST", "")
    if host.startswith("unix://"):
        return host[len("unix://"):]
    return "/var/run/docker.sock"


def _explain(exc: Exception | None) -> str:
    """Turn a connection failure into a message that says what to fix."""
    sock = _socket_path()
    text = str(exc or "")
    low = text.lower()
    if shutil.which("docker") is None and not os.path.exists(sock):
        return ("Docker is not installed on this system "
                "(install it from System > Optional Components).")
    if "permission denied" in low or isinstance(exc, PermissionError):
        return (f"Permission denied on {sock}: the 'onryo' service user cannot use Docker. "
                "It must be in the 'docker' group and the service restarted afterwards: "
                "sudo usermod -aG docker onryo && sudo onryo -restart")
    if not os.path.exists(sock):
        return (f"Docker is installed but its daemon is not running ({sock} is missing). "
                "Start it with: sudo systemctl start docker")
    return f"Cannot talk to the Docker daemon at {sock}: {text or 'unknown error'}"


def _connect():
    """Return a live client or raise RuntimeError with an actionable message."""
    global _client
    with _lock:
        if _client is not None:
            try:
                _client.ping()
                return _client
            except Exception:
                _client = None            # daemon restarted/removed: reconnect
        try:
            import docker  # type: ignore
        except ImportError:
            raise RuntimeError(
                "The Docker Python SDK is missing from Onryo's virtualenv "
                "(fix: /opt/onryo/venv/bin/pip install docker, then restart Onryo).")
        try:
            client = docker.from_env()    # also pings the daemon / negotiates API version
            client.ping()
        except Exception as exc:
            logger.warning("Docker unavailable: %s", exc)
            raise RuntimeError(_explain(exc))
        _client = client
        return _client


def _require_docker():
    return _connect()


def get_client():
    """Live client for other modules (e.g. the log WebSocket)."""
    return _connect()


def status() -> dict:
    """Machine-readable Docker health, for the GUI and `onryo -status`."""
    out = {"sdk": True, "binary": shutil.which("docker") is not None,
           "socket": os.path.exists(_socket_path()), "available": False,
           "version": None, "error": None}
    try:
        c = _connect()
        out["available"] = True
        out["version"] = c.version().get("Version")
    except RuntimeError as exc:
        out["error"] = str(exc)
        if "SDK is missing" in str(exc):
            out["sdk"] = False
    return out


def list_containers(all: bool = True) -> list[dict]:
    c = _require_docker()
    containers = []
    for ct in c.containers.list(all=all):
        containers.append({
            "id":     ct.short_id,
            "name":   ct.name,
            "image":  ct.image.tags[0] if ct.image.tags else ct.image.short_id,
            "status": ct.status,
            "ports":  ct.ports,
        })
    return containers


def start_container(name_or_id: str) -> None:
    _require_docker().containers.get(name_or_id).start()
    logger.info("Started container %s", name_or_id)


def stop_container(name_or_id: str, timeout: int = 10) -> None:
    _require_docker().containers.get(name_or_id).stop(timeout=timeout)
    logger.info("Stopped container %s", name_or_id)


def restart_container(name_or_id: str) -> None:
    _require_docker().containers.get(name_or_id).restart()
    logger.info("Restarted container %s", name_or_id)


def remove_container(name_or_id: str, force: bool = False) -> None:
    _require_docker().containers.get(name_or_id).remove(force=force)
    logger.info("Removed container %s", name_or_id)


def container_logs(name_or_id: str, tail: int = 200) -> str:
    c = _require_docker().containers.get(name_or_id)
    return c.logs(tail=tail, timestamps=True).decode("utf-8", errors="replace")


def pull_image(image: str) -> dict:
    client = _require_docker()
    logger.info("Pulling image %s", image)
    img = client.images.pull(image)
    # images.pull returns a list when no tag is given (pulls every tag)
    if isinstance(img, list):
        img = img[0]
    return {"id": img.short_id, "tags": img.tags}


def list_images() -> list[dict]:
    images = []
    for img in _require_docker().images.list():
        images.append({
            "id":   img.short_id,
            "tags": img.tags,
            "size": img.attrs.get("Size", 0),
        })
    return images


def exec_in_container(name_or_id: str, command: str) -> str:
    """Run a command inside a running container and return its output."""
    c = _require_docker().containers.get(name_or_id)
    exit_code, output = c.exec_run(command, demux=False)
    return output.decode("utf-8", errors="replace") if output else ""
