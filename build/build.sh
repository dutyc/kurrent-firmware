#!/usr/bin/env bash
#
# kurrent-firmware 自动化构建流水线
#
# 流程：获取上游源码（固定基线）-> 应用补丁 -> 嵌入脚本 -> 构建 -> 归档
#
# 用法：
#   ./build/build.sh                 # 默认配置完整构建
#   ./build/build.sh --no-console-shell      # 同时构建无控制台 shell 变体
#   NO_CONSOLE_SHELL=1 ./build/build.sh      # 同上（环境变量形式）
#   UPSTREAM_COMMIT=<sha> ./build/build.sh   # 指定上游基线
#   JOBS=8 ./build/build.sh          # 指定并行度
#
# 产物输出到 dist/，附 SHA256SUMS 校验清单。

set -euo pipefail

# ---------------------------------------------------------------- 配置
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/ipxe/ipxe.git}"
# 补丁基线：必须与 patches/ 下的补丁匹配；升级基线见 patches/README.md
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:-e6e51ccbf17ff40a899c8859fb4e95abd5cfcd57}"

FERRY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="${FERRY_ROOT}/.cache"
SRC_DIR="${CACHE_DIR}/ipxe-upstream"
OUT_DIR="${FERRY_ROOT}/dist"
JOBS="${JOBS:-$(nproc)}"

# 构建清单：输出名|make 目标|make 参数
# 仅 UEFI 平台（x86_64-efi）；传统 BIOS 目标（ipxe.lkrn/undionly.kpxe/ipxe.usb）不构建
# 同名目标（bin-x86_64-efi/ipxe.efi）受 EMBED 参数影响，构建前强制删除目标以保证参数生效
BUILD_TARGETS=(
  "pxe-uefi/ipxe.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto.ipxe"
  "pxe-uefi/ipxe-debug.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "pxe-uefi/snponly.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto.ipxe"
  "pxe-uefi/snponly-debug.efi|bin-x86_64-efi/snponly-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "direct-uefi/ipxe.efi|bin-x86_64-efi/ipxe.efi|EMBED=embed/auto.ipxe"
  "direct-uefi/ipxe-debug.efi|bin-x86_64-efi/ipxe-debug.efi|EMBED=embed/auto.ipxe DEBUG=realtek:3"
  "direct-uefi/snponly.efi|bin-x86_64-efi/snponly.efi|EMBED=embed/auto.ipxe"
)

# 无控制台 shell 变体：CONFIG=noshell 选择 config/local/noshell/general.h，
# 内嵌脚本改用失败即重启的变体，产物名加 -noshell 后缀。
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

log() { echo -e "\033[1;32m[kurrent-firmware]\033[0m $*"; }
die() { echo -e "\033[1;31m[kurrent-firmware]\033[0m ERROR: $*" >&2; exit 1; }

TMP_DIR=""
cleanup() {
  if [[ -n "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kurrent-firmware.XXXXXX")"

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

# ------------------------------------------------------------ 1. 上游源码
fetch_source() {
  # 本地源（file:// 或绝对路径）：全克隆，直接检出基线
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

# ------------------------------------------------------------------ 2. 补丁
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

# 生成无控制台 shell 的本地配置覆盖：去掉 shell 命令，并把启动横幅超时
# 置零，使 Ctrl-B 不再进入交互命令行。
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

# ------------------------------------------------------------------ 3. 构建
build_list() {
  local entry name target params

  for entry in "$@"; do
    IFS='|' read -r name target params <<< "${entry}"
    log "Building ${name} (make ${target} ${params})"
    # 强制重建：同目标多参数构建时 make 不会因命令行变量变化而重建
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

# ---------------------------------------------------------------- 4. 校验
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

# ------------------------------------------------------------------ 入口
fetch_source
apply_patches
build_all
write_manifest
log "Build complete"
