# Firmware Interface Contract

[English](interface.md) | [中文](../zh/interface.md)

This page is the single contract between the firmware and the Kurrent control
plane. It lists what the firmware sends and consumes; implementation detail
lives in the patch chain and the archive.

## Boot chain

Default firmware (`embed/auto.ipxe`) performs bounded family initialization,
then selects the boot source in priority order:

```
ifconf -c ipv6 --timeout 2000 → ifconf -c dhcp --timeout 3500 → ifopen
next-server → chain tftp://${next-server}/boot.ipxe
DHCPv6 option 59 → chain ${netX.dhcpv6/filename}
```

`--timeout` is in milliseconds; a missing family times out while the other
family is still configured on dual-stack networks. `next-server` is provided
by DHCP and, in a co-located deployment, is the control plane address. When
`next-server` is absent, the firmware chains the absolute URL delivered by
DHCPv6 option 59. When neither is present it prints the IPv4 address, IPv6
address and option 59 state, then fails without silent fallback. Everything
after `boot.ipxe` is served by the control plane, so the firmware embeds no
business scripts.

Secure Boot firmware (`embed/secureboot/`): `auto.ipxe` uses the same bounded
initialization, then chains the embedded `sb-boot.ipxe.cfg` (key-enrollment
gate + TPM attestation flow) and `sb-menu.ipxe` (NVMe-oF system boot, shell,
reboot, exit). A fixed `CONTROLLER_IP` does not depend on `next-server`; with
no fixed controller and no `next-server` (for example IPv6-only), boot fails
clearly with diagnostics.

## Control plane endpoints

All endpoints below are anonymous and rate-limited; they are read-only with
respect to registration (registration happens only during a window, through
`/devices/report`).

| Endpoint | Request | Response |
|---|---|---|
| `GET /boot/phase` | — | `#!ipxe` body running `sbenroll` when a deployment enrollment window is open; empty body otherwise |
| `GET /devices/enroll-report` | `mac`, `result` | consumed after `sbenroll` |
| `GET /devices/report` | see below | empty `#!ipxe` body |
| `GET /devices/challenge` | `mac` | `#!ipxe` body `set nonce <64 hex>` |
| `GET /boot-vars` | see below | `#!ipxe` body setting boot variables (`?format=json` returns JSON) |

### `GET /devices/report`

Firmware device reporting (patch 0004 + TPM identity):

```
mac, uuid, manufacturer, product, serial, cpumodel,
mem-total, mem-type, mem-speed, chip, busid,
ak_public, ak_name, ak_type, sb,
ek_public_fingerprint, ek_cert_fingerprint
```

`mem-total` / `mem-type` / `mem-speed` come from SMBIOS type 17; `chip` is the
PCI NIC device name (`${net0/chip}`). `ak_public` / `ak_name` / `ak_type` are
the TPM attestation key identity and `sb` is the EFI Secure Boot state (`1`/`0`).

`ek_public_fingerprint` is the SHA-256 of the EK public key SubjectPublicKeyInfo
DER (64 lowercase hex digits) and is required for identity: the control plane
pins `tpm_fingerprint` from it on first claim. `ek_cert_fingerprint` is the
SHA-256 of the EK certificate DER in TPM NV (64 lowercase hex digits) and is
optional; the firmware omits it when the TPM holds no EK certificate or the
read fails. Absent optional parameters are omitted rather than sent as empty or
literal values.

### `GET /boot-vars`

```
mac, hostname, nonce, attestation
```

`attestation` is the URL-encoded v2 envelope JSON: `version` (always `2`),
`ak.type` / `ak.public`, `signature.alg` / `signature.value`, `quote`, and
`pcr.bank` / `pcr.selection`. `pcr.bank` is `sha256` and `pcr.selection` is
`[0,2,4,7]`; `signature.alg` follows `ak.type`: `ecc_p256` maps to
`ecdsa-sha256-p256`, `rsa2048` maps to `rsassa-pkcs1v15-sha256-2048`.

Identification is `mac → device ledger → bound worker`; `hostname` is only a
lookup fallback, never the identity for the data plane. The credential
variables are released only after the TPM quote over the issued nonce verifies;
without them the response carries only the menu variables.

Variables set by the response body:

