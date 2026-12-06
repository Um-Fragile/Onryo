#!/bin/bash
# =============================================================================
# Onryo – install.sh
# Run as root (or via sudo). Idempotent – safe to re-run.
# Usage: sudo ./install.sh [--non-interactive --config preseed.json]
# =============================================================================

set -euo pipefail

ONRYO_USER="onryo"
ONRYO_HOME="/opt/onryo"
ETC_DIR="/etc/onryo"
LOG_DIR="/var/log/onryo"
INSTALL_LOG="$LOG_DIR/install.log"
SYSTEMD_DIR="/etc/systemd/system"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

NON_INTERACTIVE=0
PRESEED=""

# ---- Argument parsing -------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --non-interactive) NON_INTERACTIVE=1 ;;
    --config) PRESEED="$2"; shift ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
  shift
done

# ---- Logging ----------------------------------------------------------------
mkdir -p "$LOG_DIR"
exec > >(tee -a "$INSTALL_LOG") 2>&1

log()  { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [install] $*"; }
die()  { log "ERROR: $*"; exit 1; }
ask()  {
  local prompt="$1" default="$2" var="$3"
  if [[ $NON_INTERACTIVE -eq 1 ]]; then
    eval "$var='$default'"
    return
  fi
  read -rp "$prompt [$default]: " input
  eval "$var='${input:-$default}'"
}
# preseed_get KEY DEFAULT – read a top-level key out of the preseed JSON
# (if one was supplied via --config), falling back to DEFAULT otherwise.
# Returns the value as a plain string ("true"/"false" for booleans).
preseed_get() {
  local key="$1" default="$2"
  if [[ -z "$PRESEED" || ! -f "$PRESEED" ]]; then
    echo "$default"
    return
  fi
  python3 -c "
import json
try:
    data = json.load(open('$PRESEED'))
    val = data.get('$key', '$default')
    print(str(val).lower() if isinstance(val, bool) else val)
except Exception:
    print('$default')
" 2>/dev/null || echo "$default"
}

log "=== Onryo installer starting ==="

# ---- Pre-flight checks ------------------------------------------------------
[[ "$(id -u)" -eq 0 ]] || die "Must run as root"

OS_ID=$(. /etc/os-release && echo "$ID")
[[ "$OS_ID" == "ubuntu" ]] || log "WARN: Expected Ubuntu, got $OS_ID – proceeding anyway"

ARCH=$(uname -m)
log "Architecture: $ARCH | OS: $OS_ID"

# Count wireless adapters
WIFI_COUNT=$(ls /sys/class/ieee80211 2>/dev/null | wc -l)
ETH_COUNT=$(ls /sys/class/net | grep -E '^(eth|en)' | wc -l || true)
log "Detected $WIFI_COUNT wireless adapter(s), $ETH_COUNT ethernet adapter(s)"
if [[ $WIFI_COUNT -lt 3 ]]; then
  log "WARN: Expected 3 wireless adapters, found $WIFI_COUNT. If an adapter is plugged in but not listed here, its driver probably isn't installed yet -- driver_setup.sh (run automatically below) handles the TP-Link Archer T3U/Nano and ALFA AWUS036ACH/AXML adapters; re-run it standalone any time."
fi

# ---- Install OS dependencies ------------------------------------------------
log "Installing OS dependencies..."
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  python3 python3-venv python3-pip \
  sqlite3 \
  hostapd dnsmasq \
  iw rfkill wpasupplicant \
  iptables \
  network-manager \
  udev \
  iproute2 iputils-ping \
  curl wget git \
  build-essential \
  --no-install-recommends

# ---- Optional packages (pentest uplink) ---------------------------------------
# NEVER part of the required list above: a package that does not exist on this Ubuntu release (e.g.
# isc-dhcp-client was dropped from newer releases) must not abort the whole install.
install_optional() {      # install_optional <label> <pkg> [<pkg> ...]  -> installs the FIRST package that exists
  local label="$1" pkg; shift
  for pkg in "$@"; do
    dpkg -s "$pkg" >/dev/null 2>&1 && { log "$label: $pkg already installed"; return 0; }
  done
  for pkg in "$@"; do
    if apt-cache show "$pkg" >/dev/null 2>&1 && apt-cache policy "$pkg" 2>/dev/null | grep -q 'Candidate: [^(]'; then
      if DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$pkg"; then
        log "$label: installed $pkg"; return 0
      fi
    fi
  done
  log "WARN: $label: none of ($*) could be installed - the related feature will be limited (see the web GUI)."
  return 1
}
install_optional "Packet capture (tcpdump)" tcpdump || true
# WireGuard for the optional VPN (Network > VPN). Only needed if you use that feature.
install_optional "VPN (WireGuard)" wireguard-tools || true

# ---- Wireless adapter drivers (TP-Link Archer T3U/Nano, ALFA AWUS036ACH/AC,
#      ALFA AWUS036AXM/AXML) -------------------------------------------------
# Best-effort: a driver build failure here must not abort the rest of the
# install -- re-run driver_setup.sh standalone later (e.g. after a kernel
# upgrade, or once matching kernel headers are available). This is the base
# project's job; plugins never detect chipsets or install drivers themselves.
if [[ -f "$REPO_DIR/driver_setup.sh" ]]; then
  log "Setting up wireless adapter drivers (88x2bu / 88XXau / mt7921u)..."
  # driver_setup.sh already SKIPS any adapter family whose driver is working
  # (bound to the plugged-in adapter, or built+installed by DKMS for this
  # kernel) and rebuilds half-built DKMS entries cleanly. Whether to PURGE
  # existing out-of-tree drivers first is the operator's call: asked here
  # (default NO); unattended installs read "purge_wireless_drivers" from the
  # preseed file (default false).
  if [[ $NON_INTERACTIVE -eq 0 ]]; then
    read -rp "Purge existing wireless drivers (DKMS 88x2bu/88XXau etc.) before installing? Only needed if earlier builds are broken. (yes/no) [no]: " PURGE_DRIVERS_ANSWER
    PURGE_DRIVERS_ANSWER="${PURGE_DRIVERS_ANSWER:-no}"
  else
    PURGE_DRIVERS_ANSWER=$(preseed_get "purge_wireless_drivers" "false")
  fi
  case "$PURGE_DRIVERS_ANSWER" in
    yes|y|true|1) DRIVER_PURGE_FLAG="--purge" ;;
    *)            DRIVER_PURGE_FLAG="--no-purge" ;;
  esac
  # REPAIR: detect every wireless adapter; any that has no working driver gets one
  # (in-kernel driver unblocked/loaded first, DKMS only as a last resort). Asked
  # separately because it may comment out third-party modprobe.d blacklist entries
  # (backed up first). Default NO; run later with: sudo onryo -repair-drivers
  if [[ $NON_INTERACTIVE -eq 0 ]]; then
    read -rp "Repair wireless adapters that have no working driver (re-enable in-kernel drivers blocked by blacklists, load firmware, rebuild DKMS as a last resort)? (yes/no) [no]: " REPAIR_DRIVERS_ANSWER
    REPAIR_DRIVERS_ANSWER="${REPAIR_DRIVERS_ANSWER:-no}"
  else
    REPAIR_DRIVERS_ANSWER=$(preseed_get "repair_wireless_drivers" "false")
  fi
  DRIVER_EXTRA_FLAGS=()
  case "$REPAIR_DRIVERS_ANSWER" in
    yes|y|true|1) DRIVER_EXTRA_FLAGS+=("--repair") ;;
  esac
  # The safety net (roll back any wireless driver this run broke) is ON unless the
  # preseed sets auto_repair_drivers=false.
  case "$(preseed_get "auto_repair_drivers" "true")" in
    false|no|0) DRIVER_EXTRA_FLAGS+=("--no-auto-repair") ;;
  esac
  bash "$REPO_DIR/driver_setup.sh" "$DRIVER_PURGE_FLAG" "${DRIVER_EXTRA_FLAGS[@]}" || log "WARNING: driver_setup.sh reported problems; re-run it manually to retry (sudo onryo -repair-drivers, or sudo ./driver_setup.sh --repair), or use the Network page's 'Install/Update Wireless Drivers' button once Onryo is running."
