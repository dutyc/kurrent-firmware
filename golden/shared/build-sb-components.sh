#!/bin/bash
# build-sb-components.sh - fetch and verify the official shim/GRUB pair used by
# the golden image setup scripts.
#
# Inputs are pinned in sb-components.lock (package URL, package SHA-256, member
# path and EFI SHA-256). Each package is unpacked without root, the two EFI
# binaries are hash-checked, and the signatures are verified:
#   shim -> Microsoft UEFI CA 2011
#   GRUB -> signer certificate -> CA embedded in the shim (.vendor_cert)
#
# Output: dist/sb/<distro>/{shimx64.efi,grubx64.efi} and dist/sb/SHA256SUMS.
# Downloads honour HTTPS_PROXY. RPM packages need 7z or rpm2cpio plus cpio.
#
# Usage:
#   bash golden/shared/build-sb-components.sh [--from-packages DIR] [--out DIR]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
LOCK="$HERE/sb-components.lock"
MS_CA="$REPO/build/certs/MicrosoftUEFI-CA-2011.pem"
OUT="$REPO/dist/sb"
CACHE="$OUT/cache"
FROM_PACKAGES=

# shellcheck source=sb-verify.sh
. "$HERE/sb-verify.sh"

usage() {
    sed -n '2,/^set -euo pipefail/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'
    exit "${1:-0}"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

proxy_args() {
    PROXY=()
    if [ -n "${HTTPS_PROXY:-}" ]; then
        PROXY=(--proxy "$HTTPS_PROXY")
    fi
}

fetch() {
    local url=$1 dest=$2
    proxy_args
    echo "downloading $url"
    curl -fL --retry 4 --retry-delay 3 --max-time 600 \
        "${PROXY[@]+"${PROXY[@]}"}" -o "$dest" "$url" ||
        die "download failed: $url"
}

sha256() {
    sha256sum "$1" | awk '{print $1}'
}

extract_rpm() { # $1 package, $2 destination root
    local pkg=$1 root=$2 tmp cpiofile
    command -v cpio >/dev/null 2>&1 || die "cpio is required to unpack RPM packages"
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/sb-rpm.XXXXXX")
    if command -v 7z >/dev/null 2>&1; then
        7z x -y -o"$tmp" "$pkg" >/dev/null || { rm -rf "$tmp"; die "7z failed: $pkg"; }
        cpiofile=$(find "$tmp" -maxdepth 2 -type f -name '*.cpio' | head -1)
        [ -n "$cpiofile" ] || { rm -rf "$tmp"; die "no cpio payload in $pkg"; }
        (cd "$root" && cpio -idm --no-absolute-filenames <"$cpiofile" 2>/dev/null) || {
            rm -rf "$tmp"
            die "cpio extraction failed: $pkg"
        }
    elif command -v rpm2cpio >/dev/null 2>&1; then
        (cd "$root" && rpm2cpio "$pkg" | cpio -idm --no-absolute-filenames 2>/dev/null) || {
            rm -rf "$tmp"
            die "rpm2cpio extraction failed: $pkg"
        }
    else
        rm -rf "$tmp"
        die "installing RPM components needs 7z or rpm2cpio"
    fi
    rm -rf "$tmp"
}

extract_deb() { # $1 package, $2 destination root
    command -v dpkg-deb >/dev/null 2>&1 || die "dpkg-deb is required to unpack .deb packages"
    dpkg-deb -x "$1" "$2"
}

[ -f "$LOCK" ] || die "lock file missing: $LOCK"
[ -f "$MS_CA" ] || die "Microsoft UEFI CA certificate missing: $MS_CA"
sb_require_tools || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
    --from-packages)
        [ $# -ge 2 ] || die "--from-packages needs a directory"
        FROM_PACKAGES=$2
        shift 2
        ;;
    --out)
        [ $# -ge 2 ] || die "--out needs a directory"
        OUT=$2
        CACHE=$OUT/cache
        shift 2
        ;;
    -h | --help) usage ;;
    *) die "unknown argument: $1" ;;
    esac
