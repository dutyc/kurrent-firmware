#!/usr/bin/env bash
#
# kurrent-firmware Secure Boot (L2) build pipeline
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
#   CONTROLLER_IP=192.0.2.10               (IPv4/IPv6 literal; default: DHCP next-server)
#   KURRENT_SB_TARGET=snponly              (snponly or ipxe; selects the UEFI build target)
#   KURRENT_SB_NO_CONSOLE_SHELL=1          (also build a no-console-shell variant)
#   KURRENT_SB_SRC_DIR, KURRENT_SB_OUT_DIR, UPSTREAM_URL, UPSTREAM_COMMIT, JOBS
#   KURRENT_SB_ALLOW_CUSTOM_OUT=1          (required to rm -rf OUT_DIR outside dist/)
#
# Optional sbenroll enrollment data (all four together):
#   SB_PK_KEY, SB_PK_CERT, SB_KEK_KEY, SB_KEK_CERT
#                                          Build-time PK/KEK descriptors; without
#                                          them the image reports "failed"
#   SB_MS_UEFI_CA_CERT=build/certs/MicrosoftUEFI-CA-2011.pem
#   SB_OWNER_GUID=a0baa8a3-041d-48a8-bc87-c36d121b5e3d
#
# Output: <OUT_DIR>/<target>-sb.efi,
#         <OUT_DIR>/{pxe-uefi,direct-uefi}/<target>-sb.efi,
#         manifest.json, SHA256SUMS.
#   Default target snponly produces dist/secureboot/snponly-sb.efi;
#   KURRENT_SB_TARGET=ipxe produces the all-drivers first-hop variant.
#   KURRENT_SB_NO_CONSOLE_SHELL=1 additionally produces
#   <target>-sb-noshell.efi with the same layout.

set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/ipxe/ipxe.git}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:-e6e51ccbf17ff40a899c8859fb4e95abd5cfcd57}"
FERRY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${KURRENT_SB_SRC_DIR:-${FERRY_ROOT}/.cache/ipxe-sb}"
OUT_DIR="${KURRENT_SB_OUT_DIR:-${FERRY_ROOT}/dist/secureboot}"
JOBS="${JOBS:-$(nproc)}"
BOOT_HTTPS_PORT="${BOOT_HTTPS_PORT:-4443}"
CONTROLLER_IP="${CONTROLLER_IP:-}"
SB_TARGET="${KURRENT_SB_TARGET:-snponly}"
SB_MS_UEFI_CA_CERT="${SB_MS_UEFI_CA_CERT:-${FERRY_ROOT}/build/certs/MicrosoftUEFI-CA-2011.pem}"
SB_OWNER_GUID="${SB_OWNER_GUID:-a0baa8a3-041d-48a8-bc87-c36d121b5e3d}"
SB_NO_CONSOLE_SHELL="${KURRENT_SB_NO_CONSOLE_SHELL:-0}"

log() { echo -e "\033[1;32m[secureboot]\033[0m $*"; }
die() { echo -e "\033[1;31m[secureboot] ERROR: $*" >&2; exit 1; }

command -v git >/dev/null || die "缺少 git"
command -v make >/dev/null || die "缺少 make"
command -v gcc >/dev/null || die "缺少 gcc"
command -v sbsign >/dev/null || die "缺少 sbsign（sbsigntool）"
command -v sbverify >/dev/null || die "缺少 sbverify（sbsigntool）"
command -v openssl >/dev/null || die "缺少 openssl"
command -v python3 >/dev/null || die "缺少 python3"
command -v realpath >/dev/null || die "缺少 realpath（coreutils）"

case "$SB_TARGET" in
  snponly|ipxe) ;;
  *) die "KURRENT_SB_TARGET must be snponly or ipxe" ;;
esac
case "$SB_NO_CONSOLE_SHELL" in
  0|1) ;;
  *) die "KURRENT_SB_NO_CONSOLE_SHELL must be 0 or 1" ;;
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
    python3 - "$CONTROLLER_IP" 2>&1 <<'PY'
import ipaddress
import sys

raw = sys.argv[1]
if "/" in raw or "%" in raw:
    print(f"CONTROLLER_IP must be a bare IPv4 or IPv6 literal: {raw}")
    sys.exit(1)
try:
    addr = ipaddress.ip_address(raw)
except ValueError as exc:
    print(f"CONTROLLER_IP is not a valid IP address literal: {raw} ({exc})")
    sys.exit(1)
if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None:
    print(f"CONTROLLER_IP must not be an IPv4-mapped IPv6 address: {raw}")
    sys.exit(1)
