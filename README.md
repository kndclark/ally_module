# ROG Ally X Driver (`hid-asus`)

Drivers and configuration for the **ASUS ROG Ally X** (`0b05:1b4c`) and the
**ROG Xbox Ally X20** (board RC74XA, same USB ID) on SteamOS: joystick-ring RGB
control, SteamOS Game Mode integration, suspend/resume stability, and on the X20
the gyro and speakers.

What `sudo ./install.sh` installs depends on the device:

| Device | Controller driver | What this repository adds |
|---|---|---|
| ROG Ally X | `hid-asus` from this repository | RGB control, suspend/resume handling, turbo and response curves |
| X20, default | **Stock SteamOS driver** | RGB effects and Xbox button light (`ally-rgb`), gyro (`ally-imu`), speaker profile, TDP and GPU controls |
| X20, `--full-driver` | `hid-asus` from this repository | All of the above, except that `hid-asus` provides the LED devices |

SteamOS 3.11 runs the X20's controller itself - buttons, M1/M2 remapping, trigger
haptics, power limits - so there this repository only fills the gaps that remain.

> **Status:** on an X20 with SteamOS 3.11 (kernel 7.3.5), the default install gives
> working ring lighting from Steam's menu, TDP and GPU controls, buttons and
> speakers. `ally-imu` delivers motion data to Steam's virtual controller, but gyro
> has not been seen working in Steam yet. Sleep and wake with these modules, and
> the X20 changes to `hid-asus` (`--full-driver`), are untested.

It builds on the upstream ROG Ally work by Denis Benato (NeroReflex) and Luke Jones.
Changes here are developed against, and periodically upstreamed into, that tree.

---

## What this adds

### Joystick-ring RGB

The two joystick rings are exposed as a single multicolor LED device at
`/sys/class/leds/go_s:rgb:joystick_rings`, driven over the Aura `0x5A`/`0x5D`
protocol. It comes from `hid-asus` with the full driver, and from the small
`ally-rgb` module beside the stock driver.

| Attribute | Purpose |
|---|---|
| `effect` / `effect_index` | Animation; readable list of what this device supports |
| `multi_intensity` / `multi_index` | Per-channel colour (`red green blue`) |
| `brightness` / `max_brightness` | Overall brightness, `0`-`100` |
| `speed` / `speed_range` | Animation speed, `0`-`100` |
| `direction` / `direction_index` | `forward` or `reverse` for directional effects |
| `enabled` / `enabled_index` | Output on/off |

Five effects are supported: **`monocolor`, `breathe`, `chroma`, `rainbow`,
`strobe`**. The Xbox Ally boards add `reactive`. The driver advertises them through `effect_index`, so
userspace never has to hardcode the list.

The LED registers as `LED_COLOR_ID_RGB` rather than the generic
`LED_COLOR_ID_MULTI`, so userspace can tell that the rings reproduce arbitrary
colours rather than merely having several channels.

**The rings start dark.** Zone state is pushed to the hardware as soon as the
device registers, so a lit default would light the rings on every cold boot
before the desktop restores the user's own settings. This matches `hid-playstation`,
which likewise leaves intensities at zero until userspace asks for something.

**Two ring devices on the X20.** The stock driver registers its own,
`ally:rgb:joystick_rings`, with colour and brightness but no effects. Both drive
the same LEDs and the last write wins, so use one or the other. Steam's LED panel
only looks for the `go_s:` one.

**Xbox button light** (Xbox Ally boards): `/sys/class/leds/ally:white:xbox_logo`,
with `brightness` `0`-`3`, `effect` (see `available_effects`) and `speed`.

### SteamOS Game Mode integration

Steam's LED panel recognises devices by a fixed list of sysfs names and effect
strings, neither of which is documented. Two consequences shape this driver:

- The LED device is named `go_s:rgb:joystick_rings`. Steam looks for a
  short fixed list of names and this is one of them; under any other name,
  including the stock driver's `ally:`, the RGB menu does not appear at all.
- The solid-colour effect is called `monocolor`. Steam only renders its colour
  picker for effect names it knows, and `monocolor` is on that list while
  `static` is not. `static` is still accepted when writing, for tools that use
  the wider ecosystem's vocabulary.

