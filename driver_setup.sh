#!/usr/bin/env bash
# Onryo - driver_setup.sh
#
# Installs/updates the out-of-tree kernel drivers for the wireless adapters
# this deployment targets, and sanity-checks the in-kernel one:
#
#   TP-Link Archer T3U / T3U Nano / T3U Plus   (RTL8812BU/8822BU) -> 88x2bu
#   ALFA AWUS036ACH / AWUS036AC                 (RTL8812AU)       -> 88XXau
#   ALFA AWUS036AXM / AWUS036AXML               (MT7921AU)        -> mt7921u (in-kernel)
#
# Why this exists: onryo-netmgr.service and backend/network_manager/*.py
# only ever operate on interfaces that ALREADY exist in /sys/class/net. If
# a USB adapter's kernel module never loaded, the adapter never becomes a
# wlan* interface: no AP, no uplink, no client connection. This is not a
# role/config problem, the adapter is invisible to Linux until its driver
# is installed.
#
# All wireless-adapter driver detection/installation lives HERE, in the
# base Onryo project -- NOT in any plugin.
#
# What it does, in order:
#   0. Optionally PURGE existing out-of-tree drivers for these chipsets
#      (asks first; default is NO). Removes DKMS entries, /usr/src sources,
#      distro dkms packages and Onryo's rtw88 blacklist, and unloads the
#      modules. In-kernel drivers (mt7921u, rtw88, brcmfmac) are never touched.
#   1. For each adapter family, SKIPS the install when a working driver is
#      already there:
#        - the adapter is plugged in and already bound to a driver that
#          created a network interface (out-of-tree OR in-kernel), or
#        - the module is already built+installed by DKMS for the running
#          kernel, or loaded.
#      A DKMS entry that exists but is NOT installed for the running kernel
#      (half-built / left over from an older kernel) is treated as broken:
#      it is removed and rebuilt cleanly instead of being "skipped".
#   2. Builds what is missing, then VERIFIES it (dkms status + modinfo) and
#      prints the build log tail if it failed.
#
# Safe to re-run. Must run as root.
#
# Usage: sudo ./driver_setup.sh [--purge | --no-purge] [--force]
#                               [--skip-88x2bu] [--skip-88xxau] [--skip-mediatek]
#   --purge      purge existing drivers first, without asking
#   --no-purge   never purge, without asking
#   (neither)    ask if a terminal is attached, otherwise do not purge
#   --force      do not skip families that already have a working driver

set -uo pipefail  # NOT -e: one failed driver must not abort the others.

SKIP_REALTEK_BU=0
SKIP_REALTEK_AU=0
SKIP_MEDIATEK=0
PURGE="ask"      # ask | yes | no
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --skip-realtek) SKIP_REALTEK_BU=1; SKIP_REALTEK_AU=1 ;;
    --skip-88x2bu)  SKIP_REALTEK_BU=1 ;;
    --skip-88xxau)  SKIP_REALTEK_AU=1 ;;
    --skip-mediatek|--skip-mt7921u) SKIP_MEDIATEK=1 ;;
    --purge)        PURGE="yes" ;;
    --no-purge)     PURGE="no" ;;
    --force)        FORCE=1 ;;
    *) echo "[driver-setup] Unknown option: $arg" >&2; exit 1 ;;
  esac
done

SRC_DIR="/usr/src"
LOG_FILE="/var/log/onryo/driver-setup.log"
USB_SYSFS="${ONRYO_USB_SYSFS:-/sys/bus/usb/devices}"      # overridable for tests
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

LOG() { echo "[driver-setup] $*" | tee -a "$LOG_FILE" 2>/dev/null || echo "[driver-setup] $*"; }
WARN() { echo "[driver-setup] WARNING: $*" | tee -a "$LOG_FILE" >&2 2>/dev/null || echo "[driver-setup] WARNING: $*" >&2; }
FAIL_SOFT() { echo "[driver-setup] ERROR (continuing): $*" | tee -a "$LOG_FILE" >&2 2>/dev/null || echo "[driver-setup] ERROR (continuing): $*" >&2; }

KERNEL="$(uname -r)"

