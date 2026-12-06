"""
Onryo – Management AP: an optional second access point used ONLY to administer this host
(web GUI + SSH) when the uplink is unavailable or you do not want to use it.

  * Role      : an adapter given the 'mgmt' role (Network > Adapters). No role = no management AP.
  * Hidden    : the SSID is not broadcast by default (clients must type the name); WPA2-PSK as usual.
                Hiding the name is not a security measure on its own, the passphrase is.
  * No internet: nothing is forwarded to or from it, no NAT, no DNS service, no default router is
                handed out, and the VPN feature never applies to it (the helper refuses it).
  * Host only : the firewall (own ONRYO-M* chains, rebuilt on every start, removed on stop) lets its
                clients reach only DHCP, ping, the Onryo web GUI port and SSH on this host (the GUI
                and SSH rules are individually switchable), and drops everything else, IPv6 included.
  * Separate  : own hostapd/dnsmasq units (onryo-mgmt-*), own configs and lease file, own subnet
                (default 192.168.43.0/24), independent of the main 'OnryoAP'.

Same radio rules as the main AP (hostapd config renderer, optional fallback to 2.4 GHz ch6 HT20).
"""

from __future__ import annotations

import ipaddress
import json
import logging
import os
import re
import secrets
import shutil
import string
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from network_manager import ap_manager as _apm
from network_manager.ap_manager import (
    CHANNELS_2G, CHANNELS_5G, _helper, _other_ipv4_nets, _write_private,
    render_dnsmasq_conf, render_hostapd_conf, validate_net_settings,
)

logger = logging.getLogger("onryo.mgmt_ap")

_ETC          = Path(os.environ.get("ONRYO_ETC", "/etc/onryo"))
CONFIG_FILE   = Path(os.environ.get("ONRYO_MGMT_CONFIG", str(_ETC / "mgmt-ap.json")))
HOSTAPD_CONF  = Path(os.environ.get("ONRYO_MGMT_HOSTAPD_CONF", str(_ETC / "hostapd-mgmt.conf")))
DNSMASQ_CONF  = Path(os.environ.get("ONRYO_MGMT_DNSMASQ_CONF", str(_ETC / "dnsmasq-mgmt.conf")))
LEASE_FILE    = os.environ.get("ONRYO_MGMT_LEASES", "/var/lib/misc/dnsmasq-mgmt.leases")
ROLES_FILE    = os.environ.get("ONRYO_NET_ROLES", "/etc/onryo/network-roles.json")
ROLE          = "mgmt"
HOSTAPD_UNIT  = "onryo-mgmt-hostapd"

DEFAULTS: dict[str, Any] = {
    "ssid":             "OnryoMgmt",
    "password":         "",            # generated on first use (never a shared default)
    "hidden":           True,          # do not broadcast the SSID
    "band":             "bg",
    "channel":          6,
    "width":            20,
    "ieee80211ac":      False,
    "country":          "US",
    "ap_fallback":      True,
    "client_isolation": True,          # management clients cannot reach each other
    "ap_ip":            "192.168.43.1",
    "ap_prefix":        24,
    "dhcp_start":       "192.168.43.10",
    "dhcp_end":         "192.168.43.50",
    "dhcp_lease":       "12h",
    "allow_gui":        True,          # clients may open the Onryo web GUI
    "allow_ssh":        True,          # clients may open SSH
    "ssh_port":         22,
}
KEYS = tuple(DEFAULTS)

_SSID_BAD = re.compile(r"[\x00-\x1f\x7f]")


def _new_password() -> str:
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(16))


def resolve_role_iface() -> str | None:
    """Interface of the adapter holding the 'mgmt' role (roles are stored by MAC)."""
    try:
        roles = json.loads(Path(ROLES_FILE).read_text())
    except Exception:
        return None
    for mac, role in roles.items():
        if role != ROLE:
            continue
        for p in Path("/sys/class/net").iterdir():
            try:
                if (p / "address").read_text().strip().lower() == mac.lower():
                    return p.name
            except OSError:
                pass
    return None


def get_config() -> dict[str, Any]:
    cfg = dict(DEFAULTS)
    try:
        stored = json.loads(CONFIG_FILE.read_text())
        if isinstance(stored, dict):
            cfg.update({k: stored[k] for k in KEYS if k in stored})
    except (OSError, ValueError):
        pass
    if not cfg["password"]:
        cfg["password"] = _new_password()
        try:
            _write_private(CONFIG_FILE, json.dumps(cfg, indent=2))     # keep it: it must not change on every read
        except OSError as exc:
            logger.warning("could not persist the generated management AP password: %s", exc)
    return cfg


