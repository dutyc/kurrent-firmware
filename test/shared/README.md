# test/shared

Reusable pieces for the manual and semi-automated test flows. Everything here
runs from the repository root; runtime output goes to `diag/` or `.cache/`
(both gitignored). Golden image provisioning lives in `golden/`; this directory
holds tests, QEMU ranges, capture analysis and fixtures only.

Test credentials in these helpers are explicitly fake test material; they are
never production values and secrets/PSKs are redacted from terminal and log
output.

## Sourced libraries

| File | Used by | Purpose |
|---|---|---|
| `qemu-lib.sh` | `test/manual/*/run-qemu-*.sh` | OVMF paths, ESP check, private TMPDIR, the shared QEMU argument groups (`QEMU_STD`, `QEMU_FAT`, `QEMU_NET`) and `qemu_run_timeout`, which treats exit status 0 and timeout status 124 as normal round endings and fails on any other status |

`golden/shared/build-grub-efi.sh` obtains the pinned GRUB image.
`golden/shared/embed-components.py` fills the tracked templates and writes the
single-file scripts under `dist/golden/`; `verify-embed.py` checks every decoded
payload against its repository source, the verified `dist/sb` payloads and the
pinned EFI hashes in `golden/shared/grub-efi.lock` and
`golden/shared/sb-components.lock`:

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
python3 test/shared/verify-embed.py
```

## Automated regression tests

`bash test/ci-gates.sh regress` runs these shared tests. External toolchain and
host commands that CI cannot provide (the iPXE compile, `git`, distro package,
storage, network, TPM and keyring tools) are stubbed with temporary fixture
scripts; signing checks use generated fake test certificates and the installed
`openssl`, `sbsigntool`, `sbvarsign`, `sbverify` and `python3` binaries.

| File | Purpose |
|---|---|
| `test-golden-script-regressions.sh` | Golden script regressions under stubbed external commands |
| `test-initramfs-guard.sh` | Initramfs guard checks for the `boot` gate |
| `test-golden-esp.sh` | ESP 4K volume-id check in `golden/shared/golden-common.sh` for the `boot` gate |
| `test-secureboot-build.sh` | `build/build-sb.sh` dual-target build with a stubbed iPXE compile and real `sbsign`/`sbverify`/`openssl` signing tools against generated fake test certificates, `q-*` / `:uristring` rendering, frozen multi-artifact manifest and sbenroll header generation |
| `test-secureboot-tools.sh` | Real `build/sbenroll-gen.py` ESL/PKCS7 verification and `tools/verify-sb.sh` positive/negative cases for both required artifacts and optional no-shell artifacts |

Firmware image self-tests are built and run under QEMU/OVMF:

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
bash test/shared/run-fw-selftests.sh .cache/ipxe-upstream/src/bin-x86_64-efi/tests.efi
```

`run-fw-selftests.sh` requires `qemu-system-x86_64` and OVMF; it boots the image
under TCG and requires the serial log to contain the self-test summary. The
`QEMU_BIN`, `OVMF_CODE`, `OVMF_VARS_TEMPLATE` and `TIMEOUT` environment
variables override the defaults, and explicitly set `OVMF_CODE` or
`OVMF_VARS_TEMPLATE` values are preserved when resolving the other path.

## Manual QEMU helpers

| File | Purpose | Notes |
|---|---|---|
| `fwtest-boot.sh` | PXE cold boot over an isolated bridge, with optional NVMe/TCP credentials | Requires root for the tap/bridge, a Docker runtime for the `4km3/dnsmasq` container, and fake test credentials; the container is checked for running state and removed by an exit trap; serial output and the embedded boot script redact the secret/PSK |
| `fwtest-net.sh` | `setup`/`teardown` of the `br-fwtest` bridge and tap | Root; pairs with `fwtest-boot.sh` |
| `nvmet-setup.sh` | configfs nvmet target for the manual auth and NBFT rounds | Optional `AUTH=1` enables DH-HMAC-CHAP with a fake test key; the default backing file is `diag/nvme-boot.img` (override with `IMG`); the key is not printed |
| `fwtest-nvmet-tls.sh` | configfs nvmet target with TLS 1.3 and DH-HMAC-CHAP | Drives the kernel `.nvme` keyring PSK setup for a fake test secret; the derived PSK is not printed |
| `golden-esp-verify.sh` | Mount a 512-byte-sector read-only loop view of a golden image and list the 4K ESP | Read-only inspection; root |
| `golden-net-rebuild.sh` | Rebuild `br0`/`tap0` and NAT after a host reboot | Root |
| `golden-nvmet-enable.sh` | Re-enable an nvmet namespace from the host mount namespace | Root |
| `pcap-flows.py` | Summarize IPv4/IPv6 client TCP connections, first payload bytes, reassembled credential markers and plaintext-port traffic in a capture | Connections are keyed by the four-tuple and started by SYN (port reuse with a new SYN counts separately); sequence gaps, retransmissions and snaplen truncation stay in the same connection; IPv6 extension headers are parsed on demand and fragmented payloads are skipped |
| `test_pcap_flows.py` | Regression tests for `pcap-flows.py` | Standard library only; generates synthetic captures covering IPv4 options, IPv6 extension headers/fragments, truncation, malformed frames and markers split across TCP segments |

### Capture analysis

`pcap-flows.py` prints `client_connections_to_<port>`, one `connN` line per
connection, `first_bytes`, `plaintext_markers`, `packets_to_<plain-port>`,
`truncated_packets` and `unclassified_truncated`, and exits non-zero unless
every connection starts with `0x16`, no credential marker appears, the plaintext
port count is 0 and no truncated frame lost its TCP port before parsing. A
connection is the four-tuple starting at its client SYN; payload after a
sequence gap, retransmission or snaplen cut stays in that connection, a new SYN
on a reused tuple starts a new one, and a capture without the SYN is anchored
at its first payload. The first payload byte is taken from the lowest-sequence
payload segment; if snaplen removes that segment's payload bytes the connection
is reported as `truncated` and fails instead of promoting a later segment to
first. The TCP destination port is also recovered from partially captured
headers so plaintext-port traffic cannot hide behind a truncated header.
Credential markers are matched after per-connection TCP reassembly, so a marker
split across segments is still detected. Short and non-IP frames, IPv4 options,
IPv6 extension headers and incomplete TCP headers are handled without crashing
or fabricating connections.

`test_pcap_flows.py` covers these cases with synthetic captures; CI runs it
through `bash test/ci-gates.sh pcap`.

## Test NQNs

Fixtures use the project test domain:

| Role | NQN |
|---|---|
| subsystem | `nqn.2026-12.com.hexchora:test` |
| host | `nqn.2026-12.com.hexchora:host.test` |
| extra namespaces | `nqn.2026-12.com.hexchora:disk0`, `:disk1` |

The firmware uses the same project namespace:
- boot variables supply the worker-derived `nqn.2026-12.com.hexchora:host.<worker_id>`;
- without an explicit `hostnqn`, the driver derives
  `nqn.2026-12.com.hexchora:host.<uuid>` when the platform provides a SMBIOS UUID,
  and `nqn.2026-12.com.hexchora:host.default` otherwise.
