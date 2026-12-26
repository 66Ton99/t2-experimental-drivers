#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_DIR=/usr/local/lib/kait2en-t2-experimental/modules
STATE_DIR=/var/lib/kait2en-t2-experimental
MANAGED_KERNELS=$STATE_DIR/managed-kernels
LOG_FILE=/var/log/kait2en-t2-kernel-hook.log
MODULES=(t2bce-input t2touchbar t2_precision_trackpad t2_trackpad_actuator appletbdrm)
MODULE_DIR=
INITRD=
NORMAL_INITRD=
NORMAL_BACKUP=
STAGED_INITRD=
STAGED_NORMAL_INITRD=
BUILD_DIR=

cleanup() {
	[[ -z "$BUILD_DIR" ]] || rm -rf -- "$BUILD_DIR"
	[[ -z "$STAGED_INITRD" ]] || rm -f -- "$STAGED_INITRD"
	[[ -z "$STAGED_NORMAL_INITRD" ]] || rm -f -- "$STAGED_NORMAL_INITRD"
}
trap cleanup EXIT

log() {
	local message=$*
	install -d -m 0755 "${LOG_FILE%/*}"
	printf '%s %s\n' "$(date --iso-8601=seconds)" "$message" >>"$LOG_FILE"
	logger -t kait2en-t2 "$message" 2>/dev/null || true
}

fail() {
	log "ERROR: $*"
	printf 'Error: %s\n' "$*" >&2
	return 1
}

valid_kver() {
	[[ "$1" =~ ^[[:alnum:]._+-]+$ ]]
}

record_kernel() {
	install -d -m 0755 "$STATE_DIR"
	if ! grep -Fxq -- "$1" "$MANAGED_KERNELS" 2>/dev/null; then
		printf '%s\n' "$1" >>"$MANAGED_KERNELS"
	fi
}

find_experimental_entry() {
	local title=$1 entry
	for entry in /boot/loader/entries/*.conf; do
		[[ -f "$entry" ]] || continue
		if grep -Fxq -- "title $title" "$entry"; then
			printf '%s\n' "$entry"
			return 0
		fi
	done
	return 1
}

add_kernel() {
	local kver=$1 image_hint=${2:-}
	local kdir="/usr/src/kernels/$kver"
	local vmlinuz="/boot/vmlinuz-$kver"
	local title="Oracle Linux T2 Experimental (modules only) $kver"
	local default_kernel entry required_module

	valid_kver "$kver" || fail "invalid kernel release: $kver"
	[[ -d "$kdir" ]] || fail "matching kernel development tree is missing: $kdir; install kernel-devel for this kernel"
	NORMAL_INITRD="/boot/initramfs-$kver.img"
	NORMAL_BACKUP="$NORMAL_INITRD.kait2en-original"
	[[ -s "$NORMAL_INITRD" ]] || fail "the standard initramfs is missing: $NORMAL_INITRD"
	if [[ ! -r "$vmlinuz" && -r "$image_hint" ]]; then
		vmlinuz=$image_hint
	fi
	[[ -r "$vmlinuz" ]] || fail "kernel image is missing for $kver"
	[[ -d "$SOURCE_DIR" ]] || fail "persistent module sources are missing: $SOURCE_DIR"
	for command_name in make depmod dracut lsinitrd grubby modinfo; do
		command -v "$command_name" >/dev/null 2>&1 || fail "$command_name is required"
	done

	BUILD_DIR=$(mktemp -d "/var/tmp/kait2en-t2-$kver.XXXXXX")
	for module in "${MODULES[@]}"; do
		[[ -d "$SOURCE_DIR/$module" ]] || fail "module source is missing: $SOURCE_DIR/$module"
		cp -a "$SOURCE_DIR/$module" "$BUILD_DIR/$module"
	done

	for module in "${MODULES[@]}"; do
		printf 'Building %s for %s\n' "$module" "$kver"
		make -C "$kdir" M="$BUILD_DIR/$module" modules
	done

	MODULE_DIR="/lib/modules/$kver/updates/kait2en-experimental"
	INITRD="/boot/initramfs-$kver-kait2en-experimental.img"
	record_kernel "$kver"
	install -d -m 0755 "$MODULE_DIR"
	install -m 0644 \
		"$BUILD_DIR/t2bce-input/t2bce_dma/t2bce_dma.ko" \
		"$BUILD_DIR/t2bce-input/t2bce_core/t2bce_core.ko" \
		"$BUILD_DIR/t2bce-input/t2bce_vhci/t2bce_vhci.ko" \
		"$BUILD_DIR/t2touchbar/t2hid.ko" \
		"$BUILD_DIR/t2touchbar/t2touchbar_bl.ko" \
		"$BUILD_DIR/t2touchbar/t2touchbar_kbd.ko" \
		"$BUILD_DIR/t2_precision_trackpad/t2_precision_trackpad.ko" \
		"$BUILD_DIR/t2_trackpad_actuator/t2_trackpad_actuator.ko" \
		"$BUILD_DIR/appletbdrm/appletbdrm.ko" \
		"$MODULE_DIR/"
	depmod -a "$kver"

	STAGED_NORMAL_INITRD="/boot/.initramfs-$kver.kait2en-normal.$$.img"
	dracut --force \
		--force-drivers 't2bce_dma t2hid t2bce_core t2bce_vhci' \
		"$STAGED_NORMAL_INITRD" "$kver"
	lsinitrd "$STAGED_NORMAL_INITRD" >"$BUILD_DIR/normal-initramfs-files.txt"
	for required_module in t2bce_dma t2bce_core t2bce_vhci t2hid; do
		grep -q "$required_module" "$BUILD_DIR/normal-initramfs-files.txt" ||
			fail "staged standard initramfs does not contain $required_module for $kver"
	done

	STAGED_INITRD="/boot/.initramfs-$kver-kait2en-experimental.$$.img"
	dracut --force \
		--force-drivers 't2bce_dma t2hid t2bce_core t2bce_vhci' \
		"$STAGED_INITRD" "$kver"
	lsinitrd "$STAGED_INITRD" >"$BUILD_DIR/initramfs-files.txt"
	for required_module in t2bce_dma t2bce_core t2bce_vhci t2hid; do
		grep -q "$required_module" "$BUILD_DIR/initramfs-files.txt" ||
			fail "staged initramfs does not contain $required_module for $kver"
	done
	if [[ ! -e "$NORMAL_BACKUP" ]]; then
		cp -a -- "$NORMAL_INITRD" "$NORMAL_BACKUP"
	fi
	mv -f -- "$STAGED_NORMAL_INITRD" "$NORMAL_INITRD"
	STAGED_NORMAL_INITRD=
	mv -f -- "$STAGED_INITRD" "$INITRD"
	STAGED_INITRD=

	default_kernel=$(grubby --default-kernel)
	[[ -n "$default_kernel" ]] || fail 'could not determine the default kernel'
	entry=$(find_experimental_entry "$title" || true)
	if [[ -n "$entry" ]] && ! grep -Fq -- "${INITRD##*/}" "$entry"; then
		rm -f -- "$entry"
		entry=
	fi
	if [[ -z "$entry" ]]; then
		grubby --add-kernel="$vmlinuz" --initrd="$INITRD" --copy-default \
			--title="$title" --args='mem_sleep_default=deep pm_async=off'
		entry=$(find_experimental_entry "$title" || true)
	fi
	[[ -n "$entry" ]] || fail "grubby did not create a verifiable entry for $kver"
	if [[ "$(grubby --default-kernel)" != "$default_kernel" ]]; then
		grubby --set-default="$default_kernel"
		fail 'GRUB default changed unexpectedly; it has been restored'
	fi

	log "installed T2 modules in normal and experimental initramfs files for $kver"
	printf 'GRUB entry: %s\n' "$title"
}

