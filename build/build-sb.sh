#!/usr/bin/env bash
#
# hexchora-firmware Secure Boot (L2) build pipeline
#
# Reuses the normal patch set and applies patches/secureboot/0001-no-tofu.patch
# (TOFU disabled), embeds the three static Secure Boot scripts, pins the boot
# CA and signs the result.
#
# Keep the source fetch/apply flow in sync with build/build.sh: when that
# pipeline changes, update this script as well.
#
# Required:
#   SB_KEY=/path/to/artifact-signing.key   (offline; keep outside the repo)
#   SB_CERT=/path/to/artifact-signing.crt  (enrolled in UEFI db)
#   BOOT_CA_CERT=/path/to/boot-ca.crt      (CA:TRUE; pinned via TRUST=)
#
# Optional:
#   BOOT_HTTPS_PORT=4443                   (default; 1-65535)
#   CONTROLLER_IP=192.0.2.10               (optional IPv4/IPv6 literal override; when unset, discover from DHCP next-server or DHCPv6 option 59 host)
#   HEXCHORA_SB_NO_CONSOLE_SHELL=1          (also build no-console-shell variants of both targets)
#   HEXCHORA_SB_SRC_DIR, HEXCHORA_SB_OUT_DIR, UPSTREAM_URL, UPSTREAM_COMMIT, JOBS
#   HEXCHORA_SB_ALLOW_CUSTOM_OUT=1          (required to rm -rf OUT_DIR outside dist/)
#
# Optional sbenroll enrollment data (all four together):
#   SB_PK_KEY, SB_PK_CERT, SB_KEK_KEY, SB_KEK_CERT
#                                          Build-time PK/KEK descriptors; without
#                                          them the image reports "failed"
#   SB_MS_UEFI_CA_CERT=build/certs/MicrosoftUEFI-CA-2011.pem
#   SB_OWNER_GUID=a0baa8a3-041d-48a8-bc87-c36d121b5e3d
#
# Output: <OUT_DIR>/snponly-sb.efi, <OUT_DIR>/ipxe-sb.efi,
#         <OUT_DIR>/{pxe-uefi,direct-uefi}/{snponly,ipxe}-sb.efi,
#         manifest.json, SHA256SUMS.
#   HEXCHORA_SB_NO_CONSOLE_SHELL=1 additionally produces
#   snponly-sb-noshell.efi and ipxe-sb-noshell.efi with the same layout.

set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/ipxe/ipxe.git}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:-280c195e4c592a4445d3f5d96b6465da7b5d03a4}"
FERRY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${HEXCHORA_SB_SRC_DIR:-${FERRY_ROOT}/.cache/ipxe-sb}"
OUT_DIR="${HEXCHORA_SB_OUT_DIR:-${FERRY_ROOT}/dist/secureboot}"
JOBS="${JOBS:-$(nproc)}"
BOOT_HTTPS_PORT="${BOOT_HTTPS_PORT:-4443}"
CONTROLLER_IP="${CONTROLLER_IP:-}"
SB_MS_UEFI_CA_CERT="${SB_MS_UEFI_CA_CERT:-${FERRY_ROOT}/build/certs/MicrosoftUEFI-CA-2011.pem}"
SB_OWNER_GUID="${SB_OWNER_GUID:-a0baa8a3-041d-48a8-bc87-c36d121b5e3d}"
SB_NO_CONSOLE_SHELL="${HEXCHORA_SB_NO_CONSOLE_SHELL:-0}"

log() { echo -e "\033[1;32m[secureboot]\033[0m $*"; }
die() { echo -e "\033[1;31m[secureboot] ERROR: $*" >&2; exit 1; }

command -v git >/dev/null || die "missing git"
command -v make >/dev/null || die "missing make"
command -v gcc >/dev/null || die "missing gcc"
command -v sbsign >/dev/null || die "missing sbsign (sbsigntool)"
command -v sbverify >/dev/null || die "missing sbverify (sbsigntool)"
command -v openssl >/dev/null || die "missing openssl"
command -v python3 >/dev/null || die "missing python3"
command -v realpath >/dev/null || die "missing realpath (coreutils)"

case "$SB_NO_CONSOLE_SHELL" in
  0|1) ;;
  *) die "HEXCHORA_SB_NO_CONSOLE_SHELL must be 0 or 1" ;;
esac

[[ -n "${SB_KEY:-}" && -f "${SB_KEY}" ]] || die "SB_KEY missing or not a file"
[[ -n "${SB_CERT:-}" && -f "${SB_CERT}" ]] || die "SB_CERT missing or not a file"
[[ -n "${BOOT_CA_CERT:-}" && -f "${BOOT_CA_CERT}" ]] || die "BOOT_CA_CERT missing or not a file"

