#!/usr/bin/env bash
# Build the attestation self-test firmware (ak-test.ipxe embedded) from the
# pinned upstream baseline plus patches/ in a temporary worktree and deploy it
# to diag/tmp/EFI/BOOT/BOOTX64.EFI.
#
# Usage: bash test/manual/ak/build-firmware.sh [--rsa-ak]
#
#   --rsa-ak   select the RSA-2048 AK branch when creating the key
#              (efi_tpm2_create_primary(1, ...) instead of (0, ...)).
#              swtpm requires the mandatory NIST P-256 curve to stay
#              enabled, so its profile cannot refuse ECC creation; this
#              temporary build drives the same persistent-key creation,
#              akpub and quote code on swtpm through the RSA template.
#
# Prerequisites: .cache/ipxe-upstream exists (run build/build.sh once).
set -e

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
CACHE=$ROOT/.cache/ipxe-upstream
ESP=$ROOT/diag/tmp/EFI/BOOT
RSA_AK=0

while [ $# -gt 0 ]; do
    case "$1" in
    --rsa-ak) RSA_AK=1; shift ;;
    *) echo "usage: $0 [--rsa-ak]" >&2; exit 1 ;;
    esac
done

[ -d "$CACHE/.git" ] || {
    echo "ERROR: $CACHE is missing; run build/build.sh first" >&2
    exit 1
}
command -v make >/dev/null || {
    echo "ERROR: make is required" >&2
    exit 1
}

mkdir -p "$ROOT/.local/tmp"
WORK=$(mktemp -d "$ROOT/.local/tmp/ak-firmware.XXXXXX")
cleanup() {
    git -C "$CACHE" worktree remove --force "$WORK/tree" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

git -C "$CACHE" worktree add --detach "$WORK/tree" HEAD >/dev/null
cd "$WORK/tree"
for patch in "$ROOT"/patches/*.patch; do
    git apply "$patch"
done
cp "$ROOT/test/manual/ak/ak-test.ipxe" src/ak-test.ipxe

if [ "$RSA_AK" = 1 ]; then
    python3 - src/interface/efi/efi_tpm2.c <<'PY'
import sys
path = sys.argv[1]
src = open(path, encoding="utf-8").read()
old = "efi_tpm2_create_primary ( 0, &handle )"
new = "efi_tpm2_create_primary ( 1, &handle )"
if src.count(old) != 1:
    sys.exit("unexpected efi_tpm2_create_primary call sites")
open(path, "w", encoding="utf-8").write(src.replace(old, new, 1))
PY
fi

rm -f src/bin-x86_64-efi/ipxe.efi
make -C src bin-x86_64-efi/ipxe.efi EMBED=ak-test.ipxe -j"$(nproc)"
mkdir -p "$ESP"
cp src/bin-x86_64-efi/ipxe.efi "$ESP/BOOTX64.EFI"
echo "==> deployed $ESP/BOOTX64.EFI"
