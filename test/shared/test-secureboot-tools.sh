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
    "sbenroll_db_cert_esl": esl([db_cert], owner),
    "sbenroll_db_ms_ca_esl": esl([ms_cert], owner),
}
for name, data in expected.items():
    if arrays.get(name) != data:
        fail(f"{name} does not match the expected EFI_SIGNATURE_LIST")

pkcs7_guid = uuid.UUID("4aafd29d-68df-49ee-8aa9-347d375665a7").bytes_le
global_guid = uuid.UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c").bytes_le
db_guid = uuid.UUID("d719b2cb-3d3a-4596-a3bc-dad00e67656f").bytes_le
attrs = 0x27  # NV | BS | RT | TIME_BASED_AUTHENTICATED_WRITE_ACCESS
append_attrs = 0x67  # attrs | APPEND_WRITE

specs = (
    ("pk_auth", "PK", global_guid, pk_cert, "pk_esl", attrs),
    ("kek_auth", "KEK", global_guid, pk_cert, "kek_esl", attrs),
    ("kek_append_auth", "KEK", global_guid, pk_cert, "kek_esl", append_attrs),
    ("db_auth", "db", db_guid, kek_cert, "db_esl", attrs),
    ("db_append_auth", "db", db_guid, kek_cert, "db_esl", append_attrs),
    ("db_cert_append_auth", "db", db_guid, kek_cert, "db_cert_esl", append_attrs),
    ("db_ms_ca_append_auth", "db", db_guid, kek_cert, "db_ms_ca_esl", append_attrs),
)
for name, var_name, vendor_guid, signer_cert, esl_name, spec_attrs in specs:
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
    content = var_name.encode("utf-16le") + vendor_guid + struct.pack("<I", spec_attrs)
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

make_efi() { # output path [payload label]
    python3 - "$1" "${2:-base}" <<'PY'
import struct
import sys

out, label = sys.argv[1:]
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
body = label.encode()[:0x200].ljust(0x200, b"\0")
open(out, "wb").write(hdr.ljust(0x200, b"\0") + body)
PY
}

refresh_sums() { # dir
    local dir=$1
    ( cd "$dir" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum ) \
        > "$dir/SHA256SUMS"
}

sign_artifact() { # dir artifact source
    local dir=$1 artifact=$2 source=$3
    sbsign --key "$TMP/db.key" --cert "$TMP/db.crt" \
        --output "$dir/$artifact" "$source" >/dev/null 2>&1
    cp "$dir/$artifact" "$dir/pxe-uefi/$artifact"
    cp "$dir/$artifact" "$dir/direct-uefi/$artifact"
}

