# Distribution Matrix

[English](distributions.md) | [中文](../zh/distributions.md)

Each distribution has one `golden/<distro>/golden-image-setup-<distro>.sh`
template that runs the shared A–F customization flow; the host-side helpers and
the generator live under `golden/shared/`. Build-time generation fills the
templates with the `initramfs-nvmeof` components, the GRUB 2.14 image and each
distribution's official Secure Boot components, writing single-file scripts
under `dist/golden/`; the CI `golden` job uploads that directory with
`SHA256SUMS` as the `golden-image-setup` build artifact. A generated script can
be copied into a golden image and run there. The GRUB image is fetched from the
`grub-efi-2.14` Release and checked against `golden/shared/grub-efi.lock`.
After a component change, regenerate:

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
```

## Supported distributions

| Distribution | Version | Kernel | Acceptance |
|---|---|---|---|
| Debian 12 | bookworm | 6.12 (backports) | TLS cold boot; source-built NVMe userspace (workaround) |
| Debian 13 | 13.6.0 | 6.12 (shipped) | TLS cold boot |
| Ubuntu 24.04 | 24.04 LTS | 6.8 (GA) | TLS cold boot; source-built ktls-utils (workaround) |
| Ubuntu 26.04 | 26.04 LTS | 7.0 (shipped) | TLS cold boot |
| Fedora 44 | 44 | 6.19 (shipped) | TLS cold boot; dracut network-module override (workaround) |
| AlmaLinux 10.2 | 10.2 | 6.12 (`CONFIG_NVME_TCP_TLS=y`) | TLS cold boot; dracut network-module override (workaround) |
| openSUSE Leap 16.0 | 16.0 | 6.12 (`CONFIG_NVME_TCP_TLS=y`) | TLS cold boot; dracut network-module override (workaround) |
| Arch Linux | rolling (2026.11.01 ISO) | 7.3.6-arch1-1 | TLS cold boot; source-built ktls-utils (workaround) |

Acceptance runs use each distribution's native unattended installation;
installer inputs and local VM helpers are not shipped with the repository.
Installation follows the operator's own process, and A–F starts from an
installed system.

Three distributions need source-built NVMe userspace tooling because their
release ships no TLS-capable package:

- Debian 12 (bookworm) builds `ktls-utils`, `libnvme` and `nvme-cli`; the costs
  are recorded in the
  [verification record](../zh/archive/debian12-tls-coldboot-verification.md)
  (about 1.24 MiB of source, 6.22 MiB of installed binaries, and 50.2 MiB of
  build dependencies left on the image; the components sit outside apt and are
  not upgraded or patched).
- Ubuntu 24.04 ships ktls-utils 0.9 whose `tlshd` lacks the `gnutls_psk_*`
  symbols, so the kernel TLS handshake fails with `-5`; the script purges it
  and builds pinned ktls-utils 1.5.0.
- Arch Linux is rolling; the matrix pins the 2026.11.01 ISO and kernel
  7.3.6-arch1-1 as the tested baseline, and the script builds ktls-utils 1.5.0
  from a pinned tag and commit. Its initramfs uses mkinitcpio hooks
  (`install/nvmeof`, `hooks/nvmeof`) with `autodetect` removed and obtains its
  lease through `dhcpcd`.

Fedora, AlmaLinux and openSUSE Leap use dracut, whose `kernel-network-modules`
pulls in the whole `drivers/net` tree (and, under `--no-hostonly`, GPU modules
through `kernel-modules`). dracut has no supported way to constrain that set,
so the shared setup replaces `kernel-network-modules`' `module-setup.sh` with a
fixed wired-NIC allowlist and omits `drm plymouth` (plymouth depends on drm).
The initramfs carries only the wired NIC drivers in the allowlist; wireless,
USB-network and GPU/DRM modules are excluded, and the override must be
re-checked when dracut reorganizes its module layout.

## Acceptance criteria

The target logs **two** controller records — one for the firmware segment, one
for the kernel segment. The DH-HMAC-CHAP path records `..., DH-HMAC-CHAP`; the
TLS path records `..., TLS.` and adds a capture criterion: every client
connection to the data port starts with `0x16` and the packet count to
plaintext port 4420 is 0 (decided by `test/shared/pcap-flows.py`). The serial
console shows a login prompt.

## Secure Boot chain

Except for Arch Linux, the distributions in the support table cold boot to a
login prompt through the control plane under Secure Boot and TPM. The generated
script installs each distribution's official chain in stage E:

- `golden/shared/build-sb-components.sh` reads
  `golden/shared/sb-components.lock` and fetches each distribution's official
  package, pinning the package URL, package SHA-256, member path and EFI
  SHA-256. After unpacking, it verifies that the shim is signed by the
  Microsoft UEFI CA 2011 and that GRUB chains to the signer certificate through
  the vendor CA embedded in the shim. The output is written to
  `dist/sb/<distro>/` and filled into `EMBED_B64_SHIM` and `EMBED_B64_GRUB` at
  build time.
- The ESP holds `EFI/BOOT/BOOTX64.EFI` (shim), `EFI/BOOT/grubx64.efi` (the
  distribution-signed GRUB) and a two-line `EFI/BOOT/grub.cfg` that searches by
  boot-partition UUID and then loads the distribution's own configuration with
  `configfile`. AlmaLinux and Fedora use `/boot/grub2/grub.cfg`; Debian and
  Ubuntu use `/boot/grub/grub.cfg`. The openSUSE Leap shim requests `grub.efi`,
  so the script installs a copy under that name as well. The Secure Boot branch
  does not copy a kernel or initrd to the ESP; the distribution's `grub.cfg`
  and BLS entries remain authoritative.
- Stage D writes the SAN and console arguments (`net.ifnames=0 ip=dhcp
  rd.neednet=1 nvmeof_auto systemd.mask=NetworkManager.service
  console=ttyS0,115200`, plus `rd.lvm.lv=<vg>/<lv>` for an LVM root) into the
  distribution GRUB configuration. Distributions using BLS mirror them into
  `/boot/loader/entries/*.conf` through `grubby --update-kernel=ALL`. The
  initramfs configures only the IPv4 or IPv6 family of the NBCT/NBFT target, so
  a single-stack boot does not wait for the other family.
- Debian 12 requires a matching shim and GRUB pair; the lock pins shim 15.8
  with GRUB 2.06. Its initramfs must contain `tlshd` and an nvme-cli that
  supports `--tls`.
- Arch Linux has no official component set yet; its generated script embeds
  only the generic GRUB image.

Acceptance uses OVMF Secure Boot variables with swtpm and cold boots to a login
prompt through the deployed control plane. A disk without the chain fails in
the same flow with a firmware rejection (`0x7f22208f`).

## A–F customization flow

| Stage | Content |
|---|---|
| A | System and kernel (backports kernel where required; `ktls-utils` / `keyutils`) |
| B | `initramfs-nvmeof` seed module (NBFT/NBCT consumption, hostid fix) |
| C | System configuration (fstab root UUID, DHCP, hostname placeholder) |
| D | GRUB boot parameters (`net.ifnames=0 ip=dhcp nvmeof_auto` + initrd module masks) |
| E | Disk format (4K-native GPT + 4K FAT32 ESP + GRUB; interactive confirm) |
| F | Statelessness check (no hardcoded identity) |

Stage E converts the disk to 4K semantics; afterwards the disk is readable only
as a SAN 4K export or on a 4Kn device. `--skip-disk --yes` skips only the
GPT/ESP rebuild and still refreshes the ESP content.

## Adding a distribution

1. Derive the script from the closest existing variant and check every parameter
   (installer kernel/initrd names, boot arguments when using an unattended
   installer, package-manager source format). Use a 4K logical-block disk for the target.
2. Install with your own process and power off.
3. Start the installed disk with your own VM or virtualization tooling and run A–F.
4. Run the isolated host-side acceptance (see [verification.md](verification.md));
   the production bridge and port stay untouched.
5. Regenerate and verify after component changes, and run
   `test/test-nvmeof-connect.sh`.

Per-distribution troubleshooting notes are kept in the archive.
