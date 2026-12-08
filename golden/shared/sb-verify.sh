#!/bin/bash
# shellcheck shell=bash
# Signature-chain checks for the pinned shim/GRUB components.
#
# A shim is trusted only through the Microsoft UEFI CA. GRUB is trusted only
# when its signer certificate chains to a CA embedded in that same shim's
# .vendor_cert section. The checks are fail-closed: any missing tool, malformed
# signature or unmatched certificate aborts the caller.

sb_require_tools() {
    local tool
    for tool in sbverify sbattach openssl python3; do
        command -v "$tool" >/dev/null 2>&1 || {
            echo "ERROR: $tool is required for Secure Boot component verification" >&2
            return 1
        }
    done
}

sb_verify_shim() { # $1 shim, $2 Microsoft UEFI CA certificate
    sbverify --cert "$2" "$1" >/dev/null
}

sb_extract_grub_signer() { # $1 GRUB image, $2 output PEM
    local tmp
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/sb-grub.XXXXXX") || return 1
    if ! sbattach --detach "$tmp/grub.sig" "$1"; then
        rm -rf "$tmp"
        return 1
    fi
    if ! openssl pkcs7 -inform DER -in "$tmp/grub.sig" -print_certs -out "$tmp/certs.pem" 2>/dev/null; then
        rm -rf "$tmp"
        return 1
    fi
    awk '/BEGIN CERT/{n++} n==1{print} /END CERT/{if(n==1) exit}' "$tmp/certs.pem" >"$2"
    rm -rf "$tmp"
    [ -s "$2" ]
}

sb_extract_vendor_ca() { # $1 shim, $2 GRUB signer leaf PEM, $3 output CA PEM
    python3 - "$1" "$2" "$3" <<'PYEOF'
import subprocess
import sys

shim, leaf, out = sys.argv[1:4]


def x509(path, flag):
    proc = subprocess.run(
        ["openssl", "x509", "-in", path, "-noout", f"-{flag}", "-nameopt", "RFC2253"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return proc.stdout.strip().removeprefix(flag + "=") if proc.returncode == 0 else ""


want = x509(leaf, "issuer")
if not want:
    sys.exit("ERROR: cannot read the GRUB signer issuer")
raw = open(shim, "rb").read()
matches = []
pos = 0
while True:
    pos = raw.find(b"\x30\x82", pos)
    if pos < 0:
        break
    if pos + 4 <= len(raw):
        length = int.from_bytes(raw[pos + 2:pos + 4], "big") + 4
        if pos + length <= len(raw):
            candidate = raw[pos:pos + length]
            proc = subprocess.run(
                ["openssl", "x509", "-inform", "DER", "-noout", "-subject", "-nameopt", "RFC2253"],
                input=candidate, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            )
            if proc.returncode == 0:
                subject = proc.stdout.decode().strip().removeprefix("subject=")
                if subject == want:
                    matches.append(candidate)
    pos += 1
if not matches:
    sys.exit(f"ERROR: shim does not embed the GRUB signer CA: {want}")
proc = subprocess.run(
    ["openssl", "x509", "-inform", "DER", "-out", out],
    input=max(matches, key=len), stderr=subprocess.DEVNULL,
)
sys.exit(proc.returncode)
PYEOF
}

sb_verify_grub_chain() { # $1 shim, $2 GRUB image
    local tmp leaf vendor
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/sb-chain.XXXXXX") || return 1
    leaf=$tmp/leaf.pem
    vendor=$tmp/vendor-ca.pem
    if ! sb_extract_grub_signer "$2" "$leaf"; then
        rm -rf "$tmp"
        echo "ERROR: cannot extract the GRUB signer certificate" >&2
        return 1
    fi
    if ! sb_extract_vendor_ca "$1" "$leaf" "$vendor"; then
        rm -rf "$tmp"
        return 1
    fi
    if ! openssl verify -CAfile "$vendor" "$leaf" >/dev/null; then
        rm -rf "$tmp"
        echo "ERROR: GRUB signer does not chain to the shim vendor CA" >&2
        return 1
    fi
    if ! sbverify --cert "$leaf" "$2" >/dev/null; then
        rm -rf "$tmp"
        echo "ERROR: GRUB signature does not verify with its signer certificate" >&2
        return 1
    fi
    rm -rf "$tmp"
}
