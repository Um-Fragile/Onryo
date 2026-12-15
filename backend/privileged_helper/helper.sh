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
PT_HOP_UNIT="onryo-pentest-hop"
PT_CAPINFO="$PT_RUN/onryo-pt-capture.info"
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

# Strip every uplink function from an adapter: it must not keep an address, a route, a DHCP lease, a
# Wi-Fi association, a bridge port, a NetworkManager profile or an IPv6 address.
pt_strip_uplink() {   # <iface>
  local I="$1"
  nmcli device set "$I" managed no 2>/dev/null || true
  nmcli device disconnect "$I" 2>/dev/null || true
  # supplicants / DHCP clients that were started for THIS interface only (the pattern needs the exact name)
  for P in wpa_supplicant dhclient dhcpcd udhcpc; do
    pkill -f -- "$P .*(^| )$I( |\$)" 2>/dev/null || true
  done
  ip link set "$I" nomaster 2>/dev/null || true
  ip link set "$I" down 2>/dev/null || true
  ip -4 addr flush dev "$I" 2>/dev/null || true
  ip -6 addr flush dev "$I" 2>/dev/null || true
  ip route flush dev "$I" 2>/dev/null || true
  sysctl -qw "net.ipv6.conf.${I//./\/}.disable_ipv6=1" 2>/dev/null || true
}

# pt_teardown: best-effort, idempotent; always leaves the adapter back in the host namespace
pt_teardown() {
  local MODE IFACE PHY
  MODE=$(pt_state mode); IFACE=$(pt_state iface); PHY=$(pt_state phy)
  systemctl stop "$PT_HOP_UNIT" 2>/dev/null || true
  systemctl stop "$PT_UNIT" 2>/dev/null || true
  rm -f "$PT_CAPINFO"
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
        sysctl -qw "net.ipv6.conf.${IFACE//./\/}.disable_ipv6=0" 2>/dev/null || true
        ip link set "$IFACE" up 2>/dev/null || true
      fi
      ;;
  esac
  rm -f "$PT_STATE"
}

# ---- VPN (WireGuard): optional tunnel for the uplink and/or the Wi-Fi AP clients ----------------
# Two independent tunnels, each from a profile in /etc/onryo/vpn/<name>.conf:
#   uplink : everything this server (and anything it forwards) sends out through the uplink goes
#            through the tunnel. Policy routing, wg-quick style: the tunnel's own packets carry
#            fwmark 51820 and use the normal routing table, everything else uses table 51820.
#   ap     : ONLY forwarded traffic from the AP clients' subnet goes through the tunnel
#            (ip rule "from <ap subnet>" -> table 51821). The server's own traffic, its GUI/SSH
#            and the AP address itself are never touched; the AP's DNS queries are source-bound
#            to the AP address by dnsmasq so they take the tunnel too.
# NEVER applied to the pentest adapter or to a bare 'ap' adapter's own management address: the
# carrier adapter must have the role uplink/client (uplink tunnel) or ap (AP clients' tunnel).
# Kill switch: an 'unreachable default' route in the tunnel's table, so when the tunnel is
# down/gone the traffic is dropped instead of leaking out the normal way.
# Profiles are parsed and rewritten here (allow-list of keys): PostUp/PreUp/... script hooks are
# refused, nothing from the profile is ever executed as root.
VPN_ETC="${ONRYO_ETC:-/etc/onryo}/vpn"
VPN_RUN="${ONRYO_RUN_DIR:-/run}"
VPN_MARK=51820
VPN_AP_TABLE=51821
VPN_NAME_RE='^[A-Za-z0-9_-]{1,32}$'

vpn_if()    { case "$1" in uplink) echo onryo-vpn0 ;; ap) echo onryo-vpn1 ;; esac; }
vpn_state() { echo "$VPN_RUN/onryo-vpn-$1.state"; }
vst()       { [[ -f "$1" ]] || return 0; { sed -n "s/^$2=//p" "$1" | head -n1; } || true; }

