#!/usr/bin/env bash
# build-sb.sh controller address validation, placeholder rendering and manifest
# checks. The iPXE compile is stubbed; sbsign/sbverify/openssl and the sbenroll
# generator run unmodified against a generated minimal PE32+ image.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/test-secureboot-build.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

fail=0
pass() { echo "PASS: $*"; }
bad() { echo "FAIL: $*" >&2; fail=1; }

for tool in sbsign sbverify sbvarsign openssl python3; do
    command -v "$tool" >/dev/null || {
        echo "ERROR: $tool is required for real Secure Boot build tests" >&2
        exit 1
    }
done

stub=$TMP/bin
mkdir -p "$stub" "$TMP/src/.git" "$TMP/src/src/include/ipxe"
cat > "$stub/git" <<'EOF2'
#!/bin/sh
case " $* " in
*" remote get-url origin "*) echo "https://github.com/ipxe/ipxe.git" ;;
esac
exit 0
EOF2
cat > "$stub/make" <<'EOF2'
#!/bin/sh
[ -n "${MAKE_LOG:-}" ] && echo "$*" >> "$MAKE_LOG"
for a in "$@"; do
    case "$a" in
    bin-x86_64-efi/*.efi)
        mkdir -p "$(dirname "$a")"
        python3 - "$a" <<'PY'
import struct, sys

out = sys.argv[1]
dos = bytearray(0x80)
dos[0:2] = b"MZ"
struct.pack_into("<I", dos, 0x3c, 0x80)
coff = struct.pack("<HHIIIHH", 0x8664, 1, 0, 0, 0, 0xf0, 0x0022)
opt = bytearray(0xf0)
struct.pack_into("<HBBIII", opt, 0, 0x20b, 0, 0, 0x200, 0x200, 0)
struct.pack_into("<II", opt, 16, 0x1000, 0x1000)
struct.pack_into("<Q", opt, 24, 0x140000000)
struct.pack_into("<II", opt, 32, 0x1000, 0x200)
struct.pack_into("<HHHHHH", opt, 40, 0, 0, 0, 0, 6, 0)
struct.pack_into("<I", opt, 52, 0)
struct.pack_into("<III", opt, 56, 0x2000, 0x200, 0)
struct.pack_into("<HH", opt, 68, 10, 0)
struct.pack_into("<QQQQ", opt, 72, 0x100000, 0x1000, 0x100000, 0x1000)
struct.pack_into("<II", opt, 104, 0, 16)
sec = struct.pack("<8sIIIIIIHHI", b".text\0\0\0", 0x200, 0x1000, 0x200, 0x200, 0, 0, 0, 0, 0x60000020)
hdr = bytes(dos) + b"PE\0\0" + coff + bytes(opt) + sec
open(out, "wb").write(hdr.ljust(0x200, b"\0") + b"\xc3" * 0x200)
PY
        ;;
    esac
done
exit 0
EOF2
chmod 755 "$stub/git" "$stub/make"

openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP/ca.key" -out "$TMP/ca.crt" -days 1 \
    -subj "/CN=Fake Test Artifact Signer" \
    -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
for name in pk kek ms; do
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$TMP/$name.key" -out "$TMP/$name.crt" -days 1 \
        -subj "/CN=Fake Test ${name^^}" \
        -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
done

run_build() { # [VAR=value ...]
    MAKE_LOG="$TMP/make.log"
    : > "$MAKE_LOG"
    PATH="$stub:$PATH" \
        KURRENT_SB_SRC_DIR="$TMP/src" \
        KURRENT_SB_OUT_DIR="$TMP/out" \
        KURRENT_SB_ALLOW_CUSTOM_OUT=1 \
        SB_KEY="$TMP/ca.key" SB_CERT="$TMP/ca.crt" \
        BOOT_CA_CERT="$TMP/ca.crt" \
        BOOT_HTTPS_PORT=4443 JOBS=1 \
        env "$@" bash "$ROOT/build/build-sb.sh" > "$TMP/build.log" 2>&1
}

manifest_get() {
    python3 - "$TMP/out/manifest.json" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    print(json.load(fh)[sys.argv[2]])
PY
}

assert_fixed() { # value bare host
    local value=$1 bare=$2 host=$3
    if run_build CONTROLLER_IP="$value"; then
        pass "build-sb accepts $value"
    else
        bad "build-sb rejected valid CONTROLLER_IP=$value"
        cat "$TMP/build.log" >&2
        return
    fi
    local cfg=$TMP/src/src/embed/secureboot/sb-boot.ipxe.cfg
    if grep -Fxq "set controller_ip $bare" "$cfg" &&
       grep -Fxq "set controller_uri_host $host" "$cfg" &&
       grep -Fq 'set https-url https://${controller_uri_host}:${https-port}/' "$cfg" &&
       grep -Fq 'set storager-ip ${controller_ip}' "$cfg" &&
       grep -Fq 'set storager-uri-host ${controller_uri_host}' "$cfg" &&
       ! grep -Fq '@CONTROLLER' "$cfg"; then
        pass "build-sb renders bare/storager and bracketed/URL forms for $value"
    else
        bad "rendered sb-boot.ipxe.cfg is wrong for $value"
        sed -n '1,30p' "$cfg" >&2
    fi
    if [ "$(manifest_get controller)" = "$bare" ] &&
       [ "$(manifest_get controller_url_host)" = "$host" ] &&
       [ "$(manifest_get controller_source)" = "fixed" ] &&
       [ "$(manifest_get tofu)" = "False" ]; then
        pass "manifest records normalized controller for $value"
    else
        bad "manifest controller fields are wrong for $value"
        cat "$TMP/out/manifest.json" >&2
    fi
}

assert_fixed "2001:0db8::1" "2001:db8::1" "[2001:db8::1]"
assert_fixed "192.0.2.10" "192.0.2.10" "192.0.2.10"

if run_build; then
    pass "build-sb accepts unset CONTROLLER_IP"
else
    bad "build-sb rejected unset CONTROLLER_IP"
    cat "$TMP/build.log" >&2
fi
cfg=$TMP/src/src/embed/secureboot/sb-boot.ipxe.cfg
if grep -Fxq 'set controller_ip ${next-server}' "$cfg" &&
   grep -Fxq 'set controller_uri_host ${next-server}' "$cfg" &&
   [ "$(manifest_get controller)" = '${next-server}' ] &&
   [ "$(manifest_get controller_url_host)" = '${next-server}' ] &&
   [ "$(manifest_get controller_source)" = "dhcp" ]; then
    pass "unset CONTROLLER_IP keeps DHCP next-server default"
else
    bad "unset CONTROLLER_IP no longer defaults to next-server"
    cat "$TMP/out/manifest.json" >&2
fi

if ! grep -Fq '=${mac}' "$cfg" &&
   ! grep -Eq 'mac=\$\{mac\}' "$cfg" &&
   grep -Fq 'devices/report?mac=${netX/mac}' "$cfg" &&
   grep -Fq 'devices/challenge?mac=${netX/mac}' "$cfg" &&
   grep -Fq 'boot-vars?mac=${netX/mac}' "$cfg" &&
   grep -Fq 'isset ${hostname} && set initiator-iqn ${base-iqn}:${hostname} || set initiator-iqn ${base-iqn}:${netX/mac}' "$cfg"; then
    pass "sb-boot uses netX/mac consistently and keeps hostname optional"
else
    bad 'sb-boot identity still contains bare ${mac}'
    grep -n 'mac' "$cfg" >&2
fi

for value in "192.0.2.0/24" "fe80::1%eth0" "::ffff:192.0.2.1" \
             "fe80::1" "169.254.1.1" "::" "ff02::1" "127.0.0.1" "not-an-ip"; do
    if run_build CONTROLLER_IP="$value"; then
        bad "build-sb accepted invalid CONTROLLER_IP=$value"
    elif [ -s "$TMP/make.log" ]; then
        bad "build-sb invoked the build for invalid CONTROLLER_IP=$value"
    elif grep -Fq 'CONTROLLER_IP' "$TMP/build.log"; then
        pass "build-sb rejects invalid CONTROLLER_IP=$value before building"
    else
        bad "build-sb failed without a CONTROLLER_IP diagnostic for $value"
        cat "$TMP/build.log" >&2
    fi
done

if bash "$ROOT/tools/verify-sb.sh" "$TMP/ca.crt" "$TMP/out" "$TMP/ca.crt"; then
    pass "tools/verify-sb.sh accepts the signed build output"
else
    bad "tools/verify-sb.sh rejected the signed build output"
fi

if run_build \
    SB_PK_KEY="$TMP/pk.key" SB_PK_CERT="$TMP/pk.crt" \
    SB_KEK_KEY="$TMP/kek.key" SB_KEK_CERT="$TMP/kek.crt" \
    SB_MS_UEFI_CA_CERT="$TMP/ms.crt"; then
    header=$TMP/src/src/include/ipxe/sbenroll_data.h
    if grep -Fq '#define SBENROLL_ENROLL_DATA 1' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_pk_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_kek_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_auth[]' "$header"; then
        pass "build-sb generates the PK/KEK/db enrollment header"
    else
        bad "build-sb enrollment header is incomplete"
        sed -n '1,12p' "$header" >&2
    fi
else
    bad "build-sb failed with PK/KEK enrollment certificates"
    cat "$TMP/build.log" >&2
fi

if [ "$fail" -eq 0 ]; then
    echo "test-secureboot-build: OK"
else
    exit 1
fi