This vocabulary matches the upstream Lenovo Legion Go / Go S drivers, which is
the convention Valve's client is written against.

### X20 buttons

Stock SteamOS decides what the buttons do, with either driver:

| Button | Action |
|---|---|
| Armoury Crate | Steam's on-screen keyboard |
| Share | Quick Access Menu |
| M1 / M2 | Back buttons, remappable in Steam Input |

A short vibration when Armoury Crate is pressed is SteamOS's, not a fault. Earlier
versions of this repository installed an InputPlumber profile that put the Quick
Access Menu on Armoury Crate; SteamOS 3.11 has its own profile for the board, and
`install.sh` removes ours.

### X20 TDP and GPU controls

- **A steamos-manager device file.** steamos-manager offers the Quick Access
  Menu's TDP and GPU controls only for a device it matches by DMI, and its stock
  files stop at RC73XA. `steamos-manager/zz-ally-module-rc74xa.toml` adapts the
  RC73XA entry and is installed to `/usr/share/steamos-manager/devices/`.
- **asus-armoury power limits.** SteamOS 3.11 has them. On older kernels every
  `ppt_*` attribute fails with `ENODEV`, and `--full-driver` installs the patched
  build from `platform/asus-armoury`.

`install.sh` drops each one once SteamOS covers it: the device file when a stock
file matches the board's DMI, the patched asus-armoury when the stock module
names the board. `sudo ./install.sh --check` reports where both stand.

### Gyro

Some X20 units carry an ICM-42607 motion sensor instead of the BMI323 that the
stock kernel and InputPlumber profile expect, and have no gyro. `ally-imu` drives
that chip and presents it under the name the stock profile looks for. It does
nothing on other boards, and `install.sh` skips it once the stock kernel has a
driver for the chip.

The axis order is worked out from the ACPI tables and the stock profile's mount
matrix, not measured. If tilting moves the view the wrong way, try the other
candidate, which takes effect immediately:

```bash
echo '-y,-x,z' | sudo tee /sys/module/ally_imu/parameters/axes
```

The value is the sensor axes to report as x, y and z, each with an optional minus
sign; the default is `y,x,z`. To keep a setting across reboots (a SteamOS update
may remove this file):

```bash
echo 'options ally_imu axes=-y,-x,z' | sudo tee /etc/modprobe.d/ally-imu.conf
```

### Speakers

The X20's internal speakers (two TAS2783 amplifiers on SoundWire) need an ALSA UCM
profile that SteamOS 3.11 does not ship. `install.sh` adds it, and leaves SteamOS's
copy alone once there is one. For older kernels without the sound drivers, see
"Audio modules" below.

---

## The full driver

`hid-asus` from this repository replaces the stock controller driver. It is the
only mode on the ROG Ally X, and `--full-driver` selects it on the X20, where it
sends the same key codes and uses the same driver name as the stock one so that
SteamOS's own InputPlumber profile keeps working.

### Suspend and resume

- **Non-blocking init.** MCU setup runs from a `delayed_work` queue rather than
  sleeping in the resume path, so the driver never stalls kernel resume while
  waiting for the controller to become ready.
- **State restoration.** LED effect, colour, and brightness are re-applied on
  wake, which the MCU otherwise loses.
- **Button state reset.** Vendor buttons (Armoury Crate, Command Center) are
  force-released during re-initialisation so a key held across suspend cannot
  stick.
- **Gamepad mode restoration.** The MCU drops back to its desktop
  (mouse/keyboard) mode across suspend, even when its USB device survives it,
  which leaves the gamepad interface silent. The recorded mode is re-sent on
  wake, and again after a USB reset, so the sticks and buttons come back as a
  gamepad.

### Input handling

`asus_raw_event()` returns `-1` for Ally vendor reports it has fully handled.
Without this the same physical button is reported twice - once by the HID core
from the report descriptor, once by the driver - which userspace sees as a
double press.

---

## Requirements

- ROG Ally X, or ROG Xbox Ally X20 on SteamOS 3.11 or later. Other Ally models
  are partially supported by the shared code paths but are not tested here.
- A password set for the `deck` user - SteamOS needs one for `sudo`.
- Clone somewhere under `/home/deck/` so the checkout survives SteamOS updates.

## Installing

