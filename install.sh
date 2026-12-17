#!/bin/bash

# ROG Ally module installer for SteamOS
#
# ROG Xbox Ally X20 (RC74XA), on a SteamOS that drives its controller: keeps
# the stock driver and adds what it lacks - LED effects, the gyro driver, the
# speaker profile and the steamos-manager device file.
#
# Every other board, or with --full-driver: replaces the stock controller
# driver with the hid-asus build from this repository.

set -e

# --- Configuration ---
MODULE_NAME="hid-asus"
MODULE_FILE="${MODULE_NAME}.ko"
MODULE_ZST="${MODULE_FILE}.zst"
STUB_NAME="asus-wmi-stub"
STUB_FILE="${STUB_NAME}.ko"
STUB_ZST="${STUB_FILE}.zst"
# INSTALL_PATH will be set after kernel version detection
# Get the actual user if running via sudo
TARGET_USER="${SUDO_USER:-$(whoami)}"

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# --- Arguments ---
FORCE_BACKUP=false
CHECK_ONLY=false
FULL_DRIVER=false
AUDIO_OVERRIDE="" # "yes", "no", or empty for auto-detect
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --force) FORCE_BACKUP=true ;;
        --check) CHECK_ONLY=true ;;
        --full-driver) FULL_DRIVER=true ;;
        --audio) AUDIO_OVERRIDE="yes" ;;
        --no-audio) AUDIO_OVERRIDE="no" ;;
        *) echo "Unknown parameter passed: $1"; exit 1 ;;
    esac
    shift
done

BOARD_NAME=$(cat /sys/devices/virtual/dmi/id/board_name 2>/dev/null || cat /sys/class/dmi/id/board_name 2>/dev/null || echo "")
PRODUCT_NAME=$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || cat /sys/class/dmi/id/product_name 2>/dev/null || echo "")

IS_X20=false
if [[ "$BOARD_NAME" =~ RC74XA ]] || [[ "$PRODUCT_NAME" =~ RC74XA ]]; then
    IS_X20=true
fi

RGB_LED=/sys/class/leds/go_s:rgb:joystick_rings
BLACKLIST_FILE=/etc/modprobe.d/hid-asus-ally-blacklist.conf

# Print "<interface> <driver> <module>" for every ROG Ally HID interface, with
# "-" for what it lacks. Drivers are told apart by the module that owns them,
# not by name: both our hid-asus and the stock modules register "asus" and
# "asus_rog_ally".
list_ally_interfaces() {
    local dev real usbdev vid pid drv owner
    for dev in /sys/bus/hid/devices/*; do
        [ -e "$dev/uevent" ] || continue
        real=$(readlink -f "$dev")
        usbdev=$(dirname "$(dirname "$real")")
        vid=$(cat "$usbdev/idVendor" 2>/dev/null || true)
        pid=$(cat "$usbdev/idProduct" 2>/dev/null || true)
        # 0b05 = ASUSTeK; 1abe = ROG Ally, 1b4c = ROG Ally X
        case "$vid:$pid" in
            0b05:1abe|0b05:1b4c) ;;
            *) continue ;;
        esac
        # Test the symlink, not -e: `readlink -f` on a missing driver link
        # returns the path it was handed, so basename yields the literal
        # string "driver" and an unbound interface reads as a bound one.
        if [ ! -L "$dev/driver" ]; then
            echo "$(basename "$dev") - -"
            continue
        fi
        drv=$(basename "$(readlink -f "$dev/driver")")
        owner=-
        if [ -L "/sys/bus/hid/drivers/$drv/module" ]; then
            owner=$(basename "$(readlink -f "/sys/bus/hid/drivers/$drv/module")")
        fi
        echo "$(basename "$dev") $drv $owner"
    done
}

# Confirm that every ROG Ally HID interface is bound to our hid-asus, not to
# the stock hid-asus-ally. This is the only way to know which driver actually
# owns the hardware: a loaded hid_asus module and a healthy interface binding
# are not the same thing - the stock module can silently reclaim interfaces
# (observed after a SteamOS update reset /etc/modprobe.d, see step 6) while
# ours stays loaded elsewhere. The stock hid_asus cannot be told from ours
# here, but on a stock setup the configuration interface belongs to
# hid_asus_ally, which gives it away.
# Returns 0 if every found interface is on our module, 1 otherwise.
verify_binding() {
    local found=0 bad=0 dev drv owner
    while read -r dev drv owner; do
        found=1
        if [ "$drv" = "-" ]; then
            # The blacklist case: it looks identical to broken hardware from
            # userspace (no LEDs, no RGB menu), so name it explicitly.
            warn "  $dev has NO driver bound"
            bad=1
        elif [ "$owner" = "${MODULE_NAME//-/_}" ]; then
            log "  $dev -> $drv (ours)"
        else
            warn "  $dev is bound to '$drv' (module $owner), not ours"
            bad=1
        fi
    done < <(list_ally_interfaces)
    if [ "$found" -eq 0 ]; then
        warn "No ROG Ally HID interfaces found - is the controller connected?"
        return 1
    fi
    [ "$bad" -eq 0 ]
}

# The stock-driver counterpart: every interface has a driver, and the stock
# hid-asus-ally owns at least one of them. Returns 0 if so, 1 otherwise.
verify_stock_binding() {
    local found=0 unbound=0 stock=0 dev drv owner
    while read -r dev drv owner; do
        found=1
        if [ "$drv" = "-" ]; then
            warn "  $dev has NO driver bound"
            unbound=1
            continue
        fi
        log "  $dev -> $drv (module $owner)"
        if [ "$owner" = "hid_asus_ally" ]; then
            stock=1
        fi
    done < <(list_ally_interfaces)
    if [ "$found" -eq 0 ]; then
        warn "No ROG Ally HID interfaces found - is the controller connected?"
        return 1
    fi
    if [ "$stock" -eq 0 ]; then
        warn "  The stock hid-asus-ally owns no interface."
        return 1
    fi
    [ "$unbound" -eq 0 ]
}

# Report the devices our companion modules add beside the stock driver.
# Returns 0 if both are there, 1 otherwise.
verify_companions() {
    local missing=0
    if [ -e "$RGB_LED" ]; then
        log "  Joystick ring effects: $RGB_LED"
    else
        warn "  Joystick ring effects: $RGB_LED does not exist."
        missing=1
    fi
    if stock_gyro_driver "$(uname -r)"; then
        log "  Gyro: left to the stock kernel, which has a driver for it."
    elif grep -qsx 'bmi323-imu' /sys/bus/iio/devices/iio:device*/name; then
        log "  Gyro: registered."
    else
        warn "  Gyro: no IIO device named bmi323-imu, the name InputPlumber looks for."
        missing=1
    fi
    [ "$missing" -eq 0 ]
}

