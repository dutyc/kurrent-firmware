#!/usr/bin/env bash
# Run one QEMU round of the TPM attestation self-test:
#   round 1: fresh swtpm state -> akgen creates the key, akpub, ekpub and
#            quote work; ekpub reports a 64-hex EK fingerprint (and the EK
#            certificate fingerprint only when one is present)
#   round 2: same swtpm state -> akgen reuses the key, ak-name and the EK
#            public fingerprint are unchanged
#
# The two rounds MUST share diag/ak/swtpm and diag/OVMF_VARS-ak.fd.
# Round 1 deletes both first, so it must always run before round 2.
#
# Usage: bash test/manual/ak/run-qemu-ak.sh <1|2> [--no-tpm] [--ek-cert]
#        [--rsa-ak]
#
#   --no-tpm       run without a TPM device: akgen/akpub/ekpub/quote must
#                  fail without crashing and the script must still finish.
#   --ek-cert      on round 1, provision the swtpm state with a fake test
#                  EK certificate (swtpm_setup --create-ek-cert) so the
#                  positive ek-cert-fingerprint path is covered; pass the
#                  same flag to round 2 if it follows such a round 1.
#   --rsa-ak       use the test firmware built with build-firmware.sh
#                  --rsa-ak (RSA-2048 AK selection instead of ECC); the
#                  verifier asserts ak-type=rsa2048 and an RSASSA signature.
#   --clean-nvram  regenerate the OVMF variable store from OVMF_VARS
#                  before booting (the swtpm state is kept), so that an
#                  unchanged AK proves TPM NV persistence.
#   --log PATH     serial log path (default diag/ak/round<round>[-notpm].log)
#
# The generated CA key/certificate under diag/ak/ekca are test-only
# material and stay outside the repository.
#
# Prerequisites:
#   build and deploy the firmware with test/manual/ak/ak-test.ipxe:
#     bash test/manual/ak/build-firmware.sh [--rsa-ak]
#
#   swtpm: set SWTPM to the swtpm binary and, if it is a user-level
#   unpack, SWTPM_LIBDIR to the library directory.
#
# Output: diag/ak/round<round>[-notpm].log  (serial console)
# Run outside the sandbox (requires /dev/kvm).
set -e

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
. "$ROOT/test/shared/qemu-lib.sh"

D=$DIAG
AKD=$D/ak
STATE=$AKD/swtpm
VARS=$D/OVMF_VARS-ak.fd
OVMF_VARS=${OVMF_VARS:-$OVMF_VARS_TEMPLATE}
SWTPM=${SWTPM:-swtpm}
SWTPM_LIBDIR=${SWTPM_LIBDIR:-}
ESP=$D/tmp
ROUND="" MODE=--tpm CLEAN_NVRAM=0 LOG="" EK_CERT=0 RSA_AK=0

while [ $# -gt 0 ]; do
    case "$1" in
    1|2|3) ROUND=$1; shift ;;
    --no-tpm) MODE=--no-tpm; shift ;;
    --ek-cert) EK_CERT=1; shift ;;
    --rsa-ak) RSA_AK=1; shift ;;
    --clean-nvram) CLEAN_NVRAM=1; shift ;;
    --log) LOG=$2; shift 2 ;;
    *) echo "usage: $0 <1|2|3> [--no-tpm] [--ek-cert] [--rsa-ak] [--clean-nvram] [--log PATH]" >&2; exit 1 ;;
    esac
done
[ -n "$ROUND" ] || { echo "usage: $0 <1|2|3> [--no-tpm] [--ek-cert] [--rsa-ak] [--clean-nvram] [--log PATH]" >&2; exit 1; }
if [ "$MODE" = --no-tpm ] && [ "$EK_CERT" = 1 ]; then
    echo "ERROR: --ek-cert cannot be combined with --no-tpm" >&2
    exit 1
fi
if [ "$MODE" = --no-tpm ] && [ "$RSA_AK" = 1 ]; then
    echo "ERROR: --rsa-ak cannot be combined with --no-tpm" >&2
    exit 1
fi

if [ -z "$LOG" ]; then
    if [ "$MODE" = --no-tpm ]; then
        LOG=$AKD/round$ROUND-notpm.log
    else
        LOG=$AKD/round$ROUND.log
    fi
fi

mkdir -p "$AKD"
AKD=$(cd "$AKD" && pwd)
STATE=$AKD/swtpm
qemu_require

