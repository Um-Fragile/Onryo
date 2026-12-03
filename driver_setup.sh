#!/usr/bin/env bash
# Onryo - driver_setup.sh
#
# Detects the wireless adapters in this machine and makes sure each one has a
# WORKING driver -- repairing it if it doesn't. Principles:
#
#   1. DETECT FIRST. Every USB (and PCI) Wi-Fi adapter is identified by its
#      USB/PCI id; the kernel's own module aliases (`modprobe -R`) say which
#      IN-KERNEL driver claims it. Kernels >= 6.x already ship rtw88/rtw89/mt76
#      drivers for the TP-Link Archer T3U family (rtw88_8822bu), the ALFA
#      AWUS036ACH (rtw88_8812au), the AWUS036AXML (mt7921u) and most others.
#   2. IN-KERNEL FIRST. If the kernel has a driver, use it. Out-of-tree DKMS
#      drivers (88x2bu / 88XXau) are built ONLY when the kernel has nothing for
#      the adapter, or when you ask for them (--dkms): they often fail to build
#      on new kernels, and the old script blacklisted the working in-kernel
#      driver BEFORE knowing whether the DKMS build worked -- leaving the adapter
#      with no driver at all.
#   3. NEVER LEAVE IT WORSE. The state before the run is recorded; at the end
#      every wireless driver that was working before must still be working. If
#      not, the change is rolled back (blacklists removed, broken DKMS entries
#      dropped, the previous driver reloaded, the adapter re-probed).
#   4. A blacklist is written only after the replacement driver is VERIFIED
#      working on the plugged-in adapter, and is reverted if it isn't.
#
# Usage: sudo ./driver_setup.sh [options]
#   --detect          just print what was found and what would be done (no root needed)
#   --repair          fix adapters that have no working driver: unblock blacklisted
#                     in-kernel modules (third-party blacklist files are backed up and
#                     commented out), load modules, re-probe the device, install firmware,
#                     and as a last resort build the DKMS driver
#   --dkms            prefer the out-of-tree DKMS drivers (88x2bu/88XXau; better monitor
#                     mode/injection on some chipsets) instead of the in-kernel ones
#   --purge | --no-purge   purge old out-of-tree drivers first (default: ask if a terminal)
#   --no-auto-repair  do NOT roll back / repair regressions automatically at the end
#   --force           ignore "already working" checks
#   --skip-88x2bu --skip-88xxau --skip-mediatek   skip a family
#
# Safe to re-run. Must run as root (except --detect).

set -uo pipefail  # NOT -e: one failed driver must not abort the others.

SKIP_REALTEK_BU=0; SKIP_REALTEK_AU=0; SKIP_MEDIATEK=0
PURGE="ask"; FORCE=0; PREFER_DKMS=0; REPAIR=0; DETECT_ONLY=0; AUTO_REPAIR=1
for arg in "$@"; do
  case "$arg" in
    --skip-realtek) SKIP_REALTEK_BU=1; SKIP_REALTEK_AU=1 ;;
    --skip-88x2bu)  SKIP_REALTEK_BU=1 ;;
    --skip-88xxau)  SKIP_REALTEK_AU=1 ;;
    --skip-mediatek|--skip-mt7921u) SKIP_MEDIATEK=1 ;;
    --purge)        PURGE="yes" ;;
    --no-purge)     PURGE="no" ;;
    --force)        FORCE=1 ;;
    --dkms)         PREFER_DKMS=1 ;;
    --repair)       REPAIR=1 ;;
    --detect)       DETECT_ONLY=1 ;;
    --no-auto-repair) AUTO_REPAIR=0 ;;
    *) echo "[driver-setup] Unknown option: $arg" >&2; exit 1 ;;
  esac
done

SRC_DIR="/usr/src"
LOG_FILE="${ONRYO_DRIVER_LOG:-/var/log/onryo/driver-setup.log}"
USB_SYSFS="${ONRYO_USB_SYSFS:-/sys/bus/usb/devices}"            # overridable for tests
NET_SYSFS="${ONRYO_NET_SYSFS:-/sys/class/net}"
MODPROBE_D="${ONRYO_MODPROBE_D:-/etc/modprobe.d}"
BACKUP_DIR="${ONRYO_DRIVER_BACKUP:-/var/backups/onryo-drivers}"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

LOG() { echo "[driver-setup] $*" | tee -a "$LOG_FILE" 2>/dev/null || echo "[driver-setup] $*"; }
WARN() { echo "[driver-setup] WARNING: $*" | tee -a "$LOG_FILE" >&2 2>/dev/null || echo "[driver-setup] WARNING: $*" >&2; }
FAIL_SOFT() { echo "[driver-setup] ERROR (continuing): $*" | tee -a "$LOG_FILE" >&2 2>/dev/null || echo "[driver-setup] ERROR (continuing): $*" >&2; }

KERNEL="$(uname -r)"
# module names that are wireless drivers (used to filter `modprobe -R` results)
WIFI_MOD_RE='^(rtw[0-9_]|rtl8(188|192|723|812|821|822|xxxu)|rtl88|rtl818|r8(188|192|712|723)|8812|8821|8822|88x2|88xx|mt76|mt79|mt7601|rt2[0-9]|rt3|rt5|ath[0-9]|carl9170|brcmfmac|brcmsmac|iwlwifi|zd1211|mwifiex|rsi_|p54|at76|libertas|wl$)'

