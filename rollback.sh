#!/usr/bin/env bash
set -Eeuo pipefail

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'run this rollback as root'

trackpad_service=kait2en-t2-trackpad-bind.service
trackpad_unit=/etc/systemd/system/$trackpad_service
trackpad_binder=/usr/local/sbin/kait2en-bind-j152f-trackpad
if command -v systemctl >/dev/null 2>&1; then
	systemctl disable --now "$trackpad_service" >/dev/null 2>&1 || true
fi
if [[ -x "$trackpad_binder" ]]; then
	"$trackpad_binder" --restore || true
fi
rm -f -- "$trackpad_unit" "$trackpad_binder"
if command -v systemctl >/dev/null 2>&1; then
	systemctl daemon-reload
fi

state_dir=/var/lib/kait2en-t2-experimental
manifest=$state_dir/manifest
managed_kernels=$state_dir/managed-kernels
[[ -r "$manifest" ]] || die "experimental install manifest not found: $manifest"

kernels=()
while IFS='=' read -r key value; do
	if [[ "$key" == TARGET_KVER && "$value" =~ ^[[:alnum:]._+-]+$ ]]; then
		kernels+=("$value")
	fi
done <"$manifest"
if [[ -r "$managed_kernels" ]]; then
	while IFS= read -r kver; do
		[[ "$kver" =~ ^[[:alnum:]._+-]+$ ]] && kernels+=("$kver")
	done <"$managed_kernels"
fi

unique_kernels=()
for kver in "${kernels[@]}"; do
	seen=0
	for existing in "${unique_kernels[@]}"; do
		[[ "$existing" == "$kver" ]] && seen=1
	done
	((seen == 1)) || unique_kernels+=("$kver")
done
((${#unique_kernels[@]} > 0)) || die 'manifest contains no valid kernel releases'

for kver in "${unique_kernels[@]}"; do
	title="Oracle Linux T2 Experimental (modules only) $kver"
	[[ "$kver" =~ ^[[:alnum:]._+-]+$ ]] || die 'manifest has an invalid kernel release'
	normal_initrd="/boot/initramfs-$kver.img"
	normal_backup="$normal_initrd.kait2en-original"
	if [[ -f "$normal_backup" ]]; then
		mv -f -- "$normal_backup" "$normal_initrd"
	fi
	rm -rf -- "/lib/modules/$kver/updates/kait2en-experimental"
	rm -f -- "/boot/initramfs-$kver-kait2en-experimental.img"
	for entry in /boot/loader/entries/*.conf; do
		[[ -f "$entry" ]] || continue
		if grep -Fxq -- "title $title" "$entry"; then
			rm -f -- "$entry"
		fi
	done
	depmod -a "$kver" >/dev/null 2>&1 || true
done

rm -f /etc/kernel/install.d/80-kait2en-t2.install
rm -rf /usr/local/lib/kait2en-t2-experimental
rm -f /usr/local/sbin/kait2en-t2-experimental-rollback
rm -rf "$state_dir"

printf 'T2 modules, experimental initramfs files, boot entries, and the automatic kernel hook were removed.\n'
printf 'Apple Wi-Fi firmware was kept in /usr/lib/firmware/brcm.\n'
