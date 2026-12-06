"""
Onryo – optional VPN (WireGuard) for uplink connections and for the Wi-Fi AP's clients.

  * Profiles   : WireGuard configs the operator pastes/uploads, stored 0600 in /etc/onryo/vpn/<name>.conf
                 (the private key is never sent back to the browser).
  * Uplink VPN : adapters with the role 'uplink' or 'client' can be bound to a profile. While such an
                 adapter carries the default route, the server's traffic (and anything it forwards,
                 AP clients included) goes through the tunnel.
  * AP VPN     : the Access Point's CLIENTS can be sent through a profile of their own. Only their
                 forwarded internet traffic moves; the AP address, the server's own traffic and the
                 management access to this server are not touched.
  * Never      : the pentest adapter (monitor mode, no uplink function) and the AP adapter itself
                 are never bound to an uplink VPN; the privileged helper refuses them as well.

Everything privileged goes through the helper (vpn-up / vpn-down / vpn-status). Every switch
defaults OFF; the kill switches default ON (a tunnel that fails blocks that traffic instead of
leaking it) and can be turned off.
"""

from __future__ import annotations

import ipaddress
import json
import logging
import os
import re
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

logger = logging.getLogger("onryo.vpn_manager")

_ETC       = Path(os.environ.get("ONRYO_ETC", "/etc/onryo"))
VPN_DIR    = _ETC / "vpn"
VPN_CFG    = Path(os.environ.get("ONRYO_VPN_CONFIG", str(_ETC / "vpn.json")))
HELPER_BIN = os.environ.get("ONRYO_HELPER", "/opt/onryo/backend/privileged_helper/helper.sh")
RUN_DIR    = Path(os.environ.get("ONRYO_RUN_DIR", "/run"))

NAME_RE      = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
MAX_CONF     = 16 * 1024
UPLINK_ROLES = ("uplink", "client")          # the only roles an uplink VPN may be bound to
TUNNEL_IFACES = {"uplink": "onryo-vpn0", "ap": "onryo-vpn1"}

DEFAULT_CFG: dict[str, Any] = {
    "uplink_enabled":    False,     # master switch for the uplink VPN
    "uplink_killswitch": True,      # tunnel down -> that traffic is blocked, not sent unprotected
    "uplinks":           {},        # {adapter MAC: profile name}
    "ap_enabled":        False,     # master switch for the AP clients' VPN
    "ap_profile":        "",
    "ap_killswitch":     True,
}

_B64 = re.compile(r"^[A-Za-z0-9+/]{43}=$")
_EP  = re.compile(r"^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]{1,253}):([0-9]{1,5})$")
_HOOKS = {"preup", "postup", "predown", "postdown"}
_IFACE_KEYS = {"privatekey", "address", "dns", "mtu", "listenport", "table", "fwmark", "saveconfig"}
_PEER_KEYS  = {"publickey", "presharedkey", "allowedips", "endpoint", "persistentkeepalive"}


# ---------------------------------------------------------------------------
# Profile parsing / storage
# ---------------------------------------------------------------------------