# --------------------------------------------------------------------------- #
# Detection helpers
# --------------------------------------------------------------------------- #

# _module_loaded <name> : is the module currently loaded? (lsmod uses '_' for '-')
_module_loaded() {
  local m="${1//-/_}"
  lsmod 2>/dev/null | awk '{print $1}' | grep -qix -- "$m"
}

# _module_installed <name> : does the running kernel have a module file for it?
_module_installed() {
  modinfo -k "$KERNEL" "$1" >/dev/null 2>&1
}

# _dkms_state <ERE-pattern> : prints one of
#   installed - a matching DKMS entry is built+installed for the RUNNING kernel
#   broken    - matching DKMS entries exist, none installed for this kernel
#   none      - no matching DKMS entry
# (handles 'name/ver, kernel, arch: status' and 'name, ver, kernel, arch: status')
_dkms_state() {
  local lines
  lines="$(dkms status 2>/dev/null | grep -iE -- "$1" || true)"
  if [[ -z "$lines" ]]; then echo none; return; fi
  if echo "$lines" | grep -F -- "$KERNEL" | grep -qi ": installed"; then
    echo installed
  else
    echo broken
  fi
}

# _dkms_entries <ERE-pattern> : prints 'name/version' for every matching entry
_dkms_entries() {
  dkms status 2>/dev/null | grep -iE -- "$1" \
    | sed -E 's/^([^/,: ]+)[/,] *([^,: ]+).*/\1\/\2/' | sort -u
}

