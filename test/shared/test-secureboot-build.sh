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
target=
embed=
config=
for a in "$@"; do
    case "$a" in
    bin-x86_64-efi/*.efi) target=$a ;;
    EMBED=*) embed=${a#EMBED=} ;;
    CONFIG=*) config=${a#CONFIG=} ;;
    esac
done
if [ -n "$target" ]; then
    mkdir -p "$(dirname "$target")"
    python3 - "$target" "$embed" "$config" <<'PY'
import struct, sys

out, embed, config = sys.argv[1:]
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
tag = f"{out}|{embed}|{config}".encode()
body = tag[:0x200].ljust(0x200, b"\0")
open(out, "wb").write(hdr.ljust(0x200, b"\0") + body)
PY
fi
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
    export MAKE_LOG="$TMP/make.log"
    : > "$MAKE_LOG"
    PATH="$stub:$PATH" \
        KURRENT_SB_SRC_DIR="$TMP/src" \
        KURRENT_SB_OUT_DIR="$TMP/out" \
        KURRENT_SB_ALLOW_CUSTOM_OUT=1 \
        SB_KEY="$TMP/ca.key" SB_CERT="$TMP/ca.crt" \
        BOOT_CA_CERT="$TMP/ca.crt" \
        BOOT_HTTPS_PORT=4443 JOBS=1 \
        env -u CONTROLLER_IP -u KURRENT_SB_NO_CONSOLE_SHELL \
        -u KURRENT_SB_TARGET -u SB_PK_KEY -u SB_PK_CERT \
        -u SB_KEK_KEY -u SB_KEK_CERT -u SB_MS_UEFI_CA_CERT \
        -u SB_OWNER_GUID \
        "$@" bash "$ROOT/build/build-sb.sh" > "$TMP/build.log" 2>&1
}

manifest_get() {
    python3 - "$TMP/out/manifest.json" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    value = json.load(fh)
for key in sys.argv[2].split("."):
    value = value[key]
print(json.dumps(value, sort_keys=True) if isinstance(value, dict) else value)
PY
}

assert_fixed() { # value bare host family
    local value=$1 bare=$2 host=$3 family=$4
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
       grep -Fxq "set controller_adrfam $family" "$cfg" &&
       grep -Fxq 'goto controller-ready' "$cfg" &&
       grep -Fq 'set https-url https://${controller_uri_host}:${https-port}/' "$cfg" &&
       grep -Fq 'isset ${storager-ip} || set storager-ip ${controller_ip}' "$cfg" &&
       grep -Fq 'set data-plane-v4-check:ipv4 ${storager-ip} && goto data-plane-ipv4 ||' "$cfg" &&
       grep -Fq 'set data-plane-v6-check:ipv6 ${storager-ip} && goto data-plane-ipv6 ||' "$cfg" &&
       grep -Fq 'set storager-uri-host [${storager-ip}]' "$cfg" &&
       grep -Fxq 'set data-plane-adrfam ipv4' "$cfg" &&
       grep -Fxq 'set data-plane-adrfam ipv6' "$cfg" &&
       grep -Fxq 'goto no-data-plane' "$cfg" &&
       ! grep -Fq '@CONTROLLER' "$cfg"; then
        pass "build-sb renders bare/storager and bracketed/URL forms for $value"
    else
        bad "rendered sb-boot.ipxe.cfg is wrong for $value"
        sed -n '1,40p' "$cfg" >&2
    fi
    if [ "$(manifest_get controller)" = "$bare" ] &&
       [ "$(manifest_get controller_url_host)" = "$host" ] &&
       [ "$(manifest_get controller_source)" = "fixed" ] &&
       [ "$(manifest_get tofu)" = "False" ] &&
       [ "$(manifest_get boot_https_port)" = "4443" ] &&
       [ "$(manifest_get artifacts.snponly.file)" = "snponly-sb.efi" ] &&
       [ "$(manifest_get artifacts.ipxe.file)" = "ipxe-sb.efi" ] &&
       [ "$(manifest_get noshell_artifacts)" = "{}" ]; then
        pass "manifest records normalized controller and required artifacts for $value"
    else
        bad "manifest controller or artifact fields are wrong for $value"
        cat "$TMP/out/manifest.json" >&2
    fi
}

assert_fixed "2001:0db8::1" "2001:db8::1" "[2001:db8::1]" ipv6
assert_fixed "192.0.2.10" "192.0.2.10" "192.0.2.10" ipv4

if run_build; then
    pass "build-sb accepts unset CONTROLLER_IP"
else
    bad "build-sb rejected unset CONTROLLER_IP"
    cat "$TMP/build.log" >&2
fi
cfg=$TMP/src/src/embed/secureboot/sb-boot.ipxe.cfg
if grep -Fq 'isset ${next-server} && set controller_ip ${next-server} && set controller_uri_host ${next-server} && set controller_adrfam ipv4 && goto controller-primary ||' "$cfg" &&
   grep -Fq 'isset ${netX.dhcpv6/bootfile-host} && set controller_ip ${netX.dhcpv6/bootfile-host} && set controller_uri_host ${netX.dhcpv6/bootfile-uri-host} && set controller_adrfam ipv6 && goto controller-ready ||' "$cfg" &&
   grep -Fxq 'goto no-controller' "$cfg" &&
   grep -Fxq ':controller-primary' "$cfg" &&
   grep -Fq 'set alt-controller-ip ${netX.dhcpv6/bootfile-host}' "$cfg" &&
   grep -Fxq ':controller-ready' "$cfg" &&
   grep -Fxq ':phase-retry' "$cfg" &&
   grep -Fq 'chain --autofree ${https-url}boot/phase || goto phase-retry' "$cfg" &&
   grep -Fxq 'isset ${netX.dhcpv6/bootfile-host} && goto phase-alternate ||' "$cfg" &&
   grep -Fxq 'ifconf -c ipv6 --timeout 3500 || goto phase-reopen' "$cfg" &&
   grep -Fxq ':phase-alternate' "$cfg" &&
   grep -Fxq ':phase-reopen' "$cfg" &&
   grep -Fxq 'ifopen ||' "$cfg" &&
   grep -Fq 'isset ${alt-controller-ip} || goto phase-done' "$cfg" &&
   grep -Fq 'echo "boot/phase: retrying with DHCPv6 option 59 controller"' "$cfg" &&
   grep -Fxq ':retry' "$cfg" &&
   grep -Fxq 'iseq ${boot-vars-retry} 1 && goto bootvars ||' "$cfg" &&
   grep -Fxq 'goto challenge' "$cfg" &&
   grep -Fxq 'isset ${storager-ip} || set storager-ip ${controller_ip}' "$cfg" &&
   grep -Fxq 'set data-plane-v4-check:ipv4 ${storager-ip} && goto data-plane-ipv4 ||' "$cfg" &&
   grep -Fxq 'set data-plane-v6-check:ipv6 ${storager-ip} && goto data-plane-ipv6 ||' "$cfg" &&
   grep -Fxq 'set storager-uri-host ${storager-ip}' "$cfg" &&
   grep -Fxq 'set storager-uri-host [${storager-ip}]' "$cfg" &&
   grep -Fxq 'set data-plane-adrfam ipv4' "$cfg" &&
   grep -Fxq 'set data-plane-adrfam ipv6' "$cfg" &&
   grep -Fxq ':no-data-plane' "$cfg" &&
   grep -Fxq 'exit 1' "$cfg" &&
   grep -Fxq 'set https-port 4443' "$cfg" &&
   grep -Fq 'set https-url https://${controller_uri_host}:${https-port}/' "$cfg" &&
   grep -Fq 'DHCPv6 option 59 URL: ${netX.dhcpv6/filename}' "$cfg" &&
   grep -Fq 'DHCPv6 bootfile host: ${netX.dhcpv6/bootfile-host}' "$cfg" &&
   ! grep -Fq '@CONTROLLER' "$cfg" &&
   ! grep -Fxq 'set controller_ip ${next-server}' "$cfg" &&
   [ "$(manifest_get controller)" = "None" ] &&
   [ "$(manifest_get controller_url_host)" = "None" ] &&
   [ "$(manifest_get controller_source)" = "dynamic" ] &&
   [ "$(manifest_get artifacts.snponly.file)" = "snponly-sb.efi" ] &&
   [ "$(manifest_get artifacts.ipxe.file)" = "ipxe-sb.efi" ] &&
   [ "$(manifest_get artifacts.snponly.sha256)" = "$(sha256sum "$TMP/out/snponly-sb.efi" | awk '{print $1}')" ] &&
   [ "$(manifest_get artifacts.ipxe.sha256)" = "$(sha256sum "$TMP/out/ipxe-sb.efi" | awk '{print $1}')" ] &&
   [ "$(manifest_get artifacts.snponly.size)" = "$(stat -c '%s' "$TMP/out/snponly-sb.efi")" ] &&
   [ "$(manifest_get artifacts.ipxe.size)" = "$(stat -c '%s' "$TMP/out/ipxe-sb.efi")" ] &&
   [ "$(manifest_get artifacts.snponly.sha256)" != "$(manifest_get artifacts.ipxe.sha256)" ] &&
   [ "$(manifest_get noshell_artifacts)" = "{}" ] &&
   grep -Fq '"controller": null' "$TMP/out/manifest.json" &&
   grep -Fq '"controller_url_host": null' "$TMP/out/manifest.json" &&
   ! grep -Eq '"(artifact|artifact_sha256|artifact_size|noshell_artifact|noshell_artifact_sha256|noshell_artifact_size)"' "$TMP/out/manifest.json" &&
   grep -Eq 'bin-x86_64-efi/snponly\.efi .*EMBED=embed/secureboot/auto\.ipxe,embed/secureboot/sb-boot\.ipxe\.cfg,embed/secureboot/sb-menu\.ipxe' "$TMP/make.log" &&
   grep -Eq 'bin-x86_64-efi/ipxe\.efi .*EMBED=embed/secureboot/auto\.ipxe,embed/secureboot/sb-boot\.ipxe\.cfg,embed/secureboot/sb-menu\.ipxe' "$TMP/make.log" &&
   ! grep -Fq 'CONFIG=noshell' "$TMP/make.log" &&
   [ -f "$TMP/out/snponly-sb.efi" ] && [ -f "$TMP/out/ipxe-sb.efi" ] &&
   [ -f "$TMP/out/pxe-uefi/snponly-sb.efi" ] && [ -f "$TMP/out/pxe-uefi/ipxe-sb.efi" ] &&
   [ -f "$TMP/out/direct-uefi/snponly-sb.efi" ] && [ -f "$TMP/out/direct-uefi/ipxe-sb.efi" ] &&
   grep -Fq 'ifconf --any --timeout 3500 || goto network-failed' "$TMP/src/src/embed/secureboot/auto.ipxe" &&
   ! grep -Fq 'ifconf -c ipv6 --timeout 2000' "$TMP/src/src/embed/secureboot/auto.ipxe"; then
    pass "unset CONTROLLER_IP renders dynamic discovery, both artifacts and the frozen manifest"
else
    bad "unset CONTROLLER_IP dynamic discovery, artifacts or manifest fields are wrong"
    sed -n '1,40p' "$cfg" >&2
    cat "$TMP/out/manifest.json" >&2
    cat "$TMP/make.log" >&2
fi

if ! grep -Fq '=${mac}' "$cfg" &&
   ! grep -Eq 'mac=\$\{mac\}' "$cfg" &&
   grep -Fxq 'set q-mac ${netX/mac}' "$cfg" &&
   grep -Fxq 'set q-net-mac ${netX/mac}' "$cfg" &&
   grep -Fxq 'set q-uuid ${uuid}' "$cfg" &&
   grep -Fxq 'set q-manufacturer ${manufacturer}' "$cfg" &&
   grep -Fxq 'set q-product ${product}' "$cfg" &&
   grep -Fxq 'set q-serial ${serial}' "$cfg" &&
   grep -Fxq 'set q-cpumodel ${cpumodel}' "$cfg" &&
   grep -Fxq 'set q-mem-total ${mem-total}' "$cfg" &&
   grep -Fxq 'set q-mem-type ${mem-type}' "$cfg" &&
   grep -Fxq 'set q-mem-speed ${mem-speed}' "$cfg" &&
   grep -Fxq 'set q-chip ${netX/chip}' "$cfg" &&
   grep -Fxq 'set q-busid ${netX/busid}' "$cfg" &&
   grep -Fxq 'isset ${hostname} && set q-hostname ${hostname} || set q-hostname' "$cfg" &&
   grep -Fq 'devices/report?mac=${q-net-mac:uristring}&uuid=${q-uuid:uristring}&manufacturer=${q-manufacturer:uristring}&product=${q-product:uristring}&serial=${q-serial:uristring}&cpumodel=${q-cpumodel:uristring}&mem-total=${q-mem-total:uristring}&mem-type=${q-mem-type:uristring}&mem-speed=${q-mem-speed:uristring}&chip=${q-chip:uristring}&busid=${q-busid:uristring}' "$cfg" &&
   grep -Fq 'devices/challenge?mac=${q-mac:uristring}' "$cfg" &&
   grep -Fq 'boot-vars?mac=${q-mac:uristring}&hostname=${q-hostname:uristring}&nonce=${q-nonce:uristring}&attestation=${attestation:uristring}' "$cfg" &&
   grep -Fq 'boot-vars?mac=${q-mac:uristring}&hostname=${q-hostname:uristring} ||' "$cfg" &&
   grep -Fq '&sb=${q-sb:uristring}' "$cfg" &&
   grep -Fq '&ak_public=${q-ak-public:uristring}&ak_name=${q-ak-name:uristring}&ak_type=${q-ak-type:uristring}' "$cfg" &&
   grep -Fq '&ek_public_fingerprint=${q-ek-public:uristring}' "$cfg" &&
   grep -Fq '&ek_cert_fingerprint=${q-ek-cert:uristring}' "$cfg" &&
   grep -Fq 'isset ${hostname} && set initiator-iqn ${base-iqn}:${hostname} || set initiator-iqn ${base-iqn}:${netX/mac}' "$cfg"; then
    pass "sb-boot uses q-* snapshots, :uristring and netX/mac consistently"
else
    bad 'sb-boot identity or URL query encoding is wrong'
    grep -n 'mac=\|q-\|uristring' "$cfg" >&2
fi

for value in "192.0.2.0/24" "fe80::1%eth0" "2001:db8::1%eth0" \
             "::ffff:192.0.2.1" "fe80::1" "169.254.1.1" "::" "ff02::1" \
             "127.0.0.1" "224.0.0.1" "255.255.255.255" "not-an-ip"; do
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

if run_build KURRENT_SB_NO_CONSOLE_SHELL=1 CONTROLLER_IP="2001:db8::1"; then
    if [ "$(manifest_get controller)" = "2001:db8::1" ] &&
       [ "$(manifest_get controller_url_host)" = "[2001:db8::1]" ] &&
       [ "$(manifest_get controller_source)" = "fixed" ] &&
       [ "$(manifest_get noshell_artifacts.snponly.file)" = "snponly-sb-noshell.efi" ] &&
       [ "$(manifest_get noshell_artifacts.ipxe.file)" = "ipxe-sb-noshell.efi" ] &&
       [ "$(manifest_get noshell_artifacts.snponly.sha256)" = "$(sha256sum "$TMP/out/snponly-sb-noshell.efi" | awk '{print $1}')" ] &&
       [ "$(manifest_get noshell_artifacts.ipxe.sha256)" = "$(sha256sum "$TMP/out/ipxe-sb-noshell.efi" | awk '{print $1}')" ] &&
       [ "$(manifest_get noshell_artifacts.snponly.sha256)" != "$(manifest_get noshell_artifacts.ipxe.sha256)" ] &&
       [ "$(manifest_get artifacts.snponly.sha256)" != "$(manifest_get noshell_artifacts.snponly.sha256)" ] &&
       [ "$(manifest_get artifacts.ipxe.sha256)" != "$(manifest_get noshell_artifacts.ipxe.sha256)" ] &&
       [ -f "$TMP/out/pxe-uefi/snponly-sb-noshell.efi" ] &&
       [ -f "$TMP/out/pxe-uefi/ipxe-sb-noshell.efi" ] &&
       [ -f "$TMP/out/direct-uefi/snponly-sb-noshell.efi" ] &&
       [ -f "$TMP/out/direct-uefi/ipxe-sb-noshell.efi" ] &&
       grep -Eq 'bin-x86_64-efi/snponly\.efi .*EMBED=embed/secureboot/auto-noshell\.ipxe,embed/secureboot/sb-boot\.ipxe\.cfg,embed/secureboot/sb-menu-noshell\.ipxe' "$TMP/make.log" &&
       grep -Eq 'bin-x86_64-efi/ipxe\.efi .*EMBED=embed/secureboot/auto-noshell\.ipxe,embed/secureboot/sb-boot\.ipxe\.cfg,embed/secureboot/sb-menu-noshell\.ipxe' "$TMP/make.log" &&
       [ "$(grep -c 'CONFIG=noshell' "$TMP/make.log")" -eq 2 ] &&
       bash "$ROOT/tools/verify-sb.sh" "$TMP/ca.crt" "$TMP/out" "$TMP/ca.crt"; then
        pass "no-shell build produces both variants and passes verify-sb"
    else
        bad "no-shell build manifest or verification failed"
        cat "$TMP/out/manifest.json" >&2
    fi
else
    bad "build-sb failed for the no-shell IPv6 variant"
    cat "$TMP/build.log" >&2
fi

if grep -Fxq 'isset ${menu-timeout} || set menu-timeout 5000' "$TMP/src/src/embed/secureboot/sb-menu-noshell.ipxe" &&
   grep -Fxq 'isset ${menu-timeout} || set menu-timeout 0' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'isset ${storager-ip} || goto failed' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'isset ${data-plane-adrfam} || goto failed' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'iseq ${data-plane-adrfam} ipv4 && goto data-plane-v4 ||' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'set data-plane-v4-check:ipv4 ${storager-ip} || goto failed' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'set data-plane-v6-check:ipv6 ${storager-ip} || goto failed' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'set storager-uri-host ${storager-ip}' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'set storager-uri-host [${storager-ip}]' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'iseq ${data-plane-adrfam} ipv6 || set netX/gateway ${storager-ip} || goto failed' "$TMP/src/src/embed/secureboot/sb-menu.ipxe" &&
   grep -Fxq 'isset ${menu-timeout} || set menu-timeout 5000' "$ROOT/embed/secureboot/sb-menu-noshell.ipxe"; then
    pass "rendered menu scripts guard data-plane defaults and finite no-shell timeout"
else
    bad "rendered menu script guards or no-shell menu timeout regressed"
fi

if run_build \
    SB_PK_KEY="$TMP/pk.key" SB_PK_CERT="$TMP/pk.crt"; then
    bad "build-sb accepted a partial PK/KEK enrollment set"
else
    if grep -Fq 'must be set together' "$TMP/build.log"; then
        pass "build-sb rejects a partial PK/KEK enrollment set"
    else
        bad "build-sb failed partial enrollment without the expected error"
        cat "$TMP/build.log" >&2
    fi
fi

if run_build \
    SB_PK_KEY="$TMP/pk.key" SB_PK_CERT="$TMP/pk.crt" \
    SB_KEK_KEY="$TMP/kek.key" SB_KEK_CERT="$TMP/kek.crt" \
    SB_MS_UEFI_CA_CERT="$TMP/ms.crt"; then
    header=$TMP/src/src/include/ipxe/sbenroll_data.h
    if grep -Fq '#define SBENROLL_ENROLL_DATA 1' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_pk_esl[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_pk_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_kek_esl[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_kek_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_kek_append_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_esl[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_append_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_cert_esl[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_ms_ca_esl[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_cert_append_auth[]' "$header" &&
       grep -Fq 'static const uint8_t sbenroll_db_ms_ca_append_auth[]' "$header" &&
       grep -Fq 'Generating sbenroll enrollment descriptors' "$TMP/build.log" &&
       grep -Fq 'sbenroll: db_auth ' "$TMP/build.log" &&
       ! grep -Fq 'PRIVATE KEY' "$header" &&
       ! grep -Fq 'BEGIN CERTIFICATE' "$header"; then
        pass "build-sb generates the PK/KEK/db enrollment header with public data only"
    else
        bad "build-sb enrollment header or build log is incomplete"
        sed -n '1,12p' "$header" >&2
        grep -a 'sbenroll' "$TMP/build.log" >&2 || true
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
