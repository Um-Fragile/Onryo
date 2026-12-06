#!/bin/bash
# Onryo network manager – boot-time network setup.
# Reads /etc/onryo/network-roles.json and /etc/onryo/wifi-networks.json,
# assigns roles, and brings up the access point (OnryoAP), the optional management AP, uplink, and client
# connections.
#
# IMPORTANT ordering/behavior guarantees:
#   1. The access point (role "ap", the OnryoAP) is always created and started if an
#      adapter is assigned that role, REGARDLESS of whether the uplink is
#      connected. The AP must never be gated on uplink status.
#   2. The uplink (role "uplink") can be either wired (ethernet) or
#      wireless. If it is wireless, it is connected using the same
#      saved-network list as the "client" role. Ethernet is never assumed
#      or defaulted to anywhere in this script; it is only used if an
#      operator has explicitly assigned the "uplink"/"client" role to an
#      ethernet adapter (normally done from the web GUI).

set -uo pipefail
LOG="/var/log/onryo/netmgr.log"
mkdir -p "$(dirname "$LOG")"

# Under systemd stdout is ALREADY appended to $LOG (StandardOutput=append:), so only tee
# when run by hand -- teeing as well wrote every line twice.
log() {
  local line; line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [netmgr] $*"
  if [[ -t 1 ]]; then echo "$line" | tee -a "$LOG"; else echo "$line"; fi
}

ONRYO_HOME="${ONRYO_HOME:-/opt/onryo}"
ROLES_FILE="/etc/onryo/network-roles.json"
WIFI_FILE="/etc/onryo/wifi-networks.json"

# `netmgr-boot.sh stop` (used by onryo-netmgr.service ExecStop / `onryo stop`):
# stop the AP daemons and release the AP address. Wi-Fi client links are left
# to NetworkManager.
if [[ "${1:-}" == "stop" ]]; then
  log "Stopping Onryo AP daemons"
  systemctl stop onryo-dnsmasq.service onryo-hostapd.service onryo-mgmt-dnsmasq.service onryo-mgmt-hostapd.service 2>&1 | tee -a "$LOG" || true
  # remove the AP's internet-sharing (NAT) rules; netmgr re-adds them when it starts the AP
  for H in /opt/onryo/backend/privileged_helper/helper.sh "$(dirname "$0")/../privileged_helper/helper.sh"; do
    [[ -x "$H" ]] && { "$H" ap-share off 2>&1 | tee -a "$LOG" || true; "$H" vpn-down all 2>&1 | tee -a "$LOG" || true; "$H" mgmt-fw off 2>&1 | tee -a "$LOG" || true; break; }
  done
  if [[ -f "$ROLES_FILE" ]]; then
    python3 - <<'PYSTOP' 2>&1 | tee -a "$LOG" || true
import json, pathlib, subprocess
roles = json.load(open("/etc/onryo/network-roles.json"))
for mac, role in roles.items():
    if role not in ("ap", "mgmt"):
        continue
    for p in pathlib.Path("/sys/class/net").iterdir():
        try:
            if (p / "address").read_text().strip() == mac:
                subprocess.run(["ip", "addr", "flush", "dev", p.name])
                print(f"[netmgr] released {role} AP address on {p.name}")
        except Exception:
            pass
PYSTOP
  fi
  exit 0
fi

log "Onryo network manager starting"

if [[ ! -f "$ROLES_FILE" ]]; then
  log "No roles file at $ROLES_FILE – skipping network setup"
  exit 0
fi

log "Roles file found: $ROLES_FILE"

# Parse roles using python (already installed as a dependency)
ONRYO_HOME="$ONRYO_HOME" python3 - <<'PYEOF'
import json, subprocess, sys, os, pathlib, time

ONRYO_HOME = os.environ.get("ONRYO_HOME", "/opt/onryo")
sys.path.insert(0, ONRYO_HOME)
sys.path.insert(0, os.path.join(ONRYO_HOME, "backend"))

ROLES_FILE = "/etc/onryo/network-roles.json"
WIFI_FILE  = "/etc/onryo/wifi-networks.json"

try:
    roles = json.loads(open(ROLES_FILE).read())
except Exception as e:
    print(f"[netmgr] Failed to read roles: {e}")
    sys.exit(0)


def resolve_iface(mac):
    for p in pathlib.Path("/sys/class/net").iterdir():
        try:
            addr = (p / "address").read_text().strip()
            if addr == mac:
                return p.name
        except Exception:
            pass
    return None


def is_wireless(iface):
    base = pathlib.Path("/sys/class/net") / iface
    return (base / "wireless").exists() or (base / "phy80211").exists()


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"[netmgr] WARN: {' '.join(cmd)} -> {r.stderr.strip()}")
    return r


def wait_iface(mac, timeout=45):
    """USB adapters (out-of-tree drivers) can show up well after boot reaches
    this point; wait for the MAC to appear instead of failing on a bad name."""
    import time
    end = time.time() + timeout
    while True:
        iface = resolve_iface(mac)
        if iface or time.time() >= end:
            return iface
        time.sleep(1)


