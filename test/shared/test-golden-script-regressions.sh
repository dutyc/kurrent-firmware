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
# existing options line and the kernel cmdline file while dropping the
# GRUB_DROP_WORDS tokens. The stub grubby shadows a host binary and fails, so
# every call must reach the Python fallback.
mkdir -p "$TMP/bls-real" "$TMP/nogrubby"
cat >"$TMP/nogrubby/grubby" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${GRUBBY_MARKER:?}"
exit 1
EOF
chmod 755 "$TMP/nogrubby/grubby"
printf 'title one\nversion one\noptions root=UUID=abc ro quiet rhgb\n' >"$TMP/bls-real/one.conf"
printf 'title two\nversion two\n' >"$TMP/bls-real/two.conf"
printf 'root=UUID=abc ro quiet\n' >"$TMP/kernel-cmdline"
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
    grep -Fq -- '--remove-args=quiet rhgb' "$TMP/grubby-called" || exit 1
    grep -Fxq 'options root=UUID=abc ro net.ifnames=0 ip=dhcp' \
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

# Phase D must update a GRUB_CMDLINE_LINUX_DEFAULT override in grub.d too:
# Ubuntu cloud images ship /etc/default/grub.d/50-cloudimg-settings.cfg, which
# would otherwise discard the SAN parameters written into /etc/default/grub.
sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcD|g" >"$TMP/phase_d.sh"
mkdir -p "$TMP/etcD/default/grub.d" "$TMP/binD"
cat >"$TMP/etcD/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0"
EOF
cat >"$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=ttyS0"
EOF
cat >"$TMP/binD/update-grub" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/binD/update-grub"
phase_d_out=$(
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binD:$PATH" GRUB_ARGS="net.ifnames=0 ip=dhcp nvmeof_auto console=ttyS0,115200"             GRUB_DEFAULT_ONLY=1 GRUB_DROP_WORDS="quiet rhgb" CONSOLE=console=ttyS0,115200             PHASE_E_LVM_PARAM=0 GRUB_REGEN=update-grub
        # shellcheck source=/dev/null
        . "$TMP/phase_d.sh"
        phase_d
    ) 2>&1
)
phase_d_rc=$?
if [ "$phase_d_rc" -eq 0 ] &&
    grep -Fq 'net.ifnames=0' "$TMP/etcD/default/grub" &&
    grep -Fq 'net.ifnames=0' "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" &&
    grep -Fq 'ip=dhcp' "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" &&
    grep -Fq 'nvmeof_auto' "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" &&
    grep -Fq 'console=ttyS0,115200' "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" &&
    ! grep -Fq 'quiet' "$TMP/etcD/default/grub" &&
    ! grep -Fq 'quiet' "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg"; then
    pass "phase D updates the cloud-img GRUB drop-in"
else
    bad "phase D leaves a grub.d override without SAN parameters (rc=$phase_d_rc)"
    printf '%s\n' "$phase_d_out" >&2
    cat "$TMP/etcD/default/grub" "$TMP/etcD/default/grub.d/50-cloudimg-settings.cfg" >&2 2>/dev/null || true
    cat "$TMP/phase_d.sh" >&2
fi

# Phase D must keep a token out of both GRUB keys when the distribution merges
# GRUB_CMDLINE_LINUX and GRUB_CMDLINE_LINUX_DEFAULT (SUSE grub2-mkconfig does),
# otherwise systemd generators see duplicate arguments; repeat runs stay
# idempotent and a LINUX-only distribution keeps its single key.
run_phase_d_fixture() {
    local args="$1"
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binLeap:$PATH" GRUB_ARGS="$args" GRUB_DEFAULT_ONLY=0 \
            GRUB_DROP_WORDS="quiet rhgb" CONSOLE=console=ttyS0,115200 \
            PHASE_E_LVM_PARAM=0 GRUB_REGEN=update-grub
        # shellcheck source=/dev/null
        . "$TMP/phase_d_leap.sh"
        phase_d
    ) 2>&1
}
sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcLeap|g" >"$TMP/phase_d_leap.sh"
mkdir -p "$TMP/etcLeap/default/grub.d" "$TMP/binLeap"
cat >"$TMP/binLeap/update-grub" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/binLeap/update-grub"
cat >"$TMP/etcLeap/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="mitigations=auto security=selinux"
GRUB_CMDLINE_LINUX="console=ttyS0,115200 quiet"
EOF
leap_first=$(run_phase_d_fixture \
    "net.ifnames=0 ip=dhcp systemd.mask=NetworkManager.service")
leap_rc=$?
leap_before=$(sha256sum "$TMP/etcLeap/default/grub")
leap_second=$(run_phase_d_fixture \
    "net.ifnames=0 ip=dhcp systemd.mask=NetworkManager.service")
leap_next_rc=$?
leap_after=$(sha256sum "$TMP/etcLeap/default/grub")
if [ "$leap_rc" -eq 0 ] && [ "$leap_next_rc" -eq 0 ] &&
    [ "$leap_before" = "$leap_after" ] &&
    python3 - "$TMP/etcLeap/default/grub" <<'PYCHECK'
import sys

values = {}
for line in open(sys.argv[1]):
    for key in ('GRUB_CMDLINE_LINUX', 'GRUB_CMDLINE_LINUX_DEFAULT'):
        if line.startswith(key + '='):
            values[key] = line.split('=', 1)[1].strip().strip('"')
combined = (
    values.get('GRUB_CMDLINE_LINUX', '')
    + ' '
    + values.get('GRUB_CMDLINE_LINUX_DEFAULT', '')
).split()
required = (
    'net.ifnames=0',
    'ip=dhcp',
    'systemd.mask=NetworkManager.service',
    'console=ttyS0,115200',
    'mitigations=auto',
    'security=selinux',
)
for token in required:
    if combined.count(token) != 1:
        raise SystemExit(f'{token} appears {combined.count(token)} times')
for token in ('quiet', 'rhgb'):
    if token in combined:
        raise SystemExit(f'{token} was not dropped')
linux = values.get('GRUB_CMDLINE_LINUX', '').split()
if any(t in ('net.ifnames=0', 'ip=dhcp', 'systemd.mask=NetworkManager.service')
       for t in linux):
    raise SystemExit(f'SAN token leaked into non-canonical key: {linux}')
if 'net.ifnames=0' not in values.get('GRUB_CMDLINE_LINUX_DEFAULT', '').split():
    raise SystemExit('canonical DEFAULT key lacks SAN tokens')
PYCHECK
then
    pass "phase D deduplicates merged SUSE GRUB keys and stays idempotent"
else
    bad "phase D duplicates SUSE GRUB tokens or rewrites idempotent input"
    printf '%s\n%s\n' "$leap_first" "$leap_second" >&2
    cat "$TMP/etcLeap/default/grub" >&2 2>/dev/null || true
fi

sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcFed|g" >"$TMP/phase_d_fed.sh"
mkdir -p "$TMP/etcFed/default/grub.d" "$TMP/binFed"
cat >"$TMP/binFed/update-grub" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/binFed/update-grub"
cat >"$TMP/etcFed/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX="rhgb quiet console=ttyS0"
EOF
fed_out=$(
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binFed:$PATH" GRUB_ARGS="net.ifnames=0 ip=dhcp" \
            GRUB_DEFAULT_ONLY=0 GRUB_DROP_WORDS="quiet rhgb" \
            CONSOLE=console=ttyS0,115200 PHASE_E_LVM_PARAM=0 \
            GRUB_REGEN=update-grub
        # shellcheck source=/dev/null
        . "$TMP/phase_d_fed.sh"
        phase_d
    ) 2>&1
)
fed_rc=$?
if [ "$fed_rc" -eq 0 ] &&
    ! grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$TMP/etcFed/default/grub" &&
    python3 - "$TMP/etcFed/default/grub" <<'PYCHECK'
import sys

values = {}
for line in open(sys.argv[1]):
    if line.startswith('GRUB_CMDLINE_LINUX='):
        values['LINUX'] = line.split('=', 1)[1].strip().strip('"')
tokens = values.get('LINUX', '').split()
required = ('net.ifnames=0', 'ip=dhcp', 'console=ttyS0,115200', 'console=ttyS0')
for token in required:
    if tokens.count(token) != 1:
        raise SystemExit(f'{token} appears {tokens.count(token)} times')
for token in ('quiet', 'rhgb'):
    if token in tokens:
        raise SystemExit(f'{token} was not dropped')
PYCHECK
then
    pass "phase D keeps a LINUX-only GRUB cmdline in its existing key"
else
    bad "phase D mishandles a LINUX-only GRUB cmdline (rc=$fed_rc)"
    printf '%s\n' "$fed_out" >&2
    cat "$TMP/etcFed/default/grub" >&2 2>/dev/null || true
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

# [6] The generated dracut 95nvmeof hook must select the address family of the
# NBCT/NBFT target instead of waiting for IPv4 only: systemd-networkd writes a
# family-specific 09-nvmeof.network, NetworkManager writes a keyfile for IPv6 and
# restarts the initrd unit (nm-initrd.service, not the masked NetworkManager.service),
# and static NBFT entries are applied before the wait (IPv6 by prefix length, IPv4
# by netmask). The package-independent NetworkManager fixture mirrors the generated
# ip=dhcp profile and its IPv4-required timeout teardown in an IPv6-only lab.
dracut_entries_empty=$TMP/dracut-entries-empty
: > "$dracut_entries_empty"
dracut_entries_v6static=$TMP/dracut-entries-v6static
cat > "$dracut_entries_v6static" <<'EOF'
eth0|52:54:00:aa:bb:01|static|ipv6||2001:db8::20|64||2001:db8::1||
EOF
dracut_entries_v4static=$TMP/dracut-entries-v4static
cat > "$dracut_entries_v4static" <<'EOF'
eth0|52:54:00:aa:bb:01|static|ipv4||192.0.2.20|24|255.255.255.0|192.0.2.1||
EOF

setup_dracut_case() { # dir nm_unit family have4 have6 entries_file
    local d=$1 nm=$2 family=$3 have4=$4 have6=$5 entries=$6 mode=nm
    case "$nm" in
    *networkd*) mode=networkd ;;
    esac
    rm -rf "$d"
    mkdir -p "$d/bin" "$d/usr/libexec" "$d/usr/sbin" "$d/run/initramfs" \
        "$d/sys/net/eth0" "$d/tables" "$d/etc/tlshd" "$d/proc" "$d/mod" \
        "$d/net-state" "$d/etc/NetworkManager/system-connections" \
        "$d/run/NetworkManager/system-connections"
    printf '%s\n' 52:54:00:aa:bb:01 > "$d/sys/net/eth0/address"
    : > "$d/etc/tlshd/config"
    cat > "$d/usr/sbin/tlshd" <<'EOF'
#!/bin/sh
exec /bin/sleep 300
EOF
    cat > "$d/bin/keyctl" <<EOF
#!/bin/sh
echo "\$*" >> "$d/keyctl.log"
if [ "\$1" = "session" ]; then
    shift 2
    exec "\$@"
fi
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/sleep"
    printf 'quiet nvmeof_auto\n' > "$d/cmdline"
    : > "$d/tables/NBFT"
    cp "$entries" "$d/entries"
    [ "$have4" = 1 ] && : > "$d/net-state/ipv4"
    [ "$have6" = 1 ] && : > "$d/net-state/ipv6"
    if [ "$mode" = nm ]; then
        # Real nm-initrd-generator -- ip=dhcp output: IPv4 is required and a
        # DHCPv4 timeout tears the whole connection (and its IPv6 address) down.
        cat > "$d/run/NetworkManager/system-connections/default_connection.nmconnection" <<'EOF'
[connection]
id=Wired Connection
uuid=11e235ac-9fe8-4225-a510-c4ccae00bf9a
type=ethernet
autoconnect-priority=-100
autoconnect-retries=1
multi-connect=3
wait-device-timeout=60000

[ethernet]

[ipv4]
dhcp-timeout=90
may-fail=false
method=auto

[ipv6]
dhcp-timeout=90
method=auto
EOF
        chmod 600 "$d/run/NetworkManager/system-connections/default_connection.nmconnection"
    fi
    sed -e "s|@D@|$d|g" > "$d/bin/ip" <<'IP_EOF'
#!/bin/bash
d="@D@"
log="$d/ip.log"
echo "$*" >> "$log"
have4=0
[ -e "$d/net-state/ipv4" ] && have4=1
have6=0
[ -e "$d/net-state/ipv6" ] && have6=1
grep -Eq -- 'addr replace 192\.0\.2\.[0-9]+/' "$log" && have4=1
grep -Eq -- '-6 addr replace 2001:db8::[0-9a-f]+/' "$log" && have6=1
last=${@: -1}
case "$1 $2 $3" in
"-4 addr show")
    [ "$have4" = 1 ] && echo "    inet 192.0.2.20/24 scope global $last"
    ;;
"-6 addr show")
    [ "$have6" = 1 ] && echo "    inet6 2001:db8::20/64 scope global $last"
    ;;
esac
exit 0
IP_EOF
    sed -e "s|@D@|$d|g" -e "s|@NM@|$nm|g" -e "s|@MODE@|$mode|g" \
        > "$d/bin/systemctl" <<'SYSTEMCTL_EOF'
#!/bin/bash
d="@D@"
mode="@MODE@"
nm_unit="@NM@"
log="$d/systemctl.log"
state="$d/net-state"
echo "$*" >> "$log"
action=${1:-}
unit=${2:-}
if [ "$unit" = "NetworkManager.service" ]; then
    echo "Failed to $action NetworkManager.service: Unit NetworkManager.service is masked." >> "$log"
    exit 1
fi
if [ "$unit" != "$nm_unit" ]; then
    echo "Failed to $action $unit: Unit $unit not found." >> "$log"
    exit 1
fi
[ "$action" = "start" ] && exit 0
[ "$action" = "restart" ] || exit 0
if [ "$mode" = "networkd" ]; then
    net="$d/run/systemd/network/09-nvmeof.network"
    [ -f "$net" ] || exit 0
    if grep -Fxq 'DHCP=ipv6' "$net"; then
        : > "$state/ipv6"
        rm -f "$state/ipv4"
    elif grep -Fxq 'DHCP=ipv4' "$net"; then
        : > "$state/ipv4"
        rm -f "$state/ipv6"
    fi
    exit 0
fi
ini_get() {
    awk -v sec="$2" -v key="$3" '
        /^\[/ { insec = ($0 == "[" sec "]"); next }
        insec && index($0, key "=") == 1 {
            sub("^[^=]*=", "")
            print
            exit
        }
    ' "$1"
}
best_prio=
best_file=
for f in "$d/run/NetworkManager/system-connections/"*.nmconnection \
         "$d/etc/NetworkManager/system-connections/"*.nmconnection; do
    [ -f "$f" ] || continue
    prio=$(ini_get "$f" connection autoconnect-priority)
    [ -n "$prio" ] || prio=0
    if [ -z "$best_file" ] || [ "$prio" -gt "$best_prio" ]; then
        best_prio=$prio
        best_file=$f
    fi
done
rm -f "$state/ipv4" "$state/ipv6"
if [ -z "$best_file" ]; then
    echo "selected=none" > "$d/nm-selection"
    exit 0
fi
id=$(ini_get "$best_file" connection id)
method4=$(ini_get "$best_file" ipv4 method)
method6=$(ini_get "$best_file" ipv6 method)
mayfail4=$(ini_get "$best_file" ipv4 may-fail)
{
    echo "selected=$id"
    echo "priority=$best_prio"
    echo "ipv4=$method4"
    echo "ipv6=$method6"
} > "$d/nm-selection"
if [ "$method6" = "auto" ]; then
    if [ "$method4" = "disabled" ] || [ "$mayfail4" != "false" ]; then
        : > "$state/ipv6"
    fi
fi
if [ "$method4" = "auto" ] && [ "$mayfail4" != "false" ]; then
    : > "$state/ipv4"
fi
exit 0
SYSTEMCTL_EOF
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/udevadm"
    cp "$d/bin/udevadm" "$d/bin/modprobe"
    printf '#!/bin/sh\nexit 1\n' > "$d/bin/lvm"
    if [ "$family" = mixed ]; then
        cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo 'nvmeof-connect: ERROR: mixed targets' >&2; exit 2 ;;
--connect) echo 'connect stub'; exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    elif [ "$family" = empty ]; then
        cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) exit 1 ;;
