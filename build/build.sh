#!/usr/bin/env bash
#
# hexchora-firmware automated build pipeline
#
# Flow: fetch upstream source (pinned baseline) -> apply patches -> embed scripts -> build -> archive
#
# Usage:
#   ./build/build.sh                 # default full build
#   ./build/build.sh --no-console-shell      # also build the no-console-shell variant
#   NO_CONSOLE_SHELL=1 ./build/build.sh      # same, via environment variable
#   UPSTREAM_COMMIT=<sha> ./build/build.sh   # override the upstream baseline
#   JOBS=8 ./build/build.sh          # set parallelism
#
# Artifacts are written to dist/ with a SHA256SUMS manifest.

set -euo pipefail

# ---------------------------------------------------------------- Configuration
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/ipxe/ipxe.git}"
# Patch baseline: must match the patches under patches/; see patches/README.md for upgrades
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:-e6e51ccbf17ff40a899c8859fb4e95abd5cfcd57}"

FERRY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="${FERRY_ROOT}/.cache"
SRC_DIR="${CACHE_DIR}/ipxe-upstream"
OUT_DIR="${FERRY_ROOT}/dist"
JOBS="${JOBS:-$(nproc)}"

# Build manifest: output name|make target|make arguments
# UEFI platforms only (x86_64-efi); legacy BIOS targets (ipxe.lkrn/undionly.kpxe/ipxe.usb) are not built
# The same target (bin-x86_64-efi/ipxe.efi) is affected by EMBED; remove the target before building so the arguments take effect
BUILD_TARGETS=(
  "pxe-uefi/ipxe.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto.ipxe"
  "pxe-uefi/ipxe-debug.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "pxe-uefi/snponly.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto.ipxe"
  "pxe-uefi/snponly-debug.efi|bin-x86_64-efi/snponly-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "direct-uefi/ipxe.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto.ipxe"
  "direct-uefi/ipxe-debug.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "direct-uefi/snponly.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto.ipxe"
)

# No-console-shell variant: CONFIG=noshell selects config/local/noshell/general.h,
# the embedded script uses the reboot-on-failure variant, and artifact names carry a -noshell suffix.
BUILD_TARGETS_NOSHELL=(
  "pxe-uefi/ipxe-noshell.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto-noshell.ipxe CONFIG=noshell"
  "pxe-uefi/ipxe-debug-noshell.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto-noshell.ipxe DEBUG=realtek:3 CONFIG=noshell"
  "pxe-uefi/snponly-noshell.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto-noshell.ipxe CONFIG=noshell"
  "pxe-uefi/snponly-debug-noshell.efi|bin-x86_64-efi/snponly-debug.efi|EMBED=embed/auto-noshell.ipxe DEBUG=realtek:3 CONFIG=noshell"
  "direct-uefi/ipxe-noshell.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto-noshell.ipxe CONFIG=noshell"
  "direct-uefi/ipxe-debug-noshell.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto-noshell.ipxe DEBUG=realtek:3 CONFIG=noshell"
  "direct-uefi/snponly-noshell.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto-noshell.ipxe CONFIG=noshell"
)

NO_CONSOLE_SHELL="${NO_CONSOLE_SHELL:-0}"

log() { echo -e "\033[1;32m[hexchora-firmware]\033[0m $*"; }
die() { echo -e "\033[1;31m[hexchora-firmware]\033[0m ERROR: $*" >&2; exit 1; }

