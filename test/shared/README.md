# test/shared

Reusable pieces for the manual and semi-automated test flows. Everything here
runs from the repository root; runtime output goes to `diag/` or `.cache/`
(both gitignored). Golden image provisioning lives in `golden/`; this directory
holds tests, QEMU ranges, capture analysis and fixtures only.

## Sourced libraries

| File | Used by | Purpose |
|---|---|---|
| `qemu-lib.sh` | `test/manual/*/run-qemu-*.sh` | OVMF paths, ESP check, private TMPDIR and the shared QEMU argument groups (`QEMU_STD`, `QEMU_FAT`, `QEMU_NET`) |

`golden/shared/build-grub-efi.sh` obtains the pinned GRUB image.
`golden/shared/embed-components.py` fills the tracked templates and writes the
single-file scripts under `dist/golden/`; `verify-embed.py` checks every decoded
payload against its source and the image hash in `golden/shared/grub-efi.lock`:

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
python3 test/shared/verify-embed.py
```

## Automated regression tests

`bash test/ci-gates.sh regress` runs these shared tests. They use generated
fake test certificates and the installed `openssl`, `sbsigntool` and `python3`
binaries; the iPXE compile and `git` are the only stubbed boundaries where the
full toolchain is unavailable.

| File | Purpose |
|---|---|
| `test-golden-script-regressions.sh` | Golden script regressions under stubbed external commands |
| `test-initramfs-guard.sh` | Initramfs guard checks for the `boot` gate |
| `test-golden-esp.sh` | Golden ESP layout checks for the `boot` gate |
| `test-secureboot-build.sh` | `build/build-sb.sh` dual-target build with a stubbed iPXE compile and real `sbsign`/`sbverify`/`openssl` signing tools against generated fake test certificates, `q-*` / `:uristring` rendering, frozen multi-artifact manifest and sbenroll header generation |
| `test-secureboot-tools.sh` | Real `build/sbenroll-gen.py` ESL/PKCS7 verification and `tools/verify-sb.sh` positive/negative cases for both required artifacts and optional no-shell artifacts |

Firmware image self-tests are built and run under QEMU/OVMF:

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
bash test/shared/run-fw-selftests.sh .cache/ipxe-upstream/src/bin-x86_64-efi/tests.efi
```

`run-fw-selftests.sh` requires `qemu-system-x86` and `ovmf`; it boots the image
and requires the serial log to contain the self-test summary.

## Manual QEMU helpers

| File | Purpose | Notes |
|---|---|---|
| `fwtest-boot.sh` | PXE cold boot over an isolated bridge, with optional NVMe/TCP credentials | Requires root for the tap/bridge and a local dnsmasq; not sourced |
| `fwtest-net.sh` | `setup`/`teardown` of the `br-fwtest` bridge and tap | Root; pairs with `fwtest-boot.sh` |
| `nvmet-setup.sh` | configfs nvmet target for the manual auth and NBFT rounds | Optional `AUTH=1` enables DH-HMAC-CHAP; the shared target helper for `test/manual/{auth,nbft}` |
| `fwtest-nvmet-tls.sh` | configfs nvmet target with TLS 1.3 and DH-HMAC-CHAP | Extends `test/shared/nvmet-setup.sh` with the PSK keyring setup |
| `golden-esp-verify.sh` | Mount a 512-sector view of a golden image and list the 4K ESP | Read-only inspection |
| `golden-net-rebuild.sh` | Rebuild `br0`/`tap0` and NAT after a host reboot | Root |
| `golden-nvmet-enable.sh` | Re-enable an nvmet namespace from the host mount namespace | Root |
| `pcap-flows.py` | Summarize client TCP connections, first payload bytes and TLS record types in a capture | Connections are keyed by the four-tuple and started by SYN (port reuse with a new SYN counts separately); sequence gaps, retransmissions and snaplen truncation stay in the same connection |
| `test_pcap_flows.py` | Regression tests for `pcap-flows.py` | Standard library only; generates synthetic captures, no real pcap |

### Capture analysis

`pcap-flows.py` prints `client_connections_to_<port>`, one `connN` line per
connection, `first_bytes`, `plaintext_markers`, `packets_to_<plain-port>` and
`truncated_packets`, and exits non-zero unless every connection starts with
`0x16`, no credential marker appears and the plaintext port count is 0. A
connection is the four-tuple starting at its client SYN; payload after a
sequence gap, retransmission or snaplen cut stays in that connection, a new SYN
on a reused tuple starts a new one, and a capture without the SYN is anchored
at its first payload.

`test_pcap_flows.py` covers these cases with synthetic captures; CI runs it
through `bash test/ci-gates.sh pcap`.

## Test NQNs

Fixtures use the project test domain:

| Role | NQN |
|---|---|
| subsystem | `nqn.2026-07.com.kurrent:test` |
| host | `nqn.2026-07.com.kurrent:host.test` |
| extra namespaces | `nqn.2026-07.com.kurrent:disk0`, `:disk1` |

These replace the old `nqn.2026-08.org.ipxe-stateless:*` and
`nqn.2026-08.test:*` names. `nqn.2014-08.org.ipxe:ipxe` is the upstream iPXE
fallback host NQN used when the platform provides no SMBIOS UUID; it is not a
project name. Historical verification records under `docs/` keep the values
observed at the time.