--connect) echo 'connect stub'; exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    elif [ "$family" = invalid ]; then
        cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo 'nvmeof-connect: ERROR: invalid NBCT table' >&2; exit 3 ;;
--connect) echo 'connect stub'; exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    else
        cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo '$family' ;;
--connect) echo 'connect stub'; exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    fi
    chmod 755 "$d/bin/ip" "$d/bin/systemctl" "$d/bin/udevadm" \
        "$d/bin/modprobe" "$d/bin/lvm" "$d/usr/libexec/nvmeof-connect" \
        "$d/bin/keyctl" "$d/bin/sleep" "$d/usr/sbin/tlshd"
    (
        # shellcheck source=golden/shared/golden-common.sh
        . "$ROOT/golden/shared/golden-common.sh"
        if [ "$mode" = nm ]; then
            NVMEOF_SHELL=dash
            golden_write_dracut_module_nm "$d/mod"
        else
            golden_write_nvmeof_hook "$d/mod" "$nm" dash
        fi
    )
    sed -e "s|/run/|$d/run/|g" \
        -e "s|/etc/tlshd|$d/etc/tlshd|g" \
        -e "s|/dev/kmsg|$d/kmsg|g" \
        -e "s|/sys/class/net|$d/sys/net|g" \
        -e "s|/usr/sbin/tlshd|$d/usr/sbin/tlshd|g" \
        "$ROOT/initramfs-nvmeof/nvmeof-runtime" > "$d/nvmeof-runtime"
    sed -e "s|/run/|$d/run/|g" \
        -e "s|/etc/NetworkManager|$d/etc/NetworkManager|g" \
        -e "s|/etc/tlshd|$d/etc/tlshd|g" \
        -e "s|> /dev/kmsg|>> $d/kmsg|g" \
        -e "s|/dev/kmsg|$d/kmsg|g" \
        -e "s|/proc/cmdline|$d/cmdline|g" \
        -e "s|/sys/firmware/acpi/tables|$d/tables|g" \
        -e "s|/sys/class/net|$d/sys/net|g" \
        -e "s|/usr/libexec/nvmeof-connect|$d/usr/libexec/nvmeof-connect|g" \
        -e "s|/usr/libexec/nvmeof-runtime|$d/nvmeof-runtime|g" \
        -e "s|/usr/sbin/tlshd|$d/usr/sbin/tlshd|g" \
        "$d/mod/nvmeof.sh" > "$d/nvmeof.sh"
}
run_dracut_case() {
    local d=$1 rc=0 pid
    PATH="$d/bin:/usr/bin:/bin" bash -c 'sleep() { :; }; . "$1"' _ "$d/nvmeof.sh" \
        > "$d/hook.log" 2>&1 || rc=$?
    pid=$(cat "$d/run/tlshd.pid" 2>/dev/null || true)
    case "$pid" in
    ''|*[!0-9]*) ;;
    *) kill "$pid" 2>/dev/null || true ;;
    esac
    return "$rc"
}

setup_dracut_case "$TMP/dracut-net-v6" systemd-networkd.service ipv6 0 0 \
    "$dracut_entries_empty"
run_dracut_case "$TMP/dracut-net-v6"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-net-v6
    net="$d/run/systemd/network/09-nvmeof.network"
    [ -f "$net" ]
    grep -Fxq 'DHCP=ipv6' "$net"
    grep -Fxq 'IPv6AcceptRA=yes' "$net"
    ! grep -Fq 'DHCP=ipv4' "$net"
    grep -Fq 'restart systemd-networkd.service' "$d/systemctl.log"
    [ -e "$d/net-state/ipv6" ]
    [ ! -e "$d/net-state/ipv4" ]
    grep -Fq -- '-6 addr show dev eth0' "$d/ip.log"
    ! grep -Fq -- '-4 addr show' "$d/ip.log"
    grep -Fq 'target ipv6' "$d/kmsg"
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut networkd IPv6 target configures DHCP=ipv6 and waits IPv6"
else
    bad "dracut networkd IPv6 target forks IPv4 or misses the IPv6 wait"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-net-v6/hook.log" >&2
    cat "$TMP/dracut-net-v6/kmsg" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-net-v4" systemd-networkd.service ipv4 0 0 \
    "$dracut_entries_empty"
run_dracut_case "$TMP/dracut-net-v4"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-net-v4
    net="$d/run/systemd/network/09-nvmeof.network"
    [ -f "$net" ]
    grep -Fxq 'DHCP=ipv4' "$net"
    grep -Fxq 'SendRelease=no' "$net"
    ! grep -Fq 'DHCP=ipv6' "$net"
    grep -Fq 'restart systemd-networkd.service' "$d/systemctl.log"
    [ -e "$d/net-state/ipv4" ]
    [ ! -e "$d/net-state/ipv6" ]
    grep -Fq -- '-4 addr show dev eth0' "$d/ip.log"
    ! grep -Fq -- '-6 addr show' "$d/ip.log"
    grep -Fq 'target ipv4' "$d/kmsg"
    [ -e "$d/run/nvmeof-done" ]
    grep -Fq 'session -' "$d/keyctl.log"
    [ -s "$d/run/tlshd.pid" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut networkd IPv4 target keeps DHCP=ipv4"
else
    bad "dracut networkd IPv4 regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-net-v4/hook.log" >&2
    cat "$TMP/dracut-net-v4/kmsg" >&2 2>/dev/null || true
fi

# Initial IPv6 is absent: the generated ip=dhcp profile requires IPv4 and its
# DHCPv4 timeout tore the connection down. Only restarting the real initrd unit
# (nm-initrd.service; NetworkManager.service is masked) with the IPv6 profile
# restores an address.
setup_dracut_case "$TMP/dracut-nm-v6" nm-initrd.service ipv6 0 0 \
    "$dracut_entries_empty"
run_dracut_case "$TMP/dracut-nm-v6"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-nm-v6
    key="$d/etc/NetworkManager/system-connections/95nvmeof.nmconnection"
    [ -f "$key" ]
    grep -A1 -Fx '[ipv4]' "$key" | grep -Fxq 'method=disabled'
    grep -A1 -Fx '[ipv6]' "$key" | grep -Fxq 'method=auto'
    [ "$(stat -c %a "$key")" = 600 ]
    grep -Fq 'restart nm-initrd.service' "$d/systemctl.log"
    ! grep -Fq 'NetworkManager.service' "$d/systemctl.log"
    grep -Fxq 'selected=hexchora-nvmeof' "$d/nm-selection"
    grep -Fxq 'priority=100' "$d/nm-selection"
    grep -Fxq 'ipv4=disabled' "$d/nm-selection"
    grep -Fxq 'ipv6=auto' "$d/nm-selection"
    [ -e "$d/net-state/ipv6" ]
    [ ! -e "$d/net-state/ipv4" ]
    grep -Fq -- '-6 addr show dev eth0' "$d/ip.log"
    ! grep -Fq -- '-4 addr show' "$d/ip.log"
    grep -Fq 'target ipv6' "$d/kmsg"
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut NetworkManager IPv6 target restarts nm-initrd with the IPv6 keyfile"
else
    bad "dracut NetworkManager IPv6 target fails to restart the initrd unit or loses IPv6"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-nm-v6/hook.log" >&2
    cat "$TMP/dracut-nm-v6/kmsg" >&2 2>/dev/null || true
    cat "$TMP/dracut-nm-v6/systemctl.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-nm-v6/nm-selection" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-nm-v4" nm-initrd.service ipv4 1 0 \
    "$dracut_entries_empty"
run_dracut_case "$TMP/dracut-nm-v4"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-nm-v4
    [ ! -e "$d/etc/NetworkManager/system-connections/95nvmeof.nmconnection" ]
    grep -Fq 'start nm-initrd.service' "$d/systemctl.log"
    ! grep -Fq 'restart nm-initrd.service' "$d/systemctl.log"
    ! grep -Fq 'NetworkManager.service' "$d/systemctl.log"
    grep -Fq -- '-4 addr show dev eth0' "$d/ip.log"
    ! grep -Fq -- '-6 addr show' "$d/ip.log"
    grep -Fq 'target ipv4' "$d/kmsg"
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut NetworkManager IPv4 target keeps the existing start path"
else
    bad "dracut NetworkManager IPv4 regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-nm-v4/hook.log" >&2
    cat "$TMP/dracut-nm-v4/kmsg" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-static-v6" systemd-networkd.service ipv6 0 0 \
    "$dracut_entries_v6static"
run_dracut_case "$TMP/dracut-static-v6"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-static-v6
    grep -Fq -- 'link set dev eth0 up' "$d/ip.log"
    grep -Fq -- '-6 addr replace 2001:db8::20/64 dev eth0 nodad' "$d/ip.log"
    grep -Fq -- '-6 route replace default via 2001:db8::1 dev eth0' "$d/ip.log"
    ! grep -Fq 'netmask' "$d/ip.log"
    ! grep -Fq -- ' -4 ' "$d/ip.log"
    [ ! -e "$d/run/systemd/network/09-nvmeof.network" ]
    [ ! -e "$d/systemctl.log" ]
    grep -Fq 'static NBFT configuration; skip DHCP setup' "$d/kmsg"
    ! grep -Fq 'no ipv6 address after 120s' "$d/kmsg"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut static IPv6 NBFT applies prefix length and IPv6 route without DHCP wait"
else
    bad "dracut static IPv6 NBFT forks config or emits an IPv4 netmask"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-static-v6/hook.log" >&2
    cat "$TMP/dracut-static-v6/kmsg" >&2 2>/dev/null || true
    cat "$TMP/dracut-static-v6/ip.log" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-static-v4" systemd-networkd.service ipv4 0 0 \
    "$dracut_entries_v4static"
run_dracut_case "$TMP/dracut-static-v4"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-static-v4
    grep -Fq -- 'link set dev eth0 up' "$d/ip.log"
    grep -Fq -- 'addr replace 192.0.2.20/24 dev eth0' "$d/ip.log"
    grep -Fq -- 'route replace default via 192.0.2.1 dev eth0' "$d/ip.log"
    ! grep -Fq -- ' -6 ' "$d/ip.log"
    [ ! -e "$d/run/systemd/network/09-nvmeof.network" ]
    grep -Fq 'static NBFT configuration; skip DHCP setup' "$d/kmsg"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut static IPv4 NBFT keeps netmask configuration and IPv4 route"
else
    bad "dracut static IPv4 NBFT regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-static-v4/hook.log" >&2
    cat "$TMP/dracut-static-v4/kmsg" >&2 2>/dev/null || true
    cat "$TMP/dracut-static-v4/ip.log" >&2 2>/dev/null || true
fi

# A tentative IPv6 address (DAD in progress) must not satisfy wait_net.
setup_dracut_case "$TMP/dracut-tentative-v6" systemd-networkd.service ipv6 0 0 \
    "$dracut_entries_empty"
cat > "$TMP/dracut-tentative-v6/bin/ip" <<EOF
#!/bin/bash
echo "\$*" >> "$TMP/dracut-tentative-v6/ip.log"
if [ "\$1 \$2 \$3" = "-6 addr show" ]; then
    echo "    inet6 2001:db8::20/64 scope global tentative \${@: -1}"
fi
exit 0
EOF
chmod 755 "$TMP/dracut-tentative-v6/bin/ip"
rc=0
run_dracut_case "$TMP/dracut-tentative-v6" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-tentative-v6
    [ "$rc" -ne 0 ]
    grep -Fq 'ERROR: no ipv6 address after 120s; refusing to connect' "$d/kmsg"
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
    [ ! -e "$d/run/nvmeof-done" ]
    ! grep -Fq 'connect-all' "$d/hook.log"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut wait_net ignores tentative IPv6 addresses and fails closed"
else
    bad "dracut wait_net accepts a tentative IPv6 address"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-tentative-v6/hook.log" >&2
    cat "$TMP/dracut-tentative-v6/kmsg" >&2 2>/dev/null || true
fi

# Mixed target families must fail closed in the dracut hook: no family
# fallback, no network configuration and no connect attempt.
setup_dracut_case "$TMP/dracut-mixed" systemd-networkd.service mixed 0 0 \
    "$dracut_entries_empty"
rc=0
run_dracut_case "$TMP/dracut-mixed" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-mixed
    [ "$rc" -ne 0 ]
    [ ! -e "$d/run/systemd/network/09-nvmeof.network" ]
    [ ! -e "$d/systemctl.log" ]
    [ ! -e "$d/run/nvmeof-done" ]
    grep -Fq 'ERROR: cannot determine a single target address family' "$d/kmsg"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook fails closed on mixed IPv4/IPv6 targets"
else
    bad "dracut hook falls back to one family on mixed targets"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/dracut-mixed/hook.log" >&2
    cat "$TMP/dracut-mixed/kmsg" >&2 2>/dev/null || true
fi

# NBFT tables may be exported as NBFT1; an empty target set skips cleanly
# (rc=1), while an invalid table fails closed (rc=3), not as a mixed error.
setup_dracut_case "$TMP/dracut-nbft1" systemd-networkd.service ipv4 0 0 \
    "$dracut_entries_empty"
d=$TMP/dracut-nbft1
mv "$d/tables/NBFT" "$d/tables/NBFT1"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-nbft1
    [ "$rc" -eq 0 ]
    [ -e "$d/run/nvmeof-done" ]
    grep -Fq 'NBFT/NBCT present, target ipv4' "$d/kmsg"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook recognizes a suffixed NBFT1 table"
else
    bad "dracut hook ignores a suffixed NBFT1 table"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-empty-target" systemd-networkd.service empty 0 0 \
    "$dracut_entries_empty"
rc=0
run_dracut_case "$TMP/dracut-empty-target" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-empty-target
    [ "$rc" -eq 0 ]
    [ -e "$d/run/nvmeof-done" ]
    grep -Fq 'no NVMe-oF target in NBFT/NBCT; skipping' "$d/kmsg"
    ! grep -Fq 'mixed IPv4/IPv6 targets' "$d/kmsg"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook skips an empty NBFT/NBCT target set without mixed-family error"
else
    bad "dracut hook mishandles an empty NBFT/NBCT target set"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-invalid-target" systemd-networkd.service invalid 0 0 \
    "$dracut_entries_empty"
rc=0
run_dracut_case "$TMP/dracut-invalid-target" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/dracut-invalid-target
    [ "$rc" -ne 0 ]
    [ ! -e "$d/run/nvmeof-done" ]
    grep -Fq 'invalid NBFT/NBCT table' "$d/kmsg"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook fails closed on an invalid NBFT/NBCT target set"
else
    bad "dracut hook accepts an invalid NBFT/NBCT target set"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
fi

# [7] initramfs-tools local-top must select only the target address family:
# it overrides the generic ip=/ip6= cmdline so a single-stack boot does not
# wait for the other family, writes net6-<iface>.conf with a prefix length for
# static IPv6, and keeps the PROTO='none' IPv4 net record.
localtop_entries_empty=$TMP/localtop-entries-empty
: > "$localtop_entries_empty"
localtop_entries_v6static=$TMP/localtop-entries-v6static
cat > "$localtop_entries_v6static" <<'EOF'
eth0|52:54:00:aa:bb:01|static|ipv6||2001:db8::20|64||2001:db8::1|2001:db8::53|2001:db8::54
EOF
localtop_entries_v4static=$TMP/localtop-entries-v4static
cat > "$localtop_entries_v4static" <<'EOF'
eth0|52:54:00:aa:bb:01|static|ipv4||192.0.2.20|24|255.255.255.0|192.0.2.1|192.0.2.53|192.0.2.54
EOF

setup_localtop_case() { # dir family entries_file
    local d=$1 family=$2 entries=$3
    rm -rf "$d"
    mkdir -p "$d/bin" "$d/scripts" "$d/conf" "$d/usr/local/sbin" \
        "$d/usr/sbin" "$d/run/initramfs" "$d/tables" "$d/etc/tlshd" \
        "$d/sys-class-net/lo" "$d/sys-class-net/eth0"
    printf '%s\n' 52:54:00:aa:bb:01 > "$d/sys-class-net/eth0/address"
    : > "$d/etc/tlshd/config"
    cat > "$d/usr/sbin/tlshd" <<'EOF'
#!/bin/sh
exec /bin/sleep 300
EOF
    cat > "$d/bin/keyctl" <<EOF
#!/bin/sh
echo "\$*" >> "$d/keyctl.log"
if [ "\$1" = "session" ]; then
    shift 2
    exec "\$@"
fi
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/sleep"
    printf 'quiet nvmeof_auto\n' > "$d/cmdline"
    : > "$d/tables/NBFT"
    : > "$d/conf/initramfs.conf"
    cp "$entries" "$d/entries"
    cat > "$d/scripts/functions" <<EOF
configure_networking() {
    # Mirror _set_netdev_from_ip_param: an IP6 value outside the special
    # keywords is treated as a device name and overwrites DEVICE6.
    case "\${IP6-}" in
    ""|on|dhcp|any|none|off) ;;
    *) DEVICE6="\${IP6}" ;;
    esac
    {
        echo "IP=\${IP-<unset>}"
        echo "IP6=\${IP6-<unset>}"
        echo "DEVICE=\${DEVICE-<unset>}"
        echo "DEVICE6=\${DEVICE6-<unset>}"
    } > "$d/configure.env"
    IP=done
    IP6=done
    echo called > "$d/configure.called"
}
EOF
    if [ "$family" = mixed ]; then
        cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo 'nvmeof-connect: ERROR: mixed targets' >&2; exit 2 ;;
