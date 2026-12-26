#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s nullglob

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TARGET_KVER=
FIRMWARE_DIR=
FIRMWARE_FROM_SYSTEM=0
SYSTEM_FIRMWARE_DIR=/usr/lib/firmware/brcm
SYSTEM_FIRMWARE_FILES=()

usage() {
	cat <<'EOF'
Usage: sudo ./install.sh [--firmware-dir DIR] [--kernel-release VERSION]

Builds and installs T2 input, trackpad and Touch Bar modules for the installed
non-UEK Oracle Linux kernel and creates a separate experimental initramfs and
GRUB entry. If --firmware-dir is omitted, it uses the Apple Wi-Fi firmware
already installed in /usr/lib/firmware/brcm.
EOF
}

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

while (($# > 0)); do
	case "$1" in
		--kernel-release)
			(($# >= 2)) || { usage >&2; exit 2; }
			TARGET_KVER=$2
			shift 2
			;;
		--firmware-dir)
			(($# >= 2)) || { usage >&2; exit 2; }
			FIRMWARE_DIR=$2
			shift 2
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			usage >&2
			exit 2
			;;
	esac
done

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'run this script as root, for example: sudo ./install.sh'

if [[ -z "$TARGET_KVER" ]]; then
	mapfile -t installed_kernels < <(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core 2>/dev/null | sort -V)
	((${#installed_kernels[@]} > 0)) || die 'no standard Oracle Linux kernel-core package is installed'
	TARGET_KVER=${installed_kernels[$((${#installed_kernels[@]} - 1))]}
fi

[[ "$TARGET_KVER" =~ ^[[:alnum:]._+-]+$ ]] || die "invalid kernel release: $TARGET_KVER"
[[ "$TARGET_KVER" != *uek* ]] || die 'the experimental target must be the separate non-UEK kernel'
[[ "$TARGET_KVER" != "$(uname -r)" ]] || die 'refusing to alter the currently running kernel; choose the separate standard kernel'

VMLINUX="/boot/vmlinuz-$TARGET_KVER"
KDIR="/usr/src/kernels/$TARGET_KVER"
MODULE_DIR="/lib/modules/$TARGET_KVER/updates/kait2en-experimental"
INITRD="/boot/initramfs-$TARGET_KVER-kait2en-experimental.img"
TITLE="Oracle Linux T2 Experimental (modules only) $TARGET_KVER"
MANIFEST_DIR=/var/lib/kait2en-t2-experimental
MANIFEST="$MANIFEST_DIR/manifest"

[[ -r "$VMLINUX" ]] || die "kernel image is missing: $VMLINUX"
command -v grubby >/dev/null 2>&1 || die 'grubby is required'
command -v dracut >/dev/null 2>&1 || die 'dracut is required'
command -v depmod >/dev/null 2>&1 || die 'depmod is required'
command -v modinfo >/dev/null 2>&1 || die 'modinfo is required'
command -v dnf >/dev/null 2>&1 || die 'dnf is required to install matching kernel development files'
command -v mokutil >/dev/null 2>&1 || die 'mokutil is required to check Secure Boot status'
command -v lsinitrd >/dev/null 2>&1 || die 'lsinitrd is required to inspect the experimental initramfs'

if [[ -z "$FIRMWARE_DIR" ]]; then
	FIRMWARE_FROM_SYSTEM=1
	system_bins=("$SYSTEM_FIRMWARE_DIR"/brcmfmac4364b3-pcie.apple,bali*.bin)
	system_clm=("$SYSTEM_FIRMWARE_DIR"/brcmfmac4364b3-pcie.apple,bali*.clm_blob)
	system_txcap=("$SYSTEM_FIRMWARE_DIR"/brcmfmac4364b3-pcie.apple,bali*.txcap_blob)
	system_nvram=("$SYSTEM_FIRMWARE_DIR"/brcmfmac4364b3-pcie.apple,bali*.txt)
	((${#system_bins[@]} > 0)) || die "BCM4364 bali firmware is missing in $SYSTEM_FIRMWARE_DIR. Run the Linux-only Recovery method in README.md, then rerun sudo ./install.sh. No system files were changed."
	((${#system_clm[@]} > 0)) || die "BCM4364 bali CLM data is missing in $SYSTEM_FIRMWARE_DIR. Run the Linux-only Recovery method in README.md, then rerun sudo ./install.sh. No system files were changed."
	((${#system_txcap[@]} > 0)) || die "BCM4364 bali TxCap data is missing in $SYSTEM_FIRMWARE_DIR. Run the Linux-only Recovery method in README.md, then rerun sudo ./install.sh. No system files were changed."
	((${#system_nvram[@]} > 0)) || die "BCM4364 bali NVRAM is missing in $SYSTEM_FIRMWARE_DIR. Run the Linux-only Recovery method in README.md, then rerun sudo ./install.sh. No system files were changed."
	SYSTEM_FIRMWARE_FILES=("${system_bins[@]}" "${system_clm[@]}" "${system_txcap[@]}" "${system_nvram[@]}")
	for firmware in "${SYSTEM_FIRMWARE_FILES[@]}"; do
		[[ -s "$firmware" ]] || die "empty BCM4364 firmware file: $firmware"
	done
else
	[[ -d "$FIRMWARE_DIR" ]] || die "firmware directory not found: $FIRMWARE_DIR. No system files were changed."
	FIRMWARE_DIR="$(cd -- "$FIRMWARE_DIR" && pwd -P)"
	if [[ -f "$FIRMWARE_DIR/SHA256SUMS" ]]; then
		(cd "$FIRMWARE_DIR" && sha256sum -c SHA256SUMS)
	fi
fi

secure_boot_state=$(mokutil --sb-state 2>/dev/null || true)
[[ "$secure_boot_state" == *disabled* ]] || die 'Secure Boot is enabled or its state could not be confirmed; unsigned experimental modules would not load. No system files were changed.'

WORK=$(mktemp -d /var/tmp/kait2en-t2-experimental.XXXXXX)
SYSTEM_CHANGED=0
INSTALL_COMPLETE=0
ENTRY_FILE=
DEFAULT_KERNEL=
cleanup() {
	local status=$?
	if ((SYSTEM_CHANGED == 1 && INSTALL_COMPLETE == 0)); then
		if [[ -n "$ENTRY_FILE" && -f "$ENTRY_FILE" ]] && grep -Fxq "title $TITLE" "$ENTRY_FILE"; then
			rm -f -- "$ENTRY_FILE"
		fi
		rm -rf -- "$MODULE_DIR"
		rm -f -- "$INITRD"
		if ((FIRMWARE_FROM_SYSTEM == 0)); then
			for firmware in "$WORK"/firmware-root/usr/lib/firmware/brcm/*; do
				rm -f -- "/usr/lib/firmware/brcm/${firmware##*/}"
			done
		fi
		if [[ -n "$DEFAULT_KERNEL" ]] && command -v grubby >/dev/null 2>&1; then
			grubby --set-default="$DEFAULT_KERNEL" >/dev/null 2>&1 || true
		fi
		depmod -a "$TARGET_KVER" >/dev/null 2>&1 || true
		rm -rf -- "$MANIFEST_DIR"
		rm -f /usr/local/sbin/kait2en-t2-experimental-rollback
	fi
	rm -rf "$WORK"
	return "$status"
}
trap cleanup EXIT

mkdir -p "$WORK/firmware-root"
if ((FIRMWARE_FROM_SYSTEM == 1)); then
	install -d -m 0755 "$WORK/firmware-root/usr/lib/firmware/brcm"
	for firmware in "${SYSTEM_FIRMWARE_FILES[@]}"; do
		cp -- "$firmware" \
			"$WORK/firmware-root/usr/lib/firmware/brcm/${firmware##*/}"
	done
else
	KAIT2EN_FIRMWARE_REQUEST='brcm/brcmfmac4364b3-pcie.apple,bali-HRPN-u-7.7-X3.bin' \
		"$ROOT_DIR/helpers/install-wifi-firmware.sh" \
		--source "$FIRMWARE_DIR" --root "$WORK/firmware-root"
fi

dnf --disablerepo='*' \
	--enablerepo=ol10_baseos_latest \
	--enablerepo=ol10_appstream \
	install -y "kernel-devel-$TARGET_KVER" "kernel-modules-$TARGET_KVER" gcc make elfutils-libelf-devel
[[ -d "$KDIR" ]] || die "matching kernel development tree is still missing: $KDIR"
modinfo -k "$TARGET_KVER" brcmfmac >/dev/null 2>&1 ||
	die "brcmfmac is missing for $TARGET_KVER; install that kernel's wireless modules package first"

mkdir -p "$WORK/build"
for module in t2bce-input t2touchbar t2_precision_trackpad t2_trackpad_actuator appletbdrm; do
	cp -a "$ROOT_DIR/modules/$module" "$WORK/build/$module"
done

for module in t2bce-input t2touchbar t2_precision_trackpad t2_trackpad_actuator appletbdrm; do
	printf 'Building %s for %s\n' "$module" "$TARGET_KVER"
	make -C "$KDIR" M="$WORK/build/$module" modules
done

[[ ! -e "$MANIFEST" ]] || die "an experimental installation already exists; run sudo /usr/local/sbin/kait2en-t2-experimental-rollback first"
[[ ! -e "$MANIFEST_DIR" ]] || die "experimental state directory already exists: $MANIFEST_DIR"
[[ ! -e "$INITRD" ]] || die "experimental initramfs already exists: $INITRD"
[[ ! -e "$MODULE_DIR" ]] || die "experimental modules already exist: $MODULE_DIR"
if ((FIRMWARE_FROM_SYSTEM == 0)); then
	for firmware in "$WORK"/firmware-root/usr/lib/firmware/brcm/*; do
		[[ ! -e "/usr/lib/firmware/brcm/${firmware##*/}" ]] || die "firmware already exists: /usr/lib/firmware/brcm/${firmware##*/}"
	done
fi

DEFAULT_KERNEL=$(grubby --default-kernel)
[[ -n "$DEFAULT_KERNEL" ]] || die 'could not determine the current default kernel'

SYSTEM_CHANGED=1
install -d -m 0755 "$MODULE_DIR"
install -m 0644 \
	"$WORK/build/t2bce-input/t2bce_dma/t2bce_dma.ko" \
	"$WORK/build/t2bce-input/t2bce_core/t2bce_core.ko" \
	"$WORK/build/t2bce-input/t2bce_vhci/t2bce_vhci.ko" \
	"$WORK/build/t2touchbar/t2hid.ko" \
	"$WORK/build/t2touchbar/t2touchbar_bl.ko" \
	"$WORK/build/t2touchbar/t2touchbar_kbd.ko" \
	"$WORK/build/t2_precision_trackpad/t2_precision_trackpad.ko" \
	"$WORK/build/t2_trackpad_actuator/t2_trackpad_actuator.ko" \
	"$WORK/build/appletbdrm/appletbdrm.ko" \
	"$MODULE_DIR/"

if ((FIRMWARE_FROM_SYSTEM == 0)); then
	install -d -m 0755 /usr/lib/firmware/brcm
	for firmware in "$WORK"/firmware-root/usr/lib/firmware/brcm/*; do
		install -m 0644 "$firmware" "/usr/lib/firmware/brcm/${firmware##*/}"
	done
fi

depmod -a "$TARGET_KVER"
dracut --force \
	--force-drivers 't2bce_dma t2hid t2bce_core t2bce_vhci' \
	"$INITRD" "$TARGET_KVER"
lsinitrd "$INITRD" >"$WORK/initramfs-files.txt"
for required_module in t2bce_dma t2bce_core t2bce_vhci t2hid; do
	grep -q "$required_module" "$WORK/initramfs-files.txt" ||
		die "the new initramfs does not contain $required_module; the existing kernel entries are unchanged"
done

grubby --add-kernel="$VMLINUX" --initrd="$INITRD" --copy-default \
	--title="$TITLE" --args='mem_sleep_default=deep pm_async=off'
ENTRY_FILE=
for entry in /boot/loader/entries/*.conf; do
	if grep -Fxq "title $TITLE" "$entry"; then
		ENTRY_FILE=$entry
		break
	fi
done

[[ -n "$ENTRY_FILE" ]] || die "grubby did not create a verifiable BLS entry; the default kernel was not changed"
if [[ "$(grubby --default-kernel)" != "$DEFAULT_KERNEL" ]]; then
	grubby --set-default="$DEFAULT_KERNEL"
	die 'GRUB default changed unexpectedly; it has been restored to the previous kernel'
fi

install -d -m 0755 "$MANIFEST_DIR"
{
	printf 'TARGET_KVER=%s\n' "$TARGET_KVER"
	printf 'MODULE_DIR=%s\n' "$MODULE_DIR"
	printf 'INITRD=%s\n' "$INITRD"
	printf 'VMLINUX=%s\n' "$VMLINUX"
	printf 'TITLE=%s\n' "$TITLE"
	printf 'ENTRY_FILE=%s\n' "$ENTRY_FILE"
} >"$MANIFEST"
chmod 0600 "$MANIFEST"
install -m 0755 "$ROOT_DIR/rollback.sh" /usr/local/sbin/kait2en-t2-experimental-rollback
INSTALL_COMPLETE=1

printf '\nExperimental T2 modules are installed for %s.\n' "$TARGET_KVER"
printf 'GRUB entry: %s\n' "$TITLE"
printf 'Default kernel remains: %s\n' "$(grubby --default-kernel)"
printf 'If the test boot fails, select the existing UEK entry. To remove the experimental modules later, run:\n'
printf '  sudo /usr/local/sbin/kait2en-t2-experimental-rollback\n'