make_valid_out() { # dir [noshell]
    local dir=$1 noshell=${2:-}
    rm -rf "$dir"
    mkdir -p "$dir/pxe-uefi" "$dir/direct-uefi"
    sign_artifact "$dir" snponly-sb.efi "$TMP/base-snponly.efi"
    sign_artifact "$dir" ipxe-sb.efi "$TMP/base-ipxe.efi"
    if [ -n "$noshell" ]; then
        sign_artifact "$dir" snponly-sb-noshell.efi "$TMP/base-snponly-noshell.efi"
        sign_artifact "$dir" ipxe-sb-noshell.efi "$TMP/base-ipxe-noshell.efi"
    fi
    python3 - "$dir" "$TMP/db.crt" "$TMP/bootca.crt" "$noshell" <<'PY'
import hashlib
import json
import os
import subprocess
import sys

directory, cert, ca, noshell = sys.argv[1:]
signer = subprocess.run(
    ["openssl", "x509", "-in", cert, "-noout", "-subject", "-nameopt", "RFC2253"],
    check=True, capture_output=True, text=True).stdout.strip().removeprefix("subject=")
ca_fp = subprocess.run(
    ["openssl", "x509", "-in", ca, "-noout", "-fingerprint", "-sha256"],
    check=True, capture_output=True, text=True).stdout.strip().split("=", 1)[1].replace(":", "")


def artifact(name):
    path = os.path.join(directory, name)
    data = open(path, "rb").read()
    return {
        "file": name,
        "sha256": hashlib.sha256(data).hexdigest(),
        "size": len(data),
    }


doc = {
    "profile": "secureboot",
    "upstream_commit": "e6e51ccbf17ff40a899c8859fb4e95abd5cfcd57",
    "boot_https_port": 4443,
    "controller_source": "dynamic",
    "controller": None,
    "controller_url_host": None,
    "artifacts": {
        "snponly": artifact("snponly-sb.efi"),
        "ipxe": artifact("ipxe-sb.efi"),
    },
    "noshell_artifacts": (
        {
            "snponly": artifact("snponly-sb-noshell.efi"),
            "ipxe": artifact("ipxe-sb-noshell.efi"),
        }
        if noshell
        else {}
    ),
    "signer": signer,
    "boot_ca_sha256": ca_fp,
    "built_at": "2026-12-25T00:00:00+00:00",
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

make_efi "$TMP/base.efi" base
make_efi "$TMP/base-snponly.efi" snponly
make_efi "$TMP/base-ipxe.efi" ipxe
make_efi "$TMP/base-snponly-noshell.efi" snponly-noshell
make_efi "$TMP/base-ipxe-noshell.efi" ipxe-noshell
make_valid_out "$TMP/valid"
make_valid_out "$TMP/valid-noshell" noshell

if bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$TMP/valid" "$TMP/bootca.crt" \
    >"$TMP/verify.log" 2>&1; then
    pass "verify-sb.sh accepts both required artifacts, manifest and checksums"
else
    bad "verify-sb.sh rejected a valid output directory"
    cat "$TMP/verify.log" >&2
fi

if bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$TMP/valid-noshell" "$TMP/bootca.crt" \
    >"$TMP/verify-noshell.log" 2>&1; then
    pass "verify-sb.sh accepts optional no-shell artifacts"
else
    bad "verify-sb.sh rejected a valid no-shell output directory"
    cat "$TMP/verify-noshell.log" >&2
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
mutate_manifest "$work" 'doc["artifacts"]["snponly"]["sha256"] = "0" * 64'
expect_fail "verify-sb rejects an artifact hash mismatch" "artifacts.snponly.sha256" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
cp "$work/snponly-sb.efi" "$work/pxe-uefi/ipxe-sb.efi"
refresh_sums "$work"
expect_fail "verify-sb rejects a pxe-uefi copy that differs from manifest" "does not match manifest" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
cp "$work/ipxe-sb.efi" "$work/direct-uefi/snponly-sb.efi"
refresh_sums "$work"
expect_fail "verify-sb rejects a direct-uefi copy that differs from manifest" "does not match manifest" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"]["ipxe"]["size"] = 0'
expect_fail "verify-sb rejects an artifact size mismatch" "artifacts.ipxe.size" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"]["snponly"]["file"] = "../snponly-sb.efi"'
expect_fail "verify-sb rejects a path in manifest artifact" "plain file name" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"]["snponly"]["file"] = "ipxe-sb.efi"'
expect_fail "verify-sb rejects an artifact key/file mismatch" "must be snponly-sb.efi" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"].pop("ipxe")'
expect_fail "verify-sb requires both snponly and ipxe artifacts" "exactly snponly and ipxe" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"]["extra"] = dict(doc["artifacts"]["snponly"])'
expect_fail "verify-sb rejects an unknown artifact entry" "exactly snponly and ipxe" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifacts"]["ipxe"]["extra"] = "x"'
expect_fail "verify-sb rejects unknown artifact fields" "unexpected keys" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
rm -f "$work/ipxe-sb.efi"
refresh_sums "$work"
expect_fail "verify-sb rejects a missing required artifact file" "manifest artifacts.ipxe file missing" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.pop("tofu")'
expect_fail "verify-sb rejects a manifest missing required keys" "missing keys" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.pop("noshell_artifacts")'
expect_fail "verify-sb requires the noshell_artifacts object" "missing keys" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["artifact"] = "snponly-sb.efi"'
expect_fail "verify-sb rejects legacy single-artifact fields" "legacy single-artifact" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

for bad_port in '0' '65536' '"4443"'; do
    rm -rf "$work"
    cp -a "$TMP/valid" "$work"
    mutate_manifest "$work" "doc[\"boot_https_port\"] = $bad_port"
    expect_fail "verify-sb rejects an invalid manifest boot port $bad_port" "boot_https_port" \
        bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"
done

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["profile"] = "pxe"'
expect_fail "verify-sb rejects an unsupported manifest profile" "unsupported manifest profile" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["upstream_commit"] = ""'
expect_fail "verify-sb rejects an empty manifest upstream_commit" "upstream_commit" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["built_at"] = ""'
expect_fail "verify-sb rejects an empty manifest built_at" "built_at" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["boot_ca_sha256"] = "zz" * 32'
expect_fail "verify-sb rejects an invalid manifest boot_ca_sha256 digest" "64-digit hex" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.pop("boot_ca_sha256")'
expect_fail "verify-sb requires manifest boot_ca_sha256" "missing keys" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work"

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
cp -a "$TMP/valid-noshell" "$work"
mutate_manifest "$work" 'doc["noshell_artifacts"]["snponly"]["sha256"] = "0" * 64'
expect_fail "verify-sb rejects a noshell artifact hash mismatch" "noshell_artifacts.snponly.sha256" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid-noshell" "$work"
mutate_manifest "$work" 'doc["noshell_artifacts"].pop("ipxe")'
expect_fail "verify-sb requires both noshell artifacts when present" "noshell_artifacts must contain exactly" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid-noshell" "$work"
mutate_manifest "$work" 'doc["noshell_artifacts"] = {}'
expect_fail "verify-sb rejects unlisted no-shell EFI artifacts" "not listed in manifest" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

# Fixed controller manifests must carry a normalized bare address and a
# matching URI host; dynamic manifests must carry explicit null fields.
rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="2001:db8::1", controller_url_host="[2001:db8::1]")'
if bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt" \
    >"$TMP/verify-fixed.log" 2>&1; then
    pass "verify-sb.sh accepts a consistent fixed IPv6 controller manifest"
else
    bad "verify-sb.sh rejected a consistent fixed IPv6 controller manifest"
    cat "$TMP/verify-fixed.log" >&2
fi

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="192.0.2.10", controller_url_host="192.0.2.10")'
if bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt" \
    >"$TMP/verify-fixed4.log" 2>&1; then
    pass "verify-sb.sh accepts a consistent fixed IPv4 controller manifest"