# vpn_parse <profile.conf> <out-setconf-file>  -> key=value lines on stdout (address/dns/mtu/allowed/endpoint)
vpn_parse() {
  python3 - "$1" "$2" <<'PY'
import ipaddress, os, re, sys
src, out = sys.argv[1], sys.argv[2]
B64 = re.compile(r'^[A-Za-z0-9+/]{43}=$')
EP  = re.compile(r'^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]{1,253}):[0-9]{1,5}$')
HOOKS = {'preup', 'postup', 'predown', 'postdown'}
errs, iface, peers, sec = [], {}, [], None
def err(n, m): errs.append(f"line {n}: {m}")
try:
    lines = open(src, encoding='utf-8').read().splitlines()
except Exception:
    print("profile is not readable text"); sys.exit(1)
for n, raw in enumerate(lines, 1):
    line = raw.split('#', 1)[0].strip()
    if not line:
        continue
    if line.startswith('['):
        name = line.strip('[] \t').lower()
        if name == 'interface': sec = iface
        elif name == 'peer':    sec = {}; peers.append(sec)
        else: err(n, "unknown section"); sec = None
        continue
    if '=' not in line or sec is None:
        err(n, "not a 'key = value' line"); continue
    k, v = (x.strip() for x in line.split('=', 1))
    k = k.lower()
    if k in HOOKS:
        err(n, "script hooks (PreUp/PostUp/PreDown/PostDown) are not supported"); continue
    allowed = {'privatekey', 'address', 'dns', 'mtu', 'listenport', 'table', 'fwmark', 'saveconfig'} if sec is iface \
        else {'publickey', 'presharedkey', 'allowedips', 'endpoint', 'persistentkeepalive'}
    if k not in allowed:
        err(n, f"unsupported key {k!r}"); continue
    sec.setdefault(k, []).append(v)
if errs:
    print("; ".join(errs[:5])); sys.exit(1)
def one(d, k):
    return d[k][-1] if k in d else None
priv = one(iface, 'privatekey')
if not priv or not B64.match(priv):
    print("[Interface] needs a valid PrivateKey"); sys.exit(1)
addrs, dns, allowed_all = [], [], []
try:
    for v in iface.get('address', []):
        for a in v.split(','):
            if a.strip(): addrs.append(str(ipaddress.ip_interface(a.strip())))
    for v in iface.get('dns', []):
        for a in v.split(','):
            a = a.strip()
            try: dns.append(str(ipaddress.ip_address(a)))
            except ValueError: pass            # search domains are ignored
except ValueError as e:
    print(f"bad address: {e}"); sys.exit(1)
if not addrs:
    print("[Interface] needs an Address"); sys.exit(1)
mtu = one(iface, 'mtu')
if mtu is not None and not (mtu.isdigit() and 576 <= int(mtu) <= 9000):
    print("MTU must be a number between 576 and 9000"); sys.exit(1)
if not peers:
    print("at least one [Peer] is needed"); sys.exit(1)
conf = [f"[Interface]\nPrivateKey = {priv}\nFwMark = {os.environ.get('VPN_MARK', '51820')}\n"]
endpoint = ''
for p in peers:
    pk = one(p, 'publickey')
    if not pk or not B64.match(pk):
        print("every [Peer] needs a valid PublicKey"); sys.exit(1)
    ips = []
    try:
        for v in p.get('allowedips', []):
            for a in v.split(','):
                if a.strip(): ips.append(str(ipaddress.ip_network(a.strip(), strict=False)))
    except ValueError as e:
        print(f"bad AllowedIPs: {e}"); sys.exit(1)
    if not ips:
        print("every [Peer] needs AllowedIPs"); sys.exit(1)
    allowed_all += ips
    block = f"[Peer]\nPublicKey = {pk}\nAllowedIPs = {', '.join(ips)}\n"
    psk = one(p, 'presharedkey')
    if psk:
        if not B64.match(psk): print("bad PresharedKey"); sys.exit(1)
        block += f"PresharedKey = {psk}\n"
    ep = one(p, 'endpoint')
    if ep:
        if not EP.match(ep) or not 0 < int(ep.rsplit(':', 1)[1]) < 65536:
            print("bad Endpoint (use host:port)"); sys.exit(1)
        block += f"Endpoint = {ep}\n"; endpoint = endpoint or ep
    ka = one(p, 'persistentkeepalive')
    if ka:
        if not (ka.isdigit() and int(ka) <= 65535): print("bad PersistentKeepalive"); sys.exit(1)
        block += f"PersistentKeepalive = {ka}\n"
    conf.append(block)
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w') as fh:
    fh.write("\n".join(conf))
for a in addrs: print(f"address={a}")
for a in dns: print(f"dns={a}")
if mtu: print(f"mtu={mtu}")
for a in allowed_all: print(f"allowed={a}")
print(f"endpoint={endpoint}")
PY
}

# vpn_down <uplink|ap>  (idempotent; removes only Onryo's own rules/routes/interface)
vpn_down() {
  local W="$1" ST IF F SUBNET
  ST=$(vpn_state "$W"); IF=$(vpn_if "$W")
  [[ -n "$IF" ]] || return 0
  SUBNET=$(vst "$ST" subnet)
  if [[ "$W" == uplink ]]; then
    for F in 4 6; do
      while ip -"$F" rule del pref 95 2>/dev/null; do :; done
      while ip -"$F" rule del pref 96 2>/dev/null; do :; done
      ip -"$F" route flush table "$VPN_MARK" 2>/dev/null || true
    done
  else
    while ip -4 rule del pref 85 2>/dev/null; do :; done
    while ip -4 rule del pref 90 2>/dev/null; do :; done
    ip -4 route flush table "$VPN_AP_TABLE" 2>/dev/null || true
  fi
  if [[ -d "/sys/class/net/$IF" ]]; then ip link del "$IF" 2>/dev/null || true; fi
  rm -f "$ST"
}

