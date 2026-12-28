#!/usr/bin/env bash
# Repository gates shared by CI and local runs.
#
# Usage: bash test/ci-gates.sh <layout|syntax|shellcheck|embed|regress|boot|pcap|replay|build>
#
#   layout      test/ holds tests and fixtures only; golden/ holds provisioning
#   syntax      bash -n / sh -n for every tracked shell script
#   `shellcheck`  ShellCheck at warning severity, dialect selected from each shebang
#   embed       tracked templates carry no payloads; generate the scripts from
#               GRUB/Secure Boot assets and verify them against their sources.
#               Missing assets fail unless GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1
#               explicitly skips the generation check with a warning
#   regress     golden script, Secure Boot tool and initramfs regressions
#   boot        initramfs TLS wiring: config path shipped, kTLS ciphers added
#   pcap        pcap flow aggregation tests (synthetic captures, no real pcap)
#   replay      apply patches 0001.. in order to the pinned upstream commit
#               and compare reference/ byte for byte
#   build       full build/build.sh and verify dist/SHA256SUMS
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

list_scripts() {
    local f
    while IFS= read -r -d '' f; do
        head -1 "$f" 2>/dev/null | grep -qE '^#!.*(bash|/sh)' && printf '%s\n' "$f"
    done < <(git ls-files -z)
}

gate_layout() {
    local rc=0 bad n
    bad=$(find test \( \
        -path 'test/*/golden-image-setup-*.sh' \
        -o -path 'test/*/mkinitcpio-nvmeof*' \
        -o -path 'test/shared/golden-common.sh' \
        -o -path 'test/shared/embed-components.py' \
        -o -path 'test/shared/assets/BOOTX64*' \) -print)
    if [ -n "$bad" ]; then
        echo "ERROR: golden image provisioning assets found under test/:" >&2
        printf '%s\n' "$bad" >&2
        rc=1
    fi
    # test/ is split by purpose; reject stray top-level entries in both levels.
    local entry
    for entry in test/*; do
        [ -e "$entry" ] || continue
        case "${entry#test/}" in
        README.md|ci-gates.sh|archlinux|shared|manual|test-nvmeof-connect.sh) ;;
        *)
            echo "ERROR: unexpected test/ entry: $entry" >&2
            rc=1
            ;;
        esac
    done
    for entry in test/manual/*; do
        [ -e "$entry" ] || continue
        case "${entry#test/manual/}" in
        README.md|ak|auth|nbft|nvs|tofu) ;;
        *)
            echo "ERROR: unexpected test/manual/ entry: $entry" >&2
            rc=1
            ;;
        esac
    done
    n=$(find golden -maxdepth 2 -type f -name 'golden-image-setup-*.sh' | wc -l)
    [ "$n" -eq 8 ] || {
        echo "ERROR: expected 8 golden-image-setup scripts under golden/, found $n" >&2
        rc=1
    }
    [ "$rc" = 0 ] && echo "layout: OK ($n golden image scripts)"
    return "$rc"
}

gate_syntax() {
    local f rc=0
    while IFS= read -r f; do
        case "$(head -1 "$f")" in
        *bash*) bash -n "$f" || rc=1 ;;
        *) sh -n "$f" || rc=1 ;;
        esac
    done < <(list_scripts)
    [ "$rc" = 0 ] && echo "syntax: OK ($(list_scripts | wc -l) scripts)"
    return "$rc"
}

shellcheck_dialect() {
    case "$(head -1 "$1")" in
    *bash*) echo bash ;;
    */sh|*/dash|*/ash) echo dash ;;
    esac
}

