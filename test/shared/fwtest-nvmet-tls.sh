#!/bin/bash
# fwtest-nvmet-tls.sh - local nvmet validation target: DH-HMAC-CHAP host + TLS 1.3 port + PSK
#
# Usage (root):
#   bash test/shared/fwtest-nvmet-tls.sh setup <image> <subsysnqn> <hostnqn> <dhhc-secret> [traddr] [trsvcid] [portid]
#   bash test/shared/fwtest-nvmet-tls.sh teardown <subsysnqn> <hostnqn> <portid>
#   traddr supports IPv4 and IPv6 (bare address or bracketed); addr_adrfam defaults based on
#   whether traddr contains a colon, or set explicitly with ADDR_ADRFAM=ipv4|ipv6.
#
# Design notes:
#   - Port-level addr_tsas=tls1.3 / addr_treq=required: connections must use TLS;
#   - nvmet looks up the PSK from the kernel global .nvme keyring by identity "NVMe0R01 <hostnqn> <subnqn>"
#     (description=identity, payload=raw PSK); no configfs key configuration is used;
#   - The PSK is derived by the control-plane algorithm (HMAC-SHA256(raw DHHC key, "hexchora-nvme-tls-psk-v1")),
#     matching the firmware tls_psk / NBCT tls_psk hex string;
#   - All SECRET/PSK values are fake test credentials and must not be used in production;
#   - PSK/secret values are never written to the terminal or logs;
#   - The host must be listed in allowed_hosts (allow_any_host=0), otherwise the connection is rejected.
set -euo pipefail

SYS=/sys/kernel/config/nvmet
[ "$(id -u)" = 0 ] || { echo "ERROR: must be run as root" >&2; exit 1; }
command -v keyctl >/dev/null || { echo "ERROR: missing keyctl (keyutils)" >&2; exit 1; }

action=${1:?setup|teardown}

psk_from_secret() {
    python3 - "$1" <<'PYEOF'
import base64, hashlib, hmac, sys
secret = sys.argv[1]
raw = base64.b64decode(secret.split(':', 2)[2])[:32]
print(hmac.new(raw, b'hexchora-nvme-tls-psk-v1', hashlib.sha256).hexdigest())
PYEOF
}

# Inject the PMK into the .nvme keyring (ctypes add_key; works in containers and on the host, no libkeyutils needed)
inject_psk() {
    python3 - "$1" "$2" <<'PYEOF'
import ctypes, os, sys
identity, psk_hex, keys_file = sys.argv[1], sys.argv[2], '/proc/keys'
libc = ctypes.CDLL(None, use_errno=True)
SYS_ADD_KEY, SYS_KEYCTL = 248, 250
KEYCTL_UNLINK = 9
keyring = None
for line in open(keys_file, encoding='utf-8', errors='replace'):
    if 'keyring' in line and '.nvme' in line:
        keyring = int(line.split()[0], 16)
        break
if keyring is None:
    sys.exit('ERROR: kernel .nvme keyring not found (modprobe nvme-keyring)')
psk = bytes.fromhex(psk_hex)
if len(psk) != 32:
    sys.exit(f'ERROR: PSK must be 32 bytes, got {len(psk)}')
serial = libc.syscall(SYS_ADD_KEY, b'psk', identity.encode(), psk, len(psk), keyring)
if serial < 0:
    err = ctypes.get_errno()
    sys.exit(f'ERROR: add_key failed: {os.strerror(err)}')
print(f'  PSK key added: serial={serial} identity={identity}')
PYEOF
}

delete_psk() {
    python3 - "$1" <<'PYEOF'
import ctypes, os, sys
identity = sys.argv[1]
libc = ctypes.CDLL(None, use_errno=True)
SYS_ADD_KEY, SYS_KEYCTL = 248, 250
KEYCTL_READ, KEYCTL_UNLINK = 11, 9
keyring = None
for line in open('/proc/keys', encoding='utf-8', errors='replace'):
    if 'keyring' in line and '.nvme' in line:
        keyring = int(line.split()[0], 16)
        break
if keyring is None:
    sys.exit(0)
# Read the serial list from the keyring and DESCRIBE each entry to match the identity
buf = ctypes.create_string_buffer(8192)
n = libc.syscall(SYS_KEYCTL, KEYCTL_READ, keyring, buf, len(buf))
if n < 0:
    sys.exit(0)
import struct
for i in range(0, n, 4):
    serial = struct.unpack('<i', buf.raw[i:i + 4])[0]
    dbuf = ctypes.create_string_buffer(4096)
    m = libc.syscall(SYS_KEYCTL, 6, serial, dbuf, len(dbuf))  # KEYCTL_DESCRIBE
    if m < 0:
        continue
    desc = dbuf.raw[:m].split(b'\x00', 1)[0].decode('utf-8', 'replace').split(';', 4)
    if len(desc) == 5 and desc[4] == identity:
        libc.syscall(SYS_KEYCTL, KEYCTL_UNLINK, serial, keyring)
        print(f'  PSK key removed: serial={serial}')
PYEOF
}