fi

# ---- Docker (optional) -------------------------------------------------------
if [[ $NON_INTERACTIVE -eq 0 ]]; then
  read -rp "Install Docker? (yes/no) [yes]: " INSTALL_DOCKER_ANSWER
  INSTALL_DOCKER_ANSWER="${INSTALL_DOCKER_ANSWER:-yes}"
else
  INSTALL_DOCKER_ANSWER=$(preseed_get "install_docker" "true")
fi
case "$INSTALL_DOCKER_ANSWER" in
  yes|true|1) INSTALL_DOCKER=1 ;;
  *) INSTALL_DOCKER=0 ;;
esac

if [[ $INSTALL_DOCKER -eq 1 ]]; then
  if ! command -v docker &>/dev/null; then
    log "Installing Docker..."
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] \
      https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
  else
    log "Docker already installed: $(docker --version)"
  fi
else
  log "Skipping Docker install (can be installed later from the web GUI's System page)."
fi

# ---- MEGAcmd (optional) -------------------------------------------------------
# MEGAcmd is MEGA's CLI (non-UI) client for MEGA cloud sync. Installed by DEFAULT
# (answer "no" to skip). Installing it does NOT start syncing: sync stays OFF until
# you log in and enable it on the Services page. Same
# pattern as Docker above -- can also be installed/removed later from the GUI.
if [[ $NON_INTERACTIVE -eq 0 ]]; then
  read -rp "Install MEGAcmd (headless MEGA sync client; syncing stays off until you enable it)? (yes/no) [yes]: " INSTALL_MEGACMD_ANSWER
  INSTALL_MEGACMD_ANSWER="${INSTALL_MEGACMD_ANSWER:-yes}"