# A leftover blacklist under /etc/modprobe.d stops module $1 loading at boot,
# which presents exactly like broken hardware. Matches that module only, so
# checking hid_asus does not trip over the 'blacklist hid_asus_ally' that the
# full driver needs.
check_blacklist() {
    local hits
    hits=$(grep -rlE "^[[:space:]]*blacklist[[:space:]]+${1//[-_]/[-_]}([[:space:]]|$)" \
        /etc/modprobe.d/ 2>/dev/null || true)
    [ -n "$hits" ] || return 0
    warn "Module $1 is blacklisted, so it cannot load at boot:"
    printf '%s\n' "$hits" | while read -r f; do
        warn "    $f"
    done
    warn "Remove the file(s) above and reboot."
    return 1
}

# What SteamOS itself covers on RC74XA has grown release by release. The gates
# below detect it, so each workaround goes away once the stock side catches up:
#   A. steamos-manager needs a device file matching the board's DMI before the
#      Quick Access Menu shows TDP and GPU controls.
#   B. Its TDP method needs asus-armoury power limits for the board.
#   C. InputPlumber needs a profile matching the board's DMI before the Armoury
#      Crate button (on-screen keyboard) and Share button (Quick Access Menu)
#      do anything. This repository used to ship one; SteamOS 3.11 has its own.
SM_DEVICES_DIR=/usr/share/steamos-manager/devices
SM_DEVICE_FILE=zz-ally-module-rc74xa.toml
IP_DEVICES_DIR=/usr/share/inputplumber/devices
# Installed by earlier versions of this script; only ever removed now.
IP_DEVICE_FILE=zz-ally-module-rc74xa.yaml

# Gate A. Prints the stock steamos-manager device file with a [[device]]
# entry whose every dmi.* key equals this machine's DMI value; returns 0 if
# one does, 1 if none does, anything else if the check itself failed.
stock_steamos_manager_match() {
    python3 -I - "$SM_DEVICES_DIR" "$SM_DEVICE_FILE" "${DMI_DIR:-/sys/class/dmi/id}" <<'EOF'
import pathlib, sys, tomllib

devices, ours, dmi_dir = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])

def dmi(key):
    try:
        return (dmi_dir / key).read_text().strip()
    except OSError:
        return None

for path in sorted(devices.glob("*.toml")):
    if path.name == ours:
        continue
    try:
        entries = tomllib.loads(path.read_text()).get("device", [])
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError):
        continue
    for entry in entries:
        match = entry.get("dmi", {})
        if match and all(dmi(key) == value for key, value in match.items()):
            print(path.name)
            sys.exit(0)
sys.exit(1)
EOF
}

# Gate B. Prints the RC7x board string in the stock asus-armoury for kernel
# $1 that DMI_MATCH (a substring match) would accept for this board; returns
# 0 if there is one, 1 if not. Its only DMI table is the power limits one.
stock_armoury_match() {
    local mod name
    mod=$(find "/lib/modules/$1/kernel" -name 'asus-armoury.ko*' 2>/dev/null | head -n 1)
    [ -n "$mod" ] || return 1
    while read -r name; do
        if [[ "$BOARD_NAME" == *"$name"* ]]; then
            echo "$name"
            return 0
        fi
    done < <(case "$mod" in
                 *.zst) zstd -dcq "$mod" ;;
                 *.xz) xz -dcq "$mod" ;;
                 *) cat "$mod" ;;
             esac 2>/dev/null | grep -aoE 'RC7[0-9][A-Z0-9]*' | sort -u)
    return 1
}

# Gate C. Prints the stock InputPlumber device file with a dmi_data match
# InputPlumber would accept for this machine: every key a glob matching the
# DMI value, as InputPlumber compares them. Returns 0 if one does, 1 if none
# does, anything else if the check itself failed. A key with no file in the
# DMI directory, such as cpu_vendor, counts as no match.
stock_inputplumber_match() {
    python3 -I - "$IP_DEVICES_DIR" "$IP_DEVICE_FILE" "${DMI_DIR:-/sys/class/dmi/id}" <<'EOF'
import fnmatch, pathlib, sys

try:
    import yaml
except ImportError:
    sys.exit(2)

devices, ours, dmi_dir = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])

def accepts(key, pattern):
    try:
        value = (dmi_dir / key).read_text().strip()
    except OSError:
        return False
    return fnmatch.fnmatchcase(value, str(pattern))

for path in sorted(devices.glob("*.yaml")):
    if path.name == ours:
        continue
    try:
        config = yaml.safe_load(path.read_text())
    except (OSError, UnicodeDecodeError, yaml.YAMLError):
        continue
    if not isinstance(config, dict):
        continue
    for entry in config.get("matches") or []:
        match = entry.get("dmi_data") if isinstance(entry, dict) else None
        if isinstance(match, dict) and match and \
           all(accepts(key, pattern) for key, pattern in match.items()):
            print(path.name)
            sys.exit(0)
sys.exit(1)
EOF
}

# The stock kernel $1 has the driver that runs the controller's configuration
# interface.
stock_controller_driver() {
    find "/lib/modules/$1/kernel" -name 'hid-asus-ally.ko*' 2>/dev/null | grep -q .
}

# Returns 0 if kernel $1 itself drives the gyro's ACPI device. The alias file
# still lists our own module on a re-install; that one does not count.
stock_gyro_driver() {
    awk '$2 ~ /^acpi\*:ICM42607/ && $3 != "ally_imu" { found = 1 } END { exit !found }' \
        "/lib/modules/$1/modules.alias" 2>/dev/null
}