# Canonicalise all paths before any cd: TRUST=/CERT= are handed to make from
# inside $SRC_DIR/src, where relative paths would resolve incorrectly.
SB_KEY="$(realpath "$SB_KEY")"
SB_CERT="$(realpath "$SB_CERT")"
BOOT_CA_CERT="$(realpath "$BOOT_CA_CERT")"

sbenroll_vars=0
for var in SB_PK_KEY SB_PK_CERT SB_KEK_KEY SB_KEK_CERT; do
  [[ -n "${!var:-}" ]] && sbenroll_vars=$(( sbenroll_vars + 1 ))
done
if (( sbenroll_vars != 0 && sbenroll_vars != 4 )); then
  die "SB_PK_KEY, SB_PK_CERT, SB_KEK_KEY and SB_KEK_CERT must be set together"
fi
if (( sbenroll_vars == 4 )); then
  for var in SB_PK_KEY SB_PK_CERT SB_KEK_KEY SB_KEK_CERT; do
    [[ -f "${!var}" ]] || die "$var is not a file"
  done
  [[ -f "$SB_MS_UEFI_CA_CERT" ]] || die "SB_MS_UEFI_CA_CERT is not a file"
  SB_PK_KEY="$(realpath "$SB_PK_KEY")"
  SB_PK_CERT="$(realpath "$SB_PK_CERT")"
  SB_KEK_KEY="$(realpath "$SB_KEK_KEY")"
  SB_KEK_CERT="$(realpath "$SB_KEK_CERT")"
  SB_MS_UEFI_CA_CERT="$(realpath "$SB_MS_UEFI_CA_CERT")"
fi
SRC_DIR="$(realpath -m "$SRC_DIR")"
OUT_DIR="$(realpath -m "$OUT_DIR")"

openssl x509 -in "$BOOT_CA_CERT" -noout >/dev/null 2>&1 || die "BOOT_CA_CERT is not a PEM certificate"
openssl x509 -in "$BOOT_CA_CERT" -noout -ext basicConstraints 2>/dev/null \
  | grep -q 'CA:TRUE' || die "BOOT_CA_CERT must be a CA certificate (basicConstraints CA:TRUE)"
openssl x509 -in "$SB_CERT" -noout >/dev/null 2>&1 || die "SB_CERT is not a PEM certificate"