gate_shellcheck() {
    local f dialect rc=0 count=0
    local bash_files=() dash_files=()
    command -v shellcheck >/dev/null || {
        echo "ERROR: shellcheck not installed" >&2
        exit 1
    }
    while IFS= read -r f; do
        dialect=$(shellcheck_dialect "$f")
        case "$dialect" in
        bash) bash_files+=("$f") ;;
        dash) dash_files+=("$f") ;;
        *) continue ;;
        esac
        count=$((count + 1))
    done < <(list_scripts)
    if [ "${#bash_files[@]}" -gt 0 ]; then
        shellcheck --severity=warning --shell=bash -x --format=gcc "${bash_files[@]}" || rc=1
    fi
    if [ "${#dash_files[@]}" -gt 0 ]; then
        shellcheck --severity=warning --shell=dash -x --format=gcc "${dash_files[@]}" || rc=1
    fi
    [ "$rc" = 0 ] && echo "shellcheck (warning): OK ($count scripts)"
    return "$rc"
}

gate_embed() {
    local rc=0
    local allow_missing=${GOLDEN_EMBED_ALLOW_MISSING_ASSETS:-0}
    case "$allow_missing" in
    0|1) ;;
    *)
        echo "ERROR: GOLDEN_EMBED_ALLOW_MISSING_ASSETS must be 0 or 1" >&2
        return 1
        ;;
    esac
    # Tracked scripts are templates: payloads are generated into dist/golden.
    if git grep -I -q -E "^EMBED_B64_[A-Z0-9_]+='[^']+'" -- '*.sh'; then
        echo "ERROR: tracked scripts still embed base64 payloads:" >&2
        git grep -I -l -E "^EMBED_B64_[A-Z0-9_]+='[^']+'" -- '*.sh' >&2
        rc=1
    fi
    local efi=${GOLDEN_EFI:-dist/grub/BOOTX64-2.14-generic.EFI}
    local sb=${GOLDEN_SB_DIR:-dist/sb}
    local explicit_missing=0 missing=""
    if [ -n "${GOLDEN_EFI:-}" ] && [ ! -f "$efi" ]; then
        echo "ERROR: GOLDEN_EFI does not exist: $efi" >&2
        rc=1
        explicit_missing=1
    fi
    if [ -n "${GOLDEN_SB_DIR:-}" ] && [ ! -d "$sb" ]; then
        echo "ERROR: GOLDEN_SB_DIR does not exist: $sb" >&2
        rc=1
        explicit_missing=1
    fi
    if [ ! -f "$efi" ]; then
        missing="$efi"
    fi
    if [ ! -d "$sb" ]; then
        missing="${missing:+$missing, }$sb"
    fi
    if [ -n "$missing" ]; then
        if [ "$allow_missing" = 1 ] && [ "$explicit_missing" = 0 ]; then
            echo "WARNING: embed asset verification SKIPPED: missing $missing" >&2
            echo "WARNING: GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1 allows this skip; run the golden job for the full embed check" >&2
        elif [ "$explicit_missing" = 0 ]; then
            echo "ERROR: embed assets missing: $missing" >&2
            echo "ERROR: fetch GRUB/Secure Boot assets or set GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1 to skip explicitly" >&2
            rc=1
        fi
    else
        local tmp
        tmp=$(mktemp -d "${TMPDIR:-/tmp}/golden-embed.XXXXXX")
        if python3 golden/shared/embed-components.py --out "$tmp" --efi "$efi" --sb-dir "$sb" &&
            python3 test/shared/verify-embed.py --dir "$tmp" --efi "$efi" --sb-dir "$sb"; then
            echo "embed: generated scripts match their sources"
        else
            rc=1
        fi
        rm -rf "$tmp"
    fi
    return "$rc"
}

gate_regress() {
    bash test/shared/test-golden-script-regressions.sh
    bash test/shared/test-boot-chain-regressions.sh
    bash test/shared/test-secureboot-build.sh
    bash test/shared/test-secureboot-tools.sh
    bash test/test-nvmeof-connect.sh
    if command -v bash >/dev/null; then
        SHELL_UNDER_TEST=bash bash test/test-nvmeof-connect.sh
    fi
    bash test/archlinux/test-nvmeof-dhcp-iface.sh
    if command -v bash >/dev/null; then
        bash test/archlinux/test-nvmeof-dhcp-iface.sh bash
    fi
    echo "regressions: OK"
}