remove_kernel() {
	local kver=$1 title entry temp_list
	valid_kver "$kver" || fail "invalid kernel release: $kver"
	title="Oracle Linux T2 Experimental (modules only) $kver"
	rm -rf -- "/lib/modules/$kver/updates/kait2en-experimental"
	rm -f -- "/boot/initramfs-$kver-kait2en-experimental.img"
	rm -f -- "/boot/initramfs-$kver.img.kait2en-original"
	while IFS= read -r entry; do
		[[ -f "$entry" ]] || continue
		if grep -Fxq -- "title $title" "$entry"; then
			rm -f -- "$entry"
		fi
	done < <(find /boot/loader/entries -maxdepth 1 -type f -name '*.conf' -print 2>/dev/null)
	depmod -a "$kver" >/dev/null 2>&1 || true
	if [[ -f "$MANAGED_KERNELS" ]]; then
		temp_list=$(mktemp "$STATE_DIR/.managed-kernels.XXXXXX")
		awk -v kver="$kver" '$0 != kver' "$MANAGED_KERNELS" >"$temp_list"
		cat "$temp_list" >"$MANAGED_KERNELS"
		rm -f -- "$temp_list"
	fi
	log "removed T2 modules and experimental boot entry for $kver"
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'run this helper as root'
case "${1:-}" in
	add)
		[[ $# -ge 2 ]] || fail 'usage: manage-kernel.sh add KERNEL_RELEASE [KERNEL_IMAGE]'
		add_kernel "$2" "${3:-}"
		;;
	remove)
		[[ $# -eq 2 ]] || fail 'usage: manage-kernel.sh remove KERNEL_RELEASE'
		remove_kernel "$2"
		;;
	*)
		fail 'usage: manage-kernel.sh {add KERNEL_RELEASE [KERNEL_IMAGE]|remove KERNEL_RELEASE}'
		;;
esac
