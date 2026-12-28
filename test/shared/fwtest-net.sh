#!/bin/bash
# fwtest-net.sh - isolated validation bridge (br-fwtest + tap0fw) for PXE cold boot
#
# Usage: sudo bash test/shared/fwtest-net.sh setup|teardown
# Notes: isolated 192.168.81.0/24, does not collide with production br0 (192.168.80.0/24);
#        the tap is owned by the calling user so QEMU can attach without root.
set -euo pipefail

BR=${BR:-br-fwtest}
TAP=${TAP:-tap0fw}
HOST_CIDR=${HOST_CIDR:-192.168.81.1/24}
OWNER=${SUDO_USER:-${OWNER:-lecreate}}

[ "$(id -u)" = 0 ] || { echo "ERROR: must be run as root" >&2; exit 1; }

case "${1:-}" in
setup)
    ip link add "$BR" type bridge 2>/dev/null || true
    ip addr add "$HOST_CIDR" dev "$BR" 2>/dev/null || true
    ip link set "$BR" up

    ip link del "$TAP" 2>/dev/null || true
    sleep 1
    ip tuntap add mode tap dev "$TAP" user "$OWNER"
    ip link set "$TAP" master "$BR"
    ip link set "$TAP" up

    ip -br addr show "$BR"
    ip -br link show "$TAP"
    ;;
teardown)
    ip link del "$TAP" 2>/dev/null || true
    ip link del "$BR" 2>/dev/null || true
    echo "teardown OK"
    ;;
*)
    echo "Usage: $0 setup|teardown" >&2
    exit 1
    ;;
esac