FAILED = []
uplink_iface  = None
client_iface  = None
ap_iface      = None
pentest_iface = None
mgmt_iface    = None

for mac, role in roles.items():
    if role not in ("uplink", "client", "ap", "mgmt", "pentest"):
        continue            # 'unassigned' and stray keys such as "comment"
    iface = wait_iface(mac)
    if not iface:
        print(f"[netmgr] WARN: adapter {mac} (role {role}) not present after 45s - skipping it")
        continue
    print(f"[netmgr] {mac} -> {iface} ({role})")
    if role == "uplink":  uplink_iface  = iface
    if role == "client":  client_iface  = iface
    if role == "ap":      ap_iface      = iface
    if role == "mgmt":    mgmt_iface    = iface
    if role == "pentest": pentest_iface = iface

# ---------------------------------------------------------------------
# 1. The OnryoAP (role "ap") – ALWAYS created and started if an "ap"
#    adapter is assigned, independent of uplink connectivity. This must
#    run first and must not be short-circuited by failures elsewhere.
# ---------------------------------------------------------------------
if ap_iface:
    try:
        from network_manager.ap_manager import APManager
        from network_manager.network_manager import bridge_add

        ap_mgr = APManager()
        cfg = ap_mgr.get_config()
        cfg["iface"] = ap_iface
        ap_mgr.save_config(cfg)
        print(f"[netmgr] AP config: ssid={cfg.get('ssid')!r} band={cfg.get('band')} ch={cfg.get('channel')} "
              f"width={cfg.get('width', 20)} fallback={'on' if cfg.get('ap_fallback', True) else 'off'}")

        # Bridge AP: if the saved config requests a bridge, make sure the
        # bridge device exists first so hostapd's bridge= directive can
        # attach the AP interface to it on start.
        bridge_name = cfg.get("bridge")
        if bridge_name:
            print(f"[netmgr] Ensuring bridge {bridge_name} exists for AP {ap_iface}")
            run("ip", "link", "add", "name", bridge_name, "type", "bridge")
            run("ip", "link", "set", bridge_name, "up")

        run("rfkill", "unblock", "wifi")
        run("nmcli", "device", "set", ap_iface, "managed", "no")
        print(f"[netmgr] Starting the access point on {ap_iface} (regardless of uplink status)")
        ok, msg = ap_mgr.start()
        if ok:
            print(f"[netmgr] Access point started on {ap_iface}: {msg}")
        else:
            print(f"[netmgr] ERROR: access point failed to start on {ap_iface}: {msg}")
            FAILED.append("access point")
    except Exception as exc:
        print(f"[netmgr] ERROR: Exception while starting the access point: {exc}")
        FAILED.append("access point")
else:
    print("[netmgr] No adapter assigned the 'ap' role – skipping the access point")

# ---------------------------------------------------------------------
# 1b. Management AP (role "mgmt"): hidden, host-only access point with no internet. Started
#     if an adapter has the role; independent of the uplink and of the main AP.
# ---------------------------------------------------------------------
if mgmt_iface:
    try:
        from mgmt_ap import mgmt_ap
        run("rfkill", "unblock", "wifi")
        run("nmcli", "device", "set", mgmt_iface, "managed", "no")
        print(f"[netmgr] Starting management AP on {mgmt_iface}")
        ok, msg = mgmt_ap.start()
        if ok:
            print(f"[netmgr] Management AP started on {mgmt_iface}: {msg}")
        else:
            print(f"[netmgr] ERROR: management AP failed to start on {mgmt_iface}: {msg}")
            FAILED.append("management AP (mgmt role)")
    except Exception as exc:
        print(f"[netmgr] ERROR: Exception while starting the management AP: {exc}")
        FAILED.append("management AP (mgmt role)")

# ---------------------------------------------------------------------
# 2. Wireless connections. Both "uplink" and "client" roles can be a
#    wireless adapter; only wireless adapters are ever auto-connected
#    here. Wired ethernet is never assumed/defaulted to -- it is only
#    brought up by NetworkManager's own normal device handling, and is
#    configured explicitly via the web GUI if the operator wants to use
#    it.
# ---------------------------------------------------------------------
try:
    wifi = json.loads(open(WIFI_FILE).read())
except Exception:
    wifi = []
wifi_sorted = sorted(wifi, key=lambda n: -n.get("priority", 0))

wireless_candidates = []
if uplink_iface and is_wireless(uplink_iface):
    wireless_candidates.append(("uplink", uplink_iface))
elif uplink_iface:
    print(f"[netmgr] Uplink adapter {uplink_iface} is wired (ethernet) – leaving to NetworkManager")

if client_iface and is_wireless(client_iface):
    wireless_candidates.append(("client", client_iface))
elif client_iface:
    print(f"[netmgr] Client adapter {client_iface} is wired (ethernet) – leaving to NetworkManager")

