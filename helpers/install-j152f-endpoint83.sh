#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Install or remove the standalone J152F endpoint 0x83 pointer module.

set -Eeuo pipefail
shopt -s nullglob

root_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
module_name=t2_j152f_endpoint83
source_dir="$root_dir/modules/$module_name"
persistent_dir=/usr/local/lib/kait2en-j152f-endpoint83
modprobe_config=/etc/modprobe.d/kait2en-j152f-endpoint83.conf
kernel_hook=/etc/kernel/install.d/85-kait2en-j152f-endpoint83.install
service_name=kait2en-j152f-endpoint83.service
service_file=/etc/systemd/system/$service_name
stage_dir=

die() { echo "Error: $*" >&2; exit 1; }
driver_name() {
	local path=$1
	[ -L "$path/driver" ] || return 1
	basename "$(readlink "$path/driver")"
}
hid_children_for() {
	local target=$1 path parent
	for path in /sys/bus/hid/devices/*; do
		[ -e "$path" ] || continue
		parent=$(readlink -f "$path/.." 2>/dev/null || true)
		[ "$parent" = "$target" ] || continue
		printf '%s\n' "$path"
	done
}

remove_installation() {
	local module_tree kver module_path
	systemctl disable --now "$service_name" >/dev/null 2>&1 || true
	if [ -d "/sys/module/$module_name" ]; then
		rmmod "$module_name" || die "could not unload $module_name; close any client using the trackpad and retry"
	fi
	for module_tree in /lib/modules/*; do
		[ -d "$module_tree" ] || continue
		kver=${module_tree##*/}
		module_path="$module_tree/updates/kait2en-j152f-endpoint83/$module_name.ko"
		rm -f -- "$module_path"
		rmdir -- "${module_path%/*}" 2>/dev/null || true
		depmod -a "$kver" >/dev/null 2>&1 || true
	done
	rm -f -- "$modprobe_config" "$kernel_hook" "$service_file"
	rm -rf -- "$persistent_dir"
	systemctl daemon-reload
	echo 'Removed the J152F endpoint 0x83 module and its kernel hook.'
}

[ "$(id -u)" -eq 0 ] || die 'run this helper with sudo'
if [ "${1:-}" = --remove ]; then
	[ "$#" -eq 1 ] || die 'usage: install-j152f-endpoint83.sh [--remove]'
	remove_installation
	exit 0
fi
[ "$#" -eq 0 ] || die 'usage: install-j152f-endpoint83.sh [--remove]'

running_kernel=$(uname -r)
[[ "$running_kernel" == *el10uek* ]] || die 'run this installer from the ordinary Oracle UEK'
case " $(cat /proc/cmdline) " in
	*' mem_sleep_default=deep '*) die 'refusing to install while booted into the Oracle Linux T2 Experimental entry' ;;
esac
[ -r "$source_dir/$module_name.c" ] || die "module source is missing: $source_dir/$module_name.c"
for command_name in make install depmod modinfo modprobe systemctl; do
	command -v "$command_name" >/dev/null 2>&1 || die "$command_name is required"
done

kernels=()
for module_tree in /lib/modules/*; do
	[ -d "$module_tree" ] || continue
	kver=${module_tree##*/}
	[[ "$kver" =~ ^[[:alnum:]._+-]+$ ]] || continue
	[ -d "/usr/src/kernels/$kver" ] || die "matching kernel-devel tree is missing: /usr/src/kernels/$kver"
	kernels+=("$kver")
done
[ "${#kernels[@]}" -gt 0 ] || die 'no installed kernel module trees were found'
[[ " ${kernels[*]} " == *" $running_kernel "* ]] || die "running kernel $running_kernel is missing from /lib/modules"

target_matches=()
for path in /sys/bus/usb/devices/*; do
	[ -r "$path/bInterfaceNumber" ] || continue
	[ "$(tr -d '[:space:]' < "$path/bInterfaceNumber")" = 02 ] || continue
	device_path=$(dirname "$(readlink -f "$path")")
	[ "$(cat "$device_path/idVendor" 2>/dev/null || true)" = 05ac ] || continue
	[ "$(cat "$device_path/idProduct" 2>/dev/null || true)" = 0340 ] || continue
	[ "$(cat "$path/bInterfaceClass" 2>/dev/null || true)" = 03 ] || continue
	[ "$(cat "$path/bInterfaceSubClass" 2>/dev/null || true)" = 01 ] || continue
	[ "$(cat "$path/bInterfaceProtocol" 2>/dev/null || true)" = 02 ] || continue
	target_matches+=("$path")
done
[ "${#target_matches[@]}" -eq 1 ] || die "expected one J152F interface 02; found ${#target_matches[@]}"
target=${target_matches[0]}
target_driver=$(driver_name "$target" || true)
[[ -z "$target_driver" || "$target_driver" == "$module_name" ]] ||
	die "interface ${target##*/} is already bound to unexpected driver $target_driver"

