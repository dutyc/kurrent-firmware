# shellcheck shell=bash
# golden-common.sh - shared stages for the RHEL/SUSE golden image setup scripts.
#
# Sourced by golden/{almalinux10,fedora44,opensuse-leap16}/golden-image-setup-*.sh.
# The distributions keep their own A/B stages (package manager, kernel/initrd,
# dracut modules, network stack); this library owns the A-F stages that must
# behave identically: argument parsing, C/D/F, the whole E disk layout, and the
# in-initrd 95nbft runtime hook (including family-aware wait/start_tlshd).
#
# Callers must set before golden_init:
#   SCRIPT_DIR, KVER, MIRROR, GRUB_ARGS, MENU_LABEL,
#   INITRD_SRC_TEMPLATE, INITRD_ESP_NAME_TEMPLATE (@KVER@ is substituted),
#   IDENTITY_DIRS (array)
# Optional overrides:
#   VMLINUZ_SRC_TEMPLATE (default /boot/vmlinuz-@KVER@),
#   VMLINUZ_ESP_NAME_TEMPLATE (default vmlinuz-@KVER@; Arch images use the
#   unversioned /boot/vmlinuz-linux),
#   NBFT_SHELL (default bash), GRUB_CFG (default /boot/grub2/grub.cfg),
#   GRUB_MKCONFIG (default grub2-mkconfig; Arch uses grub-mkconfig),
#   SB_GRUB_ALIAS (second-stage name required by the shim; Leap uses grub.efi)

ESP_VOLID=${ESP_VOLID:-855B91DF}
ESP_UUID=${ESP_UUID:-855B-91DF}
CONSOLE=${CONSOLE:-console=ttyS0,115200}
DO_DISK=${DO_DISK:-1}
YES=${YES:-0}
KEEP_SOURCES=${KEEP_SOURCES:-0}
GRUB_EFI=${GRUB_EFI:-}
VMLINUZ_SRC_TEMPLATE=${VMLINUZ_SRC_TEMPLATE:-/boot/vmlinuz-@KVER@}
VMLINUZ_ESP_NAME_TEMPLATE=${VMLINUZ_ESP_NAME_TEMPLATE:-vmlinuz-@KVER@}
NBFT_SHELL=${NBFT_SHELL:-bash}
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
    local d; d=$(mktemp -d /tmp/nbft-components.XXXXXX)
    echo "$EMBED_B64_CONNECT" | base64 -d > "$d/nbft-connect"
    mkdir -p "$d/initramfs/hooks" "$d/initramfs/scripts/local-top"
    echo "$EMBED_B64_HOOK" | base64 -d > "$d/initramfs/hooks/nbft"
    echo "$EMBED_B64_LOCALTOP" | base64 -d > "$d/initramfs/scripts/local-top/nbft"
    chmod 0755 "$d/nbft-connect" "$d/initramfs/hooks/nbft" "$d/initramfs/scripts/local-top/nbft"
    printf '%s\n' "$d"
}

golden_resolve_components() {
    # 默认组件目录：显式 -d > 仓库相对目录(开发态,组件改动即时生效) > 脚本内嵌(单文件分发)
    [ -n "${COMPONENT_DIR:-}" ] && return 0
    if [ -f "$SCRIPT_DIR/../../initramfs-nbft/nbft-connect" ] \
       && [ -f "$SCRIPT_DIR/../../initramfs-nbft/initramfs/hooks/nbft" ] \
       && [ -f "$SCRIPT_DIR/../../initramfs-nbft/initramfs/scripts/local-top/nbft" ]; then
        COMPONENT_DIR=$(cd "$SCRIPT_DIR/../../initramfs-nbft" && pwd)
    else
        echo "    repository components unavailable, extracting the embedded copies..."
        COMPONENT_DIR=$(release_embedded_components) || exit 1
        # release runs in a command substitution; register the tree here so the
        # EXIT trap in the parent shell removes it.
        GOLDEN_TMP_DIRS+=("$COMPONENT_DIR")
    fi
}

golden_check_nbft_component() {
    [ -f "$COMPONENT_DIR/nbft-connect" ] || {
        echo "ERROR: missing $COMPONENT_DIR/nbft-connect (see -d)"; exit 1
    }
    grep -q -- '--hostid' "$COMPONENT_DIR/nbft-connect" || {
        echo "ERROR: nbft-connect lacks the hostid fix (doc 3.1); update the component"; exit 1
    }
}

golden_install_tlshd_config() {
    # tlshd 在配置文件缺失时会立刻退出，留空文件即可（ktls-utils 语义）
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
        cd "$src"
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
        out.append('#' + ln)              # 防 boot-efi.mount 失败 → emergency mode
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

    # hostname 去标识：真实 hostname 由控制面在引导链中下发，母盘不留克隆身份。
    printf 'localhost\n' > /etc/hostname
    echo "    hostname placeholder: localhost (the control plane sets the production name)"

    # nvme-cli 安装或首次使用会生成实例 host NQN/host ID 与默认 discovery 示例；
    # 母盘不得携带实例身份或连接配置，二者都应在引导时由 NBCT 提供。
    rm -f /etc/nvme/hostnqn /etc/nvme/hostid /etc/nvme/discovery.conf
    echo "    nvme identity files removed (hostnqn/hostid/discovery.conf)"
}

