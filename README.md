# T2 MacBook Pro experimental modules

This bundle prepares a **separate experimental GRUB entry** for the installed
non-UEK Oracle Linux kernel. The entry uses that kernel's existing image with
its own initramfs and out-of-tree modules. It leaves the existing default boot
entry unchanged and does not replace or patch a kernel image.

The modules provide the T2 virtual USB input path for the built-in keyboard and
trackpad, T2 Touch Bar HID/backlight support, Force Touch trackpad support, and
the Touch Bar DRM display. The initramfs for the experimental entry loads the
T2 BCE input modules before the encrypted root prompt so the built-in keyboard
can type the disk password.

`brcmfmac` is already present in this system. Wi-Fi currently fails because
the Apple BCM4364 firmware for this Mac is missing. The firmware is not
included in this bundle.

## Get Wi-Fi firmware on Linux

T2 Linux provides a Linux-only method that downloads a macOS Recovery image
from Apple and extracts the firmware; macOS does not need to be installed or
booted. It supports the BCM4364 B3 family used by this Mac and maps the `bali`
board files to Linux filenames. It needs an Internet connection; use Ethernet
or USB tethering if the built-in Wi-Fi is down. This Oracle Linux 10 image
does not ship the HFS+ kernel module, and its configured repositories do not
provide `dmg2img`. The helper below builds `dmg2img` and the read-only
userspace `hfsfuse` driver, then runs the T2 Recovery extraction path. It
loads the existing FUSE kernel module; it does not patch or replace the
kernel and it does not access APFS.

```bash
sudo ./helpers/get-wifi-firmware-ol10.sh
```