done

mkdir -p "$OUT" "$CACHE"

current=
while IFS='|' read -r distro kind pkg_name url pkg_sha member efi_sha; do
    case "$distro" in '' | '#'*) continue ;; esac
    [ -n "$kind" ] && [ -n "$pkg_name" ] && [ -n "$url" ] &&
        [ -n "$pkg_sha" ] && [ -n "$member" ] && [ -n "$efi_sha" ] ||
        die "malformed lock row for ${distro:-unknown}"

    [ "$current" = "$distro" ] || {
        current=$distro
        mkdir -p "$OUT/$distro"
    }

    pkg=
    if [ -n "$FROM_PACKAGES" ]; then
        pkg=$FROM_PACKAGES/$distro/$pkg_name
        [ -f "$pkg" ] || die "package not found: $pkg"
    else
        pkg=$CACHE/$pkg_name
        if [ ! -f "$pkg" ]; then
            tmp_pkg=$(mktemp "${CACHE}/.${pkg_name}.XXXXXX") ||
                die "cannot create temporary file for $pkg_name"
            trap 'rm -f "$tmp_pkg"' EXIT
            fetch "$url" "$tmp_pkg"
            got=$(sha256 "$tmp_pkg")
            [ "$got" = "$pkg_sha" ] ||
                die "$pkg_name sha256 $got, expected $pkg_sha"
            chmod 0644 "$tmp_pkg"
            mv -f "$tmp_pkg" "$pkg"
            tmp_pkg=
            trap - EXIT
        fi
    fi
    got=$(sha256 "$pkg")
    [ "$got" = "$pkg_sha" ] ||
        die "$pkg_name sha256 $got, expected $pkg_sha"

    root=$(mktemp -d "${TMPDIR:-/tmp}/sb-pkg.XXXXXX")
    trap 'rm -rf "$root"' EXIT
    case "$pkg_name" in
    *.deb) extract_deb "$pkg" "$root" ;;
    *.rpm) extract_rpm "$pkg" "$root" ;;
    *) die "unsupported package type: $pkg_name" ;;
    esac

    src=$root/$member
    [ -f "$src" ] || { rm -rf "$root"; die "member not found in $pkg_name: $member"; }
    case "$kind" in
    shim) dest=$OUT/$distro/shimx64.efi ;;
    grub) dest=$OUT/$distro/grubx64.efi ;;
    *) rm -rf "$root"; die "unknown component kind: $kind" ;;
    esac
    install -m 0644 "$src" "$dest"
    rm -rf "$root"
    trap - EXIT

    got=$(sha256 "$dest")
    [ "$got" = "$efi_sha" ] ||
        die "$distro/$kind sha256 $got, expected $efi_sha"

    case "$kind" in
    shim)
        sb_verify_shim "$dest" "$MS_CA" ||
            die "$distro shim is not signed by the Microsoft UEFI CA"
        echo "ok  $distro shim: Microsoft UEFI CA 2011; sha256 $efi_sha"
        ;;
    grub)
        [ -f "$OUT/$distro/shimx64.efi" ] ||
            die "$distro GRUB was processed before its shim"
        sb_verify_grub_chain "$OUT/$distro/shimx64.efi" "$dest" ||
            die "$distro GRUB does not chain to the shim vendor CA"
        echo "ok  $distro grub: shim vendor CA chain; sha256 $efi_sha"
        ;;
    esac
done <"$LOCK"

(
    cd "$OUT"
    find . -mindepth 2 -maxdepth 2 -type f \( -name shimx64.efi -o -name grubx64.efi \) -print0 |
        sort -z | xargs -0 sha256sum >SHA256SUMS
)
echo "Secure Boot components: $OUT"
cat "$OUT/SHA256SUMS"