tracked_siblings=()
tracked_hid_children=()
for number in 0 1; do
	sibling_name="${target##*/}"
	sibling_name="${sibling_name%.*}.$number"
	sibling="/sys/bus/usb/devices/$sibling_name"
	[ -e "$sibling" ] || die "USB sibling $sibling_name is missing"
	sibling_driver=$(driver_name "$sibling" || true)
	[ "$sibling_driver" = usbhid ] || die "USB sibling $sibling_name is on ${sibling_driver:-no driver}; refusing to continue"
	tracked_siblings+=("$sibling")
	children=()
	mapfile -t children < <(hid_children_for "$(readlink -f "$sibling")")
	[ "${#children[@]}" -gt 0 ] || die "USB sibling $sibling_name has no HID child"
	for hid_child in "${children[@]}"; do
		hid_driver=$(driver_name "$hid_child" || true)
		[ "$hid_driver" = apple ] || die "HID child ${hid_child##*/} is on ${hid_driver:-no driver}; refusing to continue"
		tracked_hid_children+=("$hid_child")
	done
done

stage_dir=$(mktemp -d /var/tmp/kait2en-j152f-install.XXXXXX)
trap 'rm -rf -- "$stage_dir"' EXIT
for kver in "${kernels[@]}"; do
	build_dir="$stage_dir/$kver/module"
	install -d -m 0755 "$build_dir"
	cp -a "$source_dir/Makefile" "$source_dir/$module_name.c" "$build_dir/"
	printf 'Building %s for %s\n' "$module_name" "$kver"
	make -C "/usr/src/kernels/$kver" M="$build_dir" modules
	vermagic=$(modinfo -F vermagic "$build_dir/$module_name.ko")
	[[ "$vermagic" == "$kver "* ]] || die "module ABI mismatch for $kver"
done

install -d -m 0755 "$persistent_dir/module" /etc/modprobe.d /etc/kernel/install.d /etc/systemd/system
install -m 0644 "$source_dir/Makefile" "$source_dir/$module_name.c" "$persistent_dir/module/"
install -m 0755 "$root_dir/helpers/manage-j152f-endpoint83-kernel.sh" "$persistent_dir/manage-kernel.sh"
install -m 0755 "$root_dir/helpers/85-kait2en-j152f-endpoint83.install" "$kernel_hook"
install -m 0644 "$root_dir/helpers/kait2en-j152f-endpoint83.service" "$service_file"
printf 'blacklist %s\n' "$module_name" >"$stage_dir/modprobe.conf"
install -m 0644 "$stage_dir/modprobe.conf" "$modprobe_config"

for kver in "${kernels[@]}"; do
	module_dir="/lib/modules/$kver/updates/kait2en-j152f-endpoint83"
	install -d -m 0755 "$module_dir"
	install -m 0644 "$stage_dir/$kver/module/$module_name.ko" "$module_dir/$module_name.ko"
	depmod -a "$kver"
done

systemctl daemon-reload
systemctl enable --now "$service_name"
[ -d "/sys/module/$module_name" ] || die "$module_name did not load for $running_kernel"
[ "$(driver_name "$target" || true)" = "$module_name" ] || die "module loaded but did not claim ${target##*/}"
for sibling in "${tracked_siblings[@]}"; do
	[ "$(driver_name "$sibling" || true)" = usbhid ] || die "USB sibling ${sibling##*/} changed driver"
done
for hid_child in "${tracked_hid_children[@]}"; do
	[ "$(driver_name "$hid_child" || true)" = apple ] || die "HID child ${hid_child##*/} changed driver"
done

printf '\nPersistent J152F endpoint driver is installed for these kernels:\n'
printf '  %s\n' "${kernels[@]}"
printf 'Current interface: %s -> %s\n' "${target##*/}" "$module_name"
printf 'Future kernels: %s\n' "$kernel_hook"
echo 'GRUB entries, the default kernel, and initramfs files were not changed.'
echo 'The service skips the Oracle Linux T2 Experimental boot entry.'
echo 'To remove the module and hook later: sudo ./helpers/install-j152f-endpoint83.sh --remove'
