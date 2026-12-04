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

# ---- pentest uplink: an isolated 2nd uplink for inspecting traffic ------------------
# The adapter with the 'pentest' role is NEVER shared with the main uplink, the AP or NAT:
#   join    : the adapter is moved into its own network namespace (onryo-pt) - own routes, own
#             default gateway, own DNS, own firewall, IP forwarding off - and joins the target
#             network there (Wi-Fi via wpa_supplicant, or ethernet). The host's routing table,
#             DNS, NetworkManager and the AP's NAT/isolation rules never see it.
#   monitor : passive 802.11 capture on the adapter itself (no association, nothing transmitted).
# Captures are tcpdump runs (ring buffer) on that adapter only.
PT_NS="onryo-pt"
PT_ETC="${ONRYO_ETC:-/etc/onryo}"
PT_CFG="$PT_ETC/pentest-uplink.json"
PT_WPA="$PT_ETC/pentest-wpa.conf"
PT_ROLES="${ONRYO_NET_ROLES:-$PT_ETC/network-roles.json}"
PT_RUN="${ONRYO_RUN_DIR:-/run}"
PT_STATE="$PT_RUN/onryo-pt.state"
PT_CAPDIR="${ONRYO_CAPTURE_DIR:-/var/lib/onryo-captures}"
PT_NSETC="${ONRYO_NETNS_ETC:-/etc/netns}/$PT_NS"
PT_UNIT="onryo-pentest-capture"
PT_IPV4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

# is <mac> tagged with <role> in network-roles.json?
role_is() {   # <mac> <role>
  python3 - "${ONRYO_NET_ROLES:-${ONRYO_ETC:-/etc/onryo}/network-roles.json}" "$1" "$2" <<'PY'
import json, sys
try:
    roles = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
mac = sys.argv[2].lower()
sys.exit(0 if any(k.lower() == mac and v == sys.argv[3] for k, v in roles.items()) else 1)
PY
}

# the AP is deliberately bridged only when hostapd's config has a bridge= line
ap_conf_has_bridge() { grep -q '^bridge=' "${ONRYO_HOSTAPD_CONF:-${ONRYO_ETC:-/etc/onryo}/hostapd-ap.conf}" 2>/dev/null; }

# the privilege boundary: only an adapter the operator gave the 'pentest' role may be touched
pt_role_ok() {   # <mac>
  python3 - "$PT_ROLES" "$1" <<'PY'
import json, sys
try:
    roles = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
mac = sys.argv[2].lower()
sys.exit(0 if any(k.lower() == mac and v == "pentest" for k, v in roles.items()) else 1)
PY
}

pt_cfg() {       # <dotted.key> [default] -> value (bool -> 1/0, list -> space separated)
  python3 - "$PT_CFG" "$1" "${2:-}" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
cur = d
for part in sys.argv[2].split("."):
    cur = cur.get(part) if isinstance(cur, dict) else None
v = sys.argv[3] if cur is None else cur
if isinstance(v, bool):
    v = "1" if v else "0"
if isinstance(v, list):
    v = " ".join(str(x) for x in v)
print(v)
PY
}

pt_state() { [[ -f "$PT_STATE" ]] && sed -n "s/^$1=//p" "$PT_STATE" | head -1 || true; }

pt_kill_pidfile() {   # <pidfile>
  local P
  [[ -f "$1" ]] || return 0
  P=$(<"$1")
  [[ "$P" =~ ^[0-9]+$ ]] && kill "$P" 2>/dev/null || true
  rm -f "$1"
}

pt_exec_prefix() {    # sets PT_EXEC: how to run a command on the pentest adapter
  PT_EXEC=()
  [[ "$(pt_state mode)" == join ]] && PT_EXEC=(ip netns exec "$PT_NS")
  return 0
}