# --------------------------------------------------------------------------- #
# Family table (the chipsets this deployment cares about most)
#   ids are USB vid:pid (lowercase). The in-kernel driver is NOT hard-coded: it is
#   discovered from the kernel's module aliases.
# --------------------------------------------------------------------------- #
FAM_BU_IDS=(2357:012d 2357:012e 2357:0138 0bda:b812 0bda:b82c)   # TP-Link Archer T3U / Nano / Plus, RTL8812BU/8822BU
FAM_AU_IDS=(0bda:8812)                                            # ALFA AWUS036ACH/AC, RTL8812AU
FAM_MT_IDS=(0e8d:7961)                                            # ALFA AWUS036AXM/AXML, MT7921AU
FAM_BU_DKMS='88x2bu|8822bu|8812bu'; FAM_BU_MODS=(88x2bu rtl88x2bu)
FAM_AU_DKMS='8812au|88xxau';        FAM_AU_MODS=(88XXau 8812au rtl8812au)
BLACKLIST_FILE="$MODPROBE_D/onryo-blacklist-rtw88-8812au.conf"

_family_name() {
  local id="$1" x
  for x in "${FAM_BU_IDS[@]}"; do [[ $x == "$id" ]] && { echo "TP-Link Archer T3U family (RTL8812BU/8822BU)"; return; }; done
  for x in "${FAM_AU_IDS[@]}"; do [[ $x == "$id" ]] && { echo "ALFA AWUS036ACH/AC (RTL8812AU)"; return; }; done
  for x in "${FAM_MT_IDS[@]}"; do [[ $x == "$id" ]] && { echo "ALFA AWUS036AXM/AXML (MT7921AU)"; return; }; done
  echo ""
}

# --------------------------------------------------------------------------- #
# Low-level helpers
# --------------------------------------------------------------------------- #
_module_loaded() {
  local m="${1//-/_}"
  lsmod 2>/dev/null | awk '{print $1}' | grep -qix -- "$m"
}
_module_installed() { modinfo -k "$KERNEL" "$1" >/dev/null 2>&1; }

_dkms_state() {
  local lines
  lines="$(dkms status 2>/dev/null | grep -iE -- "$1" || true)"
  if [[ -z "$lines" ]]; then echo none; return; fi
  if echo "$lines" | grep -F -- "$KERNEL" | grep -qi ": installed"; then echo installed; else echo broken; fi
}
_dkms_entries() {
  dkms status 2>/dev/null | grep -iE -- "$1" \
    | sed -E 's/^([^/,: ]+)[/,] *([^,: ]+).*/\1\/\2/' | sort -u
}

# ---- per-DEVICE primitives. Several adapters can be identical (same vid:pid), so a
# ---- device is addressed by its USB bus id (e.g. 1-3, 1-4.2), never by vid:pid alone.
_dev_dir()  { [[ -d "$USB_SYSFS/$1" ]] && echo "$USB_SYSFS/$1"; }
_dev_id()   { echo "$(<"$USB_SYSFS/$1/idVendor"):$(<"$USB_SYSFS/$1/idProduct")"; }
_dev_product() { [[ -r "$USB_SYSFS/$1/product" ]] && cat "$USB_SYSFS/$1/product"; }