--connect) exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    elif [ "$family" = empty ]; then
        cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) exit 1 ;;
--connect) exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    elif [ "$family" = invalid ]; then
        cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo 'nvmeof-connect: ERROR: invalid NBCT table' >&2; exit 3 ;;
--connect) exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    else
        cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo '$family' ;;
--connect) exit 0 ;;
*) cat '$d/entries' ;;
esac
EOF
    fi
    cat > "$d/bin/ip" <<EOF
#!/bin/sh
echo "\$*" >> "$d/ip.log"
case "\$*" in
*"addr show dev"*)
    if [ -f "$d/have_v6" ]; then
        echo "    inet6 2001:db8::50/64 scope global dynamic"
    fi
    ;;
esac
exit 0
EOF
    cat > "$d/usr/sbin/dhcpcd" <<EOF
#!/bin/sh
echo "\$*" >> "$d/dhcpcd.log"
: > "$d/have_v6"
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/modprobe"
    cp "$d/bin/modprobe" "$d/bin/udevadm"
    chmod 755 "$d/usr/local/sbin/nvmeof-connect" "$d/bin/ip" \
        "$d/usr/sbin/dhcpcd" "$d/bin/modprobe" "$d/bin/udevadm" \
        "$d/bin/keyctl" "$d/bin/sleep" "$d/usr/sbin/tlshd"
    sed -e "s|/run/|$d/run/|g" \
        -e "s|/etc/tlshd|$d/etc/tlshd|g" \
        -e "s|/dev/kmsg|$d/kmsg|g" \
        -e "s|/sys/class/net|$d/sys-class-net|g" \
        -e "s|/usr/sbin/tlshd|$d/usr/sbin/tlshd|g" \
        "$ROOT/initramfs-nvmeof/nvmeof-runtime" > "$d/nvmeof-runtime"
    sed -e "s|/scripts/functions|$d/scripts/functions|g" \
        -e "s|/conf/initramfs.conf|$d/conf/initramfs.conf|g" \
        -e "s|/conf/param.conf|$d/conf/param.conf|g" \
        -e "s|/usr/local/sbin/nvmeof-connect|$d/usr/local/sbin/nvmeof-connect|g" \
        -e "s|/usr/libexec/nvmeof-runtime|$d/nvmeof-runtime|g" \
        -e "s|/usr/sbin/tlshd|$d/usr/sbin/tlshd|g" \
        -e "s|/usr/sbin/dhcpcd|$d/usr/sbin/dhcpcd|g" \
        -e "s|/proc/cmdline|$d/cmdline|g" \
        -e "s|/sys/firmware/acpi/tables|$d/tables|g" \
        -e "s|/sys/class/net|$d/sys-class-net|g" \
        -e "s|/run/|$d/run/|g" \
        "$ROOT/initramfs-nvmeof/initramfs/scripts/local-top/nvmeof" > "$d/localtop"
}
run_localtop() {
    local d=$1 rc=0 pid
    ( cd "$d" && IP=dhcp IP6=dhcp PATH="$d/bin:/usr/bin:/bin" \
        sh "$d/localtop" > "$d/run.log" 2>&1 ) || rc=$?
    pid=$(cat "$d/run/tlshd.pid" 2>/dev/null || true)
    case "$pid" in
    ''|*[!0-9]*) ;;
    *) kill "$pid" 2>/dev/null || true ;;
    esac
    return "$rc"
}

setup_localtop_case "$TMP/lt-nbct-v6" ipv6 "$localtop_entries_empty"
run_localtop "$TMP/lt-nbct-v6"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-nbct-v6
    [ ! -e "$d/configure.called" ]
    grep -Fxq -- '-6 -1 -t 30 eth0' "$d/dhcpcd.log"
    [ ! -e "$d/run/net6-eth0.conf" ]
    [ ! -e "$d/run/net-eth0.conf" ]
    grep -Fxq 'export IP=off' "$d/conf/param.conf"
    grep -Fxq 'export IP6=off' "$d/conf/param.conf"
    grep -Fxq "export DEVICE6='eth0'" "$d/conf/param.conf"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top IPv6 NBCT uses dhcpcd and skips IPv4 configure_networking"
else
    bad "initramfs local-top IPv6 NBCT still waits on IPv4"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-nbct-v6/run.log" >&2
    cat "$TMP/lt-nbct-v6/dhcpcd.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-nbct-v4" ipv4 "$localtop_entries_empty"
run_localtop "$TMP/lt-nbct-v4"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-nbct-v4
    grep -Fxq 'IP=dhcp' "$d/configure.env"
    grep -Fxq 'IP6=off' "$d/configure.env"
    [ -f "$d/configure.called" ]
    grep -Fxq 'export IP=off' "$d/conf/param.conf"
    grep -Fxq 'export IP6=off' "$d/conf/param.conf"
    grep -Fq 'session -' "$d/keyctl.log"
    [ -s "$d/run/tlshd.pid" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top IPv4 NBCT keeps IPv4 DHCP and disables IP6"
else
    bad "initramfs local-top IPv4 NBCT regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-nbct-v4/run.log" >&2
    cat "$TMP/lt-nbct-v4/configure.env" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-static-v6" ipv6 "$localtop_entries_v6static"
run_localtop "$TMP/lt-static-v6"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-static-v6
    [ ! -e "$d/configure.called" ]
    [ ! -e "$d/dhcpcd.log" ]
    net6="$d/run/net6-eth0.conf"
    [ -f "$net6" ]
    grep -Fxq "DEVICE6='eth0'" "$net6"
    grep -Fxq "IPV6PROTO='none'" "$net6"
    grep -Fxq "IPV6ADDR='2001:db8::20'" "$net6"
    grep -Fxq "IPV6NETMASK='64'" "$net6"
    grep -Fxq "IPV6GATEWAY='2001:db8::1'" "$net6"
    [ ! -e "$d/run/net-eth0.conf" ]
    grep -Fq -- 'link set dev eth0 up' "$d/ip.log"
    grep -Fq -- '-6 addr replace 2001:db8::20/64 dev eth0 nodad' "$d/ip.log"
    grep -Fq -- '-6 route replace default via 2001:db8::1 dev eth0' "$d/ip.log"
    ! grep -Fq 'netmask' "$d/ip.log"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
    grep -Fxq 'export IP=off' "$d/conf/param.conf"
    grep -Fxq 'export IP6=off' "$d/conf/param.conf"
    grep -Fxq "export DEVICE6='eth0'" "$d/conf/param.conf"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top static IPv6 writes net6 conf with prefix and no IPv4 netmask"
else
    bad "initramfs local-top static IPv6 regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-static-v6/run.log" >&2
    cat "$TMP/lt-static-v6/configure.env" >&2 2>/dev/null || true
    cat "$TMP/lt-static-v6/ip.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-static-v4" ipv4 "$localtop_entries_v4static"
run_localtop "$TMP/lt-static-v4"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-static-v4
    grep -Fxq 'IP=done' "$d/configure.env"
    grep -Fxq 'IP6=off' "$d/configure.env"
    net="$d/run/net-eth0.conf"
    [ -f "$net" ]
    grep -Fxq "DEVICE='eth0'" "$net"
    grep -Fxq "PROTO='none'" "$net"
    grep -Fxq "IPV4ADDR='192.0.2.20'" "$net"
    grep -Fxq "IPV4NETMASK='255.255.255.0'" "$net"
    grep -Fxq "IPV4GATEWAY='192.0.2.1'" "$net"
    [ ! -e "$d/run/net6-eth0.conf" ]
    grep -Fq -- 'link set dev eth0 up' "$d/ip.log"
    grep -Fq -- 'addr replace 192.0.2.20/24 dev eth0' "$d/ip.log"
    grep -Fq -- 'route replace default via 192.0.2.1 dev eth0' "$d/ip.log"
    ! grep -Fq -- ' -6 ' "$d/ip.log"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
    grep -Fxq 'export IP=off' "$d/conf/param.conf"
    grep -Fxq 'export IP6=off' "$d/conf/param.conf"
    grep -Fxq "export DEVICE='eth0'" "$d/conf/param.conf"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top static IPv4 keeps PROTO=none net record and netmask"
else
    bad "initramfs local-top static IPv4 regression"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-static-v4/run.log" >&2
    cat "$TMP/lt-static-v4/configure.env" >&2 2>/dev/null || true
    cat "$TMP/lt-static-v4/ip.log" >&2 2>/dev/null || true
fi

# libnvme zero placeholders (::) and an empty prefix must not produce an
# invalid net6 record; the prefix defaults to /128 and the route is omitted.
localtop_entries_v6zero=$TMP/localtop-entries-v6zero
cat > "$localtop_entries_v6zero" <<'EOF'
eth0|52:54:00:aa:bb:01|static|ipv6||2001:db8::21|||||
EOF
setup_localtop_case "$TMP/lt-static-v6zero" ipv6 "$localtop_entries_v6zero"
run_localtop "$TMP/lt-static-v6zero"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-static-v6zero
    net6="$d/run/net6-eth0.conf"
    [ -f "$net6" ]
    grep -Fxq "IPV6ADDR='2001:db8::21'" "$net6"
    grep -Fxq "IPV6NETMASK='128'" "$net6"
    grep -Fxq "IPV6GATEWAY=''" "$net6"
    grep -Fxq "IPV6DNS0=''" "$net6"
    grep -Fxq "IPV6DNS1=''" "$net6"
    grep -Fq -- '-6 addr replace 2001:db8::21/128 dev eth0 nodad' "$d/ip.log"
    ! grep -Fq -- '-6 route replace default' "$d/ip.log"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top static IPv6 defaults prefix and ignores :: gateway/DNS"
else
    bad "initramfs local-top static IPv6 leaks :: fields or empty prefix"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-static-v6zero/run.log" >&2
    cat "$TMP/lt-static-v6zero/ip.log" >&2 2>/dev/null || true
fi

# Mixed target families must fail closed in initramfs-tools local-top too.
setup_localtop_case "$TMP/lt-mixed" mixed "$localtop_entries_empty"
rc=0
run_localtop "$TMP/lt-mixed" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-mixed
    [ "$rc" -ne 0 ]
    [ ! -e "$d/configure.called" ]
    [ ! -e "$d/run/net-eth0.conf" ]
    [ ! -e "$d/conf/param.conf" ]
    grep -Fq 'cannot determine a single target address family' "$d/run.log"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top fails closed on mixed IPv4/IPv6 targets"
else
    bad "initramfs local-top falls back to one family on mixed targets"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$TMP/lt-mixed/run.log" >&2
fi

# initramfs-tools local-top: suffixed NBFT1 is recognized; empty target set
# skips; invalid target set fails closed.
setup_localtop_case "$TMP/lt-nbft1" ipv4 "$localtop_entries_empty"
d=$TMP/lt-nbft1
mv "$d/tables/NBFT" "$d/tables/NBFT1"
run_localtop "$d"
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-nbft1
    [ -e "$d/configure.called" ]
    grep -Fxq 'IP=dhcp' "$d/configure.env"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top recognizes a suffixed NBFT1 table"
else
    bad "initramfs local-top ignores a suffixed NBFT1 table"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-empty-target" empty "$localtop_entries_empty"
rc=0
run_localtop "$TMP/lt-empty-target" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-empty-target
    [ "$rc" -eq 0 ]
    grep -Fq 'no NVMe-oF target in NBFT/NBCT, skipping' "$d/run.log"
    ! grep -Fq 'mixed IPv4/IPv6 targets' "$d/run.log"
    [ ! -e "$d/configure.called" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top skips an empty NBFT/NBCT target set"
else
    bad "initramfs local-top mishandles an empty NBFT/NBCT target set"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-invalid-target" invalid "$localtop_entries_empty"
rc=0
run_localtop "$TMP/lt-invalid-target" || rc=$?
assert_rc=0
(
    set -euo pipefail
    d=$TMP/lt-invalid-target
    [ "$rc" -ne 0 ]
    grep -Fq 'invalid NBFT/NBCT table' "$d/run.log"
    [ ! -e "$d/configure.called" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top fails closed on an invalid NBFT/NBCT target set"
else
    bad "initramfs local-top accepts an invalid NBFT/NBCT target set"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# Hook failure semantics: missing components, parse failures and connect
# failures must fail closed without marking /run/nvmeof-done or recording a
# boot interface.

setup_dracut_case "$TMP/dracut-connect-fail" systemd-networkd.service ipv4 1 0 \
    "$dracut_entries_empty"
d=$TMP/dracut-connect-fail
cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo ipv4 ;;
--connect) echo 'connect failed'; exit 3 ;;
*) cat '$d/entries' ;;
esac
EOF
chmod 755 "$d/usr/libexec/nvmeof-connect"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'ERROR: NVMe-oF connect failed' "$d/kmsg"
    [ ! -e "$d/run/nvmeof-done" ]
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut connect failure fails closed without marking the hook done"
else
    bad "dracut connect failure is treated as success"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/hook.log" >&2 2>/dev/null || true
    cat "$d/kmsg" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-missing-connect" systemd-networkd.service ipv4 1 0 \
    "$dracut_entries_empty"
d=$TMP/dracut-missing-connect
rm -f "$d/usr/libexec/nvmeof-connect"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'ERROR: nvmeof-connect missing' "$d/kmsg"
    [ ! -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook fails closed when nvmeof-connect is missing"
else
    bad "dracut hook succeeds without nvmeof-connect"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" >&2 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-parse-fail" systemd-networkd.service ipv4 1 0 \
    "$dracut_entries_empty"
d=$TMP/dracut-parse-fail
cat > "$d/usr/libexec/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo ipv4 ;;
--connect) exit 0 ;;
*) echo 'entries parse failed' >&2; exit 1 ;;
esac
EOF
chmod 755 "$d/usr/libexec/nvmeof-connect"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'ERROR: NBFT parse failed' "$d/kmsg"
    [ ! -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook fails closed on NBFT parsing failure"
else
    bad "dracut hook ignores NBFT parsing failure"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-connect-fail" ipv4 "$localtop_entries_empty"
d=$TMP/lt-connect-fail
cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo ipv4 ;;
--connect) exit 3 ;;
*) cat '$d/entries' ;;
esac
EOF
chmod 755 "$d/usr/local/sbin/nvmeof-connect"
rc=0
run_localtop "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'NVMe-oF connect failed' "$d/run.log"
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top connect failure exits non-zero without boot interface marker"
else
    bad "initramfs local-top connect failure is treated as success"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-missing-connect" ipv4 "$localtop_entries_empty"