def parse_profile(text: str) -> tuple[dict, list[str]]:
    """Validate a WireGuard (wg-quick style) profile. Returns (summary, errors). The summary never
    contains a key. Script hooks (PostUp & co.) are refused: they would run commands as root."""
    errs: list[str] = []
    iface: dict[str, list[str]] = {}
    peers: list[dict[str, list[str]]] = []
    sec: dict | None = None
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("["):
            name = line.strip("[] \t").lower()
            if name == "interface":
                sec = iface
            elif name == "peer":
                sec = {}
                peers.append(sec)
            else:
                errs.append(f"line {n}: unknown section {line!r}")
                sec = None
            continue
        if "=" not in line or sec is None:
            errs.append(f"line {n}: not a 'key = value' line inside [Interface] or [Peer]")
            continue
        k, v = (x.strip() for x in line.split("=", 1))
        k = k.lower()
        if k in _HOOKS:
            errs.append(f"line {n}: script hooks ({k}) are not supported - remove the PreUp/PostUp/PreDown/PostDown lines")
            continue
        if k not in (_IFACE_KEYS if sec is iface else _PEER_KEYS):
            errs.append(f"line {n}: unsupported key {k!r}")
            continue
        sec.setdefault(k, []).append(v)
    if errs:
        return {}, errs[:6]

    def last(d: dict, k: str) -> str | None:
        return d[k][-1] if k in d else None

    priv = last(iface, "privatekey")
    if not priv or not _B64.match(priv):
        errs.append("[Interface] needs a valid PrivateKey (44-character base64).")
    addrs: list[str] = []
    dns: list[str] = []
    try:
        for v in iface.get("address", []):
            addrs += [str(ipaddress.ip_interface(a.strip())) for a in v.split(",") if a.strip()]
    except ValueError as exc:
        errs.append(f"[Interface] Address: {exc}")
    if not addrs and not errs:
        errs.append("[Interface] needs an Address (the tunnel's own IP, e.g. 10.8.0.2/32).")
    for v in iface.get("dns", []):
        for a in v.split(","):
            try:
                dns.append(str(ipaddress.ip_address(a.strip())))
            except ValueError:
                pass                       # search domains are ignored
    mtu = last(iface, "mtu")
    if mtu is not None and not (mtu.isdigit() and 576 <= int(mtu) <= 9000):
        errs.append("MTU must be a number between 576 and 9000.")
    if not peers:
        errs.append("At least one [Peer] section is needed.")
    allowed: list[str] = []
    endpoint = ""
    has_psk = False
    for p in peers:
        pk = last(p, "publickey")
        if not pk or not _B64.match(pk):
            errs.append("Every [Peer] needs a valid PublicKey.")
        try:
            ips = [str(ipaddress.ip_network(a.strip(), strict=False))
                   for v in p.get("allowedips", []) for a in v.split(",") if a.strip()]
        except ValueError as exc:
            errs.append(f"[Peer] AllowedIPs: {exc}")
            ips = []
        if not ips and not errs:
            errs.append("Every [Peer] needs AllowedIPs (0.0.0.0/0 sends all traffic through the VPN).")
        allowed += ips
        psk = last(p, "presharedkey")
        if psk:
            has_psk = True
            if not _B64.match(psk):
                errs.append("[Peer] PresharedKey is not valid base64.")
        ep = last(p, "endpoint")
        if ep:
            m = _EP.match(ep)
            if not m or not 0 < int(m.group(2)) < 65536:
                errs.append("[Peer] Endpoint must look like vpn.example.com:51820 or 203.0.113.5:51820.")
            endpoint = endpoint or ep
        ka = last(p, "persistentkeepalive")
        if ka and not (ka.isdigit() and int(ka) <= 65535):
            errs.append("[Peer] PersistentKeepalive must be a number (seconds).")
    if errs:
        return {}, errs[:6]
    if not endpoint:
        return {}, ["A [Peer] needs an Endpoint (host:port of the VPN server)."]
    return {
        "address": addrs, "dns": dns, "endpoint": endpoint, "allowed": allowed,
        "full_tunnel": "0.0.0.0/0" in allowed, "full_tunnel_v6": "::/0" in allowed,
        "preshared_key": has_psk,
    }, []


def _atomic_private(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".tmp-")
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def list_profiles() -> list[dict]:
    out = []
    if not VPN_DIR.is_dir():
        return out
    cfg = load_config()
    used = {p for p in cfg["uplinks"].values()} | ({cfg["ap_profile"]} if cfg["ap_profile"] else set())
    for f in sorted(VPN_DIR.glob("*.conf")):
        if not NAME_RE.match(f.stem) or f.is_symlink():
            continue
        try:
            info, errs = parse_profile(f.read_text())
        except OSError:
            continue
        out.append({"name": f.stem, "valid": not errs, "error": "; ".join(errs), "in_use": f.stem in used, **info})
    return out