# ---------------------------------------------------------------- D ----------
phase_d() {
    log "[D] GRUB boot parameters"
    local grub=/etc/default/grub rootdev vglv
    [ -f "$grub" ] || { echo "ERROR: $grub missing"; exit 1; }
    # LVM root activation: the generic ESP config appends rd.lvm.lv explicitly.
    # The distro config must carry it too now that the ESP config only delegates
    # to the distro GRUB config.
    if [ "$PHASE_E_LVM_PARAM" = 1 ] && command -v lvs >/dev/null 2>&1; then
        rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
        if [ -n "$rootdev" ] && lvs --noheadings -o vg_name,lv_name "$rootdev" >/dev/null 2>&1; then
            vglv=$(lvs --noheadings -o vg_name,lv_name "$rootdev" 2>/dev/null | awk '{print $1"/"$2}')
            if [ -n "$vglv" ]; then
                GRUB_ARGS="$GRUB_ARGS rd.lvm.lv=$vglv"
            fi
        fi
    fi
    # The distro GRUB config is now authoritative; the generic ESP config used
    # to append CONSOLE separately, so add it to the distro cmdline here.
    if [ -n "$CONSOLE" ]; then
        GRUB_ARGS="$GRUB_ARGS $CONSOLE"
    fi
    python3 - "$GRUB_ARGS" "$GRUB_DEFAULT_ONLY" "$GRUB_DROP_WORDS" <<'PYEOF'
import glob, os, shutil, sys, time
extra = sys.argv[1]
default_only = sys.argv[2] == '1'
drop = set(sys.argv[3].split())
keys = ('GRUB_CMDLINE_LINUX_DEFAULT',) if default_only else (
    'GRUB_CMDLINE_LINUX', 'GRUB_CMDLINE_LINUX_DEFAULT')
# Ubuntu cloud images carry a drop-in that reassigns
# GRUB_CMDLINE_LINUX_DEFAULT, so update it alongside /etc/default/grub.
paths = ['/etc/default/grub'] + sorted(glob.glob('/etc/default/grub.d/*.cfg'))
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
        toks = [t for t in inner.split() if t not in drop]
        for t in extra.split():
            if t not in toks:
                toks.append(t)
        new = ' '.join(toks)
        if new == inner:
            out.append(ln)  # 无变化：保持原文（幂等）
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
        update-grub
        echo "    update-grub done"
    else
        # 盘内 grub.cfg 再生成：SB 链的 ESP stub 用 configfile 指向它，
        # 盘内配置为权威；Arch 非 SB 路径由 ESP menuentry 引导。
        mkdir -p "$(dirname "$GRUB_CFG")"
        "$GRUB_MKCONFIG" -o "$GRUB_CFG" >/dev/null || \
            echo "WARN: $GRUB_MKCONFIG failed; check $GRUB_CFG before boot"
        echo "    $GRUB_MKCONFIG done"
    fi
    golden_update_bls_if_present
}