# _usb_devs_for_id <vid:pid>: bus ids of EVERY plugged-in device with that id
_usb_devs_for_id() {
  local vid="${1%%:*}" pid="${1##*:}" dev
  for dev in "$USB_SYSFS"/*; do
    [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
    [[ "$(<"$dev/idVendor")" == "$vid" && "$(<"$dev/idProduct")" == "$pid" ]] && basename "$dev"
  done
}

# _dev_bound_driver <busid>: prints the driver when this device has a working network
# interface; returns 1 (prints nothing) when it has none.
_dev_bound_driver() {
  local ifdir
  for ifdir in "$USB_SYSFS/$1":*; do
    [[ -d "$ifdir/net" && -L "$ifdir/driver" ]] || continue
    basename "$(readlink -f "$ifdir/driver")"
    return 0
  done
  return 1
}

# _usb_adapter_driver <vid:pid>: 1 = none plugged in. 0 = at least one plugged in;
# prints the driver ONLY if EVERY device with this id is working (so one working
# adapter can never hide an identical sibling that has no driver).
_usb_adapter_driver() {
  local b d first="" all=1 found=1
  for b in $(_usb_devs_for_id "$1"); do
    found=0
    d="$(_dev_bound_driver "$b")" || { all=0; continue; }
    first="${first:-$d}"
  done
  [[ $found -eq 1 ]] && return 1
  [[ $all -eq 1 ]] && echo "$first"
  return 0
}

# _usb_dev_dir <vid:pid>: sysfs dir of the first matching device (existence checks)
_usb_dev_dir() {
  local b; b="$(_usb_devs_for_id "$1" | head -1)"
  [[ -n "$b" ]] && echo "$USB_SYSFS/$b"
}
_usb_product() { local b; b="$(_usb_devs_for_id "$1" | head -1)"; [[ -n "$b" ]] && _dev_product "$b"; }

# _inkernel_candidates <vid:pid>: in-kernel wireless modules whose aliases claim this
# USB id, from the kernel's own module alias table (works with the adapter unplugged).
_inkernel_candidates() {
  local vid="${1%%:*}" pid="${1##*:}" alias
  alias="$(printf 'usb:v%sp%sd0000dc00dsc00dp00icFFiscFFipFFin00' "${vid^^}" "${pid^^}")"
  modprobe -R "$alias" 2>/dev/null | grep -E "$WIFI_MOD_RE" || true
}

# _blocking_files <module>: modprobe.d files that blacklist / disable the module
_blocking_files() {
  local m="${1//-/_}"
  grep -lE "^[[:space:]]*(blacklist|install)[[:space:]]+${m}([[:space:]]|\$)" "$MODPROBE_D"/*.conf 2>/dev/null || true
}

# _unblock_module <module> <allow_foreign:0|1>: remove Onryo's own blocks; back up and
# comment out third-party blocks only when allow_foreign=1. Returns 0 if now unblocked.
_unblock_module() {
  local m="${1//-/_}" allow="${2:-0}" f ok=0
  while read -r f; do
    [[ -n "$f" ]] || continue
    if [[ "$(basename "$f")" == onryo-* ]]; then
      rm -f "$f" && LOG "   removed Onryo's block on $m: $f"
    elif [[ "$allow" == "1" ]]; then
      mkdir -p "$BACKUP_DIR" && cp -a "$f" "$BACKUP_DIR/$(basename "$f").$(date +%s)"
      sed -i -E "s@^([[:space:]]*(blacklist|install)[[:space:]]+${m}([[:space:]].*)?)\$@# disabled by Onryo driver repair (backup in $BACKUP_DIR): \1@" "$f"
      LOG "   disabled third-party block on $m in $f (backup in $BACKUP_DIR)"
    else
      WARN "$m is blocked by $f (not touched; re-run with --repair to back it up and disable the block)"
      ok=1
    fi
  done < <(_blocking_files "$m")
  return $ok
}

# _reprobe_usb <busid>: make the kernel try drivers on a plugged-in device again
# (soft re-plug). Only ever used on devices that have NO working network interface.
_reprobe_usb() {          # <busid>
  local d="$USB_SYSFS/$1"
  [[ -d "$d" ]] || return 1
  if [[ -w "$d/authorized" ]]; then
    echo 0 > "$d/authorized" 2>/dev/null; sleep 1; echo 1 > "$d/authorized" 2>/dev/null
  elif [[ -w /sys/bus/usb/drivers/usb/unbind ]]; then
    echo "$1" > /sys/bus/usb/drivers/usb/unbind 2>/dev/null; sleep 1
    echo "$1" > /sys/bus/usb/drivers/usb/bind 2>/dev/null
  fi
  udevadm settle --timeout=5 2>/dev/null || true
}

# _wait_bound <busid> [seconds]: wait until the device has a working netdev
_wait_bound() {           # <busid> [seconds]
  local i n="${2:-8}" drv
  for ((i=0; i<n; i++)); do
    drv="$(_dev_bound_driver "$1")" && { echo "$drv"; return 0; }
    sleep 1
  done
  return 1
}

# _family_has_working_driver <dkms-ERE> <module>... -- <vid:pid>...
WORKING_REASON=""
_family_has_working_driver() {
  local dkms_pat="$1"; shift
  local mods=() ids=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do mods+=("$1"); shift; done
  shift
  ids=("$@")
  local id drv rc present=1 m state d

  local b unbound=0 bound_drv=""
  for id in "${ids[@]}"; do
    for b in $(_usb_devs_for_id "$id"); do
      present=0
      if d="$(_dev_bound_driver "$b")"; then bound_drv="${bound_drv:-$d}"; else unbound=1; fi
    done
  done
  # present adapters: every one must be working; one unbound identical sibling means NOT working
  if [[ $present -eq 0 ]]; then
    if [[ $unbound -eq 0 ]]; then
      WORKING_REASON="every plugged-in adapter of this kind is bound to driver '$bound_drv'"
      return 0
    fi
    WORKING_REASON="a plugged-in adapter of this kind has no driver bound"
    return 1
  fi
  for m in "${mods[@]}"; do
    if _module_loaded "$m"; then WORKING_REASON="module '$m' is already loaded"; return 0; fi
  done
  state="$(_dkms_state "$dkms_pat")"
  if [[ "$state" == "installed" ]]; then
    for m in "${mods[@]}"; do
      if _module_installed "$m"; then WORKING_REASON="module '$m' is built and installed by DKMS for kernel $KERNEL"; return 0; fi
    done
  fi
  if [[ "$state" == "broken" ]]; then
    WORKING_REASON="a DKMS entry exists but is not installed for kernel $KERNEL"
  elif [[ $present -eq 0 ]]; then
    WORKING_REASON="adapter plugged in but has no driver bound"
  else
    WORKING_REASON="driver not installed"
  fi
  return 1
}

_clean_broken_dkms() {
  local e
  [[ "$(_dkms_state "$1")" == "broken" ]] || return 0
  while read -r e; do
    [[ -n "$e" ]] || continue
    WARN "DKMS entry $e is not installed for $KERNEL -- removing it before rebuilding."
    dkms remove "$e" --all >/dev/null 2>&1 || WARN "dkms remove $e reported problems"
  done < <(_dkms_entries "$1")
}

_verify_driver() {
  local label="$1" pat="$2"; shift 2
  local m ok=1
  for m in "$@"; do _module_installed "$m" && { ok=0; break; }; done
  if [[ $ok -eq 0 && "$(_dkms_state "$pat")" == "installed" ]]; then
    LOG "VERIFIED: $label driver is built and installed for $KERNEL."
    return 0
  fi
  FAIL_SOFT "$label: DKMS build/install did not complete for $KERNEL (dkms state: $(_dkms_state "$pat"))."
  local f
  f="$(ls -t /var/lib/dkms/*/*/build/make.log 2>/dev/null | head -1)"
  [[ -n "$f" ]] && { WARN "last DKMS build log ($f):"; tail -15 "$f" | sed 's/^/    /' >&2; }
  return 1
}

_headers_present() { [[ -e "/lib/modules/$KERNEL/build" ]]; }

_secure_boot_warning() {
  if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "enabled"; then
    WARN "Secure Boot is ENABLED. Unsigned DKMS modules will build but will NOT load; the in-kernel drivers are signed and unaffected."
  fi
}

# --------------------------------------------------------------------------- #
# Detection
# --------------------------------------------------------------------------- #
# _wifi_usb_ids: vid:pid of every plugged-in USB device that is a Wi-Fi adapter,
# i.e. in the family tables OR claimed by an in-kernel wireless module alias.
_wifi_usb_ids() {        # distinct vid:pid list (used for planning)
  _wifi_usb_devs | cut -d'|' -f2 | sort -u
}

