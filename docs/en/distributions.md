# Distribution Matrix

[English](distributions.md) | [中文](../zh/distributions.md)

Each distribution has a `golden/<distro>/golden-image-setup-<distro>.sh` template
running the shared A–F customization flow; `golden/shared/` holds the generator and
helpers. The generator fills templates with the `initramfs-nvmeof` components, the
GRUB 2.14 image and each distribution's official Secure Boot components, writing
`dist/golden/`; CI uploads it as the `golden-image-setup` artifact. The generated
single-file script can be copied into a master image and run directly; the GRUB
image is verified against `golden/shared/grub-efi.lock`. Regenerate and verify after
component changes:

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
python3 test/shared/verify-embed.py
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

All eight distributions have completed full cold-boot acceptance against the real
control plane (seven with Secure Boot + TPM, Arch Linux without Secure Boot).
Acceptance uses each distribution's native unattended install; installer inputs and
local VM helpers are not shipped with the repository. A–F starts from an installed
system.

Three distributions need source-built NVMe userspace tooling (workaround): Debian
12 builds `ktls-utils`, `libnvme` and `nvme-cli` (about 1.24 MiB of source, 6.22 MiB
installed, 50.2 MiB of build dependencies, outside apt); Ubuntu 24.04 ships
`ktls-utils` 0.9 lacking the `gnutls_psk_*` symbols, so it builds 1.5.0 from source;
Arch builds `ktls-utils` 1.5.0 from pinned tags, uses mkinitcpio hooks
(`install/nvmeof`, `hooks/nvmeof`) and drops `autodetect`. Fedora, AlmaLinux and
openSUSE Leap use dracut; the shared customization replaces
`kernel-network-modules` with a wired-NIC allowlist and adds `--omit drm plymouth`,
and must be rechecked if dracut reorders module directories.

## Acceptance criteria

The target records two controller entries (firmware and kernel segments): DH-HMAC-CHAP
paths show `..., DH-HMAC-CHAP` and TLS paths show `..., TLS.`; every client connection
to the data port starts with `0x16`, and port 4420 carries no packets (checked by
`test/shared/pcap-flows.py`). The serial console shows a login prompt.

## Secure Boot chain

Except for Arch Linux, the supported distributions cold-boot through the control
plane to a login prompt under Secure Boot + TPM. Stage E installs each distribution's
official signed chain (`golden/shared/sb-components.lock` pins packages and EFI
digests): `EFI/BOOT/BOOTX64.EFI` (shim), `grubx64.efi` and a two-line `grub.cfg`
(searches by boot partition UUID, then loads the native configuration; openSUSE Leap
also gets `grub.efi`). Stage D writes SAN and serial parameters and syncs BLS entries;
initramfs configures only IPv4 or IPv6 for the NBCT/NBFT target family. Debian 12 pins
the paired shim 15.8 and GRUB 2.06; Arch embeds only the generic GRUB image.

Acceptance uses OVMF Secure Boot variables and swtpm to cold-boot to a login prompt;
a disk without the chain is rejected by the firmware (`0x7f22208f`). Beyond the
fixed-controller build matrix, the firmware has passed IPv6 boot for 7 distributions;
see [Verification](verification.md).

## A–F customization flow

| Stage | Content |
|---|---|
| A | System and kernel (backports kernel when needed; `ktls-utils` / `keyutils`) |
| B | `initramfs-nvmeof` seed module (NBFT/NBCT consumer, hostid fix) |
| C | System configuration (fstab root UUID, DHCP, hostname placeholder) |
| D | GRUB boot parameters (`net.ifnames=0 ip=dhcp nvmeof_auto` + initrd module blacklist) |
| E | Disk format (4K native GPT + 4K FAT32 ESP + GRUB; interactive confirmation) |
| F | Statelessness check (no hard-coded identity on disk) |

Stage E switches the disk to 4K semantics; it is then readable only as a SAN 4K
export or 4Kn device. `--skip-disk --yes` skips only GPT/ESP rebuild while still
refreshing ESP content.

## Adding a distribution

1. Derive the script from the closest variant and check installer kernel/initrd names, unattended boot parameters and package source format; the target disk uses 4K logical blocks.
2. Install with your own process and power off.
3. Boot the installed disk and run A–F.
4. Run the isolated host-side acceptance (see [verification.md](verification.md)); leave the production bridge and ports untouched.
5. Regenerate and verify after component changes, and run `test/test-nvmeof-connect.sh`.