gate_boot() {
    # Cache the checks that must hold for kernel-segment TLS to work in an
    # initramfs: tlshd has to be told where the hook put its config, and the
    # AEAD modules used by kTLS have to be present (the kernel cannot load
    # them from the root filesystem before root is mounted).
    local rc=0 hook=initramfs-nvmeof/initramfs/hooks/nvmeof
    local localtop=initramfs-nvmeof/initramfs/scripts/local-top/nvmeof
    local runtime=initramfs-nvmeof/nvmeof-runtime
    grep -q -- 'nvmeof_connect_session()' "$runtime" || {
        echo "ERROR: $runtime does not provide the shared session helper" >&2
        rc=1
    }
    grep -q -- 'tlshd "$extra" -c "$conf"' "$runtime" || {
        echo "ERROR: $runtime does not pass the shipped tlshd config" >&2
        rc=1
    }
    grep -q -- 'keyctl session -' "$runtime" || {
        echo "ERROR: $runtime does not run tlshd and connect in one session" >&2
        rc=1
    }
    grep -q -- 'cp -a /etc/tlshd/config' "$hook" || {
        echo "ERROR: $hook does not ship /etc/tlshd/config" >&2
        rc=1
    }
    local m
    for m in gcm ccm chacha20poly1305 ghash-generic; do
        grep -q -- " ${m} " "$hook" || {
            echo "ERROR: $hook does not add the kTLS cipher $m" >&2
            rc=1
        }
    done
    for setup in golden/shared/golden-common.sh \
        golden/fedora44/golden-image-setup-fedora44.sh; do
        grep -q -- 'instmods gcm ccm chacha20poly1305 ghash_generic' "$setup" || {
            echo "ERROR: $setup does not add the kTLS ciphers" >&2
            rc=1
        }
    done
    grep -q -- 'nvmeof_connect_session --connect' golden/shared/golden-common.sh || {
        echo "ERROR: dracut hook does not use the shared session helper" >&2
        rc=1
    }
    # Arch runs mkinitcpio hooks instead; the same kernel-stage TLS contract
    # applies there.
    local arch_install=golden/archlinux/mkinitcpio-nvmeof/install/nvmeof
    local arch_hook=golden/archlinux/mkinitcpio-nvmeof/hooks/nvmeof
    grep -q -- 'add_file /etc/tlshd/config' "$arch_install" || {
        echo "ERROR: $arch_install does not ship /etc/tlshd/config" >&2
        rc=1
    }
    for m in gcm ccm chacha20poly1305 ghash_generic aesni_intel; do
        grep -q -- " $m " "$arch_install" || {
            echo "ERROR: $arch_install does not add the kTLS cipher $m" >&2
            rc=1
        }
    done
    grep -q -- 'nvmeof_connect_session --connect' "$arch_hook" || {
        echo "ERROR: $arch_hook does not use the shared session helper" >&2
        rc=1
    }
    # The shared runtime carries NBFT/NBCT parsing, static network setup,
    # readiness waits and tlshd startup for every adapter. Each integration
    # must ship it at /usr/libexec/nvmeof-runtime and fail closed without it.
    [ -f initramfs-nvmeof/nvmeof-runtime ] || {
        echo "ERROR: initramfs-nvmeof/nvmeof-runtime is missing" >&2
        rc=1
    }
    grep -q -- '/usr/libexec/nvmeof-runtime' "$hook" || {
        echo "ERROR: $hook does not ship /usr/libexec/nvmeof-runtime" >&2
        rc=1
    }
    grep -q -- '^\. /usr/libexec/nvmeof-runtime$' "$localtop" || {
        echo "ERROR: $localtop does not source /usr/libexec/nvmeof-runtime" >&2
        rc=1
    }
    grep -q -- 'add_file /usr/libexec/nvmeof-runtime' "$arch_install" || {
        echo "ERROR: $arch_install does not ship /usr/libexec/nvmeof-runtime" >&2
        rc=1
    }
    grep -q -- '^    \. /usr/libexec/nvmeof-runtime$' "$arch_hook" || {
        echo "ERROR: $arch_hook does not source /usr/libexec/nvmeof-runtime" >&2
        rc=1
    }
    grep -q -- 'EMBED_B64_RUNTIME' golden/shared/golden-common.sh || {
        echo "ERROR: golden-common.sh does not embed the shared runtime" >&2
        rc=1
    }
    grep -q -- 'install -m 0644 "$COMPONENT_DIR/nvmeof-runtime" /usr/libexec/nvmeof-runtime' golden/shared/golden-common.sh || {
        echo "ERROR: golden-common.sh does not install the shared runtime" >&2
        rc=1
    }
    if grep -nE '(^|[[:space:]])eval[[:space:]]' "$localtop" "$arch_hook" initramfs-nvmeof/nvmeof-runtime; then
        echo "ERROR: initramfs adapters must not eval firmware-controlled fields" >&2
        rc=1
    fi
    bash test/shared/test-initramfs-guard.sh || rc=1
    bash test/shared/test-golden-esp.sh || rc=1
    [ "$rc" = 0 ] && echo "boot components: OK"
    return "$rc"
}