# _wifi_usb_devs: "busid|vid:pid" for EVERY plugged-in Wi-Fi USB device (identical
# adapters are listed once each)
_wifi_usb_devs() {
  local dev id
  for dev in "$USB_SYSFS"/*; do
    [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
    id="$(<"$dev/idVendor"):$(<"$dev/idProduct")"
    if [[ -n "$(_family_name "$id")" ]] || [[ -n "$(_inkernel_candidates "$id")" ]]; then
      echo "$(basename "$dev")|$id"
    fi
  done
}

# _wireless_netdevs: "name|driver|bus" for every wireless network interface
_wireless_netdevs() {
  local n d bus
  for n in "$NET_SYSFS"/*; do
    [[ -e "$n/phy80211" || -e "$n/wireless" ]] || continue
    d="$(basename "$(readlink -f "$n/device/driver" 2>/dev/null)")"
    local p; p="$(readlink -f "$n/device" 2>/dev/null)"
    if [[ "$p" == */usb* ]]; then bus=usb; elif [[ "$p" == */pci* ]]; then bus=pci; else bus="?"; fi
    echo "$(basename "$n")|${d:-unknown}|$bus"
  done
}

print_detection() {
  local busid id fam drv cands prod any=0 n d bus m bl
  echo "Kernel: $KERNEL"
  echo
  echo "Wireless network interfaces:"
  while IFS='|' read -r n d bus; do
    [[ -n "$n" ]] || continue
    any=1; printf '  %-12s driver=%-18s bus=%s\n' "$n" "$d" "$bus"
  done < <(_wireless_netdevs)
  [[ $any -eq 0 ]] && echo "  (none)"
  echo
  echo "USB Wi-Fi adapters (each physical adapter is checked separately, even if identical):"
  any=0
  while IFS='|' read -r busid id; do
    [[ -n "$busid" ]] || continue
    any=1
    fam="$(_family_name "$id")"; prod="$(_dev_product "$busid")"
    drv="$(_dev_bound_driver "$busid")"
    cands="$(_inkernel_candidates "$id" | tr '\n' ' ')"
    printf '  [%s] %s  %s%s\n' "$busid" "$id" "${prod:-?}" "${fam:+  ($fam)}"
    if [[ -n "$drv" ]]; then
      printf '      status      : WORKING - bound to %s\n' "$drv"
    else
      printf '      status      : NO WORKING DRIVER (device present but no network interface)\n'
    fi
    printf '      in-kernel   : %s\n' "${cands:-none in this kernel}"
    for m in $cands; do
      bl="$(_blocking_files "$m" | tr '\n' ' ')"
      [[ -n "$bl" ]] && printf '      !! %s is BLOCKED by: %s\n' "$m" "$bl"
    done
    if [[ -z "$drv" ]]; then
      if [[ -n "$cands" ]]; then printf '      fix         : sudo onryo -repair-drivers   (loads/unblocks the in-kernel driver)\n'
      else printf '      fix         : sudo onryo -repair-drivers   (no in-kernel driver: builds the DKMS driver)\n'; fi
    fi
  done < <(_wifi_usb_devs)
  [[ $any -eq 0 ]] && echo "  (no known USB Wi-Fi adapter plugged in)"
  echo
  echo "DKMS wireless drivers: $(dkms status 2>/dev/null | grep -iE "$FAM_BU_DKMS|$FAM_AU_DKMS" | tr '\n' ';' )"
  echo "Onryo blacklist file : $([[ -f $BLACKLIST_FILE ]] && echo "$BLACKLIST_FILE (present)" || echo "none")"
}

# --------------------------------------------------------------------------- #
# State snapshot / regression rollback
# --------------------------------------------------------------------------- #
PRE_NETDEVS=()      # "name|driver|bus" before we touched anything
PRE_DEVS_BOUND=()   # "busid|vid:pid|driver" USB adapters that were working before
snapshot_state() {
  local l busid id drv
  PRE_NETDEVS=(); PRE_DEVS_BOUND=()
  while read -r l; do [[ -n "$l" ]] && PRE_NETDEVS+=("$l"); done < <(_wireless_netdevs)
  while IFS='|' read -r busid id; do
    [[ -n "$busid" ]] || continue
    drv="$(_dev_bound_driver "$busid")" && PRE_DEVS_BOUND+=("$busid|$id|$drv")
  done < <(_wifi_usb_devs)
  LOG "Snapshot before changes: ${#PRE_NETDEVS[@]} wireless interface(s), ${#PRE_DEVS_BOUND[@]} working USB adapter(s)."
}