# Our gyro driver reports its axes to suit the mount matrix SteamOS 3.11 ships
# for this board. Returns 1 if the profile $1 now has another one, 0 if it is
# the same or cannot be read.
stock_gyro_matrix_expected() {
    python3 -I - "$IP_DEVICES_DIR/$1" <<'EOF'
import pathlib, sys

try:
    import yaml
    config = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
    for source in config["source_devices"]:
        if source.get("iio", {}).get("name") == "bmi323-imu":
            matrix = source["config"]["imu"]["mount_matrix"]
            expected = {"x": [-1, 0, 0], "y": [0, 0, 1], "z": [0, -1, 0]}
            sys.exit(0 if matrix == expected else 1)
except Exception:
    pass
sys.exit(0)
EOF
}

# Report where the workarounds stand. Informational: never fails --check.
check_stock_support() {
    local kver ours match attr
    [ "$IS_X20" = true ] || return 0
    kver=$(uname -r)

    log "Checking the controller buttons and the Quick Access Menu's TDP and GPU controls..."
    ours="$IP_DEVICES_DIR/$IP_DEVICE_FILE"
    if match=$(stock_inputplumber_match); then
        log "  InputPlumber: stock $match matches this board."
    else
        warn "  InputPlumber: no stock profile found for this board, so the Armoury Crate and Share buttons may do nothing. Update SteamOS."
    fi
    [ ! -e "$ours" ] || warn "  InputPlumber: $ours is a leftover of an older install. Re-run 'sudo ./install.sh' to remove it."
    systemctl is-active --quiet inputplumber || warn "  InputPlumber is not running, so no profile applies."

    ours="$SM_DEVICES_DIR/$SM_DEVICE_FILE"
    if match=$(stock_steamos_manager_match); then
        log "  steamos-manager: stock $match matches this board; our device file is no longer needed."
        [ ! -e "$ours" ] || warn "  ...but $ours is still installed. Re-run 'sudo ./install.sh' to remove it."
    elif [ -e "$ours" ]; then
        log "  steamos-manager: no stock device file matches this board; ours is installed."
    else
        warn "  steamos-manager: no device file matches this board, so the QAM has no TDP or GPU controls. Re-run 'sudo ./install.sh'."
    fi

    ours="/lib/modules/${kver}/updates/ally/drivers/platform/x86/asus-armoury.ko.zst"
    if match=$(stock_armoury_match "$kver"); then
        log "  asus-armoury: stock module has power limits for $match; the patched build is not needed."
        [ ! -e "$ours" ] || warn "  ...but $ours is still installed. Re-run 'sudo ./install.sh' to remove it."
    elif [ -e "$ours" ]; then
        log "  asus-armoury: stock module has no power limits for this board; the patched build is installed."
    else
        warn "  asus-armoury: stock module has no power limits for this board and the patched build is not installed. Re-run 'sudo ./install.sh'."
    fi

    attr=/sys/class/firmware-attributes/asus-armoury/attributes/ppt_pl1_spl/current_value
    if cat "$attr" >/dev/null 2>&1; then
        log "  TDP limit (ppt_pl1_spl) readable: $(cat "$attr") W."
    else
        warn "  TDP limit (ppt_pl1_spl) not readable: the loaded asus-armoury has no limits for this board. Reboot after installing."
    fi

    if [ -e /usr/share/alsa/ucm2/sof-soundwire/tas2783.conf ]; then
        log "  Speaker profile: installed."
    else
        warn "  Speaker profile: missing, so the internal speakers are not offered as an output. Re-run 'sudo ./install.sh'."
    fi
}

# --- 1. Environment Checks ---

log "Checking environment..."

# Check if running on SteamOS (rough check)
if [ ! -f /etc/steamos-release ] && [ ! -f /usr/bin/steamos-readonly ]; then
    warn "This script is designed for SteamOS. Proceed with caution."
fi

# Check for root privileges
if [ "$EUID" -ne 0 ]; then
    error "Please run this script with sudo: sudo ./install.sh"
fi

KVER=$(uname -r)
UPDATES_BASE="/lib/modules/${KVER}/updates/ally"
INSTALL_PATH="${UPDATES_BASE}/drivers/hid"

if [ "$CHECK_ONLY" = true ]; then
    log "Checking the installation (no build, no install)..."
    check_stock_support

    # What is installed decides what to expect, not the flags of this run.
    if [ "$IS_X20" = true ] && [ ! -e "${INSTALL_PATH}/${MODULE_ZST}" ]; then
        log "Checking the stock controller driver and our additions..."
        blacklisted=false
        check_blacklist hid_asus || blacklisted=true
        check_blacklist hid_asus_ally || blacklisted=true
        bound=true
        verify_stock_binding || bound=false
        companions=true
        verify_companions || companions=false
        if [ "$blacklisted" = true ]; then
            error "A stock controller module is blacklisted (see above)."
        elif [ "$bound" = false ]; then
            error "The stock driver does not own the controller. If 'sudo ./install.sh' was just run, reboot; otherwise run it."
        elif [ "$companions" = false ]; then
            error "The controller is on the stock driver, but one of our additions is missing (see above). Re-run 'sudo ./install.sh'."
        fi
        log "The stock driver runs the controller and our additions are loaded."
        exit 0
    fi

    blacklisted=false
    check_blacklist hid_asus || blacklisted=true
    if verify_binding; then
        log "All ROG Ally interfaces are bound to our driver."
        exit 0
    elif [ "$blacklisted" = true ]; then
        error "Our module is blacklisted (see above), so nothing can bind."
    else
        error "One or more interfaces are not on our driver. Re-run the install to fix."
    fi
fi

# Pick the mode before anything on the system changes.
#   stock: the stock driver keeps the controller; we add to it (X20 only)
#   full:  our hid-asus replaces the stock driver
STOCK_SUPPORT=false
if [ "$IS_X20" = true ] && stock_controller_driver "$KVER"; then
    IP_RC=0
    IP_MATCH=$(stock_inputplumber_match) || IP_RC=$?
    case "$IP_RC" in
        0) STOCK_SUPPORT=true ;;
        1) ;;
        *)
            warn "Could not read the stock InputPlumber profiles (exit $IP_RC); assuming this SteamOS supports the board."
            STOCK_SUPPORT=true
            ;;
    esac