gate_pcap() {
    python3 test/shared/test_pcap_flows.py
    echo "pcap flows: OK"
}

gate_replay() {
    local url commit src patch ref rel
    url=$(sed -n 's/^UPSTREAM_URL="\${UPSTREAM_URL:-\(.*\)}"$/\1/p' build/build.sh)
    commit=$(sed -n 's/^UPSTREAM_COMMIT="\${UPSTREAM_COMMIT:-\(.*\)}"$/\1/p' build/build.sh)
    [ -n "$url" ] && [ -n "$commit" ] || {
        echo "ERROR: cannot read UPSTREAM_URL/UPSTREAM_COMMIT from build/build.sh" >&2
        exit 1
    }
    REPLAY_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ipxe-replay.XXXXXX")
    trap 'rm -rf "${REPLAY_TMP:-}"' EXIT
    src=$REPLAY_TMP
    echo "replay: $url @ $commit"
    git clone --filter=blob:none --no-checkout "$url" "$src" >/dev/null
    git -C "$src" fetch --depth 1 "$url" "$commit" >/dev/null
    git -C "$src" checkout --force FETCH_HEAD
    git -C "$src" clean -fdxq
    for patch in "$ROOT"/patches/*.patch; do
        git -C "$src" apply --check "$patch"
        git -C "$src" apply "$patch"
    done
    echo "replay: $(ls "$ROOT"/patches/*.patch | wc -l) patches applied"
    local n=0 rel
    while IFS= read -r rel; do
        [ -f "$ROOT/reference/$rel" ] || {
            echo "ERROR: reference/$rel missing for a patch target" >&2
            exit 1
        }
    done < <(grep -h '^+++ b/' "$ROOT"/patches/*.patch |
             sed 's|^+++ b/||' | LC_ALL=C sort -u)
    while IFS= read -r -d '' ref; do
        rel=${ref#reference/}
        cmp -s "$ref" "$src/$rel" || {
            echo "ERROR: reference/$rel differs from the replayed tree" >&2
            exit 1
        }
        n=$((n + 1))
    done < <(find reference -type f -print0)
    echo "replay: reference/ matches ($n files)"
}

gate_build() {
    ./build/build.sh
    ( cd dist && sha256sum -c SHA256SUMS )
}

case "${1:-}" in
layout) gate_layout ;;
syntax) gate_syntax ;;
shellcheck) gate_shellcheck ;;
embed) gate_embed ;;
regress) gate_regress ;;
boot) gate_boot ;;
pcap) gate_pcap ;;
replay) gate_replay ;;
build) gate_build ;;
*)
    echo "usage: $0 <layout|syntax|shellcheck|embed|regress|boot|pcap|replay|build>" >&2
    exit 1
    ;;
esac
