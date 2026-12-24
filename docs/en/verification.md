# Verification

[English](verification.md) | [中文](../zh/verification.md)

Verification is split into repository gates (no environment needed) and the
isolated host-side cold-boot acceptance (QEMU/OVMF + an nvmet TLS target).

## Repository gates

`test/ci-gates.sh` runs the checks that CI and local runs share:

```bash
bash test/ci-gates.sh layout     # test/ and golden/ layout rules
bash test/ci-gates.sh syntax     # bash -n / sh -n on every tracked script
bash test/ci-gates.sh shellcheck # ShellCheck at warning severity, dialect from each shebang
bash test/ci-gates.sh embed      # regenerate embedded payloads and verify their sources
bash test/ci-gates.sh regress    # golden, Secure Boot and initramfs regressions
bash test/ci-gates.sh boot       # initramfs TLS wiring (tlshd config, kTLS ciphers)
bash test/ci-gates.sh pcap       # pcap flow-aggregation tests
bash test/ci-gates.sh replay     # patches 0001..0012 against the pinned baseline
bash test/ci-gates.sh build      # full build + dist/SHA256SUMS
```

The `embed` gate fails when the GRUB EFI image or the Secure Boot component
directory is missing. Setting `GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1` skips only
the generation check and prints a warning; the CI `golden` job runs the full
check with the assets present. The `regress` gate requires `openssl`,
`sbsigntool` and `python3` for the Secure Boot signing and manifest tests.

Unit tests are compiled into the firmware test image and run under QEMU/OVMF:

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
bash test/shared/run-fw-selftests.sh .cache/ipxe-upstream/src/bin-x86_64-efi/tests.efi
```

The runner boots the image through OVMF, waits for the serial self-test
summary and fails unless `Starting x86_64 self-tests` and
`OK: all 11834 tests passed` are present (`tls13` 110, `tls13conn` 38,
`nvmetcp` 162, plus the baseline suites). It requires `qemu-system-x86` and
`ovmf`; CI runs both commands after the full build.

## Manual TPM attestation and EK fingerprint tests

`test/manual/ak/` provides the QEMU/OVMF + swtpm self-test for TPM attestation
and EK fingerprints. Build the firmware with `test/manual/ak/ak-test.ipxe`
embedded and deploy it to `diag/tmp/EFI/BOOT/BOOTX64.EFI` as described in
`test/manual/README.md`, then run:

```bash
bash test/manual/ak/run-qemu-ak.sh 1               # first round: akgen/akpub/ekpub/quote
bash test/manual/ak/run-qemu-ak.sh 2 --clean-nvram # reuse the AK and EK fingerprints
bash test/manual/ak/run-qemu-ak.sh 2 --no-tpm      # no TPM: failures, no hang
bash test/manual/ak/run-qemu-ak.sh 1 --ek-cert     # positive: provisioned fake test EK cert
bash test/manual/ak/build-firmware.sh --rsa-ak       # temporary build selecting the RSA-2048 AK branch
bash test/manual/ak/run-qemu-ak.sh 1 --rsa-ak       # RSA-2048 AK: ak-type=rsa2048 and RSASSA quote
```

Each round invokes `test/manual/ak/verify-ak-quote.py` on the serial log:
- The `ek-public-fingerprint` printed by `ekpub` must be 64 lowercase hex digits;
  `ek-cert-fingerprint`, when present, must have the same form.
- Without a TPM (`--no-tpm`), `akgen` / `akpub` / `ekpub` / `quote` all fail and
  the script reaches `AK-TEST-DONE` (no hang); the fingerprint settings stay
  empty.
- Without an EK certificate, `ekpub` still succeeds and omits
  `ek-cert-fingerprint`, so reporting and boot continue; with `--ek-cert`
  (`swtpm_setup --create-ek-cert` with a fake test CA certificate) the
  certificate fingerprint must be present. Stand-alone checks select the
  expected presence with `--expect-ek-cert` / `--no-ek-cert`.
- With `--rsa-ak`, the verifier requires `ak-type=rsa2048` and an
  RSASSA-PKCS1-v1_5 signature over the quote (standalone:
  `--expect-ak-type ecc_p256|rsa2048`). `build-firmware.sh --rsa-ak` builds a
  temporary copy of the patched tree that selects the existing RSA-2048 AK
  branch, because swtpm must keep the mandatory NIST P-256 curve enabled and
  cannot refuse ECC key creation through its profile.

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
script reports `ALL_TLS_HANDSHAKE`, `plaintext_markers=none`, `packets_to_4420=0`.

The historical per-distribution acceptance records (pcaps, serial logs and
verification notes) are kept in the archive under `docs/zh/archive/`.
