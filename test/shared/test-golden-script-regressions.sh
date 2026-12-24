#!/bin/bash
# test-golden-script-regressions.sh - regression tests for the golden image
# setup scripts.
#
# Usage: bash test/shared/test-golden-script-regressions.sh
#
# Each case runs the shared-library function or the extracted distribution
# function against stubbed external commands and fixture files. The cases
# cover the failures fixed while bringing up the Secure Boot distribution
# matrix: the stage D BLS guard, the ESP configfile path, the Leap 16 package
# mirror switch, the pipefail early-exit checks, and the tlshd PSK symbol scan.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0

pass() { echo "PASS: $*"; }
bad() {
    echo "FAIL: $*" >&2
    fail=1
}

#[1] Stage D must not abort when /boot/loader/entries is absent; the original
# "[ -d ... ] && golden_update_bls_cmdline" line exited under errexit.
marker=$TMP/bls-called
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    golden_update_bls_cmdline() { echo called >>"$marker"; }
    golden_update_bls_if_present "$TMP/no-bls-entries" || exit 1
    [ ! -e "$marker" ] || exit 1
    mkdir -p "$TMP/bls-entries"
    golden_update_bls_if_present "$TMP/bls-entries" || exit 1
    [ "$(wc -l <"$marker")" -eq 1 ] || exit 1
); then
    pass "stage D continues without BLS entries and updates them when present"
else
    bad "stage D exits or skips the BLS update"
fi

# [1b] The fallback updater must honour the entries directory argument instead
# of the hard-coded /boot/loader/entries, and merge the SAN arguments into the
# existing options line and the kernel cmdline file. The stub grubby shadows a
# host binary and fails, so every call must reach the Python fallback.
mkdir -p "$TMP/bls-real" "$TMP/nogrubby"
cat >"$TMP/nogrubby/grubby" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${GRUBBY_MARKER:?}"
exit 1
EOF
chmod 755 "$TMP/nogrubby/grubby"
printf 'title one\nversion one\noptions root=UUID=abc ro quiet\n' >"$TMP/bls-real/one.conf"
printf 'title two\nversion two\n' >"$TMP/bls-real/two.conf"
printf 'root=UUID=abc ro\n' >"$TMP/kernel-cmdline"
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    PATH=$TMP/nogrubby:/usr/bin:/bin
    GRUB_ARGS='net.ifnames=0 ip=dhcp'
    GOLDEN_KERNEL_CMDLINE=$TMP/kernel-cmdline
    GRUBBY_MARKER=$TMP/grubby-called
    export PATH GRUB_ARGS GOLDEN_KERNEL_CMDLINE GRUBBY_MARKER
    golden_update_bls_cmdline "$TMP/bls-real" || exit 1
    golden_update_bls_cmdline "$TMP/bls-real" || exit 1
    [ -f "$TMP/grubby-called" ] || exit 1
    [ "$(wc -l <"$TMP/grubby-called")" -eq 2 ] || exit 1
    grep -q -- '--update-kernel=ALL' "$TMP/grubby-called" || exit 1
    grep -Fxq 'options root=UUID=abc ro quiet net.ifnames=0 ip=dhcp' \
        "$TMP/bls-real/one.conf" || exit 1
    [ "$(wc -l <"$TMP/bls-real/two.conf")" -eq 2 ] || exit 1
    grep -Fxq 'root=UUID=abc ro net.ifnames=0 ip=dhcp' "$TMP/kernel-cmdline" || exit 1
) >"$TMP/bls-real.log" 2>&1; then
    pass "BLS fallback updater merges SAN arguments into the given entries directory"
else
    bad "BLS fallback updater ignores the entries directory or the cmdline file"
    cat "$TMP/bls-real.log" >&2
    if [ -f "$TMP/grubby-called" ]; then
        echo "grubby stub calls:" >&2
        cat "$TMP/grubby-called" >&2
    fi
fi