# vpn_up <uplink|ap> <profile> <killswitch 0|1> <carrier-iface>
#   uplink: carrier = the adapter currently carrying the default route (role uplink or client)
#   ap    : carrier = the AP adapter (role ap); it must already hold its AP address
vpn_up() {
  local W="$1" PROF="$2" KS="$3" CARRIER="$4" IF TABLE CONF TMP META MAC SUBNET CIDR F A V4FULL=0 V6FULL=0 MTU="" DNS="" ST
  local -a ADDRS=() ALLOWED=()
  [[ "$W" =~ ^(uplink|ap)$ ]]          || { log "DENIED: bad vpn target"; return 1; }
  [[ "$PROF" =~ $VPN_NAME_RE ]]        || { log "DENIED: bad VPN profile name"; return 1; }
  [[ "$KS" =~ ^[01]$ ]]                || { log "DENIED: bad kill-switch flag"; return 1; }
  [[ "$CARRIER" =~ ^[a-zA-Z0-9_.-]{1,15}$ && -d "/sys/class/net/$CARRIER" ]] || { log "ERROR: interface '$CARRIER' does not exist"; return 1; }
  command -v wg >/dev/null 2>&1 || { log "ERROR: WireGuard tools are not installed (sudo apt install wireguard-tools)"; return 1; }
  command -v ip >/dev/null 2>&1 || { log "ERROR: iproute2 'ip' not found"; return 1; }
  MAC=$(<"/sys/class/net/$CARRIER/address")
  if [[ "$W" == ap ]]; then
    role_is "$MAC" ap || { log "DENIED: $CARRIER ($MAC) does not have the 'ap' role - the AP VPN only applies to the Access Point's clients"; return 1; }
  else
    if ! role_is "$MAC" uplink && ! role_is "$MAC" client; then
      log "DENIED: $CARRIER ($MAC) is not an uplink/client adapter - a VPN is never applied to the AP or pentest adapters"; return 1
    fi
  fi
  IF=$(vpn_if "$W"); ST=$(vpn_state "$W")
  CONF="$VPN_ETC/$PROF.conf"
  [[ -f "$CONF" && ! -L "$CONF" ]] || { log "ERROR: VPN profile '$PROF' does not exist"; return 1; }
  TMP=$(mktemp "$VPN_RUN/onryo-vpn.XXXXXX") || { log "ERROR: cannot create a temp file in $VPN_RUN"; return 1; }
  if ! META=$(VPN_MARK="$VPN_MARK" vpn_parse "$CONF" "$TMP" 2>&1); then
    rm -f "$TMP"; log "ERROR: VPN profile '$PROF' is invalid: $META"; return 1
  fi
  while IFS== read -r A F; do
    case "$A" in
      address) ADDRS+=("$F") ;;
      dns)     DNS="$DNS $F" ;;
      mtu)     MTU="$F" ;;
      allowed) ALLOWED+=("$F")
               if [[ "$F" == 0.0.0.0/0 ]]; then V4FULL=1; fi
               if [[ "$F" == ::/0 ]]; then V6FULL=1; fi ;;
    esac
  done <<< "$META"
  if [[ "$W" == ap ]]; then
    [[ "$V4FULL" == 1 ]] || { rm -f "$TMP"; log "ERROR: for the AP the profile's AllowedIPs must include 0.0.0.0/0 (all IPv4 traffic through the VPN)"; return 1; }
    CIDR=$(ip -4 -o addr show dev "$CARRIER" 2>/dev/null | awk '{print $4; exit}')
    [[ -n "$CIDR" ]] || { rm -f "$TMP"; log "ERROR: $CARRIER has no IPv4 address yet (start the AP first)"; return 1; }
    SUBNET=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$CIDR") \
      || { rm -f "$TMP"; log "ERROR: bad address $CIDR"; return 1; }
    TABLE="$VPN_AP_TABLE"
  else
    SUBNET=""; TABLE="$VPN_MARK"
  fi

  vpn_down "$W"
  log "vpn-up $W: profile '$PROF' carrier $CARRIER killswitch=$KS"
  # 1. the interface (created BEFORE any rule so a hostname endpoint can still be resolved)
  local OK=1 WHY=""
  if ! ip link add "$IF" type wireguard 2>/dev/null; then
    OK=0; WHY="could not create a WireGuard interface (kernel wireguard module missing? try: sudo modprobe wireguard)"
  elif ! WHY=$(wg setconf "$IF" "$TMP" 2>&1); then
    OK=0
  fi
  rm -f "$TMP"
  # 2. kill switch first: drop instead of leak, whatever happens next
  if [[ "$W" == uplink ]]; then
    if ! { ip -4 rule add pref 95 table main suppress_prefixlength 0 && ip -4 rule add pref 96 not fwmark "$VPN_MARK" table "$TABLE"; }; then
      log "ERROR: could not add routing rules"; ip link del "$IF" 2>/dev/null || true; vpn_down "$W"; return 1
    fi
    # IPv6 is best effort (the kernel may have it disabled)
    ip -6 rule add pref 95 table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 rule add pref 96 not fwmark "$VPN_MARK" table "$TABLE" 2>/dev/null || true
  else
    if ! { ip -4 rule add pref 85 from "$SUBNET" table main suppress_prefixlength 0 && ip -4 rule add pref 90 from "$SUBNET" table "$TABLE"; }; then
      log "ERROR: could not add routing rules"; ip link del "$IF" 2>/dev/null || true; vpn_down "$W"; return 1
    fi
  fi
  if [[ "$KS" == 1 && "$V4FULL" == 1 ]]; then
    ip -4 route replace unreachable default metric 4000 table "$TABLE" 2>/dev/null || true
    if [[ "$W" == uplink && "$V6FULL" == 0 ]]; then      # no IPv6 through the tunnel: block it rather than leak it
      ip -6 route replace unreachable default metric 4000 table "$TABLE" 2>/dev/null || true
    fi
  fi
  if [[ "$OK" == 0 ]]; then
    ip link del "$IF" 2>/dev/null || true
    printf 'profile=%s\ncarrier=%s\nkillswitch=%s\nsubnet=%s\nstatus=blocked\n' "$PROF" "$CARRIER" "$KS" "$SUBNET" > "$ST"
    chmod 644 "$ST"
    if [[ "$KS" == 0 ]]; then vpn_down "$W"; fi
    local NOTE=""
    if [[ "$KS" == 1 && "$V4FULL" == 1 ]]; then NOTE=" - kill switch is ON, so that traffic is blocked until the tunnel works"; fi
    log "ERROR: tunnel could not be brought up: ${WHY##*$'\n'}$NOTE"
    return 1
  fi
  # 3. addresses, mtu, up, routes
  for A in "${ADDRS[@]}"; do ip addr add "$A" dev "$IF" 2>/dev/null || true; done
  if [[ -n "$MTU" ]]; then ip link set "$IF" mtu "$MTU" 2>/dev/null || true; fi
  ip link set "$IF" up
  sysctl -qw "net.ipv4.conf.${IF}.rp_filter=2" 2>/dev/null || true
  for A in "${ALLOWED[@]}"; do
    if [[ "$A" == *:* ]]; then F=6; else F=4; fi
    if [[ "$W" == ap && "$F" == 6 ]]; then continue; fi        # the AP is IPv4 only
    ip -"$F" route replace "$A" dev "$IF" table "$TABLE" 2>/dev/null || log "WARN: could not route $A through $IF"
  done
  # 4. DNS of the uplink tunnel (best effort; the AP's dnsmasq sends its queries through the tunnel itself)
  if [[ "$W" == uplink && "$V4FULL" == 1 && -n "$DNS" ]] && command -v resolvectl >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    resolvectl dns "$IF" $DNS 2>/dev/null && resolvectl domain "$IF" '~.' 2>/dev/null || log "WARN: could not set the tunnel DNS with resolvectl (DNS may still use the uplink's servers)"
  fi
  printf 'profile=%s\ncarrier=%s\nkillswitch=%s\nsubnet=%s\nstatus=up\n' "$PROF" "$CARRIER" "$KS" "$SUBNET" > "$ST"
  chmod 644 "$ST"
  log "vpn-up $W: $IF is up (profile '$PROF')"
}