d=$TMP/lt-missing-connect
rm -f "$d/usr/local/sbin/nvmeof-connect"
rc=0
run_localtop "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'nvmeof-connect missing' "$d/run.log"
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top fails closed when nvmeof-connect is missing"
else
    bad "initramfs local-top succeeds without nvmeof-connect"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-parse-fail" ipv4 "$localtop_entries_empty"
d=$TMP/lt-parse-fail
cat > "$d/usr/local/sbin/nvmeof-connect" <<EOF
#!/bin/sh
case "\$1" in
--target-adrfam) echo ipv4 ;;
--connect) exit 0 ;;
*) echo 'entries parse failed' >&2; exit 1 ;;
esac
EOF
chmod 755 "$d/usr/local/sbin/nvmeof-connect"
rc=0
run_localtop "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'NBFT parse failed' "$d/run.log"
    [ ! -e "$d/configure.called" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top fails closed on NBFT parsing failure"
else
    bad "initramfs local-top ignores NBFT parsing failure"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# [8] dracut --omit "drm" needs its dependent module plymouth in the omit list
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
# nvmeof-connect uses: cmds-fabrics.so (connect/connect-all) and cmds-nbft.so
# (nbft show), preserving the versioned plugin path and excluding vendor
# plugins such as nvidia.so. Each plugin must match exactly one versioned
# copy; missing or ambiguous copies must fail the build.
arch_case=$TMP/arch-install
mkdir -p "$arch_case/nvme-cli/3.3/plugins"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so"
: > "$arch_case/nvme-cli/3.3/plugins/cmds-other.so"
: > "$arch_case/nvme-cli/3.3/plugins/nvidia.so"
sed "s|/usr/lib/nvme-cli|$arch_case/nvme-cli|g" \
    "$ROOT/golden/archlinux/mkinitcpio-nvmeof/install/nvmeof" > "$arch_case/install"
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
    ldconfig() {
        printf '%s\n' 'libnss_files.so.2 (libc6,x86-64) => /lib/libnss_files.so.2' \
            'libnss_dns.so.2 (libc6,x86-64) => /lib/libnss_dns.so.2'
    }
    # shellcheck source=/dev/null
    . "$arch_case/install"
    build
    grep -Fxq "$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so	$arch_case/nvme-cli/3.3/plugins/cmds-fabrics.so" "$log"
    grep -Fxq "$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so	$arch_case/nvme-cli/3.3/plugins/cmds-nbft.so" "$log"
    ! grep -Fq 'nvidia.so' "$log"
    ! grep -Fq 'cmds-other.so' "$log"
    grep -Fq 'usr/libexec/nvmeof-runtime' "$log"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "Arch mkinitcpio hook packs only cmds-fabrics.so and cmds-nbft.so plugins"
else
    bad "Arch mkinitcpio hook packs extra vendor plugins or omits required plugins"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$arch_case/addfile.log" >&2 2>/dev/null || true
fi

# Missing plugin path: zero matching copies must fail the build with a clear
# error instead of silently skipping add_file.
arch_missing=$TMP/arch-install-missing
mkdir -p "$arch_missing/nvme-cli/3.3/plugins"
: > "$arch_missing/nvme-cli/3.3/plugins/cmds-fabrics.so"
sed "s|/usr/lib/nvme-cli|$arch_missing/nvme-cli|g" \
    "$ROOT/golden/archlinux/mkinitcpio-nvmeof/install/nvmeof" > "$arch_missing/install"
assert_rc=0
(
    set -euo pipefail
    add_file() { :; }
    add_binary() { :; }
    add_module() { :; }
    add_runscript() { :; }
    modinfo() { return 1; }
    ldconfig() {
        printf '%s\n' 'libnss_files.so.2 (libc6,x86-64) => /lib/libnss_files.so.2' \
            'libnss_dns.so.2 (libc6,x86-64) => /lib/libnss_dns.so.2'
    }
    # shellcheck source=/dev/null
    . "$arch_missing/install"
    build
) > "$arch_missing/log" 2>&1 || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'expected exactly one nvme-cli plugin cmds-nbft.so' "$arch_missing/log" &&
   grep -Fq 'found 0' "$arch_missing/log"; then
    pass "Arch mkinitcpio hook fails when a required plugin is missing"
else
    bad "Arch mkinitcpio hook silently skips a missing plugin"
    cat "$arch_missing/log" >&2 2>/dev/null || true
fi

# Multiple versioned copies of the same plugin are ambiguous and must also
# fail the build.
arch_multi=$TMP/arch-install-multi
mkdir -p "$arch_multi/nvme-cli/3.3/plugins" "$arch_multi/nvme-cli/3.4/plugins"
for v in 3.3 3.4; do
    : > "$arch_multi/nvme-cli/$v/plugins/cmds-fabrics.so"
    : > "$arch_multi/nvme-cli/$v/plugins/cmds-nbft.so"
done
sed "s|/usr/lib/nvme-cli|$arch_multi/nvme-cli|g" \
    "$ROOT/golden/archlinux/mkinitcpio-nvmeof/install/nvmeof" > "$arch_multi/install"
assert_rc=0
(
    set -euo pipefail
    add_file() { :; }
    add_binary() { :; }
    add_module() { :; }
    add_runscript() { :; }
    modinfo() { return 1; }
    ldconfig() {
        printf '%s\n' 'libnss_files.so.2 (libc6,x86-64) => /lib/libnss_files.so.2' \
            'libnss_dns.so.2 (libc6,x86-64) => /lib/libnss_dns.so.2'
    }
    # shellcheck source=/dev/null
    . "$arch_multi/install"
    build
) > "$arch_multi/log" 2>&1 || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'expected exactly one nvme-cli plugin cmds-fabrics.so' "$arch_multi/log" &&
   grep -Fq 'found 2' "$arch_multi/log"; then
    pass "Arch mkinitcpio hook fails when a plugin matches multiple versions"
else
    bad "Arch mkinitcpio hook accepts ambiguous plugin copies"
    cat "$arch_multi/log" >&2 2>/dev/null || true
fi

# verify_initramfs in the Arch setup script must require both nvme-cli
# plugins and keep the vendor/nvidia blacklist.
arch_verify=$TMP/arch-verify
mkdir -p "$arch_verify/bin"
: > "$arch_verify/initramfs.img"
: > "$arch_verify/modules.builtin"
: > "$arch_verify/modules.builtin.modinfo"
cat > "$arch_verify/listing" <<'EOF'
usr/local/sbin/nvmeof-connect
usr/libexec/nvmeof-runtime
usr/sbin/tlshd
usr/bin/keyctl
usr/bin/dhcpcd
usr/bin/jq
usr/bin/ip
etc/tlshd/config
etc/nsswitch.conf
lib/x86_64-linux-gnu/libnss_dns.so.2
usr/lib/modules/test/kernel/drivers/net/virtio_net.ko
usr/lib/modules/test/kernel/net/ipv6/ipv6.ko
usr/lib/modules/test/kernel/drivers/nvme/host/nvme_tcp.ko
usr/lib/modules/test/kernel/drivers/nvme/host/nvme_auth.ko
usr/lib/modules/test/kernel/drivers/nvme/host/nvme_keyring.ko
usr/lib/modules/test/kernel/net/tls/tls.ko
usr/lib/modules/test/kernel/crypto/gcm.ko
usr/lib/modules/test/kernel/crypto/chacha20poly1305.ko
usr/lib/modules/test/kernel/arch/x86/crypto/aesni-intel.ko
etc/initcpio/hooks/nvmeof
lib/x86_64-linux-gnu/libnss_files.so.2
usr/lib/nvme-cli/3.3/plugins/cmds-fabrics.so
usr/lib/nvme-cli/3.3/plugins/cmds-nbft.so
EOF
cat > "$arch_verify/bin/lsinitcpio" <<'EOF'
#!/bin/sh
cat "$ARCH_LISTING"
EOF
chmod 755 "$arch_verify/bin/lsinitcpio"
sed -n '/^verify_initramfs() {/,/^}$/p' \
    "$ROOT/golden/archlinux/golden-image-setup-archlinux.sh" |
    sed -e "s|/boot/initramfs-linux.img|$arch_verify/initramfs.img|g" \
        -e "s|/usr/lib/modules/\$KVER/modules.builtin.modinfo|$arch_verify/modules.builtin.modinfo|g" \
        -e "s|/usr/lib/modules/\$KVER/modules.builtin|$arch_verify/modules.builtin|g" \
        > "$arch_verify/verify.sh"
run_arch_verify() { # listing log
    KVER=test ARCH_LISTING="$1" PATH="$arch_verify/bin:$PATH" \
        bash -c '. "$1"; verify_initramfs' _ "$arch_verify/verify.sh" \
        > "$2" 2>&1
}
assert_rc=0
run_arch_verify "$arch_verify/listing" "$arch_verify/ok.log" || assert_rc=$?
if [ "$assert_rc" -eq 0 ] &&
   grep -Fq 'contains cmds-fabrics\.so' "$arch_verify/ok.log" &&
   grep -Fq 'contains cmds-nbft\.so' "$arch_verify/ok.log"; then
    pass "Arch verify_initramfs accepts both required nvme-cli plugins"
else
    bad "Arch verify_initramfs rejects a valid image with both plugins"
    cat "$arch_verify/ok.log" >&2 2>/dev/null || true
fi
grep -Fv 'ipv6.ko' "$arch_verify/listing" > "$arch_verify/no-ipv6"
assert_rc=0
run_arch_verify "$arch_verify/no-ipv6" "$arch_verify/no-ipv6.log" || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'ipv6\.ko not found' "$arch_verify/no-ipv6.log"; then
    pass "Arch verify_initramfs rejects an image missing ipv6 module"
else
    bad "Arch verify_initramfs does not require ipv6 module"
    cat "$arch_verify/no-ipv6.log" >&2 2>/dev/null || true
fi
printf 'ipv6.parm=disable_ipv6:Disable IPv6\n' > "$arch_verify/modules.builtin.modinfo"
assert_rc=0
run_arch_verify "$arch_verify/no-ipv6" "$arch_verify/ipv6-builtin.log" || assert_rc=$?
if [ "$assert_rc" -eq 0 ] &&
   grep -Fq 'ipv6\.ko built into the kernel' "$arch_verify/ipv6-builtin.log"; then
    pass "Arch verify_initramfs accepts built-in IPv6 from modules.builtin.modinfo"
else
    bad "Arch verify_initramfs rejects built-in IPv6"
    cat "$arch_verify/ipv6-builtin.log" >&2 2>/dev/null || true
fi
: > "$arch_verify/modules.builtin.modinfo"
grep -Fv 'cmds-fabrics.so' "$arch_verify/listing" > "$arch_verify/no-fabrics"
assert_rc=0
run_arch_verify "$arch_verify/no-fabrics" "$arch_verify/no-fabrics.log" || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'cmds-fabrics\.so not found' "$arch_verify/no-fabrics.log"; then
    pass "Arch verify_initramfs rejects an image missing cmds-fabrics.so"
else
    bad "Arch verify_initramfs does not require cmds-fabrics.so"
    cat "$arch_verify/no-fabrics.log" >&2 2>/dev/null || true
fi
grep -Fv 'cmds-nbft.so' "$arch_verify/listing" > "$arch_verify/no-nbft"
assert_rc=0
run_arch_verify "$arch_verify/no-nbft" "$arch_verify/no-nbft.log" || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'cmds-nbft\.so not found' "$arch_verify/no-nbft.log"; then
    pass "Arch verify_initramfs rejects an image missing cmds-nbft.so"
else
    bad "Arch verify_initramfs does not require cmds-nbft.so"
    cat "$arch_verify/no-nbft.log" >&2 2>/dev/null || true
fi
{ cat "$arch_verify/listing"; echo 'usr/lib/nvme-cli/3.3/plugins/nvidia.so'; } \
    > "$arch_verify/with-vendor"
assert_rc=0
run_arch_verify "$arch_verify/with-vendor" "$arch_verify/with-vendor.log" || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'contains nvidia' "$arch_verify/with-vendor.log"; then
    pass "Arch verify_initramfs keeps the vendor/nvidia blacklist"
else
    bad "Arch verify_initramfs accepts a vendor plugin"
    cat "$arch_verify/with-vendor.log" >&2 2>/dev/null || true
fi

# [10] Network boot embed scripts: concurrent family initialization, usable
# DHCPv6 option 59 / next-server selection, and URL-encoded query snapshots.
for boot_script in "$ROOT/embed/auto.ipxe" "$ROOT/embed/auto-noshell.ipxe"; do
    name=$(basename "$boot_script")
    any_line=$(grep -n -F 'ifconf --any --timeout 3500 || goto network-failed' "$boot_script" | cut -d: -f1)
    next_line=$(grep -n -F 'isset ${next-server} && goto network-ready ||' "$boot_script" | cut -d: -f1)
    option59_line=$(grep -n -F 'isset ${netX.dhcpv6/bootfile-host} && goto network-ready ||' "$boot_script" | cut -d: -f1)
    ip_line=$(grep -n -F 'isset ${ip} && goto try-ipv6 ||' "$boot_script" | cut -d: -f1)
    fallback_line=$(grep -n -F 'ifconf -c dhcp --timeout 3500 || goto network-failed' "$boot_script" | cut -d: -f1)
    tryipv6_line=$(grep -n -F ':try-ipv6' "$boot_script" | cut -d: -f1)
    ipv6conf_line=$(grep -n -F 'ifconf -c ipv6 --timeout 3500 || goto network-failed' "$boot_script" | cut -d: -f1)
    failed_line=$(grep -n -F ':network-failed' "$boot_script" | cut -d: -f1)
    open_line=$(grep -n -F 'ifopen ||' "$boot_script" | cut -d: -f1)
    ready_line=$(grep -n -F ':network-ready' "$boot_script" | cut -d: -f1)
    tftp_line=$(grep -n -F 'isset ${next-server} && goto boot-tftp ||' "$boot_script" | cut -d: -f1)
    url_line=$(grep -n -F 'isset ${netX.dhcpv6/bootfile-host} && set dhcpv6-url ${netX.dhcpv6/filename} && goto boot-url ||' "$boot_script" | cut -d: -f1)
    if [ -n "$any_line" ] && [ -n "$next_line" ] && [ -n "$option59_line" ] &&
       [ -n "$ip_line" ] && [ -n "$fallback_line" ] && [ -n "$tryipv6_line" ] &&
       [ -n "$ipv6conf_line" ] && [ -n "$failed_line" ] && [ -n "$open_line" ] &&
       [ -n "$ready_line" ] && [ -n "$tftp_line" ] && [ -n "$url_line" ] &&
       [ "$any_line" -lt "$next_line" ] &&
       [ "$next_line" -lt "$option59_line" ] &&
       [ "$option59_line" -lt "$ip_line" ] &&
       [ "$ip_line" -lt "$fallback_line" ] &&
       [ "$fallback_line" -lt "$tryipv6_line" ] &&
       [ "$tryipv6_line" -lt "$ipv6conf_line" ] &&
       [ "$ipv6conf_line" -lt "$failed_line" ] &&
       [ "$failed_line" -lt "$open_line" ] &&
       [ "$open_line" -lt "$ready_line" ] &&
       [ "$ready_line" -lt "$tftp_line" ] &&
       [ "$tftp_line" -lt "$url_line" ] &&
       ! grep -Fq 'ifconf -c ipv6 --timeout 2000' "$boot_script" &&
       [ "$(grep -c '^ifconf ' "$boot_script")" -eq 3 ] &&
       grep -Fq 'chain --autofree tftp://${next-server}/boot.ipxe || goto boot-option59' "$boot_script" &&
       grep -Fxq 'goto boot-option59' "$boot_script" &&
       grep -Fxq ':boot-option59' "$boot_script" &&
       grep -Fxq ':boot-url' "$boot_script" &&
       grep -Fq 'chain --autofree ${dhcpv6-url} || goto failed' "$boot_script" &&
       grep -Fq 'echo IPv4 address: ${ip}' "$boot_script" &&
       grep -Fq 'echo IPv6 address: ${ip6}' "$boot_script" &&
       grep -Fq 'DHCPv6 option 59' "$boot_script" &&
       ! grep -Eq '^[[:space:]]*dhcp([[:space:]]|$)' "$boot_script"; then
        pass "$name uses concurrent family init and explicit boot-source selection"
    else
        bad "$name boot chain logic regressed"
    fi
done

for sb_auto in "$ROOT/embed/secureboot/auto.ipxe" "$ROOT/embed/secureboot/auto-noshell.ipxe"; do
    name=$(basename "$sb_auto")
    if grep -Fq 'sb-menu-noshell.ipxe' "$sb_auto"; then
        menu_script='sb-menu-noshell.ipxe'
    else
        menu_script='sb-menu.ipxe'
    fi
    any_line=$(grep -n -F 'ifconf --any --timeout 3500 || goto network-failed' "$sb_auto" | cut -d: -f1)
    next_line=$(grep -n -F 'isset ${next-server} && goto network-ready ||' "$sb_auto" | cut -d: -f1)
    option59_line=$(grep -n -F 'isset ${netX.dhcpv6/bootfile-host} && goto network-ready ||' "$sb_auto" | cut -d: -f1)
    ip_line=$(grep -n -F 'isset ${ip} && goto try-ipv6 ||' "$sb_auto" | cut -d: -f1)
    fallback_line=$(grep -n -F 'ifconf -c dhcp --timeout 3500 || goto network-failed' "$sb_auto" | cut -d: -f1)
    tryipv6_line=$(grep -n -F ':try-ipv6' "$sb_auto" | cut -d: -f1)
    ipv6conf_line=$(grep -n -F 'ifconf -c ipv6 --timeout 3500 || goto network-failed' "$sb_auto" | cut -d: -f1)
    failed_line=$(grep -n -F ':network-failed' "$sb_auto" | cut -d: -f1)
    open_line=$(grep -n -F 'ifopen ||' "$sb_auto" | cut -d: -f1)
    ready_line=$(grep -n -F ':network-ready' "$sb_auto" | cut -d: -f1)
    boot_line=$(grep -n -F 'chain sb-boot.ipxe.cfg || goto failed' "$sb_auto" | cut -d: -f1)
    if [ -n "$any_line" ] && [ -n "$next_line" ] && [ -n "$option59_line" ] &&
       [ -n "$ip_line" ] && [ -n "$fallback_line" ] && [ -n "$tryipv6_line" ] &&
       [ -n "$ipv6conf_line" ] && [ -n "$failed_line" ] && [ -n "$open_line" ] &&
       [ -n "$ready_line" ] && [ -n "$boot_line" ] &&
       [ "$any_line" -lt "$next_line" ] &&
       [ "$next_line" -lt "$option59_line" ] &&
       [ "$option59_line" -lt "$ip_line" ] &&
       [ "$ip_line" -lt "$fallback_line" ] &&
       [ "$fallback_line" -lt "$tryipv6_line" ] &&
       [ "$tryipv6_line" -lt "$ipv6conf_line" ] &&
       [ "$ipv6conf_line" -lt "$failed_line" ] &&
       [ "$failed_line" -lt "$open_line" ] &&
       [ "$open_line" -lt "$ready_line" ] &&
       [ "$ready_line" -lt "$boot_line" ] &&
       ! grep -Fq 'ifconf -c ipv6 --timeout 2000' "$sb_auto" &&
       [ "$(grep -c '^ifconf ' "$sb_auto")" -eq 3 ] &&
       grep -Fq "chain $menu_script || goto failed" "$sb_auto"; then
        pass "secureboot $name uses concurrent family init"
    else
        bad "secureboot $name concurrent family init regressed"
    fi
done

sb_cfg=$ROOT/embed/secureboot/sb-boot.ipxe.cfg
if grep -Fq '@CONTROLLER_OVERRIDE@' "$sb_cfg" &&
   ! grep -Fq '@CONTROLLER_EXPR@' "$sb_cfg" &&
   ! grep -Fq '@CONTROLLER_URI_HOST@' "$sb_cfg" &&
   grep -Fq 'isset ${next-server} && set controller_ip ${next-server} && set controller_uri_host ${next-server} && set controller_adrfam ipv4 && goto controller-primary ||' "$sb_cfg" &&
   grep -Fq 'isset ${netX.dhcpv6/bootfile-host} && set controller_ip ${netX.dhcpv6/bootfile-host} && set controller_uri_host ${netX.dhcpv6/bootfile-uri-host} && set controller_adrfam ipv6 && goto controller-ready ||' "$sb_cfg" &&
   grep -Fxq ':controller-primary' "$sb_cfg" &&
   grep -Fq 'set alt-controller-ip ${netX.dhcpv6/bootfile-host}' "$sb_cfg" &&
   grep -Fxq ':controller-ready' "$sb_cfg" &&
   grep -Fq 'isset ${controller_ip} || goto no-controller' "$sb_cfg" &&
   grep -Fq 'set https-port @BOOT_HTTPS_PORT@' "$sb_cfg" &&
   grep -Fq 'set https-url https://${controller_uri_host}:${https-port}/' "$sb_cfg" &&
   grep -Fq 'chain --autofree ${https-url}boot/phase || goto phase-retry' "$sb_cfg" &&
   grep -Fxq ':phase-retry' "$sb_cfg" &&
   grep -Fq 'isset ${alt-controller-ip} || goto phase-done' "$sb_cfg" &&
   grep -Fq 'set controller_ip ${alt-controller-ip}' "$sb_cfg" &&
   grep -Fq 'echo "boot/phase: retrying with DHCPv6 option 59 controller"' "$sb_cfg" &&
   grep -Fxq ':retry' "$sb_cfg" &&
   grep -Fxq 'iseq ${boot-vars-retry} 1 && goto bootvars ||' "$sb_cfg" &&
   grep -Fxq 'goto challenge' "$sb_cfg" &&
   grep -Fxq 'isset ${storager-ip} || set storager-ip ${controller_ip}' "$sb_cfg" &&
   grep -Fxq 'isset ${storager-ip} || goto no-data-plane' "$sb_cfg" &&
   grep -Fxq 'set data-plane-v4-check:ipv4 ${storager-ip} && goto data-plane-ipv4 ||' "$sb_cfg" &&
   grep -Fxq 'set data-plane-v6-check:ipv6 ${storager-ip} && goto data-plane-ipv6 ||' "$sb_cfg" &&
   grep -Fxq 'set data-plane-adrfam ipv4' "$sb_cfg" &&
   grep -Fxq 'set storager-uri-host ${storager-ip}' "$sb_cfg" &&
   grep -Fxq 'set data-plane-adrfam ipv6' "$sb_cfg" &&
   grep -Fxq 'set storager-uri-host [${storager-ip}]' "$sb_cfg" &&
   grep -Fq 'DHCPv6 option 59 URL: ${netX.dhcpv6/filename}' "$sb_cfg" &&
   grep -Fq 'DHCPv6 bootfile host: ${netX.dhcpv6/bootfile-host}' "$sb_cfg" &&
   grep -Fxq 'set q-mac ${netX/mac}' "$sb_cfg" &&
   grep -Fxq 'set q-net-mac ${netX/mac}' "$sb_cfg" &&
   grep -Fxq 'set q-uuid ${uuid}' "$sb_cfg" &&
   grep -Fxq 'set q-manufacturer ${manufacturer}' "$sb_cfg" &&
   grep -Fxq 'set q-product ${product}' "$sb_cfg" &&
   grep -Fxq 'set q-serial ${serial}' "$sb_cfg" &&
   grep -Fxq 'set q-cpumodel ${cpumodel}' "$sb_cfg" &&
   grep -Fxq 'set q-mem-total ${mem-total}' "$sb_cfg" &&
   grep -Fxq 'set q-mem-type ${mem-type}' "$sb_cfg" &&
   grep -Fxq 'set q-mem-speed ${mem-speed}' "$sb_cfg" &&
   grep -Fxq 'set q-chip ${netX/chip}' "$sb_cfg" &&
   grep -Fxq 'set q-busid ${netX/busid}' "$sb_cfg" &&
   grep -Fxq 'isset ${hostname} && set q-hostname ${hostname} || set q-hostname' "$sb_cfg" &&
   grep -Fxq 'set q-sb ${sb}' "$sb_cfg" &&
   grep -Fxq 'set q-ak-public ${ak-public}' "$sb_cfg" &&
   grep -Fxq 'set q-ak-name ${ak-name}' "$sb_cfg" &&
   grep -Fxq 'set q-ak-type ${ak-type}' "$sb_cfg" &&
   grep -Fxq 'set q-ek-public ${ek-public-fingerprint}' "$sb_cfg" &&
   grep -Fxq 'set q-ek-cert ${ek-cert-fingerprint}' "$sb_cfg" &&
   grep -Fq '&ek_public_fingerprint=${q-ek-public:uristring}' "$sb_cfg" &&
   grep -Fq '&ek_cert_fingerprint=${q-ek-cert:uristring}' "$sb_cfg" &&
   grep -Fq 'devices/report?mac=${q-net-mac:uristring}&uuid=${q-uuid:uristring}' "$sb_cfg" &&
   grep -Fq '&ak_public=${q-ak-public:uristring}&ak_name=${q-ak-name:uristring}&ak_type=${q-ak-type:uristring}' "$sb_cfg" &&
   grep -Fq '&sb=${q-sb:uristring}' "$sb_cfg" &&
   grep -Fq 'devices/challenge?mac=${q-mac:uristring}' "$sb_cfg" &&
   grep -Fxq 'set q-nonce ${nonce}' "$sb_cfg" &&
   grep -Fq 'boot-vars?mac=${q-mac:uristring}&hostname=${q-hostname:uristring}&nonce=${q-nonce:uristring}&attestation=${attestation:uristring}' "$sb_cfg" &&
   grep -Fq 'boot-vars?mac=${q-mac:uristring}&hostname=${q-hostname:uristring} ||' "$sb_cfg" &&
   ! grep -Fq 'devices/report?mac=${netX/mac}' "$sb_cfg" &&
   ! grep -Fq 'devices/challenge?mac=${netX/mac}' "$sb_cfg" &&
   ! grep -Fq 'boot-vars?mac=${netX/mac}' "$sb_cfg" &&
   ! grep -Eq 'mac=\$\{mac\}' "$sb_cfg"; then
    pass "secureboot sb-boot template and URL query encoding are consistent"
else
    bad "secureboot sb-boot template or query encoding regressed"
fi

q_url_ok=1
for qparam in manufacturer product serial cpumodel mem-total mem-type mem-speed chip busid; do
    grep -Fq "\${q-${qparam}:uristring}" "$sb_cfg" || q_url_ok=0
done
if [ "$q_url_ok" -eq 1 ] && python3 - "$sb_cfg" <<'PYQ'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read().splitlines()
url_lines = [line for line in text
             if any(key in line for key in
                    ("devices/report?", "devices/challenge?", "boot-vars?"))]
if not url_lines:
    sys.exit("no query URL lines found")
for line in url_lines:
    for ref in re.findall(r"\$\{([^}]+)\}", line):
        if ref.startswith("q-") and not ref.endswith(":uristring"):
            sys.exit(f"unencoded snapshot reference: {ref}")
PYQ
then
    pass "secureboot sb-boot URL parameters all use q-* snapshots with :uristring"
else
    bad "secureboot sb-boot URL query encoding is incomplete"
fi

for menu_script in sb-menu.ipxe sb-menu-noshell.ipxe; do
    menu_path=$ROOT/embed/secureboot/$menu_script
    if grep -Fxq 'isset ${storager-ip} || goto failed' "$menu_path" &&
       grep -Fxq 'isset ${data-plane-adrfam} || goto failed' "$menu_path" &&
       grep -Fxq 'iseq ${data-plane-adrfam} ipv6 && goto data-plane-v6 ||' "$menu_path" &&
       grep -Fxq 'iseq ${data-plane-adrfam} ipv4 && goto data-plane-v4 ||' "$menu_path" &&
       grep -Fxq 'set data-plane-v4-check:ipv4 ${storager-ip} || goto failed' "$menu_path" &&
       grep -Fxq 'set data-plane-v6-check:ipv6 ${storager-ip} || goto failed' "$menu_path" &&
       grep -Fxq 'set storager-uri-host ${storager-ip}' "$menu_path" &&
       grep -Fxq 'set storager-uri-host [${storager-ip}]' "$menu_path" &&
       grep -Fxq 'iseq ${data-plane-adrfam} ipv6 || set netX/gateway ${storager-ip} || goto failed' "$menu_path"; then
        pass "secureboot $menu_script guards data-plane defaults and gateway setup"
    else
        bad "secureboot $menu_script data-plane defaults or gateway guard regressed"
    fi
done

if grep -Fxq 'isset ${menu-timeout} || set menu-timeout 5000' "$ROOT/embed/secureboot/sb-menu-noshell.ipxe" &&
   grep -Fxq 'isset ${menu-timeout} || set menu-timeout 0' "$ROOT/embed/secureboot/sb-menu.ipxe" &&
   grep -Fq 'choose --timeout ${menu-timeout} --default ${menu-default} selected || goto cancel' "$ROOT/embed/secureboot/sb-menu-noshell.ipxe"; then
    pass "secureboot no-shell menu has a finite default timeout"
else
    bad "secureboot menu timeout defaults regressed"
fi

if [ -n "$(sed -n '/^BUILD_TARGETS=(/,/^)/p' "$ROOT/build/build.sh" | grep -F '|EMBED=embed/auto.ipxe')" ] &&
   [ "$(sed -n '/^BUILD_TARGETS=(/,/^)/p' "$ROOT/build/build.sh" | grep -c '^  "')" -eq 7 ] &&
   [ "$(sed -n '/^BUILD_TARGETS=(/,/^)/p' "$ROOT/build/build.sh" | grep -cE '^  "(pxe-uefi|direct-uefi)/.*\|.*EMBED=embed/auto\.ipxe')" -eq 7 ] &&
   [ "$(sed -n '/^BUILD_TARGETS_NOSHELL=(/,/^)/p' "$ROOT/build/build.sh" | grep -cE '^  "(pxe-uefi|direct-uefi)/.*\|.*EMBED=embed/auto-noshell\.ipxe.*CONFIG=noshell')" -eq 7 ]; then
    pass "build/build.sh embeds auto scripts in all pxe-uefi and direct-uefi targets"
else
    bad "build/build.sh target embedding regressed"
fi

# [11] Golden initramfs DHCP/IPv6 prerequisites: Debian/Ubuntu install an
# explicit DHCP client and iproute2, and the initramfs-tools hook ships ip.
for setup in "$ROOT"/golden/debian12/golden-image-setup-debian12.sh \
    "$ROOT"/golden/debian13/golden-image-setup-debian13.sh \
    "$ROOT"/golden/ubuntu2404/golden-image-setup-ubuntu2404.sh \
    "$ROOT"/golden/ubuntu2604/golden-image-setup-ubuntu2604.sh; do
    if grep -Eq '^[[:space:]]+iproute2 dhcpcd-base$' "$setup"; then
        pass "$(basename "$setup") installs iproute2 and dhcpcd-base"
    else
        bad "$(basename "$setup") misses iproute2 or dhcpcd-base"
    fi
done
for setup in "$ROOT"/golden/fedora44/golden-image-setup-fedora44.sh \
    "$ROOT"/golden/almalinux10/golden-image-setup-almalinux10.sh \
    "$ROOT"/golden/opensuse-leap16/golden-image-setup-leap16.sh; do
    if grep -Eq 'iproute2? ' "$setup"; then
        pass "$(basename "$setup") installs iproute explicitly"
    else
        bad "$(basename "$setup") misses explicit iproute package"
    fi
done
if grep -Fq 'copy_exec "$IP_BIN" "${IP_BIN%/*}/"' "$ROOT/initramfs-nvmeof/initramfs/hooks/nvmeof"; then
    pass "initramfs-tools hook ships ip"
else
    bad "initramfs-tools hook does not ship ip"
fi
if grep -Fq 'copy_exec "$DHCPCD_BIN" "${DHCPCD_BIN%/*}/"' "$ROOT/initramfs-nvmeof/initramfs/hooks/nvmeof"; then
    pass "initramfs-tools hook ships dhcpcd"
else
    bad "initramfs-tools hook does not ship dhcpcd"
fi

if grep -Fq 'nvmeof-runtime' "$ROOT/initramfs-nvmeof/initramfs/hooks/nvmeof"; then
    pass "initramfs-tools hook ships nvmeof-runtime"
else
    bad "initramfs-tools hook does not ship nvmeof-runtime"
fi
for setup in "$ROOT/golden/debian13/golden-image-setup-debian13.sh" \
    "$ROOT/golden/ubuntu2604/golden-image-setup-ubuntu2604.sh"; do
    if ! grep -Fq 'plaintext' "$setup" &&
       grep -Fq 'ktls-utils/tlshd not installed' "$setup" &&
       grep -Fq 'keyutils/keyctl not installed' "$setup"; then
        pass "$(basename "$setup") fails closed when TLS tooling is missing"
    else
        bad "$(basename "$setup") still degrades to plaintext"
    fi
done
if grep -Fq 'Suites: $suite-updates' "$ROOT/golden/ubuntu2604/golden-image-setup-ubuntu2604.sh"; then
    pass "Ubuntu 26.04 apt sources include -updates"
else
    bad "Ubuntu 26.04 apt sources omit -updates"
fi
if [ "$(grep -Fc 'golden_tlshd_has_psk /usr/sbin/tlshd' "$ROOT/golden/debian12/golden-image-setup-debian12.sh")" -ge 2 ]; then
    pass "Debian 12 verifies GnuTLS PSK support for archive and source-built tlshd"
else
    bad "Debian 12 can install a tlshd without GnuTLS PSK support"
fi


# Static NBFT failures must abort the hook/local-top before DHCP, connect or
# completion markers.
setup_dracut_case "$TMP/dracut-static-fail" systemd-networkd.service ipv4 0 0 \
    "$dracut_entries_v4static"
d=$TMP/dracut-static-fail
cat > "$d/bin/ip" <<EOF
#!/bin/sh
echo "\$*" >> "$d/ip.log"
case "\$*" in
*"addr replace"*|*"addr add"*) exit 1 ;;
esac
exit 0
EOF
chmod 755 "$d/bin/ip"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'cannot configure 192.0.2.20 on eth0' "$d/kmsg"
    grep -Fq 'ERROR: static NBFT configuration failed' "$d/kmsg"
    [ ! -e "$d/run/nvmeof-done" ]
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
    ! grep -Fq 'nvmeof-connect --connect' "$d/kmsg"
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut static NBFT failure fails closed before connect"
else
    bad "dracut static NBFT failure is ignored"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
fi

setup_dracut_case "$TMP/dracut-missing-tlshd" systemd-networkd.service ipv4 1 0 \
    "$dracut_entries_empty"
d=$TMP/dracut-missing-tlshd
rm -f "$d/usr/sbin/tlshd"
rc=0
run_dracut_case "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'tlshd missing' "$d/kmsg"
    [ ! -e "$d/run/nvmeof-done" ]
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut hook fails closed when tlshd is missing"
else
    bad "dracut hook ignores a missing tlshd"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
fi

# MAC-only NBFT record resolves the interface through sysfs before applying
# static configuration.
dracut_entries_maconly=$TMP/dracut-entries-maconly
cat > "$dracut_entries_maconly" <<'EOF'
|52:54:00:aa:bb:01|static|ipv4||192.0.2.30|24|255.255.255.0|192.0.2.1||
EOF
setup_dracut_case "$TMP/dracut-mac-resolve" systemd-networkd.service ipv4 0 0 \
    "$dracut_entries_maconly"
d=$TMP/dracut-mac-resolve
run_dracut_case "$d"
assert_rc=0
(
    set -euo pipefail
    grep -Fq -- 'addr replace 192.0.2.30/24 dev eth0' "$d/ip.log"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
    [ -e "$d/run/nvmeof-done" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "dracut resolves a MAC-only NBFT record once the interface exists"
else
    bad "dracut cannot resolve a MAC-only NBFT record"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/kmsg" 2>/dev/null || true
    cat "$d/ip.log" 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-static-fail" ipv4 "$localtop_entries_v4static"
d=$TMP/lt-static-fail
cat > "$d/bin/ip" <<EOF
#!/bin/sh
echo "\$*" >> "$d/ip.log"
case "\$*" in
*"addr replace"*|*"addr add"*) exit 1 ;;
esac
exit 0
EOF
chmod 755 "$d/bin/ip"
rc=0
run_localtop "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'cannot configure 192.0.2.20 on eth0' "$d/run.log"
    grep -Fq 'network configuration from NBFT failed' "$d/run.log"
    [ ! -e "$d/run/net-eth0.conf" ]
    [ ! -e "$d/conf/param.conf" ]
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
    [ ! -s "$d/keyctl.log" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top static failure fails closed before connect"
else
    bad "initramfs local-top static failure still writes net config"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" 2>/dev/null || true
fi

setup_localtop_case "$TMP/lt-missing-tlshd" ipv4 "$localtop_entries_empty"
d=$TMP/lt-missing-tlshd
rm -f "$d/usr/sbin/tlshd"
rc=0
run_localtop "$d" || rc=$?
assert_rc=0
(
    set -euo pipefail
    [ "$rc" -ne 0 ]
    grep -Fq 'tlshd missing' "$d/run.log"
    [ ! -e "$d/run/initramfs/nvmeof.interface" ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top fails closed when tlshd is missing"
else
    bad "initramfs local-top ignores a missing tlshd"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" 2>/dev/null || true
fi

localtop_entries_maconly=$TMP/localtop-entries-maconly
cat > "$localtop_entries_maconly" <<'EOF'
|52:54:00:aa:bb:01|static|ipv4||192.0.2.31|24|255.255.255.0|192.0.2.1||
EOF
setup_localtop_case "$TMP/lt-mac-resolve" ipv4 "$localtop_entries_maconly"
d=$TMP/lt-mac-resolve
run_localtop "$d"
assert_rc=0
(
    set -euo pipefail
    [ -f "$d/run/net-eth0.conf" ]
    grep -Fq -- 'addr replace 192.0.2.31/24 dev eth0' "$d/ip.log"
    [ "$(cat "$d/run/initramfs/nvmeof.interface")" = eth0 ]
) > "$TMP/assert.log" 2>&1
assert_rc=$?
if [ "$assert_rc" -eq 0 ]; then
    pass "initramfs local-top resolves a MAC-only NBFT record"
else
    bad "initramfs local-top cannot resolve a MAC-only NBFT record"
    cat "$TMP/assert.log" >&2 2>/dev/null || true
    cat "$d/run.log" 2>/dev/null || true
fi

# Shared runtime: readiness is restricted to NBFT boot interfaces instead of
# accepting any NIC with an address; resolver retries until the MAC appears.
rtmp=$TMP/runtime-case
mkdir -p "$rtmp/bin" "$rtmp/sys/net/lo" "$rtmp/sys/net/eth0" \
    "$rtmp/sys/net/eth1" "$rtmp/sys/net/eth2" "$rtmp/sys/net/eth3"
printf '%s\n' 52:54:00:aa:bb:00 > "$rtmp/sys/net/eth0/address"
printf '%s\n' 52:54:00:aa:bb:01 > "$rtmp/sys/net/eth1/address"
printf '%s\n' 52:54:00:aa:bb:02 > "$rtmp/sys/net/eth2/address"
cat > "$rtmp/bin/ip" <<EOF
#!/bin/sh
echo "\$*" >> "$rtmp/ip.log"
case "\$*" in
"-4 addr show dev eth1") echo "    inet 192.0.2.61/24 scope global eth1" ;;
"-4 addr show dev eth2") echo "    inet 192.0.2.62/24 scope global eth2" ;;
esac
exit 0
EOF
cat > "$rtmp/bin/sleep" <<EOF
#!/bin/sh
printf '%s\n' 52:54:00:aa:bb:03 > "$rtmp/sys/net/eth3/address"
exit 0
EOF
chmod 755 "$rtmp/bin/ip" "$rtmp/bin/sleep"
sed -e "s|/sys/class/net|$rtmp/sys/net|g" \
    "$ROOT/initramfs-nvmeof/nvmeof-runtime" > "$rtmp/runtime"
rt_mac0=52:54:00:aa:bb:00
rt_mac1=52:54:00:aa:bb:01
rt_records_two="eth0|$rt_mac0|static|ipv4||192.0.2.60|24|255.255.255.0|||
eth1|$rt_mac1|static|ipv4||192.0.2.61|24|255.255.255.0|||"
rt_records_eth0="eth0|$rt_mac0|static|ipv4||192.0.2.60|24|255.255.255.0|||"
rt_records_unresolved="|52:54:00:aa:bb:99|static|ipv4||192.0.2.63|24|255.255.255.0|||"
rt_out=$(PATH="$rtmp/bin:/usr/bin:/bin" NVMEOF_RECORDS="$rt_records_two" \
    sh -c '. "$1"; nvmeof_ready_iface ipv4' _ "$rtmp/runtime" 2>/dev/null) || true
if [ "$rt_out" = eth1 ]; then
    pass "runtime readiness selects the ready NBFT boot interface"
else
    bad "runtime readiness does not select the ready NBFT boot interface (got [$rt_out])"
fi
rt_rc=0
rt_out=$(PATH="$rtmp/bin:/usr/bin:/bin" NVMEOF_RECORDS="$rt_records_eth0" \
    sh -c '. "$1"; nvmeof_ready_iface ipv4' _ "$rtmp/runtime" 2>/dev/null) || rt_rc=$?
if [ "$rt_rc" -ne 0 ] && [ -z "$rt_out" ]; then
    pass "runtime readiness ignores unrelated NBFT-unmapped interfaces"
else
    bad "runtime readiness accepts an unrelated interface (rc=$rt_rc out=[$rt_out])"
fi
rt_rc=0
rt_out=$(PATH="$rtmp/bin:/usr/bin:/bin" NVMEOF_RECORDS="$rt_records_unresolved" \
    sh -c '. "$1"; nvmeof_ready_iface ipv4' _ "$rtmp/runtime" 2>/dev/null) || rt_rc=$?
if [ "$rt_rc" -ne 0 ] && [ -z "$rt_out" ]; then
    pass "runtime readiness does not fall back while NBFT MAC is unresolved"
else
    bad "runtime readiness falls back on an unresolved NBFT MAC (rc=$rt_rc out=[$rt_out])"
fi
rt_out=$(PATH="$rtmp/bin:/usr/bin:/bin" NVMEOF_IFACE_WAIT=3 \
    sh -c '. "$1"; nvmeof_resolve_iface "" 52:54:00:aa:bb:03' _ "$rtmp/runtime" 2>/dev/null) || true
if [ "$rt_out" = eth3 ]; then
    pass "runtime interface resolver retries until the MAC appears"
else
    bad "runtime interface resolver does not retry MAC lookup (got [$rt_out])"
fi


# Packaging and verification guards: required runtime components must be
# shipped and the initramfs verification must reject their absence.
ipxe_hook=$ROOT/initramfs-nvmeof/initramfs/hooks/nvmeof
hook_guard_has_exit() { # file message
    awk -v msg="$2" '
        index($0, msg) { seen = 1; next }
        seen {
            if ($0 ~ /^[[:space:]]*$/) next
            if ($0 ~ /^[[:space:]]*exit 1([[:space:]]|$)/) ok = 1
            exit
        }
        END { exit (ok ? 0 : 1) }
    ' "$1"
}
for msg in 'nvme binary not found' 'jq not found' 'ip binary not found' \
    'tlshd not found' 'keyctl not found'; do
    if hook_guard_has_exit "$ipxe_hook" "$msg"; then
        pass "initramfs-tools hook fails closed: $msg"
    else
        bad "initramfs-tools hook does not fail closed: $msg"
    fi
done
if grep -Fq 'for lib in libnss_files.so.2 libnss_dns.so.2' "$ipxe_hook" &&
   hook_guard_has_exit "$ipxe_hook" '$lib not found'; then
    pass "initramfs-tools hook fails closed when NSS modules are missing"
else
    bad "initramfs-tools hook silently omits NSS modules"
fi
for setup in "$ROOT/golden/shared/golden-common.sh" \
    "$ROOT/golden/fedora44/golden-image-setup-fedora44.sh"; do
    name=$(basename "$setup")
    if grep -Eq '^    inst_multiple nvme( dash)? jq ' "$setup" &&
       ! grep -Eq 'inst_multiple -o nvme ' "$setup" &&
       grep -Fq 'inst_simple /etc/tlshd/config' "$setup" &&
       grep -Fq 'inst_libdir_file "libnss_files.so.2" "libnss_dns.so.2"' "$setup" &&
       grep -Fq 'inst_simple /etc/nsswitch.conf' "$setup" &&
       grep -Fq 'instmods gcm ccm chacha20poly1305 ghash_generic' "$setup"; then
        pass "$name dracut module requires tools, tlshd config, NSS and kTLS ciphers"
    else
        bad "$name dracut module still treats required components as optional"
    fi
done

# Arch install hook fails when NSS modules are unavailable.
arch_nossl=$TMP/arch-install-nossl
mkdir -p "$arch_nossl/nvme-cli/3.3/plugins"
: > "$arch_nossl/nvme-cli/3.3/plugins/cmds-fabrics.so"
: > "$arch_nossl/nvme-cli/3.3/plugins/cmds-nbft.so"
sed "s|/usr/lib/nvme-cli|$arch_nossl/nvme-cli|g" \
    "$ROOT/golden/archlinux/mkinitcpio-nvmeof/install/nvmeof" > "$arch_nossl/install"
assert_rc=0
(
    set -euo pipefail
    add_file() { :; }
    add_binary() { :; }
    add_module() { :; }
    add_runscript() { :; }
    modinfo() { return 1; }
    ldconfig() { :; }
    # shellcheck source=/dev/null
    . "$arch_nossl/install"
    build
) > "$arch_nossl/log" 2>&1 || assert_rc=$?
if [ "$assert_rc" -ne 0 ] &&
   grep -Fq 'libnss_files.so.2 not found for initramfs NSS' "$arch_nossl/log"; then
    pass "Arch mkinitcpio hook fails when NSS modules are missing"
else
    bad "Arch mkinitcpio hook silently omits NSS modules"
    cat "$arch_nossl/log" >&2 2>/dev/null || true
fi

# Arch verify_initramfs rejects each newly required component.
for item in 'usr/bin/jq' 'usr/bin/ip' 'etc/tlshd/config' 'etc/nsswitch.conf' \
    'lib/x86_64-linux-gnu/libnss_dns.so.2'; do
    key=$(printf '%s' "$item" | tr '/.' '__')
    grep -Fv "$item" "$arch_verify/listing" > "$arch_verify/no-$key"
    assert_rc=0
    run_arch_verify "$arch_verify/no-$key" "$arch_verify/no-$key.log" || assert_rc=$?
    if [ "$assert_rc" -ne 0 ]; then
        pass "Arch verify_initramfs rejects missing $item"
    else
        bad "Arch verify_initramfs accepts missing $item"
        cat "$arch_verify/no-$key.log" >&2 2>/dev/null || true
    fi
done

# [12] phase_d must process both GRUB_CMDLINE_LINUX_DEFAULT and
# GRUB_CMDLINE_LINUX when GRUB_DEFAULT_ONLY=1, dropping quiet and keeping the
# console/SAN tokens once. It must also stay idempotent with LVM activation and
# fail closed when grub2-mkconfig fails.
sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcDO|g" >"$TMP/phase_d_do.sh"
mkdir -p "$TMP/etcDO/default/grub.d" "$TMP/binDO"
cat >"$TMP/binDO/update-grub" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/binDO/update-grub"
cat >"$TMP/etcDO/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="quiet console=ttyS0,115200"
GRUB_CMDLINE_LINUX="quiet console=ttyS0,115200 keepme=1"
EOF
do_out=$(
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binDO:$PATH" GRUB_ARGS="net.ifnames=0 ip=dhcp nvmeof_auto" \
            GRUB_DEFAULT_ONLY=1 GRUB_DROP_WORDS="quiet rhgb" \
            CONSOLE=console=ttyS0,115200 PHASE_E_LVM_PARAM=0 GRUB_REGEN=update-grub
        # shellcheck source=/dev/null
        . "$TMP/phase_d_do.sh"
        phase_d
    ) 2>&1
)
do_rc=$?
if [ "$do_rc" -eq 0 ] &&
    grep -Fxq 'GRUB_CMDLINE_LINUX="keepme=1"' "$TMP/etcDO/default/grub" &&
    [ "$(grep -o 'console=ttyS0,115200' "$TMP/etcDO/default/grub" | wc -l)" -eq 1 ] &&
    [ "$(grep -o 'net.ifnames=0' "$TMP/etcDO/default/grub" | wc -l)" -eq 1 ] &&
    ! grep -Fq 'quiet' "$TMP/etcDO/default/grub"; then
    pass "phase D with GRUB_DEFAULT_ONLY=1 cleans both GRUB cmdline keys and deduplicates"
else
    bad "phase D with GRUB_DEFAULT_ONLY=1 leaves GRUB_CMDLINE_LINUX duplicates (rc=$do_rc)"
    printf '%s\n' "$do_out" >&2
    cat "$TMP/etcDO/default/grub" >&2 2>/dev/null || true
fi

sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcLvm|g" >"$TMP/phase_d_lvm.sh"
mkdir -p "$TMP/etcLvm/default/grub.d" "$TMP/binLvm"
cat >"$TMP/etcLvm/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="quiet"
EOF
cat >"$TMP/binLvm/update-grub" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$TMP/binLvm/lvs" <<'EOF'
#!/bin/sh
echo "vg lv"
EOF
cat >"$TMP/binLvm/lsblk" <<'EOF'
#!/bin/sh
case "$*" in
*"SOURCE /"*) echo /dev/vda2 ;;
esac
EOF
chmod 755 "$TMP/binLvm/update-grub" "$TMP/binLvm/lvs" "$TMP/binLvm/lsblk"
lvm_out=$(
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binLvm:$PATH" GRUB_ARGS="net.ifnames=0 ip=dhcp nvmeof_auto" \
            GRUB_DEFAULT_ONLY=0 GRUB_DROP_WORDS="quiet rhgb" \
            CONSOLE=console=ttyS0,115200 PHASE_E_LVM_PARAM=1 GRUB_REGEN=update-grub
        # shellcheck source=/dev/null
        . "$TMP/phase_d_lvm.sh"
        phase_d >/dev/null
        phase_d >/dev/null
        echo "GRUB_ARGS=$GRUB_ARGS"
    ) 2>&1
)
lvm_rc=$?
if [ "$lvm_rc" -eq 0 ] &&
    printf '%s\n' "$lvm_out" |
    grep -Fxq 'GRUB_ARGS=net.ifnames=0 ip=dhcp nvmeof_auto rd.lvm.lv=vg/lv console=ttyS0,115200' &&
    grep -Fxq 'GRUB_CMDLINE_LINUX_DEFAULT="net.ifnames=0 ip=dhcp nvmeof_auto rd.lvm.lv=vg/lv console=ttyS0,115200"' \
        "$TMP/etcLvm/default/grub"; then
    pass "phase D builds GRUB_ARGS once and stays idempotent across reruns"
else
    bad "phase D duplicates CONSOLE/rd.lvm.lv in GRUB_ARGS (rc=$lvm_rc)"
    printf '%s\n' "$lvm_out" >&2
    cat "$TMP/etcLvm/default/grub" >&2 2>/dev/null || true
fi

sed -n -e '/^golden_grub_args() {/,/^}$/p' -e '/^phase_d() {/,/^}$/p' \
    "$ROOT/golden/shared/golden-common.sh" |
    sed "s|/etc|$TMP/etcMk|g" >"$TMP/phase_d_mk.sh"
mkdir -p "$TMP/etcMk/default/grub.d" "$TMP/binMk"
cat >"$TMP/etcMk/default/grub" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT=""
EOF
cat >"$TMP/binMk/grub2-mkconfig" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "$TMP/binMk/grub2-mkconfig"
mk_rc=0
mk_out=$(
    (
        set -euo pipefail
        log() { :; }
        golden_update_bls_if_present() { :; }
        PATH="$TMP/binMk:/usr/bin:/bin" GRUB_ARGS="net.ifnames=0" \
            GRUB_DEFAULT_ONLY=0 GRUB_DROP_WORDS="quiet rhgb" CONSOLE='' \
            PHASE_E_LVM_PARAM=0 GRUB_REGEN=mkconfig GRUB_MKCONFIG=grub2-mkconfig \
            GRUB_CFG="$TMP/etcMk/grub.cfg"
        # shellcheck source=/dev/null
        . "$TMP/phase_d_mk.sh"
        phase_d
    ) 2>&1
) || mk_rc=$?
if [ "$mk_rc" -ne 0 ] &&
    printf '%s\n' "$mk_out" | grep -Fq 'refusing to boot with a stale'; then
    pass "phase D fails closed when grub2-mkconfig fails"
else
    bad "phase D warns and keeps a stale grub.cfg when grub2-mkconfig fails (rc=$mk_rc)"
    printf '%s\n' "$mk_out" >&2
fi

# [13] grubby success must not skip /etc/kernel/cmdline synchronization and
# both BLS paths must apply GRUB_DROP_WORDS.
mkdir -p "$TMP/bls-grubby-ok" "$TMP/grubby-ok-bin"
cat >"$TMP/grubby-ok-bin/grubby" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${GRUBBY_MARKER:?}"
exit 0
EOF
chmod 755 "$TMP/grubby-ok-bin/grubby"
printf 'title ok\nversion ok\noptions root=UUID=abc ro quiet rhgb\n' >"$TMP/bls-grubby-ok/one.conf"
printf 'root=UUID=abc ro quiet\n' >"$TMP/kernel-cmdline-ok"
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    PATH=$TMP/grubby-ok-bin:/usr/bin:/bin
    GRUB_ARGS='net.ifnames=0 ip=dhcp'
    GRUB_DROP_WORDS='quiet rhgb'
    GOLDEN_KERNEL_CMDLINE=$TMP/kernel-cmdline-ok
    GRUBBY_MARKER=$TMP/grubby-ok-called
    export PATH GRUB_ARGS GRUB_DROP_WORDS GOLDEN_KERNEL_CMDLINE GRUBBY_MARKER
    golden_update_bls_cmdline "$TMP/bls-grubby-ok" || exit 1
    grep -q -- '--update-kernel=ALL' "$TMP/grubby-ok-called" || exit 1
    grep -Fq -- '--remove-args=quiet rhgb' "$TMP/grubby-ok-called" || exit 1
    grep -Fxq 'options root=UUID=abc ro net.ifnames=0 ip=dhcp' \
        "$TMP/bls-grubby-ok/one.conf" || exit 1
    grep -Fxq 'root=UUID=abc ro net.ifnames=0 ip=dhcp' \
        "$TMP/kernel-cmdline-ok" || exit 1
) >"$TMP/bls-grubby-ok.log" 2>&1; then
    pass "grubby success still synchronizes /etc/kernel/cmdline and drops quiet/rhgb"
else
    bad "grubby success skips /etc/kernel/cmdline or keeps quiet/rhgb"
    cat "$TMP/bls-grubby-ok.log" >&2 2>/dev/null || true
    cat "$TMP/grubby-ok-called" >&2 2>/dev/null || true
fi

# [14] find_esp must not pick an arbitrary EFI partition from another disk, and
# ESP validation/UUID must follow the actual mode and volume id.
sed -n '/^find_esp() {/,/^}$/p' "$ROOT/golden/shared/golden-common.sh" |
    sed 's|\[ -b "\$mnt" \]|[ -e "$mnt" ]|g' >"$TMP/find_esp.sh"
mkdir -p "$TMP/find-esp-bin"
cat >"$TMP/find-esp-bin/findmnt" <<'EOF'
#!/bin/bash
if [ "$*" = "-no SOURCE /boot/efi" ]; then
    [ -n "${STUB_EFI_MOUNT:-}" ] || exit 1
    echo "$STUB_EFI_MOUNT"
    exit 0
fi
if [ "$*" = "-no SOURCE /boot" ]; then
    [ -n "${STUB_BOOT_SRC:-}" ] || exit 1
    echo "$STUB_BOOT_SRC"
    exit 0
fi
exit 1
EOF
cat >"$TMP/find-esp-bin/lsblk" <<'EOF'
#!/bin/bash
case "$*" in
"-no SOURCE /") echo "${STUB_ROOT_SRC:-/dev/vda2}" ;;
"-rno NAME,PKNAME")
    printf 'vda %s\n' "${STUB_PKNAME_VDA:-}"
    printf 'vda2 vda\n'
    printf 'vdb %s\n' ""
    printf 'vdb1 vdb\n'
    ;;