pt_filter() {         # validated BPF filter from the config ('' = capture everything)
  local F; F=$(pt_cfg capture.filter "")
  # ERE bracket expression: ']' and '[' first, '-' last. Letters, digits, space and . : / _ ( ) ! & | < > = ,
  [[ "$F" =~ ^[][A-Za-z0-9\ .:/_\(\)\!\&\|\<\>=,-]{0,200}$ ]] || { log "DENIED: capture filter contains characters that are not allowed"; return 1; }
  printf '%s' "$F"
}

pt_dhcp_client() {   # which DHCP client is installed: dhclient | dhcpcd | udhcpc | none
  local c
  for c in dhclient dhcpcd udhcpc; do command -v "$c" >/dev/null 2>&1 && { echo "$c"; return 0; }; done
  echo none
}

pt_write_dhclient_script() {
  local S="$PT_RUN/onryo-pt-dhclient-script"
  cat > "$S" <<'DHS'
#!/bin/bash
# Onryo pentest uplink: DHCP hook for dhclient, dhcpcd AND udhcpc. It runs INSIDE the pentest namespace
# and only configures that namespace. It never touches the host's resolv.conf / resolved / NetworkManager.
NSETC="__NSETC__"
EV="${reason:-$1}"                      # dhclient/dhcpcd: $reason   udhcpc: first argument
IP="${new_ip_address:-$ip}"
MASK="${new_subnet_mask:-$subnet}"
CIDR="$new_subnet_cidr"
RT="${new_routers:-$router}"
DNS="${new_domain_name_servers:-$dns}"
V4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
case "$EV" in
  BOUND|RENEW|REBIND|REBOOT|bound|renew)
    [[ "$IP" =~ $V4 ]] || exit 0
    PFX=24
    if [[ "$CIDR" =~ ^[0-9]{1,2}$ ]]; then PFX=$CIDR
    elif [[ "$MASK" =~ $V4 ]]; then
      PFX=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_network("0.0.0.0/"+sys.argv[1]).prefixlen)' "$MASK" 2>/dev/null || echo 24)
    fi
    ip -4 addr replace "$IP/$PFX" dev "$interface"
    for r in $RT; do
      [[ "$r" =~ $V4 ]] && { ip route replace default via "$r" dev "$interface"; break; }
    done
    mkdir -p "$NSETC"
    : > "$NSETC/resolv.conf.new"
    for d in $DNS; do
      [[ "$d" =~ $V4 ]] && echo "nameserver $d" >> "$NSETC/resolv.conf.new"
    done
    mv -f "$NSETC/resolv.conf.new" "$NSETC/resolv.conf"
    ;;
  EXPIRE|FAIL|RELEASE|STOP|deconfig|leasefail|nak)
    ip -4 addr flush dev "$interface" scope global 2>/dev/null
    ip route flush dev "$interface" 2>/dev/null
    ;;
esac
exit 0
DHS
  sed -i "s#__NSETC__#$PT_NSETC#" "$S"
  chmod 700 "$S"
  printf '%s' "$S"
}

# pt_run_dhcp <iface>: run whichever DHCP client exists, inside the namespace, with our own hook script
pt_run_dhcp() {
  local IFACE="$1" CLIENT DS PID="$PT_RUN/onryo-pt-dhclient.pid"
  CLIENT=$(pt_dhcp_client)
  DS=$(pt_write_dhclient_script)
  case "$CLIENT" in
    dhclient)
      timeout 45 ip netns exec "$PT_NS" dhclient -1 -q -pf "$PID" -lf "$PT_RUN/onryo-pt-dhclient.leases" -sf "$DS" "$IFACE" >/dev/null 2>&1 || true ;;
    dhcpcd)
      timeout 45 ip netns exec "$PT_NS" dhcpcd -4 -q -w -c "$DS" "$IFACE" >/dev/null 2>&1 || true ;;
    udhcpc)
      timeout 45 ip netns exec "$PT_NS" udhcpc -i "$IFACE" -t 8 -T 3 -s "$DS" -p "$PID" >/dev/null 2>&1 || true ;;
    *)
      log "WARN: no DHCP client is installed (dhcpcd-base, udhcpc or isc-dhcp-client) - set a static address, or: sudo apt install dhcpcd-base"
      return 1 ;;
  esac
  printf '%s' "$CLIENT" > "$PT_RUN/onryo-pt-dhcp-client"
  return 0
}