def public_config() -> dict[str, Any]:
    return get_config()


def validate(raw: dict, iface: str | None = None) -> tuple[dict, list[str]]:
    """Validate + normalise. Anything missing takes the stored value. Returns (cfg, errors)."""
    cur = get_config()
    cfg = {k: raw.get(k, cur[k]) for k in KEYS}
    errs: list[str] = []

    ssid = str(cfg["ssid"]).strip()
    if not ssid or len(ssid.encode()) > 32 or _SSID_BAD.search(ssid):
        errs.append("SSID must be 1-32 bytes without control characters.")
    cfg["ssid"] = ssid
    pw = str(cfg["password"])
    if not 8 <= len(pw) <= 63 or any(ord(ch) < 32 or ord(ch) > 126 for ch in pw):
        errs.append("Password must be 8-63 printable ASCII characters.")
    for k in ("hidden", "ieee80211ac", "ap_fallback", "client_isolation", "allow_gui", "allow_ssh"):
        cfg[k] = bool(cfg[k])

    if cfg["band"] not in ("bg", "a"):
        errs.append("Band must be 'bg' (2.4 GHz) or 'a' (5 GHz).")
    try:
        ch = int(cfg["channel"])
        if ch not in (CHANNELS_5G if cfg["band"] == "a" else CHANNELS_2G):
            errs.append(f"Channel {ch} is not valid for the {'5' if cfg['band'] == 'a' else '2.4'} GHz band.")
        cfg["channel"] = ch
    except (TypeError, ValueError):
        errs.append("Channel must be a number.")
    try:
        cfg["width"] = int(cfg["width"])
        if cfg["width"] not in (20, 40, 80):
            errs.append("Channel width must be 20, 40 or 80.")
    except (TypeError, ValueError):
        errs.append("Channel width must be a number.")
    country = str(cfg["country"]).strip().upper()
    if not re.fullmatch(r"[A-Z]{2}", country):
        errs.append("Country must be a two-letter code such as US or DE.")
    cfg["country"] = country
    try:
        sp = int(cfg["ssh_port"])
        if not 1 <= sp <= 65535:
            raise ValueError
        cfg["ssh_port"] = sp
    except (TypeError, ValueError):
        errs.append("SSH port must be 1-65535.")

    # address / DHCP: the main AP's validator (overlap with other interfaces, pool inside subnet, ...)
    net_in = {k: cfg[k] for k in ("ap_ip", "ap_prefix", "dhcp_start", "dhcp_end", "dhcp_lease")}
    net_in.update(dhcp_enabled=True, dns_servers=["1.1.1.1"], dns_mode="relay", dns_domain="", dhcp_reservations=[])
    net, nerrs = validate_net_settings(net_in, _other_ipv4_nets(iface))
    errs += [e for e in nerrs if "DNS" not in e]
    for k in ("ap_ip", "ap_prefix", "dhcp_start", "dhcp_end", "dhcp_lease"):
        cfg[k] = net[k]
    return cfg, errs


def save_config(raw: dict) -> tuple[dict, list[str]]:
    cfg, errs = validate(raw, resolve_role_iface())
    if errs:
        return cfg, errs
    _write_private(CONFIG_FILE, json.dumps(cfg, indent=2))
    return cfg, []


def is_running() -> bool:
    return subprocess.run(["systemctl", "is-active", "--quiet", HOSTAPD_UNIT]).returncode == 0


def write_configs(iface: str, cfg: dict) -> None:
    _write_private(HOSTAPD_CONF, render_hostapd_conf(
        iface, cfg["ssid"], cfg["password"], int(cfg["channel"]), cfg["band"], int(cfg["width"]),
        bool(cfg["ieee80211ac"]), None, cfg["country"],
        hidden=bool(cfg["hidden"]), isolate=bool(cfg["client_isolation"])))
    mask = str(ipaddress.ip_network(f"{cfg['ap_ip']}/{cfg['ap_prefix']}", strict=False).netmask)
    _write_private(DNSMASQ_CONF, render_dnsmasq_conf(
        iface=iface, dhcp_start=cfg["dhcp_start"], dhcp_end=cfg["dhcp_end"], dhcp_mask=mask,
        dhcp_lease=cfg["dhcp_lease"], router_ip=cfg["ap_ip"],
        dns_enabled=False, send_gateway=False, leasefile=LEASE_FILE))