fi

MODE=full
if [ "$IS_X20" = true ] && [ "$FULL_DRIVER" = false ]; then
    if [ "$STOCK_SUPPORT" = false ]; then
        error "This SteamOS version does not support the X20's controller buttons. Update SteamOS and re-run. (--full-driver installs our controller driver anyway, but the Armoury Crate and Share buttons need SteamOS's own InputPlumber profile.)"
    fi
    MODE=stock
fi

if [ "$MODE" = stock ]; then
    log "Hardware detected: RC74XA. Keeping the stock controller driver and adding to it."
else
    log "Hardware detected: ${BOARD_NAME:-${PRODUCT_NAME:-unknown}}. Installing the full hid-asus driver."
fi

# Gate B.
INSTALL_ARMOURY=false
if [ "$IS_X20" = true ] && [ -d "platform/asus-armoury" ]; then
    if ARMOURY_MATCH=$(stock_armoury_match "$KVER"); then
        log "Stock asus-armoury has power limits for ${ARMOURY_MATCH}: the patched build is not needed."
    else
        INSTALL_ARMOURY=true
    fi
fi

# The out-of-tree sound modules are for kernels that cannot drive the X20's
# speakers. One that supports the rest of the board can, given the UCM profile.
INSTALL_AUDIO=false
if [ -d "audio" ]; then
    if [ "$AUDIO_OVERRIDE" = "yes" ]; then
        INSTALL_AUDIO=true
        log "Audio driver installation explicitly enabled via --audio."
    elif [ "$AUDIO_OVERRIDE" = "no" ]; then
        log "Audio driver installation disabled via --no-audio."
    elif [ "$IS_X20" = true ] && [ "$STOCK_SUPPORT" = false ]; then
        INSTALL_AUDIO=true
        log "SoundWire audio installation enabled."
    else
        log "Stock audio drivers support this board, skipping the out-of-tree ones."
    fi
fi

INSTALL_IMU=false
if [ "$IS_X20" = true ]; then
    if stock_gyro_driver "$KVER"; then
        log "The stock kernel drives the gyro: our driver is not needed."
    else
        INSTALL_IMU=true
    fi
fi

# Check if user password is set (required for pacman/sudo)
PW_STATUS=$(passwd --status "$TARGET_USER" | awk '{print $2}')
if [ "$PW_STATUS" != "P" ]; then
    log "--------------------------------------------------------"
    warn "User '$TARGET_USER' does not appear to have a password set."
    warn "SteamOS requires a user password for 'sudo' and 'pacman' operations."
    warn "If you haven't set one, run 'passwd' in a new terminal first."
    log "--------------------------------------------------------"
    read -p "Continue anyway? (y/N) " confirm
    if [[ ! $confirm =~ ^[Yy]$ ]]; then
        exit 1
    fi
fi

# --- 2. Unlock Filesystem ---

if [ -f /usr/bin/steamos-readonly ]; then
    log "Ensuring filesystem is writeable..."
    steamos-readonly disable
fi

# --- 3. Initialize Keys ---

KEYRING_DB="/etc/pacman.d/gnupg/pubring.kbx"
# Check if keyring is missing, or if the DB file is empty/near-empty (32 bytes is typical for empty kbx)
if [ ! -d /etc/pacman.d/gnupg ] || [ ! -f "$KEYRING_DB" ] || [ $(stat -c%s "$KEYRING_DB" 2>/dev/null || echo 0) -le 32 ]; then
    log "Initializing/Populating pacman keys (this may take a minute)..."
    # Clear any stale GPG locks that might cause "not writable" errors
    rm -f /etc/pacman.d/gnupg/*.lock 2>/dev/null
    pacman-key --init
    pacman-key --populate archlinux holo
fi

# --- 4. Install Dependencies ---

log "Checking dependencies..."

# Detect correct headers
KERNEL_VER=$(uname -r)
# Extract common SteamOS header patterns (e.g., neptune-618)
HEADER_SUFFIX=$(echo "$KERNEL_VER" | grep -o 'neptune-[0-9]*' || echo "")
if [ -n "$HEADER_SUFFIX" ]; then
    HEADER_PKG="linux-${HEADER_SUFFIX}-headers"
else
    HEADER_PKG="linux-headers"
fi

log "Detected required headers: $HEADER_PKG"

# Install base-devel and headers
pacman -Sy --needed --noconfirm base-devel zstd

# The repo can run ahead of the OS image, so an unversioned install can fetch
# another kernel's headers. Install the exact version, signature-checked.
if [ -d "/lib/modules/${KERNEL_VER}/build" ]; then
    log "Headers for running kernel ${KERNEL_VER} are already installed. Skipping headers package installation."
else
    KERNEL_VER_CLEAN=$(echo "$KERNEL_VER" | sed -E 's/([0-9]+)\.([0-9]+)\.([0-9]+)-([^-]+)-([0-9]+)-.*/\1.\2.\3.\4-\5/')
    HEADER_REPO=$(pacman -Si "$HEADER_PKG" 2>/dev/null | awk '$1 == "Repository" {print $3; exit}')
    EXACT_PKG_URL="https://steamdeck-packages.steamos.cloud/archlinux-mirror/${HEADER_REPO}/os/x86_64/${HEADER_PKG}-${KERNEL_VER_CLEAN}-x86_64.pkg.tar.zst"
    log "Installing headers for ${KERNEL_VER} from ${EXACT_PKG_URL}..."
    pacman -U --noconfirm "$EXACT_PKG_URL" || error "Could not install headers for running kernel ${KERNEL_VER}. No modules were built. Install them by hand, then re-run."
fi


# --- 5. Build and Install ---

log "Detecting kernel headers..."
if [ ! -d "/lib/modules/${KVER}/build" ]; then
    error "No build headers for running kernel ${KVER}. Refusing to build against another kernel's headers."
fi
log "Found build headers for running kernel: ${KVER}"

