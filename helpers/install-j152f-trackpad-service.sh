#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Install the persistent J152F binding only after the live input test passed.

set -Eeuo pipefail

root_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
marker=/run/kait2en-j152f-trackpad.input-seen
service_name=kait2en-t2-trackpad-bind.service
service_path=/etc/systemd/system/$service_name
bind_helper=/usr/local/sbin/kait2en-bind-j152f-trackpad

die()
{
	echo "error: $*" >&2
	exit 1
}

[ "$(id -u)" -eq 0 ] || die 'run this helper as root'
[ -e "$marker" ] || die 'live input events were not verified; refusing to install persistent binding'
[ -x "$root_dir/helpers/bind-j152f-trackpad.sh" ] || die 'the J152F binding helper is missing'
[ -r "$root_dir/helpers/kait2en-t2-trackpad-bind.service" ] || die 'the systemd unit is missing'
command -v systemctl >/dev/null 2>&1 || die 'systemctl is required'

install -m 0755 "$root_dir/helpers/bind-j152f-trackpad.sh" "$bind_helper"
install -m 0644 "$root_dir/helpers/kait2en-t2-trackpad-bind.service" "$service_path"
systemctl daemon-reload
if ! systemctl enable --now "$service_name"; then
	systemctl disable --now "$service_name" >/dev/null 2>&1 || true
	"$bind_helper" --restore >/dev/null 2>&1 || true
	rm -f "$service_path" "$bind_helper"
	systemctl daemon-reload
	die 'could not start the persistent J152F trackpad binding; the trackpad was returned to apple when possible'
fi

rm -f "$marker"
echo "Persistent J152F trackpad binding is active and enabled for future boots ($service_name)."
