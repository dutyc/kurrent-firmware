# shellcheck shell=bash
# golden-common.sh - shared stages for the golden image setup scripts.
#
# Sourced by golden/*/golden-image-setup-*.sh.  The distributions keep their
# own pre-library stages (package manager, kernel/initrd, initramfs modules,
# network stack); this library owns the stages that must
# behave identically: argument parsing, C/D/F, the whole E disk layout, and the
# in-initrd 95nvmeof runtime hook (including family-aware wait and the shared
# tlshd/connect keyring session).
#
# Callers must set before golden_init:
#   SCRIPT_DIR, KVER, MIRROR, GRUB_ARGS, MENU_LABEL,
#   INITRD_SRC_TEMPLATE, INITRD_ESP_NAME_TEMPLATE (@KVER@ is substituted),
#   IDENTITY_DIRS (array)
# Optional overrides:
#   VMLINUZ_SRC_TEMPLATE (default /boot/vmlinuz-@KVER@),
#   VMLINUZ_ESP_NAME_TEMPLATE (default vmlinuz-@KVER@; Arch images use the
#   unversioned /boot/vmlinuz-linux),
#   NVMEOF_SHELL (default bash), GRUB_CFG (default /boot/grub2/grub.cfg),
#   GRUB_MKCONFIG (default grub2-mkconfig; Arch uses grub-mkconfig),
#   SB_GRUB_ALIAS (second-stage name required by the shim; Leap uses grub.efi)

ESP_VOLID=${ESP_VOLID:-855B91DF}
# ESP_UUID is derived from the volume id read back from the ESP before
# grub.cfg is generated.
ESP_UUID=
CONSOLE=${CONSOLE:-console=ttyS0,115200}
DO_DISK=${DO_DISK:-1}
YES=${YES:-0}
KEEP_SOURCES=${KEEP_SOURCES:-0}
GRUB_EFI=${GRUB_EFI:-}
VMLINUZ_SRC_TEMPLATE=${VMLINUZ_SRC_TEMPLATE:-/boot/vmlinuz-@KVER@}
VMLINUZ_ESP_NAME_TEMPLATE=${VMLINUZ_ESP_NAME_TEMPLATE:-vmlinuz-@KVER@}
NVMEOF_SHELL=${NVMEOF_SHELL:-bash}
GRUB_CFG=${GRUB_CFG:-/boot/grub2/grub.cfg}
MKFS_FAT_OPTS=${MKFS_FAT_OPTS:--S 4096}
GRUB_MKIMAGE=${GRUB_MKIMAGE:-grub2-mkimage}
GRUB_MKCONFIG=${GRUB_MKCONFIG:-grub2-mkconfig}
GRUB_REGEN=${GRUB_REGEN:-mkconfig}
SB_GRUB_ALIAS=${SB_GRUB_ALIAS:-}
GRUB_DEFAULT_ONLY=${GRUB_DEFAULT_ONLY:-0}
GRUB_DROP_WORDS=${GRUB_DROP_WORDS:-quiet rhgb}
PHASE_C_NETWORKD=${PHASE_C_NETWORKD:-0}
PHASE_E_LVM_FALLBACK=${PHASE_E_LVM_FALLBACK:-1}
PHASE_E_LVM_PARAM=${PHASE_E_LVM_PARAM:-1}

log() { echo "==> $*"; }

# Single-file fallback extracts temporary trees; remove them on exit.
GOLDEN_TMP_DIRS=()
golden_cleanup_tmp() {
    local d
    for d in ${GOLDEN_TMP_DIRS[@]+"${GOLDEN_TMP_DIRS[@]}"}; do
        [ -n "$d" ] && rm -rf "$d"
    done
}
trap golden_cleanup_tmp EXIT

usage() {
    sed -n '2,/^# ==== END USAGE/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'
    exit 0
}

# shellcheck disable=SC2034 # MIRROR is consumed by caller scripts
golden_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
        -d) COMPONENT_DIR=$2; shift 2 ;;
        -k) KVER=$2; shift 2 ;;
        --skip-disk) DO_DISK=0; shift ;;
        --no-serial) CONSOLE=; shift ;;
        --yes) YES=1; shift ;;
        --grub-efi) GRUB_EFI=$2; shift 2 ;;
        --mirror) MIRROR=$2; shift 2 ;;
        --keep-sources) KEEP_SOURCES=1; shift ;;
        -h | --help) usage ;;
        *) echo "ERROR: unknown option: $1" >&2; exit 1 ;;
        esac
    done
}

release_embedded_components() {
    [ -n "$EMBED_B64_CONNECT" ] || { echo "ERROR: no embedded components (run bash golden/shared/embed-components.py)" >&2; return 1; }
    local d; d=$(mktemp -d /tmp/nvmeof-components.XXXXXX)
    echo "$EMBED_B64_CONNECT" | base64 -d > "$d/nvmeof-connect"
    echo "$EMBED_B64_RUNTIME" | base64 -d > "$d/nvmeof-runtime"
    mkdir -p "$d/initramfs/hooks" "$d/initramfs/scripts/local-top"
    echo "$EMBED_B64_HOOK" | base64 -d > "$d/initramfs/hooks/nvmeof"
    echo "$EMBED_B64_LOCALTOP" | base64 -d > "$d/initramfs/scripts/local-top/nvmeof"
    chmod 0755 "$d/nvmeof-connect" "$d/initramfs/hooks/nvmeof" "$d/initramfs/scripts/local-top/nvmeof"
    chmod 0644 "$d/nvmeof-runtime"
    printf '%s\n' "$d"
}

golden_resolve_components() {
    # Default component directory: explicit -d > repository-relative (dev mode, component changes take effect immediately) > embedded copies (single-file distribution)
    [ -n "${COMPONENT_DIR:-}" ] && return 0
    if [ -f "$SCRIPT_DIR/../../initramfs-nvmeof/nvmeof-connect" ] \
       && [ -f "$SCRIPT_DIR/../../initramfs-nvmeof/nvmeof-runtime" ] \
       && [ -f "$SCRIPT_DIR/../../initramfs-nvmeof/initramfs/hooks/nvmeof" ] \
       && [ -f "$SCRIPT_DIR/../../initramfs-nvmeof/initramfs/scripts/local-top/nvmeof" ]; then
        COMPONENT_DIR=$(cd "$SCRIPT_DIR/../../initramfs-nvmeof" && pwd)
    else
        echo "    repository components unavailable, extracting the embedded copies..."
        COMPONENT_DIR=$(release_embedded_components) || exit 1
        # release runs in a command substitution; register the tree here so the
        # EXIT trap in the parent shell removes it.
        GOLDEN_TMP_DIRS+=("$COMPONENT_DIR")
    fi
}

golden_check_nvmeof_component() {
    [ -f "$COMPONENT_DIR/nvmeof-connect" ] || {
        echo "ERROR: missing $COMPONENT_DIR/nvmeof-connect (see -d)"; exit 1
    }
    [ -f "$COMPONENT_DIR/nvmeof-runtime" ] || {
        echo "ERROR: missing $COMPONENT_DIR/nvmeof-runtime (see -d)"; exit 1
    }
    grep -q -- '--hostid' "$COMPONENT_DIR/nvmeof-connect" || {
        echo "ERROR: nvmeof-connect lacks the hostid fix; update the component"; exit 1
    }
}

golden_install_tlshd_config() {
    # tlshd exits immediately when its config file is missing; an empty file is enough (ktls-utils behaviour)
    mkdir -p /etc/tlshd
    [ -e /etc/tlshd/config ] || : > /etc/tlshd/config
}

# Pinned ktls-utils source build for distributions whose package predates the
# NVMe TLS 1.3 PSK handshake (Ubuntu 24.04 ships 0.9, which links no GnuTLS PSK
# credentials). The tarball is the same release Arch builds.
GOLDEN_KTLS_UTILS_TAG="ktls-utils-1.5.0"
GOLDEN_KTLS_UTILS_COMMIT="d0b4de1ba000fe6baf739e85f17bca33b821a16f"
GOLDEN_KTLS_UTILS_SHA256="2a40edd383dc5910c375c36606ed941d013dbf4eaf7b9421b7b5bb09dc194ec4"
GOLDEN_KTLS_UTILS_URL="https://codeload.github.com/oracle/ktls-utils/tar.gz/refs/tags/${GOLDEN_KTLS_UTILS_TAG}"

# grep -q would close the pipe on the first match; nm then dies of SIGPIPE and
# pipefail fails the check despite the symbol being present.
golden_tlshd_has_psk() { # $1 binary
    nm -D "$1" 2>/dev/null | grep gnutls_psk_allocate_client_credentials >/dev/null
}

