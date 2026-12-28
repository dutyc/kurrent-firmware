#!/usr/bin/env python3
"""Regression tests for test/shared/pcap-flows.py.

The analyzer must aggregate by TCP connection (SYN start, tuple reuse aware),
must not treat mid-stream records after a sequence gap as a new flow, must
parse IPv6 (including on-demand extension headers), must survive truncated or
malformed frames, and must detect credentials split across TCP segments.
Fixtures are generated in a temporary directory; no real capture is needed.

Run directly:  python3 test/shared/test_pcap_flows.py
Mutation check: PCAP_FLOWS=/tmp/old-pcap-flows.py python3 test/shared/test_pcap_flows.py
"""
import os
import socket
import struct
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.environ.get("PCAP_FLOWS", os.path.join(HERE, "pcap-flows.py"))
PORT = 4422
CLIENT = "10.0.0.2"
TARGET = "10.0.0.1"
CLIENT6 = "2001:db8::2"
TARGET6 = "2001:db8::1"


def ip_bytes(addr):
    return bytes(int(x) for x in addr.split("."))


def eth_header(ethertype):
    return (b"\x02\x00\x00\x00\x00\x02" + b"\x02\x00\x00\x00\x00\x01"
            + struct.pack("!H", ethertype))


def tcp_header(sport, seq, flags, dport=PORT, options=b""):
    return struct.pack(
        "!HHIIBBHHH",
        sport, dport, seq, 0, ((20 + len(options)) // 4) << 4, flags,
        65535, 0, 0,
    ) + options


def tcp_packet(sport, seq, flags, payload=b"", dport=PORT,
               ip_options=b"", tcp_options=b""):
    eth = eth_header(0x0800)
    tcp = tcp_header(sport, seq, flags, dport=dport, options=tcp_options)
    ihl = 5 + len(ip_options) // 4
    total = ihl * 4 + len(tcp) + len(payload)
    ip = struct.pack(
        "!BBHHHBBH4s4s",
        0x40 | ihl, 0, total, 0, 0x4000, 64, 6, 0,
        ip_bytes(CLIENT), ip_bytes(TARGET),
    ) + ip_options
    return eth + ip + tcp + payload


def ipv6_packet(sport, seq, flags, payload=b"", dport=PORT,
                first_next=6, ext=b"", tcp_options=b"",
                src=CLIENT6, dst=TARGET6):
    eth = eth_header(0x86DD)
    tcp = tcp_header(sport, seq, flags, dport=dport, options=tcp_options)
    payload_len = len(ext) + len(tcp) + len(payload)
    ip6 = struct.pack(
        "!IHBB16s16s",
        0x60000000, payload_len, first_next, 64,
        socket.inet_pton(socket.AF_INET6, src),
        socket.inet_pton(socket.AF_INET6, dst),
    )
    return eth + ip6 + ext + tcp + payload


def ipv6_hbh_ext(next_header=60):
    # hop-by-hop: next header, hdr ext len = 0 (8 bytes total), pad options
    return bytes([next_header, 0]) + b"\x00" * 6


def ipv6_dest_ext(next_header=6):
    return bytes([next_header, 0]) + b"\x01" * 6


def write_pcap(path, records):
    """records: list of (packet_bytes, incl_len_or_None)."""
    with open(path, "wb") as f:
        f.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1))
        ts = 1
        for pkt, incl in records:
            if incl is None:
                incl = len(pkt)
            f.write(struct.pack("<IIII", ts, 0, incl, len(pkt)))
            f.write(pkt[:incl])
            ts += 1


def run_tool(path, *extra):
    return subprocess.run(
        [sys.executable, TOOL, path, "--port", str(PORT), *extra],
        capture_output=True, text=True,
    )


class PcapFlowsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def pcap(self, name, records):
        path = os.path.join(self.tmp.name, name)
        write_pcap(path, records)
        return path

    def test_gap_and_appdata_stay_one_tls_connection(self):
        path = self.pcap("gap.pcap", [
            (tcp_packet(40000, 1000, 0x02), None),
            (tcp_packet(40000, 1001, 0x18, b"\x16" + b"\x03\x03" + b"A" * 97), None),
            (tcp_packet(40000, 9000, 0x18, b"\x17" + b"B" * 49), None),
            (tcp_packet(40000, 9100, 0x18, b"\x30" + b"C" * 9), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)
        self.assertIn("conn1: sport=40000 first=0x16", r.stdout)
        self.assertIn("ALL_TLS_HANDSHAKE", r.stdout)

    def test_plaintext_first_payload_fails(self):
        path = self.pcap("plain.pcap", [
            (tcp_packet(40001, 1000, 0x02), None),
            (tcp_packet(40001, 1001, 0x18, b"\x17" + b"D" * 31), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 1)
        self.assertIn("NON_TLS_STREAM_PRESENT", r.stdout)
        self.assertIn("conn1: sport=40001 first=0x17", r.stdout)

    def test_tuple_reuse_with_new_syn_is_a_new_connection(self):
        path = self.pcap("reuse.pcap", [
            (tcp_packet(40002, 1000, 0x02), None),
            (tcp_packet(40002, 1001, 0x18, b"\x16" + b"E" * 63), None),
            (tcp_packet(40002, 7000, 0x02), None),
            (tcp_packet(40002, 7001, 0x18, b"\x16" + b"F" * 63), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=2", r.stdout)
        self.assertIn("conn1: sport=40002 first=0x16", r.stdout)
        self.assertIn("conn2: sport=40002 first=0x16", r.stdout)

    def test_retransmitted_syn_does_not_split(self):
        path = self.pcap("syn-retx.pcap", [
            (tcp_packet(40003, 1000, 0x02), None),
            (tcp_packet(40003, 1000, 0x02), None),
            (tcp_packet(40003, 1001, 0x18, b"\x16" + b"G" * 63), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)

    def test_truncated_first_payload_is_not_mistaken_for_next_packet(self):
        full = tcp_packet(40004, 1001, 0x18, b"\x16" + b"H" * 99)
        header_only = len(full) - 100          # IP/TCP headers, payload cut
        path = self.pcap("truncated-first.pcap", [
            (tcp_packet(40004, 1000, 0x02), None),
            (full, header_only),
            (tcp_packet(40004, 1101, 0x18, b"\x16" + b"I" * 63), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 1)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)
        self.assertIn("truncated_packets=1", r.stdout)
        self.assertIn("conn1: sport=40004 first=truncated", r.stdout)
        self.assertIn("NON_TLS_STREAM_PRESENT", r.stdout)

    def test_truncated_non_first_payload_keeps_first_byte(self):
        cut = tcp_packet(40010, 1065, 0x18, b"\x17" + b"Y" * 63)
        path = self.pcap("truncated-later.pcap", [
            (tcp_packet(40010, 1000, 0x02), None),
            (tcp_packet(40010, 1001, 0x18, b"\x16" + b"Z" * 63), None),
            (cut, len(cut) - 64),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("conn1: sport=40010 first=0x16", r.stdout)
        self.assertIn("truncated_packets=1", r.stdout)

    def test_mid_capture_without_syn_is_analyzed(self):
        ok = self.pcap("nosyn.pcap", [
            (tcp_packet(40005, 5000, 0x18, b"\x16" + b"J" * 63), None),
        ])
        r = run_tool(ok)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)

        bad = self.pcap("nosyn-plain.pcap", [
            (tcp_packet(40006, 5000, 0x18, b"\x17" + b"K" * 63), None),
        ])
        r = run_tool(bad)
        self.assertEqual(r.returncode, 1)
        self.assertIn("NON_TLS_STREAM_PRESENT", r.stdout)

    def test_marker_and_plaintext_port_criteria(self):
        secret = "DHHC-1:01:test-only-placeholder"
        path = self.pcap("markers.pcap", [
            (tcp_packet(40007, 1000, 0x02), None),
            (tcp_packet(40007, 1001, 0x18, b"\x16" + b"L" * 63), None),
            (tcp_packet(40008, 1, 0x18, secret.encode()),
             None),
            (tcp_packet(40009, 1, 0x18, b"nvme", dport=4420), None),
        ])
        r = run_tool(path, "--secret", secret)
        self.assertEqual(r.returncode, 1)
        self.assertIn("dhhc-secret", r.stdout)
        self.assertIn("packets_to_4420=1", r.stdout)

    def test_secret_split_across_tcp_segments_is_detected(self):
        secret = "DHHC-1:01:split-across-segments-fake-tests"
        head = b"\x16" + b"M" * 15
        chunks = [secret[:7].encode(), secret[7:19].encode(),
                  secret[19:].encode()]
        records = [
            (tcp_packet(40011, 1000, 0x02), None),
            (tcp_packet(40011, 1001, 0x18, head), None),
        ]
        seq = 1001 + len(head)
        for chunk in chunks:
            records.append((tcp_packet(40011, seq, 0x18, chunk), None))
            seq += len(chunk)
        r = run_tool(self.pcap("split.pcap", records), "--secret", secret)
        self.assertEqual(r.returncode, 1)
        self.assertIn("conn1: sport=40011 first=0x16", r.stdout)
        self.assertIn("dhhc-secret", r.stdout)

    def test_secret_split_across_out_of_order_segments_is_detected(self):
        secret = "DHHC-1:01:out-of-order-fake-test-secret"
        head = b"\x16" + b"T" * 15
        c1, c2 = secret[:10].encode(), secret[10:].encode()
        seq_head = 1001
        seq_c1 = seq_head + len(head)
        seq_c2 = seq_c1 + len(c1)
        path = self.pcap("split-ooo.pcap", [
            (tcp_packet(40012, 1000, 0x02), None),
            (tcp_packet(40012, seq_head, 0x18, head), None),
            (tcp_packet(40012, seq_c2, 0x18, c2), None),
            (tcp_packet(40012, seq_c1, 0x18, c1), None),
        ])
        r = run_tool(path, "--secret", secret)
        self.assertEqual(r.returncode, 1)
        self.assertIn("dhhc-secret", r.stdout)

    def test_ipv6_basic_and_extension_headers(self):
        path = self.pcap("ipv6.pcap", [
            (ipv6_packet(40020, 1000, 0x02), None),
            (ipv6_packet(40020, 1001, 0x18, b"\x16" + b"N" * 63), None),
            (ipv6_packet(40021, 2000, 0x02), None),
            (ipv6_packet(40021, 2001, 0x18, b"\x16" + b"O" * 63,
                         first_next=0,
                         ext=ipv6_hbh_ext(60) + ipv6_dest_ext(6)), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=2", r.stdout)
        self.assertIn("conn1: sport=40020 first=0x16", r.stdout)
        self.assertIn("conn2: sport=40021 first=0x16", r.stdout)
        self.assertIn("ALL_TLS_HANDSHAKE", r.stdout)

    def test_ipv6_fragment_is_skipped_without_crash(self):
        frag_more = struct.pack("!BBHI", 6, 0, 1, 0x1234)
        path = self.pcap("ipv6-frag.pcap", [
            (ipv6_packet(40022, 1000, 0x02), None),
            (ipv6_packet(40022, 1001, 0x18, b"\x16" + b"P" * 63), None),
            (ipv6_packet(40022, 1065, 0x18, b"\x17Q" * 32,
                         first_next=44, ext=frag_more), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)
        self.assertIn("conn1: sport=40022 first=0x16", r.stdout)

    def test_ipv4_and_tcp_options_are_parsed(self):
        path = self.pcap("options.pcap", [
            (tcp_packet(40023, 1000, 0x02, ip_options=b"\x01\x01\x01\x01"), None),
            (tcp_packet(40023, 1001, 0x18, b"\x16" + b"R" * 63,
                        ip_options=b"\x01\x01\x01\x01",
                        tcp_options=b"\x01\x01\x01\x01"), None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("conn1: sport=40023 first=0x16", r.stdout)

    def test_truncated_plain_port_header_is_counted(self):
        pkt = tcp_packet(40030, 1001, 0x18, b"nvme", dport=4420)
        cut = len(pkt) - 6                        # TCP ports retained, header cut
        path = self.pcap("truncated-plain.pcap", [
            (tcp_packet(40029, 1000, 0x02), None),
            (tcp_packet(40029, 1001, 0x18, b"\x16" + b"T" * 63), None),
            (pkt, cut),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("packets_to_4420=1", r.stdout)

    def test_unclassified_truncated_frame_fails(self):
        pkt = tcp_packet(40031, 1001, 0x18, b"\x16" + b"U" * 63)
        cut = 20                                  # Ethernet header only; no ports
        path = self.pcap("truncated-unknown.pcap", [
            (tcp_packet(40031, 1000, 0x02), None),
            (tcp_packet(40031, 1001, 0x18, b"\x16" + b"V" * 63), None),
            (pkt, cut),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("unclassified_truncated=1", r.stdout)

    def test_short_malformed_and_incomplete_headers_do_not_crash(self):
        full = tcp_packet(40024, 1001, 0x18, b"\x16" + b"S" * 63)
        cut_tcp_header = len(full) - 64 - 8      # ends inside the TCP header
        path = self.pcap("malformed.pcap", [
            (b"", None),
            (b"\x00" * 5, None),
            (eth_header(0x0806) + b"\x00" * 28, None),
            (eth_header(0x0800) + b"\x40" * 10, None),
            (full, cut_tcp_header),
            (tcp_packet(40024, 1000, 0x02), None),
            (full, None),
        ])
        r = run_tool(path)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        self.assertIn(f"client_connections_to_{PORT}=1", r.stdout)
        self.assertIn("conn1: sport=40024 first=0x16", r.stdout)


if __name__ == "__main__":
    unittest.main()
