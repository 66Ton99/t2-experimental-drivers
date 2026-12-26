#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Temporarily tests J152F interface 02 through a direct USB transport module.

set -Eeuo pipefail
shopt -s nullglob

duration=${DURATION:-15}
module_name=t2_j152f_endpoint83
module_version=1.0
kernel_release=$(uname -r)
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
module_file="$project_dir/artifacts/$kernel_release/${module_name}-test-v${module_version}.ko"
usb_interface=
usb_interface_real=
interface_name=
handoff_started=0
capture_pid=
capture_file=
journal_since=$(date '+%Y-%m-%d %H:%M:%S')
tracked_siblings=()
tracked_sibling_drivers=()
tracked_hid_children=()
tracked_hid_drivers=()

die() { echo "error: $*" >&2; exit 1; }

driver_name()
{
	local path=$1
	[ -L "$path/driver" ] || return 1
	basename "$(readlink "$path/driver")"
}

hid_children_for()
{
	local target=$1 path parent
	for path in /sys/bus/hid/devices/*; do
		[ -e "$path" ] || continue
		parent=$(readlink -f "$path/.." 2>/dev/null || true)
		[ "$parent" = "$target" ] || continue
		printf '%s\n' "$path"
	done
}

print_kernel_log()
{
	local entries
	command -v journalctl >/dev/null 2>&1 || return 0
	entries=$(journalctl -k -b --since "$journal_since" --no-pager 2>/dev/null |
		grep -F -e "$module_name" -e "$interface_name" || true)
	echo 'Kernel probe log:'
	if [ -n "$entries" ]; then
		printf '%s\n' "$entries"
	else
		echo '(no probe lines found)'
	fi
}

restore()
{
	local current path i actual expected failed=0
	[ "$handoff_started" = 1 ] || return 0
	trap - EXIT HUP INT TERM
	set +e
	if [ -n "$capture_pid" ]; then
		kill "$capture_pid" 2>/dev/null
		wait "$capture_pid" 2>/dev/null
		capture_pid=
	fi
	if [ -d "/sys/module/$module_name" ]; then
		rmmod "$module_name"
		if [ "$?" -ne 0 ]; then
			echo "CRITICAL: failed to unload temporary $module_name module" >&2
			failed=1
		fi
	fi
	current=$(driver_name "$usb_interface" || true)
	if [ -n "$current" ]; then
		echo "CRITICAL: interface $interface_name remains bound to $current" >&2
		failed=1
	else
		echo "restored interface $interface_name to its original unbound state"
	fi
	for i in "${!tracked_siblings[@]}"; do
		path=${tracked_siblings[$i]}
		expected=${tracked_sibling_drivers[$i]}
		actual=$(driver_name "$path" || true)
		if [ "$actual" != "$expected" ]; then
			echo "CRITICAL: sibling ${path##*/} changed driver from $expected to ${actual:-none}" >&2
			failed=1
		fi
	done
	for i in "${!tracked_hid_children[@]}"; do
		path=${tracked_hid_children[$i]}
		expected=${tracked_hid_drivers[$i]}
		actual=$(driver_name "$path" || true)
		if [ "$actual" != "$expected" ]; then
			echo "CRITICAL: HID child ${path##*/} changed driver from $expected to ${actual:-none}" >&2
			failed=1
		fi
	done
	[ "$failed" = 0 ] && echo 'Interface 00 and keyboard interface 01 retained their original drivers.'
	print_kernel_log
	return "$failed"
}

[ "$(id -u)" -eq 0 ] || die 'run with sudo from the standard UEK'
[[ "$kernel_release" == *el10uek* ]] || die 'this helper only tests the ordinary UEK kernel'
case " $(cat /proc/cmdline) " in
	*' mem_sleep_default=deep '*) die 'refusing the Oracle Linux T2 Experimental backup entry' ;;
esac
case "$duration" in ''|*[!0-9]*|0) die 'DURATION must be a positive integer' ;; esac
[ "$duration" -le 30 ] || die 'DURATION is capped at 30 seconds'
[ -r "$module_file" ] || die "prebuilt test module is missing: $module_file"
command -v modinfo >/dev/null 2>&1 || die 'modinfo is required to verify the prebuilt module'
command -v insmod >/dev/null 2>&1 || die 'insmod is unavailable'
command -v rmmod >/dev/null 2>&1 || die 'rmmod is unavailable'
command -v timeout >/dev/null 2>&1 || die 'timeout is required for a bounded input capture'
command -v libinput >/dev/null 2>&1 || die 'libinput is required for input capture'
[ ! -d "/sys/module/$module_name" ] || die "$module_name is already loaded"

module_vermagic=$(modinfo -F vermagic "$module_file" 2>/dev/null || true)
[[ "$module_vermagic" == "$kernel_release "* ]] ||
	die "module vermagic does not match running kernel $kernel_release: ${module_vermagic:-unavailable}"
module_built_version=$(modinfo -F version "$module_file" 2>/dev/null || true)
[ "$module_built_version" = "$module_version" ] ||
	die "expected test module version $module_version, found ${module_built_version:-unknown}"

run_log=$(mktemp /tmp/t2-j152f-interface2-run.XXXXXX.log)
chmod 0644 "$run_log"
exec > >(tee -a "$run_log") 2>&1
echo "Readable run log: $run_log"
echo "Using prebuilt $module_name version $module_version for $kernel_release; no compilation will run."

