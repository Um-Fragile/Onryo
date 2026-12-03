"""
Onryo – System resource metrics collector.
Returns CPU, memory, disk, temperature, uptime, and per-process stats.
Requires: psutil
"""

from __future__ import annotations

import time
from pathlib import Path
from typing import Any

try:
    import psutil  # type: ignore
    _HAS_PSUTIL = True
except ImportError:
    _HAS_PSUTIL = False


def _no_psutil() -> dict:
    return {"error": "psutil not installed; run: pip install psutil"}


def get_host_info() -> dict[str, Any]:
    """Static host info: hostname, OS, kernel, boot time."""
    if not _HAS_PSUTIL:
        return _no_psutil()
    import platform
    boot = psutil.boot_time()
    uptime_s = int(time.time() - boot)
    h, m, s = uptime_s // 3600, (uptime_s % 3600) // 60, uptime_s % 60
    return {
        "hostname": platform.node(),
        "os": f"{platform.system()} {platform.release()}",
        "kernel": platform.version(),
        "architecture": platform.machine(),
        "boot_time": int(boot),
        "uptime": f"{h}h {m}m {s}s",
        "uptime_seconds": uptime_s,
    }


def get_cpu() -> dict[str, Any]:
    if not _HAS_PSUTIL:
        return _no_psutil()
    freq = psutil.cpu_freq()
    return {
        "percent": psutil.cpu_percent(interval=0.2),
        "count_logical": psutil.cpu_count(logical=True),
        "count_physical": psutil.cpu_count(logical=False),
        "frequency_mhz": round(freq.current, 1) if freq else None,
        "load_avg_1m": round(psutil.getloadavg()[0], 2),
        "load_avg_5m": round(psutil.getloadavg()[1], 2),
        "load_avg_15m": round(psutil.getloadavg()[2], 2),
    }


def get_memory() -> dict[str, Any]:
    if not _HAS_PSUTIL:
        return _no_psutil()
    vm = psutil.virtual_memory()
    sw = psutil.swap_memory()
    return {
        "total_mb": vm.total // (1024 * 1024),
        "used_mb": vm.used // (1024 * 1024),
        "available_mb": vm.available // (1024 * 1024),
        "percent": vm.percent,
        "swap_total_mb": sw.total // (1024 * 1024),
        "swap_used_mb": sw.used // (1024 * 1024),
        "swap_percent": sw.percent,
    }


def get_disk() -> list[dict[str, Any]]:
    if not _HAS_PSUTIL:
        return [_no_psutil()]
    partitions = []
    for part in psutil.disk_partitions(all=False):
        try:
            usage = psutil.disk_usage(part.mountpoint)
        except PermissionError:
            continue
        partitions.append({
            "device": part.device,
            "mountpoint": part.mountpoint,
            "fstype": part.fstype,
            "total_gb": round(usage.total / (1024 ** 3), 2),
            "used_gb": round(usage.used / (1024 ** 3), 2),
            "free_gb": round(usage.free / (1024 ** 3), 2),
            "percent": usage.percent,
        })
    return partitions


_CPU_CHIPS = ("coretemp", "k10temp", "zenpower", "cpu_thermal", "cpu-thermal", "soc_thermal", "x86_pkg_temp")
_CPU_PREFERRED_LABELS = ("package id 0", "tctl", "tdie", "cpu")


def _sane(v: Any, lo: float = -40.0, hi: float = 200.0) -> float | None:
    """Sensor values/thresholds are sometimes garbage (e.g. high=65261.85 on NVMe
    spare sensors, high=critical=0.0 on DIMM sensors); drop anything implausible."""
    try:
        f = float(v)
    except (TypeError, ValueError):
        return None
    return f if lo < f < hi and f != 0.0 else None


def _level(cur: float, high: float | None, crit: float | None) -> str:
    warn_at = (high - 15) if high else 75.0
    hot_at = (crit - 5) if crit else 90.0
    if cur >= hot_at:
        return "hot"
    if cur >= warn_at:
        return "warm"
    return "ok"


