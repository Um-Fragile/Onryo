"""
Onryo – Service manager.
Generates per-plugin systemd unit files and calls the privileged helper
to enable/disable/start/stop them.  The web API calls into this module;
it never touches systemd directly (privilege separation).
"""

from __future__ import annotations

import json
import logging
import os
import subprocess
import tempfile
from pathlib import Path

logger = logging.getLogger("onryo.service_manager")

UNIT_DIR = os.environ.get("ONRYO_UNIT_DIR", "/etc/systemd/system")
HELPER_BIN = os.environ.get("ONRYO_HELPER", "/opt/onryo/backend/privileged_helper/helper.sh")


def _unit_name(service_name: str) -> str:
    slug = service_name.lower().replace(" ", "-").replace("_", "-")
    return f"onryo-svc-{slug}.service"


def generate_unit(name: str, path: str, entrypoint: str, log_location: str,
                  svc_type: str = "custom") -> str:
    """Return the text of a systemd unit file for a discovered service.

    Docker (compose) services are LAUNCHERS: `run.sh up` runs `docker compose
    up -d` and exits while the containers keep running. As Type=simple that
    made systemd mark the unit inactive/dead the moment the stack came up, so
    the Services page showed it stopped while Docker showed it running. They
    are therefore oneshot + RemainAfterExit, with ExecStop bringing the stack
    down.
    """
    slug = name.lower().replace(" ", "-")
    if svc_type == "docker":
        service_body = f"""Type=oneshot
RemainAfterExit=yes
User=onryo
Group=onryo
SupplementaryGroups=docker
WorkingDirectory={path}
ExecStart=/bin/bash {entrypoint} up
ExecStop=/bin/bash {entrypoint} down
TimeoutStartSec=900
TimeoutStopSec=180
StandardOutput=append:{log_location}
StandardError=append:{log_location}
"""
    else:
        service_body = f"""Type=simple
User=onryo
Group=onryo
WorkingDirectory={path}
ExecStart=/bin/bash {entrypoint}
Restart=on-failure
RestartSec=5
StandardOutput=append:{log_location}
StandardError=append:{log_location}
RuntimeDirectory=onryo-svc-{slug}
RuntimeDirectoryMode=0750
"""
    return f"""[Unit]
Description=Onryo managed service: {name}
After=onryo-core.service{" docker.service" if svc_type == "docker" else ""}
PartOf=onryo-core.service

[Service]
{service_body}
[Install]
WantedBy=multi-user.target
"""


def write_unit(name: str, path: str, entrypoint: str, log_location: str,
               svc_type: str = "custom") -> Path:
    """Write a systemd unit file to disk (via privileged helper) and return its path."""
    unit_name = _unit_name(name)
    unit_content = generate_unit(name, path, entrypoint, log_location, svc_type)
    unit_path = Path(UNIT_DIR) / unit_name

    # Stage to a unique temp file (mkstemp: O_EXCL, mode 0600) rather than a
    # predictable /tmp/<unit_name> a local attacker could pre-create as a
    # symlink. The helper (run as root) installs it to /etc/systemd/system.
    fd, tmp_name = tempfile.mkstemp(prefix="onryo-unit-", suffix=".service")
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(unit_content)
        _call_helper("write-unit", tmp_name, str(unit_path))
    finally:
        Path(tmp_name).unlink(missing_ok=True)
    return unit_path


def enable_service(name: str) -> None:
    unit = _unit_name(name)
    _call_helper("enable", unit)
    logger.info("Enabled %s", unit)


def disable_service(name: str) -> None:
    unit = _unit_name(name)
    _call_helper("disable", unit)
    logger.info("Disabled %s", unit)


def start_service(name: str) -> None:
    unit = _unit_name(name)
    _call_helper("start", unit)
    logger.info("Started %s", unit)


def restart_service(name: str) -> None:
    unit = _unit_name(name)
    _call_helper("restart", unit)
    logger.info("Restarted %s", unit)


def stop_service(name: str) -> None:
    unit = _unit_name(name)
    _call_helper("stop", unit)
    logger.info("Stopped %s", unit)


def _compose_state(path: str) -> str | None:
    """'running' | 'stopped' | 'error' from the Docker containers of the compose
    project living in *path*, or None when Docker can't be queried."""
    try:
        from docker_manager.docker_manager import get_client
        client = get_client()
        cts = client.containers.list(
            all=True,
            filters={"label": f"com.docker.compose.project.working_dir={path}"})
    except Exception:
        return None
    if not cts:
        return "stopped"
    states = {c.status for c in cts}
    if "running" in states:
        return "running"
    if states & {"restarting", "dead"}:
        return "error"
    return "stopped"


def service_status(name: str, path: str | None = None, svc_type: str | None = None) -> str:
    """Return 'running', 'stopped', or 'error'.

    Docker (compose) services report the state of their CONTAINERS, so the
    Services page agrees with the Docker page; everything else reports the
    systemd unit state."""
    unit = _unit_name(name)
    unit_state = "stopped"
    try:
        result = subprocess.run(
            ["systemctl", "is-active", unit],
            capture_output=True, text=True, timeout=5
        )
        state = result.stdout.strip()
        if state == "active":
            unit_state = "running"
        elif state in ("failed", "activating"):
            unit_state = "error"
    except Exception as exc:
        logger.warning("Could not check status for %s: %s", unit, exc)
        unit_state = "unknown"
    if svc_type == "docker" and path:
        if unit_state == "error":
            return "error"
        c = _compose_state(path)
        if c is not None:
            return c
    return unit_state


def _call_helper(action: str, *args: str) -> None:
    cmd = ["sudo", HELPER_BIN, action, *args]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if result.returncode != 0:
            raise RuntimeError(f"Helper failed [{action}]: {result.stderr.strip()}")
    except FileNotFoundError:
        raise RuntimeError(f"Privileged helper not found at {HELPER_BIN}")
