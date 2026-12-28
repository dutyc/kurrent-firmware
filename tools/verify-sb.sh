#!/usr/bin/env bash
# Verify a Secure Boot build.
#
# Usage: tools/verify-sb.sh <signing-cert.pem> [output-dir] [boot-ca.pem]
#
#   output-dir defaults to dist/secureboot.
#   boot-ca.pem, when given, is checked against manifest boot_ca_sha256.
#
# Checks:
#   - every *.efi in output-dir is named *-sb.efi (no unsigned artifact mixed in)
#   - every *-sb.efi carries a valid signature from the signing certificate
#   - SHA256SUMS matches the files on disk and lists exactly the expected set
#   - manifest.json carries the frozen multi-artifact shape:
#     artifacts.snponly and artifacts.ipxe with file/sha256/size,
#     noshell_artifacts (empty or both no-shell artifacts), signer,
#     boot_ca_sha256, boot_https_port, tofu=false, built_at and
#     controller_source=dynamic (controller fields null) or fixed (consistent
#     normalized usable address and URI host); no legacy single-artifact fields
#   - every listed artifact exists under pxe-uefi/ and direct-uefi/ and matches
#     the manifest bytes and size; no file outside that expected set is present
#   - no private key or PEM private-key material is present in output-dir
set -euo pipefail

usage() {
  echo "usage: $(basename "$0") <signing-cert.pem> [output-dir] [boot-ca.pem]" >&2
  exit 2
}