golden_build_ktls_utils() {
    local state=/usr/lib/ktls-utils.golden-version
    if [ -x /usr/sbin/tlshd ] && [ "$(cat "$state" 2>/dev/null)" = "$GOLDEN_KTLS_UTILS_TAG" ]; then
        echo "    tlshd is already ${GOLDEN_KTLS_UTILS_TAG}, skipping the build"
        return 0
    fi
    local url=${GOLDEN_KTLS_UTILS_SOURCE_URL:-$GOLDEN_KTLS_UTILS_URL}
    local work src
    work=$(mktemp -d /var/tmp/ktls-utils.XXXXXX)
    echo "    building ${GOLDEN_KTLS_UTILS_TAG} (pinned commit ${GOLDEN_KTLS_UTILS_COMMIT})"
    curl -fsSL --retry 3 --connect-timeout 20 -o "$work/src.tar" "$url" || {
        echo "ERROR: cannot download the ktls-utils source: $url" >&2
        echo "       set GOLDEN_KTLS_UTILS_SOURCE_URL to a reachable mirror or file:// path" >&2
        rm -rf "$work"
        exit 1
    }
    echo "$GOLDEN_KTLS_UTILS_SHA256  $work/src.tar" | sha256sum -c - >/dev/null || {
        echo "ERROR: ktls-utils tarball SHA256 mismatch" >&2
        rm -rf "$work"
        exit 1
    }
    tar -xf "$work/src.tar" -C "$work"
    src=$(find "$work" -mindepth 1 -maxdepth 1 -type d -name 'ktls-utils-*' | head -n 1)
    [ -n "$src" ] || { echo "ERROR: ktls-utils source directory not found" >&2; rm -rf "$work"; exit 1; }
    (
        cd "$src" || exit 1
        ./autogen.sh
        ./configure --prefix=/usr --sysconfdir=/etc
        make -j"$(nproc)"
        make install
    )
    rm -rf "$work"
    [ -x /usr/sbin/tlshd ] || { echo "ERROR: ktls-utils installed without /usr/sbin/tlshd" >&2; exit 1; }
    golden_tlshd_has_psk /usr/sbin/tlshd || {
        echo "ERROR: installed tlshd has no GnuTLS PSK support" >&2
        exit 1
    }
    # A wrong prefix can leave /usr/etc/tlshd behind; the canonical path is /etc/tlshd.
    rm -rf /usr/etc/tlshd
    echo "$GOLDEN_KTLS_UTILS_TAG" > "$state"
    echo "    $GOLDEN_KTLS_UTILS_TAG installed (tlshd links GnuTLS PSK)"
}