# ---------------------------------------------------------------- E ----------
# 定位整盘（沿 PKNAME 逐级上溯）；无法回溯时输出空。
# 实现注记（util-linux 实测）：默认输出带树形符号（├─vda1）且行序不保证，
# 带 -d 时连分区行的 PKNAME 也被清空；故用 -r（raw）按“设备名取自身行”查询。
# Debian/Ubuntu 原实现用单列 `lsblk -no PKNAME`；在 vda1→vda、dm→分区等
# 常见链路上与本实现等价，且本实现对多级链路与树形输出更稳健，故统一。
root_disk() {
    local name=${1#/dev/} p i
    [ -n "$name" ] || return 0
    p=$(lsblk -rno NAME,PKNAME 2>/dev/null | awk -v d="$name" '$1 == d { print $2; exit }')
    [ -n "$p" ] || return 0
    name=$p
    for i in 1 2 3 4 5 6 7 8; do
        p=$(lsblk -rno NAME,PKNAME 2>/dev/null | awk -v d="$name" '$1 == d { print $2; exit }')
        [ -n "$p" ] || break
        name=$p
    done
    echo "/dev/$name"
}

# 定位 ESP：优先 /boot/efi 挂载源，否则按分区类型找 EFI System
find_esp() {
    local mnt
    mnt=$(findmnt -no SOURCE /boot/efi 2>/dev/null || true)
    [ -n "$mnt" ] && [ -b "$mnt" ] && { echo "$mnt"; return; }
    lsblk -no PATH,PARTTYPENAME | awk '$2 ~ /^EFI/ {print $1; exit}'
}

# 输出 512 / 4096 / none。统一用 od 转十六进制比对：Debian/Ubuntu 原实现把
# 二进制签名放进命令替换，bash 会告警并丢弃 NUL；ASCII 比对结果一致，od 更稳健。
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

esp_is_4k_volid() { # $1 设备：4K FAT32 且 volid=855B91DF → 0
    # FAT32 的卷标在 BPB 偏移 0x43；0x27 是 FAT12/16 的位置（本库写 0x43）。
    python3 - "$1" <<'PYEOF'
import sys
with open(sys.argv[1], 'rb') as f:
    b = f.read(512)
ok = len(b) == 512 and b[11] | (b[12] << 8) == 4096 and b[67:71] == b'\xdf\x91\x5b\x85'
sys.exit(0 if ok else 1)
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
    [ -d "$dir" ] || return 0
    if command -v grubby >/dev/null 2>&1 &&
        grubby --update-kernel=ALL --args="$GRUB_ARGS" >/dev/null; then
        echo "    grubby: BLS kernel options updated"
        return 0
    fi
    python3 - "$GRUB_ARGS" "$dir" <<'PYEOF'
import glob, os, sys
extra = sys.argv[1].split()

def merge(value):
    tokens = value.split()
    for token in extra:
        if token not in tokens:
            tokens.append(token)
    return " ".join(tokens)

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

# Keep future kernel package updates on the same command line.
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
install_sb_chain() { # $1 ESP mount, $2 shim, $3 GRUB
    local esp=$1 shim=$2 grub=$3 cfg=${GRUB_CFG:-/boot/grub2/grub.cfg}
    local src mnt uuid rel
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
    install -m 0644 "$shim" "$esp/EFI/BOOT/BOOTX64.EFI"
    install -m 0644 "$grub" "$esp/EFI/BOOT/grubx64.efi"
    [ -n "$SB_GRUB_ALIAS" ] && install -m 0644 "$grub" "$esp/EFI/BOOT/$SB_GRUB_ALIAS"
    cat >"$esp/EFI/BOOT/grub.cfg" <<EOF
search --no-floppy --fs-uuid --set=root $uuid
configfile $rel
EOF
    echo "    SB chain: shim + distro GRUB; configfile $rel on UUID=$uuid"
}

phase_e() {
    log "[E] disk layout (4K native GPT + 4K FAT32 ESP)"
    local rootdev disk esp espsize
    # 兼容链：个别环境 lsblk 不支持 SOURCE 列（或 chroot 内无设备上下文）时降级 findmnt，
    # 均失败则跳过 root UUID 校验（保持安全）
    rootdev=$(lsblk -no SOURCE / 2>/dev/null || findmnt -no SOURCE / 2>/dev/null || true)
    esp=$(find_esp)
    [ -b "$esp" ] || { echo "ERROR: cannot locate the ESP partition"; exit 1; }

    [ "$DO_DISK" = 1 ] && [ "$YES" != 1 ] && {
        read -r -p "    Rewrite the GPT with 4K sectors and rebuild the ESP; its content will be refreshed. Continue? [y/N] " ans || ans=
        case "$ans" in y | Y) ;; *) DO_DISK=0 ;; esac
    }
    if [ "$DO_DISK" = 1 ]; then
        if [ "$(ss -tn 2>/dev/null | awk 'NR>1 {print $4}' | grep -c ':4420$' || true)" -gt 0 ]; then
            echo "ERROR: active NVMe/TCP connection on :4420, disconnect it first"; exit 1
        fi
        # 盘 = root 所在整盘。LVM/dm root 的 PKNAME 为空；RHEL/SUSE 安装器默认
        # LVM 布局，故退化为 ESP 分区所在盘（母盘同盘布局，E 的目标就是引导盘）。
        disk=$(root_disk "$rootdev")
        if [ "$PHASE_E_LVM_FALLBACK" = 1 ]; then
            [ -n "$disk" ] || disk=$(root_disk "$esp")
            [ -b "$disk" ] || { echo "ERROR: cannot locate the boot disk (root=$rootdev esp=$esp)"; exit 1; }
        else
            [ -b "$disk" ] || { echo "ERROR: cannot locate the disk holding root ($disk)"; exit 1; }
        fi
        espsize=$(lsblk -bno SIZE "$esp")
        echo "    root: $rootdev  disk: $disk  ESP: $esp ($((espsize / 1024 / 1024)) MiB)"

        # 4K FAT32 需要 >= 65525 簇（4K 簇 → 约 256 MiB），不足则拒绝（不自动扩分区）
        if [ "$espsize" -lt $((256 * 1024 * 1024)) ]; then
            echo "ERROR: ESP is only $((espsize / 1024 / 1024)) MiB; 4K FAT32 needs >= 256 MiB (doc 6.2), enlarge it first"; exit 1
        fi

        local sec
        sec=$(gpt_sector "$disk")
        case "$sec" in
        4096) echo "    GPT already uses 4K sectors, skipping the conversion" ;;
        512)  convert_gpt_4k "$disk" ;;
        none) echo "ERROR: no GPT found on $disk (neither 512 nor 4K)"; exit 1 ;;
        esac

        # ESP 重建（4K FAT32，固定 volid；fstab 已注释故系统内不再挂载）
        umount /boot/efi 2>/dev/null || true
        if esp_is_4k_volid "$esp"; then
            echo "    ESP already 4K FAT32 (volid $ESP_VOLID), skipping mkfs"
        else
            # Debian/Ubuntu 的 cloud img ESP 可能只有 ~106 MiB 且被识别为 FAT16，
            # 故 Debian 变体显式 -F 32；RHEL/SUSE 用默认探测。
            mkfs.fat $MKFS_FAT_OPTS "$esp" >/dev/null
            # FAT32 的 volid 固定在 BPB 偏移 0x43（与 sector size 无关）;
            # mkfs.fat 4.2 的 -i 不生效,因此格式化后直接补写。注意: 偏移 39(0x27)
            # 是历史错误位置,会破坏 FAT32 sectors 字段导致 EDK2 拒挂(0x7f22208e)。
            python3 - "$esp" "$ESP_VOLID" <<'PYEOF'
