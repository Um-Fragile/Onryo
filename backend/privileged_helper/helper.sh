#!/bin/bash
# Onryo – privileged helper (root-owned, narrow scope)
# Called by the non-root onryo service user to perform the handful of
# privileged operations the framework needs.  Never do anything outside
# this explicit allow-list.

set -euo pipefail
LOGFILE="${ONRYO_HELPER_LOG:-/var/log/onryo/helper.log}"
mkdir -p "$(dirname "$LOGFILE")"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [helper] $*" | tee -a "$LOGFILE" >&2; }


# ---- internet sharing for the AP (NAT) -------------------------------------
# Own iptables chains (ONRYO-FWD / ONRYO-NAT) so Docker's and the admin's rules are never
# touched and everything can be removed cleanly. The rules are keyed on the AP interface and
# its subnet only (NOT on a named uplink): traffic leaving through ANY other interface is
# NATed, so it follows whichever link currently has the default route (Wi-Fi uplink,
# ethernet, ...) with no re-configuration. No default route = no internet, nothing leaks.
SYSCTL_FILE="${ONRYO_SYSCTL_FILE:-/etc/sysctl.d/99-onryo-ap.conf}"

share_clear() {
  command -v iptables >/dev/null 2>&1 || return 0
  while iptables -w -D FORWARD -j ONRYO-FWD 2>/dev/null; do :; done
  while iptables -w -t nat -D POSTROUTING -j ONRYO-NAT 2>/dev/null; do :; done
  iptables -w -F ONRYO-FWD 2>/dev/null || true;  iptables -w -X ONRYO-FWD 2>/dev/null || true
  iptables -w -t nat -F ONRYO-NAT 2>/dev/null || true; iptables -w -t nat -X ONRYO-NAT 2>/dev/null || true
}

share_off() {
  share_clear
  rm -f "$SYSCTL_FILE"
}

share_on() {   # share_on <ap-iface>
  local IFACE="$1" CIDR SUBNET
  command -v iptables >/dev/null 2>&1 || { log "ERROR: iptables is not installed (apt install iptables) - cannot share internet"; return 1; }
  CIDR=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
  [[ -n "$CIDR" ]] || { log "ERROR: $IFACE has no IPv4 address yet - cannot work out the AP subnet"; return 1; }
  SUBNET=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$CIDR") \
    || { log "ERROR: bad address $CIDR"; return 1; }
  share_clear
  sysctl -qw net.ipv4.ip_forward=1
  printf '# Written by Onryo: share the uplink with Wi-Fi AP clients\nnet.ipv4.ip_forward=1\n' > "$SYSCTL_FILE"
  iptables -w -N ONRYO-FWD
  # AP clients must never reach the host's containers
  iptables -w -A ONRYO-FWD -i "$IFACE" -o docker0 -j DROP
  iptables -w -A ONRYO-FWD -i "$IFACE" -o 'br-+'  -j DROP
  iptables -w -A ONRYO-FWD -i "$IFACE" ! -o "$IFACE" -j ACCEPT
  iptables -w -A ONRYO-FWD -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -w -I FORWARD 1 -j ONRYO-FWD
  iptables -w -t nat -N ONRYO-NAT
  iptables -w -t nat -A ONRYO-NAT -s "$SUBNET" ! -o "$IFACE" -j MASQUERADE
  iptables -w -t nat -I POSTROUTING 1 -j ONRYO-NAT
  log "ap-share on: $SUBNET ($IFACE) is NATed out through whatever interface holds the default route"
}

ACTION="${1:-}"
shift || true

