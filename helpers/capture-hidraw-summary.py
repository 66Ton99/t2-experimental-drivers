#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Count HID raw report IDs and sizes without recording report contents."""

from collections import Counter
import os
import select
import sys
import time


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: capture-hidraw-summary.py /dev/hidrawN seconds")
        return 2

    path = sys.argv[1]
    duration = int(sys.argv[2])
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except OSError as exc:
        print(f"HIDRAW open failed: {exc}")
        return 1

    counts: Counter[tuple[int, int]] = Counter()
    deadline = time.monotonic() + duration
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            ready, _, _ = select.select([fd], [], [], min(0.25, remaining))
            if not ready:
                continue
            try:
                report = os.read(fd, 4096)
            except BlockingIOError:
                continue
            if report:
                counts[(report[0], len(report))] += 1
    finally:
        os.close(fd)

    total = sum(counts.values())
    print(f"HIDRAW reports captured={total}")
    if not counts:
        print("No raw HID reports reached this interface during the capture window.")
    for (report_id, size), count in sorted(counts.items()):
        print(f"report_id=0x{report_id:02x} bytes={size} count={count}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
