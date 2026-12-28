# Verification

[English](verification.md) | [中文](../zh/verification.md)

Verification has two layers: repository gates (no environment needed) and isolated
host-side cold-boot acceptance (QEMU/OVMF + nvmet TLS target).

## Repository gates

```bash
bash test/ci-gates.sh layout     # test/ and golden/ layout rules
bash test/ci-gates.sh syntax     # bash -n / sh -n for every tracked script
bash test/ci-gates.sh shellcheck # ShellCheck warnings, dialect by shebang
bash test/ci-gates.sh embed      # regenerate embedded payloads and verify sources
bash test/ci-gates.sh regress    # master image, Secure Boot and initramfs regressions
bash test/ci-gates.sh boot       # initramfs TLS wiring (tlshd config, kTLS cipher)
bash test/ci-gates.sh pcap       # pcap flow aggregation tests
bash test/ci-gates.sh replay     # replay patches 0001..0014 on the pinned baseline
bash test/ci-gates.sh build      # full build + dist/SHA256SUMS
```

`embed` fails when the GRUB EFI or Secure Boot component directory is missing;
`GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1` only skips generation checks with a warning.
Secure Boot tests in `regress` need `openssl`, `sbsigntool` and `python3`, covering
both artifacts, the manifest, controller rules and negative cases.

Self-tests are built into the firmware test image and run under QEMU/OVMF:

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
bash test/shared/run-fw-selftests.sh .cache/ipxe-upstream/src/bin-x86_64-efi/tests.efi
```

The runner waits for the serial self-test summary and fails if `Starting x86_64
self-tests` or `OK: all <N> tests passed` is absent; it needs `qemu-system-x86` and
`ovmf`. CI runs both commands after the full build.

## Validation scope

Isolated IPv6-only validation uses QEMU/OVMF + swtpm, test signing keys and test
boot CA, dnsmasq (RA / DHCPv6 option 59 only, no DHCPv4) and a test HTTPS stub. It
covers option 59 dynamic controller discovery, `/boot/phase`, `/devices/report`,
`/devices/challenge`, `/boot-vars`, the Secure Boot menu, TPM quote/attestation and
`:uristring` encoding of `q-*` snapshots.

All eight distributions have completed full cold-boot acceptance against the real
control plane (seven with Secure Boot + TPM, Arch Linux without Secure Boot).
End-to-end dual-stack deployment (`192.168.80.0/24` and `fd00:80::/64`) uses signed
Secure Boot firmware with dynamic controller discovery and boots 7 distributions
(Debian 12, Debian 13, Ubuntu 24.04, Ubuntu 26.04, Fedora 44, AlmaLinux 10.2,
openSUSE Leap 16.0) over IPv6 to `login:` under QEMU/OVMF Secure Boot + swtpm; the
registry records TPM attestation state `proven` with PCR baselines.

Not yet verified: an IPv6-only control plane deployment that does not announce IPv4,
the IPv6 deployment matrix for Arch Linux, and real hardware.

## Manual TPM attestation and EK fingerprint tests

`test/manual/ak/` provides the QEMU/OVMF + swtpm self-test. Build firmware embedding
`test/manual/ak/ak-test.ipxe` per `test/manual/README.md`, deploy it to
`diag/tmp/EFI/BOOT/BOOTX64.EFI`, then run:

```bash
bash test/manual/ak/run-qemu-ak.sh 1               # first round: akgen/akpub/ekpub/quote
bash test/manual/ak/run-qemu-ak.sh 2 --clean-nvram # reuse AK and EK fingerprints
bash test/manual/ak/run-qemu-ak.sh 2 --no-tpm      # no TPM: fails without hanging
bash test/manual/ak/run-qemu-ak.sh 1 --ek-cert     # preinstalled fake test EK certificate
bash test/manual/ak/build-firmware.sh --rsa-ak     # temporary RSA-2048 AK build
bash test/manual/ak/run-qemu-ak.sh 1 --rsa-ak      # RSA-2048 AK: ak-type=rsa2048 and RSASSA quote
```

`verify-ak-quote.py` checks fingerprint format, failure without a TPM, presence of the
EK certificate and RSA AK quote signatures (standalone: `--expect-ek-cert` /
`--no-ek-cert`, `--expect-ak-type`). `build-firmware.sh --rsa-ak` builds the existing
RSA-2048 branch temporarily because swtpm enforces the NIST P-256 curve.

## Isolated cold-boot acceptance

The isolated bridge leaves the production `br0/4421` untouched:

```bash
sudo bash test/shared/fwtest-net.sh setup            # br-fwtest + tap0fw
sudo bash test/shared/fwtest-nvmet-tls.sh setup <raw> <subnqn> <hostnqn> <DHHC> \
      192.168.81.1 4422 3                            # tls1.3 / required
TRSVCID=4422 bash test/shared/fwtest-boot.sh --nqn <subnqn> \
     --secret '<DHHC-1:..>' --psk <hex> --serial diag/x.serial --pcap diag/x.pcap
python3 test/shared/pcap-flows.py diag/x.pcap --port 4422 --secret '<DHHC-1:..>' --psk <hex>
```

Passing criteria: `login:` on the serial console; two
`nvmet: Created nvm controller … , TLS.` lines in the target dmesg; the capture
script reports `ALL_TLS_HANDSHAKE`, `plaintext_markers=none`, `packets_to_4420=0` and `unclassified_truncated=0`.
