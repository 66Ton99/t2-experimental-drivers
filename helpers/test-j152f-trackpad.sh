#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Temporarily tests the J152F (05ac:0340) internal trackpad module binding.
# It only touches J152F interface 00. The sibling interface 01 is the
# keyboard and is checked before and after the test.

set -Eeuo pipefail
shopt -s nullglob

new_driver=t2_precision_trackpad
old_driver=apple
duration=${DURATION:-15}
expected_module_version=0.10
module_path=${T2_TRACKPAD_MODULE_PATH:-}
device_path=
device=
keyboard_path=
keyboard_driver_before=
handoff_started=0
capture_pid=
capture_file=
hidraw_pid=
hidraw_file=
usbmon_pid=
usbmon_file=
usbmon_raw_file=
vhci_raw_log_file=
vhci_debug_control=/sys/kernel/debug/dynamic_debug/control
vhci_fw_debug_enabled=0
vhci_endpoint_debug_enabled=0
trackpad_event_node=
verified_marker=/run/kait2en-j152f-trackpad.input-seen
journal_since=$(date '+%Y-%m-%d %H:%M:%S')

die()
{
	echo "error: $*" >&2
	exit 1
}

driver_name()
{
	local path=$1
	[ -L "$path/driver" ] || return 1
	basename "$(readlink "$path/driver")"
}

enable_vhci_debug_query()
{
	local format=$1
	local query
	query="module t2bce_vhci format \"$format\" +p"

	[ -w "$vhci_debug_control" ] || return 0
	if awk -v format="$format" 'index($0, format) && index($0, "=p") { found = 1 }
		END { exit !found }' "$vhci_debug_control"; then
		return 0
	fi
	if printf '%s\n' "$query" > "$vhci_debug_control"; then
		case "$format" in
			'Got fw event:') vhci_fw_debug_enabled=1 ;;
			'FW endpoint request') vhci_endpoint_debug_enabled=1 ;;
		esac
	fi
}

restore()
{
	local current keyboard_driver

	[ "$handoff_started" = 1 ] || return 0
	trap - EXIT HUP INT TERM
	set +e
	if [ -n "$capture_pid" ]; then
		kill "$capture_pid" 2>/dev/null
		wait "$capture_pid" 2>/dev/null
		capture_pid=
	fi
	if [ -n "$hidraw_pid" ]; then
		kill "$hidraw_pid" 2>/dev/null
		wait "$hidraw_pid" 2>/dev/null
		hidraw_pid=
	fi
	if [ -n "$usbmon_pid" ]; then
		kill "$usbmon_pid" 2>/dev/null
		wait "$usbmon_pid" 2>/dev/null
		usbmon_pid=
	fi
	if [ -n "$usbmon_raw_file" ]; then
		rm -f "$usbmon_raw_file"
		usbmon_raw_file=
	fi
	if [ -n "$vhci_raw_log_file" ]; then
		rm -f "$vhci_raw_log_file"
		vhci_raw_log_file=
	fi
	if [ "$vhci_fw_debug_enabled" = 1 ]; then
		printf '%s\n' 'module t2bce_vhci format "Got fw event:" -p' > "$vhci_debug_control"
		vhci_fw_debug_enabled=0
	fi
	if [ "$vhci_endpoint_debug_enabled" = 1 ]; then
		printf '%s\n' 'module t2bce_vhci format "FW endpoint request" -p' > "$vhci_debug_control"
		vhci_endpoint_debug_enabled=0
	fi

	current=$(driver_name "$device_path")
	if [ "$current" = "$new_driver" ]; then
		printf '%s\n' "$device" > "/sys/bus/hid/drivers/$new_driver/unbind"
	fi

	current=$(driver_name "$device_path")
	if [ -z "$current" ]; then
		printf '%s\n' "$device" > "/sys/bus/hid/drivers/$old_driver/bind"
	fi

	current=$(driver_name "$device_path")
	keyboard_driver=$(driver_name "$keyboard_path")
	if [ "$current" = "$old_driver" ] && [ "$keyboard_driver" = "$keyboard_driver_before" ]; then
		echo "restored $device to $old_driver; keyboard interface remains on $keyboard_driver"
	else
		echo "CRITICAL: trackpad is on ${current:-no driver}; keyboard interface is on ${keyboard_driver:-no driver}" >&2
	fi
}