When prompted, choose Monterey, Ventura, or Sonoma. The helper installs the
extracted files under `/lib/firmware/brcm`. The installer accepts the `bali`
fallback filenames that the T2 Linux tool produces. See the [T2 Linux Wi-Fi
guide](https://wiki.t2linux.org/guides/wifi-bluetooth/).

`hci_bcm4377` is a separate T2 Bluetooth module. Oracle Linux does not ship it
in the installed kernel, so its absence does not stop BCM4364 Wi-Fi. The
helper skips that optional module reload when it is unavailable.

## Install

From the bundle directory on Oracle Linux, run:

```bash
sudo ./install.sh
```

If you already have the raw files from another source, pass their folder
explicitly with `--firmware-dir DIR`.

The installer selects the newest installed `kernel-core` kernel, which is the
non-UEK kernel on this system. It installs matching development files if they
are missing, builds only out-of-tree modules, creates a separate initramfs,
and adds a GRUB entry named
`Oracle Linux T2 Experimental (modules only) ...`. It does not make that entry
the default. The experimental entry alone gets `mem_sleep_default=deep
pm_async=off`, which the T2 BCE module documentation recommends. Do not select
the experimental entry until the install command finishes successfully.

At reboot, choose the experimental entry to test. If it fails, choose the
existing known-good entry (the currently running kernel here is UEK). To remove
the experimental modules and their recorded BLS entries after booting a working
system, run:

```bash
sudo /usr/local/sbin/kait2en-t2-experimental-rollback
```

Rollback also restores the saved original normal initramfs for each managed
kernel, disables the optional J152F trackpad service, and returns interface 00
to `apple` when that HID device is present.

## Install for all kernels and future updates

After the first experimental installation succeeds, run:

```bash
sudo ./enable-all-kernels.sh
```

This builds the T2 modules for every installed kernel with matching development
files. It adds them to both the regular initramfs and a separate experimental
initramfs, then creates a T2 experimental GRUB entry for each kernel. This lets
the regular entry load the BCE keyboard before the encrypted disk prompt while
keeping the separate experimental entry available as a backup. The original
regular initramfs is saved for rollback. The script keeps the current GRUB
default unchanged. It also installs a `kernel-install` hook, so Oracle Linux
rebuilds both initramfs files and adds an experimental entry when a new kernel
is installed. Keep both `kernel-devel` and `kernel-uek-devel` installed so the
matching build tree is available for future standard and UEK updates. Hook
activity and any skipped build are logged to
`/var/log/kait2en-t2-kernel-hook.log`.

## Test the J152F trackpad handoff

The 2019 16-inch model exposes the internal trackpad as HID product `05ac:0340`
on interface 00. In the current UEK boot, the stock `apple` driver claims that
interface, while `t2_precision_trackpad` stays unbound. The helper below
temporarily hands that interface to the T2 module for 15 seconds, then restores
the stock binding automatically. It checks that keyboard interface 01 remains
on `apple` throughout.

The module narrows J152F matching to its exact vendor application collection
`0xff00/0x0b`, because the keyboard and other HID functions share this VID/PID.
It also registers a standalone Linux input device for that vendor report,
which the generic HID input layer does not expose. The test helper is scoped
to the ordinary UEK and refuses the Oracle Linux T2 Experimental backup entry:

```bash
sudo ./helpers/rebuild-test-j152f-trackpad.sh
```

It uses the bundled, already-built module for UEK
`6.12.0-209.119.7.4.el10uek.x86_64`; starting the test does not compile
anything. It loads the module only for the current ordinary UEK session and
temporarily hands interface 00 to it for up to 15 seconds. It does not install
modules, rebuild initramfs files, change GRUB, or touch the experimental
backup. Move and click the trackpad after the script says it is capturing
events. If libinput reports that it cannot open the event device, the test
stops immediately. The helper loads `usbmon` if needed and saves a readable USB
monitor trace for the trackpad's interrupt endpoint and control endpoint,
alongside the readable libinput capture, under `/tmp`. Its summary includes the
number of raw USB records and sample endpoint addresses so an empty capture can
be distinguished from a filter mismatch. If no movement or click was made
during the capture window, the absence of events is inconclusive. The trackpad
is returned to `apple` and the temporary module is unloaded at the end of the
test. The helper also briefly enables two `t2bce_vhci` dynamic-debug callsites
and reports event-command counts and VHCI endpoint-state counts. It reads the
matching `hidraw` node and reports only HID report IDs and sizes; no report
contents are saved. It removes raw VHCI event parameters before making the
summary readable, and disables only the tracepoints it enabled.
Interface 01 remains on `apple`.

Version 0.10 keeps the J152F `HID_QUIRK_ALWAYS_POLL` test and skips its
optional multitouch-enable `SET_REPORT`, which the UEK transport rejected with
EP0 `STALL`. The test checks whether the firmware emits reports when the
rejected command is omitted.

The helper also loads a temporary kprobe module for the current UEK. It records
whether `t2bce_vhci` receives the J152F endpoint `0x81` URB, queues the
firmware IN request, and completes the transfer. The probe unloads automatically
after the test and does not replace or install the VHCI module.

This interface-00 path did not produce live pointer input on the tested UEK.
The working pointer path uses interface 02 and endpoint `0x83`, described next.

## Check the unbound J152F interface 02

The USB device also exposes interface 02 as a HID boot-mouse interface on
endpoint `0x83`. It currently has no USB driver, while the HID child devices on
interfaces 00 and 01 are claimed by `apple`. Linux 6.12 lists the J152F among
devices whose mouse interface the HID layer ignores, so binding interface 02 to
`usbhid` returns `ENODEV` before a HID child is created. The helper below uses a
temporary USB driver module for interface 02 and reads endpoint `0x83` directly;
it does not alter the kernel or the working interface 00/01 drivers.

```bash
sudo ./helpers/test-j152f-interface2.sh
```

The module is prebuilt for UEK `6.12.0-209.119.7.4.el10uek.x86_64`; the helper
checks its version and kernel ABI before loading it. Move and click during the
full 15-second capture. It creates a pointer input device from endpoint `0x83`
reports, while logging only report IDs and lengths. It does not save report
payloads. Both the terminal output and libinput capture are readable in `/tmp`;
the paths are printed when the test starts. At exit the module unloads,
interface 02 returns to unbound, and the helper verifies interface 00 and
keyboard interface 01 retained their original drivers.

The successful UEK run produced 664 pointer-motion events and 16 button events
in the capture window. Install the module for every installed kernel and future
kernel updates:

```bash
sudo ./helpers/install-j152f-endpoint83.sh
```

This builds the module for installed kernel trees and installs a
`kernel-install` hook for future kernels. A systemd unit loads it on normal
boots; the `Oracle Linux T2 Experimental` entry is excluded by its
`mem_sleep_default=deep` command line. The installer does not rebuild initramfs
files or change GRUB entries or the default kernel. The input driver provides
pointer movement and physical clicks; multitouch gestures are not implemented.
Remove it with:

```bash
sudo ./helpers/install-j152f-endpoint83.sh --remove
```

Versions 0.09 and 0.10 tested forcing HID polling on interface 00. The USB
monitor showed keyboard endpoint `0x82` polling but no trackpad endpoint `0x81`
polling, so that path did not deliver pointer input. The direct interface-02
module above is the verified pointer path.

Version 0.08 treats the J152F's `-EPIPE` or `-EIO` response to the optional
multitouch-enable request as a rejected feature request and continues opening
the input device. This follows the behavior of the original T2 HID driver,
which also continues after an invalid-report response. Other errors and other
trackpad models still fail normally.

The v0.06 test on UEK `6.12.0-209.119.7.4.el10uek.x86_64` returned `-EPIPE`
for the multitouch-enable control request. Version 0.07 incorrectly treated
that optional-request rejection as fatal, so its `Broken pipe` result did not
test pointer movement. Version 0.08 allows the input device to open, but the
latest trace still showed no pointer events and no interrupt polling on
endpoint `0x81`; Version 0.09 tests forced polling.

## Compatibility choices

- The T2 BCE, Touch Bar HID and trackpad sources come from
  [KaiT2en-Fedora](https://github.com/66Ton99/KaiT2en-Fedora/tree/codex/bcm4364-rom-ble-fix),
  commit `d7d82f27b34e9a019c9db26d22473d492c909d6b`.
  The branch head commit is titled “Bluetooth: preserve Broadcom ROM legacy
  BLE advertisements”; this bundle uses its T2 module sources.
- The Touch Bar DRM module comes from
  [sunplex07/appletbdrm](https://github.com/sunplex07/appletbdrm), commit
  `10ce156d5016954b87f66ab1a18331f72bdc6c08`. The KAIT2EN `t2bdrm` source
  does not build against this machine's 6.12 kernel API.
- The module sources account for Oracle Linux 10's backports of the timer and
  HID battery APIs. `t2bce_core` loads `t2hid` before the virtual USB host
  module. These are module-source compatibility adjustments. No kernel source
  or kernel image is changed.
- The bundle does not install the optional KAIT2EN AVE video encoder or audio
  driver; those components are unrelated to keyboard, Touch Bar, trackpad and
  Wi-Fi.

Touch Bar display/backlight and keyboard mode are covered. Touch gestures on
the Touch Bar need additional in-kernel HID support and are not enabled here.

## Verification status

All bundled module sources compile against the standard Oracle Linux 10.3
kernel `6.12.0-264.29.1.el10_3.x86_64` and UEK
`6.12.0-209.119.7.4.el10uek.x86_64`; the shell scripts pass `bash -n`.
Runtime module loading and boot behavior were confirmed for the standard
experimental entry. The UEK endpoint-83 module was live-tested and generated
pointer and button events. Its persistent install and future-kernel hook have
not yet been run on the machine, so their boot behavior still needs a test.
The Apple Wi-Fi blobs are not included; the Linux Recovery method above
obtains them from Apple before the installer runs.
