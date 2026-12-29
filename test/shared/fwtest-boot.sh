#!/bin/bash
# fwtest-boot.sh - PXE cold boot on an isolated bridge (iPXE → NVMe/TCP TLS → GRUB → kernel → initramfs)
#
# Usage:
#   bash test/shared/fwtest-boot.sh --nqn <subnqn> --secret <DHHC-1:..> --psk <hex> \
#       [--serial FILE] [--pcap FILE] [--timeout 600] [--tap tap0fw]
#   The TRADDR environment variable can specify a storage target address different from next-server
#   (IPv6 is bracketed automatically); it defaults to HOSTIP.
#
# Prerequisites:
#   sudo bash test/shared/fwtest-net.sh setup        (isolated bridge br-fwtest + tap0fw)
#   sudo bash test/shared/fwtest-nvmet-tls.sh setup ... (target-side TLS port)
#   docker available (the dnsmasq container listens on br-fwtest with host networking)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CACHE=$ROOT/.cache
NQN="" SECRET="" PSK=""
SERIAL=$CACHE/fwtest/boot.serial
PCAP=$CACHE/fwtest/boot.pcap
TIMEOUT=${TIMEOUT:-600}
TAP=${TAP:-tap0fw}
BR=${BR:-br-fwtest}
HOSTIP=${HOSTIP:-192.168.81.1}
TRADDR=${TRADDR:-$HOSTIP}
TRSVCID=${TRSVCID:-4421}
MAC=${MAC:-52:54:00:81:00:01}
HOSTNQN=${HOSTNQN:-nqn.2026-12.com.hexchora:host.default}
# Optional snaplen: set PCAP_MAXLEN=160 to keep only headers + handshake prefix, reducing capture size from hundreds of MB to a few MB
PCAP_MAXLEN=${PCAP_MAXLEN:-}
MAXLEN_OPT=
[ -n "$PCAP_MAXLEN" ] && MAXLEN_OPT=",maxlen=$PCAP_MAXLEN"

while [ $# -gt 0 ]; do
    case "$1" in
    --nqn) NQN=$2; shift 2 ;;
    --secret) SECRET=$2; shift 2 ;;
    --psk) PSK=$2; shift 2 ;;
    --serial) SERIAL=$2; shift 2 ;;
    --pcap) PCAP=$2; shift 2 ;;
    --timeout) TIMEOUT=$2; shift 2 ;;
    --tap) TAP=$2; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done
[ -n "$NQN" ] && [ -n "$SECRET" ] && [ -n "$PSK" ] || {
    echo "Usage: $0 --nqn <subnqn> --secret <dhhc> --psk <hex>" >&2; exit 1
}

mkdir -p "$CACHE/fwtest/tftp" "$(dirname "$SERIAL")" "$(dirname "$PCAP")"
cp -f "$ROOT/dist/pxe-uefi/snponly.efi" "$CACHE/fwtest/tftp/snponly.efi"

TRADDR=${TRADDR#[}
TRADDR=${TRADDR%]}
case "$TRADDR" in
*:*) URI_HOST="[${TRADDR}]" ;;
*) URI_HOST=$TRADDR ;;
esac

cat > "$CACHE/fwtest/tftp/boot.ipxe" <<EOF
#!ipxe
set hostnqn ${HOSTNQN}
set root-path nvme://${URI_HOST}:${TRSVCID}/${NQN}?secret=${SECRET}&tls_psk=${PSK}&tls_trsvcid=${TRSVCID}
echo Booting SAN target ${URI_HOST}:${TRSVCID}/${NQN}
sanboot \${root-path} || goto failed
:failed
echo SANBOOT FAILED
shell
EOF

cat > "$CACHE/fwtest/dnsmasq.conf" <<EOF
# No DNS needed: host port 53 may be occupied by the system resolver; validation only does DHCP+TFTP
port=0
interface=${BR}
bind-interfaces
dhcp-range=192.168.81.50,192.168.81.100,255.255.255.0,12h
dhcp-option=3,${HOSTIP}
dhcp-option=6,${HOSTIP}
enable-tftp
tftp-root=/var/tftp
dhcp-match=set:efi64,option:client-arch,7
dhcp-match=set:efi64,option:client-arch,9
dhcp-boot=tag:efi64,snponly.efi
dhcp-userclass=set:ipxe,iPXE
dhcp-boot=tag:ipxe,boot.ipxe
log-dhcp
EOF

ip -br addr show "$BR" | grep -q "${HOSTIP%/*}" || {
    echo "ERROR: bridge $BR ($HOSTIP) does not exist; run sudo bash test/shared/fwtest-net.sh setup first" >&2
    exit 1
}
ip link show "$TAP" >/dev/null 2>&1 || {
    echo "ERROR: $TAP does not exist; run sudo bash test/shared/fwtest-net.sh setup first" >&2
    exit 1
}

CONTAINER=fwtest-dnsmasq
cleanup() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
if ! docker run -d --name "$CONTAINER" --net=host --cap-add NET_ADMIN --cap-add NET_RAW \
    -v "$CACHE/fwtest/dnsmasq.conf:/etc/dnsmasq.conf:ro" \
    -v "$CACHE/fwtest/tftp:/var/tftp:ro" \
    4km3/dnsmasq:latest >/dev/null; then
    echo "ERROR: failed to start dnsmasq container" >&2
    exit 1
fi
sleep 1
if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || echo false)" != "true" ]; then
    echo "ERROR: dnsmasq container $CONTAINER is not running" >&2
    docker logs "$CONTAINER" >&2 2>/dev/null || true
    exit 1
fi
docker ps --filter "name=^/${CONTAINER}$" --format '{{.Names}} {{.Status}}'

VARS=$CACHE/fwtest/OVMF_VARS.fd
[ -f "$VARS" ] || cp /usr/share/OVMF/OVMF_VARS_4M.fd "$VARS"
rm -f "$SERIAL" "$PCAP"
export TMPDIR=$CACHE/fwtest/tmpqemu
mkdir -p "$TMPDIR"

echo "==> PXE cold boot (serial $SERIAL, pcap $PCAP)"
set +e
timeout "$TIMEOUT" qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 2048 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$VARS" \
    -netdev tap,id=net0,ifname="$TAP",script=no,downscript=no \
    -device e1000,netdev=net0,mac="$MAC" \
    -object filter-dump,id=f1,netdev=net0,file="$PCAP"${MAXLEN_OPT} \
    -serial file:"$SERIAL" -display none -monitor none -boot n
rc=$?
set -e

echo "==> QEMU exit code=$rc (124=timeout, expected: system reaches login prompt then timeout terminates it)"
# Fake test credentials must not be echoed to the terminal or logs
SECRET="$SECRET" PSK="$PSK" python3 - "$SERIAL" <<'PYEOF' || true
import os, sys
secret = os.environ.get("SECRET", "")
psk = os.environ.get("PSK", "")
try:
    lines = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
except OSError:
    sys.exit(0)
out = []
for line in lines[-30:]:
    if secret:
        line = line.replace(secret, "[redacted]")
    if psk:
        line = line.replace(psk, "[redacted]")
    out.append(line)
if out:
    sys.stdout.write("\n".join(out) + "\n")
PYEOF
if grep -qE 'login: ' "$SERIAL"; then
    echo "RESULT: LOGIN_PROMPT_REACHED"
else
    echo "RESULT: NO_LOGIN_PROMPT"
fi