else
  INSTALL_MEGACMD_ANSWER=$(preseed_get "install_megacmd" "true")
fi
case "$INSTALL_MEGACMD_ANSWER" in
  yes|true|1) INSTALL_MEGACMD=1 ;;
  *) INSTALL_MEGACMD=0 ;;
esac

if [[ $INSTALL_MEGACMD -eq 1 ]]; then
  if ! command -v mega-cmd &>/dev/null; then
    log "Installing MEGAcmd..."
    DIST_VER=$(. /etc/os-release && echo "$VERSION_ID")
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://mega.nz/keys/MEGA_signing.key | gpg --dearmor -o /etc/apt/keyrings/meganz-archive-keyring.gpg
    cat > /etc/apt/sources.list.d/megaio.sources <<EOF
Types: deb
URIs: https://mega.nz/linux/repo/xUbuntu_${DIST_VER}/
Suites: ./
Signed-By: /etc/apt/keyrings/meganz-archive-keyring.gpg
EOF
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y megacmd || log "WARN: MEGAcmd install failed – can retry later from the web GUI's System page."
  else
    log "MEGAcmd already installed"
  fi
else
  log "Skipping MEGAcmd install (can be installed later from the web GUI's System page)."
fi

# ---- Create onryo user and directories --------------------------------------
if ! id "$ONRYO_USER" &>/dev/null; then
  log "Creating system user: $ONRYO_USER"
  useradd --system --home-dir "$ONRYO_HOME" --shell /usr/sbin/nologin --create-home "$ONRYO_USER"
else
  log "User $ONRYO_USER already exists"
fi

# The docker group is created unconditionally and the service user joins it
# (onryo-core.service also lists it in SupplementaryGroups). Without this, Docker
# installed LATER from the web GUI is unusable by the API until a restart.
# Note: docker-group membership is root-equivalent on this host.
getent group docker >/dev/null || groupadd --system docker
usermod -aG docker "$ONRYO_USER" || true

