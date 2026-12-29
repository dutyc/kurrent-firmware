#!/usr/bin/env python3
"""Generate a minimal NBFT (NVMe Boot Firmware Table) ACPI binary.

Layout follows NVMe Boot Spec rev 1.0/1.1 structures as parsed by
libnvme (src/nvme/nbft.c + nvme-types-nbft.h):

    Header (64B) + Control (64B) + Host (32B) + HFI (128B)
    + SSNS (128B) + [heap range] HFI Transport Info TCP (128B) + strings

Notes on constraints learned from libnvme's parser (nbft.c):
  - Byte 9 of the header is the Minor Revision (must be 0), NOT the
    ACPI checksum byte; libnvme instead verifies that the whole table
    sums to zero (csum()), so a trailing pad byte absorbs the checksum.
  - HFI/SSNS descriptors are fixed 128 bytes (spec includes IP fields).
  - Every referenced object (including the HFI trinfo descriptor) must
    lie within [heap_offset, heap_offset + heap_length), so the heap
    range starts at the TRINFO descriptor.
  - secondary_hfi_assoc_obj must have length > 0 (length 0 fails the
    get_heap_obj() call), so an empty (zero) 1-byte object is provided.

The table is injected into QEMU with `-acpitable file=...` to simulate
the firmware-generated NBFT that iPXE will later install via
EFI_ACPI_TABLE_PROTOCOL (the gap this tool fills for the pre-iPXE phase).

Usage:
    python3 test/manual/nbft/gen-nbft-table.py [--mac 52:54:00:12:34:56] \
        [--traddr 10.0.2.2] [--trsvcid 4420] \
        [--nqn nqn.2026-12.com.hexchora:test] \
        [--host-nqn nqn.2026-12.com.hexchora:host.default] \
        [--out diag/nbft-qemu.bin]

IPv4 and IPv6 literals are accepted for --traddr and --hfi-ip; pass an IPv6
--hfi-ip together with an IPv6 target.

No root required; the generated table is verified by re-parsing it.
"""

import argparse
import socket
import struct
import sys

# NBFT descriptor structure ids (nbft_desc_type)
DESC_CONTROL, DESC_HOST, DESC_HFI, DESC_SSNS = 1, 2, 3, 4
DESC_HFI_TRINFO = 7
TRTYPE_TCP = 3

# Offsets (all structures are fixed-size, packed, 8-byte aligned)
OFF_HEADER = 0x00
OFF_CONTROL = 0x40
OFF_HOST = 0x80
OFF_HFI = 0xA0
OFF_SSNS = 0x120
OFF_HFI_TRINFO = 0x1A0
# The heap range starts at the TRINFO descriptor: libnvme's in_heap()
# requires every referenced object (strings, trinfo, ...) to live within
# [heap_offset, heap_offset + heap_length).
OFF_HEAP = 0x1A0

SZ_HEADER = 64
SZ_CONTROL = 64
SZ_HOST = 32
SZ_HFI = 128
SZ_HFI_TRINFO = 128
SZ_SSNS = 128

# Strings follow the TRINFO descriptor inside the heap range.
OFF_STRINGS = OFF_HEAP + SZ_HFI_TRINFO


def hdr(length: int, heap_offset: int, heap_length: int) -> bytes:
    b = bytearray(SZ_HEADER)
    b[0:4] = b"NBFT"
    struct.pack_into("<I", b, 4, length)
    b[8] = 1                     # major revision
    # NBFT spec: byte 9 is the Minor Revision (must be 0), NOT the ACPI
    # checksum byte.  libnvme verifies that the WHOLE table sums to zero
    # instead, which the trailing pad byte in main() absorbs.
    b[9] = 0                     # minor revision
    b[10:16] = b"IPXE  "         # oem_id
    b[16:24] = b"IPXENBFT"       # oem_table_id
    struct.pack_into("<I", b, 24, 1)   # oem_revision
    struct.pack_into("<I", b, 28, 0x49505845)  # creator_id "IPXE" LE
    struct.pack_into("<I", b, 32, 1)   # creator_revision
    struct.pack_into("<I", b, 36, heap_offset)
    struct.pack_into("<I", b, 40, heap_length)
    # driver_dev_path_sig (16B) + reserved (4B): zero (absent)
    return bytes(b)


