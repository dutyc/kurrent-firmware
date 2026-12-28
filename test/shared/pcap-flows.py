#!/usr/bin/env python3
"""Analyze a cold-boot packet capture: per-TCP-connection first byte, plaintext credential leaks, and plaintext port traffic.

Usage:
  python3 test/shared/pcap-flows.py <pcap> [--port 4422] [--secret DHHC-1:..] [--psk HEX]

Criteria (NVMe/TCP TLS validation):
  - For every client TCP connection to the target port, the first payload byte must be 0x16 (TLS handshake);
  - The plaintext values given by --secret/--psk must not appear in any TCP payload (checked after per-connection stream reassembly, covering credentials split across TCP segments);
  - The packet count to --plain-port (default 4420) must be 0 (production single-port convergence, no plaintext fallback).
Supports IPv4 and IPv6 (parsing hop-by-hop/routing/destination options/AH/fragment extension headers on demand, skipping fragment payloads),
and tolerates non-IP frames, IPv4 options, and incomplete TCP headers; frames truncated by snaplen still attempt TCP port and payload recovery,
and truncated frames whose port cannot be recovered count as unclassified_truncated and fail the check.
Connections start at SYN; a new SYN with a different sequence number for the same 4-tuple is treated as a new connection after port reuse.
When the capture lacks a SYN, a connection is created from the first payload for that 4-tuple, so mid-stream captures are also analyzable.
Sequence gaps, retransmissions, and snaplen truncation do not change ownership: subsequent payloads for the same 4-tuple count toward the current connection.
The first byte is determined from the lowest-sequence payload; if the first payload packet has its payload bytes truncated by snaplen, mark it
truncated so later packet payloads are not misclassified as the first packet.
Standard library only; the pcap must be in classic format (QEMU filter-dump output).
"""
import argparse
import collections
import struct
import sys


class Packet:
    """Parsed TCP packet view; None from parse_tcp() means skip."""
    __slots__ = ("version", "src", "dst", "sport", "dport", "seq",
                 "flags", "payload", "data_len", "frame_truncated")

    def __init__(self, version, src, dst, sport, dport, seq, flags,
                 payload, data_len, frame_truncated):
        self.version = version
        self.src = src
        self.dst = dst
        self.sport = sport
        self.dport = dport
        self.seq = seq
        self.flags = flags
        self.payload = payload
        self.data_len = data_len
        self.frame_truncated = frame_truncated


def parse_l3(pkt, record_truncated):
    """Parse Ethernet/VLAN/IPv4/IPv6(+extension headers) down to TCP."""
    if len(pkt) < 14:
        return None
    etype = struct.unpack("!H", pkt[12:14])[0]
    l3 = 14
    # 802.1Q / 802.1ad VLAN tags
    vlan_count = 0
    while etype in (0x8100, 0x88A8, 0x9100):
        if len(pkt) < l3 + 4 or vlan_count >= 4:
            return None
        etype = struct.unpack("!H", pkt[l3 + 2:l3 + 4])[0]
        l3 += 4
        vlan_count += 1

    if etype == 0x0800:
        if len(pkt) < l3 + 20:
            return None
        if pkt[l3] >> 4 != 4:
            return None
        ihl = (pkt[l3] & 0xF) * 4
        if ihl < 20 or len(pkt) < l3 + ihl:
            return None
        if pkt[l3 + 9] != 6:                      # TCP only
            return None
        total = struct.unpack("!H", pkt[l3 + 2:l3 + 4])[0]
        if total < ihl:
            return None
        ip_end = l3 + total
        l4 = l3 + ihl
        l4_total_len = total - ihl
        version = 4
        src = pkt[l3 + 12:l3 + 16]
        dst = pkt[l3 + 16:l3 + 20]
    elif etype == 0x86DD:
        if len(pkt) < l3 + 40:
            return None
        if pkt[l3] >> 4 != 6:
            return None
        payload_len = struct.unpack("!H", pkt[l3 + 4:l3 + 6])[0]
        next_h = pkt[l3 + 6]
        src = pkt[l3 + 8:l3 + 24]
        dst = pkt[l3 + 24:l3 + 40]
        l4 = l3 + 40
        if payload_len:
            ip_end = l3 + 40 + payload_len
        else:
            # Jumbogram / unknown length: fall back to the captured length.
            ip_end = len(pkt)
        # Walk extension headers on demand until TCP (6).
        ext_count = 0
        while next_h != 6:
            ext_count += 1
            if ext_count > 16:
                return None
            if next_h in (0, 43, 60, 135):        # hop-by-hop/routing/dest/mobility
                if len(pkt) < l4 + 2 or l4 + 2 > ip_end:
                    return None
                ext_len = (pkt[l4 + 1] + 1) * 8
                if ext_len < 8 or l4 + ext_len > ip_end:
                    return None
                next_h = pkt[l4]
                l4 += ext_len
            elif next_h == 44:                    # fragment header
                if len(pkt) < l4 + 8 or l4 + 8 > ip_end:
                    return None
                frag = struct.unpack("!H", pkt[l4 + 2:l4 + 4])[0]
                offset = frag & 0xFFF8
                more = frag & 1
                next_h = pkt[l4]
                l4 += 8
                if offset != 0 or more:
                    return None                   # fragmented TCP payload
            elif next_h == 51:                    # authentication header
                if len(pkt) < l4 + 2 or l4 + 2 > ip_end:
                    return None
                ah_len = (pkt[l4 + 1] + 2) * 4
                if ah_len < 12 or l4 + ah_len > ip_end:
                    return None
                next_h = pkt[l4]
                l4 += ah_len
            else:
                # ESP (50) is encrypted, no-next-header (59) has no TCP,
                # and any other protocol is not TCP.
                return None
        if l4 > ip_end:
            return None
        l4_total_len = ip_end - l4
        version = 6
    else:
        return None
    return version, src, dst, l4, l4_total_len, ip_end