mkdir -p "$ONRYO_HOME" "$ETC_DIR" "$LOG_DIR"
# pentest uplink capture files (tcpdump ring buffers); the helper creates/owns it on first use too
mkdir -p /var/lib/onryo-captures && chown "$ONRYO_USER:$ONRYO_USER" /var/lib/onryo-captures && chmod 750 /var/lib/onryo-captures
chown -R "$ONRYO_USER:$ONRYO_USER" "$ONRYO_HOME" "$LOG_DIR"
# /etc/onryo holds the app-managed config (network roles/names, Wi-Fi list, AP
# config). The onryo service user writes these at runtime from the web GUI, so
# it must OWN the directory -- root:root 0755 would make every runtime config
# save fail with PermissionError. World-readable is fine; group/other get no
# write. (Secrets like the admin hash live in the DB/credentials file, not here.)
chown -R "$ONRYO_USER:$ONRYO_USER" "$ETC_DIR"
chmod 755 "$ETC_DIR"
# VPN profiles (WireGuard private keys): service user only
mkdir -p "$ETC_DIR/vpn" && chown "$ONRYO_USER:$ONRYO_USER" "$ETC_DIR/vpn" && chmod 700 "$ETC_DIR/vpn"

# Per-install session-signing secret (read by onryo-core via EnvironmentFile).
# Generated once and kept across re-runs so existing sessions stay valid.
ENV_FILE="$ETC_DIR/onryo.env"
if ! grep -q '^ONRYO_SESSION_SECRET=' "$ENV_FILE" 2>/dev/null; then
  umask 077
  echo "ONRYO_SESSION_SECRET=$(python3 -c 'import secrets; print(secrets.token_hex(32))')" >> "$ENV_FILE"
  umask 022
fi
chown root:"$ONRYO_USER" "$ENV_FILE"
chmod 640 "$ENV_FILE"

# ---- Copy repo files --------------------------------------------------------
log "Copying framework files to $ONRYO_HOME..."
rsync -a --exclude='.git' --exclude='github-upload' "$REPO_DIR/" "$ONRYO_HOME/"
chown -R "$ONRYO_USER:$ONRYO_USER" "$ONRYO_HOME"

# Privileged helper must be root-owned, not writable by onryo user
chown root:root "$ONRYO_HOME/backend/privileged_helper/helper.sh"
chmod 755 "$ONRYO_HOME/backend/privileged_helper/helper.sh"

# ---- Python virtualenv + dependencies ----------------------------------------
log "Setting up Python virtualenv..."
python3 -m venv "$ONRYO_HOME/venv"
"$ONRYO_HOME/venv/bin/pip" install --quiet --upgrade pip
# Install from the backend requirements manifest so the venv never drifts
# from what the code actually imports (psutil for system_resources,
# inotify-simple for the scanner watcher, etc.).
"$ONRYO_HOME/venv/bin/pip" install --quiet -r "$ONRYO_HOME/backend/requirements.txt"

# ---- sudoers entry for privileged helper ------------------------------------
SUDOERS_FILE="/etc/sudoers.d/onryo"
cat > "$SUDOERS_FILE" <<EOF
# Onryo – allow the onryo user to call the privileged helper
$ONRYO_USER ALL=(root) NOPASSWD: $ONRYO_HOME/backend/privileged_helper/helper.sh
EOF
chmod 440 "$SUDOERS_FILE"
log "Sudoers entry written: $SUDOERS_FILE"

# ---- Interactive configuration prompts -------------------------------------
log "--- Configuration ---"

# Admin password
if [[ $NON_INTERACTIVE -eq 0 ]]; then
  while true; do
    read -rsp "Admin GUI password: " ADMIN_PW; echo
    read -rsp "Confirm password:   " ADMIN_PW2; echo
    [[ "$ADMIN_PW" == "$ADMIN_PW2" ]] && break
    echo "Passwords do not match. Try again."
  done
else
  ADMIN_PW="${PRESEED_ADMIN_PW:-changeme}"
