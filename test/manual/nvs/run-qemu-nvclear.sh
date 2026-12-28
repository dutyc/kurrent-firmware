#!/usr/bin/env bash
# nvclear acceptance: three QEMU/OVMF rounds on one OVMF_VARS.fd, with
# test/manual/nvs/nvs-clear.ipxe embedded in the firmware.
#
#   round 1: store server-fingerprint / trust, read back
#   round 2: read back (round 1 persisted) -> nvclear -> read back (empty)
#   round 3: boots with none of the two present -> the clear reached
#            storage; a surviving setting would re-enter the clear branch
#
# Verdict: round 3 must show [PHASE1 SET] and must not show [PHASE2 BEFORE].
#
# Why this can fail: nvo_save() used to call nvs_write(..., 0) for a
# zero-length options block, and nvs_write() is a while(len) loop that
# performs no device write at all for a zero length -- so "delete the last
# option" saved nothing and the previous (non-empty) block stayed in the
# EFI variable, resurrecting those settings on the next boot.  Patch 0006
# makes nvo_save() issue a zero-length write in that case (which the EFI
# backend implements as a variable deletion).
#
# Output: diag/nvs-boot{1,2,3}.serial, diag/nvs-build.log
# Run outside the sandbox (requires /dev/kvm).
set -e

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
. "$ROOT/test/shared/qemu-lib.sh"

D=$DIAG
SRC=$ROOT/.cache/ipxe-upstream/src
ESP=$D/nvs-esp.img
VARS=$D/nvs-vars.fd

[ -d "$SRC" ] || { echo "ERROR: $SRC missing (run build/build.sh first)" >&2; exit 1; }
command -v mcopy >/dev/null && command -v mkfs.vfat >/dev/null || {
        echo "ERROR: mtools / dosfstools missing" >&2; exit 1
}
qemu_require

# Embed the test script (EMBED paths are relative to the iPXE source root)
rm -f "$D/nvs-build.log"
cp "$ROOT/test/manual/nvs/nvs-clear.ipxe" "$SRC/embed/nvs-clear.ipxe"
( cd "$SRC" && rm -f bin-x86_64-efi/ipxe.efi \
  && make bin-x86_64-efi/ipxe.efi EMBED=embed/nvs-clear.ipxe -j"$(nproc)" ) \
  >"$D/nvs-build.log" 2>&1

# FAT16 ESP, matching the other diag images
rm -f "$ESP"
dd if=/dev/zero of="$ESP" bs=1M count=16 status=none
mkfs.vfat -F 16 -n NVSTEST "$ESP" >/dev/null
mmd -i "$ESP" ::/EFI ::/EFI/BOOT
mcopy -i "$ESP" "$SRC/bin-x86_64-efi/ipxe.efi" ::/EFI/BOOT/BOOTX64.EFI

# Clean NVRAM, shared by all three rounds
qemu_reset_vars "$VARS"

qemu_std_args "$VARS" 2048
for n in 1 2 3; do
        LOG=$D/nvs-boot$n.serial
        rm -f "$LOG"
        set +e
        timeout 45 qemu-system-x86_64 \
          "${QEMU_STD[@]}" \
          -drive file="$ESP",format=raw,if=none,id=esp \
          -device ide-hd,drive=esp,bus=ide.0 \
          -serial file:"$LOG" \
          -boot order=c,menu=off -display none -monitor none 2>/dev/null
        rc=$?
        set -e
        case "$rc" in
        0|124) ;;
        *) echo "ERROR: round $n QEMU exited with status $rc" >&2; exit 1 ;;
        esac
        [ -f "$LOG" ] || {
                echo "ERROR: round $n serial log missing: $LOG" >&2
                exit 1
        }
        grep -qa "NVS TEST BEGIN" "$LOG" && grep -qa "NVS TEST END" "$LOG" || {
                echo "ERROR: round $n serial log has no test markers" >&2
                exit 1
        }
        case "$n" in
        1) grep -qa "PHASE1 SET" "$LOG" || {
                echo "ERROR: round 1 did not run the setup phase" >&2; exit 1
        } ;;
        2) grep -qa "PHASE2 BEFORE" "$LOG" && grep -qa "PHASE2 NVCLEAR" "$LOG" || {
                echo "ERROR: round 2 did not run the clear phase" >&2; exit 1
        } ;;
        3) grep -qa "PHASE1 SET" "$LOG" || {
                echo "ERROR: round 3 did not enter the cleared branch" >&2; exit 1
        }
           if grep -qa "PHASE2 BEFORE" "$LOG"; then
                echo "ERROR: round 3 re-entered the clear branch" >&2; exit 1
           fi ;;
        esac
        echo "########## round $n ##########"
        sed -n '/NVS TEST BEGIN/,/NVS TEST END/p' "$LOG" | tr -d '\r'
done

echo
if grep -qa "PHASE2 BEFORE" "$D/nvs-boot3.serial"; then
        echo "FAIL: round 3 re-entered the clear branch -- a setting survived"
        exit 1
fi
grep -qa "PHASE1 SET" "$D/nvs-boot3.serial" || {
        echo "FAIL: round 3 log is not as expected"; exit 1
}
echo "PASS: all three settings were gone at the start of round 3"