# After everything: every wireless driver that worked before must still work.
# Returns 0 when no regression, 1 if something was broken (after attempting a fix).
rollback_regressions() {
  local e busid id drv broke=0 d
  # 1) USB adapters (each one, identical or not) that had a netdev and lost it
  for e in "${PRE_DEVS_BOUND[@]}"; do
    IFS='|' read -r busid id drv <<< "$e"
    [[ -n "$(_dev_bound_driver "$busid")" ]] && continue
    broke=1
    WARN "REGRESSION: adapter [$busid] $id was working with '$drv' before this run but has no working driver now - restoring."
    _restore_adapter "$busid" "$id" "$drv"
  done
  # 2) any wireless driver module that was in use before but is not loaded now (PCI cards too)
  for e in "${PRE_NETDEVS[@]}"; do
    d="$(echo "$e" | cut -d'|' -f2)"
    [[ -z "$d" || "$d" == unknown ]] && continue
    if ! _module_loaded "$d" && ! [[ -d "/sys/module/$d" ]]; then
      broke=1
      WARN "REGRESSION: wireless driver '$d' was in use before this run but is not loaded now - reloading."
      _unblock_module "$d" 1 || true
      modprobe "$d" 2>/dev/null && LOG "   reloaded $d" || WARN "   could not reload $d"
    fi
  done
  # 3) interface count
  local before=${#PRE_NETDEVS[@]} after
  sleep 2
  after=$(_wireless_netdevs | grep -c . || true)
  if (( after < before )); then
    WARN "Wireless interface count dropped from $before to $after."
    broke=1
  fi
  return $broke
}

# _restore_adapter <busid> <vid:pid> <driver it used before>
_restore_adapter() {
  local busid="$1" id="$2" prev="$3" e drv
  _clean_broken_dkms "$FAM_BU_DKMS"; _clean_broken_dkms "$FAM_AU_DKMS"
  [[ -f "$BLACKLIST_FILE" ]] && { rm -f "$BLACKLIST_FILE"; LOG "   removed $BLACKLIST_FILE"; }
  _unblock_module "$prev" 1 || true
  for e in "${FAM_BU_MODS[@]}" "${FAM_AU_MODS[@]}"; do _module_loaded "$e" && modprobe -r "$e" 2>/dev/null; done
  depmod -a 2>/dev/null || true
  modprobe "$prev" 2>/dev/null || WARN "   modprobe $prev failed"
  _reprobe_usb "$busid"
  if drv="$(_wait_bound "$busid" 10)"; then
    LOG "   RESTORED: [$busid] $id is working again with '$drv'."
    return 0
  fi
  WARN "   could not restore [$busid] $id automatically - unplug/replug it, then run: sudo onryo -repair-drivers"
  return 1
}

# --------------------------------------------------------------------------- #
# Repair: give every adapter that has NO working driver a working one
# --------------------------------------------------------------------------- #
repair_adapters() {
  local busid id fam cand got allow=$REPAIR any=0 fixed=0 unfixed=0 prod cur cands
  while IFS='|' read -r busid id; do
    [[ -n "$busid" ]] || continue
    any=1
    fam="$(_family_name "$id")"; prod="$(_dev_product "$busid")"
    cur="$(_dev_bound_driver "$busid")"
    if [[ -n "$cur" ]]; then
      # Working right now -- but a modprobe.d block on its module means it will NOT load
      # after the next reboot. Fix that only when explicitly asked (--repair).
      if [[ -n "$(_blocking_files "$cur")" ]]; then
        WARN "Adapter [$busid] $id works now with '$cur', but '$cur' is blocked in modprobe.d: $(_blocking_files "$cur" | tr '\n' ' ')- it will NOT load after a reboot."
        _unblock_module "$cur" "$allow" || true
      fi
      continue
    fi
    LOG "Adapter [$busid] $id (${prod:-?}${fam:+, $fam}) has NO working driver - repairing..."
    cands="$(_inkernel_candidates "$id")"
    got=""
    if [[ -n "$cands" ]]; then
      LOG "   in-kernel driver(s) for this chipset: $(echo $cands)"
      for cand in $cands; do
        # a third-party block we may not touch (no --repair): still load the module now, it
        # just won't autoload after a reboot (the warning from _unblock_module says so)
        _unblock_module "$cand" "$allow" || true
        if ! modprobe "$cand" 2>/dev/null; then WARN "   modprobe $cand failed (missing firmware? check: dmesg | tail -30)"; continue; fi
        _reprobe_usb "$busid"
        if got="$(_wait_bound "$busid" 10)"; then break; fi
      done
      if [[ -z "$got" ]]; then
        _ensure_firmware
        for cand in $cands; do modprobe -r "$cand" 2>/dev/null; modprobe "$cand" 2>/dev/null; done
        _reprobe_usb "$busid"
        got="$(_wait_bound "$busid" 10)" || got=""
      fi
    fi
    if [[ -z "$got" && $REPAIR -eq 1 ]]; then
      LOG "   in-kernel route did not give a working interface; trying the DKMS driver..."
      if _dkms_for_id "$id"; then got="$(_wait_bound "$busid" 10)" || got=""; fi
    fi
    if [[ -n "$got" ]]; then
      LOG "   FIXED: [$busid] $id now works with driver '$got'."
      fixed=$((fixed+1))
    else
      WARN "   [$busid] $id still has no working driver. Check: dmesg | tail -40 ; lsusb ; $(basename "$0") --detect"
      unfixed=$((unfixed+1))
    fi
  done < <(_wifi_usb_devs)
  [[ $any -eq 1 ]] && LOG "Repair summary: $fixed fixed, $unfixed still without a driver."
  return $(( unfixed > 0 ))
}

_FIRMWARE_TRIED=0
_ensure_firmware() {
  [[ $_FIRMWARE_TRIED -eq 1 ]] && return 0
  _FIRMWARE_TRIED=1
  if dmesg 2>/dev/null | tail -300 | grep -qiE "firmware.*(fail|not found|error)|failed to load firmware|Direct firmware load"; then
    LOG "   firmware load errors in dmesg - installing/updating linux-firmware"
    apt-get install -y --no-install-recommends linux-firmware >/dev/null 2>&1 || WARN "   could not install linux-firmware"
  fi
}

# _dkms_for_id <vid:pid>: build the matching DKMS driver for this adapter (last resort)
_dkms_for_id() {
  local id="$1" x
  for x in "${FAM_BU_IDS[@]}"; do [[ $x == "$id" ]] && { _install_bu; return $?; }; done
  for x in "${FAM_AU_IDS[@]}"; do [[ $x == "$id" ]] && { _install_au "$id"; return $?; }; done
  return 1
}

# --------------------------------------------------------------------------- #
# Purge of existing out-of-tree drivers
# --------------------------------------------------------------------------- #
PURGE_DKMS_PAT='88x2bu|8822bu|8812bu|8812au|88xxau'
PURGE_MODULES=(88x2bu 88XXau 8812au rtl8812au rtl88x2bu)
PURGE_SRC_GLOBS=("$SRC_DIR"/88x2bu* "$SRC_DIR"/rtl8812au* "$SRC_DIR"/realtek-rtl88xxau* "$SRC_DIR"/rtl88x2bu*)
PURGE_APT_PAT='(88x2bu|8822bu|8812au|88xxau).*dkms|dkms.*(88x2bu|8812au|88xxau)|^(realtek-rtl88xxau|rtl8812au|rtl88x2bu)'

_purge_inventory() {
  PURGE_FOUND_DKMS=(); PURGE_FOUND_SRC=(); PURGE_FOUND_APT=(); PURGE_FOUND_MODS=()
  local e g m p
  while read -r e; do [[ -n "$e" ]] && PURGE_FOUND_DKMS+=("$e"); done < <(_dkms_entries "$PURGE_DKMS_PAT")
  for g in "${PURGE_SRC_GLOBS[@]}"; do [[ -e "$g" ]] && PURGE_FOUND_SRC+=("$g"); done
  while read -r p; do [[ -n "$p" ]] && PURGE_FOUND_APT+=("$p"); done \
    < <(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^ii/ {print $2}' | grep -E "$PURGE_APT_PAT" || true)
  for m in "${PURGE_MODULES[@]}"; do _module_loaded "$m" && PURGE_FOUND_MODS+=("$m"); done
  PURGE_FOUND_BL=0; [[ -f "$BLACKLIST_FILE" ]] && PURGE_FOUND_BL=1
  local n=$(( ${#PURGE_FOUND_DKMS[@]} + ${#PURGE_FOUND_SRC[@]} + ${#PURGE_FOUND_APT[@]} + ${#PURGE_FOUND_MODS[@]} + PURGE_FOUND_BL ))
  [[ $n -gt 0 ]]
}

_default_route_driver() {
  local ifc
  ifc="$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)"
  [[ -n "$ifc" ]] && basename "$(readlink -f "/sys/class/net/$ifc/device/driver" 2>/dev/null)" 2>/dev/null
}

purge_existing_drivers() {
  if ! _purge_inventory; then
    LOG "Purge: no existing out-of-tree Realtek wireless drivers found -- nothing to purge."
    return 0
  fi
  LOG "Existing out-of-tree wireless driver components found:"
  local x
  for x in "${PURGE_FOUND_DKMS[@]}"; do LOG "   DKMS entry     : $x"; done
  for x in "${PURGE_FOUND_SRC[@]}";  do LOG "   source tree    : $x"; done
  for x in "${PURGE_FOUND_APT[@]}";  do LOG "   apt package    : $x"; done
  for x in "${PURGE_FOUND_MODS[@]}"; do LOG "   loaded module  : $x"; done
  [[ $PURGE_FOUND_BL -eq 1 ]] && LOG "   modprobe file  : $BLACKLIST_FILE"
  LOG "(In-kernel drivers such as mt7921u, rtw88 and brcmfmac are never removed.)"

  local do_purge=0 ans drv warn
  case "$PURGE" in
    yes) do_purge=1 ;;
    no)  do_purge=0 ;;
    ask)
      if [[ -t 0 ]]; then
        drv="$(_default_route_driver)"; warn=""
        for x in "${PURGE_FOUND_MODS[@]}"; do [[ -n "$drv" && "${drv,,}" == "${x,,}" ]] && warn=1; done
        [[ -n "$warn" ]] && echo "[driver-setup] !! The adapter carrying this machine's default route uses '$drv'. Purging will drop that connection (and any SSH session over it)." >&2
        read -rp "[driver-setup] Purge these existing wireless drivers before installing? (yes/no) [no]: " ans
        [[ "$ans" == "yes" || "$ans" == "y" ]] && do_purge=1
      else
        LOG "Purge: no terminal attached and no --purge flag -- not purging (use --purge to force)."
      fi
      ;;
  esac
  if [[ $do_purge -eq 0 ]]; then LOG "Not purging existing drivers."; return 0; fi

  LOG "Purging existing wireless drivers..."
  for x in "${PURGE_MODULES[@]}"; do
    if _module_loaded "$x"; then modprobe -r "$x" 2>/dev/null && LOG "   unloaded $x" || WARN "could not unload $x (in use?)"; fi
  done
  for x in "${PURGE_FOUND_DKMS[@]}"; do
    dkms remove "$x" --all >/dev/null 2>&1 && LOG "   dkms removed $x" || WARN "dkms remove $x reported problems"
  done
  if [[ ${#PURGE_FOUND_APT[@]} -gt 0 ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y "${PURGE_FOUND_APT[@]}" >/dev/null 2>&1 \
      && LOG "   apt purged: ${PURGE_FOUND_APT[*]}" || WARN "apt purge of ${PURGE_FOUND_APT[*]} reported problems"
  fi
  for x in "${PURGE_FOUND_SRC[@]}"; do rm -rf -- "$x" && LOG "   removed $x"; done
  if [[ $PURGE_FOUND_BL -eq 1 ]]; then rm -f "$BLACKLIST_FILE" && LOG "   removed $BLACKLIST_FILE"; fi
  depmod -a 2>/dev/null || true
  LOG "Purge complete."
}

# --------------------------------------------------------------------------- #
# DKMS installs (only reached when the kernel has no driver, or --dkms/--repair)
# --------------------------------------------------------------------------- #
_clone_or_update() {
  local dest="$1" url="$2" ref="${3:-}"
  if [[ -d "$dest/.git" ]]; then
    LOG "Updating existing checkout at $dest ..."
    git -C "$dest" fetch --depth 1 origin "${ref:-HEAD}" 2>/dev/null || true
    git -C "$dest" pull --ff-only 2>/dev/null || true
  else
    LOG "Cloning $url -> $dest ..."
    rm -rf "$dest"
    git clone --depth 1 ${ref:+--branch "$ref"} "$url" "$dest" || { FAIL_SOFT "git clone failed for $url"; return 1; }
  fi
  [[ -n "$ref" ]] && git -C "$dest" checkout "$ref" 2>/dev/null || true
  return 0
}

_dkms_prereqs() {
  [[ "${_DKMS_PREREQ_DONE:-0}" == 1 ]] && return "${_DKMS_PREREQ_RC:-0}"
  _DKMS_PREREQ_DONE=1
  LOG "Installing build dependencies (dkms, headers, git, build tools)..."
  apt-get update -qq || WARN "apt-get update failed; continuing with cached indexes"
  apt-get install -y --no-install-recommends dkms build-essential bc git libelf-dev python3 "linux-headers-${KERNEL}" 2>/dev/null \
    || apt-get install -y --no-install-recommends "linux-headers-generic" 2>/dev/null \
    || WARN "Could not install kernel headers automatically for ${KERNEL}."
  _secure_boot_warning
  if ! _headers_present; then
    FAIL_SOFT "Kernel headers for $KERNEL are missing (/lib/modules/$KERNEL/build) -- DKMS builds cannot succeed. Install linux-headers-$KERNEL, or rely on the in-kernel driver."
    _DKMS_PREREQ_RC=1; return 1
  fi
  _DKMS_PREREQ_RC=0; return 0
}

_install_bu() {
  LOG "=== TP-Link Archer T3U family: DKMS driver (88x2bu) ==="
  _dkms_prereqs || return 1
  _clean_broken_dkms "$FAM_BU_DKMS"
  local dest="$SRC_DIR/88x2bu-20210702"
  _clone_or_update "$dest" "https://github.com/morrownr/88x2bu-20210702.git" || return 1
  ( cd "$dest" && ./install-driver.sh NoPrompt ) || FAIL_SOFT "88x2bu install-driver.sh failed -- check kernel headers for $KERNEL"
  _verify_driver "88x2bu" "$FAM_BU_DKMS" 88x2bu || return 1
  modprobe 88x2bu 2>/dev/null && LOG "88x2bu module loaded." || WARN "88x2bu did not load (Secure Boot, or no adapter plugged in)."
  return 0
}

# _install_au [vid:pid of the plugged-in adapter, for verification]
_install_au() {
  local id="${1:-0bda:8812}"
  LOG "=== ALFA AWUS036ACH/AC: DKMS driver (88XXau / rtl8812au) ==="
  _dkms_prereqs || return 1
  _clean_broken_dkms "$FAM_AU_DKMS"
  local dest="$SRC_DIR/rtl8812au"
  _clone_or_update "$dest" "https://github.com/aircrack-ng/rtl8812au.git" || return 1
  ( cd "$dest" && make dkms_install ) || FAIL_SOFT "rtl8812au dkms_install failed -- check kernel headers for $KERNEL"
  _verify_driver "88XXau" "$FAM_AU_DKMS" 88XXau 8812au || return 1
  _activate_au_dkms "$id"
}

# Switch the ALFA adapter from the in-kernel rtw88_8812au to the DKMS 88XXau driver --
# the blacklist is written ONLY after 88XXau is proven to work on the plugged-in
# adapter, and reverted if it doesn't. If the adapter isn't plugged in we cannot
# verify, so we do NOT blacklist anything.
_activate_au_dkms() {
  local id="$1" b got bad=0 devs
  devs="$(_usb_devs_for_id "$id")"
  if [[ -z "$devs" ]]; then
    LOG "88XXau built. Adapter not plugged in, so the in-kernel rtw88 driver is NOT blacklisted (can't verify 88XXau yet)."
    return 0
  fi
  modprobe -r rtw88_8812au rtw88_8812au_common 2>/dev/null || true
  if ! modprobe 88XXau 2>/dev/null; then
    WARN "88XXau did not load - keeping the in-kernel driver."
    modprobe rtw88_8812au 2>/dev/null || true
    return 1
  fi
  for b in $devs; do                      # every identical adapter must work with 88XXau
    _reprobe_usb "$b"
    got="$(_wait_bound "$b" 10)" || { bad=1; WARN "adapter [$b] has no working interface with 88XXau"; }
  done
  if [[ $bad -eq 0 ]]; then
    cat > "$BLACKLIST_FILE" <<'EOF'
# Installed by Onryo's driver_setup.sh AFTER the DKMS 88XXau driver was verified working
# on every plugged-in adapter. Prefers aircrack-ng 88XXau (better monitor/injection) over
# the in-kernel rtw88_8812au. Remove this file (or run: sudo onryo -repair-drivers) to go
# back to the in-kernel driver.
blacklist rtw88_8812au
blacklist rtw88_8812au_common
EOF
    LOG "88XXau verified working on every ALFA adapter; in-kernel rtw88_8812au blacklisted in $BLACKLIST_FILE."
    return 0
  fi
  WARN "88XXau did NOT work on every adapter - reverting to the in-kernel driver."
  modprobe -r 88XXau 2>/dev/null || true
  rm -f "$BLACKLIST_FILE"
  modprobe rtw88_8812au 2>/dev/null || true
  for b in $devs; do _reprobe_usb "$b"; _wait_bound "$b" 10 >/dev/null || true; done
  return 1
}

# --------------------------------------------------------------------------- #
# Plan per family: skip (working) / in-kernel / DKMS
# --------------------------------------------------------------------------- #
_plan_family() {  # <label> <dkms-ERE> <skip-flag> <ids-array-name> <mods-array-name>
  local label="$1" pat="$2" skip="$3" idsname="$4" modsname="$5"
  local -n ids="$idsname"; local -n mods="$modsname"
  [[ "$skip" -eq 1 ]] && { PLAN="skip"; return; }
  local id c="" present=1
  for id in "${ids[@]}"; do
    c+="$(_inkernel_candidates "$id")"$'\n'
    [[ -n "$(_usb_devs_for_id "$id")" ]] && present=0
  done
  c="$(echo "$c" | sed '/^$/d' | sort -u | tr '\n' ' ')"
  if [[ $FORCE -eq 0 ]] && _family_has_working_driver "$pat" "${mods[@]}" -- "${ids[@]}"; then
    LOG "$label: SKIPPING install -- $WORKING_REASON."
    PLAN="skip"
  elif [[ $present -eq 1 && $FORCE -eq 0 ]]; then
    LOG "$label: no such adapter plugged in - nothing to install (plug it in and run: sudo onryo -repair-drivers)."
    PLAN="skip"
  elif [[ $PREFER_DKMS -eq 0 && -n "$c" ]]; then
    LOG "$label: the kernel already has a driver ($c) - NOT building an out-of-tree one (use --dkms to prefer it)."
    PLAN="inkernel"
  else
    LOG "$label: needs the DKMS driver ($( [[ -z "$c" ]] && echo 'no in-kernel driver for this kernel' || echo '--dkms requested'))."
    PLAN="dkms"
  fi
}

# --------------------------------------------------------------------------- #
# Source-only mode for tests: define the functions, run nothing.
# --------------------------------------------------------------------------- #
if [[ "${ONRYO_DS_SOURCE_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

if [[ $DETECT_ONLY -eq 1 ]]; then
  print_detection
  exit 0
fi

if [[ $EUID -ne 0 && "${ONRYO_DS_TEST_ROOT:-0}" != "1" ]]; then
  echo "[driver-setup] Must run as root (sudo ./driver_setup.sh); use --detect for a read-only report" >&2
  exit 1
fi

LOG "Running kernel: $KERNEL"
snapshot_state

# --------------------------------------------------------------------------- #
# 0. Optional purge (asks; default no)
# --------------------------------------------------------------------------- #
if [[ $SKIP_REALTEK_BU -eq 0 || $SKIP_REALTEK_AU -eq 0 ]]; then
  purge_existing_drivers
fi

LOG "--- Detected hardware ---"
print_detection | tee -a "$LOG_FILE"

# --------------------------------------------------------------------------- #
# 1. Plan per family: skip (working) / in-kernel / DKMS
# --------------------------------------------------------------------------- #
NEED_BU=0; NEED_AU=0
_plan_family "TP-Link Archer T3U family (88x2bu)" "$FAM_BU_DKMS" "$SKIP_REALTEK_BU" FAM_BU_IDS FAM_BU_MODS; [[ $PLAN == dkms ]] && NEED_BU=1
_plan_family "ALFA AWUS036ACH/AC (88XXau)"        "$FAM_AU_DKMS" "$SKIP_REALTEK_AU" FAM_AU_IDS FAM_AU_MODS; [[ $PLAN == dkms ]] && NEED_AU=1

# --------------------------------------------------------------------------- #
# 2. DKMS builds (only where planned)
# --------------------------------------------------------------------------- #
if [[ $NEED_BU -eq 1 ]]; then _install_bu || true; fi
if [[ $NEED_AU -eq 1 ]]; then _install_au "0bda:8812" || true; fi

# mt7921u: in-kernel only; just make sure firmware is current when the adapter lacks a driver
if [[ $SKIP_MEDIATEK -eq 0 ]]; then
  if [[ $FORCE -eq 0 ]] && _family_has_working_driver 'mt7921u' mt7921u -- "${FAM_MT_IDS[@]}"; then
    LOG "mt7921u (ALFA AWUS036AXM/AXML): SKIPPING -- $WORKING_REASON."
  elif _usb_dev_dir "${FAM_MT_IDS[0]}" >/dev/null; then
    LOG "mt7921u: adapter present without a driver - ensuring firmware and kernel support."
    KM="$(echo "$KERNEL" | cut -d. -f1)"; Kn="$(echo "$KERNEL" | cut -d. -f2)"
    (( KM < 5 || (KM == 5 && Kn < 18) )) && WARN "Kernel $KERNEL is older than 5.18 -- mt7921u may be missing."
    apt-get install -y --no-install-recommends linux-firmware >/dev/null 2>&1 || WARN "Could not update linux-firmware."
    modprobe mt7921u 2>/dev/null || WARN "mt7921u did not load (dmesg | grep -i mt79)."
  else
    LOG "mt7921u: adapter not plugged in - nothing to do."
  fi
fi

# --------------------------------------------------------------------------- #
# 3. Repair: any detected adapter still without a working driver
# --------------------------------------------------------------------------- #
LOG "--- Checking every detected adapter ---"
repair_adapters || true

# --------------------------------------------------------------------------- #
# 4. Safety net: never finish with a wireless driver worse than we found it
# --------------------------------------------------------------------------- #
if [[ $AUTO_REPAIR -eq 1 ]]; then
  if rollback_regressions; then
    LOG "Verified: every wireless driver that worked before still works."
  else
    WARN "Some wireless drivers needed to be restored (see above). If an adapter is still missing: unplug/replug it, then run: sudo onryo -repair-drivers"
  fi
else
  LOG "Automatic regression repair is disabled (--no-auto-repair)."
fi

LOG ""
LOG "--- Final state ---"
print_detection | tee -a "$LOG_FILE"
LOG "Done. Detect/repair any time with: onryo -drivers  /  sudo onryo -repair-drivers"