import struct, sys
with open(sys.argv[1], 'r+b') as f:
    f.seek(0x43)
    f.write(struct.pack('<I', int(sys.argv[2], 16)))
v = sys.argv[2]
print(f'    volid written at BPB 0x43 ({v[:4]}-{v[4:]})')
PYEOF
            echo "    ESP rebuilt as 4K FAT32 (volid $ESP_VOLID)"
        fi
    else
        # --skip-disk 只跳过 GPT/ESP 重建，ESP 内容仍每次刷新：
        # 新 initrd 不落 ESP 是"改动不生效"的最常见来源（AGENTS §9）。
        echo "    --skip-disk: GPT conversion and ESP rebuild skipped, content refreshed"
    fi

    [ -f "$VMLINUZ_SRC" ] || { echo "ERROR: $VMLINUZ_SRC missing"; exit 1; }
    [ -f "$INITRD_SRC" ] || { echo "ERROR: $INITRD_SRC missing"; exit 1; }

    if ! findmnt /boot/efi >/dev/null 2>&1; then
        mkdir -p /boot/efi
        mount "$esp" /boot/efi
        echo "    mounted ESP at /boot/efi"
    fi
    find /boot/efi -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    mkdir -p /boot/efi/EFI/BOOT

    if [ -n "${EMBED_B64_SHIM:-}" ] && [ -n "${EMBED_B64_GRUB:-}" ]; then
        local shim grub
        shim=$(mktemp /tmp/shim.XXXXXX.efi)
        grub=$(mktemp /tmp/grubx64.XXXXXX.efi)
        printf '%s' "$EMBED_B64_SHIM" | base64 -d >"$shim"
        printf '%s' "$EMBED_B64_GRUB" | base64 -d >"$grub"
        if ! install_sb_chain /boot/efi "$shim" "$grub"; then
            rm -f "$shim" "$grub"
            exit 1
        fi
        rm -f "$shim" "$grub"
    else
        cp -a "$VMLINUZ_SRC" "/boot/efi/$VMLINUZ_ESP_NAME"
        cp -a "$INITRD_SRC" "/boot/efi/$INITRD_ESP_NAME"

        local grub_mods="normal search search_fs_uuid part_gpt part_msdos ext2 fat linux xzio gzio serial terminal echo ls configfile test"
        if [ -z "${GRUB_EFI:-}" ] && [ -n "$EMBED_B64_BOOTX64" ]; then
            # 默认: 脚本内嵌的 GRUB 2.14 产物(实测引导基线),零宿主依赖
            GRUB_EFI=$(mktemp /tmp/BOOTX64.XXXXXX.EFI)
            echo "$EMBED_B64_BOOTX64" | base64 -d > "$GRUB_EFI"
            echo "    using the embedded GRUB 2.14 image"
        fi
        if [ -n "${GRUB_EFI:-}" ]; then
            [ -f "$GRUB_EFI" ] || { echo "ERROR: --grub-efi file missing: $GRUB_EFI"; exit 1; }
            install -m 0644 "$GRUB_EFI" /boot/efi/EFI/BOOT/BOOTX64.EFI
            echo "    BOOTX64.EFI injected from $GRUB_EFI"
        else
            # 发行版 grub-mkimage 版本门控：Debian 12 自带 2.06 的产物在 SAN 引导路径
            # 实测卡死（发行版缺陷，与 4K 逻辑块无关；2026-09-04 实测，见文档 6.3）
            local gver
            gver=$("$GRUB_MKIMAGE" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1) || gver=""
            # 版本比较统一用 awk 数值比较（Debian 侧原先用 dpkg --compare-versions，
            # 对 2.x 形式结果一致）；< 2.12 的产物在 SAN 引导路径实测卡死。
            if [ -z "$gver" ] || ! awk -v v="$gver" 'BEGIN { exit !(v + 0 >= 2.12) }'; then
                echo "ERROR: golden image $GRUB_MKIMAGE version ${gver:-unknown} < 2.12; its BOOTX64.EFI hangs on the SAN boot path. Options:" >&2
                echo "       a) build it on the host (grub 2.14+) and inject with --grub-efi;" >&2
                echo "       b) upgrade grub2/grub-efi to >= 2.12 in the image and rerun." >&2
                exit 1
            fi
            if ! "$GRUB_MKIMAGE" -O x86_64-efi -o /boot/efi/EFI/BOOT/BOOTX64.EFI -p /EFI/BOOT $grub_mods; then
                echo "WARN: $GRUB_MKIMAGE with echo failed, retrying without it"
                grub_mods=${grub_mods/ echo/}
                "$GRUB_MKIMAGE" -O x86_64-efi -o /boot/efi/EFI/BOOT/BOOTX64.EFI -p /EFI/BOOT $grub_mods
            fi
            echo "    BOOTX64.EFI generated ($GRUB_MKIMAGE $gver)"
        fi

        local rootuuid rd_lvm="" vglv
        rootuuid=$(blkid -s UUID -o value "$rootdev")
        # LVM root（RHEL/SUSE 安装器默认布局）：需显式激活 VG/LV，否则 dracut 找不到 root
        if [ "$PHASE_E_LVM_PARAM" = 1 ] && lvs --noheadings -o vg_name,lv_name "$rootdev" >/dev/null 2>&1; then
            vglv=$(lvs --noheadings -o vg_name,lv_name "$rootdev" 2>/dev/null | awk '{print $1"/"$2}')
            [ -n "$vglv" ] && rd_lvm="rd.lvm.lv=$vglv"
        fi
        cat > /boot/efi/EFI/BOOT/grub.cfg <<EOF