def control(hfio, hfil, ssnso, ssnsl) -> bytes:
    b = bytearray(SZ_CONTROL)
    b[0] = DESC_CONTROL
    b[1], b[2] = 1, 0           # major/minor revision
    struct.pack_into("<H", b, 4, SZ_CONTROL)   # csl
    b[6] = 1                    # flags: VALID
    struct.pack_into("<I", b, 8, OFF_HOST)     # hdesc.offset
    struct.pack_into("<H", b, 12, SZ_HOST)     # hdesc.length
    b[14] = 1                   # hsv
    struct.pack_into("<I", b, 16, hfio)        # hfio
    struct.pack_into("<H", b, 20, hfil)        # hfil
    b[22], b[23] = 1, 1         # hfiv, num_hfi
    struct.pack_into("<I", b, 24, ssnso)       # ssnso
    struct.pack_into("<H", b, 28, ssnsl)       # ssnsl
    b[30], b[31] = 1, 1         # ssnsv, num_ssns
    # seco/secl/secv/num_sec/disco/discl/discv/num_disc: zero (absent)
    return bytes(b)


def host(host_nqn_obj) -> bytes:
    b = bytearray(SZ_HOST)
    b[0] = DESC_HOST
    b[1] = 0x07                 # flags: VALID | HOSTID_CONFIGURED | HOSTNQN_CONFIGURED
    # Fixed host id for the test NBFT table.
    # First byte MUST NOT be 0x00: nvme-cli's discover_from_nbft() gates the
    # host_id on `*nbft->host.id` (first byte), so 00.. values are treated as
    # "no host id" and the kernel falls back to its default host, which
    # collides with nvmf_default_host (same hostid, different hostnqn) and
    # fails with -EINVAL ("found same hostid ... but different hostnqn").
    b[2:18] = bytes.fromhex("123456789abcdef0123456789abcdef0")
    struct.pack_into("<I", b, 18, host_nqn_obj[0])
    struct.pack_into("<H", b, 22, host_nqn_obj[1])
    return bytes(b)


def hfi(trinfo_obj) -> bytes:
    b = bytearray(SZ_HFI)       # 128B per spec (libnvme reads fields at
                                # spec offsets; length matters for in_heap)
    b[0] = DESC_HFI
    b[1] = 1                    # index
    b[2] = 1                    # flags: VALID
    b[3] = TRTYPE_TCP
    # pci_sbdf: zero
    struct.pack_into("<I", b, 16, trinfo_obj[0])
    struct.pack_into("<H", b, 20, trinfo_obj[1])
    b[22] = 1                   # hfi spec version
    # vlan/ip_origin/ip addresses etc: zero (all in the TRINFO descriptor)
    return bytes(b)


def ip16(ip: str) -> bytes:
    """Encode an IPv4 (mapped) or IPv6 literal in the 16-byte NBFT field."""
    try:
        return b"\x00" * 10 + b"\xff\xff" + socket.inet_aton(ip)
    except OSError:
        return socket.inet_pton(socket.AF_INET6, ip)


def hfi_trinfo(mac: bytes, ip: str) -> bytes:
    b = bytearray(SZ_HFI_TRINFO)
    b[0] = DESC_HFI_TRINFO
    b[1] = 1                    # version
    b[2] = TRTYPE_TCP
    b[3] = 2                    # trinfo_version (rev 1.1)
    struct.pack_into("<H", b, 4, 1)   # hfi_index
    b[6] = 0x07                 # flags: VALID | GLOBAL_ROUTE | DHCP_OVERRIDE
    # NOTE: libnvme's nbft_hfi_info_tcp has NO reserved byte between flags
    # and pci_sbdf, so every field after flags sits one byte earlier than
    # the spec's offset table: pci_sbdf@7, mac@11, vlan@17, ip_origin@19,
    # ip_address@20...  (verified against `nvme nbft show` output)
    # pci_sbdf: zero
    b[11:17] = mac
    # vlan zero; ip_origin = 3 (DHCP)
    b[19] = 3
    # ip_address: the address DHCP assigns (UEFI firmware records the
    # leased address back into the table; nvme-cli passes it as
    # host_traddr, so an all-zero address would bind the NVMe/TCP socket
    # to "::" and fail with EAFNOSUPPORT).  IPv4 uses the IPv4-mapped form;
    # IPv6 is stored directly.
    b[20:36] = ip16(ip)
    # subnet/gateway/dns/dhcp_server: zero (DHCP fills at runtime)
    return bytes(b)