# ---- Management AP firewall: the clients of the 'mgmt' adapter reach THIS HOST only -------------
# Own chains (ONRYO-MFWD / -MIN / -MOUT) in iptables and ip6tables, separate from the main AP's
# ONRYO-* chains, rebuilt on every start and removed on stop:
#   FORWARD : everything to/from the interface is dropped  -> no internet, no LAN, no Docker
#   INPUT   : established, DHCP (udp 67), ping, optionally the web GUI port and SSH; the rest dropped
#   OUTPUT  : only replies (established, DHCP) go out; the server never initiates traffic to it
#   IPv6    : dropped in/out/forward
mgmt_fw_clear() {
  local T C
  for T in $(_fw_tools); do
    while $T -w -D FORWARD -j ONRYO-MFWD 2>/dev/null; do :; done
    while $T -w -D INPUT   -j ONRYO-MIN  2>/dev/null; do :; done
    while $T -w -D OUTPUT  -j ONRYO-MOUT 2>/dev/null; do :; done
    for C in ONRYO-MFWD ONRYO-MIN ONRYO-MOUT; do $T -w -F $C 2>/dev/null || true; $T -w -X $C 2>/dev/null || true; done
  done
}

# mgmt_fw_on <iface> <gui-port|0> <ssh-port|0>
mgmt_fw_on() {
  local IFACE="$1" GUI="${2:-0}" SSH="${3:-0}"
  command -v iptables >/dev/null 2>&1 || { log "ERROR: iptables is not installed (apt install iptables) - cannot set up the management AP firewall"; return 1; }
  [[ "$GUI" =~ ^[0-9]{1,5}$ && "$SSH" =~ ^[0-9]{1,5}$ ]] || { log "DENIED: bad mgmt-fw arguments"; return 1; }
  mgmt_fw_clear
  iptables -w -N ONRYO-MFWD
  iptables -w -A ONRYO-MFWD -i "$IFACE" -j DROP
  iptables -w -A ONRYO-MFWD -o "$IFACE" -j DROP
  iptables -w -I FORWARD 1 -j ONRYO-MFWD
  iptables -w -N ONRYO-MIN
  iptables -w -A ONRYO-MIN -i "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -w -A ONRYO-MIN -i "$IFACE" -p udp --dport 67 -j ACCEPT                       # DHCP
  iptables -w -A ONRYO-MIN -i "$IFACE" -p icmp --icmp-type echo-request -j ACCEPT        # ping the host
  if [[ "$GUI" != 0 ]]; then iptables -w -A ONRYO-MIN -i "$IFACE" -p tcp --dport "$GUI" -j ACCEPT; fi
  if [[ "$SSH" != 0 ]]; then iptables -w -A ONRYO-MIN -i "$IFACE" -p tcp --dport "$SSH" -j ACCEPT; fi
  iptables -w -A ONRYO-MIN -i "$IFACE" -j DROP
  iptables -w -I INPUT 1 -j ONRYO-MIN
  iptables -w -N ONRYO-MOUT
  iptables -w -A ONRYO-MOUT -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -w -A ONRYO-MOUT -o "$IFACE" -p udp --sport 67 --dport 68 -j ACCEPT           # DHCP replies
  iptables -w -A ONRYO-MOUT -o "$IFACE" -j DROP
  iptables -w -I OUTPUT 1 -j ONRYO-MOUT
  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -w -N ONRYO-MIN;  ip6tables -w -A ONRYO-MIN  -i "$IFACE" -j DROP; ip6tables -w -I INPUT 1 -j ONRYO-MIN
    ip6tables -w -N ONRYO-MOUT; ip6tables -w -A ONRYO-MOUT -o "$IFACE" -j DROP; ip6tables -w -I OUTPUT 1 -j ONRYO-MOUT
    ip6tables -w -N ONRYO-MFWD; ip6tables -w -A ONRYO-MFWD -i "$IFACE" -j DROP; ip6tables -w -A ONRYO-MFWD -o "$IFACE" -j DROP
    ip6tables -w -I FORWARD 1 -j ONRYO-MFWD
  fi
  log "mgmt-fw on: $IFACE gui_port=$GUI ssh_port=$SSH (host only: no forwarding, no internet)"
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
    if role_is "$(<"/sys/class/net/$IFACE/address")" mgmt; then
      log "ERROR: $IFACE is the management AP adapter. Its address and DHCP server live on this interface, it cannot be bridged."
      exit 1
    fi
    if role_is "$(<"/sys/class/net/$IFACE/address")" pentest; then
      log "ERROR: $IFACE is the pentest adapter. It is stripped of every uplink function and cannot be bridged."
      exit 1
    fi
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
    vpn_down ap || true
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
    # pentest-up <iface> [monitor]   (settings come from /etc/onryo/pentest-uplink.json)
    # Monitor mode is the only mode: the adapter is stripped of every uplink function, then listens.
    IFACE="${1:-}"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || { log "DENIED: bad iface"; exit 1; }
    [[ -f "$PT_STATE" ]] && { log "ERROR: pentest is already on ($(pt_state iface)) - switch it off first"; exit 1; }
    [[ -d "/sys/class/net/$IFACE" ]] || { log "ERROR: interface $IFACE does not exist (is the adapter plugged in / its driver loaded?)"; exit 1; }
    MAC=$(<"/sys/class/net/$IFACE/address")
    pt_role_ok "$MAC" || { log "DENIED: $IFACE ($MAC) does not have the 'pentest' role - the AP, uplink and client adapters are never touched"; exit 1; }
    [[ -d "/sys/class/net/$IFACE/wireless" || -d "/sys/class/net/$IFACE/phy80211" ]] || { log "ERROR: $IFACE is not a Wi-Fi adapter - monitor mode needs Wi-Fi"; exit 1; }
    CHAN=$(pt_cfg channel 0); WIDTH=$(pt_cfg width HT20)
    [[ "$CHAN" =~ ^[0-9]{1,3}$ ]] || { log "DENIED: bad channel"; exit 1; }
    [[ "$WIDTH" =~ ^(NOHT|HT20|HT40\+|HT40-|80MHz)$ ]] || { log "DENIED: bad channel width"; exit 1; }
    log "pentest-up $IFACE (monitor)"
    rfkill unblock wifi 2>/dev/null || true
    pt_strip_uplink "$IFACE"
    iw dev "$IFACE" set type monitor || { log "ERROR: $IFACE could not be put into monitor mode (the driver may not support it)"; ip link set "$IFACE" up 2>/dev/null || true; exit 1; }
    ip link set "$IFACE" up
    if [[ "$CHAN" != 0 ]]; then
      iw dev "$IFACE" set channel "$CHAN" "$WIDTH" 2>/dev/null || log "WARN: could not set channel $CHAN $WIDTH (not allowed by the regulatory domain or the driver); recording on the current channel"
    fi
    printf 'mode=monitor\niface=%s\nmac=%s\n' "$IFACE" "$MAC" > "$PT_STATE"
    log "pentest: $IFACE is in monitor mode (passive; no address, no routes, no DHCP, nothing transmitted)"
    ;;

  pentest-down)
    log "pentest-down"
    pt_teardown
    ;;

  pentest-status)
    # key=value lines for the API
    if [[ -f "$PT_STATE" ]]; then
      IFACE=$(pt_state iface)
      echo "up=1"; echo "mode=monitor"; echo "iface=$IFACE"
      echo "channel=$(iw dev "$IFACE" info 2>/dev/null | awk '/channel/{print $2; exit}' || true)"
    else
      echo "up=0"
    fi
    echo "capture=$(systemctl is-active "$PT_UNIT" 2>/dev/null || true)"
    if systemctl is-active --quiet "$PT_UNIT" 2>/dev/null; then
      [[ -f "$PT_CAPINFO" ]] && cat "$PT_CAPINFO"
    else
      rm -f "$PT_CAPINFO"
    fi
    echo "tcpdump=$(command -v tcpdump >/dev/null 2>&1 && echo yes || echo no)"
    ;;

  pentest-capture-start)
    [[ -f "$PT_STATE" ]] || { log "ERROR: bring pentest up first"; exit 1; }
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
    HOPEN=$(pt_cfg hop_enabled 0); HCH=$(pt_cfg hop_channels "1 6 11"); HINT=$(pt_cfg hop_interval 2)
    TMO=$(pt_cfg timeout_min 0); HW=$(pt_cfg width HT20)
    [[ "$TMO" =~ ^[0-9]{1,4}$ && "$TMO" -le 1440 ]] || { log "DENIED: bad stop-after time"; exit 1; }
    [[ "$HW" =~ ^(NOHT|HT20|HT40\+|HT40-|80MHz)$ ]] || { log "DENIED: bad channel width"; exit 1; }
    GOOD=()
    if [[ "$HOPEN" == 1 ]]; then
      [[ "$HINT" =~ ^[0-9]{1,3}$ && "$HINT" -ge 1 && "$HINT" -le 300 ]] || { log "DENIED: bad hop time"; exit 1; }
      N=0
      for C in $HCH; do
        [[ "$C" =~ ^[0-9]{1,3}$ && "$C" -ge 1 && "$C" -le 196 ]] || { log "DENIED: bad hop channel '$C'"; exit 1; }
        N=$((N+1)); [[ $N -le 40 ]] || { log "DENIED: too many hop channels"; exit 1; }
        # keep only channels this adapter/regulatory domain really allows
        if iw dev "$IFACE" set channel "$C" "$HW" 2>/dev/null || iw dev "$IFACE" set channel "$C" 2>/dev/null; then GOOD+=("$C")
        else log "WARN: channel $C is not available on $IFACE (driver or regulatory domain) - skipped"; fi
      done
      [[ ${#GOOD[@]} -gt 0 ]] || { log "ERROR: none of the hop channels ($HCH) can be used on $IFACE"; exit 1; }
    fi
    pt_exec_prefix
    OUT="$PT_CAPDIR/pt-$(date +%Y%m%d-%H%M%S).pcap"
    TD=(tcpdump -i "$IFACE" -nn -U -s "$SNAP" -C "$RMB" -W "$RF" -w "$OUT")
    id onryo >/dev/null 2>&1 && TD+=(-Z onryo)
    [[ -n "$FILTER" ]] && TD+=("$FILTER")
    log "pentest-capture-start $IFACE -> $OUT (ring ${RF} x ${RMB} MB, filter: ${FILTER:-none})"
    systemctl reset-failed "$PT_UNIT" "$PT_HOP_UNIT" 2>/dev/null || true
    SR=(systemd-run --unit="$PT_UNIT" --collect -q --description="Onryo pentest capture")
    if [[ "$TMO" -gt 0 ]]; then SR+=(-p "RuntimeMaxSec=$((TMO*60))"); fi        # the recording stops by itself
    "${SR[@]}" -- "${PT_EXEC[@]}" "${TD[@]}"
    sleep 1.5
    systemctl is-active --quiet "$PT_UNIT" || { log "ERROR: the capture stopped right after starting:"; journalctl -u "$PT_UNIT" -n 6 --no-pager 2>&1 | tail -6 >&2 || true; exit 1; }
    {
      echo "cap_started=$(date +%s)"; echo "cap_timeout_min=$TMO"
      if [[ ${#GOOD[@]} -gt 0 ]]; then echo "cap_hop=${GOOD[*]}"; echo "cap_hop_interval=$HINT"; fi
    } > "$PT_CAPINFO"
    if [[ ${#GOOD[@]} -gt 0 ]]; then
      # channel hopper: bound to the recording, so it ends whenever the recording ends (stop, time limit, crash)
      systemd-run --unit="$PT_HOP_UNIT" --collect -q --description="Onryo pentest channel hopping" \
        -p "BindsTo=$PT_UNIT.service" -p "After=$PT_UNIT.service" -- /bin/bash -c \
        'I=$1; D=$2; W=$3; shift 3; while :; do for c in "$@"; do iw dev "$I" set channel "$c" "$W" 2>/dev/null || iw dev "$I" set channel "$c" 2>/dev/null; sleep "$D"; done; done' \
        onryo-hop "$IFACE" "$HINT" "$HW" "${GOOD[@]}"
      log "pentest: channel hopping on ${GOOD[*]} every ${HINT}s"
    fi
    if [[ "$TMO" -gt 0 ]]; then log "pentest: the recording stops by itself after ${TMO} min"; fi
    ;;

  pentest-capture-stop)
    log "pentest-capture-stop"
    systemctl stop "$PT_HOP_UNIT" 2>/dev/null || true
    systemctl stop "$PT_UNIT" 2>/dev/null || true
    rm -f "$PT_CAPINFO"
    ;;

  pentest-peek)
    # a few seconds of live traffic (headers only) for the GUI
    [[ -f "$PT_STATE" ]] || { log "ERROR: bring pentest up first"; exit 1; }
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

  # --- Management AP (role 'mgmt'): host-only access point, hidden by default, no internet ----
  mgmt-setup)
    # mgmt-setup <iface> <ip/prefix>   (same interface preparation as ap-setup, for the mgmt adapter only)
    IFACE="${1:-}"
    [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ && -d "/sys/class/net/$IFACE" ]] || { log "DENIED: bad iface '$IFACE'"; exit 1; }
    role_is "$(<"/sys/class/net/$IFACE/address")" mgmt || { log "DENIED: $IFACE does not have the 'mgmt' role"; exit 1; }
    "$0" ap-setup "$IFACE" "${2:-}"
    ;;

  mgmt-fw)
    # mgmt-fw on <iface> <gui-port|0> <ssh-port|0> | mgmt-fw off
    case "${1:-}" in
      on)
        IFACE="${2:-}"
        [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ && -d "/sys/class/net/$IFACE" ]] || { log "DENIED: bad iface '$IFACE'"; exit 1; }
        role_is "$(<"/sys/class/net/$IFACE/address")" mgmt || { log "DENIED: $IFACE does not have the 'mgmt' role"; exit 1; }
        mgmt_fw_on "$IFACE" "${3:-0}" "${4:-0}" || exit 1
        ;;
      off) log "mgmt-fw off"; mgmt_fw_clear ;;
      *)   log "DENIED: mgmt-fw ${1:-}"; exit 1 ;;
    esac
    ;;

  mgmt-start-daemons)
    log "mgmt-start-daemons"
    systemctl reset-failed onryo-mgmt-hostapd onryo-mgmt-dnsmasq 2>/dev/null || true
    systemctl restart --no-block onryo-mgmt-hostapd
    systemctl restart --no-block onryo-mgmt-dnsmasq
    for ((i=0; i<30; i++)); do
      A=$(systemctl is-active onryo-mgmt-hostapd 2>/dev/null || true)
      D=$(systemctl is-active onryo-mgmt-dnsmasq 2>/dev/null || true)
      if [[ "$A" == active && "$D" == active ]]; then break; fi
      if [[ "$A" == failed || "$D" == failed ]]; then break; fi
      sleep 0.5
    done
    sleep 2
    for U in onryo-mgmt-hostapd onryo-mgmt-dnsmasq; do
      if ! systemctl is-active --quiet "$U"; then
        log "$U failed to stay running (state: $(systemctl is-active "$U" 2>/dev/null || true)):"
        journalctl -u "$U" -n 8 --no-pager 2>&1 | tail -8 >&2 || true
        exit 1
      fi
    done
    ;;

  mgmt-teardown)
    # mgmt-teardown <iface|none>
    IFACE="${1:-none}"
    log "mgmt-teardown $IFACE"
    systemctl stop onryo-mgmt-hostapd onryo-mgmt-dnsmasq 2>/dev/null || true
    mgmt_fw_clear || true
    if [[ "$IFACE" =~ ^[a-zA-Z0-9_]+$ && "$IFACE" != none && -d "/sys/class/net/$IFACE" ]] \
       && role_is "$(<"/sys/class/net/$IFACE/address")" mgmt; then
      ip addr flush dev "$IFACE" 2>/dev/null || true
    fi
    ;;

  # --- VPN (WireGuard) ------------------------------------------------------
  vpn-up)
    # vpn-up <uplink|ap> <profile> <killswitch 0|1> <carrier-iface> [restart-dns]
    vpn_up "${1:-}" "${2:-}" "${3:-}" "${4:-}" || exit 1
    if [[ "${5:-}" == restart-dns ]]; then systemctl try-restart onryo-dnsmasq 2>/dev/null || true; fi
    ;;

  vpn-down)
    # vpn-down <uplink|ap|all>
    case "${1:-}" in
      uplink|ap) log "vpn-down ${1}"; vpn_down "$1" ;;
      all)       log "vpn-down all"; vpn_down uplink; vpn_down ap ;;
      *)         log "DENIED: vpn-down ${1:-}"; exit 1 ;;
    esac
    if [[ "${2:-}" == restart-dns ]]; then systemctl try-restart onryo-dnsmasq 2>/dev/null || true; fi
    ;;

  vpn-status)
    echo "wg=$(command -v wg >/dev/null 2>&1 && echo yes || echo no)"
    for W in uplink ap; do
      ST=$(vpn_state "$W"); IF=$(vpn_if "$W")
      [[ -f "$ST" ]] || { echo "$W.active=0"; continue; }
      echo "$W.active=1"
      echo "$W.profile=$(vst "$ST" profile)"
      echo "$W.carrier=$(vst "$ST" carrier)"
      echo "$W.killswitch=$(vst "$ST" killswitch)"
      echo "$W.subnet=$(vst "$ST" subnet)"
      echo "$W.status=$(vst "$ST" status)"
      if [[ -d "/sys/class/net/$IF" ]]; then
        echo "$W.iface_up=1"
        echo "$W.handshake=$( { wg show "$IF" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}'; } || true )"
        echo "$W.transfer=$( { wg show "$IF" transfer 2>/dev/null | awk 'NR==1{print $2" "$3}'; } || true )"
        echo "$W.endpoint=$( { wg show "$IF" endpoints 2>/dev/null | awk 'NR==1{print $2}'; } || true )"
      else
        echo "$W.iface_up=0"
      fi
    done
    ;;

  # --- host power / OS update (System page; the API gates these behind an opt-in switch) ----------
  host-power)
    MODE="${1:-}"
    case "$MODE" in
      reboot|poweroff) ;;
      *) log "host-power: bad mode '$MODE'"; exit 1 ;;
    esac
    log "host-power $MODE in 3s"
    # Delay so the HTTP response reaches the browser before the box goes down.
    if command -v systemd-run &>/dev/null; then
      systemd-run --quiet --no-block --on-active=3 --unit="onryo-host-$MODE" /bin/systemctl "$MODE"
    else
      ( sleep 3; /bin/systemctl "$MODE" ) >/dev/null 2>&1 &
    fi
    ;;

  host-update)
    if systemctl is-active --quiet onryo-host-update 2>/dev/null; then
      log "host-update already running"; echo "already running"; exit 0
    fi
    mkdir -p /var/log/onryo
    : > /var/log/onryo/host-update.log
    chmod 644 /var/log/onryo/host-update.log
    log "host-update starting (apt-get update + upgrade)"
    # Runs detached as its own transient unit: it takes minutes and must survive the API request.
    systemd-run --quiet --no-block --collect --unit=onryo-host-update \
      --setenv=DEBIAN_FRONTEND=noninteractive --setenv=NEEDRESTART_MODE=a \
      /bin/bash -c 'exec >>/var/log/onryo/host-update.log 2>&1
        echo "== update started $(date -u +%FT%TZ)"
        apt-get update && apt-get -y -o Dpkg::Options::=--force-confold upgrade; rc=$?
        echo "== update finished rc=$rc $(date -u +%FT%TZ)"
        [ -f /var/run/reboot-required ] && echo "== a reboot is required to finish the update"
        exit $rc'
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