def get_temperature_summary() -> dict[str, Any]:
    """Dashboard-friendly temperature summary:

      cpu_c      CPU package/Tctl temperature (falls back to the hottest CPU core,
                 then the hottest sensor overall)
      max_c      hottest valid sensor on the machine, with max_label
      level      ok | warm | hot  (from the sensor's own high/critical limits
                 when they are sane, else 75 / 90 degrees C)
      sensors    one entry per chip: label, current, level (invalid ones dropped)
    """
    if not _HAS_PSUTIL:
        return {"available": False, "error": "psutil not installed"}
    try:
        raw = psutil.sensors_temperatures() if hasattr(psutil, "sensors_temperatures") else {}
    except Exception as exc:
        return {"available": False, "error": str(exc)}
    if not raw:
        return {"available": False}

    sensors: list[dict[str, Any]] = []
    for chip, entries in raw.items():
        for e in entries:
            cur = _sane(e.current)
            if cur is None:
                continue
            high, crit = _sane(e.high), _sane(e.critical)
            sensors.append({
                "chip": chip,
                "label": e.label or chip,
                "current": round(cur, 1),
                "high": high,
                "critical": crit,
                "level": _level(cur, high, crit),
            })
    if not sensors:
        return {"available": False}

    hottest = max(sensors, key=lambda x: x["current"])

    cpu = None
    cpu_sensors = [x for x in sensors if x["chip"].lower() in _CPU_CHIPS]
    if cpu_sensors:
        for want in _CPU_PREFERRED_LABELS:
            cpu = next((x for x in cpu_sensors if x["label"].lower().startswith(want)), None)
            if cpu:
                break
        cpu = cpu or max(cpu_sensors, key=lambda x: x["current"])
    cpu_c = cpu["current"] if cpu else None

    # one line per chip (its hottest reading) for the dashboard detail list
    per_chip: dict[str, dict[str, Any]] = {}
    for x in sensors:
        if x["chip"] not in per_chip or x["current"] > per_chip[x["chip"]]["current"]:
            per_chip[x["chip"]] = x
    summary_rows = sorted(per_chip.values(), key=lambda x: -x["current"])

    order = {"ok": 0, "warm": 1, "hot": 2}
    level = max((x["level"] for x in sensors), key=lambda l: order[l])
    return {
        "available": True,
        "cpu_c": cpu_c,
        "cpu_label": cpu["label"] if cpu else None,
        "max_c": hottest["current"],
        "max_label": f"{hottest['chip']} {hottest['label']}".strip(),
        "level": level,
        "cpu_level": cpu["level"] if cpu else None,
        "sensors": summary_rows,
    }


def get_temperatures() -> dict[str, Any]:
    if not _HAS_PSUTIL:
        return _no_psutil()
    if not hasattr(psutil, "sensors_temperatures"):
        return {"available": False}
    temps = psutil.sensors_temperatures()
    if not temps:
        return {"available": False}
    result: dict[str, list] = {}
    for name, entries in temps.items():
        result[name] = [
            {"label": e.label or name, "current": e.current, "high": e.high, "critical": e.critical}
            for e in entries
        ]
    return {"available": True, "sensors": result}


def get_network_io() -> list[dict[str, Any]]:
    if not _HAS_PSUTIL:
        return [_no_psutil()]
    counters = psutil.net_io_counters(pernic=True)
    return [
        {
            "iface": iface,
            "bytes_sent": c.bytes_sent,
            "bytes_recv": c.bytes_recv,
            "packets_sent": c.packets_sent,
            "packets_recv": c.packets_recv,
            "errin": c.errin,
            "errout": c.errout,
        }
        for iface, c in counters.items()
        if iface != "lo"
    ]


def get_top_processes(n: int = 10) -> list[dict[str, Any]]:
    if not _HAS_PSUTIL:
        return [_no_psutil()]
    procs = []
    for p in psutil.process_iter(["pid", "name", "cpu_percent", "memory_percent", "status"]):
        try:
            procs.append(p.info)
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            pass
    return sorted(procs, key=lambda x: x.get("cpu_percent") or 0, reverse=True)[:n]


def get_battery() -> dict[str, Any]:
    """Battery status, or {'present': False} on devices without one
    (e.g. the Raspberry Pi 400)."""
    if not _HAS_PSUTIL or not hasattr(psutil, "sensors_battery"):
        return {"present": False}
    try:
        batt = psutil.sensors_battery()
    except Exception:
        batt = None
    if batt is None:
        return {"present": False}
    return {
        "present": True,
        "percent": round(batt.percent, 1),
        "plugged": bool(batt.power_plugged),
        "secs_left": batt.secsleft,
    }


def get_all() -> dict[str, Any]:
    return {
        "host": get_host_info(),
        "cpu": get_cpu(),
        "memory": get_memory(),
        "disk": get_disk(),
        "battery": get_battery(),
        "temperatures": get_temperatures(),
        "temperature_summary": get_temperature_summary(),
        "network_io": get_network_io(),
        "top_processes": get_top_processes(),
    }
