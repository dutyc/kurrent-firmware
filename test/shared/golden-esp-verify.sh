#!/bin/bash
# golden-esp-verify.sh - verify the golden image's 4K ESP contents (512-byte logical sectors + partition-offset loop; vfat reads correctly)
# Usage: sudo bash golden-esp-verify.sh <raw-img>
# Notes: the kernel vfat driver reads a 4K-BPB FAT on a loop device with 4096-byte logical sectors as an
#        empty directory (directory block-number bug), so mount with 512-byte logical sectors and a byte offset.
set -euo pipefail

IMG=${1:?Usage: golden-esp-verify.sh <raw-img>}
MNT=/mnt/golden-vm
# p1 byte range (4K GPT): offset 256*4096=1048576, size 512M=536870912
OFF=1048576
LIM=536870912

[ "$(id -u)" = 0 ] || { echo "ERROR: must be run as root"; exit 1; }
VLOOP=""
trap 'umount "$MNT/efi" 2>/dev/null; [ -n "$VLOOP" ] && losetup -d "$VLOOP" 2>/dev/null; true' EXIT

VLOOP=$(losetup --find --show -o "$OFF" --sizelimit "$LIM" "$IMG")
sleep 1
mkdir -p "$MNT/efi"
mount -t vfat -o ro "$VLOOP" "$MNT/efi"

echo "=== ESP file list ==="
ls -la "$MNT/efi" "$MNT/efi/EFI/BOOT"
echo "=== grub.cfg ==="
cat "$MNT/efi/EFI/BOOT/grub.cfg"
echo "=== Verification complete ==="