def ssns(traddr_obj, trsvcid_obj, subsys_nqn_obj, sec_hfi_obj) -> bytes:
    b = bytearray(SZ_SSNS)      # 128B per spec
    b[0] = DESC_SSNS
    struct.pack_into("<H", b, 1, 1)   # index
    struct.pack_into("<H", b, 3, 1)   # flags: VALID
    b[5] = TRTYPE_TCP
    # trflags (6) zero, primary_discovery_ctrl_index (8) zero
    struct.pack_into("<I", b, 10, traddr_obj[0])
    struct.pack_into("<H", b, 14, traddr_obj[1])
    struct.pack_into("<I", b, 16, trsvcid_obj[0])
    struct.pack_into("<H", b, 20, trsvcid_obj[1])
    # subsys_port_id (22): zero
    struct.pack_into("<I", b, 24, 1)  # nsid
    # nidt (28) / nid (29-44): zero (absent)
    # security_desc_index (45): zero
    b[46] = 1                   # primary_hfi_desc_index
    # secondary_hfi_assoc_obj (48): empty object, length must be > 0 or
    # libnvme's get_heap_obj() fails the whole SSNS descriptor
    struct.pack_into("<I", b, 48, sec_hfi_obj[0])
    struct.pack_into("<H", b, 52, sec_hfi_obj[1])
    struct.pack_into("<I", b, 54, subsys_nqn_obj[0])
    struct.pack_into("<H", b, 58, subsys_nqn_obj[1])
    # ssns_extended_info_desc_obj (60) + reserved: zero
    return bytes(b)


def heap_add(heap: bytearray, s: str) -> tuple:
    """Append a NUL-terminated string (4-byte aligned), return (offset, len)."""
    while len(heap) % 4:
        heap.append(0)
    off = OFF_STRINGS + len(heap)   # strings start after the TRINFO descriptor
    data = s.encode() + b"\0"
    heap += data
    return off, len(data)


def _u16(b: bytes, off: int) -> int:
    return struct.unpack_from("<H", b, off)[0]


def _u32(b: bytes, off: int) -> int:
    return struct.unpack_from("<I", b, off)[0]


def _ip_from16(raw: bytes) -> str:
    if raw[:12] == b"\x00" * 10 + b"\xff\xff":
        return socket.inet_ntop(socket.AF_INET, raw[12:])
    return socket.inet_ntop(socket.AF_INET6, raw)