```bash
cd ally_module
sudo ./install.sh
```

The script unlocks the read-only filesystem, installs build dependencies and
compiles the modules out of tree against your running kernel. Compilation runs as
your own user, so the checkout stays buildable afterwards. Modules go to
`/lib/modules/<version>/updates/ally`; the stock ones are not overwritten.

On the X20 the stock driver stays loaded, and each added module is loaded once
before it is installed, so one that fails is never loaded at boot. Reboot once
afterwards for the gyro, speakers and Quick Access Menu controls. With the full
driver, the script swaps the controller driver on the spot.

Useful flags:

```bash
sudo ./install.sh --check        # report what is in place, change nothing
sudo ./install.sh --full-driver  # X20: replace the stock controller driver too
sudo ./install.sh --audio        # also build the out-of-tree audio modules
sudo ./uninstall.sh              # remove everything the installer added
```

> **After a SteamOS update:** system updates replace the kernel and remove what
> was installed here. Run `git pull` and `sudo ./install.sh` again.

To go from `--full-driver` back to the default on the X20, run `sudo ./install.sh`
and reboot. `uninstall.sh` also needs a reboot: the driver in use stays loaded
until then, because swapping controller drivers on a running system can hard-reset
it.

### Checking it worked

```bash
sudo ./install.sh --check
cat /sys/class/leds/go_s:rgb:joystick_rings/effect_index
```

With the full driver, `--check` should report every ROG Ally interface as `(ours)`.
On an X20 in the default mode it lists the stock modules instead, followed by the
LED device and the gyro. If an interface shows no driver at all, the most common
cause is a leftover `blacklist hid_asus` in `/etc/modprobe.d/` - `--check` looks
for that and says so.

---

## Audio modules

The X20 uses SoundWire audio with dual Texas Instruments TAS2783 smart amplifiers
and a Realtek ALC721 / RT721 codec on AMD ACP 7.0 (Strix Point). Kernels before
SteamOS 3.11's did not set this up, which left internal audio non-functional.

For those kernels, `audio/` holds out-of-tree drivers ported from Matthew
Schwartz's audio branch (`matts/7.2/rog-ally-x20-audio`). The installer skips them
when SteamOS supports the board, on the assumption that its sound drivers then work
too; `--audio` installs them anyway and `--no-audio` never does. They provide:
- SoundWire probe override and machine driver entry for ACP 7.0 on ASUS RC74XA
- TAS2783 smart amplifier driver with UEFI Speaker ID detection and volume persistence across resets
- RT721 SDCA codec driver with PS0 power state synchronization
- SoundWire utility support for DisCo port lists

Special thanks and credit to **Matthew Schwartz** (<matthew.schwartz@linux.dev>) for developing and providing these fixes, as well as upstream contributors Fan Wu, Baojun Xu, Oder Chiou, Shuming Fan, Jack Yu, Antoine Monnet, and Andrey Golovko.

---

## Differences from the kernel-tree version

This out-of-tree build is kept byte-identical to the upstream submission except
for five deliberate accommodations, so changes can move between the two freely:

| Difference | Reason |
|---|---|
| Local `asus-wmi.h` and `zenbook_compat.h` includes | Headers the SteamOS kernel does not ship |
| `kzalloc_obj(*attr, GFP_KERNEL)` | This kernel predates the single-argument form |
| `go_s:rgb:` LED name prefix | Steam's device allowlist; upstream uses `asus:rgb:` |
| `asus_rog_ally` driver name and stock key codes on the Xbox Ally boards | SteamOS's InputPlumber profile expects both |
| `asus-wmi-stub` module | Satisfies WMI symbols without the full platform driver |

The LED name spoof is marked `NOT FOR UPSTREAM` in the source. It exists because
Valve's client matches on a hardcoded list; the correct long-term fix is for that
list to include the Ally.

---

## Credits

Built on the ASUS HID driver work of **Luke Jones**, **Denis Benato (NeroReflex)**,
and **Derek Clark (pastaq)**, audio drivers by **Matthew Schwartz**, and on protocol
findings from the ROG Ally reverse-engineering community.

Hardware protocol notes and captures live in the companion
[rog-ally-reverse-engineering](https://github.com/kndclark/rog-ally-reverse-engineering)
repository.