def parse_tcp(pkt, record_truncated):
    """Parse Ethernet + IPv4/IPv6 + (extension headers) + TCP.

    Returns a Packet or None. Never raises on short or malformed frames.
    """
    l3 = parse_l3(pkt, record_truncated)
    if l3 is None:
        return None
    version, src, dst, l4, l4_total_len, ip_end = l3
    if l4_total_len < 20 or len(pkt) < l4 + 20:
        return None                               # incomplete fixed TCP header
    sport, dport = struct.unpack("!HH", pkt[l4:l4 + 4])
    seq = struct.unpack("!I", pkt[l4 + 4:l4 + 8])[0]
    doff = (pkt[l4 + 12] >> 4) * 4
    flags = pkt[l4 + 13]
    if doff < 20 or doff > l4_total_len:
        return None
    data_len = l4_total_len - doff
    pstart = l4 + doff
    pend = min(len(pkt), pstart + data_len)
    payload = pkt[pstart:pend] if pend > pstart else b""
    frame_truncated = record_truncated or len(pkt) < ip_end
    return Packet(version, src, dst, sport, dport, seq, flags,
                  payload, data_len, frame_truncated)


def peek_tcp_dport(pkt):
    """Return the TCP destination port when the header is partially captured.

    Used for packets whose fixed TCP header is truncated or malformed: if
    the port is still readable, plaintext-port traffic must not be silently
    skipped just because the full packet could not be parsed.
    """
    l3 = parse_l3(pkt, True)
    if l3 is None:
        return None
    _, _, _, l4, l4_total_len, _ = l3
    if l4_total_len < 4 or len(pkt) < l4 + 4:
        return None
    return struct.unpack("!H", pkt[l4 + 2:l4 + 4])[0]