[[ $# -ge 1 && $# -le 3 ]] || usage
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERT="$1"
DIR="${2:-${ROOT}/dist/secureboot}"
BOOT_CA="${3:-}"

for tool in find sort sbverify openssl python3 sha256sum; do
  command -v "$tool" >/dev/null || { echo "verify-sb: missing $tool" >&2; exit 1; }
done

[[ -f "$CERT" ]] || { echo "verify-sb: missing signing certificate: $CERT" >&2; exit 1; }
openssl x509 -in "$CERT" -noout >/dev/null 2>&1 \
  || { echo "verify-sb: not a PEM certificate: $CERT" >&2; exit 1; }
[[ -d "$DIR" ]] || { echo "verify-sb: missing output dir: $DIR" >&2; exit 1; }

if [[ -n "$BOOT_CA" ]]; then
  openssl x509 -in "$BOOT_CA" -noout >/dev/null 2>&1 \
    || { echo "verify-sb: not a PEM certificate: $BOOT_CA" >&2; exit 1; }
fi

# Any .efi that is not a signed profile artifact means an unsigned build was
# mixed into the output directory.
UNSIGNED="$(find "$DIR" -type f -name '*.efi' \
  ! -name '*-sb.efi' ! -name '*-sb-noshell.efi' | sort)"
if [[ -n "$UNSIGNED" ]]; then
  echo "verify-sb: unsigned EFI artifact(s) in $DIR:" >&2
  echo "$UNSIGNED" >&2
  exit 1
fi

mapfile -t EFIS < <(find "$DIR" -type f \
  \( -name '*-sb.efi' -o -name '*-sb-noshell.efi' \) | sort)
[[ ${#EFIS[@]} -gt 0 ]] || { echo "verify-sb: no signed EFI artifacts in $DIR" >&2; exit 1; }

for efi in "${EFIS[@]}"; do
  echo "== $efi"
  sbverify --cert "$CERT" "$efi"
done

[[ -f "$DIR/SHA256SUMS" ]] || { echo "verify-sb: missing SHA256SUMS" >&2; exit 1; }
( cd "$DIR" && sha256sum -c SHA256SUMS )

python3 - "$DIR" <<'PYSECRET'
import os
import re
import sys

directory = sys.argv[1]
private_pem = re.compile(rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")
matches = []
for root, _dirs, files in os.walk(directory):
    for name in sorted(files):
        path = os.path.join(root, name)
        rel = os.path.relpath(path, directory)
        if name.lower().endswith((".key", ".pem")):
            matches.append(f"{rel} (key/PEM extension)")
            continue
        try:
            with open(path, "rb") as handle:
                data = handle.read()
        except OSError as exc:
            print(f"verify-sb: cannot read {rel}: {exc}", file=sys.stderr)
            sys.exit(1)
        if private_pem.search(data):
            matches.append(f"{rel} (PEM private key content)")
if matches:
    for item in matches[:10]:
        print(f"verify-sb: {item}", file=sys.stderr)
    if len(matches) > 10:
        print(f"verify-sb: ... and {len(matches) - 10} more", file=sys.stderr)
    print("verify-sb: private key material found in output directory",
          file=sys.stderr)
    sys.exit(1)
PYSECRET

expected_signer="$(openssl x509 -in "$CERT" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')"
expected_ca_fp=""
if [[ -n "$BOOT_CA" ]]; then
  expected_ca_fp="$(openssl x509 -in "$BOOT_CA" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':')"
fi

python3 - "$DIR" "$expected_signer" "$expected_ca_fp" \
  "$ROOT/build/controller-address.py" <<'PY'
import hashlib
import importlib.util
import json
import os
import re
import sys

directory, expected_signer, expected_ca_fp, helper_path = sys.argv[1:5]
spec = importlib.util.spec_from_file_location(
    "controller_address", helper_path
)
controller_address = importlib.util.module_from_spec(spec)
spec.loader.exec_module(controller_address)

ARTIFACT_FILES = {
    "snponly": "snponly-sb.efi",
    "ipxe": "ipxe-sb.efi",
}
NOSHELL_ARTIFACT_FILES = {
    "snponly": "snponly-sb-noshell.efi",
    "ipxe": "ipxe-sb-noshell.efi",
}


def fail(message):
    print(f"verify-sb: {message}", file=sys.stderr)
    sys.exit(1)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_hex_digest(value, label):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", value):
        fail(f"{label} must be a 64-digit hex SHA-256 digest")


manifest_path = os.path.join(directory, "manifest.json")
try:
    with open(manifest_path, encoding="utf-8") as handle:
        manifest = json.load(handle)
except FileNotFoundError:
    fail("missing manifest.json")
except json.JSONDecodeError as exc:
    fail(f"manifest.json is not valid JSON: {exc}")
if not isinstance(manifest, dict):
    fail("manifest.json must be a JSON object")

legacy_fields = (
    "artifact",
    "artifact_sha256",
    "artifact_size",
    "noshell_artifact",
    "noshell_artifact_sha256",
    "noshell_artifact_size",
)
legacy_present = [key for key in legacy_fields if key in manifest]
if legacy_present:
    fail(
        "manifest.json contains legacy single-artifact fields: "
        + ", ".join(legacy_present)
    )

required = (
    "profile",
    "upstream_commit",
    "boot_https_port",
    "controller_source",
    "controller",
    "controller_url_host",
    "artifacts",
    "noshell_artifacts",
    "signer",
    "boot_ca_sha256",
    "built_at",
    "tofu",
)
missing = [key for key in required if key not in manifest]
if missing:
    fail("manifest.json missing keys: " + ", ".join(missing))

if manifest["profile"] != "secureboot":
    fail(f"unsupported manifest profile: {manifest['profile']!r}")
if not isinstance(manifest["upstream_commit"], str) or not manifest["upstream_commit"]:
    fail("upstream_commit must be a non-empty string")
if not isinstance(manifest["built_at"], str) or not manifest["built_at"]:
    fail("built_at must be a non-empty string")

port = manifest["boot_https_port"]
if type(port) is not int or not 1 <= port <= 65535:
    fail(f"boot_https_port must be an integer in 1..65535, got {port!r}")

if manifest["signer"] != expected_signer:
    fail(
        "signer mismatch: "
        f"manifest {manifest['signer']!r} != certificate {expected_signer!r}"
    )

if manifest["tofu"] is not False:
    fail(f"tofu must be false, manifest has {manifest['tofu']!r}")

check_hex_digest(manifest["boot_ca_sha256"], "boot_ca_sha256")
normalize = lambda value: str(value).replace(":", "").strip().upper()
if expected_ca_fp and normalize(manifest["boot_ca_sha256"]) != normalize(expected_ca_fp):
    fail(
        "boot_ca_sha256 mismatch: "
        f"manifest {manifest['boot_ca_sha256']!r} != boot CA {expected_ca_fp!r}"
    )

controller_source = manifest["controller_source"]
if controller_source == "dynamic":
    if manifest["controller"] is not None:
        fail("controller must be null when controller_source is dynamic")
    if manifest["controller_url_host"] is not None:
        fail("controller_url_host must be null when controller_source is dynamic")
elif controller_source == "fixed":
    controller = manifest["controller"]
    controller_url_host = manifest["controller_url_host"]
    if not isinstance(controller, str) or not controller:
        fail("controller must be non-empty when controller_source is fixed")
    if not isinstance(controller_url_host, str) or not controller_url_host:
        fail("controller_url_host must be non-empty when controller_source is fixed")
    try:
        expected_normalized, expected_uri_host = controller_address.normalize(
            controller
        )
    except ValueError as exc:
        fail(f"controller {exc}: {controller!r}")
    if controller != expected_normalized:
        fail(f"controller must be normalized: {controller!r} != {expected_normalized!r}")
    if controller_url_host != expected_uri_host:
        fail(
            "controller_url_host is inconsistent with controller: "
            f"{controller_url_host!r} != {expected_uri_host!r}"
        )
else:
    fail(f"unsupported controller_source: {controller_source!r}")


def validate_artifact_map(field, expected_files):
    entries = manifest[field]
    if not isinstance(entries, dict):
        fail(f"manifest {field} must be an object")
    if field == "artifacts":
        if set(entries) != set(expected_files):
            fail("manifest artifacts must contain exactly snponly and ipxe")
    elif not entries:
        return []
    elif set(entries) != set(expected_files):
        fail("manifest noshell_artifacts must contain exactly snponly and ipxe")

    checked = []
    for key, expected_file in expected_files.items():
        entry = entries.get(key)
        label = f"{field}.{key}"
        if not isinstance(entry, dict):
            fail(f"manifest {label} must be an object")
        entry_missing = [name for name in ("file", "sha256", "size") if name not in entry]
        if entry_missing:
            fail(f"manifest {label} missing keys: " + ", ".join(entry_missing))
        extra = sorted(set(entry) - {"file", "sha256", "size"})
        if extra:
            fail(f"manifest {label} has unexpected keys: " + ", ".join(extra))

        filename = entry["file"]
        if not isinstance(filename, str) or os.path.basename(filename) != filename:
            fail(f"manifest {label}.file must be a plain file name")
        if filename != expected_file:
            fail(f"manifest {label}.file must be {expected_file}, got {filename!r}")

        artifact_path = os.path.join(directory, filename)
        if not os.path.isfile(artifact_path):
            fail(f"manifest {label} file missing: {filename}")

        check_hex_digest(entry["sha256"], f"{label}.sha256")
        actual_sha = sha256_file(artifact_path)
        if entry["sha256"].lower() != actual_sha:
            fail(
                f"{label}.sha256 mismatch: "
                f"manifest {entry['sha256']!r} != actual {actual_sha!r}"
            )

        size = entry["size"]
        if type(size) is not int or size < 0:
            fail(f"{label}.size must be a non-negative integer")
        actual_size = os.path.getsize(artifact_path)
        if size != actual_size:
            fail(
                f"{label}.size mismatch: "
                f"manifest {size!r} != actual {actual_size!r}"
            )
        checked.append((label, filename, entry["sha256"].lower(), size))
    return checked


checked = validate_artifact_map("artifacts", ARTIFACT_FILES)
checked += validate_artifact_map("noshell_artifacts", NOSHELL_ARTIFACT_FILES)
manifest_files = {filename: (label, sha, size)
                  for label, filename, sha, size in checked}

copy_dirs = ("pxe-uefi", "direct-uefi")
expected_files = {"manifest.json", "SHA256SUMS"}
expected_files.update(manifest_files)
for copy_dir in copy_dirs:
    for filename in manifest_files:
        expected_files.add(f"{copy_dir}/{filename}")

present = set()
for root, _dirs, files in os.walk(directory):
    for filename in files:
        rel = os.path.relpath(os.path.join(root, filename), directory)
        present.add(rel.replace(os.sep, "/"))

for rel in sorted(present):
    base = rel.rsplit("/", 1)[-1]
    if base.lower().endswith(".efi") and base not in manifest_files:
        fail(f"EFI artifact not listed in manifest: {rel}")

for rel in sorted(expected_files - present):
    if "/" in rel:
        fail(f"missing required copy: {rel}")
    fail(f"missing required output file: {rel}")

for copy_dir in copy_dirs:
    for filename, (label, expected_sha, expected_size) in sorted(
            manifest_files.items()):
        rel = f"{copy_dir}/{filename}"
        path = os.path.join(directory, copy_dir, filename)
        actual_sha = sha256_file(path)
        actual_size = os.path.getsize(path)
        if actual_sha != expected_sha or actual_size != expected_size:
            fail(
                f"{rel} does not match manifest {label}: "
                f"sha256={actual_sha!r} size={actual_size!r}"
            )

unexpected = sorted(present - expected_files)
if unexpected:
    fail("unexpected file(s) in output directory: " + ", ".join(unexpected))

sums_path = os.path.join(directory, "SHA256SUMS")
sums_entries = {}
with open(sums_path, encoding="utf-8") as handle:
    for lineno, raw in enumerate(handle, 1):
        line = raw.rstrip("\n")
        if not line:
            continue
        match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)", line)
        if not match:
            fail(f"SHA256SUMS line {lineno} is malformed")
        digest, listed = match.groups()
        if listed.startswith("./"):
            listed = listed[2:]
        if listed in sums_entries:
            fail(f"SHA256SUMS lists {listed} more than once")
        sums_entries[listed] = digest.lower()

expected_sums = expected_files - {"SHA256SUMS"}
missing_sums = sorted(expected_sums - set(sums_entries))
unexpected_sums = sorted(set(sums_entries) - expected_sums)
if missing_sums or unexpected_sums:
    fail(
        "SHA256SUMS does not match the output file set: "
        f"missing={missing_sums} unexpected={unexpected_sums}"
    )
for rel, digest in sorted(sums_entries.items()):
    actual_sha = sha256_file(os.path.join(directory, rel))
    if digest != actual_sha:
        fail(f"SHA256SUMS mismatch for {rel}: {digest!r} != {actual_sha!r}")

print(
    "verify-sb: manifest OK ("
    + ", ".join(f"{label}={filename}" for label, filename, _sha, _size in checked)
    + ")"
)

PY

echo "verify-sb: OK (${#EFIS[@]} artifact(s))"