KDIR="/lib/modules/${KVER}/build"

# Compiling needs no privileges, and building as root leaves root-owned
# objects behind that make the next unprivileged build fail in MODPOST with
# "Module.symvers: Permission denied". Reclaim whatever an earlier root build
# left, then run the compile itself as the user who invoked sudo.
AS_BUILDER=()
if [ "$TARGET_USER" != "root" ]; then
    AS_BUILDER=(runuser -u "$TARGET_USER" --)
    chown -R "$TARGET_USER" . 2>/dev/null || \
        warn "Could not reclaim ownership of build files in $(pwd); the build may fail."
fi

# Small modules that work beside stock drivers: "<build>:<installed path>".
COMPANIONS=()
if [ "$MODE" = stock ]; then
    COMPANIONS+=("rgb/ally-rgb.ko:drivers/hid/ally-rgb.ko.zst")
fi
if [ "$INSTALL_IMU" = true ]; then
    COMPANIONS+=("imu/ally-imu.ko:drivers/iio/ally-imu.ko.zst")
fi

if [ "$MODE" = full ]; then
    log "Building module using headers at ${KDIR}..."
    "${AS_BUILDER[@]}" make clean KDIR="${KDIR}"
    "${AS_BUILDER[@]}" make all KDIR="${KDIR}"

    if [ ! -f "$MODULE_FILE" ]; then
        error "Build failed! $MODULE_FILE not found."
    fi
fi

for entry in "${COMPANIONS[@]}"; do
    src="${entry%%:*}"
    log "Building ${src} using headers at ${KDIR}..."
    "${AS_BUILDER[@]}" make -C "$(dirname "$src")" clean KDIR="${KDIR}"
    "${AS_BUILDER[@]}" make -C "$(dirname "$src")" all KDIR="${KDIR}"
    [ -f "$src" ] || error "Build failed! $src not found."
done

if [ "$INSTALL_AUDIO" = true ]; then
    log "Building audio modules using headers at ${KDIR}..."
    "${AS_BUILDER[@]}" make -C audio clean KDIR="${KDIR}"
    "${AS_BUILDER[@]}" make -C audio all KDIR="${KDIR}"
fi

if [ "$INSTALL_ARMOURY" = true ]; then
    log "Building asus-armoury using headers at ${KDIR}..."
    "${AS_BUILDER[@]}" make -C platform/asus-armoury clean KDIR="${KDIR}"
    "${AS_BUILDER[@]}" make -C platform/asus-armoury all KDIR="${KDIR}"
    [ -f platform/asus-armoury/asus-armoury.ko ] || error "Build failed! asus-armoury.ko not found."
fi

# Pre-flight Symbol & ABI Gate
log "Running pre-flight symbol verification gate..."
PREFLIGHT_TARGETS=()
if [ "$MODE" = full ]; then
    PREFLIGHT_TARGETS+=("$MODULE_FILE")
fi
for entry in "${COMPANIONS[@]}"; do
    PREFLIGHT_TARGETS+=("${entry%%:*}")
done
if [ "$INSTALL_ARMOURY" = true ]; then
    PREFLIGHT_TARGETS+=("platform/asus-armoury/asus-armoury.ko")