case "$ACTION" in

  # --- systemd unit management -------------------------------------------
  enable)
    UNIT="$1"
    [[ "$UNIT" == onryo-svc-* ]] || { log "DENIED: enable $UNIT"; exit 1; }
    log "enable $UNIT"
    systemctl enable --now "$UNIT"
    ;;

  disable)
    UNIT="$1"
    [[ "$UNIT" == onryo-svc-* ]] || { log "DENIED: disable $UNIT"; exit 1; }
    log "disable $UNIT"
    systemctl disable --now "$UNIT"
    ;;

  start)
    UNIT="$1"
    [[ "$UNIT" == onryo-* ]] || { log "DENIED: start $UNIT"; exit 1; }
    log "start $UNIT"
    systemctl start "$UNIT"
    ;;

  stop)
    UNIT="$1"
    [[ "$UNIT" == onryo-* ]] || { log "DENIED: stop $UNIT"; exit 1; }
    log "stop $UNIT"
    systemctl stop "$UNIT"
    ;;

  mega-service)
    # mega-service on|off : run the headless MEGAcmd server unit (needed for
    # MEGA login + sync, and so syncs resume after a reboot).
    case "${1:-}" in
      on)  log "mega-service on";  systemctl enable --now onryo-megacmd.service ;;
      off) log "mega-service off"; systemctl disable --now onryo-megacmd.service ;;
      *)   log "DENIED: mega-service ${1:-}"; exit 1 ;;
    esac
    ;;

  restart)
    UNIT="$1"
    [[ "$UNIT" == onryo-svc-* ]] || { log "DENIED: restart $UNIT"; exit 1; }
    log "restart $UNIT"
    systemctl restart "$UNIT"
    ;;

  write-unit)
    SRC="$1"
    DST="$2"
    [[ "$DST" == /etc/systemd/system/onryo-svc-* ]] || { log "DENIED: write-unit $DST"; exit 1; }
    log "write-unit $SRC -> $DST"
    install -m 644 "$SRC" "$DST"
    systemctl daemon-reload
    ;;

  # --- networking (bridge) -----------------------------------------------
  bridge-add)
    BRIDGE="$1"
    IFACE="$2"
    log "bridge-add $IFACE -> $BRIDGE"
    ip link add name "$BRIDGE" type bridge 2>/dev/null || true
    ip link set "$BRIDGE" up
    ip link set "$IFACE" master "$BRIDGE"
    ;;

  bridge-remove)
    BRIDGE="$1"
    IFACE="$2"
    log "bridge-remove $IFACE from $BRIDGE"
    ip link set "$IFACE" nomaster
    ;;

  wifi-reload)
    log "wifi-reload"
    systemctl reload-or-restart NetworkManager
    ;;

  # --- system AP (Onryo ap_manager.py) -----------------------------------
  # These are the privileged steps APManager.start()/stop() cannot do as
  # the non-root onryo user.  Channel switching for both the system AP
  # and the Vision plugin AP both go through ap-chan-switch.

  ap-setup)
    # ap-setup <iface> <ip/prefix>
    # Flush old addresses, assign AP IP, bring the interface up.
    IFACE="$1"
    ADDR="$2"   # e.g. 192.168.42.1/24
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface $IFACE"; exit 1; }
    log "ap-setup $IFACE $ADDR"
    # hostapd needs the radio unblocked and the iface away from NetworkManager /
    # wpa_supplicant, otherwise it fails with "Could not configure driver mode".
    rfkill unblock wifi 2>/dev/null || true
    nmcli device set "$IFACE" managed no 2>/dev/null || true
    ip link set "$IFACE" down 2>/dev/null || true
    # hostapd must start from MANAGED (it switches the radio to AP mode itself).
    # An interface left in MONITOR mode (e.g. by a pentest/scanner plugin) makes
    # hostapd fail, so put it back first. Also fail early, with a clear reason,
    # if the driver cannot do AP mode at all.
    if iw dev "$IFACE" info >/dev/null 2>&1; then
      CUR_TYPE=$(iw dev "$IFACE" info | awk '/^[[:space:]]*type /{print $2; exit}')
      PHYN=$(iw dev "$IFACE" info | awk '/wiphy/{print "phy"$2; exit}')
      if [[ -n "$PHYN" ]] && ! iw phy "$PHYN" info 2>/dev/null | grep -Eq '^[[:space:]]+\* AP$'; then
        log "ERROR: $IFACE ($PHYN, driver $(basename "$(readlink -f /sys/class/net/$IFACE/device/driver 2>/dev/null)")) does not support AP mode"
        exit 1
      fi
      if [[ -n "$CUR_TYPE" && "$CUR_TYPE" != "managed" && "$CUR_TYPE" != "AP" ]]; then
        log "$IFACE is in '$CUR_TYPE' mode - switching to managed before starting the AP"
        iw dev "$IFACE" set type managed || { log "ERROR: could not switch $IFACE to managed mode"; exit 1; }
      fi
    else
      log "ERROR: interface $IFACE not found / not a wireless device"
      exit 1
    fi
    ip addr flush dev "$IFACE"
    ip addr add "$ADDR" dev "$IFACE"
    ip link set "$IFACE" up
    ;;

  ap-teardown)
    # ap-teardown <iface>
    IFACE="$1"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface $IFACE"; exit 1; }
    log "ap-teardown $IFACE"
    systemctl stop onryo-hostapd onryo-dnsmasq 2>/dev/null || true
    share_off || true
    ip addr flush dev "$IFACE" 2>/dev/null || true
    ;;

  ap-share)
    # ap-share on <iface> | ap-share off
    # Give AP clients internet through the uplink (NAT + forwarding), or remove it.
    case "${1:-}" in
      on)
        IFACE="${2:-}"
        [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface $IFACE"; exit 1; }
        share_on "$IFACE" || exit 1
        ;;
      off) log "ap-share off"; share_off ;;
      *)   log "DENIED: ap-share ${1:-}"; exit 1 ;;
    esac
    ;;

  ap-start-daemons)
    # ap-start-daemons
    # (Re)start hostapd and dnsmasq after ap-setup has configured the iface.
    log "ap-start-daemons"
    systemctl reset-failed onryo-hostapd onryo-dnsmasq 2>/dev/null || true
    # --no-block + our own wait: never let a queued systemd job hang this helper (the
    # caller has a 30s timeout) and report the real state/reason ourselves.
    systemctl restart --no-block onryo-hostapd
    systemctl restart --no-block onryo-dnsmasq
    echo 1 > /proc/sys/net/ipv4/ip_forward
    # Type=simple units report "started" even if hostapd dies a moment later: wait up to
    # ~15s for both to be active, then require them to STAY active for 2s more.
    for ((i=0; i<30; i++)); do
      A=$(systemctl is-active onryo-hostapd 2>/dev/null || true)
      D=$(systemctl is-active onryo-dnsmasq 2>/dev/null || true)
      [[ "$A" == active && "$D" == active ]] && break
      [[ "$A" == failed || "$D" == failed ]] && break
      sleep 0.5
    done
    sleep 2
    for U in onryo-hostapd onryo-dnsmasq; do
      if ! systemctl is-active --quiet "$U"; then
        log "$U failed to stay running (state: $(systemctl is-active "$U" 2>/dev/null || true)):"
        journalctl -u "$U" -n 8 --no-pager 2>&1 | tail -8 >&2 || true
        exit 1
      fi
    done
    ;;

  ap-chan-switch)
    # ap-chan-switch <iface> <freq_mhz> [<center_freq_mhz>] [ht|vht]
    # Shared by both the system AP and the Vision plugin AP.
    IFACE="$1"
    FREQ="$2"
    CENTER="${3:-0}"
    MODE="${4:-ht}"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface $IFACE";  exit 1; }
    [[ "$FREQ"  =~ ^[0-9]+$ ]]         || { log "DENIED: bad freq $FREQ";    exit 1; }
    [[ "$CENTER" =~ ^[0-9]+$ ]]        || { log "DENIED: bad center $CENTER"; exit 1; }
    log "ap-chan-switch $IFACE freq=$FREQ center=$CENTER mode=$MODE"
    if [[ "$MODE" == "vht" && "$CENTER" != "0" ]]; then
      hostapd_cli -i "$IFACE" chan_switch 10 "$FREQ" \
        center_freq1="$CENTER" sec_channel_offset=0 bandwidth=80 vht
    else
      hostapd_cli -i "$IFACE" chan_switch 10 "$FREQ" sec_channel_offset=0 ht
    fi
    ;;

  ap-set-txpower)
    IFACE="$1"
    DBM="$2"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface"; exit 1; }
    [[ "$DBM"   =~ ^[0-9]+$ ]]         || { log "DENIED: bad txpower"; exit 1; }
    log "ap-set-txpower $IFACE ${DBM}dBm"
    iw dev "$IFACE" set txpower fixed "$((DBM * 100))"
    ;;

  ap-monitor-on)
    # Put interface into monitor mode (for Vision pentest scanner)
    IFACE="$1"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface"; exit 1; }
    log "ap-monitor-on $IFACE"
    ip link set "$IFACE" down
    iw dev "$IFACE" set type monitor
    ip link set "$IFACE" up
    ;;

  ap-monitor-off)
    IFACE="$1"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface"; exit 1; }
    log "ap-monitor-off $IFACE"
    ip link set "$IFACE" down
    iw dev "$IFACE" set type managed
    ip link set "$IFACE" up
    ;;

  # --- optional packages: Docker ------------------------------------------
  # Idempotent install/remove so the web GUI can offer Docker as an
  # optional component the operator can add or take away after setup.
  install-docker)
    log "install-docker"
    getent group docker >/dev/null || groupadd --system docker
    if command -v docker &>/dev/null; then
      log "Docker already installed"
    else
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] \
        https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
        > /etc/apt/sources.list.d/docker.list
      apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y \
        docker-ce docker-ce-cli containerd.io docker-compose-plugin
      usermod -aG docker onryo 2>/dev/null || true
      log "Docker installed"
    fi
    ;;

  remove-docker)
    log "remove-docker"
    systemctl stop docker.service docker.socket 2>/dev/null || true
    DEBIAN_FRONTEND=noninteractive apt-get remove -y --purge \
      docker-ce docker-ce-cli containerd.io docker-compose-plugin 2>/dev/null || true
    rm -f /etc/apt/sources.list.d/docker.list /usr/share/keyrings/docker-archive-keyring.gpg
    log "Docker removed"
    ;;

  # --- optional packages: MEGAcmd -----------------------------------------
  # MEGAcmd is MEGA's CLI (non-UI) client for MEGA sync, installed from
  # MEGA's own apt repository. Idempotent install/remove, same pattern as
  # Docker above.
  install-megacmd)
    log "install-megacmd"
    if command -v mega-cmd &>/dev/null; then
      log "MEGAcmd already installed"
    else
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
      DEBIAN_FRONTEND=noninteractive apt-get install -y megacmd
      log "MEGAcmd installed"
    fi
    ;;

  remove-megacmd)
    log "remove-megacmd"
    DEBIAN_FRONTEND=noninteractive apt-get remove -y --purge megacmd 2>/dev/null || true
    rm -f /etc/apt/sources.list.d/megaio.sources /etc/apt/keyrings/meganz-archive-keyring.gpg
    log "MEGAcmd removed"
    ;;

  pkg-status)
    # pkg-status – report installed/not-installed for optional components
    DOCKER_INSTALLED=$(command -v docker &>/dev/null && echo 1 || echo 0)
    MEGACMD_INSTALLED=$(command -v mega-cmd &>/dev/null && echo 1 || echo 0)
    echo "docker=${DOCKER_INSTALLED}"
    echo "megacmd=${MEGACMD_INSTALLED}"
    ;;

  # --- wireless adapter drivers -------------------------------------------
  # Installs/updates the out-of-tree 88x2bu (TP-Link Archer T3U/Nano) and
  # 88XXau (ALFA AWUS036ACH/AC) DKMS drivers, and checks mt7921u
  # (ALFA AWUS036AXML) kernel/firmware support. All chipset detection and
  # driver installation lives in the base project (driver_setup.sh) -- no
  # plugin is allowed to do this itself.
  install-wifi-drivers)
    log "install-wifi-drivers"
    if [[ -x /opt/onryo/driver_setup.sh ]]; then
      /opt/onryo/driver_setup.sh "$@"
    else
      log "DENIED: driver_setup.sh not found at /opt/onryo/driver_setup.sh"
      exit 1
    fi
    ;;

  # --- input lockout -------------------------------------------------------
  lockout-release)
    log "lockout-release – signaling input guard"
    systemctl kill --signal=SIGTERM onryo-input-guard.service 2>/dev/null || true
    ;;

  # --- uninstall -----------------------------------------------------------
  uninstall)
    log "uninstall triggered"
    /opt/onryo/uninstall.sh "$@"
    ;;

  *)
    log "Unknown action: $ACTION"
    exit 1
    ;;
esac