if addr.is_link_local:
    print(f"CONTROLLER_IP must not be link-local: {raw}")
    sys.exit(1)
if addr.is_unspecified:
    print(f"CONTROLLER_IP must not be unspecified: {raw}")
    sys.exit(1)
if addr.is_multicast:
    print(f"CONTROLLER_IP must not be multicast: {raw}")
    sys.exit(1)
if addr.is_loopback:
    print(f"CONTROLLER_IP must not be loopback: {raw}")
    sys.exit(1)
host = f"[{addr}]" if addr.version == 6 else str(addr)
print(f"{addr} {host}")
PY
  )"; then
    die "$controller_out"
  fi
  read -r CONTROLLER_NORM CONTROLLER_URI_HOST <<<"$controller_out"
  CONTROLLER_EXPR="$CONTROLLER_NORM"
  CONTROLLER_HOST_EXPR="$CONTROLLER_URI_HOST"
  CONTROLLER_SOURCE="fixed"
  CONTROLLER_DESC="$CONTROLLER_NORM (fixed)"
else
  CONTROLLER_NORM='${next-server}'
  CONTROLLER_URI_HOST='${next-server}'
  CONTROLLER_EXPR='${next-server}'
  CONTROLLER_HOST_EXPR='${next-server}'
  CONTROLLER_SOURCE="dhcp"
  CONTROLLER_DESC='${next-server} (DHCP)'
fi