fi
if [ "$INSTALL_AUDIO" = true ]; then
    for f in audio/*.ko; do
        [ -f "$f" ] && PREFLIGHT_TARGETS+=("$f")
    done
fi
if [ "${#PREFLIGHT_TARGETS[@]}" -eq 0 ]; then
    log "Nothing was built, nothing to verify."
elif [ -f "scripts/preflight_symbol_check.py" ]; then
    if ! python3 scripts/preflight_symbol_check.py "${PREFLIGHT_TARGETS[@]}" --symvers "${KDIR}/Module.symvers"; then
        error "Pre-flight symbol check failed! Aborting installation to prevent kernel oops/boot-loop."
    fi
else
    warn "scripts/preflight_symbol_check.py not found; skipping pre-flight gate."
fi

log "Compressing modules..."
for entry in "${COMPANIONS[@]}"; do
    "${AS_BUILDER[@]}" zstd -f "${entry%%:*}"
done
if [ "$INSTALL_ARMOURY" = true ]; then
    "${AS_BUILDER[@]}" zstd -f platform/asus-armoury/asus-armoury.ko
fi
if [ "$MODE" = full ]; then
    "${AS_BUILDER[@]}" zstd -f "$MODULE_FILE"
    # The Makefile only builds the stub on kernels whose asus-wmi lacks the
    # hid-asus listener API; on the ones that have it the stub is a duplicate
    # GPL export that modprobe refuses, so its absence here is the normal case.
    if [ -f "$STUB_FILE" ]; then
        "${AS_BUILDER[@]}" zstd -f "$STUB_FILE"
    fi
fi

# Ensure stock kernel modules under /lib/modules/${KVER}/kernel/ are pristine
# and not overwritten by previous versions.
restore_stock_kernel_modules() {
    local target_kdir="/lib/modules/${KVER}/kernel"
    local stock_dir="/home/${TARGET_USER}/stock_modules"
    local files_to_check=(
        "drivers/hid/hid-asus.ko.zst"
        "sound/soc/amd/snd-acp-config.ko.zst"
        "sound/soc/amd/acp/snd-soc-acpi-amd-match.ko.zst"
        "sound/soc/sdw_utils/snd-soc-sdw-utils.ko.zst"
        "sound/soc/codecs/snd-soc-tas2783-sdw.ko.zst"
        "sound/soc/codecs/snd-soc-rt721-sdca.ko.zst"
        "sound/soc/amd/acp/snd-acp-sdw-legacy-mach.ko.zst"
        "sound/soc/amd/ps/snd-pci-ps.ko.zst"
    )
    for rel in "${files_to_check[@]}"; do
        local target="${target_kdir}/${rel}"
        local bak="${target}.bak"
        if [ -f "$bak" ]; then
            log "Restoring stock $rel from backup (.bak)..."
            mv -f "$bak" "$target"
        elif [ -d "$stock_dir" ]; then
            local cand=$(find "$stock_dir" -type f -name "$(basename "$target")" 2>/dev/null | head -n 1)
            if [ -n "$cand" ] && [ -f "$cand" ]; then
                # After an OS update the extracted package is for an older
                # kernel: its modules would replace good ones and not load.
                if [[ "$(modinfo -F vermagic "$cand" 2>/dev/null)" != "$KVER "* ]]; then
                    warn "Ignoring $cand: it was not built for $KVER."
                elif ! cmp -s "$cand" "$target" 2>/dev/null; then
                    log "Restoring pristine stock $rel from extracted official package..."
                    cp -f "$cand" "$target"
                fi
            fi
        fi
    done
}
restore_stock_kernel_modules

# What an X20 needs here shrinks with SteamOS releases and differs between the
# two modes, so drop whatever an earlier install left. Everything in this
# directory came from this script.
if [ "$IS_X20" = true ] && [ -d "$UPDATES_BASE" ]; then
    log "Clearing earlier modules from $UPDATES_BASE..."
    rm -rf "$UPDATES_BASE"
fi

# Install to updates/ally directory (SteamOS search order: updates > extramodules > built-in)
if [ "$MODE" = full ]; then
    mkdir -p "$INSTALL_PATH"
    log "Installing HID module to $INSTALL_PATH..."
    cp -f "$MODULE_ZST" "${INSTALL_PATH}/${MODULE_ZST}"
    if [ -f "$STUB_ZST" ]; then
        cp -f "$STUB_ZST" "${INSTALL_PATH}/${STUB_ZST}"
    elif [ -e "${INSTALL_PATH}/${STUB_ZST}" ]; then
        rm -f "${INSTALL_PATH}/${STUB_ZST}"
    fi
fi
if [ "$INSTALL_ARMOURY" = true ]; then
    ARMOURY_PATH="${UPDATES_BASE}/drivers/platform/x86"
    log "Installing asus-armoury to $ARMOURY_PATH..."
    mkdir -p "$ARMOURY_PATH"
    cp -f platform/asus-armoury/asus-armoury.ko.zst "${ARMOURY_PATH}/asus-armoury.ko.zst"
fi

if [ "$INSTALL_AUDIO" = true ]; then
    log "Installing audio modules to ${UPDATES_BASE}/sound/..."
    audio_mods=(
        "audio/snd-acp-config.ko:sound/soc/amd/snd-acp-config.ko.zst"
        "audio/snd-soc-acpi-amd-match.ko:sound/soc/amd/acp/snd-soc-acpi-amd-match.ko.zst"
        "audio/snd-soc-sdw-utils.ko:sound/soc/sdw_utils/snd-soc-sdw-utils.ko.zst"
        "audio/snd-soc-tas2783-sdw.ko:sound/soc/codecs/snd-soc-tas2783-sdw.ko.zst"
        "audio/snd-soc-rt721-sdca.ko:sound/soc/codecs/snd-soc-rt721-sdca.ko.zst"
        "audio/snd-acp-sdw-legacy-mach.ko:sound/soc/amd/acp/snd-acp-sdw-legacy-mach.ko.zst"
        "audio/snd-pci-ps.ko:sound/soc/amd/ps/snd-pci-ps.ko.zst"
    )
    for entry in "${audio_mods[@]}"; do
        src="${entry%%:*}"
        rel="${entry##*:}"
        dst="${UPDATES_BASE}/${rel}"
        if [ -f "$src" ]; then
            "${AS_BUILDER[@]}" zstd -f "$src"
            zst="${src}.zst"
            mkdir -p "$(dirname "$dst")"
            cp -f "$zst" "$dst"
        fi
    done

    fw_dir="/lib/firmware/ti/audio/tas2783"
    if [ -d "$fw_dir" ]; then
        log "Setting up TAS2783 firmware symlinks for ASUS RC74XA (1043:1954)..."
        # SteamOS now ships this board's own tuning: never replace it.
        for fw in 1-0-0x8 1-0-0xB 0-0-0x8 0-0-0xB; do
            if [ ! -e "$fw_dir/1954-$fw.bin.zst" ]; then
                ln -sf "1AC4-$fw.bin.zst" "$fw_dir/1954-$fw.bin.zst"
            fi
        done
    fi

fi

# UCM profile for the X20's TAS2783 speaker amplifiers. Stock alsa-ucm-conf has
# none, and without it the speakers are not offered as an output.
ucm_base="/usr/share/alsa/ucm2"
if { [ "$IS_X20" = true ] || [ "$INSTALL_AUDIO" = true ]; } && [ -d "$ucm_base" ]; then
    log "Installing TAS2783 UCM profile to $ucm_base..."
    for f in sof-soundwire/tas2783.conf codecs/tas2783/init.conf; do
        # Once SteamOS ships the file itself, its copy is the one to keep.
        if pacman -Qqo "$ucm_base/$f" >/dev/null 2>&1; then
            log "  SteamOS ships $f: keeping its copy."
            continue
        fi
        mkdir -p "$ucm_base/$(dirname "$f")"
        cp -f "ucm2/$f" "$ucm_base/$f"
        chmod 644 "$ucm_base/$f"
    done
fi

# Gate A: steamos-manager device file for the QAM's TDP and GPU controls.
if [ "$IS_X20" = true ] && [ -d "$SM_DEVICES_DIR" ] && \
   [ -f "steamos-manager/$SM_DEVICE_FILE" ]; then
    SM_RC=0
    SM_MATCH=$(stock_steamos_manager_match) || SM_RC=$?
    if [ "$SM_RC" -eq 0 ]; then
        log "Stock steamos-manager file $SM_MATCH matches this board: our device file is no longer needed."
        if [ -e "$SM_DEVICES_DIR/$SM_DEVICE_FILE" ]; then
            log "Removing $SM_DEVICES_DIR/$SM_DEVICE_FILE..."
            rm -f "$SM_DEVICES_DIR/$SM_DEVICE_FILE"
        fi
    else
        [ "$SM_RC" -eq 1 ] || warn "Could not read the stock steamos-manager device files (exit $SM_RC); installing ours anyway."
        log "Installing steamos-manager device file for the QAM's TDP and GPU controls..."
        cp -f "steamos-manager/$SM_DEVICE_FILE" "$SM_DEVICES_DIR/$SM_DEVICE_FILE"
        chmod 644 "$SM_DEVICES_DIR/$SM_DEVICE_FILE"
    fi
fi

# Two profiles for one board would compete; SteamOS's own is the one to keep.
if [ -e "$IP_DEVICES_DIR/$IP_DEVICE_FILE" ]; then
    log "Removing our old InputPlumber profile $IP_DEVICES_DIR/$IP_DEVICE_FILE..."
    rm -f "$IP_DEVICES_DIR/$IP_DEVICE_FILE"
fi

# Emergency Boot Guard Installation
install_emergency_guard() {
    local svc_file="/etc/systemd/system/ally-emergency-recovery.service"
    local emergency_wants="/etc/systemd/system/emergency.target.wants"
    local rescue_wants="/etc/systemd/system/rescue.target.wants"

    log "Installing emergency boot guard service..."
    if [ -f "systemd/ally-emergency-recovery.service" ]; then
        cp -f "systemd/ally-emergency-recovery.service" "$svc_file"
    else
        cat <<'EOF' > "$svc_file"
[Unit]
Description=ROG Ally X Out-Of-Tree Module Emergency Recovery Guard
DefaultDependencies=no
Conflicts=shutdown.target
Before=emergency.target rescue.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'rm -rf /lib/modules/*/updates/ally; find /lib/firmware/ti/audio/tas2783/ -name "1954-[01]-0-0x[8B].bin.zst" -lname "1AC4-*" -delete; depmod -a'
RemainAfterExit=no