else
    bad "verify-sb.sh rejected a consistent fixed IPv4 controller manifest"
    cat "$TMP/verify-fixed4.log" >&2
fi

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["controller"] = "192.0.2.10"'
expect_fail "verify-sb rejects a non-null controller for dynamic source" "controller must be null" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["controller_url_host"] = "192.0.2.10"'
expect_fail "verify-sb rejects a non-null controller_url_host for dynamic source" "controller_url_host must be null" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller=None, controller_url_host="192.0.2.10")'
expect_fail "verify-sb rejects a fixed manifest with null controller" "controller must be non-empty" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="192.0.2.10", controller_url_host="")'
expect_fail "verify-sb rejects a fixed manifest with empty controller_url_host" "controller_url_host must be non-empty" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="2001:db8::1", controller_url_host="[2001:db8::2]")'
expect_fail "verify-sb rejects a fixed controller/controller_url_host mismatch" "controller_url_host is inconsistent" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="[2001:db8::1]", controller_url_host="[2001:db8::1]")'
expect_fail "verify-sb rejects a bracketed fixed controller" "controller must be a bare IP literal" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc.update(controller_source="fixed", controller="2001:0db8::1", controller_url_host="[2001:db8::1]")'
expect_fail "verify-sb rejects a non-normalized fixed controller" "controller must be normalized" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

while IFS='|' read -r bad_controller bad_host bad_pattern; do
    rm -rf "$work"
    cp -a "$TMP/valid" "$work"
    mutate_manifest "$work" "doc.update(controller_source='fixed', controller='$bad_controller', controller_url_host='$bad_host')"
    expect_fail "verify-sb rejects invalid fixed controller $bad_controller" "$bad_pattern" \
        bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"
done <<'CASES'
127.0.0.1|127.0.0.1|must not be loopback
169.254.1.1|169.254.1.1|must not be link-local
0.0.0.0|0.0.0.0|must not be unspecified
255.255.255.255|255.255.255.255|must not be broadcast
224.0.0.1|224.0.0.1|must not be multicast
fe80::1|[fe80::1]|must not be link-local
::|[::]|must not be unspecified
ff02::1|[ff02::1]|must not be multicast
::1|[::1]|must not be loopback
::ffff:192.0.2.1|[::ffff:192.0.2.1]|must not be an IPv4-mapped IPv6 address
fe80::1%eth0|[fe80::1%eth0]|must be a bare IP literal
2001:db8::1/64|[2001:db8::1]|must be a bare IP literal
CASES

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mutate_manifest "$work" 'doc["controller_source"] = "unknown"'
expect_fail "verify-sb rejects an unknown controller_source" "unsupported controller_source" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
printf '%s\n' '-----BEGIN PRIVATE KEY-----' 'ZmFrZQ==' '-----END PRIVATE KEY-----' \
    > "$work/notes.txt"
expect_fail "verify-sb rejects PEM private-key content without a key extension" "key material" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
mkdir -p "$work/many/nested"
for i in $(seq 1 2000); do
    printf 'fake\n' > "$work/many/nested/leak-$(printf '%04d' "$i").pem"
    printf '%s\n' '-----BEGIN EC PRIVATE KEY-----' 'ZmFrZQ==' \
        '-----END EC PRIVATE KEY-----' > "$work/many/nested/secret-$(printf '%04d' "$i").txt"
done
expect_fail "verify-sb rejects many key hits without losing the pipefail result" "key material" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
printf 'stray\n' > "$work/stray.txt"
expect_fail "verify-sb rejects an extra file not listed in the manifest" "unexpected file" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
printf 'stray\n' > "$work/pxe-uefi/stray.txt"
expect_fail "verify-sb rejects an extra file inside pxe-uefi/" "unexpected file" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
rm -f "$work/pxe-uefi/snponly-sb.efi"
refresh_sums "$work"
expect_fail "verify-sb requires the pxe-uefi copy to exist" "missing required copy" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
rm -f "$work/direct-uefi/ipxe-sb.efi"
refresh_sums "$work"
expect_fail "verify-sb requires the direct-uefi copy to exist" "missing required copy" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

rm -rf "$work"
cp -a "$TMP/valid" "$work"
grep -Fv '  ./manifest.json' "$work/SHA256SUMS" > "$TMP/sums-short"
mv "$TMP/sums-short" "$work/SHA256SUMS"
expect_fail "verify-sb requires SHA256SUMS to list every output file" "SHA256SUMS does not match" \
    bash "$ROOT/tools/verify-sb.sh" "$TMP/db.crt" "$work" "$TMP/bootca.crt"

if python3 "$ROOT/test/shared/test-secureboot-components.py"; then
    :
else
    fail=1
fi

if [ "$fail" -eq 0 ]; then
    echo "test-secureboot-tools: OK"
else
    exit 1
fi