def flow_feed(flows, hits, patterns, tail_len, key, seq, data_len, payload):
    """Reassemble a unidirectional TCP flow by sequence number and match
    marker patterns across segment boundaries."""
    if not patterns or data_len <= 0:
        return
    st = flows.get(key)
    if st is None:
        st = {"next": None, "tail": b"", "pending": []}
        flows[key] = st
    if st["next"] is None:
        st["next"] = seq
    st["pending"].append((seq, data_len, payload))
    # Bound memory if capture got lost in the middle of a stream: realign
    # to the lowest pending segment rather than buffering forever.
    if len(st["pending"]) > 64:
        st["pending"].sort(key=lambda x: x[0])
        st["next"] = st["pending"][0][0]
        st["tail"] = b""
    while True:
        st["pending"].sort(key=lambda x: x[0])
        progressed = False
        for i, (s, dl, p) in enumerate(st["pending"]):
            if s > st["next"]:
                break
            st["pending"].pop(i)
            rel = st["next"] - s
            if rel >= dl:
                continue                      # fully retransmitted/overlapped
            avail = p[rel:] if rel < len(p) else b""
            old_tail = len(st["tail"])
            buf = st["tail"] + avail
            for marker, tag in patterns:
                pos = 0
                while True:
                    idx = buf.find(marker, pos)
                    if idx < 0:
                        break
                    if idx + len(marker) > old_tail:
                        hits[tag] += 1
                    pos = idx + 1
            st["tail"] = buf[-tail_len:] if tail_len else b""
            remaining = dl - rel
            if len(avail) < remaining:
                st["tail"] = b""              # unknown bytes follow a cut
            st["next"] += remaining
            progressed = True
            break
        if not progressed:
            break


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("pcap")
    ap.add_argument("--port", type=int, default=4422)
    ap.add_argument("--plain-port", type=int, default=4420)
    ap.add_argument("--secret")
    ap.add_argument("--psk")
    args = ap.parse_args()

    markers = {}
    if args.secret:
        markers[args.secret.encode()] = "dhhc-secret"
    if args.psk:
        markers[args.psk.encode()] = "psk-hex"
    patterns = list(markers.items())
    tail_len = max((len(m) for m in markers), default=1) - 1

    f = open(args.pcap, "rb")
    gh = f.read(24)
    if gh[:4] in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1"):
        endian = "<"
    elif gh[:4] in (b"\xa1\xb2\xc3\xd4", b"\xa1\xb2\x3c\x4d"):
        endian = ">"
    else:
        sys.exit("ERROR: not a classic pcap (QEMU filter-dump output)")

    conns = []                  # connection table in arrival order
    current = {}                # (version, src, dst, sport, dport) -> active connection
    flows = {}                  # marker reassembly per unidirectional flow
    syn_seen = {}               # flow key -> last SYN sequence number
    hits = collections.Counter()
    plain_pkts = 0
    packets = 0
    truncated = 0
    unclassified_truncated = 0
    while True:
        h = f.read(16)
        if len(h) < 16:
            break
        _, _, incl, orig = struct.unpack(endian + "IIII", h)
        pkt = f.read(incl)
        packets += 1
        record_truncated = incl < orig or len(pkt) < incl
        parsed = parse_tcp(pkt, record_truncated)
        if parsed is None:
            peek_port = peek_tcp_dport(pkt)
            if peek_port == args.plain_port:
                plain_pkts += 1
            if record_truncated:
                truncated += 1
                if peek_port is None:
                    unclassified_truncated += 1
            continue
        if parsed.frame_truncated:
            truncated += 1
        if parsed.dport == args.plain_port:
            plain_pkts += 1

        flow_key = (parsed.version, parsed.src, parsed.dst,
                    parsed.sport, parsed.dport)
        if parsed.flags & 0x02 and not parsed.flags & 0x10:
            if syn_seen.get(flow_key) != parsed.seq:
                syn_seen[flow_key] = parsed.seq
                if patterns:
                    # Data after a SYN starts at sequence number syn+1;
                    # anchoring there lets out-of-order segments wait for
                    # their predecessor.
                    flows[flow_key] = {
                        "next": (parsed.seq + 1) & 0xFFFFFFFF,
                        "tail": b"",
                        "pending": [],
                    }
                else:
                    flows.pop(flow_key, None)
        flow_feed(flows, hits, patterns, tail_len, flow_key, parsed.seq,
                  parsed.data_len, parsed.payload)

        if parsed.dport != args.port:
            continue
        key = flow_key
        if parsed.flags & 0x02 and not parsed.flags & 0x10:  # client SYN
            conn = current.get(key)
            if conn is None or conn["syn"] != parsed.seq:   # new seq = port reuse
                conn = {"sport": parsed.sport, "first_seq": None,
                        "first": None, "first_lost": False,
                        "bytes": 0, "syn": parsed.seq}
                conns.append(conn)
                current[key] = conn
        else:
            conn = current.get(key)
            if conn is None:                     # mid-capture without the SYN
                conn = {"sport": parsed.sport, "first_seq": None,
                        "first": None, "first_lost": False,
                        "bytes": 0, "syn": None}
                conns.append(conn)
                current[key] = conn
        if parsed.data_len > 0:
            conn["bytes"] += parsed.data_len
            seq = parsed.seq
            if conn["first_seq"] is None or seq < conn["first_seq"]:
                conn["first_seq"] = seq
                if parsed.payload:
                    conn["first"] = parsed.payload[0]
                    conn["first_lost"] = False
                else:
                    conn["first"] = None
                    conn["first_lost"] = True
            elif seq == conn["first_seq"]:
                if conn["first_lost"] and parsed.payload:
                    conn["first"] = parsed.payload[0]
                    conn["first_lost"] = False

    print(f"packets={packets} client_connections_to_{args.port}={len(conns)}")
    for i, c in enumerate(conns, 1):
        if c["first"] is not None:
            first = f"0x{c['first']:02x}"
        elif c["first_lost"]:
            first = "truncated"
        else:
            first = "none"
        print(f"  conn{i}: sport={c['sport']} first={first} bytes={c['bytes']}")
    firsts = sorted({c["first"] for c in conns if c["first"] is not None})
    no_payload = any(c["first"] is None and not c["first_lost"] for c in conns)
    lost_first = any(c["first_lost"] for c in conns)
    ok_tls = (bool(conns) and not no_payload and not lost_first
              and all(b == 0x16 for b in firsts))
    shown_list = [f"0x{b:02x}" for b in firsts]
    if lost_first:
        shown_list.append("truncated")
    if no_payload:
        shown_list.append("none")
    shown = ",".join(shown_list) or "none"
    print("first_bytes=" + shown,
          "->", "ALL_TLS_HANDSHAKE" if ok_tls else "NON_TLS_STREAM_PRESENT")
    print("plaintext_markers=" + (str(dict(hits)) if hits else "none")
          + (" (partial: truncated packets)" if truncated else ""))
    print(f"packets_to_{args.plain_port}={plain_pkts} truncated_packets={truncated}"
          f" unclassified_truncated={unclassified_truncated}")
    sys.exit(0 if ok_tls and not hits and plain_pkts == 0
             and unclassified_truncated == 0 else 1)


if __name__ == "__main__":
    main()
