#!/bin/bash
# Onryo – privileged helper (root-owned, narrow scope)
# Called by the non-root onryo service user to perform the handful of
# privileged operations the framework needs.  Never do anything outside
# this explicit allow-list.

set -euo pipefail
LOGFILE="${ONRYO_HELPER_LOG:-/var/log/onryo/helper.log}"
mkdir -p "$(dirname "$LOGFILE")"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [helper] $*" | tee -a "$LOGFILE" >&2; }


# ---- AP firewall: internet sharing (NAT) + client isolation -----------------------
# Own chains (ONRYO-FWD / -IN / -OUT, ONRYO-NAT) in iptables and ip6tables, so Docker's and
# the admin's rules are never touched and everything removes cleanly. Rules are keyed on the
# AP interface (not on a named uplink), so they follow whichever link has the default route.
#
#   SHARE   1 = NAT AP clients out through every other interface (the uplink)
#   ISOLATE 1 = AP clients may talk to each other (hostapd relays that at layer 2) and reach
#               the PUBLIC internet - nothing else:
#                 * forwarding to private/link-local/CGNAT/multicast destinations is dropped,
#                   so the uplink's LAN, ethernet devices and Docker networks are unreachable
#                 * INPUT from the AP is dropped except DHCP, DNS (on the AP address) and,
#                   optionally, the Onryo web GUI port
#                 * OUTPUT to the AP is dropped except DHCP/DNS replies, so the server does not
#                   leak its own traffic (mDNS, SSDP, NetBIOS, ...) to AP clients
#                 * IPv6 to/from the AP is dropped entirely
#   GUIPORT   TCP port the AP clients may reach on the server (0 = none)
SYSCTL_FILE="${ONRYO_SYSCTL_FILE:-/etc/sysctl.d/99-onryo-ap.conf}"
PRIVATE_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10 127.0.0.0/8 224.0.0.0/4 240.0.0.0/4 0.0.0.0/8"

_fw_tools() { command -v iptables >/dev/null 2>&1 && echo iptables; command -v ip6tables >/dev/null 2>&1 && echo ip6tables; true; }

share_clear() {
  local T
  for T in $(_fw_tools); do
    while $T -w -D FORWARD -j ONRYO-FWD 2>/dev/null; do :; done
    while $T -w -D INPUT   -j ONRYO-IN  2>/dev/null; do :; done
    while $T -w -D OUTPUT  -j ONRYO-OUT 2>/dev/null; do :; done
    for C in ONRYO-FWD ONRYO-IN ONRYO-OUT; do $T -w -F $C 2>/dev/null || true; $T -w -X $C 2>/dev/null || true; done
  done
  if command -v iptables >/dev/null 2>&1; then
    while iptables -w -t nat -D POSTROUTING -j ONRYO-NAT 2>/dev/null; do :; done
    iptables -w -t nat -F ONRYO-NAT 2>/dev/null || true; iptables -w -t nat -X ONRYO-NAT 2>/dev/null || true
  fi
}

share_off() {
  share_clear
  rm -f "$SYSCTL_FILE"
}