def verify_table(table: bytes, args) -> dict:
    """Independently re-parse the generated table and validate its descriptors.

    Returns the fields read back from the binary layout (not the input args).
    """
    def check(cond, msg):
        if not cond:
            sys.exit(f"ERROR: NBFT re-parse failed: {msg}")

    def heap_obj(heap_off, heap_len, off, length, what):
        check(length > 0, f"{what} length is 0")
        check(off >= heap_off and off + length <= heap_off + heap_len,
              f"{what} at {off:#x}+{length} outside heap "
              f"[{heap_off:#x}, {heap_off + heap_len:#x})")
        check(off + length <= len(table), f"{what} beyond table end")
        return table[off:off + length]

    def heap_string(heap_off, heap_len, off, length, what):
        data = heap_obj(heap_off, heap_len, off, length, what)
        check(data.endswith(b"\0"), f"{what} is not NUL-terminated")
        return data[:-1].decode("utf-8")

    check(len(table) >= OFF_STRINGS, "table shorter than descriptor area")
    check(table[0:4] == b"NBFT", "bad signature")
    check(_u32(table, 4) == len(table), "header length mismatch")
    check(table[8] == 1, "unexpected major revision")
    check(table[9] == 0, "minor revision must be 0")
    check(sum(table) % 256 == 0, "whole-table checksum is not zero")
    heap_off = _u32(table, 36)
    heap_len = _u32(table, 40)
    check(heap_off == OFF_HEAP, f"heap offset {heap_off:#x} != {OFF_HEAP:#x}")
    check(heap_off + heap_len == len(table),
          f"heap length {heap_len} does not cover table tail")

    # Control descriptor
    check(table[OFF_CONTROL] == DESC_CONTROL, "control descriptor id")
    check(_u16(table, OFF_CONTROL + 4) == SZ_CONTROL, "control length")
    check(table[OFF_CONTROL + 6] & 0x01, "control VALID flag")
    h_off = _u32(table, OFF_CONTROL + 8)
    h_len = _u16(table, OFF_CONTROL + 12)
    check(h_off == OFF_HOST and h_len == SZ_HOST,
          f"host descriptor {h_off:#x}/{h_len} mismatch")
    hfio = _u32(table, OFF_CONTROL + 16)
    hfil = _u16(table, OFF_CONTROL + 20)
    check(table[OFF_CONTROL + 22] == 1 and table[OFF_CONTROL + 23] == 1,
          "HFI valid/count fields")
    ssnso = _u32(table, OFF_CONTROL + 24)
    ssnsl = _u16(table, OFF_CONTROL + 28)
    check(table[OFF_CONTROL + 30] == 1 and table[OFF_CONTROL + 31] == 1,
          "SSNS valid/count fields")
    check(hfio == OFF_HFI and hfil == SZ_HFI,
          f"HFI descriptor {hfio:#x}/{hfil} mismatch")
    check(ssnso == OFF_SSNS and ssnsl == SZ_SSNS,
          f"SSNS descriptor {ssnso:#x}/{ssnsl} mismatch")

    # Host descriptor
    check(h_off + h_len <= len(table), "host descriptor outside table")
    check(table[h_off] == DESC_HOST, "host descriptor id")
    check(table[h_off + 1] & 0x01, "host VALID flag")
    host_id = table[h_off + 2:h_off + 18]
    check(host_id.hex() == "123456789abcdef0123456789abcdef0", "host id")
    host_nqn = heap_string(heap_off, heap_len,
                           _u32(table, h_off + 18), _u16(table, h_off + 22),
                           "host_nqn")
    check(host_nqn == args.host_nqn,
          f"host_nqn {host_nqn!r} != {args.host_nqn!r}")

    # HFI + TCP transport info
    check(hfio + hfil <= len(table), "HFI descriptor outside table")
    check(table[hfio] == DESC_HFI, "HFI descriptor id")
    check(table[hfio + 2] & 0x01, "HFI VALID flag")
    check(table[hfio + 3] == TRTYPE_TCP, "HFI trtype")
    check(table[hfio + 1] == 1, "HFI index")
    trinfo_off = _u32(table, hfio + 16)
    trinfo_len = _u16(table, hfio + 20)
    check(trinfo_len == SZ_HFI_TRINFO, "HFI trinfo length")
    trinfo = heap_obj(heap_off, heap_len, trinfo_off, trinfo_len, "trinfo")
    check(trinfo[0] == DESC_HFI_TRINFO, "trinfo descriptor id")
    check(trinfo[2] == TRTYPE_TCP, "trinfo trtype")
    check(trinfo[6] & 0x01, "trinfo VALID flag")
    check(_u16(trinfo, 4) == 1, "trinfo hfi_index")
    mac_raw = trinfo[11:17]
    mac = ":".join(f"{b:02x}" for b in mac_raw)
    check(mac_raw == bytes(int(x, 16) for x in args.mac.split(":")),
          f"trinfo mac {mac} mismatch")
    hfi_ip = _ip_from16(trinfo[20:36])
    check(trinfo[19] == 3, "trinfo ip_origin")
    check(hfi_ip == args.hfi_ip,
          f"trinfo hfi_ip {hfi_ip} != {args.hfi_ip!r}")

    # SSNS
    check(ssnso + ssnsl <= len(table), "SSNS descriptor outside table")
    ssns = table[ssnso:ssnso + ssnsl]
    check(ssns[0] == DESC_SSNS, "SSNS descriptor id")
    check(_u16(ssns, 3) & 0x01, "SSNS VALID flag")
    check(ssns[5] == TRTYPE_TCP, "SSNS trtype")
    traddr_raw = heap_obj(heap_off, heap_len,
                          _u32(ssns, 10), _u16(ssns, 14), "traddr")
    check(len(traddr_raw) == 16, "traddr length")
    check(traddr_raw == ip16(args.traddr),
          f"traddr {_ip_from16(traddr_raw)} != {args.traddr!r}")
    traddr = _ip_from16(traddr_raw)
    trsvcid = heap_string(heap_off, heap_len,
                          _u32(ssns, 16), _u16(ssns, 20), "trsvcid")
    check(trsvcid == args.trsvcid,
          f"trsvcid {trsvcid!r} != {args.trsvcid!r}")
    check(_u32(ssns, 24) == 1, "SSNS nsid")
    check(ssns[46] == 1, "SSNS primary_hfi_desc_index")
    sec = heap_obj(heap_off, heap_len,
                   _u32(ssns, 48), _u16(ssns, 52), "secondary_hfi_assoc")
    check(sec[0] == 1, "secondary_hfi_assoc content")
    nqn = heap_string(heap_off, heap_len,
                      _u32(ssns, 54), _u16(ssns, 58), "subsys_nqn")
    check(nqn == args.nqn, f"subsys_nqn {nqn!r} != {args.nqn!r}")

    return {
        "length": _u32(table, 4),
        "minor": table[9],
        "heap_offset": heap_off,
        "heap_length": heap_len,
        "mac": mac,
        "traddr": traddr,
        "trsvcid": trsvcid,
        "nqn": nqn,
        "host_nqn": host_nqn,
        "host_id": host_id.hex(),
        "hfi_ip": hfi_ip,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mac", default="52:54:00:12:34:56")
    ap.add_argument("--traddr", default="10.0.2.2")
    ap.add_argument("--trsvcid", default="4420")
    ap.add_argument("--nqn", default="nqn.2026-12.com.hexchora:test")
    ap.add_argument("--host-nqn", default="nqn.2026-12.com.hexchora:host.default")
    ap.add_argument("--hfi-ip", default="10.0.2.15")
    ap.add_argument("--out", default="diag/nbft-qemu.bin")
    args = ap.parse_args()

    mac = bytes(int(x, 16) for x in args.mac.split(":"))

    # Build heap strings first (offsets are absolute from table start)
    heap = bytearray()
    host_nqn_obj = heap_add(heap, args.host_nqn)
    # traddr is a BINARY IP address in the heap, not ASCII: libnvme's
    # read_ssns() passes the raw bytes to format_ip_addr() (inet_ntop on
    # 16 bytes), so IPv4 is stored IPv4-mapped (::ffff:a.b.c.d) and IPv6
    # is stored as 16 bytes directly.
    while len(heap) % 4:
        heap.append(0)
    traddr_off = OFF_STRINGS + len(heap)
    heap += ip16(args.traddr)
    traddr_obj = (traddr_off, 16)
    trsvcid_obj = heap_add(heap, args.trsvcid)
    subsys_nqn_obj = heap_add(heap, args.nqn)
    # Secondary-HFI association: libnvme's read_ssns() treats a nonzero-
    # length object as an index list and, for element 0, stores a NULL
    # hfis[] entry while still bumping num_hfis (its bug) -- the JSON
    # output then dereferences the NULL and crashes.  A single byte equal
    # to the primary HFI index (1) is skipped as a duplicate instead, so
    # num_hfis stays 1.  Built by hand: heap_add() would append a NUL,
    # making element 1 a zero that triggers the same bug.
    while len(heap) % 4:
        heap.append(0)
    sec_hfi_off = OFF_STRINGS + len(heap)
    heap.append(0x01)
    sec_hfi_obj = (sec_hfi_off, 1)

    table = bytearray()
    table += hdr(0, 0, 0)
    table += control(OFF_HFI, SZ_HFI, OFF_SSNS, SZ_SSNS)
    table += host(host_nqn_obj)
    table += hfi((OFF_HFI_TRINFO, SZ_HFI_TRINFO))
    table += ssns(traddr_obj, trsvcid_obj, subsys_nqn_obj, sec_hfi_obj)
    table += hfi_trinfo(mac, args.hfi_ip)    # inside the heap range (OFF_HEAP)
    table += heap

    # Fix header length/heap fields.  Byte 9 is the minor revision (0),
    # so the whole-table-zero checksum is absorbed by a trailing pad byte
    # (libnvme verifies csum(table) == 0; 4 bytes keep the length aligned).
    # Order matters: the pad must exist before the length fields are
    # written, and the checksum is computed after them (they affect it).
    table += bytearray(4)
    struct.pack_into("<I", table, 4, len(table))
    struct.pack_into("<I", table, 36, OFF_HEAP)
    struct.pack_into("<I", table, 40, len(table) - OFF_HEAP)
    table[-1] = (-sum(table)) & 0xFF

    with open(args.out, "wb") as f:
        f.write(table)
    print(f"NBFT table written: {args.out} ({len(table)} bytes)")

    # Independent re-parse validation of the written bytes
    raw = open(args.out, "rb").read()
    parsed = verify_table(raw, args)
    print(f"  length={parsed['length']} minor_revision=0x{parsed['minor']:02x} "
          f"(sum mod 256 = {sum(raw) % 256})")
    print(f"  heap_offset=0x{parsed['heap_offset']:x} heap_length={parsed['heap_length']}")
    print(f"  mac={parsed['mac']} traddr={parsed['traddr']}:{parsed['trsvcid']} "
          f"nqn={parsed['nqn']}")
    print(f"  host_nqn={parsed['host_nqn']} host_id={parsed['host_id']}")
    print(f"  hfi_ip={parsed['hfi_ip']} (host_traddr for the NVMe/TCP socket)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