[ "$(id -u)" -eq 0 ] || die 'run with sudo from the standard UEK; only interface 00 is handed off and it is restored automatically'
[[ "$(uname -r)" == *el10uek* ]] || die 'this test is scoped to the ordinary UEK kernel'
case " $(cat /proc/cmdline) " in
	*' mem_sleep_default=deep '*) die 'refusing the Oracle Linux T2 Experimental backup entry' ;;
esac
rm -f "$verified_marker"
case "$duration" in
	''|*[!0-9]*|0) die 'DURATION must be a positive integer' ;;
esac
[ "$duration" -le 30 ] || die 'DURATION is capped at 30 seconds for this reversible test'

# Match by product and USB interface number. Do not select another HID
# function from the same composite device.
matches=()
keyboard_matches=()
for path in /sys/bus/hid/devices/0003:05AC:0340.*; do
	[ -r "$path/uevent" ] || continue
	interface_path=$(readlink -f "$path/..")
	[ -r "$interface_path/bInterfaceNumber" ] || continue
	interface=$(tr -d '[:space:]' < "$interface_path/bInterfaceNumber")
	if [ "$interface" = 00 ]; then
		matches+=("$path")
	fi
	if [ "$interface" = 01 ]; then
		keyboard_matches+=("$path")
	fi
done
[ "${#matches[@]}" -eq 1 ] || die "expected exactly one J152F trackpad on interface 00; found ${#matches[@]}"
[ "${#keyboard_matches[@]}" -eq 1 ] || die "expected exactly one sibling keyboard on interface 01; found ${#keyboard_matches[@]}"