# _usb_adapter_driver <vid:pid> : look for a plugged-in USB device with this id.
#   exit 1  - not plugged in
#   exit 0  - plugged in; prints the driver name if one is bound AND created a
#             network interface (i.e. working), prints nothing if unbound.
_usb_adapter_driver() {
  local vid="${1%%:*}" pid="${1##*:}" dev found=1 ifdir drv
  for dev in "$USB_SYSFS"/*; do
    [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
    [[ "$(<"$dev/idVendor")" == "$vid" && "$(<"$dev/idProduct")" == "$pid" ]] || continue
    found=0
    for ifdir in "$dev":*; do
      [[ -d "$ifdir/net" && -L "$ifdir/driver" ]] || continue
      drv="$(basename "$(readlink -f "$ifdir/driver")")"
      echo "$drv"
      return 0
    done
  done
  return $found
}

# _family_has_working_driver <dkms-ERE> <module>... -- <vid:pid>...
# Returns 0 (and sets WORKING_REASON) when no install is needed; returns 1 and
# sets WORKING_REASON to the reason an install is needed otherwise.
WORKING_REASON=""
_family_has_working_driver() {
  local dkms_pat="$1"; shift
  local mods=() ids=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do mods+=("$1"); shift; done
  shift
  ids=("$@")
  local id drv rc present=1 m state

  for id in "${ids[@]}"; do
    drv="$(_usb_adapter_driver "$id")"; rc=$?
    if [[ $rc -eq 0 ]]; then
      present=0
      if [[ -n "$drv" ]]; then
        WORKING_REASON="adapter $id is plugged in and already bound to driver '$drv'"
        return 0
      fi
    fi
  done

  for m in "${mods[@]}"; do
    if _module_loaded "$m"; then
      WORKING_REASON="module '$m' is already loaded"
      return 0
    fi
  done

  state="$(_dkms_state "$dkms_pat")"
  if [[ "$state" == "installed" ]]; then
    for m in "${mods[@]}"; do
      if _module_installed "$m"; then
        WORKING_REASON="module '$m' is built and installed by DKMS for kernel $KERNEL"
        return 0
      fi
    done
  fi
  if [[ "$state" == "broken" ]]; then
    WORKING_REASON="a DKMS entry exists but is not installed for kernel $KERNEL (will be rebuilt)"
  elif [[ $present -eq 0 ]]; then
    WORKING_REASON="adapter plugged in but has no driver bound"
  else
    WORKING_REASON="driver not installed"
  fi
  return 1
}

# _clean_broken_dkms <ERE-pattern> : remove DKMS entries that are not installed
# for the running kernel, so the rebuild starts from a clean state.
_clean_broken_dkms() {
  local e
  [[ "$(_dkms_state "$1")" == "broken" ]] || return 0
  while read -r e; do
    [[ -n "$e" ]] || continue
    WARN "DKMS entry $e exists but is not installed for $KERNEL -- removing it and rebuilding cleanly."
    dkms remove "$e" --all >/dev/null 2>&1 || WARN "dkms remove $e reported problems"
  done < <(_dkms_entries "$1")
}

# _verify_driver <label> <dkms-ERE> <module>... : post-install verification
_verify_driver() {
  local label="$1" pat="$2"; shift 2
  local m ok=1
  for m in "$@"; do
    if _module_installed "$m"; then ok=0; break; fi
  done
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
    WARN "Secure Boot is ENABLED. Unsigned DKMS modules (88x2bu/88XXau) will build but will NOT load. Disable Secure Boot in firmware, or enroll a MOK key."
  fi
}

# --------------------------------------------------------------------------- #
# Purge of existing out-of-tree drivers
# --------------------------------------------------------------------------- #
PURGE_DKMS_PAT='88x2bu|8822bu|8812bu|8812au|88xxau'
PURGE_MODULES=(88x2bu 88XXau 8812au rtl8812au rtl88x2bu)
PURGE_SRC_GLOBS=("$SRC_DIR"/88x2bu* "$SRC_DIR"/rtl8812au* "$SRC_DIR"/realtek-rtl88xxau* "$SRC_DIR"/rtl88x2bu*)
PURGE_APT_PAT='(88x2bu|8822bu|8812au|88xxau).*dkms|dkms.*(88x2bu|8812au|88xxau)|^(realtek-rtl88xxau|rtl8812au|rtl88x2bu)'
BLACKLIST_FILE="/etc/modprobe.d/onryo-blacklist-rtw88-8812au.conf"

# Fills PURGE_FOUND_*; returns 0 when there is something to purge.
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
        for x in "${PURGE_FOUND_MODS[@]}"; do
          [[ -n "$drv" && "${drv,,}" == "${x,,}" ]] && warn=1
        done
        [[ -n "$warn" ]] && echo "[driver-setup] !! The adapter carrying this machine's default route uses '$drv'. Purging will drop that connection (and any SSH session over it)." >&2
        read -rp "[driver-setup] Purge these existing wireless drivers before installing? (yes/no) [no]: " ans
        [[ "$ans" == "yes" || "$ans" == "y" ]] && do_purge=1
      else
        LOG "Purge: no terminal attached and no --purge flag -- not purging (use --purge to force)."
      fi
      ;;
  esac
  if [[ $do_purge -eq 0 ]]; then
    LOG "Not purging existing drivers."
    return 0
  fi

  LOG "Purging existing wireless drivers..."
  for x in "${PURGE_MODULES[@]}"; do
    if _module_loaded "$x"; then
      modprobe -r "$x" 2>/dev/null && LOG "   unloaded $x" || WARN "could not unload $x (in use?)"
    fi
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
  LOG "Purge complete; the steps below will rebuild what is needed."
}

# --------------------------------------------------------------------------- #
# Source-only mode for tests: define the functions, run nothing.
# --------------------------------------------------------------------------- #
if [[ "${ONRYO_DS_SOURCE_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

if [[ $EUID -ne 0 ]]; then
  echo "[driver-setup] Must run as root (sudo ./driver_setup.sh)" >&2
  exit 1
fi

LOG "Running kernel: $KERNEL"

_clone_or_update() {
  local dest="$1" url="$2" ref="${3:-}"
  if [[ -d "$dest/.git" ]]; then
    LOG "Updating existing checkout at $dest ..."
    git -C "$dest" fetch --depth 1 origin "${ref:-HEAD}" 2>/dev/null || true
    git -C "$dest" pull --ff-only 2>/dev/null || true
  else
    LOG "Cloning $url -> $dest ..."
    rm -rf "$dest"
    git clone --depth 1 ${ref:+--branch "$ref"} "$url" "$dest" \
      || { FAIL_SOFT "git clone failed for $url"; return 1; }
  fi
  if [[ -n "$ref" ]]; then
    git -C "$dest" checkout "$ref" 2>/dev/null || true
  fi
  return 0
}

# --------------------------------------------------------------------------- #
# 0. Optional purge (asks; default no)
# --------------------------------------------------------------------------- #
if [[ $SKIP_REALTEK_BU -eq 0 || $SKIP_REALTEK_AU -eq 0 ]]; then
  purge_existing_drivers
fi

# --------------------------------------------------------------------------- #
# Decide what actually needs installing BEFORE touching apt/DKMS, so a system
# whose adapters already work is left completely alone.
# --------------------------------------------------------------------------- #
NEED_BU=0; NEED_AU=0; NEED_MT=0

if [[ $SKIP_REALTEK_BU -eq 0 ]]; then
  if [[ $FORCE -eq 0 ]] && _family_has_working_driver '88x2bu|8822bu|8812bu' 88x2bu rtl88x2bu -- 2357:012d 2357:012e 2357:0138; then
    LOG "88x2bu (TP-Link Archer T3U family): SKIPPING install -- $WORKING_REASON."
  else
    LOG "88x2bu (TP-Link Archer T3U family): needs install ($WORKING_REASON)."
    NEED_BU=1
  fi
fi
if [[ $SKIP_REALTEK_AU -eq 0 ]]; then
  if [[ $FORCE -eq 0 ]] && _family_has_working_driver '8812au|88xxau' 88XXau 8812au rtl8812au -- 0bda:8812; then
    LOG "88XXau (ALFA AWUS036ACH/AC): SKIPPING install -- $WORKING_REASON."
    case "$WORKING_REASON" in
      *rtw88*) LOG "   (note: the in-kernel rtw88 driver is in use; it has weaker monitor/injection support than 88XXau. Re-run with --force --purge to switch to the aircrack 88XXau driver.)" ;;
    esac
  else
    LOG "88XXau (ALFA AWUS036ACH/AC): needs install ($WORKING_REASON)."
    NEED_AU=1
  fi
fi
if [[ $SKIP_MEDIATEK -eq 0 ]]; then
  if [[ $FORCE -eq 0 ]] && _family_has_working_driver 'mt7921u' mt7921u -- 0e8d:7961; then
    LOG "mt7921u (ALFA AWUS036AXM/AXML): SKIPPING firmware/kernel step -- $WORKING_REASON."
  else
    NEED_MT=1
  fi
fi

# --------------------------------------------------------------------------- #
# Build dependencies (only if a DKMS build is actually needed)
# --------------------------------------------------------------------------- #
if [[ $NEED_BU -eq 1 || $NEED_AU -eq 1 ]]; then
  LOG "Installing build dependencies (dkms, headers, git, build tools)..."
  apt-get update -qq || WARN "apt-get update failed; continuing with cached indexes"
  apt-get install -y --no-install-recommends \
      dkms build-essential bc git libelf-dev python3 \
      "linux-headers-${KERNEL}" 2>/dev/null \
    || apt-get install -y --no-install-recommends "linux-headers-generic" 2>/dev/null \
    || WARN "Could not install kernel headers automatically for ${KERNEL}."
  if ! _headers_present; then
    FAIL_SOFT "Kernel headers for $KERNEL are missing (/lib/modules/$KERNEL/build) -- DKMS builds cannot succeed. Install them (sudo apt-get install linux-headers-$KERNEL) or boot a kernel that has headers, then re-run."
    NEED_BU=0; NEED_AU=0
  fi
  _secure_boot_warning
else
  LOG "No DKMS build needed -- skipping build dependencies."
fi

# --------------------------------------------------------------------------- #
# 1. TP-Link Archer T3U / T3U Nano / T3U Plus (Realtek RTL8812BU/8822BU, 88x2bu)
#    USB IDs: 2357:012d (T3U), 2357:012e (T3U Nano), 2357:0138 (T3U Plus)
# --------------------------------------------------------------------------- #
if [[ $NEED_BU -eq 1 ]]; then
  LOG "=== TP-Link Archer T3U / T3U Nano driver (88x2bu) ==="
  _clean_broken_dkms '88x2bu|8822bu|8812bu'
  DEST="$SRC_DIR/88x2bu-20210702"
  if _clone_or_update "$DEST" "https://github.com/morrownr/88x2bu-20210702.git"; then
    ( cd "$DEST" && ./install-driver.sh NoPrompt ) \
      || FAIL_SOFT "88x2bu install-driver.sh failed -- check kernel headers for $KERNEL"
    _verify_driver "88x2bu" '88x2bu|8822bu|8812bu' 88x2bu
  fi
  modprobe 88x2bu 2>/dev/null && LOG "88x2bu module loaded." \
    || WARN "88x2bu did not load (no adapter plugged in yet, Secure Boot, or build failed above)."
fi

# --------------------------------------------------------------------------- #
# 2. ALFA AWUS036ACH / AWUS036AC (Realtek RTL8812AU, 88XXau)
#    USB ID: 0bda:8812
#    The in-kernel rtw88 driver can grab this ID first with worse monitor/
#    injection support, so we blacklist it in favor of the DKMS 88XXau build.
# --------------------------------------------------------------------------- #
if [[ $NEED_AU -eq 1 ]]; then
  LOG "=== ALFA AWUS036ACH/AC driver (88XXau / rtl8812au) ==="
  _clean_broken_dkms '8812au|88xxau'
  DEST="$SRC_DIR/rtl8812au"
  if _clone_or_update "$DEST" "https://github.com/aircrack-ng/rtl8812au.git"; then
    ( cd "$DEST" && make dkms_install ) \
      || FAIL_SOFT "rtl8812au dkms_install failed -- check kernel headers for $KERNEL"
    _verify_driver "88XXau" '8812au|88xxau' 88XXau 8812au
  fi
  if [[ ! -f "$BLACKLIST_FILE" ]]; then
    LOG "Blacklisting in-kernel rtw88 8812au modules so 88XXau (DKMS) wins..."
    cat > "$BLACKLIST_FILE" <<'EOF'
# Installed by Onryo's driver_setup.sh.
# The in-kernel rtw88 driver has weaker monitor-mode/injection support for
# the RTL8812AU (ALFA AWUS036ACH/AC) than the aircrack-ng 88XXau DKMS driver.
# Remove this file if you want the in-kernel driver instead.
blacklist rtw88_8812au
blacklist rtw88_8812au_common
EOF
  fi
  modprobe -r rtw88_8812au 2>/dev/null || true
  modprobe 88XXau 2>/dev/null && LOG "88XXau module loaded." \
    || WARN "88XXau did not load (no adapter plugged in yet, Secure Boot, or build failed above)."
fi

# --------------------------------------------------------------------------- #
# 3. ALFA AWUS036AXM / AWUS036AXML (MediaTek MT7921AU, mt7921u) - in-kernel
#    USB ID: 0e8d:7961
#    No DKMS build needed; just needs kernel >=5.18 and current firmware.
# --------------------------------------------------------------------------- #
if [[ $NEED_MT -eq 1 ]]; then
  LOG "=== ALFA AWUS036AXM/AXML driver (mt7921u, in-kernel) ==="
  KVER_MAJOR="$(echo "$KERNEL" | cut -d. -f1)"
  KVER_MINOR="$(echo "$KERNEL" | cut -d. -f2)"
  if (( KVER_MAJOR < 5 || (KVER_MAJOR == 5 && KVER_MINOR < 18) )); then
    WARN "Kernel $KERNEL is older than 5.18 -- mt7921u may be missing or buggy. Upgrade the kernel for AWUS036AXML support."
  else
    LOG "Kernel $KERNEL >= 5.18: mt7921u should be present in-kernel."
  fi
  apt-get install -y --no-install-recommends linux-firmware 2>/dev/null \
    || WARN "Could not install/update linux-firmware via apt (may already be current)."
  if modprobe mt7921u 2>/dev/null; then
    LOG "mt7921u module loaded."
  else
    WARN "mt7921u did not load. If the adapter is plugged in, check: dmesg | grep -i mt7921  (firmware load failures show up there)."
  fi
fi

LOG ""
LOG "Done. Re-plug any adapter that was already connected before this run so"
LOG "its driver binds, then re-run 'Discover Devices' in the Network page, or:"
LOG "  ip link show | grep wlan"
LOG "  lsusb"
LOG "  dmesg | tail -40"