# share_on <ap-iface> <share 0|1> <isolate 0|1> <gui-port|0>
share_on() {
  local IFACE="$1" SHARE="${2:-1}" ISOLATE="${3:-1}" GUI="${4:-0}" CIDR SUBNET APIP N
  command -v iptables >/dev/null 2>&1 || { log "ERROR: iptables is not installed (apt install iptables) - cannot set up the AP firewall"; return 1; }
  [[ "$SHARE" =~ ^[01]$ && "$ISOLATE" =~ ^[01]$ && "$GUI" =~ ^[0-9]{1,5}$ ]] || { log "DENIED: bad ap-share arguments"; return 1; }
  CIDR=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
  [[ -n "$CIDR" ]] || { log "ERROR: $IFACE has no IPv4 address yet - cannot work out the AP subnet"; return 1; }
  SUBNET=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$CIDR") \
    || { log "ERROR: bad address $CIDR"; return 1; }
  APIP="${CIDR%%/*}"
  share_clear
  if [[ "$SHARE" == 0 && "$ISOLATE" == 0 ]]; then
    rm -f "$SYSCTL_FILE"; log "ap-share: nothing to do (sharing off, isolation off)"; return 0
  fi

  # ---- forwarding ----
  iptables -w -N ONRYO-FWD
  if [[ "$SHARE" == 1 ]]; then
    sysctl -qw net.ipv4.ip_forward=1
    printf '# Written by Onryo: share the uplink with Wi-Fi AP clients\nnet.ipv4.ip_forward=1\n' > "$SYSCTL_FILE"
    iptables -w -A ONRYO-FWD -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    iptables -w -A ONRYO-FWD -i "$IFACE" -o docker0 -j DROP
    iptables -w -A ONRYO-FWD -i "$IFACE" -o 'br-+'  -j DROP
    if [[ "$ISOLATE" == 1 ]]; then
      for N in $PRIVATE_NETS; do iptables -w -A ONRYO-FWD -i "$IFACE" -d "$N" -j DROP; done
      iptables -w -A ONRYO-FWD -o "$IFACE" -j DROP        # nothing new may be started TOWARDS AP clients
    fi
    iptables -w -A ONRYO-FWD -i "$IFACE" ! -o "$IFACE" -j ACCEPT
  else
    # not sharing: make sure NOTHING is routed to or from the AP (Docker may have ip_forward on)
    iptables -w -A ONRYO-FWD -i "$IFACE" -j DROP
    iptables -w -A ONRYO-FWD -o "$IFACE" -j DROP
    rm -f "$SYSCTL_FILE"
  fi
  iptables -w -I FORWARD 1 -j ONRYO-FWD
  if [[ "$SHARE" == 1 ]]; then
    iptables -w -t nat -N ONRYO-NAT
    iptables -w -t nat -A ONRYO-NAT -s "$SUBNET" ! -o "$IFACE" -j MASQUERADE
    iptables -w -t nat -I POSTROUTING 1 -j ONRYO-NAT
  fi

  # ---- isolation of the server itself ----
  if [[ "$ISOLATE" == 1 ]]; then
    iptables -w -N ONRYO-IN
    iptables -w -A ONRYO-IN -i "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    iptables -w -A ONRYO-IN -i "$IFACE" -p udp --dport 67 -j ACCEPT                    # DHCP
    iptables -w -A ONRYO-IN -i "$IFACE" -d "$APIP" -p udp --dport 53 -j ACCEPT         # DNS
    iptables -w -A ONRYO-IN -i "$IFACE" -d "$APIP" -p tcp --dport 53 -j ACCEPT
    [[ "$GUI" != 0 ]] && iptables -w -A ONRYO-IN -i "$IFACE" -d "$APIP" -p tcp --dport "$GUI" -j ACCEPT
    iptables -w -A ONRYO-IN -i "$IFACE" -j DROP
    iptables -w -I INPUT 1 -j ONRYO-IN
    iptables -w -N ONRYO-OUT
    iptables -w -A ONRYO-OUT -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    iptables -w -A ONRYO-OUT -o "$IFACE" -p udp --sport 67 --dport 68 -j ACCEPT        # DHCP replies
    iptables -w -A ONRYO-OUT -o "$IFACE" -p udp --sport 53 -j ACCEPT                   # DNS replies
    iptables -w -A ONRYO-OUT -o "$IFACE" -j DROP
    iptables -w -I OUTPUT 1 -j ONRYO-OUT
    if command -v ip6tables >/dev/null 2>&1; then
      ip6tables -w -N ONRYO-IN;  ip6tables -w -A ONRYO-IN  -i "$IFACE" -j DROP; ip6tables -w -I INPUT 1 -j ONRYO-IN
      ip6tables -w -N ONRYO-OUT; ip6tables -w -A ONRYO-OUT -o "$IFACE" -j DROP; ip6tables -w -I OUTPUT 1 -j ONRYO-OUT
      ip6tables -w -N ONRYO-FWD; ip6tables -w -A ONRYO-FWD -i "$IFACE" -j DROP; ip6tables -w -A ONRYO-FWD -o "$IFACE" -j DROP
      ip6tables -w -I FORWARD 1 -j ONRYO-FWD
    fi
  fi
  log "ap-share on: $SUBNET ($IFACE) share=$SHARE isolate=$ISOLATE gui_port=$GUI"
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
    # bridge-add <bridge> <iface>
    BRIDGE="$1"
    IFACE="$2"
    [[ "$BRIDGE" =~ ^[a-zA-Z0-9_]{1,15}$ && "$IFACE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || { log "DENIED: bad bridge/interface name"; exit 1; }
    [[ "$IFACE" != "$BRIDGE" ]] || { log "ERROR: cannot add a bridge to itself"; exit 1; }
    [[ -d "/sys/class/net/$IFACE" ]] || { log "ERROR: interface $IFACE does not exist (is the adapter plugged in / its driver loaded?)"; exit 1; }
    log "bridge-add $IFACE -> $BRIDGE"
    # Never cut the server off: the interface carrying the default route is its internet/management link.
    if ip -4 route show default dev "$IFACE" 2>/dev/null | grep -q .; then
      log "ERROR: $IFACE carries the server's default route (its internet/management link); bridging it would cut the server off"
      exit 1
    fi
    # Linux can only bridge a Wi-Fi interface that is running as an ACCESS POINT. A client/station-mode
    # adapter (managed) is refused by the kernel with the unhelpful "Operation not supported".
    if [[ -d "/sys/class/net/$IFACE/wireless" || -d "/sys/class/net/$IFACE/phy80211" ]]; then
      WTYPE=$(iw dev "$IFACE" info 2>/dev/null | awk '/^[[:space:]]*type /{print $2; exit}')
      if [[ "$WTYPE" != AP && "$WTYPE" != AP/VLAN ]]; then
        log "ERROR: $IFACE is a Wi-Fi adapter in '${WTYPE:-managed}' (client) mode. Linux can only bridge a Wi-Fi interface that is running as an access point - start the AP on it first, or bridge an ethernet adapter instead."
        exit 1
      fi
    fi
    nmcli device set "$IFACE" managed no 2>/dev/null || true      # NetworkManager must not fight over a bridge port
    ip link add name "$BRIDGE" type bridge 2>/dev/null || true
    ip link set "$BRIDGE" up
    ip addr flush dev "$IFACE" 2>/dev/null || true                 # a bridge port must not hold an address of its own
    ip link set "$IFACE" up 2>/dev/null || true
    if ! ERR=$(ip link set "$IFACE" master "$BRIDGE" 2>&1); then
      log "ERROR: the kernel refused to add $IFACE to $BRIDGE: $ERR"
      exit 1
    fi
    ;;

  bridge-remove)
    BRIDGE="$1"
    IFACE="$2"
    [[ "$BRIDGE" =~ ^[a-zA-Z0-9_]{1,15}$ && "$IFACE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || { log "DENIED: bad bridge/interface name"; exit 1; }
    log "bridge-remove $IFACE from $BRIDGE"
    ip link set "$IFACE" nomaster
    # hand wired adapters back to NetworkManager so they get an address again
    if [[ ! -d "/sys/class/net/$IFACE/wireless" && ! -d "/sys/class/net/$IFACE/phy80211" ]]; then
      nmcli device set "$IFACE" managed yes 2>/dev/null || true
    fi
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
    # ap-share on <iface> [<share 0|1> <isolate 0|1> <gui-port|0>] | ap-share off
    # AP firewall: internet sharing through the uplink (NAT) and/or client isolation.
    case "${1:-}" in
      on)
        IFACE="${2:-}"
        [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ ]] || { log "DENIED: bad iface $IFACE"; exit 1; }
        share_on "$IFACE" "${3:-1}" "${4:-1}" "${5:-0}" || exit 1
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
