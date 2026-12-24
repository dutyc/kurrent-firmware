#!/usr/bin/env bash
# Real-tool tests for build/sbenroll-gen.py and tools/verify-sb.sh.
# Certificates and keys are generated test fixtures; all signing checks use
# the installed openssl, sbvarsign, sbsign and sbverify binaries.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/test-secureboot-tools.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

fail=0
pass() { echo "PASS: $*"; }
bad() { echo "FAIL: $*" >&2; fail=1; }

for tool in openssl sbvarsign sbsign sbverify python3 sha256sum; do
    command -v "$tool" >/dev/null || {
        echo "ERROR: $tool is required for Secure Boot tool tests" >&2
        exit 1
    }
done

gen_cert() { # name CN
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$TMP/$1.key" -out "$TMP/$1.crt" -days 1 \
        -subj "/CN=$2" \
        -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
}
gen_cert pk "Fake Test PK"
gen_cert kek "Fake Test KEK"
gen_cert db "Fake Test Artifact Signer"
gen_cert bootca "Fake Test Boot CA"
gen_cert ms "Fake Test Microsoft CA"

OWNER_GUID=a0baa8a3-041d-48a8-bc87-c36d121b5e3d
header=$TMP/sbenroll_data.h
if python3 "$ROOT/build/sbenroll-gen.py" \
    --pk-key "$TMP/pk.key" --pk-cert "$TMP/pk.crt" \
    --kek-key "$TMP/kek.key" --kek-cert "$TMP/kek.crt" \
    --db-cert "$TMP/db.crt" --ms-ca "$TMP/ms.crt" \
    --owner-guid "$OWNER_GUID" --output "$header" \
    >"$TMP/sbenroll.log" 2>&1; then
    pass "sbenroll-gen.py generates PK/KEK/db enrollment data"
else
    bad "sbenroll-gen.py failed"
    cat "$TMP/sbenroll.log" >&2
fi

if [ -f "$header" ] &&
   python3 - "$header" "$TMP/pk.crt" "$TMP/kek.crt" "$TMP/db.crt" \
       "$TMP/ms.crt" "$OWNER_GUID" <<'PY'
import os
import re
import struct
import subprocess
import sys
import tempfile
import uuid

header_path, pk_cert, kek_cert, db_cert, ms_cert, owner_str = sys.argv[1:]
text = open(header_path, encoding="utf-8").read()


def fail(message):
    print(f"sbenroll check: {message}", file=sys.stderr)
    sys.exit(1)


def der(path):
    return subprocess.run(
        ["openssl", "x509", "-in", path, "-outform", "DER"],
        check=True, capture_output=True).stdout


def esl(certs, owner):
    out = bytearray()
    cert_guid = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072").bytes_le
    for cert in certs:
        body = owner.bytes_le + der(cert)
        out += cert_guid
        out += struct.pack("<III", 28 + len(body), 0, len(body))
        out += body
    return bytes(out)


if "PRIVATE KEY" in text:
    fail("header contains private key material")
if "#define SBENROLL_ENROLL_DATA 1" not in text:
    fail("SBENROLL_ENROLL_DATA macro missing")

arrays = {}
for match in re.finditer(
        r"static const uint8_t (sbenroll_[a-z_]+)\[\] = \{([^}]*)\};", text):
    data = bytes(int(v, 16) for v in re.findall(r"0x([0-9a-fA-F]{2})", match.group(2)))
    arrays[match.group(1)] = data

owner = uuid.UUID(owner_str)
expected = {
    "sbenroll_pk_esl": esl([pk_cert], owner),
    "sbenroll_kek_esl": esl([kek_cert], owner),
    "sbenroll_db_esl": esl([db_cert, ms_cert], owner),
}
for name, data in expected.items():
    if arrays.get(name) != data:
        fail(f"{name} does not match the expected EFI_SIGNATURE_LIST")

pkcs7_guid = uuid.UUID("4aafd29d-68df-49ee-8aa9-347d375665a7").bytes_le
global_guid = uuid.UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c").bytes_le
db_guid = uuid.UUID("d719b2cb-3d3a-4596-a3bc-dad00e67656f").bytes_le
attrs = 0x27  # NV | BS | RT | TIME_BASED_AUTHENTICATED_WRITE_ACCESS

