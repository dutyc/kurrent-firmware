# Kurrent Firmware

[![License](https://img.shields.io/badge/License-GPL--2.0-green)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/dutyc/kurrent-firmware)](https://github.com/dutyc/kurrent-firmware)
[![Platform](https://img.shields.io/badge/Platform-x86_64%20UEFI-0f766e)](https://dutyc.github.io/kurrent/en/tasks/build-firmware.html)
[![Upstream](https://img.shields.io/badge/Upstream-iPXE%20e6e51ccb-111111)](patches/README.md)
[![Patches](https://img.shields.io/badge/Patches-12-7c3aed)](patches/README.md)

[English](README.md) | [中文](README.zh-CN.md)

**Kurrent Firmware** is the firmware engine for Kurrent — *make bare metal flow at the boot layer*. Its core is NVMe-oF (NVMe over TCP) SAN boot: the native `nvmetcp` driver with DH-HMAC-CHAP authentication and the in-band boot-credentials table (NBCT) let the kernel-side reconnect reuse the firmware session credentials, with no extra boot software between the firmware and the target.

## Boot chain

The firmware connects to the NVMe/TCP target through iPXE's `nvmetcp` driver with TLS 1.3 PSK, authenticates via DH-HMAC-CHAP and boots the system disk; initramfs reads NBFT/NBCT and reconnects to rootfs with the firmware credentials. See the [boot chain](https://dutyc.github.io/kurrent/en/concepts/boot-chain.html) on the documentation site for the full flow.

## Capabilities

Kurrent Firmware provides NVMe-oF SAN boot, DH-HMAC-CHAP authentication and NBCT credential relay, with native NIC drivers and a master-image matrix covering eight distributions; optional builds include Secure Boot and no-console-shell profiles. See the [documentation site](https://dutyc.github.io/kurrent/en/) for the firmware contract, platform reference and build flow.

## Quick Start

```bash
./build/build.sh                     # Full build: fetch source -> apply patches -> build -> archive
./build/build.sh --no-console-shell  # Also build the no-console-shell variants
```

Requirements: Linux with `git` / `make` / `gcc`. Artifacts are written to `dist/` (7 UEFI form factors + `SHA256SUMS`; the optional flag adds 7 `-noshell` variants). See [Build Signed Firmware](https://dutyc.github.io/kurrent/en/tasks/build-firmware.html) and [Deliver Signed Firmware](https://dutyc.github.io/kurrent/en/tasks/deploy-firmware.html) on the documentation site for the build and deployment flow.

## Documentation

Complete product documentation lives on the Kurrent documentation site:

- [Boot chain](https://dutyc.github.io/kurrent/en/concepts/boot-chain.html)
- [Build Signed Firmware](https://dutyc.github.io/kurrent/en/tasks/build-firmware.html)
- [Deliver Signed Firmware](https://dutyc.github.io/kurrent/en/tasks/deploy-firmware.html)
- [Firmware Contract](https://dutyc.github.io/kurrent/en/reference/firmware-contract.html)
- [Firmware Platform Reference](https://dutyc.github.io/kurrent/en/reference/firmware-platform.html)
- [Distribution Matrix](https://dutyc.github.io/kurrent/en/reference/distributions.html)

Engineering references maintained in this repository:

- [Patch set](patches/README.md) — upstream baseline, patch catalog, upgrade process and licensing
- [Distribution matrix](docs/en/distributions.md) — master-image workarounds, A–F flow and acceptance details
- [Verification](docs/en/verification.md) — repository gates, QEMU self-tests and lab acceptance
- [Master image assets](golden/README.md) — template generation and embedded components

## Platform Repository

**[Kurrent](https://github.com/dutyc/kurrent)** (周流) — the cloud-native platform that carries statelessness to the compute layer itself: compute is not bound to any specific hardware; nodes boot on plug-in, discardable and rebuildable in seconds. Two sides of the same idea: the platform makes compute stateless; this repository makes the boot firmware flow.

## Community & Contribution

Welcome Star / Watch / Issues / Pull Requests. As with the platform repository: **AI may write the syntax; the architecture must be understood by humans**.

## License

Licensed under **[GPL-2.0](LICENSE)**, compatible with upstream iPXE (GPL-2.0-or-later / UBDL dual-licensed). Adaptations derived from third-party drivers are **GPL-2.0 only** and may not be redistributed under UBDL or any later licence — see [patches/README.md](patches/README.md).