# Provision a fake test EK certificate into fresh swtpm state
provision_ek_cert() { # $1 state dir
    local ca=$AKD/ekca
    command -v swtpm_setup >/dev/null || {
        echo "ERROR: --ek-cert requires swtpm_setup" >&2
        exit 1
    }
    command -v openssl >/dev/null || {
        echo "ERROR: --ek-cert requires openssl" >&2
        exit 1
    }
    rm -rf "$ca"
    mkdir -p "$ca"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$ca/signkey.pem" -out "$ca/issuercert.pem" \
        -days 30 -subj "/CN=hexchora-ak-test-ek-ca" >/dev/null 2>&1
    cat > "$ca/localca.conf" <<EOF
statedir = $ca
signingkey = $ca/signkey.pem
issuercert = $ca/issuercert.pem
certserial = $ca/certserial
EOF
    printf 'rsa_keysize = 2048\n' > "$ca/options"
    cat > "$ca/swtpm_setup.conf" <<EOF
create_certs_tool= /usr/bin/swtpm_localca
create_certs_tool_config = $ca/localca.conf
create_certs_tool_options = $ca/options
EOF
    echo "==> provisioning EK certificate in $1 (fake test CA)"
    mkdir -p "$1"
    swtpm_setup --tpm2 --tpmstate "dir://$1" --create-ek-cert \
        --config "$ca/swtpm_setup.conf" \
        --logfile "$AKD/swtpm-ekcert.log" >/dev/null
}

# Round 1 always starts from clean TPM and NVRAM state
if [ "$ROUND" = 1 ]; then
    rm -rf "$STATE"
    if [ "$EK_CERT" = 1 ]; then
        provision_ek_cert "$STATE"
    fi
fi
if [ "$ROUND" = 1 ] || [ "$CLEAN_NVRAM" = 1 ]; then
    rm -f "$VARS"
fi
qemu_prepare "$ESP" "$VARS" "$OVMF_VARS"

rm -f "$LOG"
TPM_ARGS=()
SWTPM_PID=
cleanup() {
    if [ -n "$SWTPM_PID" ]; then
        kill "$SWTPM_PID" 2>/dev/null || true
        wait "$SWTPM_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

if [ "$MODE" = --tpm ]; then
    mkdir -p "$STATE"
    echo "==> starting swtpm in $STATE"
    if [ -n "$SWTPM_LIBDIR" ]; then
        LD_LIBRARY_PATH=$SWTPM_LIBDIR "$SWTPM" socket \
            --tpm2 --tpmstate "dir=$STATE" \
            --ctrl "type=unixio,path=$STATE/swtpm.sock" \
            --flags not-need-init,startup-clear \
            >>"$AKD/swtpm.log" 2>&1 &
    else
        "$SWTPM" socket \
            --tpm2 --tpmstate "dir=$STATE" \
            --ctrl "type=unixio,path=$STATE/swtpm.sock" \
            --flags not-need-init,startup-clear \
            >>"$AKD/swtpm.log" 2>&1 &
    fi
    SWTPM_PID=$!
    for _ in $(seq 50); do
        [ -S "$STATE/swtpm.sock" ] && break
        sleep 0.1
    done
    [ -S "$STATE/swtpm.sock" ] || {
        echo "ERROR: swtpm socket did not appear" >&2
        exit 1
    }
    TPM_ARGS=(
        -chardev "socket,id=chrtpm,path=$STATE/swtpm.sock"
        -tpmdev "emulator,id=tpm0,chardev=chrtpm"
        -device "tpm-tis,tpmdev=tpm0"
    )
fi

echo "==> QEMU round $ROUND ($MODE), serial $LOG"
qemu_std_args "$VARS" 1024
qemu_fat_args "$ESP"
qemu_net_args 52:54:00:12:34:56
set +e
timeout 120 qemu-system-x86_64 \
  "${QEMU_STD[@]}" \
  "${TPM_ARGS[@]}" \
  "${QEMU_FAT[@]}" \
  "${QEMU_NET[@]}" \
  -serial file:"$LOG" \
  -display none
rc=$?
set -e

echo "==> QEMU exit status $rc"
sed -n '/AK-TEST-BEGIN/,/AK-TEST-DONE/p' "$LOG" | tr -d '\r'

verify_args=()
if [ "$MODE" = --no-tpm ]; then
    verify_args+=(--no-tpm "$LOG")
else
    if [ "$EK_CERT" = 1 ]; then
        verify_args+=(--expect-ek-cert)
    else
        verify_args+=(--no-ek-cert)
    fi
    if [ "$RSA_AK" = 1 ]; then
        verify_args+=(--expect-ak-type rsa2048)
    else
        verify_args+=(--expect-ak-type ecc_p256)
    fi
    verify_args+=("$LOG" \
        00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff)
fi
echo "==> verifying serial log"
python3 "$ROOT/test/manual/ak/verify-ak-quote.py" "${verify_args[@]}"
