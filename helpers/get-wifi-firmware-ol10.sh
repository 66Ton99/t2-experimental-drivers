#!/usr/bin/env bash

set -Eeuo pipefail

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "run as administrator: sudo $0"

[[ -r /etc/os-release ]] || die 'cannot identify the operating system'
# shellcheck disable=SC1091
source /etc/os-release
[[ ${ID:-} == ol && ${VERSION_ID:-} == 10* ]] || die 'this helper is for Oracle Linux 10'

for command in dnf git gcc make curl python3 modprobe; do
	command -v "$command" >/dev/null 2>&1 || die "required command is missing: $command"
done

dnf --disablerepo='*' \
	--enablerepo=ol10_baseos_latest \
	--enablerepo=ol10_appstream \
	install -y bzip2-devel fuse3-devel

modprobe fuse
[[ -c /dev/fuse ]] || die '/dev/fuse is unavailable after loading the fuse module'

work_dir=$(mktemp -d /tmp/kait2en-recovery.XXXXXX)
dmg2img_src="$work_dir/dmg2img-src"
hfsfuse_src="$work_dir/hfsfuse-src"
firmware_script="$work_dir/t2linux-firmware.sh"

git clone --depth 1 --branch develop https://github.com/Lekensteyn/dmg2img.git "$dmg2img_src"
make -C "$dmg2img_src" dmg2img

git clone --depth 1 https://github.com/0x09/hfsfuse.git "$hfsfuse_src"
make -C "$hfsfuse_src" version
make -C "$hfsfuse_src" hfsfuse "CFLAGS=-I$hfsfuse_src/lib/libhfs"

curl -fL https://wiki.t2linux.org/tools/firmware.sh -o "$firmware_script"

python3 - "$firmware_script" "$hfsfuse_src/hfsfuse" <<'PY'
from pathlib import Path
import re
import sys

script_path = Path(sys.argv[1])
hfsfuse = sys.argv[2]
script = re.sub(r"\bsudo\s+", "", script_path.read_text())

replacements = (
    (
        'echo "Reloading Wi-Fi and Bluetooth drivers"',
        'echo "Reloading Wi-Fi and optional Bluetooth drivers"',
    ),
    (
        'mount ${verbose} "${loopdev_partition}" "${imgdir}"',
        f'"{hfsfuse}" "${{loopdev_partition}}" "${{imgdir}}"',
    ),
    (
        'umount ${verbose} "${loopdev_partition}"',
        'umount "${imgdir}"',
    ),
)
for old, new in replacements:
    if script.count(old) != 1:
        raise SystemExit(f"unexpected T2 firmware script: expected one {old!r}")
    script = script.replace(old, new, 1)

hci_calls = re.compile(
    r"(?m)^(?P<indent>[ \t]*)modprobe -r \$\{verbose\} hci_bcm4377 \|\| true\n"
    r"(?P=indent)modprobe \$\{verbose\} hci_bcm4377 \|\| true$"
)

def optional_hci(match):
    indent = match.group("indent")
    return (
        f"{indent}if modinfo hci_bcm4377 >/dev/null 2>&1; then\n"
        f"{indent}\tmodprobe -r ${{verbose}} hci_bcm4377 || true\n"
        f"{indent}\tmodprobe ${{verbose}} hci_bcm4377 || true\n"
        f"{indent}else\n"
        f"{indent}\techo 'Skipping unavailable optional Bluetooth module hci_bcm4377'\n"
        f"{indent}fi"
    )

script, hci_count = hci_calls.subn(optional_hci, script)
if hci_count != 1:
    raise SystemExit("unexpected T2 firmware script: missing optional hci_bcm4377 reload block")

script_path.write_text(script)
PY

export PATH="$dmg2img_src:$hfsfuse_src:$PATH"
bash "$firmware_script" get_from_online