def _firewall(iface: str, cfg: dict) -> str:
    gui = _gui_port() if cfg["allow_gui"] else 0
    ssh = int(cfg["ssh_port"]) if cfg["allow_ssh"] else 0
    ok, msg = _helper("mgmt-fw", "on", iface, str(gui), str(ssh))
    return "" if ok else (msg.strip().splitlines() or ["firewall failed"])[-1].split("[helper]")[-1].strip()


def _gui_port() -> int:
    try:
        return int(os.environ.get("ONRYO_PORT", "8080"))
    except ValueError:
        return 8080


def start() -> tuple[bool, str]:
    iface = resolve_role_iface()
    if not iface:
        return False, "No present adapter has the 'mgmt' (management AP) role - assign one on the Adapters & Wi-Fi tab."
    cfg, errs = validate({}, iface)
    if errs:
        return False, "Management AP settings are invalid: " + " ".join(errs)
    try:
        write_configs(iface, cfg)
        ok, msg = _helper("mgmt-setup", iface, f"{cfg['ap_ip']}/{cfg['ap_prefix']}")
        if not ok:
            return False, "setup failed: " + (msg.strip().splitlines() or ["?"])[-1].split("[helper]")[-1].strip()
        # firewall BEFORE the radio comes up: from the first beacon on, clients reach the host only
        fw_err = _firewall(iface, cfg)
        if fw_err:
            _helper("mgmt-teardown", iface)
            return False, ("Not started: the management AP's firewall could not be applied (" + fw_err
                           + "), and it must never run without it.")
        ok, msg = _helper("mgmt-start-daemons")
        note = ""
        if not ok and cfg.get("ap_fallback", True):
            compat = dict(cfg, band="bg", channel=6, width=20, ieee80211ac=False)
            if any(cfg[k] != compat[k] for k in ("band", "channel", "width", "ieee80211ac")):
                write_configs(iface, compat)
                ok2, msg2 = _helper("mgmt-start-daemons")
                if ok2:
                    ok, note = True, " (FALLBACK profile: 2.4 GHz ch 6, HT20 - the configured settings failed: " \
                                     + (msg.strip().splitlines() or ["?"])[-1] + ")"
                else:
                    write_configs(iface, cfg)
                    msg = msg + " | fallback also failed: " + msg2
        if not ok:
            _helper("mgmt-teardown", iface)
            return False, "start failed: " + (msg.strip().splitlines() or ["?"])[-1].split("[helper]")[-1].strip()
        return True, "Management AP started" + (" (hidden SSID)" if cfg["hidden"] else "") + note
    except Exception as exc:                     # noqa: BLE001
        return False, str(exc)


def stop() -> tuple[bool, str]:
    iface = resolve_role_iface() or "none"
    try:
        ok, msg = _helper("mgmt-teardown", iface)
        HOSTAPD_CONF.unlink(missing_ok=True)
        DNSMASQ_CONF.unlink(missing_ok=True)
        return ok, "Management AP stopped" if ok else msg
    except Exception as exc:                     # noqa: BLE001
        return False, str(exc)


def save_and_apply(raw: dict, apply: bool) -> tuple[bool, str, dict]:
    cfg, errs = save_config(raw)
    if errs:
        return False, " ".join(errs), cfg
    if not apply:
        return True, ("Saved. " + ("Use Save & apply (or restart the management AP) for the change to take effect."
                                    if is_running() else "The management AP is not running; the settings are used when it starts.")), cfg
    if not is_running():
        return True, "Saved. The management AP is not running; the settings are used when it starts.", cfg
    ok, msg = start()
    return ok, ("Saved and applied: " + msg) if ok else ("Saved, but restarting the management AP failed: " + msg), cfg


def regen_password() -> str:
    pw = _new_password()
    cfg = get_config()
    cfg["password"] = pw
    _write_private(CONFIG_FILE, json.dumps(cfg, indent=2))
    return pw


def clients() -> list[dict[str, str]]:
    out: list[dict[str, str]] = []
    try:
        for line in Path(LEASE_FILE).read_text().splitlines():
            p = line.split()
            if len(p) >= 4:
                out.append({"mac": p[1], "ip": p[2], "hostname": p[3]})
    except OSError:
        pass
    return out


def status() -> dict[str, Any]:
    iface = resolve_role_iface()
    return {"role_assigned": iface is not None, "iface": iface, "running": bool(iface) and is_running()}
