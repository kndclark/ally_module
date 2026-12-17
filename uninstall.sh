#!/bin/bash

# ROG Ally module uninstaller for SteamOS
# Removes everything install.sh adds, in either of its modes, and leaves the
# controller to the stock driver.

set -e

# --- Configuration ---
MODULE_NAME="hid-asus"
MODULE_FILE="${MODULE_NAME}.ko"
MODULE_ZST="${MODULE_FILE}.zst"
STUB_NAME="asus-wmi-stub"
STUB_ZST="${STUB_NAME}.ko.zst"
UPDATES_PATH="/lib/modules/$(uname -r)/updates/ally"
TARGET_USER="${SUDO_USER:-$(whoami)}"

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# --- 1. Environment Checks ---

log "Checking environment..."

if [ "$EUID" -ne 0 ]; then
    error "Please run this script with sudo: sudo ./uninstall.sh"
fi

if [ -f /usr/bin/steamos-readonly ]; then
    log "Ensuring filesystem is writeable..."
    steamos-readonly disable
fi

# --- 2. Restoration Logic ---

# Where our full driver is installed it also owns the controller right now.
FULL_DRIVER=false
if [ -e "$UPDATES_PATH/drivers/hid/$MODULE_ZST" ]; then
    FULL_DRIVER=true
fi

# Turn off LEDs while driver is still active
log "Turning off the joystick rings and the Xbox button light..."
for led_path in /sys/class/leds/*:rgb:joystick_rings/brightness \
                /sys/class/leds/ally:white:xbox_logo/brightness; do
    if [ -f "$led_path" ]; then
        echo 0 > "$led_path" 2>/dev/null || warn "Could not turn off LED at $led_path"
    fi
done

# The modules that work beside the stock driver can go right away.
for mod in ally_rgb ally_imu; do
    if [ -d "/sys/module/$mod" ] && ! rmmod "$mod"; then
        warn "$mod is in use; it is gone after the next reboot."
    fi
done

# Remove out-of-tree modules from updates/ally
if [ -d "$UPDATES_PATH" ]; then
    log "Removing out-of-tree modules from $UPDATES_PATH..."
    rm -rf "$UPDATES_PATH"
fi
rm -rf /lib/modules/*/updates/ally 2>/dev/null || true

# Restore stock kernel modules under /lib/modules/$(uname -r)/kernel/ if modified
base_kdir="/lib/modules/$(uname -r)/kernel"
stock_dir="/home/${TARGET_USER}/stock_modules"
stock_files=(
    "drivers/hid/hid-asus.ko.zst"
    "sound/soc/amd/snd-acp-config.ko.zst"
    "sound/soc/amd/acp/snd-soc-acpi-amd-match.ko.zst"
    "sound/soc/sdw_utils/snd-soc-sdw-utils.ko.zst"
    "sound/soc/codecs/snd-soc-tas2783-sdw.ko.zst"
    "sound/soc/codecs/snd-soc-rt721-sdca.ko.zst"
    "sound/soc/amd/acp/snd-acp-sdw-legacy-mach.ko.zst"
    "sound/soc/amd/ps/snd-pci-ps.ko.zst"
)
for rel in "${stock_files[@]}"; do
    dst="${base_kdir}/${rel}"
    bak="${dst}.bak"
    if [ -f "$bak" ]; then
        log "Restoring stock $rel from backup..."
        mv -f "$bak" "$dst"
    elif [ -d "$stock_dir" ]; then
        cand=$(find "$stock_dir" -type f -name "$(basename "$dst")" 2>/dev/null | head -n 1)
        if [ -n "$cand" ] && [ -f "$cand" ]; then
            # After an OS update the extracted package is for an older kernel:
            # its modules would replace good ones and not load.
            if [[ "$(modinfo -F vermagic "$cand" 2>/dev/null)" != "$(uname -r) "* ]]; then
                warn "Ignoring $cand: it was not built for this kernel."
            elif ! cmp -s "$cand" "$dst" 2>/dev/null; then
                log "Restoring pristine stock $rel from package extract..."
                cp -f "$cand" "$dst"
            fi
        fi
    fi
done
rm -f "${base_kdir}/drivers/hid/asus-wmi-stub.ko.zst"