| Variable | Meaning |
|---|---|
| `disk-nqn` | full NVMe subsystem NQN of the default disk |
| `base-iqn` | iSCSI base prefix derived from the disk IQN (for `initiator-iqn`) |
| `storager-ip` | storage node data-plane address (bare IPv4/IPv6) |
| `data-plane-adrfam` | data-plane address family (`ipv4` / `ipv6`; defaults to `ipv4`) |
| `storager-uri-host` | URI host: IPv4 as-is, IPv6 in brackets |
| `iscsi-sep` | iSCSI root connector (`:::1:` for stgt, `::::` for LIO); nvmet only |
| `hostnqn` | host NQN override for the firmware connection |
| `nvmeof-secret` | DH-HMAC-CHAP key (`DHHC-1:…`) |
| `nvmeof-tls-psk` | TLS 1.3 PSK (64 hex), derived from the auth key |
| `nvmeof-tls-port` | NVMe/TCP TLS data-plane port |
| `os`, `os-version` | default system label for the menu |
| `menu-default`, `menu-timeout` | menu behavior |

## TPM attestation and EK fingerprints

The firmware creates an attestation key inside the TPM (`TPM2_CreatePrimary`,
attributes `restricted | sign`, persistent at `0x81000001`; ECC P-256 preferred,
RSA-2048 fallback). There is no software fallback: without a TPM the commands
fail with `-ENODEV` / `-ENOENT`.

The EK public key is read from the standard persistent EK handles
`0x81010001` / `0x81010002` after validating the EK attributes; when neither is
available the firmware derives the TCG standard EK template with
`TPM2_CreatePrimary` under `TPM_RH_ENDORSEMENT` (ECC P-256 preferred, RSA-2048
fallback, standard authPolicy), reads `outPublic` and immediately calls
`TPM2_FlushContext`, so the EK is never persisted. `ekpub` computes
SHA-256(SPKI DER) into `ek-public-fingerprint` (32 bytes, hexraw printing 64
lowercase hex digits). When present, the EK certificate is read in chunks from
the NV indices (RSA `0x01c00002` / ECC `0x01c0000a`) and hashed incrementally
to produce `ek-cert-fingerprint`; any read failure only omits the certificate
fingerprint and does not block boot.

| Command | Result |
|---|---|
| `akgen` | create or report the existing key |
| `akpub` | export `ak-public`, `ak-name`, `ak-type`, `sb` |
| `ekpub` | export `ek-public-fingerprint` and, when available, `ek-cert-fingerprint`; fails non-zero without a TPM or an EK, with no software fallback |
| `quote <nonce>` | one `TPM2_Quote` over PCR 0/2/4/7, exporting `quote` and `quote-sig` |
| `nvclear` | clear `server-fingerprint` and `trust` from non-volatile storage |

The six attestation settings (`ak-public`, `ak-name`, `ak-type`, `sb`, `quote`,
`quote-sig`) are exposed as DHCP tags 0x60-0x65 and `ek-public-fingerprint` /
`ek-cert-fingerprint` as tags 0x67 / 0x68, for the current boot only; `sbenroll`
publishes `sbenroll-result` as tag 0x66. An `ekpub` failure does not fail
`akgen` / `akpub` / `quote`; the boot script runs `ekpub` after `akpub` and
continues booting if it fails.

## NVMe-oF connection

URI form:

```
nvme://<storager-uri-host>:<trsvcid>/<nqn>[?secret=<DHHC-1 key>][&tls_psk=<hex>][&tls_trsvcid=<port>]
```

When `data-plane-adrfam` is `ipv6`, the control plane sets `storager-uri-host`
to the bracketed IPv6 address. The firmware removes the brackets before using
the address for the socket/TLS connection and for the NBCT `traddr` field, so
the kernel `nvme connect -a` and the initramfs `/etc/hosts` entry use the bare
IPv6 address. The menu script defaults to `data-plane-adrfam=ipv4` and
`storager-uri-host=${storager-ip}`; only IPv4 targets set
`netX/gateway ${storager-ip}`, while IPv6 targets use RA/DHCPv6 routes.

When the URI port equals `tls_trsvcid`, the firmware performs a TLS 1.3 PSK
handshake on that connection (identity `NVMe0R01 <hostnqn> <subsysnqn>`);
otherwise the connection is plaintext, which is only used by the local test
targets. Production uses the single TLS port; a missing port or key means the
control plane does not provision the boot variables, and there is no plaintext
fallback.

## NBCT credential handoff

For authenticated boot, the firmware installs an in-memory ACPI table signed
`NBCT` carrying, per session, `traddr` / `trsvcid` / `nqn` / `hostnqn` /
`secret` / `tls_trsvcid` / `tls_psk`; `traddr` is stored as a bare IPv4/IPv6
address. The initramfs seed module (`initramfs-nvmeof/nvmeof-connect`) reads it and
reconnects with `nvme connect --dhchap-secret` or `--tls`, configuring only
the target address family (a static IPv6 record uses its prefix length and no
IPv4 netmask), so the kernel stage never fetches credentials over the network
a second time.