# [2] The ESP stub must address the distro config with an absolute path both
# when /boot is the root filesystem and when it is a separate mount.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/findmnt" <<'EOF'
#!/bin/bash
case "$2" in
SOURCE) echo "${STUB_SRC:?}" ;;
TARGET) echo "${STUB_MNT:?}" ;;
esac
EOF
cat >"$TMP/bin/blkid" <<'EOF'
#!/bin/bash
echo 11111111-2222-3333-4444-555555555555
EOF
chmod 755 "$TMP/bin/findmnt" "$TMP/bin/blkid"

install_case() { # name config mount want_rel
    local name=$1 cfg=$2 mnt=$3 want=$4
    local esp=$TMP/esp-$name shim=$TMP/shim-$name.efi grub=$TMP/grub-$name.efi
    mkdir -p "$esp/EFI/BOOT" "$(dirname "$cfg")"
    : >"$cfg"
    printf 'shim\n' >"$shim"
    printf 'grub\n' >"$grub"
    (
        set -euo pipefail
        # shellcheck source=golden/shared/golden-common.sh
        . "$ROOT/golden/shared/golden-common.sh"
        export PATH=$TMP/bin:$PATH STUB_SRC=/dev/vda3 STUB_MNT=$mnt
        GRUB_CFG=$cfg
        SB_GRUB_ALIAS=grub.efi
        install_sb_chain "$esp" "$shim" "$grub" || exit 1
        grep -Fx "configfile $want" "$esp/EFI/BOOT/grub.cfg" || exit 1
        cmp -s "$esp/EFI/BOOT/grubx64.efi" "$grub" || exit 1
        cmp -s "$esp/EFI/BOOT/grub.efi" "$grub" || exit 1
        grep -Fx "search --no-floppy --fs-uuid --set=root 11111111-2222-3333-4444-555555555555" \
            "$esp/EFI/BOOT/grub.cfg" || exit 1
    ) >"$TMP/install-$name.log" 2>&1
}

if install_case root "$TMP/rootfs/boot/grub/grub.cfg" / "$TMP/rootfs/boot/grub/grub.cfg"; then
    pass "ESP configfile path is absolute for a root-mounted /boot"
else
    bad "ESP configfile path is missing the leading slash for a root-mounted /boot"
    cat "$TMP/install-root.log" >&2
fi
if install_case bootfs "$TMP/bootfs/grub2/grub.cfg" "$TMP/bootfs" /grub2/grub.cfg; then
    pass "ESP configfile path is relative to a separate /boot mount"
else
    bad "ESP configfile path is wrong for a separate /boot mount"
    cat "$TMP/install-bootfs.log" >&2
fi

# [3] Stage F must report connection references under a closed pipe. The old
# pipeline ended in "grep -q", which let the upstream greps die of SIGPIPE and
# turned real hits into the "no nvme://" branch.
sed -n '/^phase_f() {/,/^}$/p' "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etc|g" >"$TMP/phase_f.sh"
mkdir -p "$TMP/etc/default" "$TMP/etc/ssl"
echo localhost >"$TMP/etc/hostname"
: >"$TMP/etc/hosts"
: >"$TMP/etc/fstab"
: >"$TMP/etc/default/grub"
i=0
while [ "$i" -lt 3000 ]; do
    echo "options traddr=10.0.0.1" >"$TMP/etc/hit-$i.conf"
    i=$((i + 1))
done
echo "options traddr=10.0.0.1" >"$TMP/etc/ssl/ignored.conf"

phase_f_out=$(
    (
        set -euo pipefail
        log() { :; }
        # shellcheck source=/dev/null
        . "$TMP/phase_f.sh"
        phase_f
    ) 2>&1
)
phase_f_rc=$?
hits=$(printf '%s\n' "$phase_f_out" | grep -c "^$TMP/etc/hit-" || true)
if [ "$phase_f_rc" -eq 0 ] &&
    printf '%s\n' "$phase_f_out" | grep -Fq "WARN: possible connection hard-coding under $TMP/etc" &&
    [ "$hits" -ge 1 ] && [ "$hits" -le 5 ] &&
    ! printf '%s\n' "$phase_f_out" | grep -Fq "$TMP/etc/ssl/ignored.conf"; then
    pass "stage F keeps the connection warnings when the pipe closes early"