set default=0
set timeout=5
menuentry '${MENU_LABEL} (SAN, ${KVER})' {
    search --no-floppy --fs-uuid --set=root ${ESP_UUID}
    linux /${VMLINUZ_ESP_NAME} root=UUID=${rootuuid} ro ${CONSOLE} ${GRUB_ARGS}${rd_lvm:+ $rd_lvm}
    initrd /${INITRD_ESP_NAME}
}
EOF
        echo "    grub.cfg written (ESP UUID=$ESP_UUID, root UUID=$rootuuid${rd_lvm:+, $rd_lvm})"
    fi

    umount /boot/efi
    echo "    ESP content ready, unmounted"
}

# 512 扇区 GPT → 4K 原生 GPT（设备版；与 diag/convert-gpt-4k.sh 同源，仅输入为块设备）
convert_gpt_4k() {
    local disk=$1 bak=/root/golden-image-gpt-512-$(date +%Y%m%d%H%M%S).bak size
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
    if grep -rnE 'hostnqn|dhchap|secret|kurrent:host|tls_psk' \
        /etc/hostname /etc/hosts /etc/fstab /etc/default/grub "${dirs[@]}" 2>/dev/null; then
        echo "WARN: possible identity hard-coding in the paths above, review manually"
    else
        echo "    identity: no hostnqn/dhchap/secret/tls_psk hard-coded in system config"
    fi
    # 连接信息（target 地址/端口/NQN）只允许出现在内存中的 NBCT。
    # 先收齐再判断：head 早退会让上游 grep 收到 SIGPIPE，在 pipefail 下
    # 把“有命中”误判成失败。
    local conn_hits
    conn_hits=$(grep -rlnE 'nvme://|traddr|trsvcid|tls_psk|nbft-secret' /etc 2>/dev/null \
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
  2. kernel: nbft-connect connects each NBCT entry (--dhchap-secret / --tls);
     the target dmesg shows "Created nvm controller ... , TLS." (once per stage)
  3. nvme0n1 partitions -> rootfs mounted -> login:
  4. no keep-alive errors, no emergency mode
  Note: this disk now uses 4K sectors; 512-byte environments (VMware/QEMU default
        disks) can no longer read it. Only SAN (nvmet 4K blocks) or 4Kn can boot it.
EOF
}

# ------------------------------------------------------- dracut 95nbft -------
# Shared runtime hook. Distribution differences are parameters, not forks:
#   $2 = unit that owns initrd DHCP (NetworkManager.service / systemd-networkd.service)
#   $3 = shell used to run nbft-connect (bash on RHEL/SUSE, dash on Fedora)
golden_write_nbft_hook() {
    local mod=$1 nm_unit=$2 nbft_sh=$3 net_mode=nm
    case "$nm_unit" in
    *networkd*) net_mode=networkd ;;
    esac
    cat > "$mod/nbft.sh" <<EOF
#!/bin/bash
# 95nbft runtime hook (pre-mount): NBFT/NBCT -> NVMe-oF sessions.
# Networking is owned by ${nm_unit}; this hook waits for the address
# family of the NBCT/NBFT target, configures that family only, starts
# tlshd, applies NBFT static entries and connects the NBCT credentials.
# nbft-connect runs under ${nbft_sh}; it is POSIX sh (dash/busybox ash/bash)
# and strips NBCT NUL padding explicitly.
# Log messages go to /dev/kmsg so they reach the serial console.
log() { echo "95nbft: \$*" > /dev/kmsg 2>/dev/null || echo "95nbft: \$*"; }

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
            'IPv6AcceptRA=yes' > "\$dir/09-nbft.network"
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
            'SendRelease=no' > "\$dir/09-nbft.network"
    fi
}