"-n -r -o PATH,PARTTYPENAME -- /dev/vda")
    printf '%s\n' "${STUB_VDA_PARTS:-/dev/vda1 EFI System
/dev/vda2 Linux filesystem}"
    ;;
"-n -r -o PATH,PARTTYPENAME -- /dev/vdb")
    printf '%s\n' "${STUB_VDB_PARTS:-/dev/vdb1 EFI System
/dev/vdb2 Linux filesystem}"
    ;;
"-no PATH,PARTTYPENAME")
    printf '/dev/vdb1 EFI System\n/dev/vda1 EFI System\n'
    ;;
*) exit 1 ;;
esac
EOF
chmod 755 "$TMP/find-esp-bin/findmnt" "$TMP/find-esp-bin/lsblk"
: >"$TMP/efi.dev"
run_find_esp() {
    (
        set -euo pipefail
        PATH="$TMP/find-esp-bin:$PATH"
        for v in $(compgen -v STUB_); do export "${v:?}"; done
        # shellcheck source=golden/shared/golden-common.sh
        . "$ROOT/golden/shared/golden-common.sh"
        # shellcheck source=/dev/null
        . "$TMP/find_esp.sh"
        find_esp
    )
}
got_esp=$(STUB_EFI_MOUNT="$TMP/efi.dev" run_find_esp)
if [ "$got_esp" = "$TMP/efi.dev" ]; then
    pass "find_esp prefers the mounted /boot/efi source"