# Refuse to clean or remove anything outside the repository's own cache/dist
# trees unless the caller explicitly opts in.
DIST_ROOT="${FERRY_ROOT}/dist"
CACHE_ROOT="${FERRY_ROOT}/.cache"
if [[ "$OUT_DIR" != "$DIST_ROOT"/* ]]; then
  [[ "${KURRENT_SB_ALLOW_CUSTOM_OUT:-0}" == "1" ]] \
    || die "OUT_DIR outside ${DIST_ROOT} requires KURRENT_SB_ALLOW_CUSTOM_OUT=1"
fi
if [[ "$SRC_DIR" != "$CACHE_ROOT"/* ]]; then
  origin="$(git -C "$SRC_DIR" remote get-url origin 2>/dev/null || true)"
  [[ "$origin" == "$UPSTREAM_URL" ]] \
    || die "SRC_DIR outside ${CACHE_ROOT} must have origin ${UPSTREAM_URL}"
fi

prepare_source() {
  if [[ -d "$SRC_DIR/.git" ]]; then
    log "复用上游源码缓存: $SRC_DIR"
  else
    log "获取上游源码: $UPSTREAM_URL"
    mkdir -p "$(dirname "$SRC_DIR")"
    git clone --filter=blob:none --no-checkout "$UPSTREAM_URL" "$SRC_DIR"
  fi
  log "检出基线: $UPSTREAM_COMMIT"
  git -C "$SRC_DIR" fetch --depth 1 "$UPSTREAM_URL" "$UPSTREAM_COMMIT" >/dev/null 2>&1 \
    || git -C "$SRC_DIR" cat-file -e "$UPSTREAM_COMMIT^{commit}" \
    || die "无法获取基线 $UPSTREAM_COMMIT"
  git -C "$SRC_DIR" checkout --force "$UPSTREAM_COMMIT"
  git -C "$SRC_DIR" clean -fdxq

  local patch
  for patch in "$FERRY_ROOT"/patches/*.patch; do
    log "应用补丁: $(basename "$patch")"
    git -C "$SRC_DIR" apply --check "$patch" || die "补丁无法应用: $(basename "$patch")"
    git -C "$SRC_DIR" apply "$patch"
  done
  for patch in "$FERRY_ROOT"/patches/secureboot/*.patch; do
    log "应用 Secure Boot 叠加补丁: $(basename "$patch")"
    git -C "$SRC_DIR" apply --check "$patch" || die "补丁无法应用: $(basename "$patch")"
    git -C "$SRC_DIR" apply "$patch"
  done
}

render_embed() {
  local src="$FERRY_ROOT/embed/secureboot"
  local dst="$SRC_DIR/src/embed/secureboot"
  mkdir -p "$dst"
  cp "$src/auto.ipxe" "$dst/auto.ipxe"
  cp "$src/auto-noshell.ipxe" "$dst/auto-noshell.ipxe"
  sed -e "s|@BOOT_HTTPS_PORT@|$BOOT_HTTPS_PORT|g" \
      -e "s|@CONTROLLER_EXPR@|$CONTROLLER_EXPR|g" \
      -e "s|@CONTROLLER_URI_HOST@|$CONTROLLER_HOST_EXPR|g" \
      "$src/sb-boot.ipxe.cfg" > "$dst/sb-boot.ipxe.cfg"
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
  log "生成无 shell 配置: src/config/local/noshell/general.h"
}

render_sbenroll() {
  local header="$SRC_DIR/src/include/ipxe/sbenroll_data.h"
  if (( sbenroll_vars == 0 )); then
    log "未设置 SB_PK_KEY/SB_PK_CERT/SB_KEK_KEY/SB_KEK_CERT，sbenroll 不含注册数据"
    return
  fi
  log "生成 sbenroll 注册描述符（PK/KEK/db）"
  python3 "$FERRY_ROOT/build/sbenroll-gen.py" \
    --pk-key "$SB_PK_KEY" --pk-cert "$SB_PK_CERT" \
    --kek-key "$SB_KEK_KEY" --kek-cert "$SB_KEK_CERT" \
    --db-cert "$SB_CERT" --ms-ca "$SB_MS_UEFI_CA_CERT" \
    --owner-guid "$SB_OWNER_GUID" --output "$header"
}

build_variant() {
  local artifact="$1"
  local config_arg="$2"
  local embed="$3"
  local target="bin-x86_64-efi/${SB_TARGET}.efi"

  log "构建 $target -> $artifact（EMBED 多脚本 + TRUST/CERT=boot CA）"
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

  rm -rf "$OUT_DIR"
  mkdir -p "$OUT_DIR/pxe-uefi" "$OUT_DIR/direct-uefi"
  build_variant "${SB_TARGET}-sb.efi" "" "$embed"

  if [[ "$SB_NO_CONSOLE_SHELL" == "1" ]]; then
    local noshell_embed="embed/secureboot/auto-noshell.ipxe,embed/secureboot/sb-boot.ipxe.cfg,embed/secureboot/sb-menu-noshell.ipxe"
    install_noshell_config
    build_variant "${SB_TARGET}-sb-noshell.efi" "CONFIG=noshell" \
      "$noshell_embed"
  fi
}

write_manifest() {
  local signer ca_fp artifact_sha size
  signer="$(openssl x509 -in "$SB_CERT" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')"
  ca_fp="$(openssl x509 -in "$BOOT_CA_CERT" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':')"
  artifact_sha="$(sha256sum "$OUT_DIR/${SB_TARGET}-sb.efi" | awk '{print $1}')"
  size="$(stat -c '%s' "$OUT_DIR/${SB_TARGET}-sb.efi")"
  local noshell_artifact="" noshell_sha="" noshell_size=""
  if [[ "$SB_NO_CONSOLE_SHELL" == "1" ]]; then
    noshell_artifact="${SB_TARGET}-sb-noshell.efi"
    noshell_sha="$(sha256sum "$OUT_DIR/$noshell_artifact" | awk '{print $1}')"
    noshell_size="$(stat -c '%s' "$OUT_DIR/$noshell_artifact")"
  fi
  python3 - "$OUT_DIR" "$UPSTREAM_COMMIT" "$BOOT_HTTPS_PORT" "$CONTROLLER_NORM" \
    "$CONTROLLER_URI_HOST" "$CONTROLLER_SOURCE" "$signer" "$ca_fp" \
    "$artifact_sha" "$size" "${SB_TARGET}-sb.efi" \
    "$noshell_artifact" "$noshell_sha" "$noshell_size" <<'PY'
import datetime, json, os, sys
(out, upstream, port, controller, controller_url_host, controller_source,
 signer, ca_fp, artifact_sha, size, artifact,
 noshell_artifact, noshell_sha, noshell_size) = sys.argv[1:]
doc = {
    "profile": "secureboot",
    "upstream_commit": upstream,
    "boot_https_port": int(port),
    "controller": controller,
    "controller_url_host": controller_url_host,
    "controller_source": controller_source,
    "artifact": artifact,
    "artifact_sha256": artifact_sha,
    "artifact_size": int(size),
    "signer": signer,
    "boot_ca_sha256": ca_fp,
    "built_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "tofu": False,
}
if noshell_artifact:
    doc["noshell_artifact"] = noshell_artifact
    doc["noshell_artifact_sha256"] = noshell_sha
    doc["noshell_artifact_size"] = int(noshell_size)
with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
  ( cd "$OUT_DIR" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum ) > "$OUT_DIR/SHA256SUMS"
  log "产物: $OUT_DIR"
  cat "$OUT_DIR/SHA256SUMS"
}

prepare_source
render_embed
render_sbenroll
build_and_sign
write_manifest
log "Secure Boot 构建完成 ✓（port=$BOOT_HTTPS_PORT, controller=$CONTROLLER_DESC）"