configure_nm() {
    local dir=/etc/NetworkManager/system-connections
    local method4=disabled method6=auto
    [ "\$TARGET_FAMILY" = "ipv4" ] && { method4=auto; method6=disabled; }
    mkdir -p "\$dir"
    printf '%s\n' \
        '[connection]' \
        'id=kurrent-nbft' \
        'type=ethernet' \
        'autoconnect=true' \
        'autoconnect-priority=100' \
        '[ethernet]' \
        '[ipv4]' \
        "method=\$method4" \
        '[ipv6]' \
        "method=\$method6" > "\$dir/95nbft.nmconnection"
    chmod 600 "\$dir/95nbft.nmconnection"
}

apply_static_nbft() {
    local i=0 iface mac proto family vlan ipaddr prefix netmask gateway
    while [ "\$i" -lt "\${NBFT_ENTRY_COUNT:-0}" ]; do
        eval "iface=\\\$NBFT_IFACE_\${i}"
        eval "mac=\\\$NBFT_MAC_\${i}"
        eval "proto=\\\$NBFT_PROTO_\${i}"
        eval "family=\\\$NBFT_FAMILY_\${i}"
        eval "vlan=\\\$NBFT_VLAN_\${i}"
        eval "ipaddr=\\\$NBFT_IP_\${i}"
        eval "prefix=\\\$NBFT_PREFIX_\${i}"
        eval "netmask=\\\$NBFT_NETMASK_\${i}"
        eval "gateway=\\\$NBFT_GATEWAY_\${i}"
        case "\$family" in
        ipv6|ipv4) ;;
        *)
            case "\$ipaddr" in
            *:*) family=ipv6 ;;
            *) family=ipv4 ;;
            esac
            ;;
        esac
        if [ -n "\$vlan" ]; then
            log "WARNING: VLAN \${iface}.\${vlan} unsupported, skipping"
        elif [ -z "\$iface" ]; then
            log "WARNING: no interface for MAC \${mac}, skipping"
        elif [ "\$proto" = "static" ] && [ -n "\$ipaddr" ]; then
            ip link set dev "\$iface" up
            if [ "\$family" = "ipv6" ]; then
                ip -6 addr replace "\$ipaddr/\${prefix:-128}" dev "\$iface" nodad 2>/dev/null || \\
                    ip -6 addr add "\$ipaddr/\${prefix:-128}" dev "\$iface" nodad 2>/dev/null || \\
                    log "WARNING: cannot configure \$ipaddr on \$iface"
                [ -n "\$gateway" ] && [ "\$gateway" != "::" ] && \\
                    [ "\$gateway" != "0.0.0.0" ] && \\
                    ip -6 route replace default via "\$gateway" dev "\$iface" 2>/dev/null || true
            else
                ip addr replace "\$ipaddr/\$prefix" dev "\$iface" 2>/dev/null || \\
                    ip addr add "\$ipaddr" netmask "\$netmask" dev "\$iface" 2>/dev/null || \\
                    log "WARNING: cannot configure \$ipaddr on \$iface"
                [ -n "\$gateway" ] && [ "\$gateway" != "0.0.0.0" ] && \\
                    ip route replace default via "\$gateway" 2>/dev/null || true
            fi
        fi
        i=\$((i + 1))
    done
}

# Only a purely static NBFT configuration skips DHCP; NBCT-only boots have
# no NBFT entries and still obtain an address.
nbft_needs_dhcp() {
    local i=0 proto found=0
    [ "\${NBFT_ENTRY_COUNT:-0}" -gt 0 ] || return 0
    while [ "\$i" -lt "\$NBFT_ENTRY_COUNT" ]; do
        eval "proto=\\\$NBFT_PROTO_\${i}"
        case "\$proto" in
        dhcp|dhcp6) found=1 ;;
        esac
        i=\$((i + 1))
    done
    [ "\$found" = 1 ]
}

wait_net() {
    local t=0 d dev
    while [ "\$t" -lt 120 ]; do
        for d in /sys/class/net/*; do
            dev=\${d##*/}
            [ "\$dev" = "lo" ] && continue
            if [ "\$TARGET_FAMILY" = "ipv6" ]; then
                if ip -6 addr show dev "\$dev" 2>/dev/null | \
                   grep 'inet6 .*scope global' | grep -vq tentative; then
                    BOOT_IFACE=\$dev
                    return 0
                fi
            else
                if ip -4 addr show dev "\$dev" 2>/dev/null | grep -q 'inet '; then
                    BOOT_IFACE=\$dev
                    return 0
                fi
            fi
        done
        # One late start of the DHCP owner (covers an abnormal dracut net stage).
        if [ "\$t" -eq 20 ]; then
            systemctl start ${nm_unit} >/dev/null 2>&1 || true
        fi
        sleep 1
        t=\$((t + 1))
    done
    return 1
}

