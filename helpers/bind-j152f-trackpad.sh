#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Bind only the J152F trackpad HID interface, preserving its keyboard sibling.

set -Eeuo pipefail
shopt -s nullglob

new_driver=t2_precision_trackpad
old_driver=apple
device_path=
device=
keyboard_path=
keyboard_driver_before=
handoff_started=0
target_matches=()
keyboard_matches=()

die()
{
	echo "error: $*" >&2
	exit 1
}

restore_requested=0
if [ "${1:-}" = --restore ]; then
	restore_requested=1
elif [ "$#" -gt 0 ]; then
	die "usage: $0 [--restore]"
fi

driver_name()
{
	local path=$1
	[ -L "$path/driver" ] || return 1
	basename "$(readlink "$path/driver")"
}

discover_devices()
{
	local path interface_path interface
	target_matches=()
	keyboard_matches=()
	for path in /sys/bus/hid/devices/0003:05AC:0340.*; do
		[ -r "$path/uevent" ] || continue
		interface_path=$(readlink -f "$path/..")
		[ -r "$interface_path/bInterfaceNumber" ] || continue
		interface=$(tr -d '[:space:]' < "$interface_path/bInterfaceNumber")
		if [ "$interface" = 00 ]; then
			target_matches+=("$path")
		elif [ "$interface" = 01 ]; then
			keyboard_matches+=("$path")
		fi
	done
}

restore_trackpad()
{
	local current
	[ "$handoff_started" = 1 ] || return 0
	trap - EXIT HUP INT TERM
	set +e
	current=$(driver_name "$device_path" || true)
	if [ "$current" = "$new_driver" ]; then
		printf '%s\n' "$device" > "/sys/bus/hid/drivers/$new_driver/unbind"
	fi
	current=$(driver_name "$device_path" || true)
	if [ -z "$current" ]; then
		printf '%s\n' "$device" > "/sys/bus/hid/drivers/$old_driver/bind"
	fi
}

[ "$(id -u)" -eq 0 ] || die 'run this helper as root'

for ((attempt = 0; attempt < 60; attempt++)); do
	discover_devices
	if [ "${#target_matches[@]}" -eq 1 ] && [ "${#keyboard_matches[@]}" -eq 1 ]; then
		break
	fi
	sleep 1
done
[ "${#target_matches[@]}" -eq 1 ] || die "expected one J152F trackpad interface 00; found ${#target_matches[@]}"
[ "${#keyboard_matches[@]}" -eq 1 ] || die "expected one J152F keyboard interface 01; found ${#keyboard_matches[@]}"

device_path=${target_matches[0]}
device=${device_path##*/}
keyboard_path=${keyboard_matches[0]}
keyboard_driver_before=$(driver_name "$keyboard_path" || true)
[ "$keyboard_driver_before" = "$old_driver" ] || die "keyboard is on ${keyboard_driver_before:-no driver}; refusing to bind the trackpad"

if ! od -An -tx1 -v "$device_path/report_descriptor" | tr -d '[:space:]' | grep -qi '0600ff090ba101'; then
	die 'interface 00 does not expose the expected J152F collection 0xff00/0x0b'
fi

current=$(driver_name "$device_path" || true)
if [ "$restore_requested" = 1 ]; then
	case "$current" in
		"$new_driver")
			printf '%s\n' "$device" > "/sys/bus/hid/drivers/$new_driver/unbind" || die "could not unbind $device from $new_driver"
			;;
		"$old_driver")
			echo "$device is already bound to $old_driver; keyboard remains on $keyboard_driver_before"
			exit 0
			;;
		'') ;;
		*) die "trackpad is on unexpected driver $current; refusing to change it" ;;
	esac
	current=$(driver_name "$device_path" || true)
	if [ -z "$current" ]; then
		printf '%s\n' "$device" > "/sys/bus/hid/drivers/$old_driver/bind" || die "could not restore $device to $old_driver"
	fi
	[ "$(driver_name "$device_path" || true)" = "$old_driver" ] || die "could not restore $device to $old_driver"
	echo "restored $device to $old_driver; keyboard remains on $keyboard_driver_before"
	exit 0
fi

if [ "$current" = "$new_driver" ]; then
	event_ready=0
	for ((attempt = 0; attempt < 5; attempt++)); do
		for event_path in "$device_path"/input/input*/event*; do
			[ -r "${event_path%/event*}/name" ] || continue
			if [ "$(cat "${event_path%/event*}/name")" = 'Apple T2 Trackpad' ]; then
				event_ready=1
				break
			fi
		done
		[ "$event_ready" = 1 ] && break
		sleep 1
	done
	[ "$event_ready" = 1 ] || die "$device is bound to $new_driver but its input device is missing"
	echo "$device is already bound to $new_driver; Apple T2 Trackpad input is ready; keyboard remains on $keyboard_driver_before"
	exit 0
fi
[ "$current" = "$old_driver" ] || die "trackpad is on ${current:-no driver}; expected $old_driver"

modprobe "$new_driver"
[ -d "/sys/bus/hid/drivers/$new_driver" ] || die "$new_driver did not register"
trap restore_trackpad EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
handoff_started=1

printf '%s\n' "$device" > "/sys/bus/hid/drivers/$old_driver/unbind" || die "could not unbind $device from $old_driver"
printf '%s\n' "$device" > "/sys/bus/hid/drivers/$new_driver/bind" || die "could not bind $device to $new_driver"
[ "$(driver_name "$device_path" || true)" = "$new_driver" ] || die "$new_driver did not claim $device"

event_node=
for ((attempt = 0; attempt < 5; attempt++)); do
	for event_path in "$device_path"/input/input*/event*; do
		[ -r "${event_path%/event*}/name" ] || continue
		if [ "$(cat "${event_path%/event*}/name")" = 'Apple T2 Trackpad' ]; then
			event_node="/dev/input/${event_path##*/}"
			break
		fi
	done
	[ -n "$event_node" ] && break
	sleep 1
done
[ -n "$event_node" ] || die 'the Apple T2 Trackpad input node was not created'
[ "$(driver_name "$keyboard_path" || true)" = "$keyboard_driver_before" ] || die 'keyboard binding changed during trackpad setup'

handoff_started=0
trap - EXIT HUP INT TERM
echo "bound $device to $new_driver; $event_node is ready; keyboard remains on $keyboard_driver_before"