case "$action" in
setup)
    IMG=${2:?image}
    NQN=${3:?subsysnqn}
    HOSTNQN=${4:?hostnqn}
    SECRET=${5:?dhhc-secret}
    TRADDR=${6:-192.168.81.1}
    TRSVCID=${7:-4421}
    PORTID=${8:-3}
    # Accept the URI bracketed form here; the configfs address is bare.
    case "$TRADDR" in
    \[*\]) TRADDR=${TRADDR#[}; TRADDR=${TRADDR%]} ;;
    esac
    if [ -n "${ADDR_ADRFAM:-}" ]; then
        ADRFAM=$ADDR_ADRFAM
    else
        case "$TRADDR" in
        *:*) ADRFAM=ipv6 ;;
        *) ADRFAM=ipv4 ;;
        esac
    fi
    case "$ADRFAM" in
    ipv4|ipv6) ;;
    *) echo "ERROR: ADDR_ADRFAM must be ipv4 or ipv6: $ADRFAM" >&2; exit 1 ;;
    esac
    PSK=$(psk_from_secret "$SECRET")
    echo "==> PSK: derived from fake test credential"

    modprobe nvmet 2>/dev/null || true
    modprobe nvmet_tcp 2>/dev/null || true
    modprobe nvme-keyring 2>/dev/null || modprobe nvme_keyring 2>/dev/null || true
    [ -e "$IMG" ] || { echo "ERROR: image not found: $IMG" >&2; exit 1; }
    [ -d "$SYS/ports/$PORTID" ] && { echo "ERROR: port $PORTID already exists (teardown first)" >&2; exit 1; }

    delete_psk "NVMe0R01 $HOSTNQN $NQN"
    inject_psk "NVMe0R01 $HOSTNQN $NQN" "$PSK"

    # Create the port and write TLS attributes first (addr_tsas is immutable once the port is linked to a subsystem)
    mkdir -p "$SYS/ports/$PORTID"
    echo "$ADRFAM" > "$SYS/ports/$PORTID/addr_adrfam"
    echo tcp > "$SYS/ports/$PORTID/addr_trtype"
    echo -n "$TRADDR" > "$SYS/ports/$PORTID/addr_traddr"
    echo "$TRSVCID" > "$SYS/ports/$PORTID/addr_trsvcid"
    echo tls1.3 > "$SYS/ports/$PORTID/addr_tsas"
    echo required > "$SYS/ports/$PORTID/addr_treq"

    mkdir -p "$SYS/subsystems/$NQN"
    echo 0 > "$SYS/subsystems/$NQN/attr_allow_any_host"
    mkdir -p "$SYS/subsystems/$NQN/namespaces/1"
    echo -n "$IMG" > "$SYS/subsystems/$NQN/namespaces/1/device_path"
    echo 1 > "$SYS/subsystems/$NQN/namespaces/1/enable"

    mkdir -p "$SYS/hosts/$HOSTNQN"
    echo -n "$SECRET" > "$SYS/hosts/$HOSTNQN/dhchap_key"
    echo ffdhe4096 > "$SYS/hosts/$HOSTNQN/dhchap_dhgroup"
    ln -sfn "$SYS/hosts/$HOSTNQN" "$SYS/subsystems/$NQN/allowed_hosts/$HOSTNQN"

    ln -sfn "$SYS/subsystems/$NQN" "$SYS/ports/$PORTID/subsystems/$NQN"

    echo "==> Target ready"
    echo "  port:   $TRADDR:$TRSVCID (${ADRFAM}, tls1.3, treq=required)"
    echo "  subsys: $NQN"
    echo "  host:   $HOSTNQN (allowed_hosts)"
    echo "  image:  $IMG"
    ss -ltnp 2>/dev/null | grep ":$TRSVCID " || true
    ;;
teardown)
    NQN=${2:?subsysnqn}
    HOSTNQN=${3:?hostnqn}
    PORTID=${4:-3}
    rm -f "$SYS/ports/$PORTID/subsystems/$NQN" 2>/dev/null || true
    rm -f "$SYS/subsystems/$NQN/allowed_hosts/$HOSTNQN" 2>/dev/null || true
    [ -d "$SYS/subsystems/$NQN" ] && {
        echo 0 > "$SYS/subsystems/$NQN/namespaces/1/enable" 2>/dev/null || true
        rmdir "$SYS/subsystems/$NQN/namespaces/1" 2>/dev/null || true
        rmdir "$SYS/subsystems/$NQN" 2>/dev/null || true
    }
    rmdir "$SYS/hosts/$HOSTNQN" 2>/dev/null || true
    rmdir "$SYS/ports/$PORTID" 2>/dev/null || true
    delete_psk "NVMe0R01 $HOSTNQN $NQN"
    echo "teardown OK"
    ;;
*)
    echo "Usage: $0 setup|teardown ..." >&2
    exit 1
    ;;
esac