specs = (
    ("pk_auth", "PK", global_guid, pk_cert, "pk_esl"),
    ("kek_auth", "KEK", global_guid, pk_cert, "kek_esl"),
    ("db_auth", "db", db_guid, kek_cert, "db_esl"),
)
for name, var_name, vendor_guid, signer_cert, esl_name in specs:
    blob = arrays.get("sbenroll_" + name)
    if blob is None or len(blob) < 40:
        fail(f"sbenroll_{name} missing or truncated")
    timestamp = blob[:16]
    dw_length = struct.unpack_from("<I", blob, 16)[0]
    revision = struct.unpack_from("<H", blob, 20)[0]
    cert_type = struct.unpack_from("<H", blob, 22)[0]
    if revision != 0x0200 or cert_type != 0x0ef1:
        fail(f"sbenroll_{name} has an invalid WIN_CERTIFICATE header")
    if blob[24:40] != pkcs7_guid:
        fail(f"sbenroll_{name} is not signed with EFI_CERT_TYPE_PKCS7_GUID")
    p7_length = dw_length - 24
    if p7_length <= 0 or 40 + p7_length > len(blob):
        fail(f"sbenroll_{name} has an invalid WIN_CERTIFICATE length")
    p7 = blob[40:40 + p7_length]
    payload = blob[40 + p7_length:]
    if payload != arrays["sbenroll_" + esl_name]:
        fail(f"sbenroll_{name} payload differs from sbenroll_{esl_name}")
    if der(signer_cert) not in p7:
        fail(f"sbenroll_{name} does not carry the expected signer certificate")
    content = var_name.encode("utf-16le") + vendor_guid + struct.pack("<I", attrs)
    content += timestamp + payload
    def der_length(value):
        if value < 0x80:
            return bytes([value])
        raw = value.to_bytes((value.bit_length() + 7) // 8, "big")
        return bytes([0x80 | len(raw)]) + raw

    # sbvarsign emits a bare SignedData SEQUENCE; wrap it in a ContentInfo so
    # openssl cms can verify the detached signature over the exact signed bytes.
    oid_signed_data = bytes.fromhex("06092a864886f70d010702")
    wrapped_inner = b"\xa0" + der_length(len(p7)) + p7
    wrapped_body = oid_signed_data + wrapped_inner
    cms_der = b"\x30" + der_length(len(wrapped_body)) + wrapped_body
    with tempfile.TemporaryDirectory() as td:
        p7_path = os.path.join(td, "sig.der")
        content_path = os.path.join(td, "content.bin")
        open(p7_path, "wb").write(cms_der)
        open(content_path, "wb").write(content)
        result = subprocess.run(
            ["openssl", "cms", "-verify", "-inform", "DER", "-in", p7_path,
             "-content", content_path, "-binary", "-noverify", "-out", os.devnull],
            capture_output=True, text=True)
        if result.returncode != 0:
            fail(f"sbenroll_{name} PKCS7 signature does not verify: {result.stderr.strip()}")

print("sbenroll header: ESL layout, signer mapping and PKCS7 signatures verified")
PY
then
    pass "sbenroll header ESL layout and PKCS7 signatures verify with openssl/sbvarsign"
else
    bad "sbenroll header validation failed"
fi

make_efi() { # output path
    python3 - "$1" <<'PY'
import struct
import sys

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
}

refresh_sums() { # dir
    local dir=$1
    ( cd "$dir" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum ) \
        > "$dir/SHA256SUMS"
}

make_valid_out() { # dir
    local dir=$1
    rm -rf "$dir"
    mkdir -p "$dir"
    sbsign --key "$TMP/db.key" --cert "$TMP/db.crt" \
        --output "$dir/snponly-sb.efi" "$TMP/base.efi" >/dev/null 2>&1
    sbsign --key "$TMP/db.key" --cert "$TMP/db.crt" \
        --output "$dir/snponly-sb-noshell.efi" "$TMP/base.efi" >/dev/null 2>&1
    python3 - "$dir" "$TMP/db.crt" "$TMP/bootca.crt" <<'PY'
import hashlib
import json
import os
import subprocess
import sys

directory, cert, ca = sys.argv[1:]
signer = subprocess.run(
    ["openssl", "x509", "-in", cert, "-noout", "-subject", "-nameopt", "RFC2253"],
    check=True, capture_output=True, text=True).stdout.strip().removeprefix("subject=")
ca_fp = subprocess.run(
    ["openssl", "x509", "-in", ca, "-noout", "-fingerprint", "-sha256"],
    check=True, capture_output=True, text=True).stdout.strip().split("=", 1)[1].replace(":", "")


def artifact(name):
    data = open(os.path.join(directory, name), "rb").read()
    return hashlib.sha256(data).hexdigest(), len(data)


artifact_sha, artifact_size = artifact("snponly-sb.efi")
noshell_sha, noshell_size = artifact("snponly-sb-noshell.efi")
doc = {
    "artifact": "snponly-sb.efi",
    "artifact_sha256": artifact_sha,
    "artifact_size": artifact_size,
    "noshell_artifact": "snponly-sb-noshell.efi",
    "noshell_artifact_sha256": noshell_sha,
    "noshell_artifact_size": noshell_size,
    "signer": signer,
    "boot_ca_sha256": ca_fp,
    "tofu": False,
}
with open(os.path.join(directory, "manifest.json"), "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
    refresh_sums "$dir"
}

mutate_manifest() { # dir python expression operating on doc dict
    local dir=$1 expr=$2
    python3 - "$dir/manifest.json" "$expr" <<'PY'
import json
import sys

path, expr = sys.argv[1:]
with open(path, encoding="utf-8") as fh:
    doc = json.load(fh)
exec(expr)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
    refresh_sums "$dir"
}

expect_fail() { # label pattern command...
    local label=$1 pattern=$2
    shift 2
    if "$@" >"$TMP/negative.log" 2>&1; then
        bad "$label unexpectedly passed"
    elif [ -z "$pattern" ] || grep -Fqi -- "$pattern" "$TMP/negative.log"; then
        pass "$label"
    else
        bad "$label failed without diagnostic matching: $pattern"
        cat "$TMP/negative.log" >&2
    fi
}

make_efi "$TMP/base.efi"
make_valid_out "$TMP/valid"

if bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$TMP/valid" "$TMP/bootca.crt" \
    >"$TMP/verify.log" 2>&1; then
    pass "verify-sb.sh accepts signed artifacts, manifest and checksums"
else
    bad "verify-sb.sh rejected a valid output directory"
    cat "$TMP/verify.log" >&2
fi

expect_fail "verify-sb rejects a mismatched signing certificate" "signature" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/pk.crt" "$TMP/valid" "$TMP/bootca.crt"

work=$TMP/case
rm -rf "$work"
cp -a "$TMP/valid" "$work"
cp "$TMP/base.efi" "$work/ipxe.efi"
expect_fail "verify-sb rejects unsigned EFI artifacts" "unsigned EFI" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
printf '%064d  ./snponly-sb.efi\n' 0 > "$work/SHA256SUMS"
expect_fail "verify-sb rejects a SHA256SUMS mismatch" "" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
cp "$TMP/db.crt" "$work/leak.pem"
expect_fail "verify-sb rejects PEM material in the output directory" "key material" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["tofu"] = True'
expect_fail "verify-sb rejects tofu=true" "tofu" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["signer"] = "CN=Other"'
expect_fail "verify-sb rejects a manifest signer mismatch" "signer" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifact_sha256"] = "0" * 64'
expect_fail "verify-sb rejects an artifact_sha256 mismatch" "artifact_sha256" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifact_size"] = 0'
expect_fail "verify-sb rejects an artifact_size mismatch" "artifact_size" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifact"] = "../snponly-sb.efi"'
expect_fail "verify-sb rejects a path in manifest artifact" "plain file name" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.pop("tofu")'
expect_fail "verify-sb rejects a manifest missing required keys" "missing keys" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
rm -f "$work/manifest.json"
refresh_sums "$work"
expect_fail "verify-sb rejects a missing manifest.json" "missing manifest" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

mkdir -p "$TMP/empty"
expect_fail "verify-sb rejects an output directory with no signed EFI" "no signed EFI" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$TMP/empty"

expect_fail "verify-sb rejects a boot CA fingerprint mismatch" "boot_ca_sha256" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$TMP/valid" "$TMP/pk.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["noshell_artifact_sha256"] = "0" * 64'
expect_fail "verify-sb rejects a noshell artifact hash mismatch" "noshell_artifact_sha256" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

if [ "$fail" -eq 0 ]; then
    echo "test-secureboot-tools: OK"
else
    exit 1
fi