TMP_DIR=""
cleanup() {
  if [[ -n "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hexchora-firmware.XXXXXX")"

usage() {
  echo "usage: $0 [--no-console-shell]"
}

while (( $# )); do
  case "$1" in
    --no-console-shell) NO_CONSOLE_SHELL=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done
case "$NO_CONSOLE_SHELL" in
  0|1) ;;
  *) die "NO_CONSOLE_SHELL must be 0 or 1" ;;
esac

command -v git  >/dev/null || die "git is not installed"
command -v make >/dev/null || die "make is not installed"
command -v gcc  >/dev/null || die "gcc is not installed"

# ------------------------------------------------------------ 1. Upstream source
fetch_source() {
  # Local source (file:// or absolute path): full clone, check out the baseline directly
  local src_is_local=0
  case "${UPSTREAM_URL}" in
    file://*|/*) src_is_local=1 ;;
  esac

  if [[ -d "${SRC_DIR}/.git" ]]; then
    log "Using cached upstream source: ${SRC_DIR}"
  else
    log "Fetching upstream source: ${UPSTREAM_URL}"
    mkdir -p "${CACHE_DIR}"
    if [[ ${src_is_local} -eq 1 ]]; then
      git clone --no-checkout "${UPSTREAM_URL}" "${SRC_DIR}"
    else
      git clone --filter=blob:none --no-checkout "${UPSTREAM_URL}" "${SRC_DIR}"
    fi
  fi

  log "Checking out baseline: ${UPSTREAM_COMMIT}"
  if [[ ${src_is_local} -eq 1 ]]; then
    git -C "${SRC_DIR}" checkout --force "${UPSTREAM_COMMIT}" \
        || die "Cannot check out baseline ${UPSTREAM_COMMIT} (missing from local source?)"
  else
    # Directly fetch UPSTREAM_URL so a stale cached origin cannot break the build.
    git -C "${SRC_DIR}" fetch --depth 1 "${UPSTREAM_URL}" "${UPSTREAM_COMMIT}" \
        || die "Cannot fetch baseline ${UPSTREAM_COMMIT} (upstream history rewritten?)"
    git -C "${SRC_DIR}" checkout --force "FETCH_HEAD"
  fi
  git -C "${SRC_DIR}" clean -fdxq
}

# ------------------------------------------------------------------ 2. Patches
apply_patches() {
  local patch
  for patch in "${FERRY_ROOT}"/patches/*.patch; do
    log "Applying patch: $(basename "${patch}")"
    git -C "${SRC_DIR}" apply --check "${patch}" \
        || die "Patch $(basename "${patch}") does not apply to baseline ${UPSTREAM_COMMIT} (see patches/README.md)"
    git -C "${SRC_DIR}" apply "${patch}"
  done

  log "Installing embedded scripts: embed/auto.ipxe, embed/auto-noshell.ipxe"
  mkdir -p "${SRC_DIR}/src/embed"
  cp "${FERRY_ROOT}/embed/auto.ipxe" "${SRC_DIR}/src/embed/auto.ipxe"
  cp "${FERRY_ROOT}/embed/auto-noshell.ipxe" \
     "${SRC_DIR}/src/embed/auto-noshell.ipxe"
}

# Generate the local config override for no-console-shell: remove the shell command
# and set the boot banner timeout to zero so Ctrl-B no longer enters the interactive shell.
install_noshell_config() {
  local dir="${SRC_DIR}/src/config/local/noshell"
  mkdir -p "${dir}"
  cat > "${dir}/general.h" <<'EOF'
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

# ------------------------------------------------------------------ 3. Build
build_list() {
  local entry name target params

  for entry in "$@"; do
    IFS='|' read -r name target params <<< "${entry}"
    log "Building ${name} (make ${target} ${params})"
    # Force rebuild: make does not rebuild when only command-line variables change for the same target
    rm -f "${SRC_DIR}/src/${target}"
    ( cd "${SRC_DIR}/src" && make "${target}" ${params} -j"${JOBS}" )
    mkdir -p "${OUT_DIR}/$(dirname "${name}")"
    cp "${SRC_DIR}/src/${target}" "${OUT_DIR}/${name}"
  done
}

build_all() {
  # Only remove directories and manifest owned by this script; other dist/
  # subdirectories (golden, grub, sb, secureboot) belong to other builds.
  rm -rf "${OUT_DIR}/pxe-uefi" "${OUT_DIR}/direct-uefi"
  rm -f "${OUT_DIR}/SHA256SUMS"
  mkdir -p "${OUT_DIR}"

  build_list "${BUILD_TARGETS[@]}"
  if [[ "${NO_CONSOLE_SHELL}" == "1" ]]; then
    install_noshell_config
    build_list "${BUILD_TARGETS_NOSHELL[@]}"
  fi
}

# ---------------------------------------------------------------- 4. Verification
write_manifest() {
  local entries=("${BUILD_TARGETS[@]}")
  if [[ "${NO_CONSOLE_SHELL}" == "1" ]]; then
    entries+=("${BUILD_TARGETS_NOSHELL[@]}")
  fi
  local manifest="${TMP_DIR}/SHA256SUMS"
  local entry name
  : > "${manifest}"
  for entry in "${entries[@]}"; do
    name="${entry%%|*}"
    ( cd "${OUT_DIR}" && sha256sum "./${name}" ) >> "${manifest}"
  done
  sort -k2 -o "${manifest}" "${manifest}"
  mv "${manifest}" "${OUT_DIR}/SHA256SUMS"
  log "Artifact manifest (${OUT_DIR}/SHA256SUMS):"
  cat "${OUT_DIR}/SHA256SUMS"
}

# ------------------------------------------------------------------ Entry point
fetch_source
apply_patches
build_all
write_manifest
log "Build complete"