def profile_exists(name: str) -> bool:
    return bool(NAME_RE.match(name or "")) and (VPN_DIR / f"{name}.conf").is_file()


def add_profile(name: str, text: str) -> dict:
    """Validate + store a profile (replacing one of the same name). Raises ValueError with a readable reason."""
    name = (name or "").strip()
    if not NAME_RE.match(name):
        raise ValueError("Profile name: 1-32 letters, digits, '_' or '-'.")
    text = (text or "").replace("\r\n", "\n").strip() + "\n"
    if len(text) > MAX_CONF:
        raise ValueError("That profile is too large for a WireGuard config.")
    info, errs = parse_profile(text)
    if errs:
        raise ValueError(" ".join(errs))
    _atomic_private(VPN_DIR / f"{name}.conf", text)
    try:
        os.chmod(VPN_DIR, 0o700)
    except OSError:
        pass
    return {"name": name, **info}


def delete_profile(name: str) -> None:
    if not NAME_RE.match(name or ""):
        raise ValueError("Bad profile name.")
    cfg = load_config()
    users = [m for m, p in cfg["uplinks"].items() if p == name] + (["the Access Point"] if cfg["ap_profile"] == name else [])
    if users:
        raise ValueError(f"Profile '{name}' is still selected for: {', '.join(users)}. Un-select it first.")
    f = VPN_DIR / f"{name}.conf"
    if not f.exists():
        raise FileNotFoundError(name)
    f.unlink()


# ---------------------------------------------------------------------------
# Configuration (which adapter / the AP uses which profile)
# ---------------------------------------------------------------------------

def load_config() -> dict:
    cfg = json.loads(json.dumps(DEFAULT_CFG))
    try:
        stored = json.loads(VPN_CFG.read_text())
        if isinstance(stored, dict):
            for k in DEFAULT_CFG:
                if k in stored:
                    cfg[k] = stored[k]
    except (OSError, ValueError):
        pass
    if not isinstance(cfg["uplinks"], dict):
        cfg["uplinks"] = {}
    cfg["uplinks"] = {str(m).lower(): str(p) for m, p in cfg["uplinks"].items() if p}
    return cfg


def _roles() -> dict[str, str]:
    from network_manager.network_manager import load_roles
    return {str(m).lower(): r for m, r in load_roles().items()}


def eligible_adapters() -> list[dict]:
    """Adapters a VPN may be bound to: role uplink or client only (never ap / pentest / unassigned)."""
    from network_manager.network_manager import list_adapters
    return [{"mac": a["mac"].lower(), "name": a["name"], "friendly_name": a.get("friendly_name") or a["name"],
             "type": a.get("type"), "role": a.get("role"), "state": a.get("state")}
            for a in list_adapters() if a.get("role") in UPLINK_ROLES]


def validate_config(raw: dict) -> tuple[dict, list[str]]:
    errs: list[str] = []
    cfg = {k: raw.get(k, DEFAULT_CFG[k]) for k in DEFAULT_CFG}
    for k in ("uplink_enabled", "uplink_killswitch", "ap_enabled", "ap_killswitch"):
        cfg[k] = bool(cfg[k])
    roles = _roles()
    ups: dict[str, str] = {}
    for mac, prof in (cfg["uplinks"] or {}).items():
        mac, prof = str(mac).strip().lower(), str(prof or "").strip()
        if not prof:
            continue                                   # "no VPN" for this adapter
        if roles.get(mac) not in UPLINK_ROLES:
            errs.append(f"{mac}: a VPN can only be set on an adapter with the 'uplink' or 'client' role "
                        f"(never the AP or pentest adapters).")
        elif not profile_exists(prof):
            errs.append(f"{mac}: VPN profile '{prof}' does not exist.")
        else:
            ups[mac] = prof
    cfg["uplinks"] = ups
    if cfg["uplink_enabled"] and not ups and not errs:
        errs.append("Uplink VPN is switched on but no adapter has a profile selected.")
    prof = str(cfg["ap_profile"] or "").strip()
    cfg["ap_profile"] = prof
    if cfg["ap_enabled"]:
        if not prof:
            errs.append("AP VPN is switched on but no profile is selected.")
        elif not profile_exists(prof):
            errs.append(f"VPN profile '{prof}' does not exist.")
        else:
            info, perrs = parse_profile((VPN_DIR / f"{prof}.conf").read_text())
            if perrs:
                errs.append(f"Profile '{prof}' is invalid: {' '.join(perrs)}")
            elif not info["full_tunnel"]:
                errs.append(f"For the AP the profile's AllowedIPs must include 0.0.0.0/0 (all IPv4 through the VPN); '{prof}' is split-tunnel.")
    return cfg, errs