[Install]
WantedBy=emergency.target rescue.target
EOF
    fi
    mkdir -p "$emergency_wants" "$rescue_wants"
    ln -sf "$svc_file" "${emergency_wants}/ally-emergency-recovery.service"
    ln -sf "$svc_file" "${rescue_wants}/ally-emergency-recovery.service"
}
install_emergency_guard

log "Updating dependency map..."
depmod -a

# Load a companion module straight from the build directory, before it is
# installed. If it crashes the machine, that costs one reboot; had it been
# installed first, every following boot would load it and crash again.
# Returns 0 if it loaded (or an older build of it is busy), 1 if it did not.
trial_load() {
    local ko="$1" name dep
    name=$(modinfo -F name "$ko")
    if [ -d "/sys/module/$name" ] && ! rmmod "$name"; then
        warn "  An older $name is in use: the new build takes over at the next boot, untested."
        return 0
    fi
    for dep in $(modinfo -F depends "$ko" | tr ',' ' '); do
        modprobe "$dep" || return 1
    done
    sync
    insmod "$ko"
}

FAILED_COMPANIONS=()
for entry in "${COMPANIONS[@]}"; do
    src="${entry%%:*}"
    dst="${UPDATES_BASE}/${entry##*:}"
    log "Trying out ${src}..."
    if trial_load "$src"; then
        mkdir -p "$(dirname "$dst")"
        cp -f "${src}.zst" "$dst"
        log "  Installed to $dst"
    else
        warn "  ${src} did not load, so it was not installed. 'sudo dmesg | tail' may say why."
        FAILED_COMPANIONS+=("$src")
    fi
done
if [ "${#COMPANIONS[@]}" -gt 0 ]; then
    depmod -a
fi

if [ "$INSTALL_IMU" = true ] && [ -n "${IP_MATCH:-}" ] && ! stock_gyro_matrix_expected "$IP_MATCH"; then
    warn "SteamOS changed the gyro mount matrix in $IP_MATCH. If tilt goes the wrong way, see 'Gyro' in README.md."
fi

if [ "$MODE" = stock ]; then
    # The full driver's blacklist would leave the controller without a driver.
    if [ "$(cat "$BLACKLIST_FILE" 2>/dev/null)" = "blacklist hid_asus_ally" ]; then
        log "Removing the full driver's blacklist, $BLACKLIST_FILE..."
        rm -f "$BLACKLIST_FILE"
    fi
    blacklisted=false
    check_blacklist hid_asus || blacklisted=true
    check_blacklist hid_asus_ally || blacklisted=true

    log "Verifying the controller and our additions..."
    sleep 1
    reboot_needed=false
    # Swapping controller drivers on a running system can hard-reset it, so
    # after a full-driver install the hand-back waits for a reboot.
    verify_stock_binding || reboot_needed=true
    companions=true
    verify_companions || companions=false

    if [ "$blacklisted" = true ]; then
        error "A stock controller module is blacklisted (see above). Remove the file(s) before you reboot."
    elif [ "${#FAILED_COMPANIONS[@]}" -gt 0 ]; then
        error "Installed, except for: ${FAILED_COMPANIONS[*]}"
    elif [ "$reboot_needed" = true ]; then
        warn "Reboot to hand the controller back to the stock driver, then run 'sudo ./install.sh --check'."
    elif [ "$companions" = false ]; then
        error "The modules loaded, but a device is missing (see above)."
    else
        log "Installation complete!"
        log "Reboot once: steamos-manager, InputPlumber and the sound services read"
        log "the new files and devices when they start."
    fi
    log "SteamOS updates replace the system image, and these additions with it."
    log "Re-run 'sudo ./install.sh' after every update. 'sudo ./install.sh --check'"
    log "shows what is in place without changing anything."
    exit 0
fi

# --- 6. Blacklist Stock Module ---

# SteamOS's atomic update process resets untracked /etc files (confirmed via
# journalctl: rauc-override.sh / holo-post-update-shutdown both log "Before
# /etc changes gets removed, a backup is created in
# /var/lib/steamos-atomupd/etc_backup" during an OS update). This file does
# not survive that, silently, so every write here is verified by reading it
# back rather than trusted.
log "Writing modprobe blacklist for stock hid_asus_ally..."
mkdir -p /etc/modprobe.d
echo 'blacklist hid_asus_ally' > "$BLACKLIST_FILE"
if [ "$(cat "$BLACKLIST_FILE" 2>/dev/null)" != "blacklist hid_asus_ally" ]; then
    error "Failed to write $BLACKLIST_FILE - it does not contain the expected line."