matches=()
for path in /sys/bus/usb/devices/*; do
	[ -r "$path/bInterfaceNumber" ] || continue
	[ "$(tr -d '[:space:]' < "$path/bInterfaceNumber")" = 02 ] || continue
	device_path=$(dirname "$(readlink -f "$path")")
	[ "$(cat "$device_path/idVendor" 2>/dev/null || true)" = 05ac ] || continue
	[ "$(cat "$device_path/idProduct" 2>/dev/null || true)" = 0340 ] || continue
	[ "$(cat "$path/bInterfaceClass" 2>/dev/null || true)" = 03 ] || continue
	[ "$(cat "$path/bInterfaceSubClass" 2>/dev/null || true)" = 01 ] || continue
	[ "$(cat "$path/bInterfaceProtocol" 2>/dev/null || true)" = 02 ] || continue
	matches+=("$path")
done
[ "${#matches[@]}" -eq 1 ] || die "expected one 05ac:0340 HID boot-mouse interface 02; found ${#matches[@]}"

usb_interface=${matches[0]}
usb_interface_real=$(readlink -f "$usb_interface")
interface_name=${usb_interface##*/}
original_driver=$(driver_name "$usb_interface" || true)
[ -z "$original_driver" ] || die "interface $interface_name already uses $original_driver; refusing to change it"

for number in 0 1; do
	sibling_name="${interface_name%.*}.$number"
	sibling="/sys/bus/usb/devices/$sibling_name"
	[ -e "$sibling" ] || die "sibling interface $sibling is missing"
	driver_now=$(driver_name "$sibling" || true)
	[ "$driver_now" = usbhid ] || die "USB sibling $sibling_name is on ${driver_now:-no driver}; refusing to continue"
	tracked_siblings+=("$sibling")
	tracked_sibling_drivers+=("$driver_now")
	sibling_children=()
	mapfile -t sibling_children < <(hid_children_for "$(readlink -f "$sibling")")
	[ "${#sibling_children[@]}" -gt 0 ] || die "USB sibling $sibling_name has no HID child"
	for hid_child in "${sibling_children[@]}"; do
		hid_driver_now=$(driver_name "$hid_child" || true)
		[ "$hid_driver_now" = apple ] || die "HID child ${hid_child##*/} is on ${hid_driver_now:-no driver}; refusing to continue"
		tracked_hid_children+=("$hid_child")
		tracked_hid_drivers+=("$hid_driver_now")
	done
done

echo "Testing $interface_name (05ac:0340 HID boot-mouse interface 02, endpoint 0x83)."
echo 'A direct temporary USB module will handle only interface 02; interfaces 00 and 01 stay on their original drivers.'
echo "It will be unloaded after $duration seconds or on Ctrl+C."
trap restore EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
handoff_started=1
insmod "$module_file" || die "could not load $module_file"

for ((poll = 0; poll < 40; poll++)); do
	[ "$(driver_name "$usb_interface" || true)" = "$module_name" ] && break
	sleep 0.25
done
[ "$(driver_name "$usb_interface" || true)" = "$module_name" ] ||
	die "the temporary module did not claim $interface_name"

event_nodes=()
for ((poll = 0; poll < 40; poll++)); do
	event_nodes=()
	for input_path in /sys/class/input/input*; do
		[ -e "$input_path/device" ] || continue
		parent=$(readlink -f "$input_path/device" 2>/dev/null || true)
		[ "$parent" = "$usb_interface_real" ] || continue
		for event_path in "$input_path"/event*; do
			[ -e "$event_path" ] || continue
			event_nodes+=("/dev/input/${event_path##*/}")
		done
	done
	[ "${#event_nodes[@]}" -gt 0 ] && break
	sleep 0.25
done
[ "${#event_nodes[@]}" -gt 0 ] || die 'module bound interface 02 but did not create an input event node'

printf 'Trackpad input node(s): %s\n' "${event_nodes[*]}"
event_node=${event_nodes[0]}
capture_file=$(mktemp /tmp/t2-j152f-interface2-libinput.XXXXXX)
chmod 0644 "$capture_file"
echo "Capturing $event_node with libinput for $duration seconds. Move and click the trackpad now; the capture runs for the full window."
timeout --signal=INT --kill-after=1s "$duration" libinput debug-events --device "$event_node" >"$capture_file" 2>&1 &
capture_pid=$!
capture_status=0
wait "$capture_pid" || capture_status=$?
capture_pid=

if grep -Eq 'Failed to open|Failed to initialize' "$capture_file"; then
	echo "libinput could not open $event_node; full capture: $capture_file"
	sed -n '1,100p' "$capture_file"
else
	event_count=$(grep -Ec 'POINTER_(MOTION|BUTTON)|TOUCH_(DOWN|MOTION|UP)' "$capture_file" || true)
	if [ "${event_count:-0}" -gt 0 ]; then
		echo "libinput captured $event_count pointer/touch events:"
		grep -E 'POINTER_(MOTION|BUTTON)|TOUCH_(DOWN|MOTION|UP)' "$capture_file" || true
	else
		echo "No pointer or touch events captured (timeout status $capture_status); full libinput output: $capture_file"
		sed -n '1,100p' "$capture_file"
	fi
fi
echo 'Temporary interface 02 test finished; unloading the probe and restoring the original unbound state.'