device_path=${matches[0]}
device=${device_path##*/}
keyboard_path=${keyboard_matches[0]}
keyboard_driver_before=$(driver_name "$keyboard_path")
[ "$keyboard_driver_before" = "$old_driver" ] || die "keyboard is currently bound to ${keyboard_driver_before:-no driver}; refusing to touch the shared device"

if ! od -An -tx1 -v "$device_path/report_descriptor" | tr -d '[:space:]' | grep -qi '0600ff090ba101'; then
	die 'interface 00 does not expose the expected J152F trackpad collection 0xff00/0x0b'
fi

original_driver=$(driver_name "$device_path")
[ "$original_driver" = "$old_driver" ] || die "trackpad is currently bound to ${original_driver:-no driver}; expected $old_driver"

if [ -n "$module_path" ]; then
	[ -r "$module_path" ] || die "temporary module not found: $module_path"
	module_version=$(modinfo -F version "$module_path")
	if [ ! -d "/sys/module/$new_driver" ]; then
		insmod "$module_path" || die "could not load temporary $new_driver for $(uname -r)"
	fi
else
	modprobe "$new_driver" || die "could not load $new_driver for $(uname -r)"
	module_version=$(modinfo -F version "$new_driver")
fi
[ -d "/sys/bus/hid/drivers/$new_driver" ] || die "$new_driver did not register a HID driver"
[ "$module_version" = "$expected_module_version" ] ||
	die "expected fixed module version $expected_module_version, found ${module_version:-unknown}"

echo "Testing $device (J152F trackpad only); keyboard is $keyboard_path and will remain on $keyboard_driver_before."
echo "Using $new_driver version $module_version for $(uname -r)."
echo "The old driver will be restored automatically after $duration seconds or on Ctrl+C."

trap restore EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
handoff_started=1
enable_vhci_debug_query 'Got fw event:'
enable_vhci_debug_query 'FW endpoint request'
if [ "$vhci_fw_debug_enabled" = 1 ] || [ "$vhci_endpoint_debug_enabled" = 1 ]; then
	echo 'Temporarily enabled targeted t2bce_vhci transfer diagnostics.'
else
	echo 'Dynamic debug did not enable new t2bce_vhci trace points; continuing with HID and USB logs.'
fi

printf '%s\n' "$device" > "/sys/bus/hid/drivers/$old_driver/unbind" || die "could not unbind $device from $old_driver"
printf '%s\n' "$device" > "/sys/bus/hid/drivers/$new_driver/bind" || die "could not bind $device to $new_driver"
[ "$(driver_name "$device_path")" = "$new_driver" ] || die "$new_driver did not claim $device"

event_nodes=()
for event_path in "$device_path"/input/input*/event*; do
	[ -e "$event_path" ] || continue
	event_node="/dev/input/${event_path##*/}"
	event_nodes+=("$event_node")
	name_file="${event_path%/event*}/name"
	if [ -r "$name_file" ] && [ "$(cat "$name_file")" = 'Apple T2 Trackpad' ]; then
		trackpad_event_node=$event_node
	fi
done
[ "${#event_nodes[@]}" -gt 0 ] || die "$new_driver bound, but did not create an input event device"
[ -n "$trackpad_event_node" ] || die 'the Apple T2 Trackpad event node was not created'
echo "Trackpad input node(s): ${event_nodes[*]}"
echo "Capturing $trackpad_event_node with libinput for $duration seconds; move and click the trackpad now."

usb_interface_path=$(readlink -f "$device_path/..")
usb_device_path=$(dirname "$usb_interface_path")
usb_bus=${usb_device_path##*/}
usb_bus=${usb_bus%%-*}
usb_device_number=$(cat "$usb_device_path/devnum")
usb_endpoint_paths=("$usb_interface_path"/ep_*)
trackpad_endpoint=
if [ "${#usb_endpoint_paths[@]}" -eq 1 ]; then
	trackpad_endpoint=${usb_endpoint_paths[0]##*/ep_}
fi
usbmon_path=/sys/kernel/debug/usb/usbmon/${usb_bus}u
usbmon_file=$(mktemp /tmp/t2-j152f-usbmon.XXXXXX)
chmod 0644 "$usbmon_file"
if command -v modprobe >/dev/null 2>&1 && ! modprobe usbmon >/dev/null 2>&1; then
	echo 'Could not load usbmon; USB trace may be unavailable.'
fi
if [[ -r "$usbmon_path" ]] && command -v timeout >/dev/null 2>&1 && command -v awk >/dev/null 2>&1; then
	usbmon_raw_file=$(mktemp /tmp/t2-j152f-usbmon-raw.XXXXXX)
	chmod 0600 "$usbmon_raw_file"
	timeout --signal=INT --kill-after=1s "$duration" cat "$usbmon_path" >"$usbmon_raw_file" 2>&1 &
	usbmon_pid=$!
	echo "Capturing USB interrupt endpoint 1 and control traffic for bus $usb_bus device $usb_device_number."
else
	echo "USB monitor is unavailable at $usbmon_path; no USB trace will be saved."
	rm -f "$usbmon_file"
	usbmon_file=
fi

hidraw_paths=("$device_path"/hidraw/hidraw*)
if [ "${#hidraw_paths[@]}" -eq 1 ] && command -v python3 >/dev/null 2>&1; then
	hidraw_node=/dev/${hidraw_paths[0]##*/}
	if [ -c "$hidraw_node" ]; then
		hidraw_file=$(mktemp /tmp/t2-j152f-hidraw.XXXXXX)
		chmod 0644 "$hidraw_file"
		helper_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
		python3 "$helper_dir/capture-hidraw-summary.py" "$hidraw_node" "$duration" >"$hidraw_file" 2>&1 &
		hidraw_pid=$!
		echo "Counting HID report IDs and lengths from $hidraw_node for $duration seconds; payloads are not saved."
	else
		echo "HIDRAW node is unavailable at $hidraw_node; skipping the passive report count."
	fi
else
	echo 'HIDRAW or python3 is unavailable; skipping the passive report count.'
fi

capture_file=$(mktemp /tmp/t2-j152f-libinput.XXXXXX)
chmod 0644 "$capture_file"
if command -v libinput >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
	timeout --signal=INT "$duration" libinput debug-events --device "$trackpad_event_node" >"$capture_file" 2>&1 &
	capture_pid=$!
	capture_open_failed=0
	for ((poll = 0; poll < duration * 4; poll++)); do
		if grep -Eq 'Failed to open|Failed to initialize' "$capture_file"; then
			capture_open_failed=1
			break
		fi
		sleep 0.25
	done
	if ((capture_open_failed)); then
		kill "$capture_pid" 2>/dev/null || true
		wait "$capture_pid" 2>/dev/null || true
		capture_pid=
		if [ -n "$usbmon_pid" ]; then
			kill "$usbmon_pid" 2>/dev/null || true
			wait "$usbmon_pid" 2>/dev/null || true
			usbmon_pid=
		fi
		if [ -n "$hidraw_pid" ]; then
			kill "$hidraw_pid" 2>/dev/null || true
			wait "$hidraw_pid" 2>/dev/null || true
			hidraw_pid=
		fi
		echo "libinput could not open $trackpad_event_node; stopping the test without waiting for the rest of the window:"
		sed -n '1,100p' "$capture_file"
	elif grep -Eq 'TOUCH_(DOWN|MOTION|UP)|POINTER_(MOTION|BUTTON)' "$capture_file"; then
		wait "$capture_pid" 2>/dev/null || true
		capture_pid=
		echo 'libinput received trackpad events:'
		grep -E 'TOUCH_(DOWN|MOTION|UP)|POINTER_(MOTION|BUTTON)' "$capture_file" || true
		touch "$verified_marker"
	else
		wait "$capture_pid" 2>/dev/null || true
		capture_pid=
		echo "No pointer or touch events captured; full libinput output: $capture_file"
		echo 'If the trackpad was not moved or clicked during this window, this result is inconclusive.'
		sed -n '1,100p' "$capture_file"
	fi
else
	echo 'libinput or timeout is missing; cannot verify physical movement.'
	sleep "$duration"
fi

if [ -n "$hidraw_pid" ]; then
	wait "$hidraw_pid" 2>/dev/null || true
	hidraw_pid=
	echo "HIDRAW report summary: $hidraw_file"
	sed -n '1,100p' "$hidraw_file"
fi

if [ -n "$usbmon_pid" ]; then
	wait "$usbmon_pid" 2>/dev/null || true
	usbmon_pid=
fi
if [ -n "$usbmon_raw_file" ] && [ -n "$usbmon_file" ]; then
	awk -v bus="$usb_bus" -v device="$usb_device_number" '
	function wanted(pipe, type, endpoint, part) {
		split(pipe, part, ":")
		return part[1] == type && part[2] + 0 == bus && part[3] + 0 == device && part[4] + 0 == endpoint
	}
	{
		raw_records++
		if (NF >= 4 && sample_count < 5)
			samples[++sample_count] = $4
		if (wanted($4, "Ii", 1) || wanted($4, "Ci", 0) || wanted($4, "Co", 0)) {
			print
			matched++
		} else {
			split($4, part, ":")
			if (part[2] + 0 == bus)
				observed[$4]++
		}
	}
	END {
		printf "USB monitor raw records=%d; target bus=%d device=%d; matched target records=%d\n", raw_records, bus, device, matched
		for (i = 1; i <= sample_count; i++)
			printf "USB monitor address sample: %s\n", samples[i]
		for (pipe in observed)
			printf "Other bus endpoint %s records=%d\n", pipe, observed[pipe]
	}' "$usbmon_raw_file" >"$usbmon_file"
	rm -f "$usbmon_raw_file"
	usbmon_raw_file=
fi
if [ -n "$usbmon_file" ]; then
	echo "USB monitor capture: $usbmon_file"
	awk -v bus="$usb_bus" -v device="$usb_device_number" '
	function wanted(pipe, type, endpoint, part) {
		split(pipe, part, ":")
		return part[1] == type && part[2] + 0 == bus && part[3] + 0 == device && part[4] + 0 == endpoint
	}
	wanted($4, "Ii", 1) || wanted($4, "Ci", 0) || wanted($4, "Co", 0) {
		if ($3 == "S") submitted++
		if ($3 == "C") {
			completed++
			if ($5 == 0) successful++
			else failed++
			bytes += $6
		}
	}
	END {
		printf "USB endpoint/control URBs: submitted=%d completed=%d successful=%d failed=%d completion-bytes=%d\n", submitted, completed, successful, failed, bytes
	}' "$usbmon_file"
fi

if command -v journalctl >/dev/null 2>&1; then
	trackpad_kernel_log=$(journalctl -k -b --since "$journal_since" --no-pager 2>/dev/null |
		grep -E 't2_precision_trackpad.*(J152F|MT slot|MT slots)' || true)
	if printf '%s\n' "$trackpad_kernel_log" | grep -q 'J152F raw input report:'; then
		echo 'Trackpad driver report and slot diagnostics:'
		printf '%s\n' "$trackpad_kernel_log"
	else
		echo 'No J152F raw HID reports were logged during the test window; this is inconclusive if the trackpad was not moved or clicked.'
		if [ -n "$trackpad_kernel_log" ]; then
			printf '%s\n' "$trackpad_kernel_log"
		fi
	fi
	vhci_raw_log_file=$(mktemp /tmp/t2-j152f-vhci-raw.XXXXXX)
	chmod 0600 "$vhci_raw_log_file"
	vhci_log_file=$(mktemp /tmp/t2-j152f-vhci.XXXXXX)
	chmod 0644 "$vhci_log_file"
	journalctl -k -b --since "$journal_since" --no-pager 2>/dev/null |
		grep -E 't2bce_vhci:.*(Got fw event:|FW endpoint request)|t2_j152f_vhci_probe:' > "$vhci_raw_log_file" || true
	probe_lines=$(grep 't2_j152f_vhci_probe:' "$vhci_raw_log_file" || true)
	if [ -n "$probe_lines" ]; then
		echo 'VHCI endpoint 0x81 request/completion trace:'
		printf '%s\n' "$probe_lines"
	else
		echo 'No VHCI endpoint 0x81 probe records were emitted.'
	fi
	awk -v target_endpoint="$trackpad_endpoint" '
	/Got fw event:/ {
		events++
		line = $0
		sub(/^.*Got fw event:[[:space:]]*/, "", line)
		split(line, fields, /[^[:xdigit:]]+/)
		if (fields[1] != "")
			commands[fields[1]]++
	}
	/FW endpoint request/ {
		line = $0
		sub(/^.*FW endpoint request /, "", line)
		split(line, fields, /[[:space:]]+/)
		phase = fields[1]
		sub(/^dev=/, "", fields[2])
		sub(/^ep=/, "", fields[3])
		endpoint_key = fields[2] "/" toupper(fields[3])
		endpoint_records[endpoint_key]++
		if (toupper(fields[3]) == toupper(target_endpoint)) {
			trackpad_endpoint_records++
			if (phase == "ACTIVE")
				trackpad_endpoint_active++
			if (phase == "PAUSED")
				trackpad_endpoint_paused++
		}
	}
	END {
		printf "VHCI firmware event records=%d\n", events
		for (command in commands)
			printf "VHCI event command %s count=%d\n", command, commands[command]
		for (endpoint in endpoint_records)
			printf "VHCI endpoint state %s records=%d\n", endpoint, endpoint_records[endpoint]
		printf "Trackpad interface endpoint 0x%s state records=%d active=%d paused=%d\n",
			target_endpoint, trackpad_endpoint_records,
			trackpad_endpoint_active, trackpad_endpoint_paused
	}' "$vhci_raw_log_file" > "$vhci_log_file"
	rm -f "$vhci_raw_log_file"
	vhci_raw_log_file=
	if [ -s "$vhci_log_file" ]; then
		echo "T2 virtual USB transport summary (payloads omitted): $vhci_log_file"
		sed -n '1,100p' "$vhci_log_file"
	else
		echo "No matching T2 virtual USB transport diagnostics; empty trace: $vhci_log_file"
	fi
fi

if [ "$(driver_name "$keyboard_path")" != "$keyboard_driver_before" ]; then
	die 'keyboard binding changed during the test'
fi
echo "test window ended; $device was bound to $(driver_name "$device_path")"