else
    bad "stage F drops or over-reports connection hits (rc=$phase_f_rc, hits=$hits)"
fi

# [4] The Leap 16 mirror switch must disable the ZYpp service that would
# rewrite the repositories, rewrite both download and cdn hosts, and disable
# repositories that stay outside the mirror.
sed -n '/^apply_sources() {/,/^}$/p' \
    "$ROOT/golden/opensuse-leap16/golden-image-setup-leap16.sh" |
    sed "s|/etc/zypp|$TMP/zypp|g" >"$TMP/apply_sources.sh"
mkdir -p "$TMP/zypp/services.d" "$TMP/zypp/repos.d"
cat >"$TMP/zypp/services.d/leap.service" <<'EOF'
[service]
enabled=1
url=https://cdn.opensuse.org/services/leap
EOF
cat >"$TMP/zypp/repos.d/download.repo" <<'EOF'
[repo]
enabled=1
baseurl=https://download.opensuse.org/distribution/leap/16.0/repo/oss/
EOF
cat >"$TMP/zypp/repos.d/cdn.repo" <<'EOF'
[repo]
enabled=1
baseurl=https://cdn.opensuse.org/update/leap/16.0/oss/
EOF
cat >"$TMP/zypp/repos.d/other.repo" <<'EOF'
[repo]
enabled=1
baseurl=https://example.invalid/repo/
EOF
mkdir -p "$TMP/zypper-bin"
cat >"$TMP/zypper-bin/zypper" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod 755 "$TMP/zypper-bin/zypper"