start_tlshd() {
    local conf=/etc/tlshd.conf
    [ -f "\$conf" ] || conf=/etc/tlshd/config
    [ -x /usr/sbin/tlshd ] || { log "WARNING: tlshd missing, TLS will fail"; return 0; }
    if [ -s /run/tlshd.pid ] && kill -0 "\$(cat /run/tlshd.pid)" 2>/dev/null; then
        return 0
    fi
    /usr/sbin/tlshd -s -c "\$conf" >/dev/kmsg 2>&1 &
    echo \$! > /run/tlshd.pid
    sleep 1
    kill -0 "\$(cat /run/tlshd.pid)" 2>/dev/null || \\
        log "WARNING: tlshd exited (missing /etc/tlshd/config?), TLS will fail"
}

main() {
    local nbft_auto= x out rc TBL
    [ -e /run/nbft-done ] && return 0
    for x in \$(cat /proc/cmdline); do
        [ "\$x" = "nbft_auto" ] && nbft_auto=1
    done
    [ -n "\$nbft_auto" ] || { log "nbft_auto not on cmdline, skipping"; : > /run/nbft-done; return 0; }
    [ -x /usr/libexec/nbft-connect ] || { log "ERROR: nbft-connect missing"; return 0; }

    TBL=/sys/firmware/acpi/tables
    if [ ! -e "\$TBL/NBFT" ] && ! ls "\$TBL"/NBCT* >/dev/null 2>&1; then
        log "no NBFT/NBCT table, skipping"
        : > /run/nbft-done
        return 0
    fi
    if ! TARGET_FAMILY="\$(${nbft_sh} /usr/libexec/nbft-connect --target-adrfam 2>/dev/null)"; then
        log "ERROR: cannot determine a single target address family (mixed IPv4/IPv6 targets unsupported)"
        return 1
    fi
    case "\$TARGET_FAMILY" in
    ipv4|ipv6) ;;
    *)
        log "ERROR: unexpected target address family '\$TARGET_FAMILY'"
        return 1
        ;;
    esac
    log "NBFT/NBCT present, target \$TARGET_FAMILY"
    udevadm settle
    eval "\$(${nbft_sh} /usr/libexec/nbft-connect)" || log "WARNING: NBFT parse failed"

    if nbft_needs_dhcp; then
        if [ "\$NET_MODE" = "networkd" ]; then
            configure_networkd
            systemctl restart systemd-networkd.service >/dev/null 2>&1 || true
        elif [ "\$TARGET_FAMILY" = "ipv6" ]; then
            configure_nm
            systemctl restart NetworkManager.service >/dev/null 2>&1 || true
        else
            systemctl start ${nm_unit} >/dev/null 2>&1 || true
        fi
    else
        log "static NBFT configuration; skip DHCP setup"
    fi
    apply_static_nbft
    wait_net || log "WARNING: no \$TARGET_FAMILY address after 120s, connecting anyway"

    modprobe -q nvme_tcp 2>/dev/null || modprobe -q nvme-tcp 2>/dev/null || \\
        log "WARNING: nvme_tcp module not found"
    modprobe -q tls 2>/dev/null || true
    modprobe -q nvme-keyring 2>/dev/null || modprobe -q nvme_keyring 2>/dev/null || true
    start_tlshd

    out=\$(${nbft_sh} /usr/libexec/nbft-connect --connect --verbose 2>&1)
    rc=\$?
    [ -n "\$out" ] && printf '%s\n' "\$out" | while IFS= read -r l; do
        [ -n "\$l" ] && log "\$l"
    done
    log "nbft-connect --connect rc=\$rc"

    # Root on LVM needs an explicit activation (dracut's settled stage may not run).
    if command -v lvm >/dev/null 2>&1; then
        out=\$(lvm vgchange -ay 2>&1) || true
        [ -n "\$out" ] && printf '%s\n' "\$out" | while IFS= read -r l; do
            [ -n "\$l" ] && log "\$l"
        done
    fi

    udevadm settle
    [ -n "\$BOOT_IFACE" ] && echo "\$BOOT_IFACE" > /run/initramfs/nvmeof.interface
    : > /run/nbft-done
    return 0
}

main
EOF
    chmod 0755 "$mod/nbft.sh"
}