[[ "$BOOT_HTTPS_PORT" =~ ^[0-9]+$ ]] || die "BOOT_HTTPS_PORT must be numeric"
[[ "$BOOT_HTTPS_PORT" =~ ^[1-9][0-9]*$ ]] && (( 10#$BOOT_HTTPS_PORT <= 65535 )) \
  || die "BOOT_HTTPS_PORT must be between 1 and 65535"

if [[ -n "$CONTROLLER_IP" ]]; then
  if ! controller_out="$(
    python3 "$FERRY_ROOT/build/controller-address.py" build "$CONTROLLER_IP" 2>&1
  )"; then
    die "$controller_out"
  fi
  read -r CONTROLLER_NORM CONTROLLER_URI_HOST <<<"$controller_out"
  if [[ "$CONTROLLER_NORM" == *:* ]]; then
    CONTROLLER_ADRFAM="ipv6"
  else
    CONTROLLER_ADRFAM="ipv4"
  fi
  CONTROLLER_OVERRIDE="set controller_ip $CONTROLLER_NORM
set controller_uri_host $CONTROLLER_URI_HOST
set controller_adrfam $CONTROLLER_ADRFAM
goto controller-ready"
  CONTROLLER_SOURCE="fixed"
  CONTROLLER_DESC="$CONTROLLER_NORM (fixed)"
else
  CONTROLLER_NORM=""
  CONTROLLER_URI_HOST=""
  CONTROLLER_OVERRIDE="# No build-time CONTROLLER_IP override; discover from DHCP."
  CONTROLLER_SOURCE="dynamic"
  CONTROLLER_DESC="dynamic discovery (DHCP next-server / DHCPv6 option 59 host)"
fi

# Refuse to clean or remove anything outside the repository's own cache/dist
# trees unless the caller explicitly opts in.
DIST_ROOT="${FERRY_ROOT}/dist"
CACHE_ROOT="${FERRY_ROOT}/.cache"
if [[ "$OUT_DIR" != "$DIST_ROOT"/* ]]; then
  [[ "${HEXCHORA_SB_ALLOW_CUSTOM_OUT:-0}" == "1" ]] \
    || die "OUT_DIR outside ${DIST_ROOT} requires HEXCHORA_SB_ALLOW_CUSTOM_OUT=1"
fi
if [[ "$SRC_DIR" != "$CACHE_ROOT"/* ]]; then
  origin="$(git -C "$SRC_DIR" remote get-url origin 2>/dev/null || true)"
  [[ "$origin" == "$UPSTREAM_URL" ]] \
    || die "SRC_DIR outside ${CACHE_ROOT} must have origin ${UPSTREAM_URL}"
fi

prepare_source() {
  if [[ -d "$SRC_DIR/.git" ]]; then
    log "Reusing cached upstream source: $SRC_DIR"
  else
    log "Fetching upstream source: $UPSTREAM_URL"
    mkdir -p "$(dirname "$SRC_DIR")"
    git clone --filter=blob:none --no-checkout "$UPSTREAM_URL" "$SRC_DIR"
  fi
  log "Checking out baseline: $UPSTREAM_COMMIT"
  git -C "$SRC_DIR" fetch --depth 1 "$UPSTREAM_URL" "$UPSTREAM_COMMIT" >/dev/null 2>&1 \
    || git -C "$SRC_DIR" cat-file -e "$UPSTREAM_COMMIT^{commit}" \
    || die "Cannot fetch baseline $UPSTREAM_COMMIT"
  git -C "$SRC_DIR" checkout --force "$UPSTREAM_COMMIT"
  git -C "$SRC_DIR" clean -fdxq

  local patch
  for patch in "$FERRY_ROOT"/patches/*.patch; do
    log "Applying patch: $(basename "$patch")"
    git -C "$SRC_DIR" apply --check "$patch" || die "Patch failed to apply: $(basename "$patch")"
    git -C "$SRC_DIR" apply "$patch"
  done
  for patch in "$FERRY_ROOT"/patches/secureboot/*.patch; do
    log "Applying Secure Boot overlay patch: $(basename "$patch")"
    git -C "$SRC_DIR" apply --check "$patch" || die "Patch failed to apply: $(basename "$patch")"
    git -C "$SRC_DIR" apply "$patch"
  done
}

render_embed() {
  local src="$FERRY_ROOT/embed/secureboot"
  local dst="$SRC_DIR/src/embed/secureboot"
  mkdir -p "$dst"
  cp "$src/auto.ipxe" "$dst/auto.ipxe"
  cp "$src/auto-noshell.ipxe" "$dst/auto-noshell.ipxe"
  python3 - "$src/sb-boot.ipxe.cfg" "$dst/sb-boot.ipxe.cfg" \
      "$BOOT_HTTPS_PORT" "$CONTROLLER_OVERRIDE" <<'PY'
import re
import sys

template, output, port, override = sys.argv[1:]
with open(template, encoding="utf-8") as handle:
    text = handle.read()
text = text.replace("@BOOT_HTTPS_PORT@", port)
text = text.replace("@CONTROLLER_OVERRIDE@", override)
remaining = sorted(set(re.findall(r"@[A-Z][A-Z0-9_]*@", text)))
if remaining:
    sys.exit(f"unresolved template placeholder(s): {', '.join(remaining)}")
with open(output, "w", encoding="utf-8") as handle:
    handle.write(text)
PY
  cp "$src/sb-menu.ipxe" "$dst/sb-menu.ipxe"
  cp "$src/sb-menu-noshell.ipxe" "$dst/sb-menu-noshell.ipxe"
}

# Generate the local override used by the no-console-shell variant: remove the
# shell command and disable the Ctrl-B banner.
install_noshell_config() {
  local dir="$SRC_DIR/src/config/local/noshell"
  mkdir -p "$dir"
  cat > "$dir/general.h" <<'EOF'
#ifndef CONFIG_LOCAL_NOSHELL_GENERAL_H
#define CONFIG_LOCAL_NOSHELL_GENERAL_H

#undef SHELL_CMD
#undef BANNER_TIMEOUT
#define BANNER_TIMEOUT 0
#undef ROM_BANNER_TIMEOUT
#define ROM_BANNER_TIMEOUT 0

#endif /* CONFIG_LOCAL_NOSHELL_GENERAL_H */
EOF
  log "Writing no-shell config: src/config/local/noshell/general.h"
}

render_sbenroll() {
  local header="$SRC_DIR/src/include/ipxe/sbenroll_data.h"
  if (( sbenroll_vars == 0 )); then
    log "SB_PK_KEY/SB_PK_CERT/SB_KEK_KEY/SB_KEK_CERT not set; sbenroll has no enrollment data"
    return
  fi
  log "Generating sbenroll enrollment descriptors (PK/KEK/db)"
  python3 "$FERRY_ROOT/build/sbenroll-gen.py" \
    --pk-key "$SB_PK_KEY" --pk-cert "$SB_PK_CERT" \
    --kek-key "$SB_KEK_KEY" --kek-cert "$SB_KEK_CERT" \
    --db-cert "$SB_CERT" --ms-ca "$SB_MS_UEFI_CA_CERT" \
    --owner-guid "$SB_OWNER_GUID" --output "$header"
}

build_variant() {
  local target_name="$1"
  local artifact="$2"
  local config_arg="$3"
  local embed="$4"
  local target="bin-x86_64-efi/${target_name}.efi"

  log "Building $target -> $artifact (EMBED multiple scripts + TRUST/CERT=boot CA)"
  rm -f "$SRC_DIR/src/$target"
  # TRUST pins the CA fingerprint; CERT embeds the CA certificate so the chain
  # can be built even though TLS servers normally omit the root certificate.
  ( cd "$SRC_DIR/src" && make "$target" EMBED="$embed" \
      TRUST="$BOOT_CA_CERT" CERT="$BOOT_CA_CERT" $config_arg -j"$JOBS" )

  local unsigned="$SRC_DIR/src/$target"
  local signed="$OUT_DIR/$artifact"
  sbsign --key "$SB_KEY" --cert "$SB_CERT" --output "$signed" "$unsigned"
  sbverify --cert "$SB_CERT" "$signed"
  cp "$signed" "$OUT_DIR/pxe-uefi/$artifact"
  cp "$signed" "$OUT_DIR/direct-uefi/$artifact"
}

build_and_sign() {
  local embed="embed/secureboot/auto.ipxe,embed/secureboot/sb-boot.ipxe.cfg,embed/secureboot/sb-menu.ipxe"
  local target

  rm -rf "$OUT_DIR"
  mkdir -p "$OUT_DIR/pxe-uefi" "$OUT_DIR/direct-uefi"
  for target in snponly ipxe; do
    build_variant "$target" "${target}-sb.efi" "" "$embed"
  done

  if [[ "$SB_NO_CONSOLE_SHELL" == "1" ]]; then
    local noshell_embed="embed/secureboot/auto-noshell.ipxe,embed/secureboot/sb-boot.ipxe.cfg,embed/secureboot/sb-menu-noshell.ipxe"
    install_noshell_config
    for target in snponly ipxe; do
      build_variant "$target" "${target}-sb-noshell.efi" "CONFIG=noshell" \
        "$noshell_embed"
    done
  fi
}

write_manifest() {
  local signer ca_fp
  signer="$(openssl x509 -in "$SB_CERT" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')"
  ca_fp="$(openssl x509 -in "$BOOT_CA_CERT" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':')"
  python3 - "$OUT_DIR" "$UPSTREAM_COMMIT" "$BOOT_HTTPS_PORT" "$CONTROLLER_NORM" \
    "$CONTROLLER_URI_HOST" "$CONTROLLER_SOURCE" "$signer" "$ca_fp" \
    "$SB_NO_CONSOLE_SHELL" <<'PYMAN'
import datetime, hashlib, json, os, sys
(out, upstream, port, controller, controller_url_host, controller_source,
 signer, ca_fp, no_shell) = sys.argv[1:]
if controller_source not in ("fixed", "dynamic"):
    raise SystemExit(f"unsupported controller source: {controller_source!r}")
controller_value = controller if controller_source == "fixed" else None
controller_url_host_value = (
    controller_url_host if controller_source == "fixed" else None
)


def artifact(name):
    path = os.path.join(out, name)
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return {
        "file": name,
        "sha256": digest.hexdigest(),
        "size": os.path.getsize(path),
    }


doc = {
    "profile": "secureboot",
    "upstream_commit": upstream,
    "boot_https_port": int(port),
    "controller_source": controller_source,
    "controller": controller_value,
    "controller_url_host": controller_url_host_value,
    "artifacts": {
        "snponly": artifact("snponly-sb.efi"),
        "ipxe": artifact("ipxe-sb.efi"),
    },
    "noshell_artifacts": (
        {
            "snponly": artifact("snponly-sb-noshell.efi"),
            "ipxe": artifact("ipxe-sb-noshell.efi"),
        }
        if no_shell == "1"
        else {}
    ),
    "signer": signer,
    "boot_ca_sha256": ca_fp,
    "built_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "tofu": False,
}
with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PYMAN
  ( cd "$OUT_DIR" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum ) > "$OUT_DIR/SHA256SUMS"
  log "Artifacts: $OUT_DIR"
  cat "$OUT_DIR/SHA256SUMS"
}

prepare_source
render_embed
render_sbenroll
build_and_sign
write_manifest
log "Secure Boot build complete ✓ (port=$BOOT_HTTPS_PORT, controller=$CONTROLLER_DESC)"