fi
log "Blacklist written and verified at $BLACKLIST_FILE"

# --- 7. Reload Module ---

log "Reloading module..."

# Tearing down a stock driver while its interfaces are still bound hard-resets
# this machine: no oops, nothing in pstore, the box power-cycles mid-command.
# Reproduced twice on 7.2 and isolated with tests/crash_isolate.sh, which also
# showed the safe order - unbinding each interface first runs the same remove()
# paths without incident, and the module teardown then completes normally.
#
# Two details make this worse than it looks. `modprobe -r hid_asus_ally` also
# removes hid_asus, because ally depends on it and modprobe cleans up
# dependencies that fall to zero users, so one command tore down both modules
# with their devices bound. And a driver removal releases its devices, which
# the remaining drivers immediately re-match - so the unbind has to be repeated
# between the two teardowns, not done once up front.
#
# This never fired before the 7.2 update only because our module was installed
# over the stock hid_asus, and the stock hid_asus_ally cannot load without it
# ("Unknown symbol validate_mcu_fw_version"). The OS update restored the stock
# module and wiped the blacklist, hid_asus_ally loaded for the first time, and
# the modprobe -r below finally had something real to unload.
unbind_ally_interfaces() {
    local d dev drv n=0
    for d in /sys/bus/hid/devices/0003:0B05:1ABE.* /sys/bus/hid/devices/0003:0B05:1B4C.*; do
        [ -e "$d/uevent" ] || continue
        [ -L "$d/driver" ] || continue
        dev=$(basename "$d")
        drv=$(basename "$(readlink -f "$d/driver")")
        if echo "$dev" > "/sys/bus/hid/drivers/$drv/unbind" 2>/dev/null; then
            n=$((n + 1))
        else
            warn "  Could not unbind $dev from $drv"
        fi
    done
    [ "$n" -gt 0 ] && log "  Unbound $n Ally interface(s)"
    return 0
}

# Our module and the in-kernel one are both called hid_asus, so no modprobe
# blacklist can tell them apart - and udev reloads the stock one from its
# modalias within seconds of the rmmod, re-binding interfaces before ours can
# be inserted. Pausing udev's event queue holds the window open. The trap
# matters: leaving the queue stopped after an error would break hotplug
# system-wide until the next boot.
UDEV_PAUSED=false
resume_udev() {
    [ "$UDEV_PAUSED" = true ] || return 0
    UDEV_PAUSED=false
    udevadm control --start-exec-queue 2>/dev/null \
        || warn "Failed to resume udev. Run: sudo udevadm control --start-exec-queue"
}
if command -v udevadm >/dev/null 2>&1; then
    if udevadm control --stop-exec-queue 2>/dev/null; then
        UDEV_PAUSED=true
        trap resume_udev EXIT
    else
        warn "Could not pause udev; the stock module may reload mid-swap."
    fi
fi

unbind_ally_interfaces
if lsmod | grep -q "^hid_asus_ally"; then
    # rmmod, not `modprobe -r`: no dependency cascade, so the two teardowns
    # stay separable and hid_asus is not removed out from under us here.
    rmmod hid_asus_ally || warn "  Could not unload hid_asus_ally."
fi

unbind_ally_interfaces
if lsmod | grep -q "^hid_asus\b"; then
    rmmod hid_asus || warn "  Could not unload the stock hid_asus."
fi

unbind_ally_interfaces
modprobe "${MODULE_NAME//-/_}"

resume_udev
trap - EXIT

log "Verifying installation..."
if lsmod | grep -q "${MODULE_NAME//-/_}"; then
    log "Module '$MODULE_NAME' loaded successfully."
else
    error "Module failed to load. Check 'dmesg' for details."
fi

log "Verifying driver binding on every ROG Ally interface..."
# A loaded module is not the same as owning the hardware: the stock driver
# can grab individual interfaces (e.g. the config/gamepad ones) while ours
# stays loaded elsewhere, and that only shows up by checking per-interface.
sleep 1
if ! verify_binding; then
    # A blacklist of our own module explains an otherwise baffling result:
    # the build and install both succeed, then nothing binds and the device
    # looks dead. Say which of the two it is rather than making it a guess.
    if ! check_blacklist hid_asus; then
        error "Our module is blacklisted (see above). Remove the file(s) and reboot."
    fi
    error "One or more interfaces are not on our driver. Re-run this script; if it persists, reboot and re-run."
fi

# --- 8. Final Status ---

log "Installation complete!"
log "Checking dmesg for Ally X registration..."
dmesg | grep -i "asus" | tail -n 5 || true

if [ "$INSTALL_AUDIO" = true ]; then
    log "Audio modules installed for AMD ACP 7.0 / SoundWire."
    if [ -d "/sys/bus/soundwire/devices" ] && [ "$(ls -1 /sys/bus/soundwire/devices/ 2>/dev/null | wc -l)" -gt 0 ]; then
        log "SoundWire devices enumerated: $(ls -1 /sys/bus/soundwire/devices/ | tr '\n' ' ')"
        if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
            log "Refreshing PipeWire audio services for user '$TARGET_USER'..."
            runuser -u "$TARGET_USER" -- systemctl --user restart pipewire wireplumber 2>/dev/null || true
        fi
    else
        warn "SoundWire audio requires a system reboot to initialize ACP 7.0 hardware: 'sudo reboot'"
    fi
fi

if [ "$IS_X20" = true ]; then
    log "Reboot once: this script does not reload asus-armoury or restart"
    log "steamos-manager or InputPlumber."
fi
if [ "${#FAILED_COMPANIONS[@]}" -gt 0 ]; then
    warn "Not installed, because it did not load: ${FAILED_COMPANIONS[*]}"
fi

RERUN="sudo ./install.sh"
if [ "$IS_X20" = true ]; then
    RERUN="sudo ./install.sh --full-driver"
fi
log "Note: SteamOS updates wipe /etc/modprobe.d, which un-blocks the stock"
log "driver and lets it silently reclaim interfaces on the next probe. Always"
log "re-run '$RERUN' after an OS update. Run"
log "'sudo ./install.sh --check' any time to confirm binding without rebuilding."
