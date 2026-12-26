#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s nullglob

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PERSIST_DIR=/usr/local/lib/kait2en-t2-experimental
HOOK_DIR=/etc/kernel/install.d
HOOK_PATH=$HOOK_DIR/80-kait2en-t2.install
HELPER_PATH=$PERSIST_DIR/manage-kernel.sh
MANIFEST=/var/lib/kait2en-t2-experimental/manifest

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'run this script as root, for example: sudo ./enable-all-kernels.sh'
[[ -r "$MANIFEST" ]] || die "the initial experimental installation was not found: $MANIFEST"
[[ -d "$ROOT_DIR/modules" ]] || die 'the module sources are missing from this bundle'

for command_name in install cp grubby dracut depmod rpm; do
	command -v "$command_name" >/dev/null 2>&1 || die "$command_name is required"
done

kernels=()
for module_tree in /lib/modules/*; do
	[[ -d "$module_tree" ]] || continue
	kver=${module_tree##*/}
	[[ "$kver" =~ ^[[:alnum:]._+-]+$ ]] || continue
	[[ -d "/usr/src/kernels/$kver" ]] || die "matching kernel development tree is missing: /usr/src/kernels/$kver"
	if [[ "$kver" == *uek* ]]; then
		dev_package="kernel-uek-devel-$kver"
	else
		dev_package="kernel-devel-$kver"
	fi
	rpm -q "$dev_package" >/dev/null 2>&1 || die "matching development package is not installed: $dev_package"
	[[ -r "/boot/vmlinuz-$kver" || -r "$module_tree/vmlinuz" ]] || die "kernel image is missing for $kver"
	[[ -s "/boot/initramfs-$kver.img" ]] || die "standard initramfs is missing for $kver"
	kernels+=("$kver")
done
((${#kernels[@]} > 0)) || die 'no installed kernel module trees were found'

default_kernel=$(grubby --default-kernel)
[[ -n "$default_kernel" ]] || die 'could not determine the default kernel'

install -d -m 0755 "$PERSIST_DIR" "$HOOK_DIR"
rm -rf -- "$PERSIST_DIR/modules"
cp -a "$ROOT_DIR/modules" "$PERSIST_DIR/modules"
install -m 0755 "$ROOT_DIR/helpers/manage-kernel.sh" "$HELPER_PATH"
install -m 0755 "$ROOT_DIR/rollback.sh" /usr/local/sbin/kait2en-t2-experimental-rollback

for kver in "${kernels[@]}"; do
	image="/boot/vmlinuz-$kver"
	[[ -r "$image" ]] || image="/lib/modules/$kver/vmlinuz"
	"$HELPER_PATH" add "$kver" "$image"
done

install -m 0755 "$ROOT_DIR/helpers/80-kait2en-t2.install" "$HOOK_PATH"

[[ "$(grubby --default-kernel)" == "$default_kernel" ]] || {
	grubby --set-default="$default_kernel"
	die 'GRUB default changed unexpectedly; it has been restored'
}

printf '\nT2 modules are installed for these kernels:\n'
for kver in "${kernels[@]}"; do
	printf '  %s\n' "$kver"
done
printf 'Future kernels will be handled by %s.\n' "$HOOK_PATH"
printf 'Kernel hook log: /var/log/kait2en-t2-kernel-hook.log\n'
printf 'Default kernel remains: %s\n' "$default_kernel"
