# test

Tests, QEMU ranges, capture analysis and fixtures. Golden image provisioning
lives in `golden/`; the layout gate keeps the two trees apart.

| Entry | Content |
|---|---|
| `ci-gates.sh` | repository gates (`layout`, `syntax`, `shellcheck`, `embed`, `regress`, `boot`, `pcap`, `replay`, `build`) |
| `archlinux/` | Arch-specific installer tests for the DHCP interface choice and IPv6/IPv4 lease probing |
| `manual/` | hand-driven QEMU validation suites; see [manual/README.md](manual/README.md) |
| `shared/` | QEMU scaffolding, isolated PXE/NVMe-oF ranges, capture analysis, Secure Boot/initramfs regressions and shared fixtures; see [shared/README.md](shared/README.md) |
| `test-nvmeof-connect.sh` | `nvmeof-connect --connect` unit tests for the NBCT/NBFT paths, credential and IPv6 validation, and kernel-segment TLS handoff |

```bash
bash test/ci-gates.sh layout
bash test/test-nvmeof-connect.sh
```

CI runs every gate from `.github/workflows/ci.yml` and also builds and runs
the firmware image self-tests under QEMU/OVMF through
`test/shared/run-fw-selftests.sh`. The manual suites are not part of CI; they
need `/dev/kvm`, root for the isolated bridge or nvmet target, and a firmware
built with the suite's `*.ipxe` script.