# Remove our TAS2783 firmware symlinks; SteamOS ships real files by this name
fw_dir="/lib/firmware/ti/audio/tas2783"
for fw in 1954-1-0-0x8.bin.zst 1954-1-0-0xB.bin.zst 1954-0-0-0x8.bin.zst 1954-0-0-0xB.bin.zst; do
    if [[ "$(readlink "$fw_dir/$fw")" == 1AC4-* ]]; then
        log "Removing firmware symlink $fw..."
        rm -f "$fw_dir/$fw"
    fi
done

# Remove TAS2783 UCM profiles, unless SteamOS has come to ship them itself
log "Removing TAS2783 UCM profiles..."
for f in sof-soundwire/tas2783.conf codecs/tas2783/init.conf; do
    if ! pacman -Qqo "/usr/share/alsa/ucm2/$f" >/dev/null 2>&1; then
        rm -f "/usr/share/alsa/ucm2/$f"
    fi
done
rmdir /usr/share/alsa/ucm2/codecs/tas2783 2>/dev/null || true

# Remove the RC74XA steamos-manager device file (QAM TDP and GPU controls)
log "Removing steamos-manager RC74XA device file..."
rm -f /usr/share/steamos-manager/devices/zz-ally-module-rc74xa.toml

# Remove the RC74XA InputPlumber profile that earlier versions installed
rm -f /usr/share/inputplumber/devices/zz-ally-module-rc74xa.yaml

# Remove emergency recovery guard service
log "Removing emergency recovery guard service..."
rm -f /etc/systemd/system/emergency.target.wants/ally-emergency-recovery.service \
      /etc/systemd/system/rescue.target.wants/ally-emergency-recovery.service \
      /etc/systemd/system/ally-emergency-recovery.service

# --- 3. Remove Blacklist ---

BLACKLIST_FILE="/etc/modprobe.d/hid-asus-ally-blacklist.conf"
if [ -f "$BLACKLIST_FILE" ]; then
    log "Removing modprobe blacklist for hid_asus_ally..."
    rm -f "$BLACKLIST_FILE"
fi

# A 'blacklist hid_asus' left over from testing blocks the stock ASUS driver
# too, so the machine would come back with no LEDs and no working side buttons
# and nothing to explain why. Match our module only, never hid_asus_ally.
STRAY=$(grep -rlE "^[[:space:]]*blacklist[[:space:]]+hid[-_]asus([[:space:]]|$)" \
    /etc/modprobe.d/ 2>/dev/null || true)
if [ -n "$STRAY" ]; then
    warn "These files blacklist hid_asus, which also blocks the stock driver:"
    printf '%s\n' "$STRAY" | while read -r f; do warn "    $f"; done
    read -p "Remove them? (y/N) " confirm_bl
    if [[ $confirm_bl =~ ^[Yy]$ ]]; then
        printf '%s\n' "$STRAY" | xargs -r rm -f
        log "Removed."
    else
        warn "Left in place - the stock driver will not load until they are gone."
    fi
fi

# --- 4. System Sync ---

log "Updating dependency map..."
depmod -a

# Deliberately no driver swap here: unloading a controller driver while its
# interfaces are bound can hard-reset the machine (see install.sh, step 7).

# Report what actually owns the hardware now: an unbound Ally is
# indistinguishable from broken hardware from userspace.
log "Checking the driver on every ROG Ally interface..."
found=0
for dev in /sys/bus/hid/devices/*; do
    real=$(readlink -f "$dev")
    usbdev=$(dirname "$(dirname "$real")")
    vid=$(cat "$usbdev/idVendor" 2>/dev/null || true)
    pid=$(cat "$usbdev/idProduct" 2>/dev/null || true)
    case "$vid:$pid" in
        0b05:1abe|0b05:1b4c) ;;
        *) continue ;;
    esac
    found=1
    if [ -L "$dev/driver" ]; then
        log "  $(basename "$dev") -> $(basename "$(readlink -f "$dev/driver")")"
    else
        warn "  $(basename "$dev") has NO driver bound"
    fi
done
[ "$found" -eq 1 ] || warn "No ROG Ally HID interfaces found - is the controller connected?"

log "Uninstallation complete!"
if [ "$FULL_DRIVER" = true ]; then
    warn "Our controller driver stays loaded until you reboot; the stock one takes over then."
else
    log "Reboot once so that running services drop the removed files."
fi
warn "Note: If you re-enabled read-only mode manually, remember to lock it if desired: sudo steamos-readonly enable"