else
    bad "find_esp ignores the mounted /boot/efi source (got '$got_esp')"
fi
got_esp=$(STUB_ROOT_SRC=/dev/vda2 STUB_VDA_PARTS='/dev/vda1 EFI System
/dev/vda2 Linux filesystem' STUB_VDB_PARTS='/dev/vdb1 EFI System' run_find_esp)
if [ "$got_esp" = "/dev/vda1" ]; then
    pass "find_esp locates the ESP on the root disk"
else
    bad "find_esp picks another disk's EFI partition (got '$got_esp')"
fi
got_esp=$(STUB_ROOT_SRC=/dev/vda2 STUB_VDA_PARTS='/dev/vda1 Linux filesystem
/dev/vda2 Linux filesystem' STUB_VDB_PARTS='/dev/vdb1 EFI System' run_find_esp)
if [ -z "$got_esp" ]; then
    pass "find_esp fails safely when the root disk has no ESP"
else
    bad "find_esp falls back to another disk without an ESP on the root disk (got '$got_esp')"
fi
got_esp=$(STUB_ROOT_SRC=/dev/mapper/vg-root STUB_BOOT_SRC=/dev/vda2 \
    STUB_VDA_PARTS='/dev/vda1 EFI System' STUB_VDB_PARTS='/dev/vdb1 EFI System' \
    run_find_esp)
if [ "$got_esp" = "/dev/vda1" ]; then
    pass "find_esp uses the /boot disk when root is on LVM"
else
    bad "find_esp cannot locate the ESP from the /boot disk (got '$got_esp')"
fi

# esp_is_4k_volid must compare against ESP_VOLID instead of a fixed value.
python3 - "$TMP/esp-custom" <<'EOF'
import struct, sys
b = bytearray(512)
struct.pack_into("<H", b, 11, 4096)
struct.pack_into("<I", b, 0x43, 0xABCD1234)
open(sys.argv[1], "wb").write(b)
EOF
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    ESP_VOLID=ABCD1234 esp_is_4k_volid "$TMP/esp-custom"
); then
    pass "esp_is_4k_volid accepts an overridden ESP_VOLID"
else
    bad "esp_is_4k_volid remains pinned to 855B91DF"
fi
if ( set -euo pipefail
    # shellcheck source=golden/shared/golden-common.sh
    . "$ROOT/golden/shared/golden-common.sh"
    ! ESP_VOLID=12345678 esp_is_4k_volid "$TMP/esp-custom"
); then
    pass "esp_is_4k_volid rejects a mismatched ESP_VOLID"
else
    bad "esp_is_4k_volid accepts a mismatched ESP_VOLID"
fi

# [15] phase_e fixtures: safety gates, precondition ordering, cleanup, ESP
# UUID/volid handling and kernel argument deduplication.
CP_BIN=$(command -v cp)
setup_phase_e_case() { # dir [volid]
    local d=$1 volid=${2:-855B91DF}
    rm -rf "$d"
    mkdir -p "$d/bin" "$d/boot/efi" "$d/tmp"
    python3 - "$d/esp.img" "$volid" <<'EOF'
import struct, sys
b = bytearray(512)
struct.pack_into("<H", b, 11, 4096)
struct.pack_into("<I", b, 0x43, int(sys.argv[2], 16))
open(sys.argv[1], "wb").write(b)
EOF
    : >"$d/disk.img"
    : >"$d/vmlinuz"
    printf 'initrd\n' >"$d/initrd"
    printf 'old-esp-content\n' >"$d/boot/efi/old.txt"
    cat >"$d/bin/lsblk" <<EOF
#!/bin/bash
case "\$*" in
*bno*SIZE*) echo "\${STUB_ESP_SIZE:-268435456}" ;;
*SOURCE*" /"*) echo "\${STUB_ROOTDEV:-/dev/vda2}" ;;
esac
exit 0
EOF
    cat >"$d/bin/findmnt" <<EOF