def save_config(raw: dict) -> tuple[dict, list[str]]:
    merged = load_config()
    merged.update({k: v for k, v in raw.items() if k in DEFAULT_CFG})
    cfg, errs = validate_config(merged)
    if errs:
        return cfg, errs
    _atomic_private(VPN_CFG, json.dumps(cfg, indent=2))
    return cfg, []


def ap_vpn_profile() -> str:
    """Profile the AP's clients should use ('' = AP VPN off). Read by the AP manager for dnsmasq."""
    cfg = load_config()
    return cfg["ap_profile"] if (cfg["ap_enabled"] and cfg["ap_profile"] and profile_exists(cfg["ap_profile"])) else ""


# ---------------------------------------------------------------------------
# Helper calls
# ---------------------------------------------------------------------------

def _helper(*args: str, timeout: int = 60) -> tuple[bool, str]:
    try:
        r = subprocess.run(["sudo", HELPER_BIN, *args], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return False, str(exc)
    if r.returncode != 0:
        lines = [ln for ln in (r.stderr or "").strip().splitlines() if ln.strip()]
        msg = lines[-1].split("[helper]", 1)[-1].strip() if lines else f"helper exited {r.returncode}"
        return False, msg
    return True, (r.stdout or "").strip()


def _state(which: str) -> dict:
    out: dict[str, str] = {}
    try:
        for ln in (RUN_DIR / f"onryo-vpn-{which}.state").read_text().splitlines():
            k, _, v = ln.partition("=")
            out[k] = v
    except OSError:
        pass
    return out


def _iface_exists(which: str) -> bool:
    return Path("/sys/class/net", TUNNEL_IFACES[which]).exists()


# ---------------------------------------------------------------------------
# Uplink VPN
# ---------------------------------------------------------------------------

def carrier_iface() -> str | None:
    """The interface holding the lowest-metric IPv4 default route (the link the server really uses)."""
    try:
        r = subprocess.run(["ip", "-4", "route", "show", "default"], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    best: tuple[int, str] | None = None
    for ln in r.stdout.splitlines():
        m = re.search(r"\bdev (\S+)", ln)
        if not m or m.group(1) in TUNNEL_IFACES.values():
            continue
        mm = re.search(r"\bmetric (\d+)", ln)
        metric = int(mm.group(1)) if mm else 0
        if best is None or metric < best[0]:
            best = (metric, m.group(1))
    return best[1] if best else None


def _iface_mac(iface: str) -> str | None:
    try:
        return Path(f"/sys/class/net/{iface}/address").read_text().strip().lower()
    except OSError:
        return None


_lock = threading.Lock()
_last_fail: tuple[tuple, float] | None = None


def reconcile_uplink(force: bool = False) -> tuple[bool, str]:
    """Make the uplink tunnel match the configuration for the adapter that currently carries the
    default route. Cheap when nothing changed (reads a state file); called every few seconds by the
    API watchdog, after every settings change and at boot."""
    global _last_fail
    with _lock:
        cfg = load_config()
        st = _state("uplink")
        active = bool(st)
        want: tuple[str, int] | None = None
        carrier = carrier_iface()
        why = ""
        if not cfg["uplink_enabled"]:
            why = "uplink VPN is off"
        elif carrier is None:
            # no default route at all: keep an active tunnel (and its kill switch) as it is
            return True, "no default route; leaving the uplink VPN as it is"
        else:
            mac = _iface_mac(carrier) or ""
            if _roles().get(mac) not in UPLINK_ROLES:
                why = f"{carrier} is not an uplink/client adapter"
            else:
                prof = cfg["uplinks"].get(mac, "")
                if not prof or not profile_exists(prof):
                    why = f"no VPN selected for {carrier}"
                else:
                    want = (prof, int(cfg["uplink_killswitch"]))
        if want is None:
            if active or _iface_exists("uplink"):
                ok, msg = _helper("vpn-down", "uplink")
                return ok, ("uplink VPN removed: " + why) if ok else msg
            return True, why
        healthy = (active and st.get("profile") == want[0] and st.get("killswitch") == str(want[1])
                   and st.get("status") == "up" and _iface_exists("uplink"))
        if healthy and not force:
            return True, "uplink VPN already up"
        key = (want, carrier)
        if not force and _last_fail and _last_fail[0] == key and time.time() - _last_fail[1] < 60:
            return False, "retrying shortly (last attempt failed)"
        ok, msg = _helper("vpn-up", "uplink", want[0], str(want[1]), carrier)
        _last_fail = None if ok else (key, time.time())
        return (True, f"uplink VPN '{want[0]}' up on {carrier}") if ok else (False, msg)


# ---------------------------------------------------------------------------
# AP VPN (called by the AP manager once the AP address is up)
# ---------------------------------------------------------------------------

def apply_ap(iface: str, restart_dns: bool = False) -> tuple[bool, str]:
    """Bring the AP clients' tunnel in line with the config. Never raises; returns (ok, message)."""
    cfg = load_config()
    prof = ap_vpn_profile()
    extra = ["restart-dns"] if restart_dns else []
    if not prof:
        if _state("ap") or _iface_exists("ap"):
            ok, msg = _helper("vpn-down", "ap", *extra)
            return ok, "AP VPN removed" if ok else msg
        if restart_dns:
            _helper("vpn-down", "ap", "restart-dns")      # dnsmasq config changed: pick it up
        return True, ""
    ok, msg = _helper("vpn-up", "ap", prof, str(int(cfg["ap_killswitch"])), iface, *extra)
    return (True, f"AP clients go through VPN '{prof}'") if ok else (False, msg)


# ---------------------------------------------------------------------------
# Status for the GUI / CLI
# ---------------------------------------------------------------------------

def status() -> dict:
    ok, out = _helper("vpn-status", timeout=20)
    kv: dict[str, str] = {}
    if ok:
        for ln in out.splitlines():
            k, _, v = ln.partition("=")
            kv[k.strip()] = v.strip()
    res: dict[str, Any] = {"helper_ok": ok, "helper_error": "" if ok else out,
                           "wg_installed": kv.get("wg") == "yes", "carrier": carrier_iface()}
    for w in ("uplink", "ap"):
        d: dict[str, Any] = {"active": kv.get(f"{w}.active") == "1"}
        if d["active"]:
            hs = int(kv.get(f"{w}.handshake") or 0)
            age = int(time.time()) - hs if hs else None
            tr = (kv.get(f"{w}.transfer") or "").split()
            d.update({
                "profile": kv.get(f"{w}.profile", ""), "carrier": kv.get(f"{w}.carrier", ""),
                "killswitch": kv.get(f"{w}.killswitch") == "1", "state": kv.get(f"{w}.status", ""),
                "iface_up": kv.get(f"{w}.iface_up") == "1", "handshake_age": age,
                "connected": age is not None and age < 180,
                "endpoint": kv.get(f"{w}.endpoint", ""), "subnet": kv.get(f"{w}.subnet", ""),
                "rx": int(tr[0]) if len(tr) == 2 and tr[0].isdigit() else None,
                "tx": int(tr[1]) if len(tr) == 2 and tr[1].isdigit() else None,
            })
        res[w] = d
    return res