if (
    set -euo pipefail
    export PATH=$TMP/zypper-bin:$PATH
    KEEP_SOURCES=0
    MIRROR=https://mirror.example/opensuse
    # shellcheck source=/dev/null
    . "$TMP/apply_sources.sh"
    apply_sources || exit 1
    grep -Fxq 'enabled=0' "$TMP/zypp/services.d/leap.service" || exit 1
    grep -Fq "baseurl=$MIRROR/distribution/leap/16.0/repo/oss/" "$TMP/zypp/repos.d/download.repo" || exit 1
    grep -Fxq 'enabled=1' "$TMP/zypp/repos.d/download.repo" || exit 1
    grep -Fq "baseurl=$MIRROR/update/leap/16.0/oss/" "$TMP/zypp/repos.d/cdn.repo" || exit 1
    grep -Fxq 'enabled=1' "$TMP/zypp/repos.d/cdn.repo" || exit 1
    grep -Fxq 'enabled=0' "$TMP/zypp/repos.d/other.repo" || exit 1
    for f in "$TMP"/zypp/services.d/*.service "$TMP"/zypp/repos.d/*.repo; do
        [ -f "$f.golden-bak" ] || exit 1
    done
) >"$TMP/leap.log" 2>&1; then
    pass "Leap 16 mirror switch disables the service and pins every repository"
else
    bad "Leap 16 mirror switch leaves repositories or the ZYpp service active"
    cat "$TMP/leap.log" >&2
fi

# [5] tlshd must be accepted when the symbol is present even if grep closes the
# pipe first. A fake nm writes the symbol and then fills the pipe.
mkdir -p "$TMP/nm-ok" "$TMP/nm-bad"
cat >"$TMP/nm-ok/nm" <<'EOF'
#!/bin/bash
echo "0000000000000000 T gnutls_psk_allocate_client_credentials"
i=0
while [ "$i" -lt 20000 ]; do
    echo "0000000000000000 T filler_$i"
    i=$((i + 1))
done
EOF
cat >"$TMP/nm-bad/nm" <<'EOF'
#!/bin/bash
i=0
while [ "$i" -lt 20000 ]; do
    echo "0000000000000000 T filler_$i"
    i=$((i + 1))
done
EOF
chmod 755 "$TMP/nm-ok/nm" "$TMP/nm-bad/nm"
: >"$TMP/tlshd"

if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    PATH=$TMP/nm-ok:$PATH
    export PATH
    golden_tlshd_has_psk "$TMP/tlshd"
); then
    pass "tlshd PSK symbol passes with a closed pipe"
else
    bad "tlshd PSK symbol is lost when the consumer exits early"
fi
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    PATH=$TMP/nm-bad:$PATH
    export PATH
    ! golden_tlshd_has_psk "$TMP/tlshd"
); then
    pass "tlshd without the PSK symbol is rejected"
else
    bad "tlshd without the PSK symbol is accepted"
fi
# The control producer must be an external command: a Bash loop keeps running
# after EPIPE in some environments, while head exits non-zero when the pipe
# closes.
if ( set -o pipefail
    ! { printf '%s\n' gnutls_psk_allocate_client_credentials
        head -c 4194304 /dev/zero 2>/dev/null
      } | grep -q gnutls_psk_allocate_client_credentials
); then
    pass "the previous pipeline form fails on the same input (non-vacuous test)"
else
    bad "the previous pipeline form unexpectedly passes; check the fixture"
fi

# [6] dracut --omit "drm" needs its dependent module plymouth in the omit list
# too; otherwise dracut fails module-closure resolution when plymouth is
# installed (Fedora 44 installs it).
for dracut_script in \
    "$ROOT/golden/fedora44/golden-image-setup-fedora44.sh" \
    "$ROOT/golden/shared/golden-common.sh"; do
    dracut_args=$(sed -n '/dracut --force --no-hostonly/,/--kver/p' "$dracut_script" | tr '\n' ' ')
    case "$dracut_args" in
    *'--omit "nvmf drm plymouth"'*) pass "dracut invocation omits drm with dependent plymouth ($(basename "$dracut_script"))" ;;
    *) bad "dracut invocation omits drm without plymouth ($(basename "$dracut_script"))" ;;
    esac
done

# [9] The Arch mkinitcpio install hook must ship only the nvme-cli plugins
# nbft-connect uses: cmds-fabrics.so (connect/connect-all) and cmds-nbft.so
# (nbft show), preserving the versioned plugin path and excluding vendor
# plugins such as nvidia.so.
arch_case=$TMP/arch-install
mkdir -p "$arch_case/nvme-cli/3.3/plugins"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-other.so"
: > "$arch_case/nvme-cli/3.3/plugins/nvidia.so"
sed "s|/usr/lib/nvme-cli|$arch_case/nvme-cli|g" \
    "$ROOT/golden/archlinux/mkinitcpio-nbft/install/nbft" > "$arch_case/install"
assert_rc=0
(
    set -euo pipefail
    log=$arch_case/addfile.log
    : > "$log"
    add_file() { printf '%s\t%s\n' "$1" "$2" >> "$log"; }
    add_binary() { :; }
    add_module() { :; }
    add_runscript() { :; }
    modinfo() { return 1; }
    ldconfig() { :; }
    # shellcheck source=/dev/null
    . "$arch_case/install"
    build
    grep -Fxq "$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so	$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so" "$log"
    grep -Fxq "$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so	$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so" "$log"
    ! grep -Fq 'nvidia.so' "$log"
    ! grep -Fq 'cmds-other.so' "$log"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "Arch mkinitcpio hook packs only cmds-fabrics.so and cmds-nbft.so plugins"
else
    bad "Arch mkinitcpio hook packs extra vendor plugins or omits required plugins"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$arch_case/addfile.log" >&2 2>/dev/null || true
fi

if [ "$fail" -eq 0 ]; then
    echo "test-golden-script-regressions: OK"
else
    exit 1
fi
