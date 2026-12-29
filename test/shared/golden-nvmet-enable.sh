#!/bin/bash
# golden-nvmet-enable.sh - enable an nvmet namespace (pointing at the golden raw image) in the host mount namespace
# Usage: sudo bash golden-nvmet-enable.sh <raw-img> [subsystem NQN]
# Notes:
#   - Opening the backing file for enable happens in the caller's mount namespace, so the host namespace
#     is required (writing via docker exec into a container fails with -2 because the container cannot
#     see /run/media; kern.log signature: "nvmet: failed to open block device <path>: (-2)")
#   - After open succeeds, I/O runs in kernel threads and is no longer affected by the namespace
set -e

IMG=${1:?Usage: golden-nvmet-enable.sh <raw-img> [subsystem NQN]}
NQN=${2:-nqn.2026-12.com.hexchora:worker-01.debian.ec8d921633bb}
NS=/sys/kernel/config/nvmet/subsystems/$NQN/namespaces/1

[ "$(id -u)" = 0 ] || { echo "ERROR: must be run as root"; exit 1; }
[ -f "$IMG" ] || { echo "ERROR: missing $IMG"; exit 1; }
[ -d "$NS" ] || { echo "ERROR: namespace directory does not exist ($NS)"; exit 1; }

# Idempotent: disable first (for disk swaps), then write device_path and re-enable
# (device_path is not writable while enabled)
echo 0 > "$NS/enable" 2>/dev/null || true
echo -n "$IMG" > "$NS/device_path"
echo 1 > "$NS/enable"
echo "enable OK"
echo "device_path: $(cat "$NS/device_path")"