def nm_running():
    r = subprocess.run(["nmcli", "-t", "-f", "RUNNING", "general"], capture_output=True, text=True)
    return r.returncode == 0 and r.stdout.strip() == "running"


def nm_connection(iface):
    """Name of the NetworkManager connection currently active on *iface*, else ''."""
    r = subprocess.run(["nmcli", "-t", "-f", "DEVICE,STATE,CONNECTION", "device"], capture_output=True, text=True)
    if r.returncode != 0:
        return ""
    for ln in r.stdout.splitlines():
        parts = ln.split(":", 2)
        if len(parts) == 3 and parts[0] == iface and parts[1] == "connected":
            return parts[2]
    return ""


def nm_prepare(iface):
    """Make sure NetworkManager is up, Wi-Fi is on and it manages *iface*
    (on Ubuntu Server netplan/networkd may otherwise own or ignore it)."""
    if not nm_running():
        run("systemctl", "start", "NetworkManager.service")
        for _ in range(15):
            if nm_running():
                break
            time.sleep(1)
    if not nm_running():
        print("[netmgr] ERROR: NetworkManager is not running/installed - cannot connect Wi-Fi")
        return False
    run("rfkill", "unblock", "wifi")
    run("nmcli", "radio", "wifi", "on")
    run("nmcli", "device", "set", iface, "managed", "yes")
    run("ip", "link", "set", iface, "up")
    return True


for role_name, iface in wireless_candidates:
    connected = False
    usable = [n for n in wifi_sorted if n.get("enabled", True) and n.get("ssid")]
    conn = nm_connection(iface)
    if conn:
        # NetworkManager already has this adapter connected (e.g. a profile created with
        # nmcli/the installer): leave it alone instead of tearing it down and reconnecting.
        print(f"[netmgr] ({role_name}) {iface} is already connected via NetworkManager ('{conn}') - leaving it as is")
        connected = True
    elif not usable:
        print(f"[netmgr] ({role_name}) No saved Wi-Fi networks (empty SSID list) and {iface} is not connected - add one in the web GUI")
    elif nm_prepare(iface):
        run("nmcli", "device", "wifi", "rescan", "ifname", iface)
        time.sleep(4)
        for net in usable:
            ssid = net["ssid"]
            psk  = net.get("psk", "")
            for attempt in (1, 2, 3):
                print(f"[netmgr] ({role_name}) Connecting {iface} to '{ssid}' (attempt {attempt}/3)")
                cmd = ["nmcli", "--wait", "30", "device", "wifi", "connect", ssid]
                if psk:
                    cmd += ["password", psk]
                cmd += ["ifname", iface]
                r = run(*cmd)
                if r.returncode == 0:
                    print(f"[netmgr] ({role_name}) Connected to {ssid} via {iface}")
                    connected = True
                    break
                time.sleep(5)
                run("nmcli", "device", "wifi", "rescan", "ifname", iface)
            if connected:
                break
        if not connected:
            print(f"[netmgr] ({role_name}) Could not connect {iface} to any saved network")
            FAILED.append(f"{role_name} wifi")

# Optional VPN on the uplink (off unless enabled in the web GUI; the API watchdog keeps it matched later)
try:
    from vpn_manager import vpn_manager as _vpn
    if _vpn.load_config().get("uplink_enabled"):
        _ok, _msg = _vpn.reconcile_uplink()
        print(f"[netmgr] uplink VPN: {_msg}")
except Exception as exc:
    print(f"[netmgr] WARN: uplink VPN skipped: {exc}")

# Re-create bridges saved from the web GUI (by MAC) now that the AP is up.
try:
    from network_manager.network_manager import restore_bridges
    for who, ok, msg in restore_bridges():
        print(f"[netmgr] bridge: {'restored ' + msg if ok else 'WARN could not restore ' + str(who) + ': ' + msg}")
except Exception as exc:
    print(f"[netmgr] WARN: bridge restore skipped: {exc}")

# Leave pentest adapter unmanaged (NM hands-off)
if pentest_iface:
    run("nmcli", "device", "set", pentest_iface, "managed", "no")
    print(f"[netmgr] {pentest_iface} set unmanaged (pentest mode)")

# Pentest uplink: only if the operator enabled it AND set it to start automatically (both default off)
try:
    from pentest_net.pentest_net import autostart as _pt_autostart
    print("[netmgr] " + _pt_autostart())
except Exception as exc:
    print(f"[netmgr] WARN: pentest autostart skipped: {exc}")

if FAILED:
    print("[netmgr] Setup finished WITH FAILURES: " + ", ".join(FAILED))
    sys.exit(2)
print("[netmgr] Boot-time network setup complete")
PYEOF
PYRC=$?

if [[ $PYRC -ne 0 ]]; then
  log "Network manager finished with failures (exit $PYRC) - see lines above; 'onryo -status' summarises them"
  exit "$PYRC"
fi
log "Network manager boot complete"