#!/bin/bash
case "\$1" in
*/boot/efi)
    [ -f "$d/mounted" ]
    exit
    ;;
esac
case "\$*" in
*"SOURCE --target"*)
    [ -n "\${STUB_SB_SRC:-}" ] || exit 1
    echo "\$STUB_SB_SRC"
    exit 0
    ;;
*"TARGET --target"*)
    [ -n "\${STUB_SB_MNT:-}" ] || exit 1
    echo "\$STUB_SB_MNT"
    exit 0
    ;;
esac
exit 1
EOF
    cat >"$d/bin/mount" <<EOF
#!/bin/bash
echo "\$*" >> "$d/mount.log"
[ -z "\${STUB_MOUNT_FAIL:-}" ] || exit 1
: > "$d/mounted"
EOF
    cat >"$d/bin/umount" <<EOF
#!/bin/bash
echo "\$*" >> "$d/umount.log"
[ -z "\${STUB_UMOUNT_FAIL:-}" ] || exit 1
rm -f "$d/mounted"
EOF
    cat >"$d/bin/mkfs.fat" <<EOF
#!/bin/bash
echo "\$*" >> "$d/mkfs.log"
esp="\${@: -1}"
python3 - "\$esp" <<'PY'
import struct, sys
b = bytearray(512)
struct.pack_into('<H', b, 11, 4096)
open(sys.argv[1], 'wb').write(b)
PY
EOF
    cat >"$d/bin/ss" <<EOF