golden_init() {
    golden_parse_args "$@"
    golden_resolve_components
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (inside the golden image)"; exit 1; }
    case "$KVER" in
    '') echo "ERROR: empty kernel version (-k or uname -r)" >&2; exit 1 ;;
    esac
    INITRD_SRC=${INITRD_SRC_TEMPLATE//@KVER@/$KVER}
    INITRD_ESP_NAME=${INITRD_ESP_NAME_TEMPLATE//@KVER@/$KVER}
    VMLINUZ_SRC=${VMLINUZ_SRC_TEMPLATE//@KVER@/$KVER}
    VMLINUZ_ESP_NAME=${VMLINUZ_ESP_NAME_TEMPLATE//@KVER@/$KVER}
}

# ---------------------------------------------------------------- C ----------
phase_c() {
    log "[C] system configuration (fstab / hostname)"
    python3 - <<'PYEOF'
import shutil, time
path = '/etc/fstab'
lines = open(path).readlines()
out, changed = [], False
for ln in lines:
    if ln.startswith('#'):
        out.append(ln)
        continue
    f = ln.split()
    if len(f) < 2:
        out.append(ln)
        continue
    if f[1] == '/boot/efi':
        out.append('#' + ln)              # prevents boot-efi.mount failure -> emergency mode
        changed = True
        continue
    out.append(ln)
if changed:
    shutil.copy(path, f"{path}.golden-{time.strftime('%Y%m%d%H%M%S')}.bak")
    open(path, 'w').writelines(out)
    print('    fstab: commented out /boot/efi (backup .golden-*.bak)')
else:
    print('    fstab: /boot/efi already commented out or absent')
PYEOF

    rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
    case "$rootdev" in
    UUID=*)
        echo "    root already mounted by UUID ($rootdev)"
        ;;
    /dev/*)
        rootuuid=$(blkid -s UUID -o value "$rootdev")
        [ -n "$rootuuid" ] || { echo "ERROR: cannot read the UUID of $rootdev"; exit 1; }
        if grep -qE "^[^#].*[[:space:]]/[[:space:]]" /etc/fstab && [ -z "$(awk '$2=="/" && $1 !~ /^UUID=/' /etc/fstab)" ]; then
            echo "    fstab / entry already uses UUID=$rootuuid"
        else
            python3 - "$rootuuid" <<'PYEOF'
import shutil, sys, time
uuid, path = sys.argv[1], '/etc/fstab'
lines, out, changed = open(path).readlines(), [], False
for ln in lines:
    f = ln.split()
    if not ln.startswith('#') and len(f) >= 2 and f[1] == '/' and not f[0].startswith('UUID='):
        f[0] = f'UUID={uuid}'
        ln = '\t'.join(f) + '\n'
        changed = True
    out.append(ln)
if changed:
    shutil.copy(path, f"{path}.golden-{time.strftime('%Y%m%d%H%M%S')}.bak")
    open(path, 'w').writelines(out)
    print(f'    fstab: / entry pinned to UUID={uuid} (backup .golden-*.bak)')
else:
    print(f'    fstab: / entry already compliant (UUID={uuid})')
PYEOF
        fi
        ;;
    *) echo "WARN: unknown root device ($rootdev), skipping the UUID check" ;;
    esac

    if [ "$PHASE_C_NETWORKD" = 1 ]; then
        mkdir -p /etc/systemd/network
        if [ -f /etc/systemd/network/10-dhcp.network ]; then
            echo "    10-dhcp.network already present"
        else
            cat > /etc/systemd/network/10-dhcp.network <<'EOF'
[Match]
Name=e*

[Network]
DHCP=yes
EOF
            echo "    wrote 10-dhcp.network (DHCP on all links)"
        fi
    fi

    # hostname de-identification: the control plane sets the real hostname along the boot chain, so the golden image carries no clone identity.
    printf 'localhost\n' > /etc/hostname
    echo "    hostname placeholder: localhost (the control plane sets the production name)"

    # Installing or first using nvme-cli creates an instance host NQN/host ID and default discovery examples;
    # the golden image must not carry per-instance identity or connection config; NBCT supplies both at boot.
    rm -f /etc/nvme/hostnqn /etc/nvme/hostid /etc/nvme/discovery.conf
    echo "    nvme identity files removed (hostnqn/hostid/discovery.conf)"
}

# Single construction path for the kernel arguments shared by phase_d (distro
# GRUB/BLS) and phase_e (ESP grub.cfg): base GRUB_ARGS plus LVM root activation
# and the serial console, with duplicate tokens removed.
golden_grub_args() {
    local args=$GRUB_ARGS rootdev vglv
    if [ "$PHASE_E_LVM_PARAM" = 1 ] && command -v lvs >/dev/null 2>&1; then
        rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
        if [ -n "$rootdev" ] && lvs --noheadings -o vg_name,lv_name "$rootdev" >/dev/null 2>&1; then
            vglv=$(lvs --noheadings -o vg_name,lv_name "$rootdev" 2>/dev/null | awk '{print $1"/"$2}')
            if [ -n "$vglv" ]; then
                args="$args rd.lvm.lv=$vglv"
            fi
        fi
    fi
    if [ -n "$CONSOLE" ]; then
        args="$args $CONSOLE"
    fi
    printf '%s\n' "$args" | awk '{
        for (i = 1; i <= NF; i++) {
            if (!seen[$i]++) printf "%s%s", (n++ ? " " : ""), $i
        }
    } END { print "" }'
}

# ---------------------------------------------------------------- D ----------
phase_d() {
    log "[D] GRUB boot parameters"
    local grub=/etc/default/grub
    [ -f "$grub" ] || { echo "ERROR: $grub missing"; exit 1; }
    GRUB_ARGS=$(golden_grub_args)
    python3 - "$GRUB_ARGS" "$GRUB_DEFAULT_ONLY" "$GRUB_DROP_WORDS" <<'PYEOF'
import glob, os, shutil, sys, time
extra = sys.argv[1]
extra_tokens = extra.split()
extra_set = set(extra_tokens)
default_only = sys.argv[2] == '1'
drop = set(sys.argv[3].split())
all_keys = ('GRUB_CMDLINE_LINUX', 'GRUB_CMDLINE_LINUX_DEFAULT')
# Ubuntu cloud images carry a drop-in that reassigns
# GRUB_CMDLINE_LINUX_DEFAULT, so update it alongside /etc/default/grub.
paths = ['/etc/default/grub'] + sorted(glob.glob('/etc/default/grub.d/*.cfg'))

present = set()
for path in paths:
    if not os.path.isfile(path):
        continue
    with open(path) as handle:
        for ln in handle:
            key = next((k for k in all_keys if ln.startswith(k + '=')), None)
            if key is not None:
                present.add(key)

# SUSE grub2-mkconfig appends GRUB_CMDLINE_LINUX and GRUB_CMDLINE_LINUX_DEFAULT
# into one kernel command line, so a token placed in both keys is duplicated.
# Pick one canonical key when both are present and keep the same extra token
# out of the other key; systems with only one key keep using that key.
if default_only:
    keys = all_keys
    canonical = 'GRUB_CMDLINE_LINUX_DEFAULT'
elif 'GRUB_CMDLINE_LINUX_DEFAULT' in present:
    keys = all_keys
    canonical = 'GRUB_CMDLINE_LINUX_DEFAULT'
else:
    keys = all_keys
    canonical = 'GRUB_CMDLINE_LINUX'

def rewrite_tokens(tokens, key):
    tokens = [t for t in tokens if t not in drop]
    if key != canonical:
        return [t for t in tokens if t not in extra_set]
    out, seen_extra = [], set()
    for t in tokens:
        if t in extra_set:
            if t in seen_extra:
                continue
            seen_extra.add(t)
        out.append(t)
    for t in extra_tokens:
        if t not in seen_extra:
            out.append(t)
            seen_extra.add(t)
    return out

changed = False
compliant = True
for path in paths:
    if not os.path.isfile(path):
        continue
    lines = open(path).readlines()
    out, changed_here, found = [], False, False
    for ln in lines:
        key = next((k for k in keys if ln.startswith(k + '=')), None)
        if key is None:
            out.append(ln)
            continue
        found = True
        val = ln[len(key) + 1:].strip()
        quoted = val.startswith('"') and val.endswith('"') and len(val) >= 2
        inner = val[1:-1] if quoted else val
        toks = rewrite_tokens(inner.split(), key)
        new = ' '.join(toks)
        if new == inner:
            out.append(ln)  # unchanged: keep the original line (idempotent)
        else:
            out.append(f'{key}="{new}"\n')
            changed_here = True
    if not found and path == '/etc/default/grub':
        out.append(f'GRUB_CMDLINE_LINUX_DEFAULT="{extra}"\n')
        changed_here = True
    if changed_here:
        shutil.copy(path, f"{path}.golden-{time.strftime('%Y%m%d%H%M%S')}.bak")
        open(path, 'w').writelines(out)
        changed = True
        compliant = False
if changed:
    print('    GRUB cmdline updated (SAN parameters added, quiet/rhgb removed, backup .golden-*.bak)')
elif compliant:
    print('    cmdline already compliant (SAN parameters present, no quiet/rhgb)')
PYEOF
    if [ "$GRUB_REGEN" = update-grub ]; then
        if ! update-grub; then
            echo "ERROR: update-grub failed; refusing to boot with a stale $GRUB_CFG" >&2
            exit 1
        fi
        echo "    update-grub done"
    else
        # Regenerate the on-disk grub.cfg: the SB chain ESP stub points at it via configfile,
        # and the on-disk config is authoritative; the Arch non-SB path is booted by the ESP menuentry.
        mkdir -p "$(dirname "$GRUB_CFG")"
        if ! "$GRUB_MKCONFIG" -o "$GRUB_CFG" >/dev/null; then
            echo "ERROR: $GRUB_MKCONFIG failed; refusing to boot with a stale $GRUB_CFG" >&2
            exit 1
        fi
        echo "    $GRUB_MKCONFIG done"
    fi
    golden_update_bls_if_present
}

# ---------------------------------------------------------------- E ----------
# Locate the whole disk (walk up the PKNAME chain); print nothing when it cannot be resolved.
# Implementation note (observed with util-linux): the default output carries tree symbols (├─vda1) and is not ordered,
# and -d also clears PKNAME on partition rows; use -r (raw) and query the row whose NAME matches the device.
# The original Debian/Ubuntu implementation used single-column `lsblk -no PKNAME`; it is
# equivalent on common chains like vda1->vda or dm->partition, and this implementation is more robust for multi-level chains and tree output, so it is shared.
root_disk() {
    local name=${1#/dev/} p
    [ -n "$name" ] || return 0
    p=$(lsblk -rno NAME,PKNAME 2>/dev/null | awk -v d="$name" '$1 == d { print $2; exit }')
    [ -n "$p" ] || return 0
    name=$p
    for _ in 1 2 3 4 5 6 7 8; do
        p=$(lsblk -rno NAME,PKNAME 2>/dev/null | awk -v d="$name" '$1 == d { print $2; exit }')
        [ -n "$p" ] || break
        name=$p
    done
    echo "/dev/$name"
}

# Locate the ESP: prefer the /boot/efi mount source; when unmounted, look only on the
# disk holding root or /boot for a single EFI System partition, never guessing across disks; return empty if not unique (safe failure).
find_esp() {
    local mnt rootdev bootdev dev disk found count
    mnt=$(findmnt -no SOURCE /boot/efi 2>/dev/null || true)
    if [ -n "$mnt" ] && [ -b "$mnt" ]; then
        echo "$mnt"
        return 0
    fi
    rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
    bootdev=$(findmnt -no SOURCE /boot 2>/dev/null || true)
    for dev in "$rootdev" "$bootdev"; do
        case "$dev" in
        '' | UUID=*) continue ;;
        esac
        disk=$(root_disk "$dev")
        if [ -z "$disk" ] && [ -L "$dev" ]; then
            local realdev
            realdev=$(readlink -f "$dev" 2>/dev/null || true)
            if [ -n "$realdev" ]; then
                disk=$(root_disk "$realdev")
            fi
        fi
        [ -n "$disk" ] || continue
        found=$(lsblk -n -r -o PATH,PARTTYPENAME -- "$disk" 2>/dev/null |
            awk '$2 ~ /^EFI/ {print $1}')
        count=$(printf '%s\n' "$found" | grep -c . || true)
        if [ "$count" -eq 1 ]; then
            echo "$found"
            return 0
        fi
        if [ "$count" -gt 1 ]; then
            return 0
        fi
    done
    return 0
}

# Print 512 / 4096 / none. Always compare hex from od: the original Debian/Ubuntu implementation put the
# binary signature in command substitution, which makes bash warn and drop NULs; ASCII comparison agrees, and od is more robust.
gpt_sector() {
    local disk=$1 h4 h5
    h4=$(dd if="$disk" bs=1 skip=4096 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')
    h5=$(dd if="$disk" bs=1 skip=512 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')
    if [ "$h4" = "4546492050415254" ]; then
        echo 4096
    elif [ "$h5" = "4546492050415254" ]; then
        echo 512
    else
        echo none
    fi
}

esp_is_4k_volid() { # $1 device [$2 volid, default ESP_VOLID]: 4K FAT32 with matching volid -> 0
    # The FAT32 volume id is at BPB offset 0x43; 0x27 is the FAT12/16 location (this library writes 0x43).
    python3 - "$1" "${2:-$ESP_VOLID}" <<'PYEOF'
import struct, sys
with open(sys.argv[1], 'rb') as f:
    b = f.read(512)
try:
    expected = int(sys.argv[2], 16)
except ValueError:
    sys.exit(1)
ok = (len(b) == 512 and (b[11] | (b[12] << 8)) == 4096 and
      b[67:71] == struct.pack('<I', expected))
sys.exit(0 if ok else 1)
PYEOF
}

# Read the FAT32 volume id from the actual ESP and format it as GRUB's fs-uuid
# (XXXX-XXXX), so grub.cfg always searches the filesystem that is present.
esp_volid_uuid() { # $1 device
    python3 - "$1" <<'PYEOF'
import struct, sys
with open(sys.argv[1], 'rb') as f:
    b = f.read(512)
if len(b) < 512:
    sys.exit(1)
v = struct.unpack('<I', b[0x43:0x47])[0]
print(f'{v >> 16:04X}-{v & 0xFFFF:04X}')
PYEOF
}

# BLS entries are generated outside grub2-mkconfig on RHEL/Fedora/SUSE; without
# this, the distro GRUB config boots its kernel without the SAN parameters.
# The entries directory argument is exercised by the regression test.
# shellcheck disable=SC2120
golden_update_bls_if_present() { # $1 entries dir (default /boot/loader/entries)
    local dir=${1:-/boot/loader/entries}
    [ -d "$dir" ] || return 0
    golden_update_bls_cmdline "$dir"
}

golden_update_bls_cmdline() { # $1 entries dir (default /boot/loader/entries)
    local dir=${1:-/boot/loader/entries}
    local drop_words=${GRUB_DROP_WORDS:-}
    [ -d "$dir" ] || return 0
    if command -v grubby >/dev/null 2>&1; then
        if [ -n "$drop_words" ]; then
            grubby --update-kernel=ALL --args="$GRUB_ARGS" \
                --remove-args="$drop_words" >/dev/null 2>&1 && \
                echo "    grubby: BLS kernel options updated" || true
        else
            grubby --update-kernel=ALL --args="$GRUB_ARGS" >/dev/null 2>&1 && \
                echo "    grubby: BLS kernel options updated" || true
        fi
    fi
    python3 - "$GRUB_ARGS" "$dir" "$drop_words" <<'PYEOF'
import glob, os, sys
extra = sys.argv[1].split()
drop = set(sys.argv[3].split())

def merge(value):
    out = []
    seen = set()
    for token in value.split():
        if token in drop or token in seen:
            continue
        seen.add(token)
        out.append(token)
    for token in extra:
        if token not in seen:
            seen.add(token)
            out.append(token)
    return " ".join(out)

for path in glob.glob(os.path.join(sys.argv[2], '*.conf')):
    with open(path) as fh:
        lines = fh.readlines()
    out = []
    for line in lines:
        if line.startswith('options '):
            line = 'options ' + merge(line[len('options '):].rstrip('\n')) + '\n'
        out.append(line)
    with open(path, 'w') as fh:
        fh.writelines(out)
    print(f'    BLS options updated: {path}')

# Keep future kernel package updates on the same command line, on both the
# grubby and the fallback paths.
cmdline = os.environ.get('GOLDEN_KERNEL_CMDLINE', '/etc/kernel/cmdline')
if os.path.isfile(cmdline):
    with open(cmdline) as fh:
        value = fh.read().strip()
    with open(cmdline, 'w') as fh:
        fh.write(merge(value) + '\n')
    print(f'    BLS options updated: {cmdline}')
PYEOF
    echo "    BLS kernel options updated"
}

# Install the signed chain: BOOTX64.EFI (shim) -> grubx64.efi (distro GRUB)
# -> the distro GRUB config on its own filesystem. The ESP config contains no
# kernel command line of its own; the distro config is authoritative.
# Resolve the distro GRUB config to its filesystem UUID and path relative to
# the mount point; prints "UUID REL" or fails with an error.
golden_sb_chain_config() { # $1 config path
    local cfg=$1 src mnt uuid rel
    [ -f "$cfg" ] || {
        echo "ERROR: distro GRUB config not found: $cfg" >&2
        return 1
    }
    src=$(findmnt -no SOURCE --target "$cfg" 2>/dev/null || true)
    mnt=$(findmnt -no TARGET --target "$cfg" 2>/dev/null || true)
    [ -n "$src" ] && [ -n "$mnt" ] || {
        echo "ERROR: cannot resolve the filesystem holding $cfg" >&2
        return 1
    }
    uuid=$(blkid -s UUID -o value "$src" 2>/dev/null || true)
    [ -n "$uuid" ] || {
        echo "ERROR: no filesystem UUID for $src ($cfg)" >&2
        return 1
    }
    rel=${cfg#"$mnt"}
    case "$rel" in
    /*) ;;
    *) rel="/$rel" ;;
    esac
    printf '%s %s\n' "$uuid" "$rel"
}

install_sb_chain() { # $1 ESP mount, $2 shim, $3 GRUB
    local esp=$1 shim=$2 grub=$3 cfg=${GRUB_CFG:-/boot/grub2/grub.cfg}
    local uuid rel resolved
    resolved=$(golden_sb_chain_config "$cfg") || return 1
    uuid=${resolved%% *}
    rel=${resolved#* }
    install -m 0644 "$shim" "$esp/EFI/BOOT/BOOTX64.EFI" || return 1
    install -m 0644 "$grub" "$esp/EFI/BOOT/grubx64.efi" || return 1
    if [ -n "$SB_GRUB_ALIAS" ]; then
        install -m 0644 "$grub" "$esp/EFI/BOOT/$SB_GRUB_ALIAS" || return 1
    fi
    cat >"$esp/EFI/BOOT/grub.cfg" <<EOF || return 1
search --no-floppy --fs-uuid --set=root $uuid
configfile $rel
EOF
    echo "    SB chain: shim + distro GRUB; configfile $rel on UUID=$uuid"
}

# Return 0 when an established TCP connection uses port 4420 on either side
# (the local host as server or as a client connecting to a remote 4420).
golden_4420_active() {
    local rows
    rows=$(ss -tn 2>/dev/null | awk '
        $1 == "State" { next }
        $1 ~ /^ESTAB/ {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /:4420$/) { print; next }
            }
        }') || true
    [ -n "$rows" ]
}

phase_e() {
    log "[E] disk layout (4K native GPT + 4K FAT32 ESP)"
    local rootdev disk esp espsize
    local esp_mounted=0
    local tmp_files=()
    local sb_chain=0 shim="" grub_bin="" grub_boot=""
    local rootuuid="" grub_args

    phase_e_cleanup() {
        local f
        for f in ${tmp_files[@]+"${tmp_files[@]}"}; do
            [ -n "$f" ] && rm -f "$f"
        done
        if [ "$esp_mounted" = 1 ] && findmnt /boot/efi >/dev/null 2>&1; then
            umount /boot/efi 2>/dev/null || true
        fi
    }
    phase_e_fail() {
        echo "ERROR: $*" >&2
        phase_e_cleanup
        exit 1
    }

    # Fallback chain: where lsblk lacks the SOURCE column (or a chroot has no device context), fall back to findmnt;
    # if both fail, skip the root UUID check (stays safe)
    rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
    esp=$(find_esp)
    [ -b "$esp" ] || phase_e_fail "cannot locate the ESP partition"

    # Safety gates run before any ESP rebuild or refresh, including
    # --skip-disk and an interactive decline.
    if golden_4420_active; then
        phase_e_fail "active NVMe/TCP connection on :4420, disconnect it first"
    fi
    espsize=$(lsblk -bno SIZE "$esp" 2>/dev/null || true)
    case "$espsize" in
    '' | *[!0-9]*) phase_e_fail "cannot read the size of the ESP ($esp)" ;;
    esac
    # 4K FAT32 needs >= 65525 clusters (4K clusters -> about 256 MiB); refuse if smaller (do not grow the partition)
    if [ "$espsize" -lt $((256 * 1024 * 1024)) ]; then
        phase_e_fail "ESP is only $((espsize / 1024 / 1024)) MiB; 4K FAT32 needs >= 256 MiB, enlarge it first"
    fi

    # Validate every prerequisite and prepare build artefacts before the ESP
    # is rebuilt or emptied, so a failure leaves the existing ESP intact.
    [ -f "$VMLINUZ_SRC" ] || phase_e_fail "$VMLINUZ_SRC missing"
    [ -f "$INITRD_SRC" ] || phase_e_fail "$INITRD_SRC missing"

    if [ -n "${EMBED_B64_SHIM:-}" ] && [ -n "${EMBED_B64_GRUB:-}" ]; then
        sb_chain=1
        golden_sb_chain_config "${GRUB_CFG:-/boot/grub2/grub.cfg}" >/dev/null || {
            phase_e_cleanup
            exit 1
        }
        shim=$(mktemp /tmp/shim.XXXXXX.efi) || phase_e_fail "cannot create the shim temporary file"
        tmp_files+=("$shim")
        grub_bin=$(mktemp /tmp/grubx64.XXXXXX.efi) || phase_e_fail "cannot create the GRUB temporary file"
        tmp_files+=("$grub_bin")
        printf '%s' "$EMBED_B64_SHIM" | base64 -d >"$shim" || phase_e_fail "cannot decode the embedded shim"
        printf '%s' "$EMBED_B64_GRUB" | base64 -d >"$grub_bin" || phase_e_fail "cannot decode the embedded GRUB"
        [ -s "$shim" ] || phase_e_fail "the embedded shim is empty"
        [ -s "$grub_bin" ] || phase_e_fail "the embedded GRUB image is empty"
    else
        local grub_mods="normal search search_fs_uuid part_gpt part_msdos ext2 fat linux xzio gzio serial terminal echo ls configfile test"
        if [ -n "${GRUB_EFI:-}" ]; then
            [ -f "$GRUB_EFI" ] || phase_e_fail "--grub-efi file missing: $GRUB_EFI"
            grub_boot=$GRUB_EFI
        elif [ -n "${EMBED_B64_BOOTX64:-}" ]; then
            # Default: the script's embedded GRUB 2.14 image (measured boot baseline), zero host dependencies
            grub_boot=$(mktemp /tmp/BOOTX64.XXXXXX.EFI) || phase_e_fail "cannot create the GRUB temporary file"
            tmp_files+=("$grub_boot")
            echo "$EMBED_B64_BOOTX64" | base64 -d > "$grub_boot" || phase_e_fail "cannot decode the embedded GRUB image"
            [ -s "$grub_boot" ] || phase_e_fail "the embedded GRUB image is empty"
            echo "    using the embedded GRUB 2.14 image"
        else
            # Distro grub-mkimage version gate: the image built by Debian 12's 2.06 hangs on the SAN boot path
            # (a distro defect unrelated to 4K logical blocks)
            local gver
            gver=$("$GRUB_MKIMAGE" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1) || gver=""
            # Version comparison uses awk numeric comparison (the Debian side previously used dpkg --compare-versions,
            # with identical results for 2.x forms); images < 2.12 hang on the SAN boot path.
            if [ -z "$gver" ] || ! awk -v v="$gver" 'BEGIN { exit !(v + 0 >= 2.12) }'; then
                {
                    echo "ERROR: golden image $GRUB_MKIMAGE version ${gver:-unknown} < 2.12; its BOOTX64.EFI hangs on the SAN boot path. Options:"
                    echo "       a) build it on the host (grub 2.14+) and inject with --grub-efi;"
                    echo "       b) upgrade grub2/grub-efi to >= 2.12 in the image and rerun."
                } >&2
                phase_e_cleanup
                exit 1
            fi
            grub_boot=$(mktemp /tmp/BOOTX64.XXXXXX.EFI) || phase_e_fail "cannot create the GRUB temporary file"
            tmp_files+=("$grub_boot")
            if ! "$GRUB_MKIMAGE" -O x86_64-efi -o "$grub_boot" -p /EFI/BOOT $grub_mods; then
                echo "WARN: $GRUB_MKIMAGE with echo failed, retrying without it"
                grub_mods=${grub_mods/ echo/}
                "$GRUB_MKIMAGE" -O x86_64-efi -o "$grub_boot" -p /EFI/BOOT $grub_mods || \
                    phase_e_fail "$GRUB_MKIMAGE failed"
            fi
            echo "    BOOTX64.EFI generated ($GRUB_MKIMAGE $gver)"
        fi
        case "$rootdev" in
        UUID=*) rootuuid=${rootdev#UUID=} ;;
        *) rootuuid=$(blkid -s UUID -o value "$rootdev" 2>/dev/null || true) ;;
        esac
        [ -n "$rootuuid" ] || phase_e_fail "cannot read the root filesystem UUID ($rootdev)"
    fi
    grub_args=$(golden_grub_args)

    if [ "$YES" != 1 ]; then
        if [ "$DO_DISK" = 1 ]; then
            read -r -p "    Rewrite the GPT with 4K sectors and rebuild the ESP; its content will be refreshed. Continue? [y/N] " ans || ans=
        else
            read -r -p "    Refresh the ESP content (/boot/efi will be cleared). Continue? [y/N] " ans || ans=
        fi
        case "$ans" in
        y | Y) ;;
        *) phase_e_fail "ESP/disk update declined by operator" ;;
        esac
    fi
    if [ "$DO_DISK" = 1 ]; then
        # Disk = the whole disk holding root. For LVM/dm root PKNAME is empty; RHEL/SUSE installers default
        # to LVM, so fall back to the disk holding the ESP partition (same-disk golden layout, E targets the boot disk).
        disk=$(root_disk "$rootdev")
        if [ "$PHASE_E_LVM_FALLBACK" = 1 ]; then
            [ -n "$disk" ] || disk=$(root_disk "$esp")
            [ -b "$disk" ] || phase_e_fail "cannot locate the boot disk (root=$rootdev esp=$esp)"
        else
            [ -b "$disk" ] || phase_e_fail "cannot locate the disk holding root ($disk)"
        fi
        echo "    root: $rootdev  disk: $disk  ESP: $esp ($((espsize / 1024 / 1024)) MiB)"

        local sec
        sec=$(gpt_sector "$disk")
        case "$sec" in
        4096) echo "    GPT already uses 4K sectors, skipping the conversion" ;;
        512)  convert_gpt_4k "$disk" || phase_e_fail "GPT 512 -> 4K conversion failed on $disk" ;;
        none) phase_e_fail "no GPT found on $disk (neither 512 nor 4K)" ;;
        esac

        # ESP rebuild (4K FAT32, fixed volid; fstab is commented so it is no longer mounted at runtime)
        esp_mounted=1
        if findmnt /boot/efi >/dev/null 2>&1; then
            umount /boot/efi || phase_e_fail "cannot unmount /boot/efi before rebuilding the ESP"
        fi
        if esp_is_4k_volid "$esp" "$ESP_VOLID"; then
            echo "    ESP already 4K FAT32 (volid $ESP_VOLID), skipping mkfs"
        else
            # The Debian/Ubuntu cloud image ESP may be only ~106 MiB and detected as FAT16,
            # so Debian variants pass -F 32 explicitly; RHEL/SUSE use the default probe.
            mkfs.fat $MKFS_FAT_OPTS "$esp" >/dev/null || phase_e_fail "mkfs.fat failed on $esp"
            # The FAT32 volid sits at BPB offset 0x43 (independent of sector size);
            # mkfs.fat 4.2's -i has no effect, so write it directly after formatting. Note: offset 39 (0x27)
            # is a historical wrong location that corrupts the FAT32 sectors field and makes EDK2 refuse the mount (0x7f22208e).
            python3 - "$esp" "$ESP_VOLID" <<'PYEOF' || phase_e_fail "cannot write the ESP volume id $ESP_VOLID"
import struct, sys
with open(sys.argv[1], 'r+b') as f:
    f.seek(0x43)
    f.write(struct.pack('<I', int(sys.argv[2], 16)))
v = sys.argv[2]
print(f'    volid written at BPB 0x43 ({v[:4]}-{v[4:]})')
PYEOF
            esp_is_4k_volid "$esp" "$ESP_VOLID" || \
                phase_e_fail "ESP volume id verification failed (expected $ESP_VOLID)"
            echo "    ESP rebuilt as 4K FAT32 (volid $ESP_VOLID)"
        fi
    else
        # --skip-disk only skips the GPT/ESP rebuild; the ESP content is still refreshed every run:
        # a new initrd not copied to the ESP is the most common reason changes do not take effect.
        echo "    --skip-disk: GPT conversion and ESP rebuild skipped, content refreshed"
    fi

    # Use the volume id actually present on the ESP for GRUB's fs-uuid search.
    ESP_UUID=$(esp_volid_uuid "$esp" 2>/dev/null || true)
    [ -n "$ESP_UUID" ] || phase_e_fail "cannot read the ESP volume UUID from $esp"

    if ! findmnt /boot/efi >/dev/null 2>&1; then
        mkdir -p /boot/efi || phase_e_fail "cannot create /boot/efi"
        mount "$esp" /boot/efi || phase_e_fail "cannot mount the ESP at /boot/efi"
        echo "    mounted ESP at /boot/efi"
    fi
    esp_mounted=1
    find /boot/efi -mindepth 1 -maxdepth 1 -exec rm -rf {} + || phase_e_fail "cannot clear /boot/efi"
    mkdir -p /boot/efi/EFI/BOOT || phase_e_fail "cannot create /boot/efi/EFI/BOOT"

    if [ "$sb_chain" = 1 ]; then
        if ! install_sb_chain /boot/efi "$shim" "$grub_bin"; then
            phase_e_fail "cannot install the Secure Boot chain on the ESP"
        fi
    else
        cp -a "$VMLINUZ_SRC" "/boot/efi/$VMLINUZ_ESP_NAME" || phase_e_fail "cannot copy $VMLINUZ_SRC to the ESP"
        cp -a "$INITRD_SRC" "/boot/efi/$INITRD_ESP_NAME" || phase_e_fail "cannot copy $INITRD_SRC to the ESP"

        if [ -n "$GRUB_EFI" ]; then
            install -m 0644 "$grub_boot" /boot/efi/EFI/BOOT/BOOTX64.EFI || phase_e_fail "cannot install BOOTX64.EFI"
            echo "    BOOTX64.EFI injected from $GRUB_EFI"
        else
            install -m 0644 "$grub_boot" /boot/efi/EFI/BOOT/BOOTX64.EFI || phase_e_fail "cannot install BOOTX64.EFI"
            if [ -z "${EMBED_B64_BOOTX64:-}" ]; then
                echo "    BOOTX64.EFI generated ($GRUB_MKIMAGE ${gver:-})"
            fi
        fi

        cat > /boot/efi/EFI/BOOT/grub.cfg <<EOF || phase_e_fail "cannot write /boot/efi/EFI/BOOT/grub.cfg"
set default=0
set timeout=5
menuentry '${MENU_LABEL} (SAN, ${KVER})' {
    search --no-floppy --fs-uuid --set=root ${ESP_UUID}
    linux /${VMLINUZ_ESP_NAME} root=UUID=${rootuuid} ro ${grub_args}
    initrd /${INITRD_ESP_NAME}
}
EOF
        echo "    grub.cfg written (ESP UUID=$ESP_UUID, root UUID=$rootuuid)"
    fi
    if ! umount /boot/efi; then
        phase_e_fail "cannot unmount /boot/efi"
    fi
    echo "    ESP content ready, unmounted"
    phase_e_cleanup
}
# 512-sector GPT -> 4K-native GPT (device version; same logic as diag/convert-gpt-4k.sh, input is a block device)
convert_gpt_4k() {
    local disk=$1 bak size
    bak=/root/golden-image-gpt-512-$(date +%Y%m%d%H%M%S).bak
    size=$(blockdev --getsize64 "$disk")
    echo "    GPT 512 -> 4K conversion (disk $((size / 1024 / 1024)) MiB), backup at $bak"
    python3 - "$disk" "$size" "$bak" <<'PYEOF'
import struct, sys, zlib
disk, size, bak = sys.argv[1], int(sys.argv[2]), sys.argv[3]
S4K = size // 4096
SECTOR = 4096

def crc(b): return zlib.crc32(b)

with open(disk, 'rb') as f:
    f.seek(512)
    hdr = f.read(512)
    if hdr[0:8] != b'EFI PART':
        sys.exit('ERROR: no GPT header at offset 512 (not a 512-sector GPT?)')
    disk_guid = hdr[56:72]
    elba = struct.unpack('<Q', hdr[72:80])[0]
    num = struct.unpack('<I', hdr[80:84])[0]
    esz = struct.unpack('<I', hdr[84:88])[0]
    f.seek(elba * 512)
    raw = f.read(num * esz)

parts = []
for i in range(num):
    e = raw[i*esz:(i+1)*esz]
    if e[0:16] == b'\x00' * 16: continue
    s, en, a = struct.unpack('<QQQ', e[32:56])
    if s * 512 % 4096 or (en + 1) * 512 % 4096:
        sys.exit('ERROR: partition not 4K-aligned, aborting')
    parts.append((e[0:16], e[16:32], s * 512 // 4096, (en + 1) * 512 // 4096 - 1, a, e[56:112]))

if not parts:
    sys.exit('ERROR: no partitions found')

old_backup_off = (size // 512 - 34) * 512
with open(disk, 'rb') as f:
    head = f.read(17408)                      # MBR + header + table
    f.seek(old_backup_off)
    tail = f.read(34 * 512)                   # on-disk backup GPT
with open(bak, 'wb') as g:
    g.write(head); g.write(tail)

def build_header(cur, bku, elba):
    h = bytearray(SECTOR)
    h[0:8] = b'EFI PART'
    struct.pack_into('<I', h, 8, 0x00010000)
    struct.pack_into('<I', h, 12, 92)
    struct.pack_into('<Q', h, 24, cur)
    struct.pack_into('<Q', h, 32, bku)
    struct.pack_into('<Q', h, 40, 34)
    struct.pack_into('<Q', h, 48, S4K - 35)
    h[56:72] = disk_guid
    struct.pack_into('<Q', h, 72, elba)
    struct.pack_into('<I', h, 80, 128)
    struct.pack_into('<I', h, 84, 128)
    return h

def build_table():
    tab = bytearray(128 * 128)
    for i, (t, g, s4k, e4k, a, name_raw) in enumerate(parts):
        e = tab[i*128:(i+1)*128]
        e[0:16] = t; e[16:32] = g
        struct.pack_into('<Q', e, 32, s4k)
        struct.pack_into('<Q', e, 40, e4k)
        struct.pack_into('<Q', e, 48, a)
        e[56:112] = name_raw
        tab[i*128:(i+1)*128] = e
    return tab

tab = build_table()
hdr1 = build_header(1, S4K - 1, 2)
hdr2 = build_header(S4K - 1, 1, S4K - 34)
hdr1[88:92] = struct.pack('<I', crc(tab))
hdr2[88:92] = struct.pack('<I', crc(tab))
hdr1[16:20] = struct.pack('<I', crc(hdr1[:92]))
hdr2[16:20] = struct.pack('<I', crc(hdr2[:92]))

with open(disk, 'r+b') as f:
    f.seek(512)                                  # clear stale 512 GPT
    f.write(b'\x00' * (17408 - 512))
    mbr = bytearray(SECTOR)                      # protective MBR
    mbr[0x1BE + 4] = 0xEE
    struct.pack_into('<I', mbr, 0x1BE + 8, 1)
    struct.pack_into('<I', mbr, 0x1BE + 12, S4K - 1)
    mbr[0x1FE:0x200] = b'\x55\xaa'
    f.seek(0); f.write(mbr)
    f.seek(SECTOR); f.write(hdr1)                # header @4096
    f.seek(2 * SECTOR); f.write(tab)             # table @8192
    f.seek((S4K - 34) * SECTOR); f.write(tab)    # backup table
    f.seek((S4K - 1) * SECTOR); f.write(hdr2)    # backup header

with open(disk, 'rb') as f:                      # verify
    f.seek(4096)
    h = f.read(512)
    assert h[0:8] == b'EFI PART', 'verify: header signature missing'
    hcrc = bytearray(h[:92]); hcrc[16:20] = b'\x00\x00\x00\x00'
    assert struct.unpack('<I', h[16:20])[0] == crc(hcrc), 'verify: header CRC mismatch'
print('    4K GPT written and verified (pre-conversion GPT backed up)')
PYEOF
}

# ---------------------------------------------------------------- F ----------
phase_f() {
    log "[F] stateless checks"
    local dirs=("$@")
    if grep -rnE 'hostnqn|dhchap|secret|hexchora:host|tls_psk' \
        /etc/hostname /etc/hosts /etc/fstab /etc/default/grub "${dirs[@]}" 2>/dev/null; then
        echo "WARN: possible identity hard-coding in the paths above, review manually"
    else
        echo "    identity: no hostnqn/dhchap/secret/tls_psk hard-coded in system config"
    fi
    # Connection data (target address/port/NQN) may only come from the in-memory NBCT.
    # Collect everything first, then decide: an early head exit gives upstream grep SIGPIPE, which under pipefail
    # misreports a real match as failure.
    local conn_hits
    conn_hits=$(grep -rlnE 'nvme://|traddr|trsvcid|tls_psk|nvmeof-secret' /etc 2>/dev/null \
        | grep -vE '^/etc/(ssl|pki|crypto-policies)/' | head -5) || true
    if [ -n "$conn_hits" ]; then
        echo "$conn_hits"
        echo "WARN: possible connection hard-coding under /etc"
    else
        echo "    connection: no nvme:// / traddr / trsvcid / tls_psk under /etc"
    fi
    for f in /etc/nvme/hostnqn /etc/nvme/hostid /etc/nvme/discovery.conf; do
        [ -e "$f" ] && echo "WARN: $f exists (the host NQN must come from NBCT every boot, not from disk)"
    done
    echo "    hostname placeholder: $(cat /etc/hostname)"
    cat <<EOF

==> Customization complete. Acceptance checklist (one cold SAN boot after distribution):
  1. firmware: sanboot handshake (DH-HMAC-CHAP or TLS 1.3 PSK), then the SAN device registers
  2. kernel: nvmeof-connect connects each NBCT entry (temporary JSON config for DH-HMAC-CHAP / --tls);
     the target dmesg shows "Created nvm controller ... , TLS." (once per stage)
  3. nvme0n1 partitions -> rootfs mounted -> login:
  4. no keep-alive errors, no emergency mode
  Note: this disk now uses 4K sectors; 512-byte environments (VMware/QEMU default
        disks) can no longer read it. Only SAN (nvmet 4K blocks) or 4Kn can boot it.
EOF
}

# ------------------------------------------------------- dracut 95nvmeof -------
# Shared runtime hook. Distribution differences are parameters, not forks:
#   $2 = initrd unit that owns DHCP (nm-initrd.service / systemd-networkd.service)
#   $3 = shell used to run nvmeof-connect (bash on RHEL/SUSE, dash on Fedora)
golden_write_nvmeof_hook() {
    local mod=$1 nm_unit=$2 nvmeof_sh=$3 net_mode=nm
    case "$nm_unit" in
    *networkd*) net_mode=networkd ;;
    esac
    cat > "$mod/nvmeof.sh" <<EOF
#!/bin/bash
# 95nvmeof runtime hook (pre-mount): NBFT/NBCT -> NVMe-oF sessions.
# Networking is owned by ${nm_unit}; this hook waits for the address
# family of the NBCT/NBFT target, configures that family only, starts
# tlshd, applies NBFT static entries and connects the NBCT credentials.
# nvmeof-connect runs under ${nvmeof_sh}; it is POSIX sh (dash/busybox ash/bash)
# and strips NBCT NUL padding explicitly.
# Log messages go to /dev/kmsg so they reach the serial console.
log() { echo "95nvmeof: \$*" > /dev/kmsg 2>/dev/null || echo "95nvmeof: \$*"; }
nvmeof_log() { log "\$*"; }
nvmeof_warn() { log "WARNING: \$*"; }

NVMEOF_CONNECT=/usr/libexec/nvmeof-connect
NVMEOF_CONNECT_SHELL=${nvmeof_sh}
NVMEOF_TLSHD_EXTRA_ARGS=-s
NVMEOF_RUNTIME_MISSING=
if [ -r /usr/libexec/nvmeof-runtime ]; then
    . /usr/libexec/nvmeof-runtime
else
    NVMEOF_RUNTIME_MISSING=1
fi
nvmeof_wait_tick() { systemctl start ${nm_unit} >/dev/null 2>&1 || true; }

BOOT_IFACE=
NET_MODE=${net_mode}
TARGET_FAMILY=ipv4

configure_networkd() {
    local dir=/run/systemd/network
    mkdir -p "\$dir"
    if [ "\$TARGET_FAMILY" = "ipv6" ]; then
        printf '%s\n' \
            '[Match]' \
            'Type=ether' \
            '' \
            '[Network]' \
            'DHCP=ipv6' \
            'KeepConfiguration=yes' \
            'IPv6AcceptRA=yes' > "\$dir/09-nvmeof.network"
    else
        printf '%s\n' \
            '[Match]' \
            'Type=ether' \
            '' \
            '[Network]' \
            'DHCP=ipv4' \
            'KeepConfiguration=yes' \
            '' \
            '[DHCPv4]' \
            'SendRelease=no' > "\$dir/09-nvmeof.network"
    fi
}

configure_nm() {
    local dir=/etc/NetworkManager/system-connections
    local method4=disabled method6=auto
    [ "\$TARGET_FAMILY" = "ipv4" ] && { method4=auto; method6=disabled; }
    mkdir -p "\$dir"
    printf '%s\n' \
        '[connection]' \
        'id=hexchora-nvmeof' \
        'type=ethernet' \
        'autoconnect=true' \
        'autoconnect-priority=100' \
        '[ethernet]' \
        '[ipv4]' \
        "method=\$method4" \
        '[ipv6]' \
        "method=\$method6" > "\$dir/95nvmeof.nmconnection"
    chmod 600 "\$dir/95nvmeof.nmconnection"
}

main() {
    local nvmeof_auto= x out rc l TBL
    [ -e /run/nvmeof-done ] && return 0
    for x in \$(cat /proc/cmdline); do
        [ "\$x" = "nvmeof_auto" ] && nvmeof_auto=1
    done
    [ -n "\$nvmeof_auto" ] || { log "nvmeof_auto not on cmdline, skipping"; : > /run/nvmeof-done; return 0; }
    [ -n "\${NVMEOF_RUNTIME_MISSING:-}" ] && { log "ERROR: nvmeof-runtime missing"; return 1; }
    [ -x /usr/libexec/nvmeof-connect ] || { log "ERROR: nvmeof-connect missing"; return 1; }

    TBL=/sys/firmware/acpi/tables
    if ! ls "\$TBL"/NBFT* >/dev/null 2>&1 && ! ls "\$TBL"/NBCT* >/dev/null 2>&1; then
        log "no NBFT/NBCT table, skipping"
        : > /run/nvmeof-done
        return 0
    fi
    local target_rc=0
    TARGET_FAMILY="\$(nvmeof_run_connect --target-adrfam 2>/dev/null)" || target_rc=\$?
    case "\$target_rc" in
    0) ;;
    1)
        log "no NVMe-oF target in NBFT/NBCT; skipping"
        : > /run/nvmeof-done
        return 0
        ;;
    2)
        log "ERROR: cannot determine a single target address family (mixed IPv4/IPv6 targets unsupported)"
        return 1
        ;;
    *)
        log "ERROR: invalid NBFT/NBCT table"
        return 1
        ;;
    esac
    case "\$TARGET_FAMILY" in
    ipv4|ipv6) ;;
    *)
        log "ERROR: unexpected target address family '\$TARGET_FAMILY'"
        return 1
        ;;
    esac
    log "NBFT/NBCT present, target \$TARGET_FAMILY"
    udevadm settle
    if ! nvmeof_load_nbft_entries; then
        log "ERROR: NBFT parse failed"
        return 1
    fi

    if nvmeof_nbft_needs_dhcp; then
        if [ "\$NET_MODE" = "networkd" ]; then
            configure_networkd
            systemctl restart ${nm_unit} >/dev/null 2>&1 || \\
                log "WARNING: failed to restart ${nm_unit}"
        elif [ "\$TARGET_FAMILY" = "ipv6" ]; then
            configure_nm
            systemctl restart ${nm_unit} >/dev/null 2>&1 || \\
                log "WARNING: failed to restart ${nm_unit}"
        else
            systemctl start ${nm_unit} >/dev/null 2>&1 || true
        fi
    else
        log "static NBFT configuration; skip DHCP setup"
    fi
    if ! nvmeof_apply_static_nbft; then
        log "ERROR: static NBFT configuration failed"
        return 1
    fi
    if ! nvmeof_wait_net "\$TARGET_FAMILY"; then
        log "ERROR: no \$TARGET_FAMILY address after 120s; refusing to connect"
        if [ "\$TARGET_FAMILY" = "ipv6" ]; then
            log "ip: \$(ip -6 -br addr 2>/dev/null | tr '\n' ';')"
        else
            log "ip: \$(ip -4 -br addr 2>/dev/null | tr '\n' ';')"
        fi
        return 1
    fi
    BOOT_IFACE="\$NVMEOF_READY_IFACE"

    modprobe -q nvme_tcp 2>/dev/null || modprobe -q nvme-tcp 2>/dev/null || \\
        log "WARNING: nvme_tcp module not found"
    modprobe -q nvme_auth 2>/dev/null || modprobe -q nvme-auth 2>/dev/null || \\
        log "WARNING: nvme_auth module not found"
    modprobe -q tls 2>/dev/null || log "WARNING: tls module not found"
    modprobe -q nvme_keyring 2>/dev/null || modprobe -q nvme-keyring 2>/dev/null || \\
        log "WARNING: nvme_keyring module not found"

    rc=0
    out=\$(nvmeof_connect_session --connect --verbose 2>&1) || rc=\$?
    [ -n "\$out" ] && printf '%s\n' "\$out" | while IFS= read -r l; do
        [ -n "\$l" ] && log "\$l"
    done
    log "nvmeof-connect --connect rc=\$rc"
    if [ "\$rc" -ne 0 ]; then
        log "ERROR: NVMe-oF connect failed"
        return 1
    fi

    # Root on LVM needs an explicit activation (dracut's settled stage may not run).
    if command -v lvm >/dev/null 2>&1; then
        out=\$(lvm vgchange -ay 2>&1) || true
        [ -n "\$out" ] && printf '%s\n' "\$out" | while IFS= read -r l; do
            [ -n "\$l" ] && log "\$l"
        done
    fi

    udevadm settle
    [ -n "\$BOOT_IFACE" ] && echo "\$BOOT_IFACE" > /run/initramfs/nvmeof.interface
    : > /run/nvmeof-done
    return 0
}

main
EOF
    chmod 0755 "$mod/nvmeof.sh"
}

# dracut module for the NetworkManager variants (AlmaLinux, openSUSE Leap).
golden_write_dracut_module_nm() {
    local mod=$1
    mkdir -p "$mod"
    cat > "$mod/module-setup.sh" <<EOF
#!/bin/bash
# 95nvmeof - NBFT/NBCT consumer (golden image injection, not shipped by the distro).
# Unlike the native 95nvmf it reads DH-HMAC-CHAP credentials and TLS-PSK from
# NBCT and connects them one by one (temporary JSON config for DH-HMAC-CHAP / --tls).
check() { [ -x /usr/libexec/nvmeof-connect ] || return 1; return 0; }
depends() { echo "rootfs-block network network-manager"; }
install() {
    # dd extracts the fixed-width NBCT fields; keyctl/tlshd and jq/ip are
    # required for kernel-side TLS; ${NVMEOF_SHELL} runs nvmeof-connect.
    # Required components are not optional: a missing tool must fail the build.
    inst_multiple nvme jq ip udevadm modprobe grep awk sed cut tr dd head wc od stat rm keyctl tlshd ${NVMEOF_SHELL}
    inst_simple /usr/libexec/nvmeof-connect
    inst_simple /usr/libexec/nvmeof-runtime
    inst_simple /etc/tlshd/config
    inst_multiple -o /etc/tlshd.conf
    # tlshd reverse-resolves the target address through NSS before the TLS
    # handshake; ship files/dns NSS modules and nsswitch.conf in the image.
    inst_libdir_file "libnss_files.so.2" "libnss_dns.so.2"
    inst_simple /etc/nsswitch.conf
    # GnuTLS @SYSTEM priority comes from crypto-policies; without it tlshd exits
    # with gnutls -50 (EINVAL) and kernel TLS fails.
    if [ -e /etc/crypto-policies/back-ends/gnutls.config ]; then
        inst_simple "\$(readlink -f /etc/crypto-policies/back-ends/gnutls.config)" \\
            /etc/crypto-policies/back-ends/gnutls.config
    fi
    instmods nvme_fabrics nvme_tcp nvme_auth tls nvme-keyring
    # kTLS installs the negotiated TLS 1.3 cipher via the crypto API after the
    # handshake; without these modules the session completes in tlshd but
    # nvme reports EIO ("TLS handshake complete, error -5").
    instmods gcm ccm chacha20poly1305 ghash_generic aesni_intel ghash_clmulni_intel
    # Two hook phases: initqueue/settled runs when root-wait stays, pre-mount
    # runs when there is no queue; /run/nvmeof-done makes them idempotent.
    inst_hook initqueue/settled 30 "\$moddir/nvmeof.sh"
    inst_hook pre-mount 30 "\$moddir/nvmeof.sh"
}
EOF
    golden_write_nvmeof_hook "$mod" nm-initrd.service "$NVMEOF_SHELL"
    chmod 0755 "$mod/module-setup.sh"
}

# Wired NIC candidates shared with the Arch mkinitcpio hook
# (golden/archlinux/mkinitcpio-nvmeof/install/nvmeof). Wireless, USB, WWAN and CAN
# adapters are not boot paths; GPU drivers stay out with early KMS disabled.
GOLDEN_WIRED_NICS="virtio_net vmxnet3 hv_netvsc \
    e1000 e1000e igb igc ixgbe ixgbevf i40e iavf ice \
    r8169 tg3 bnx2 bnx2x bnxt_en \
    mlx4_core mlx5_core \
    qede qlcnic netxen_nic cxgb4 sfc nfp liquidio atlantic sky2 skge \
    alx atl1c atl1e be2net \
    ena gve mana hns3 amd_xgbe \
    8139too via_rhine sis900"

# Storage, filesystem and kTLS modules that every boot path needs.
GOLDEN_CORE_MODULES="ipv6 nvme nvme_tcp nvme_auth nvme_keyring tls gcm ccm \
    chacha20poly1305 aesni_intel ghash_clmulni_intel virtio_pci virtio_blk \
    virtio_scsi sd_mod scsi_mod dm_mod ext4 xfs"

# Print the named modules present on the running kernel. Missing names are
# skipped: a golden image must build on distributions without every driver.
golden_available_modules() {
    local _m
    for _m in "$@"; do
        modinfo -n "$_m" >/dev/null 2>&1 && printf '%s\n' "$_m"
    done
    return 0
}

golden_available_wired_nics() {
    golden_available_modules $GOLDEN_WIRED_NICS
    return 0
}

# Check a generated initramfs against its lsinitrd/lsinitramfs listing.
# golden_verify_initramfs <image> <listing-file> <kver> <label>
golden_verify_initramfs() {
    local img=$1 listing=$2 kver=$3 label=$4 pat n size
    [ -f "$img" ] || { echo "ERROR: $label: $img is missing"; exit 1; }
    [ -f "$listing" ] || { echo "ERROR: $label: initramfs listing $listing is missing"; exit 1; }
    for pat in '(^|/)nvmeof-connect$' '(^|/)nvmeof-runtime$' '(^|/)tlshd$' '(^|/)keyctl$' \
        '(^|/)jq$' '(^|/)ip$' '(^|/)nvme$' '/nvme\.ko' '/nvme[-_]tcp\.ko' \
        'net/tls/tls' '/virtio_net\.ko' '/ipv6\.ko' '/gcm\.ko' '/ccm\.ko' \
        '/chacha20poly1305\.ko' '/aesni[-_]intel\.ko' \
        '/ghash[-_]clmulni[-_]intel\.ko' '(^|/)etc/tlshd/config$' \
        '(^|/)etc/nsswitch.conf$' 'libnss_files\.so' 'libnss_dns\.so'; do
        n=$(grep -Ec "$pat" "$listing" || true)
        if [ "$n" -eq 0 ] && grep -qE "$pat" "/lib/modules/$kver/modules.builtin" 2>/dev/null; then
            echo "    $label: $pat built into the kernel"
            continue
        fi
        [ "$n" -gt 0 ] || { echo "ERROR: $label: $pat not found in $img"; exit 1; }
    done
    for pat in '/nvidia[^/]*\.ko' '/amdgpu\.ko' '/iwlwifi\.ko' \
        '/ath10k[^/]*\.ko' '/ath11k[^/]*\.ko' '/rtw89[^/]*\.ko' \
        '/brcmfmac[^/]*\.ko' '/drivers/net/wireless/' '/drivers/net/usb/' \
        '/drivers/net/wan/'; do
        n=$(grep -Ec "$pat" "$listing" || true)
        [ "$n" -eq 0 ] || { echo "ERROR: $label: $img contains $pat ($n entries)"; exit 1; }
    done
    size=$(stat -c %s "$img")
    echo "    $label: initramfs size $((size / 1024 / 1024)) MiB ($size bytes)"
    [ "$size" -le $((120 * 1024 * 1024)) ] || {
        echo "ERROR: $label: $img is $size bytes, above the 120 MiB limit"; exit 1
    }
}

# Build a Debian/Ubuntu (initramfs-tools) initramfs from the shared wired list.
# Writes MODULES=list, refreshes a managed block in /etc/initramfs-tools/modules
# and verifies the result. User content outside the block is preserved and
# repeated runs are idempotent.
golden_initramfs_tools_wired() {
    local confdir=/etc/initramfs-tools/conf.d modfile=/etc/initramfs-tools/modules
    local begin='# BEGIN hexchora nvmeof (managed)' end='# END hexchora nvmeof (managed)'
    local img=/boot/initrd.img-$KVER list mods tmp
    mkdir -p "$confdir"
    printf '%s\n' \
        '# Written by the golden image setup: use the explicit module list only.' \
        'MODULES=list' > "$confdir/90-hexchora-nvmeof"
    mods=$(golden_available_wired_nics)
    mods="$mods
$(golden_available_modules $GOLDEN_CORE_MODULES)"
    if command -v lvm >/dev/null 2>&1; then
        mods="$mods
$(golden_available_modules lvm)"
    fi
    mods=$(printf '%s\n' "$mods" | awk 'NF && !seen[$0]++')
    [ -n "$mods" ] || { echo "ERROR: no initramfs-tools modules available"; exit 1; }
    [ -f "$modfile" ] || : > "$modfile"
    tmp=$(mktemp "${TMPDIR:-/tmp}/golden-modules.XXXXXX")
    awk -v b="$begin" -v e="$end" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip { print }
    ' "$modfile" > "$tmp"
    { cat "$tmp"; echo "$begin"; printf '%s\n' "$mods"; echo "$end"; } > "$modfile"
    rm -f "$tmp"
    update-initramfs -u -k "$KVER"
    list=$(mktemp "${TMPDIR:-/tmp}/golden-initrd.XXXXXX")
    lsinitramfs "$img" > "$list" 2>/dev/null || {
        rm -f "$list"
        echo "ERROR: lsinitramfs failed for $img"
        exit 1
    }
    golden_verify_initramfs "$img" "$list" "$KVER" "initramfs-tools"
    rm -f "$list"
}

# dracut's kernel-network-modules scans all of drivers/net for eth symbols (excluding only
# wireless/isdn/uwb), so --drivers cannot constrain it and USB NIC drivers end up in the initramfs.
# The module is a dependency of network-manager/systemd-networkd and cannot be --omit'd; override its
# installkernel with the same wired whitelist, keeping dependency resolution and the core network modules.
golden_dracut_wired_network_module() {
    local drivers=$1 mod=
    for mod in /usr/lib/dracut/modules.d/*kernel-network-modules; do
        [ -d "$mod" ] && break
        mod=
    done
    [ -n "$mod" ] || { echo "ERROR: dracut kernel-network-modules not found"; return 1; }
    cat > "$mod/module-setup.sh" <<EOF
#!/usr/bin/bash
# Overwritten by golden-image-setup: the packaged module scans all of
# drivers/net, which pulls USB NIC drivers regardless of --drivers.
check() { return 255; }
installkernel() {
    instmods $drivers
    instmods '=drivers/net/mdio' '=drivers/net/phy' '=drivers/net/team'
    instmods ecb arc4 bridge stp llc ipv6 bonding 8021q ipvlan macvlan af_packet
}
EOF
}

# Space-separated dracut driver list: wired NICs plus storage/filesystem/kTLS.
# Passing this to dracut --drivers replaces the full --no-hostonly driver set,
# so dracut still pulls the dependencies of every listed module.
golden_dracut_wired_drivers() {
    local mods
    mods=$(golden_available_wired_nics)
    mods="$mods $(golden_available_modules $GOLDEN_CORE_MODULES)"
    if command -v lvm >/dev/null 2>&1; then
        mods="$mods $(golden_available_modules lvm)"
    fi
    printf '%s\n' "$mods" | awk 'NF && !seen[$0]++ { printf "%s%s", sep, $0; sep=" " } END { print "" }'
}

# Full B stage for the NetworkManager variants (shared package-independent part).
phase_b_dracut_nm() {
    log "[B] initramfs seed module (dracut 95nvmeof: NBCT credentials + kernel TLS)"
    golden_check_nvmeof_component
    install -m 0755 "$COMPONENT_DIR/nvmeof-connect" /usr/libexec/nvmeof-connect
    install -m 0644 "$COMPONENT_DIR/nvmeof-runtime" /usr/libexec/nvmeof-runtime
    golden_install_tlshd_config
    golden_write_dracut_module_nm /usr/lib/dracut/modules.d/95nvmeof
    # --no-hostonly keeps the image portable; --drivers replaces its full
    # driver set with the shared wired NIC and storage/crypto whitelist.
    # --omit nvmf: the distro's native 95nvmf only runs a credential-less connect-all --nbft,
    # which conflicts with this module's credential-bearing NBCT connections; omit it to avoid an unauthenticated handshake first.
    # --omit drm plymouth: the initrd uses only the serial console; drm pulls in GPU drivers such as amdgpu,
    # and plymouth depends on drm, so omit both to keep the module closure consistent.
    local drivers img=$INITRD_SRC list nvmeof_count nm_count tls_count
    drivers=$(golden_dracut_wired_drivers)
    [ -n "$drivers" ] || { echo "ERROR: no wired dracut drivers available"; exit 1; }
    golden_dracut_wired_network_module "$drivers"
    dracut --force --no-hostonly --drivers "$drivers" \
        --add "nvmeof network network-manager" --omit "nvmf drm plymouth" --kver "$KVER"
    list=$(mktemp "${TMPDIR:-/tmp}/golden-initrd.XXXXXX")
    lsinitrd "$img" > "$list" 2>/dev/null || {
        rm -f "$list"
        echo "ERROR: lsinitrd failed for $img"
        exit 1
    }
    nvmeof_count=$(grep -c 'nvmeof' "$list" || true)
    nm_count=$(grep -c 'NetworkManager' "$list" || true)
    tls_count=$(grep -c 'tlshd' "$list" || true)
    [ "$nvmeof_count" -gt 0 ] || { echo "ERROR: $img has no nvmeof component"; exit 1; }
    [ "$nm_count" -gt 0 ] || { echo "ERROR: $img has no NetworkManager (initrd DHCP owner)"; exit 1; }
    [ "$tls_count" -gt 0 ] || { echo "ERROR: $img has no tlshd (required for kernel TLS)"; exit 1; }
    golden_verify_initramfs "$img" "$list" "$KVER" "dracut"
    rm -f "$list"
    echo "    $img contains nvmeof ($nvmeof_count), NetworkManager ($nm_count), tlshd ($tls_count)"
}