# dracut module for the NetworkManager variants (AlmaLinux, openSUSE Leap).
golden_write_dracut_module_nm() {
    local mod=$1
    mkdir -p "$mod"
    cat > "$mod/module-setup.sh" <<EOF
#!/bin/bash
# 95nbft - NBFT/NBCT consumer (golden image injection, not shipped by the distro).
# Unlike the native 95nvmf it reads DH-HMAC-CHAP credentials and TLS-PSK from
# NBCT and connects them one by one (--dhchap-secret / --tls).
check() { [ -x /usr/libexec/nbft-connect ] || return 1; return 0; }
depends() { echo "rootfs-block network network-manager"; }
install() {
    # dd extracts the fixed-width NBCT fields; keyctl/tlshd are required for
    # kernel-side TLS; ${NBFT_SHELL} runs nbft-connect (see hook header).
    inst_multiple -o nvme jq ip udevadm modprobe grep awk sed cut tr dd head wc od stat keyctl tlshd ${NBFT_SHELL}
    inst_simple /usr/libexec/nbft-connect
    inst_multiple -o /etc/tlshd.conf /etc/tlshd/config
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
    # runs when there is no queue; /run/nbft-done makes them idempotent.
    inst_hook initqueue/settled 30 "\$moddir/nbft.sh"
    inst_hook pre-mount 30 "\$moddir/nbft.sh"
}
EOF
    golden_write_nbft_hook "$mod" NetworkManager.service "$NBFT_SHELL"
    chmod 0755 "$mod/module-setup.sh"
}

# Wired NIC candidates shared with the Arch mkinitcpio hook
# (golden/archlinux/mkinitcpio-nbft/install/nbft). Wireless, USB, WWAN and CAN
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
    for pat in '(^|/)nbft-connect$' '(^|/)tlshd$' '(^|/)keyctl$' \
        '(^|/)nvme$' '/nvme\.ko' '/nvme[-_]tcp\.ko' 'net/tls/tls' \
        '/virtio_net\.ko' '/ipv6\.ko' '/gcm\.ko' '/ccm\.ko' \
        '/chacha20poly1305\.ko' '/aesni[-_]intel\.ko' \
        '/ghash[-_]clmulni[-_]intel\.ko'; do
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
    local begin='# BEGIN kurrent nbft (managed)' end='# END kurrent nbft (managed)'
    local img=/boot/initrd.img-$KVER list mods tmp
    mkdir -p "$confdir"
    printf '%s\n' \
        '# Written by the golden image setup: use the explicit module list only.' \
        'MODULES=list' > "$confdir/90-kurrent-nbft"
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

# dracut 的 kernel-network-modules 按 eth 符号扫描整个 drivers/net（只排除
# wireless/isdn/uwb），--drivers 无法约束它，USB 网卡驱动因此进入 initramfs。
# 该模块是 network-manager/systemd-networkd 的依赖，不能 --omit；用同一份有线
# 白名单覆盖其 installkernel，保留依赖解析与内核网络基础模块。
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
    log "[B] initramfs seed module (dracut 95nbft: NBCT credentials + kernel TLS)"
    golden_check_nbft_component
    install -m 0755 "$COMPONENT_DIR/nbft-connect" /usr/libexec/nbft-connect
    golden_install_tlshd_config
    golden_write_dracut_module_nm /usr/lib/dracut/modules.d/95nbft
    # --no-hostonly keeps the image portable; --drivers replaces its full
    # driver set with the shared wired NIC and storage/crypto whitelist.
    # --omit nvmf：发行版原生 95nvmf 只做无凭据的 connect-all --nbft，
    # 与本模块的 NBCT 带凭据连接互斥，必须排除以免先发明文/无认证握手。
    # --omit drm plymouth：initrd 只用串口控制台，drm 会拉入 amdgpu 等 GPU
    # 驱动，plymouth 依赖 drm，必须一并排除以保持模块闭包一致。
    local drivers img=$INITRD_SRC list nbft_count nm_count tls_count
    drivers=$(golden_dracut_wired_drivers)
    [ -n "$drivers" ] || { echo "ERROR: no wired dracut drivers available"; exit 1; }
    golden_dracut_wired_network_module "$drivers"
    dracut --force --no-hostonly --drivers "$drivers" \
        --add "nbft network network-manager" --omit "nvmf drm plymouth" --kver "$KVER"
    list=$(mktemp "${TMPDIR:-/tmp}/golden-initrd.XXXXXX")
    lsinitrd "$img" > "$list" 2>/dev/null || {
        rm -f "$list"
        echo "ERROR: lsinitrd failed for $img"
        exit 1
    }
    nbft_count=$(grep -c 'nbft' "$list" || true)
    nm_count=$(grep -c 'NetworkManager' "$list" || true)
    tls_count=$(grep -c 'tlshd' "$list" || true)
    [ "$nbft_count" -gt 0 ] || { echo "ERROR: $img has no nbft component"; exit 1; }
    [ "$nm_count" -gt 0 ] || { echo "ERROR: $img has no NetworkManager (initrd DHCP owner)"; exit 1; }
    [ "$tls_count" -gt 0 ] || { echo "ERROR: $img has no tlshd (required for kernel TLS)"; exit 1; }
    golden_verify_initramfs "$img" "$list" "$KVER" "dracut"
    rm -f "$list"
    echo "    $img contains nbft ($nbft_count), NetworkManager ($nm_count), tlshd ($tls_count)"
}
