#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build/remove the standalone J152F endpoint 0x83 module for one kernel.

set -Eeuo pipefail

MODULE_NAME=t2_j152f_endpoint83
SOURCE_DIR=/usr/local/lib/kait2en-j152f-endpoint83/module
LOG_FILE=/var/log/kait2en-j152f-endpoint83-kernel-hook.log
BUILD_DIR=

cleanup() {
	[[ -z "$BUILD_DIR" ]] || rm -rf -- "$BUILD_DIR"
}
trap cleanup EXIT

log() {
	install -d -m 0755 "${LOG_FILE%/*}"
	printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >>"$LOG_FILE"
}

die() {
	log "ERROR: $*"
	printf 'Error: %s\n' "$*" >&2
	return 1
}

valid_kver() { [[ "$1" =~ ^[[:alnum:]._+-]+$ ]]; }

add_kernel() {
	local kver=$1 kdir="/usr/src/kernels/$1" module_dir ko vermagic
	valid_kver "$kver" || die "invalid kernel release: $kver"
	[[ -d "$kdir" ]] || die "matching kernel development tree is missing: $kdir"
	[[ -d "$SOURCE_DIR" ]] || die "persistent module source is missing: $SOURCE_DIR"
	command -v make >/dev/null 2>&1 || die 'make is required'
	command -v depmod >/dev/null 2>&1 || die 'depmod is required'
	command -v modinfo >/dev/null 2>&1 || die 'modinfo is required'

	BUILD_DIR=$(mktemp -d "/var/tmp/kait2en-j152f-$kver.XXXXXX")
	cp -a "$SOURCE_DIR" "$BUILD_DIR/module"
	make -C "$kdir" M="$BUILD_DIR/module" modules
	ko="$BUILD_DIR/module/$MODULE_NAME.ko"
	vermagic=$(modinfo -F vermagic "$ko")
	[[ "$vermagic" == "$kver "* ]] || die "built module vermagic does not match $kver"
	module_dir="/lib/modules/$kver/updates/kait2en-j152f-endpoint83"
	install -d -m 0755 "$module_dir"
	install -m 0644 "$ko" "$module_dir/$MODULE_NAME.ko"
	depmod -a "$kver"
	log "installed $MODULE_NAME for $kver"
	printf 'Installed %s for %s\n' "$MODULE_NAME" "$kver"
}

remove_kernel() {
	local kver=$1 module_dir
	valid_kver "$kver" || die "invalid kernel release: $kver"
	module_dir="/lib/modules/$kver/updates/kait2en-j152f-endpoint83"
	rm -f -- "$module_dir/$MODULE_NAME.ko"
	rmdir -- "$module_dir" 2>/dev/null || true
	depmod -a "$kver" >/dev/null 2>&1 || true
	log "removed $MODULE_NAME for $kver"
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'run this helper as root'
case "${1:-}" in
	add)
		[[ $# -eq 2 ]] || die 'usage: manage-j152f-endpoint83-kernel.sh add KERNEL_RELEASE'
		add_kernel "$2"
		;;
	remove)
		[[ $# -eq 2 ]] || die 'usage: manage-j152f-endpoint83-kernel.sh remove KERNEL_RELEASE'
		remove_kernel "$2"
		;;
	*) die 'usage: manage-j152f-endpoint83-kernel.sh {add|remove} KERNEL_RELEASE' ;;
esac