fi
# Salted PBKDF2-HMAC-SHA256, matching backend/auth/auth.py's _hash_pw format.
# Password is passed via the environment (never interpolated into the program)
# so special characters in it can't break or inject into the Python.
ADMIN_HASH=$(ADMIN_PW="$ADMIN_PW" python3 -c '
import hashlib, os
pw = os.environ["ADMIN_PW"].encode()
rounds = 600000
salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha256", pw, salt, rounds)
print(f"pbkdf2_sha256${rounds}${salt.hex()}${dk.hex()}")
')

ask "Initial Wi-Fi SSID (client adapter)"     ""     WIFI_SSID
ask "Initial Wi-Fi password"                   ""     WIFI_PSK
ask "AP hotspot SSID"                          "OnryoAP"  AP_SSID
ask "AP hotspot password"                      "onryo1234" AP_PSK
ask "Enable input lockout? (yes/no)"           "yes"  INPUT_LOCKOUT
ask "Plugin scan directory"                    "/opt/onryo/plugins" SCAN_DIR

INPUT_LOCKOUT_BOOL=1
[[ "$INPUT_LOCKOUT" == "no" ]] && INPUT_LOCKOUT_BOOL=0

# ---- Adapter discovery + friendly names ------------------------------------
log "Running automatic network device discovery..."

# Discover every physical adapter, generate default friendly names, and
# suggest roles for wireless adapters only. Ethernet is NEVER auto-assigned
# a role here -- this deployment is wireless-first; ethernet can still be
# configured later from the web GUI if/when it's available.
DISCOVERY_JSON=$(ONRYO_NET_ROLES="$ETC_DIR/network-roles.json" \
                 ONRYO_NET_NAMES="$ETC_DIR/network-names.json" \
                 PYTHONPATH="$REPO_DIR/backend" \
                 python3 -c "
import json
from network_manager.network_manager import discover_and_autofill
print(json.dumps(discover_and_autofill(assign_roles=True)))
")
echo "$DISCOVERY_JSON" | python3 -c "
import json, sys
adapters = json.load(sys.stdin)
print('')
print('Discovered adapters:')
for a in adapters:
    print(f\"  {a['friendly_name']:<22} {a['name']:<14} {a['type']:<9} role={a['role']:<10} mac={a['mac']}\")
print('')
print('Default friendly names and wireless-adapter role suggestions have been saved.')
print('Review/adjust roles, names, and (optionally) assign ethernet roles from the web GUI once Onryo is running.')
"

if [[ $NON_INTERACTIVE -eq 0 ]]; then
  echo ""
  echo "You can rename adapters or override roles now, or later from the web GUI."
  read -rp "Override any adapter roles now? (yes/no) [no]: " OVERRIDE_ROLES
  if [[ "$OVERRIDE_ROLES" == "yes" ]]; then
    while true; do
      read -rp "Adapter name to change (blank to finish): " OV_IFACE
      [[ -z "$OV_IFACE" ]] && break
      read -rp "New role for $OV_IFACE (uplink/client/ap/pentest/unassigned): " OV_ROLE
      OV_MAC=$(cat "/sys/class/net/$OV_IFACE/address" 2>/dev/null || echo "")
      if [[ -z "$OV_MAC" ]]; then
        echo "Could not resolve MAC for $OV_IFACE – skipping"
        continue
      fi
      PYTHONPATH="$REPO_DIR/backend" ONRYO_NET_ROLES="$ETC_DIR/network-roles.json" \
        python3 -c "
from network_manager.network_manager import set_role
set_role('$OV_MAC', '$OV_ROLE')
print('Set $OV_IFACE ($OV_MAC) -> $OV_ROLE')
"
    done
  fi
fi

# ---- Write config files ------------------------------------------------------
log "Writing /etc/onryo config files..."

mkdir -p "$SCAN_DIR"
chown "$ONRYO_USER:$ONRYO_USER" "$SCAN_DIR"

# directories.json
cat > "$ETC_DIR/directories.json" <<EOF
{
  "directories": ["$SCAN_DIR", "$ONRYO_HOME/containers"]
}
EOF

# wifi-networks.json
if [[ -n "$WIFI_SSID" ]]; then
cat > "$ETC_DIR/wifi-networks.json" <<EOF
[
  {"ssid": "$WIFI_SSID", "psk": "$WIFI_PSK", "priority": 10, "enabled": true}
]
EOF
else
  echo "[]" > "$ETC_DIR/wifi-networks.json"   # no SSID given: add one later from the web GUI
fi

# ap-config.json
cat > "$ETC_DIR/ap-config.json" <<EOF
{
  "ssid": "$AP_SSID",
  "password": "$AP_PSK",
  "channel": 6,
  "band": "bg"
}
EOF

# input-lockout.json
cat > "$ETC_DIR/input-lockout.json" <<EOF
{
  "enabled": $( [[ $INPUT_LOCKOUT_BOOL -eq 1 ]] && echo "true" || echo "false" ),
  "grace_period_seconds": 5
}
EOF

# network-roles.json and network-names.json were already written by the
# automatic discovery step above (discover_and_autofill) -- do NOT
# overwrite them here. Ethernet adapters remain 'unassigned' until the
# operator configures them explicitly from the web GUI.
chown "$ONRYO_USER:$ONRYO_USER" "$ETC_DIR/network-roles.json" "$ETC_DIR/network-names.json" 2>/dev/null || true

# Store admin hash in DB via Python (DB created on first app start)
cat > /tmp/onryo_init_db.py <<'PYEOF'
import sys; sys.path.insert(0, '/opt/onryo')
from backend.db.database import init_db, get_db
init_db()
import os
with get_db() as db:
    db.execute("INSERT INTO app_settings (key,value) VALUES ('admin_pw_hash',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
               (os.environ['ADMIN_HASH'],))
PYEOF
ADMIN_HASH="$ADMIN_HASH" "$ONRYO_HOME/venv/bin/python" /tmp/onryo_init_db.py
chown "$ONRYO_USER:$ONRYO_USER" "$ONRYO_HOME/onryo.db" 2>/dev/null || true

# ---- Install systemd unit files ----------------------------------------------
log "Installing systemd units..."
for unit in "$REPO_DIR/systemd/"*.service "$REPO_DIR/systemd/"*.timer; do
  install -m 644 "$unit" "$SYSTEMD_DIR/"
done
# (99-onryo-input.rules is intentionally NOT installed: the guard polls DRM state
#  itself, and the rule's SIGUSR1 nudge is unnecessary.)

# Cap the boot-time "wait for network" at 60 s. Without a cap, a missing link
# or an unmanaged/unplugged NIC can stall boot (network-online.target) for a
# very long time. A timed-out wait-online unit is non-fatal: boot continues.
# Drop-ins only (vendor units untouched); whichever wait-online unit exists on
# this Ubuntu install (NetworkManager and/or systemd-networkd) is covered.
log "Capping network wait-online at 60s..."
NET_WAIT_TIMEOUT=60
mkdir -p "$SYSTEMD_DIR/NetworkManager-wait-online.service.d" \
         "$SYSTEMD_DIR/systemd-networkd-wait-online.service.d"
cat > "$SYSTEMD_DIR/NetworkManager-wait-online.service.d/onryo-timeout.conf" <<EOF
[Service]
Environment=NM_ONLINE_TIMEOUT=$NET_WAIT_TIMEOUT
TimeoutStartSec=$NET_WAIT_TIMEOUT
EOF
cat > "$SYSTEMD_DIR/systemd-networkd-wait-online.service.d/onryo-timeout.conf" <<EOF
[Service]
ExecStart=
ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --timeout=$NET_WAIT_TIMEOUT
TimeoutStartSec=$NET_WAIT_TIMEOUT
EOF
# networkd-wait-online lives in /lib/systemd on some releases; fix the path if so
if [[ ! -x /usr/lib/systemd/systemd-networkd-wait-online && -x /lib/systemd/systemd-networkd-wait-online ]]; then
  sed -i 's|/usr/lib/systemd/|/lib/systemd/|' "$SYSTEMD_DIR/systemd-networkd-wait-online.service.d/onryo-timeout.conf"
fi

# Update paths in units to point to actual install location
for unit in "$SYSTEMD_DIR"/onryo-*.{service,timer}; do
  sed -i "s|/opt/onryo|$ONRYO_HOME|g" "$unit" 2>/dev/null || true
done

# The AP runs from dedicated onryo-hostapd / onryo-dnsmasq units with their own
# configs. Turn the distro hostapd/dnsmasq services off so they can't grab the
# radio or port 53 (Ubuntu ships hostapd masked and dnsmasq enabled).
systemctl disable --now hostapd.service dnsmasq.service 2>/dev/null || true
systemctl mask hostapd.service 2>/dev/null || true

# `onryo` command (status / start / stop / restart)
install -m 755 "$REPO_DIR/bin/onryo" /usr/local/bin/onryo

systemctl daemon-reload

# Enable (but don't start yet – let boot ordering handle it)
systemctl enable onryo-scan.timer
systemctl enable onryo-scan.service
systemctl enable onryo-netmgr.service
systemctl enable onryo-core.service
systemctl enable onryo-input-guard.service

# ---- Run first scan ---------------------------------------------------------
log "Running initial discovery scan..."
# `python -m backend...` resolves 'backend' from the CURRENT directory. The
# installer is run from the repo checkout (often under someone's home, which the
# 'onryo' user can't even enter), so run from the app root exactly like the
# systemd unit does (WorkingDirectory=/opt/onryo), not from wherever we are.
(cd "$ONRYO_HOME" && sudo -u "$ONRYO_USER" \
    ONRYO_DB="$ONRYO_HOME/onryo.db" \
    ONRYO_DIRS_CONFIG="$ETC_DIR/directories.json" \
    "$ONRYO_HOME/venv/bin/python" -m backend.scanner.scanner) \
  || log "WARN: Initial scan failed (see output above) - the scan service retries on boot"

# ---- Minecraft stack prompt -------------------------------------------------
if [[ $INSTALL_DOCKER -eq 1 ]]; then
  if [[ $NON_INTERACTIVE -eq 0 ]]; then
    read -rp "Enable Minecraft server now? (yes/no) [no]: " MC_ENABLE
  else
    MC_ENABLE="no"
  fi
else
  MC_ENABLE="no"
  log "Docker was not installed – skipping Minecraft server (it requires Docker; enable Docker from the web GUI first if you want it)."
fi

if [[ "$MC_ENABLE" == "yes" ]]; then
  sudo -u "$ONRYO_USER" ONRYO_DB="$ONRYO_HOME/onryo.db" python3 - <<'PYEOF'
import sys; sys.path.insert(0, '/opt/onryo')
from backend.db.database import get_db
with get_db() as db:
    db.execute("UPDATE services SET enabled=1 WHERE name='Minecraft Server'")
PYEOF
  log "Minecraft server enabled."
fi

# ---- Final summary -----------------------------------------------------------
LAN_IP=$(hostname -I | awk '{print $1}')
log "=== Onryo installation complete ==="
echo ""
echo "  Web GUI:      http://$LAN_IP:8080"
echo "  AP SSID:      $AP_SSID"
echo "  AP Password:  $AP_PSK"
echo "  Install log:  $INSTALL_LOG"
echo ""
if [[ $INSTALL_DOCKER -eq 0 ]]; then
  echo "  Docker was NOT installed. Install it anytime from System > Optional Components in the web GUI."
fi
if [[ $INSTALL_MEGACMD -eq 0 ]]; then
  echo "  MEGAcmd was NOT installed. Install it anytime from System > Optional Components in the web GUI."
fi
if [[ $INSTALL_MEGACMD -eq 1 ]] && command -v mega-cmd &>/dev/null; then
  echo "  MEGAcmd is installed; MEGA sync is OFF until you log in and enable it (Services page > MEGA Sync)."
fi
echo ""
echo "  Start Onryo now: sudo onryo -start      (check with: onryo -status)"
echo ""
