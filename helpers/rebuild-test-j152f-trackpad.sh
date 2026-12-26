#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Tests the prebuilt J152F trackpad module for the ordinary UEK with a bounded
# interface-00 handoff. It does not compile or install modules, rebuild an
# initramfs, change GRUB, or touch the experimental backup entry.

set -Eeuo pipefail

root_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
module=t2_precision_trackpad
expected_module_version=0.08
kernel_release=$(uname -r)
module_path=$root_dir/artifacts/$kernel_release/$module.ko

die()
{
	echo "error: $*" >&2
	exit 1
}

cleanup()
{
	local path bound=0
	set +e
	if [[ -d "/sys/bus/hid/drivers/$module" ]]; then
		for path in "/sys/bus/hid/drivers/$module"/*; do
			[[ -L "$path" ]] || continue
			[[ "${path##*/}" == module ]] && continue
			bound=1
		done
	fi
	if ((bound == 0)) && [[ -d "/sys/module/$module" ]]; then
		rmmod "$module"
	fi
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'run with sudo from the ordinary UEK'
[[ "$kernel_release" == *el10uek* ]] || die 'this helper only tests the ordinary UEK kernel'
case " $(cat /proc/cmdline) " in
	*' mem_sleep_default=deep '*) die 'refusing the Oracle Linux T2 Experimental backup entry' ;;
esac
[[ -r "$module_path" ]] || die "prebuilt module for $kernel_release is missing: $module_path"
[[ "$(modinfo -F version "$module_path")" == "$expected_module_version" ]] ||
	die "prebuilt module is not version $expected_module_version: $module_path"
module_vermagic=$(modinfo -F vermagic "$module_path")
[[ "$module_vermagic" == "$kernel_release "* ]] ||
	die "prebuilt module does not match running kernel $kernel_release"

driver_dir=/sys/bus/hid/drivers/$module
if [[ -d "$driver_dir" ]]; then
	for path in "$driver_dir"/*; do
		[[ -L "$path" ]] || continue
		[[ "${path##*/}" == module ]] && continue
		die "$module is bound to ${path##*/}; refusing to unload an active driver"
	done
fi

if [[ -d "/sys/module/$module" ]]; then
	rmmod "$module" || die "could not unload the inactive $module module"
fi

trap cleanup EXIT
echo "Using prebuilt $module version $expected_module_version for $kernel_release; no compilation will run."

rm -f /run/kait2en-j152f-trackpad.input-seen
T2_TRACKPAD_MODULE_PATH="$module_path" \
	"$root_dir/helpers/test-j152f-trackpad.sh"

if [[ -e /run/kait2en-j152f-trackpad.input-seen ]]; then
	echo 'Live trackpad input verified in the temporary UEK test; no boot or disk changes were made.'
else
	echo 'No live trackpad input verified; temporary module unloaded and experimental backup untouched.'
fi
rm -f /run/kait2en-j152f-trackpad.input-seen