# pt_teardown: best-effort, idempotent; always leaves the adapter back in the host namespace
pt_teardown() {
  local MODE IFACE PHY
  MODE=$(pt_state mode); IFACE=$(pt_state iface); PHY=$(pt_state phy)
  systemctl stop "$PT_UNIT" 2>/dev/null || true
  case "$MODE" in
    join)
      pt_kill_pidfile "$PT_RUN/onryo-pt-dhclient.pid"
      [[ -n "$IFACE" ]] && ip netns exec "$PT_NS" dhcpcd -k "$IFACE" 2>/dev/null || true
      pt_kill_pidfile "$PT_RUN/onryo-pt-wpa.pid"
      if [[ -n "$IFACE" ]]; then
        if [[ -n "$PHY" ]]; then
          ip netns exec "$PT_NS" iw phy "$PHY" set netns 1 2>/dev/null || true
        else
          ip netns exec "$PT_NS" ip link set "$IFACE" netns 1 2>/dev/null || true
        fi
      fi
      ip netns del "$PT_NS" 2>/dev/null || true
      rm -rf "$PT_NSETC" "$PT_RUN/onryo-pt-wpa" "$PT_RUN/onryo-pt-dhclient-script" "$PT_RUN/onryo-pt-dhcp-client"
      ;;
    monitor)
      if [[ -n "$IFACE" && -d "/sys/class/net/$IFACE" ]]; then
        ip link set "$IFACE" down 2>/dev/null || true
        iw dev "$IFACE" set type managed 2>/dev/null || true
        ip link set "$IFACE" up 2>/dev/null || true
      fi
      ;;
  esac
  rm -f "$PT_STATE"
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
    # The Onryo AP is routed: its address and DHCP server live on this very interface. Making it a bridge
    # port flushes that address, so clients would join the Wi-Fi but never get an IP.
    if ! ap_conf_has_bridge && { [[ "$(sed -n 's/^interface=//p' "${ONRYO_HOSTAPD_CONF:-${ONRYO_ETC:-/etc/onryo}/hostapd-ap.conf}" 2>/dev/null | head -1)" == "$IFACE" ]] \
         || role_is "$(<"/sys/class/net/$IFACE/address")" ap; }; then
      log "ERROR: $IFACE is the access-point adapter. It cannot be added to a bridge: the Onryo AP runs routed with its own DHCP server on this interface, which stops working on a bridge port (clients would join but get no IP address)."
      exit 1
    fi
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
    if [[ -e "/sys/class/net/$IFACE/master" ]] && ! ap_conf_has_bridge; then
      log "WARN: $IFACE was a member of bridge $(basename "$(readlink -f "/sys/class/net/$IFACE/master")") - removing it: the Onryo AP runs routed with its own DHCP, which cannot work on a bridge port"
      ip link set "$IFACE" nomaster || true
    fi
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
  pentest-up)
    # pentest-up <iface> <join|monitor>   (settings come from /etc/onryo/pentest-uplink.json)
    IFACE="${1:-}"; MODE="${2:-}"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || { log "DENIED: bad iface"; exit 1; }
    [[ "$MODE" == join || "$MODE" == monitor ]] || { log "DENIED: bad pentest mode"; exit 1; }
    [[ -f "$PT_STATE" ]] && { log "ERROR: the pentest uplink is already up ($(pt_state mode) on $(pt_state iface)) - bring it down first"; exit 1; }
    [[ -d "/sys/class/net/$IFACE" ]] || { log "ERROR: interface $IFACE does not exist (is the adapter plugged in / its driver loaded?)"; exit 1; }
    MAC=$(<"/sys/class/net/$IFACE/address")
    pt_role_ok "$MAC" || { log "DENIED: $IFACE ($MAC) does not have the 'pentest' role - the AP, uplink and client adapters are never touched"; exit 1; }
    log "pentest-up $IFACE $MODE"
    nmcli device set "$IFACE" managed no 2>/dev/null || true
    rfkill unblock wifi 2>/dev/null || true
    WIRELESS=0; [[ -d "/sys/class/net/$IFACE/wireless" || -d "/sys/class/net/$IFACE/phy80211" ]] && WIRELESS=1

    if [[ "$MODE" == monitor ]]; then
      [[ $WIRELESS -eq 1 ]] || { log "ERROR: $IFACE is not a Wi-Fi adapter - monitor mode needs Wi-Fi"; exit 1; }
      CHAN=$(pt_cfg channel 0); WIDTH=$(pt_cfg width HT20)
      [[ "$CHAN" =~ ^[0-9]{1,3}$ ]] || { log "DENIED: bad channel"; exit 1; }
      [[ "$WIDTH" =~ ^(NOHT|HT20|HT40\+|HT40-|80MHz)$ ]] || { log "DENIED: bad channel width"; exit 1; }
      ip link set "$IFACE" down
      iw dev "$IFACE" set type monitor || { log "ERROR: $IFACE could not be put into monitor mode (the driver may not support it)"; ip link set "$IFACE" up 2>/dev/null || true; exit 1; }
      ip link set "$IFACE" up
      if [[ "$CHAN" != 0 ]]; then
        iw dev "$IFACE" set channel "$CHAN" "$WIDTH" 2>/dev/null || log "WARN: could not set channel $CHAN $WIDTH (not allowed by the regulatory domain or the driver); capturing on the current channel"
      fi
      printf 'mode=monitor\niface=%s\nmac=%s\n' "$IFACE" "$MAC" > "$PT_STATE"
      log "pentest uplink: $IFACE is in monitor mode (passive; nothing is transmitted)"
      exit 0
    fi

    # ---- join: own network namespace ----
    DHCP=$(pt_cfg dhcp 1); SIP=$(pt_cfg static_ip ""); SPFX=$(pt_cfg static_prefix 24); SGW=$(pt_cfg static_gw ""); SDNS=$(pt_cfg static_dns "")
    if [[ "$DHCP" != 1 ]]; then
      [[ "$SIP" =~ $PT_IPV4 && "$SPFX" =~ ^[0-9]{1,2}$ && ( -z "$SGW" || "$SGW" =~ $PT_IPV4 ) ]] || { log "DENIED: bad static address settings"; exit 1; }
      for D in $SDNS; do [[ "$D" =~ $PT_IPV4 ]] || { log "DENIED: bad static DNS server"; exit 1; }; done
    fi
    if [[ $WIRELESS -eq 1 ]]; then
      [[ -f "$PT_WPA" ]] || { log "ERROR: no Wi-Fi settings saved (missing $PT_WPA) - save an SSID first"; exit 1; }
      PHY=$(iw dev "$IFACE" info 2>/dev/null | awk '/wiphy/{print "phy"$2; exit}')
      [[ -n "$PHY" ]] || { log "ERROR: cannot find the radio (phy) of $IFACE"; exit 1; }
    fi
    ip netns add "$PT_NS" 2>/dev/null || true
    mkdir -p "$PT_NSETC"; : > "$PT_NSETC/resolv.conf"        # `ip netns exec` bind-mounts this over /etc/resolv.conf
    printf 'mode=join\niface=%s\nmac=%s\nphy=%s\n' "$IFACE" "$MAC" "${PHY:-}" > "$PT_STATE"
    ip netns exec "$PT_NS" ip link set lo up
    ip netns exec "$PT_NS" sysctl -qw net.ipv4.ip_forward=0 2>/dev/null || true
    ip link set "$IFACE" down 2>/dev/null || true
    if [[ $WIRELESS -eq 1 ]]; then
      iw phy "$PHY" set netns name "$PT_NS" 2>/dev/null || {
        log "ERROR: the driver of $IFACE does not support moving the radio into a network namespace. Use monitor mode, or an ethernet adapter, for this adapter."
        pt_teardown; exit 1; }
    else
      ip link set "$IFACE" netns "$PT_NS" || { log "ERROR: could not move $IFACE into the pentest namespace"; pt_teardown; exit 1; }
    fi
    ip netns exec "$PT_NS" ip link set "$IFACE" up
    if [[ $WIRELESS -eq 1 ]]; then
      mkdir -p "$PT_RUN/onryo-pt-wpa"
      ip netns exec "$PT_NS" wpa_supplicant -B -i "$IFACE" -D nl80211 -c "$PT_WPA" -P "$PT_RUN/onryo-pt-wpa.pid" >/dev/null 2>&1 \
        || { log "ERROR: wpa_supplicant failed to start on $IFACE"; pt_teardown; exit 1; }
      OK=0
      for ((i=0; i<30; i++)); do
        if wpa_cli -p "$PT_RUN/onryo-pt-wpa" -i "$IFACE" status 2>/dev/null | grep -q '^wpa_state=COMPLETED'; then OK=1; break; fi
        sleep 1
      done
      [[ $OK -eq 1 ]] || { log "ERROR: could not join the Wi-Fi network within 30s (wrong password, out of range, or unsupported security)"; pt_teardown; exit 1; }
    fi
    if [[ "$DHCP" == 1 ]]; then
      if pt_run_dhcp "$IFACE"; then
        if ! ip netns exec "$PT_NS" ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | grep -q inet; then
          log "WARN: connected, but DHCP gave no address within 45s - traffic can still be captured; set a static address if the network has no DHCP"
        fi
      fi
    else
      ip netns exec "$PT_NS" ip addr replace "$SIP/$SPFX" dev "$IFACE"
      [[ -n "$SGW" ]] && ip netns exec "$PT_NS" ip route replace default via "$SGW" dev "$IFACE"
      : > "$PT_NSETC/resolv.conf"
      for D in $SDNS; do echo "nameserver $D" >> "$PT_NSETC/resolv.conf"; done
    fi
    log "pentest uplink: $IFACE joined in namespace $PT_NS (isolated from the main uplink and the AP)"
    ;;

  pentest-down)
    log "pentest-down"
    pt_teardown
    ;;

  pentest-status)
    # key=value lines for the API
    if [[ -f "$PT_STATE" ]]; then
      MODE=$(pt_state mode); IFACE=$(pt_state iface)
      echo "up=1"; echo "mode=$MODE"; echo "iface=$IFACE"
      if [[ "$MODE" == join ]]; then
        if [[ -n "$(pt_state phy)" ]]; then
          ST=$(wpa_cli -p "$PT_RUN/onryo-pt-wpa" -i "$IFACE" status 2>/dev/null | sed -n 's/^wpa_state=//p;s/^ssid=/ssid=/p' | tr '\n' ' ' || true)
          echo "wifi=${ST}"
        else
          echo "wifi=wired"
        fi
        echo "addr=$(ip netns exec "$PT_NS" ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4; exit}' || true)"
        echo "gateway=$(ip netns exec "$PT_NS" ip -4 route show default 2>/dev/null | awk '{print $3; exit}' || true)"
      else
        echo "channel=$(iw dev "$IFACE" info 2>/dev/null | awk '/channel/{print $2; exit}' || true)"
      fi
    else
      echo "up=0"
    fi
    echo "capture=$(systemctl is-active "$PT_UNIT" 2>/dev/null || true)"
    echo "dhcp_client=$(pt_dhcp_client)"
    echo "tcpdump=$(command -v tcpdump >/dev/null 2>&1 && echo yes || echo no)"
    ;;

  pentest-capture-start)
    [[ -f "$PT_STATE" ]] || { log "ERROR: bring the pentest uplink up first"; exit 1; }
    command -v tcpdump >/dev/null 2>&1 || { log "ERROR: tcpdump is not installed - run: sudo apt install tcpdump"; exit 1; }
    systemctl is-active --quiet "$PT_UNIT" 2>/dev/null && { log "ERROR: a capture is already running"; exit 1; }
    IFACE=$(pt_state iface); pt_role_ok "$(pt_state mac)" || { log "DENIED: the pentest role was removed from this adapter"; exit 1; }
    FILTER=$(pt_filter) || exit 1
    SNAP=$(pt_cfg capture.snaplen 262144); RMB=$(pt_cfg capture.ring_mb 50); RF=$(pt_cfg capture.ring_files 10)
    [[ "$SNAP" =~ ^[0-9]{2,6}$ && "$SNAP" -ge 64 && "$SNAP" -le 262144 ]] || { log "DENIED: bad snaplen"; exit 1; }
    [[ "$RMB" =~ ^[0-9]{1,4}$ && "$RMB" -ge 1 && "$RMB" -le 1000 ]] || { log "DENIED: bad ring size"; exit 1; }
    [[ "$RF" =~ ^[0-9]{1,3}$ && "$RF" -ge 1 && "$RF" -le 100 ]] || { log "DENIED: bad ring file count"; exit 1; }
    mkdir -p "$PT_CAPDIR"
    id onryo >/dev/null 2>&1 && chown onryo:onryo "$PT_CAPDIR" 2>/dev/null || true
    chmod 750 "$PT_CAPDIR" 2>/dev/null || true
    AVAIL=$(df -Pm "$PT_CAPDIR" 2>/dev/null | awk 'NR==2{print $4}')
    [[ -z "$AVAIL" || "$AVAIL" -ge 300 ]] || { log "ERROR: less than 300 MB free in $PT_CAPDIR - free some space first"; exit 1; }
    pt_exec_prefix
    OUT="$PT_CAPDIR/pt-$(date +%Y%m%d-%H%M%S).pcap"
    TD=(tcpdump -i "$IFACE" -nn -U -s "$SNAP" -C "$RMB" -W "$RF" -w "$OUT")
    id onryo >/dev/null 2>&1 && TD+=(-Z onryo)
    [[ -n "$FILTER" ]] && TD+=("$FILTER")
    log "pentest-capture-start $IFACE -> $OUT (ring ${RF} x ${RMB} MB, filter: ${FILTER:-none})"
    systemctl reset-failed "$PT_UNIT" 2>/dev/null || true
    systemd-run --unit="$PT_UNIT" --collect -q --description="Onryo pentest capture" -- "${PT_EXEC[@]}" "${TD[@]}"
    sleep 1.5
    systemctl is-active --quiet "$PT_UNIT" || { log "ERROR: the capture stopped right after starting:"; journalctl -u "$PT_UNIT" -n 6 --no-pager 2>&1 | tail -6 >&2 || true; exit 1; }
    ;;

  pentest-capture-stop)
    log "pentest-capture-stop"
    systemctl stop "$PT_UNIT" 2>/dev/null || true
    ;;

  pentest-peek)
    # a few seconds of live traffic (headers only) for the GUI
    [[ -f "$PT_STATE" ]] || { log "ERROR: bring the pentest uplink up first"; exit 1; }
    command -v tcpdump >/dev/null 2>&1 || { log "ERROR: tcpdump is not installed - run: sudo apt install tcpdump"; exit 1; }
    IFACE=$(pt_state iface); pt_role_ok "$(pt_state mac)" || { log "DENIED: no pentest role"; exit 1; }
    FILTER=$(pt_filter) || exit 1
    pt_exec_prefix
    if [[ -n "$FILTER" ]]; then
      timeout 8 "${PT_EXEC[@]}" tcpdump -nn -l -c 40 -i "$IFACE" -s 256 "$FILTER" 2>&1 || true
    else
      timeout 8 "${PT_EXEC[@]}" tcpdump -nn -l -c 40 -i "$IFACE" -s 256 2>&1 || true
    fi
    ;;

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