#!/bin/bash
if [ -f "$d/ss.out" ]; then
    cat "$d/ss.out"
else
    printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\n'
fi
EOF
    cat >"$d/bin/blkid" <<EOF
#!/bin/bash
case "\$*" in
*UUID*) echo "\${STUB_BLKID_UUID:-11111111-2222-3333-4444-555555555555}" ;;
esac
EOF
    cat >"$d/bin/grub2-mkimage" <<EOF
#!/bin/bash
echo "\$*" >> "$d/mkimage.log"
if [ "\${1:-}" = "--version" ]; then
    echo "\${STUB_GRUB_VERSION:-grub-mkimage (GRUB) 2.14}"
    exit 0
fi
while [ \$# -gt 0 ]; do
    if [ "\$1" = "-o" ]; then
        shift
        : > "\$1"
    fi
    shift
done
EOF
    cat >"$d/bin/lvs" <<EOF
#!/bin/bash
[ -n "\${STUB_LVS:-}" ] || exit 1
echo "\$STUB_LVS"
EOF
    cat >"$d/bin/cp" <<EOF
#!/bin/bash
if [ -n "\${STUB_CP_FAIL_MATCH:-}" ]; then
    case "\$*" in
    *"\${STUB_CP_FAIL_MATCH}"*) exit 1 ;;
    esac
fi
exec "$CP_BIN" "\$@"
EOF
    chmod 755 "$d/bin/"*
    sed -n '/^phase_e() {/,/^# 512-sector GPT/p' \
        "$ROOT/golden/shared/golden-common.sh" | sed '$d' |
        sed -e "s|/tmp/|$d/tmp/|g" \
            -e "s|/boot/efi|$d/boot/efi|g" \
            -e 's|\[ -b "\$esp" \]|[ -f "$esp" ]|g' \
            -e 's|\[ -b "\$disk" \]|[ -f "$disk" ]|g' >"$d/phase_e.sh"
}
run_phase_e_case() { # dir
    local d=$1
    (
        set -euo pipefail
        export PATH="$d/bin:/usr/bin:/bin"
        export STUB_ESP="${STUB_ESP:-$d/esp.img}"
        export STUB_DISK="${STUB_DISK:-$d/disk.img}"
        export STUB_ROOTDEV="${STUB_ROOTDEV:-/dev/vda2}"
        for v in $(compgen -v STUB_); do export "${v:?}"; done
        # shellcheck source=golden/shared/golden-common.sh
        . "$ROOT/golden/shared/golden-common.sh"
        root_disk() { [ -n "${STUB_DISK:-}" ] && echo "$STUB_DISK"; }
        find_esp() { [ -n "${STUB_ESP:-}" ] && echo "$STUB_ESP"; }
        gpt_sector() { echo 4096; }
        VMLINUZ_SRC="$d/vmlinuz"
        INITRD_SRC="$d/initrd"
        VMLINUZ_ESP_NAME=vmlinuz-test
        INITRD_ESP_NAME=initrd-test
        MENU_LABEL="Test"
        KVER='test'
        GRUB_ARGS="${GRUB_ARGS-net.ifnames=0 ip=dhcp nvmeof_auto}"
        CONSOLE="${CONSOLE-console=ttyS0,115200}"
        # shellcheck source=/dev/null
        . "$d/phase_e.sh"
        phase_e
    )
}
phase_e_out() { # dir -> runs phase_e with caller-provided env, captures output
    local d=$1 rc=0
    run_phase_e_case "$d" >"$d/run.log" 2>&1 || rc=$?
    return "$rc"
}

# Safety gate: active local :4420 must block even with --skip-disk.
d=$TMP/pe-skip-4420
setup_phase_e_case "$d"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nESTAB 0 0 10.0.0.1:4420 10.0.0.2:54321\n' >"$d/ss.out"
pe_rc=0
DO_DISK=0 YES=1 STUB_ESP_SIZE=268435456 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'active NVMe/TCP connection on :4420' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ] && [ ! -e "$d/mkfs.log" ]; then
    pass "phase E runs the :4420 gate with --skip-disk before refreshing the ESP"
else
    bad "phase E skips the :4420 gate with --skip-disk"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# Safety gate: established client connection to a remote :4420 must block.
d=$TMP/pe-remote-4420
setup_phase_e_case "$d"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nESTAB 0 0 10.0.0.1:54321 10.0.0.2:4420\n' >"$d/ss.out"
pe_rc=0
DO_DISK=1 YES=1 STUB_ESP_SIZE=268435456 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'active NVMe/TCP connection on :4420' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mkfs.log" ]; then
    pass "phase E detects an established client connection to a remote :4420"
else
    bad "phase E misses a client connection to a remote :4420"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# Safety gate: ESP capacity must be checked even with --skip-disk or an
# interactive decline.
d=$TMP/pe-skip-small
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 STUB_ESP_SIZE=104857600 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq '4K FAT32 needs >= 256 MiB' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ]; then
    pass "phase E checks ESP capacity with --skip-disk"
else
    bad "phase E skips the ESP capacity check with --skip-disk"
    cat "$d/run.log" >&2 2>/dev/null || true
fi
d=$TMP/pe-n-small
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=1 YES=0 STUB_ESP_SIZE=104857600 phase_e_out "$d" <<<"n" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq '4K FAT32 needs >= 256 MiB' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ]; then
    pass "phase E checks ESP capacity after an interactive decline"
else
    bad "phase E skips the ESP capacity check after an interactive decline"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# Safety gate: --skip-disk without --yes must still confirm the ESP refresh;
# declining must leave /boot/efi untouched, and confirming must refresh it.
d=$TMP/pe-skip-no-confirm
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=0 STUB_ESP_SIZE=268435456 phase_e_out "$d" <<<"n" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'declined by operator' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ]; then
    pass "phase E requires confirmation for --skip-disk ESP refresh"
else
    bad "phase E clears the ESP with --skip-disk and no --yes"
    cat "$d/run.log" >&2 2>/dev/null || true
fi
d=$TMP/pe-skip-confirm-yes
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=0 STUB_ESP_SIZE=268435456 phase_e_out "$d" <<<"y" || pe_rc=$?
if [ "$pe_rc" -eq 0 ] && [ ! -e "$d/boot/efi/old.txt" ] &&
    [ -e "$d/boot/efi/EFI/BOOT/grub.cfg" ]; then
    pass "phase E refreshes the ESP after --skip-disk confirmation"
else
    bad "phase E fails to refresh the ESP after confirmation"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# umount failure must abort before mkfs.fat.
d=$TMP/pe-umount-fail
setup_phase_e_case "$d" DEADBEEF
: >"$d/mounted"
pe_rc=0
DO_DISK=1 YES=1 STUB_ESP_SIZE=268435456 STUB_UMOUNT_FAIL=1 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'cannot unmount' "$d/run.log" &&
    grep -Fq 'before rebuilding the ESP' "$d/run.log" &&
    [ ! -e "$d/mkfs.log" ] && [ -f "$d/boot/efi/old.txt" ]; then
    pass "phase E aborts when /boot/efi cannot be unmounted before mkfs"
else
    bad "phase E ignores a failed umount and still runs mkfs.fat"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# Preconditions checked before the ESP is cleared: --grub-efi, mkimage version,
# Secure Boot chain config, and cleanup after a refresh failure.
d=$TMP/pe-grubefi-missing
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 GRUB_EFI="$d/missing.efi" EMBED_B64_BOOTX64='' \
    EMBED_B64_SHIM='' EMBED_B64_GRUB='' phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq -- '--grub-efi file missing' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ] && [ ! -e "$d/mkfs.log" ]; then
    pass "phase E validates --grub-efi before clearing the ESP"
else
    bad "phase E clears the ESP before validating --grub-efi"
    cat "$d/run.log" >&2 2>/dev/null || true
fi
d=$TMP/pe-grub-version
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 GRUB_EFI='' EMBED_B64_BOOTX64='' EMBED_B64_SHIM='' EMBED_B64_GRUB='' \
    STUB_GRUB_VERSION='grub-mkimage (GRUB) 2.06' phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'version 2.06 < 2.12' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ] && [ ! -e "$d/mkfs.log" ]; then
    pass "phase E checks the GRUB mkimage version before clearing the ESP"
else
    bad "phase E clears the ESP before checking the GRUB mkimage version"
    cat "$d/run.log" >&2 2>/dev/null || true
fi
d=$TMP/pe-sb-missing-cfg
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 GRUB_CFG="$d/no-grub.cfg" \
    EMBED_B64_SHIM=$(printf 'shim\n' | base64 -w0) \
    EMBED_B64_GRUB=$(printf 'grub\n' | base64 -w0) phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'distro GRUB config not found' "$d/run.log" &&
    [ -f "$d/boot/efi/old.txt" ] && [ ! -e "$d/mount.log" ] &&
    [ -z "$(find "$d/tmp" -mindepth 1 -print -quit)" ]; then
    pass "phase E validates the Secure Boot chain config before clearing the ESP"
else
    bad "phase E clears the ESP before validating the Secure Boot chain config"
    cat "$d/run.log" >&2 2>/dev/null || true
fi
d=$TMP/pe-refresh-fail
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 EMBED_B64_BOOTX64=$(printf 'grub-image\n' | base64 -w0) \
    EMBED_B64_SHIM='' EMBED_B64_GRUB='' STUB_CP_FAIL_MATCH=initrd-test \
    phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -ne 0 ] && grep -Fq 'cannot copy' "$d/run.log" &&
    [ ! -e "$d/mounted" ] && [ -s "$d/umount.log" ] &&
    [ -z "$(find "$d/tmp" -mindepth 1 -print -quit)" ]; then
    pass "phase E unmounts and removes temporary files when the ESP refresh fails"
else
    bad "phase E leaves /boot/efi mounted or temporary files after a refresh failure"
    cat "$d/run.log" >&2 2>/dev/null || true
fi

# ESP volid/UUID: actual ESP value is used, an override with a matching volid
# skips mkfs, and an override with a different volid reformats once.
d=$TMP/pe-volid-match
setup_phase_e_case "$d" ABCD1234
pe_rc=0
DO_DISK=1 YES=1 ESP_VOLID=ABCD1234 PHASE_E_LVM_PARAM=0 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -eq 0 ] && [ ! -e "$d/mkfs.log" ] &&
    grep -Fxq '    search --no-floppy --fs-uuid --set=root ABCD-1234' \
        "$d/boot/efi/EFI/BOOT/grub.cfg" &&
    ! grep -Fq '855B-91DF' "$d/boot/efi/EFI/BOOT/grub.cfg"; then
    pass "phase E skips mkfs for a matching ESP_VOLID and uses the actual fs-uuid"
else
    bad "phase E repeats mkfs or writes a mismatched fs-uuid for an ESP_VOLID override"
    cat "$d/run.log" >&2 2>/dev/null || true
    cat "$d/boot/efi/EFI/BOOT/grub.cfg" >&2 2>/dev/null || true
fi
d=$TMP/pe-volid-reformat
setup_phase_e_case "$d" 855B91DF
pe_rc=0
DO_DISK=1 YES=1 ESP_VOLID=ABCD1234 PHASE_E_LVM_PARAM=0 phase_e_out "$d" || pe_rc=$?
pe_rc2=0
DO_DISK=1 YES=1 ESP_VOLID=ABCD1234 PHASE_E_LVM_PARAM=0 phase_e_out "$d" || pe_rc2=$?
if [ "$pe_rc" -eq 0 ] && [ "$pe_rc2" -eq 0 ] &&
    [ "$(wc -l <"$d/mkfs.log" 2>/dev/null || echo 0)" -eq 1 ] &&
    grep -Fxq '    search --no-floppy --fs-uuid --set=root ABCD-1234' \
        "$d/boot/efi/EFI/BOOT/grub.cfg"; then
    pass "phase E reformats a mismatched ESP_VOLID once and then skips mkfs"
else
    bad "phase E reformats repeatedly or mismatches the fs-uuid after an ESP_VOLID override"
    cat "$d/run.log" >&2 2>/dev/null || true
    cat "$d/boot/efi/EFI/BOOT/grub.cfg" >&2 2>/dev/null || true
fi
d=$TMP/pe-esp-actual-uuid
setup_phase_e_case "$d" CAFE1234
pe_rc=0
DO_DISK=0 YES=1 PHASE_E_LVM_PARAM=0 phase_e_out "$d" || pe_rc=$?
if [ "$pe_rc" -eq 0 ] &&
    grep -Fxq '    search --no-floppy --fs-uuid --set=root CAFE-1234' \
        "$d/boot/efi/EFI/BOOT/grub.cfg" &&
    [ ! -e "$d/mkfs.log" ]; then
    pass "phase E reads the ESP fs-uuid from the actual ESP with --skip-disk"
else
    bad "phase E uses a fixed fs-uuid instead of the actual ESP volume id"
    cat "$d/run.log" >&2 2>/dev/null || true
    cat "$d/boot/efi/EFI/BOOT/grub.cfg" >&2 2>/dev/null || true
fi

# Kernel arguments built once: no duplicate CONSOLE or rd.lvm.lv in grub.cfg.
d=$TMP/pe-args-dedup
setup_phase_e_case "$d"
pe_rc=0
DO_DISK=0 YES=1 PHASE_E_LVM_PARAM=1 STUB_LVS='vg lv' \
    GRUB_ARGS='net.ifnames=0 ip=dhcp nvmeof_auto console=ttyS0,115200 rd.lvm.lv=vg/lv' \
    CONSOLE=console=ttyS0,115200 phase_e_out "$d" || pe_rc=$?
linux_line=$(grep '^    linux ' "$d/boot/efi/EFI/BOOT/grub.cfg" 2>/dev/null || true)
if [ "$pe_rc" -eq 0 ] &&
    [ "$(printf '%s\n' "$linux_line" | grep -o 'console=ttyS0,115200' | wc -l)" -eq 1 ] &&
    [ "$(printf '%s\n' "$linux_line" | grep -o 'rd.lvm.lv=vg/lv' | wc -l)" -eq 1 ]; then
    pass "phase E writes CONSOLE and rd.lvm.lv once in the ESP grub.cfg"
else
    bad "phase E duplicates CONSOLE or rd.lvm.lv in grub.cfg (rc=$pe_rc)"
    printf '%s\n' "$linux_line" >&2
    cat "$d/run.log" >&2 2>/dev/null || true
fi

if [ "$fail" -eq 0 ]; then
    echo "test-golden-script-regressions: OK"
else
    exit 1
fi
