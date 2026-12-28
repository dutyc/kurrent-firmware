#!/usr/bin/env bash
# Run the iPXE firmware image self-tests (tests.efi) under QEMU + OVMF and
# require the serial log to report a successful completion.
#
# Usage: bash test/shared/run-fw-selftests.sh <tests.efi>
#
# Environment overrides:
#   QEMU_BIN, OVMF_CODE, OVMF_VARS_TEMPLATE, TIMEOUT (seconds, default 240)
set -euo pipefail

usage() {
    echo "usage: $(basename "$0") <tests.efi>" >&2
    exit 2
}

[ "$#" -eq 1 ] || usage
EFI=$1
[ -f "$EFI" ] || { echo "ERROR: tests.efi not found: $EFI" >&2; exit 1; }

QEMU_BIN=${QEMU_BIN:-qemu-system-x86_64}
TIMEOUT=${TIMEOUT:-240}
command -v "$QEMU_BIN" >/dev/null || {
    echo "ERROR: $QEMU_BIN not found" >&2
    exit 1
}

# Resolve only unset OVMF paths; an explicit user value is never overwritten.
if [ -z "${OVMF_CODE:-}" ] && [ -z "${OVMF_VARS_TEMPLATE:-}" ]; then
    for pair in \
        "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd" \
        "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd" \
        "/usr/share/edk2/ovmf/OVMF_CODE.fd:/usr/share/edk2/ovmf/OVMF_VARS.fd"; do
        code=${pair%%:*}
        vars=${pair#*:}
        if [ -f "$code" ] && [ -f "$vars" ]; then
            OVMF_CODE=$code
            OVMF_VARS_TEMPLATE=$vars
            break
        fi
    done
else
    if [ -z "${OVMF_CODE:-}" ]; then
        vars_dir=$(dirname "$OVMF_VARS_TEMPLATE")
        for cand in "$vars_dir/OVMF_CODE_4M.fd" "$vars_dir/OVMF_CODE.fd" \
            /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
            /usr/share/edk2/ovmf/OVMF_CODE.fd; do
            if [ -f "$cand" ]; then
                OVMF_CODE=$cand
                break
            fi
        done
    fi
    if [ -z "${OVMF_VARS_TEMPLATE:-}" ]; then
        code_dir=$(dirname "$OVMF_CODE")
        for cand in "$code_dir/OVMF_VARS_4M.fd" "$code_dir/OVMF_VARS.fd" \
            /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd \
            /usr/share/edk2/ovmf/OVMF_VARS.fd; do
            if [ -f "$cand" ]; then
                OVMF_VARS_TEMPLATE=$cand
                break
            fi
        done
    fi
fi
[ -n "${OVMF_CODE:-}" ] && [ -f "$OVMF_CODE" ] || {
    echo "ERROR: OVMF code firmware not found (set OVMF_CODE)" >&2
    exit 1
}
[ -n "${OVMF_VARS_TEMPLATE:-}" ] && [ -f "$OVMF_VARS_TEMPLATE" ] || {
    echo "ERROR: OVMF vars template not found (set OVMF_VARS_TEMPLATE)" >&2
    exit 1
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/run-fw-selftests.XXXXXX")
QEMU_PID=""
cleanup() {
    if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS_TEMPLATE" "$WORK/OVMF_VARS.fd"
SERIAL=$WORK/serial.log
QEMU_LOG=$WORK/qemu.log

"$QEMU_BIN" -nodefaults -no-reboot -display none -monitor none \
    -serial file:"$SERIAL" \
    -machine q35,accel=tcg -cpu max -m 512 \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$WORK/OVMF_VARS.fd" \
    -drive "file=fat:rw:$WORK/esp,format=raw,media=disk,cache=unsafe" \
    >"$QEMU_LOG" 2>&1 &
QEMU_PID=$!

deadline=$((SECONDS + TIMEOUT))
while [ "$SECONDS" -lt "$deadline" ]; do
    if grep -qE 'OK: all [0-9]+ tests passed|FAILURE:' "$SERIAL" 2>/dev/null; then
        break
    fi
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        break
    fi
    sleep 0.5
done

if ! grep -qE 'Starting .* self-tests' "$SERIAL" 2>/dev/null; then
    echo "ERROR: firmware self-tests did not start within ${TIMEOUT}s" >&2
    if [ -s "$SERIAL" ]; then
        echo "--- serial log (tail) ---" >&2
        tail -n 40 "$SERIAL" >&2
    fi
    if [ -s "$QEMU_LOG" ]; then
        echo "--- QEMU log ---" >&2
        cat "$QEMU_LOG" >&2
    fi
    exit 1
fi
if grep -q 'FAILURE:' "$SERIAL"; then
    echo "ERROR: firmware self-tests reported failures" >&2
    grep 'FAILURE:' "$SERIAL" >&2
    exit 1
fi
if ! grep -qE 'OK: all [0-9]+ tests passed' "$SERIAL"; then
    echo "ERROR: firmware self-tests did not report a successful summary" >&2
    tail -n 40 "$SERIAL" >&2
    exit 1
fi

grep -E 'Starting .* self-tests|OK: all [0-9]+ tests passed' "$SERIAL"
echo "firmware self-tests: OK"
