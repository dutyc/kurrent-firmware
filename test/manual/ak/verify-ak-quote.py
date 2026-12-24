#!/usr/bin/env python3
"""Verify a TPM attestation log captured by test/manual/ak/ak-test.ipxe.

Reads the serial log, extracts ak-public / ak-name / ak-type / quote /
quote-sig, and checks the quotation the same way the control plane
does: TPMS_ATTEST structure, extraData == nonce, PCR 0/2/4/7 SHA-256
selection, and the AK signature.  Optionally compares the PCR digest
with a baseline digest.

It also checks the endorsement key fingerprints: ek-public-fingerprint
must be present as 64 lowercase hex digits; ek-cert-fingerprint, when
present, must have the same shape, and --expect-ek-cert / --no-ek-cert
enforce whether the EK certificate fingerprint is expected.

With --no-tpm the log comes from a boot without a TPM: every command
must report failure, no command output fields may be present, and the
script must reach AK-TEST-DONE (it did not hang).

This is a stand-alone check for boot-time acceptance; the authoritative
implementation is the control plane's attestation module.

Usage:
  python3 test/manual/ak/verify-ak-quote.py LOG NONCE [--baseline HEX]
      [--expect-ek-cert | --no-ek-cert]
      [--expect-ak-type ecc_p256|rsa2048]
  python3 test/manual/ak/verify-ak-quote.py --no-tpm LOG

Output: one "OK ..." or "FAIL ..." line per check; exit status 1 on the
first failure.
"""
import re
import sys

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.serialization import load_der_public_key

MAGIC = 0xFF544347
TYPE_QUOTE = 0x8018
ALG_SHA256 = 0x000B
PCR_BITMAP = bytes([0x95, 0x00, 0x00])


class Fail(Exception):
    pass


def field(log, name):
    m = re.search(r"^%s: (\S*)\r?$" % re.escape(name), log, re.M)
    if not m:
        raise Fail("missing %s in log" % name)
    return m.group(1)


def optional_field(log, name):
    m = re.search(r"^%s: (\S*)\r?$" % re.escape(name), log, re.M)
    return m.group(1) if m else None


def verify_ek(log, expect_cert):
    ek_pub = optional_field(log, "ek-public-fingerprint")
    if ek_pub is None:
        raise Fail("missing ek-public-fingerprint in log")
    if not re.fullmatch(r"[0-9a-f]{64}", ek_pub):
        raise Fail("ek-public-fingerprint is not 64 lowercase hex digits")
    if "EKPUB-FAILED" in log:
        raise Fail("ekpub reported failure")
    print("OK   ek-public-fingerprint %s" % ek_pub)
    ek_cert = optional_field(log, "ek-cert-fingerprint")
    if ek_cert is not None and not re.fullmatch(r"[0-9a-f]{64}", ek_cert):
        raise Fail("ek-cert-fingerprint is not 64 lowercase hex digits")
    if expect_cert is True and ek_cert is None:
        raise Fail("expected ek-cert-fingerprint in log")
    if expect_cert is False and ek_cert is not None:
        raise Fail("unexpected ek-cert-fingerprint in log")
    if ek_cert is None:
        print("OK   ek-cert-fingerprint absent")
    else:
        print("OK   ek-cert-fingerprint %s" % ek_cert)


def verify_no_tpm(log):
    for marker in ("AKGEN-FAILED", "AKPUB-FAILED", "EKPUB-FAILED",
                   "QUOTE-FAILED"):
        if marker not in log:
            raise Fail("missing %s marker" % marker)
    if "=== AK-TEST-DONE ===" not in log.replace("\r", ""):
        raise Fail("script did not reach AK-TEST-DONE")
    for name in ("ak-public", "ak-name", "ak-type",
                 "ek-public-fingerprint", "ek-cert-fingerprint",
                 "quote", "quote-sig"):
        if optional_field(log, name) is not None:
            raise Fail("%s present without a TPM" % name)
    print("OK   no-TPM failures reported and script completed")


class Reader:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def take(self, n):
        if self.pos + n > len(self.data):
            raise Fail("truncated TPMS_ATTEST")
        out = self.data[self.pos:self.pos + n]
        self.pos += n
        return out

    def u16(self):
        return int.from_bytes(self.take(2), "big")

    def u32(self):
        return int.from_bytes(self.take(4), "big")

    def u64(self):
        return int.from_bytes(self.take(8), "big")

    def tpm2b(self):
        return self.take(self.u16())


def parse_quote(blob):
    r = Reader(blob)
    if r.u32() != MAGIC:
        raise Fail("bad TPMS_ATTEST magic")
    if r.u16() != TYPE_QUOTE:
        raise Fail("bad TPMS_ATTEST type")
    signer = r.tpm2b()
    extra = r.tpm2b()
    clock = r.take(17)
    fw = r.u64()
    count = r.u32()
    if count != 1:
        raise Fail("expected one PCR selection, got %d" % count)
    if r.u16() != ALG_SHA256:
        raise Fail("PCR selection is not SHA-256")
    size = r.take(1)[0]
    select = r.take(size)
    if select != PCR_BITMAP:
        raise Fail("PCR selection bitmap is %s, expected %s"
                   % (select.hex(), PCR_BITMAP.hex()))
    digest = r.tpm2b()
    if len(digest) != 32:
        raise Fail("PCR digest length %d" % len(digest))
    if r.pos != len(blob):
        raise Fail("trailing bytes in TPMS_ATTEST")
    return {"signer": signer, "extra": extra, "pcr_digest": digest}


def verify(log, nonce, baseline, expect_type=None):
    ak_public = field(log, "ak-public")
    ak_name = field(log, "ak-name")
    ak_type = field(log, "ak-type")
    quote = bytes.fromhex(field(log, "quote"))
    signature = bytes.fromhex(field(log, "quote-sig"))

    if len(ak_name) != 68 or not ak_name.startswith("000b"):
        raise Fail("ak-name is not a 68-hex SHA-256 TPM2B_NAME")
    if expect_type is not None and ak_type != expect_type:
        raise Fail("ak-type is %s, expected %s" % (ak_type, expect_type))
    print("OK   ak-name %s (ak-type %s)" % (ak_name, ak_type))

    parsed = parse_quote(quote)
    print("OK   TPMS_ATTEST: PCR 0/2/4/7 SHA-256, digest %s"
          % parsed["pcr_digest"].hex())

    if parsed["extra"] != nonce.encode():
        raise Fail("extraData does not match the nonce")
    print("OK   extraData == nonce (%d ASCII bytes)" % len(nonce))

    key = load_der_public_key(bytes.fromhex(ak_public))
    if ak_type == "ecc_p256":
        if not isinstance(key, ec.EllipticCurvePublicKey):
            raise Fail("ak-type says ecc_p256 but the key is not ECDSA")
        key.verify(signature, quote, ec.ECDSA(hashes.SHA256()))
    elif ak_type == "rsa2048":
        if not isinstance(key, rsa.RSAPublicKey):
            raise Fail("ak-type says rsa2048 but the key is not RSA")
        key.verify(signature, quote, padding.PKCS1v15(), hashes.SHA256())
    else:
        raise Fail("unknown ak-type %s" % ak_type)
    print("OK   signature over the TPMS_ATTEST bytes")

    if baseline is not None:
        if parsed["pcr_digest"].hex().lower() == baseline.lower():
            print("OK   PCR digest matches the baseline")
        else:
            raise Fail("PCR digest %s differs from baseline %s"
                       % (parsed["pcr_digest"].hex(), baseline))
    return parsed["pcr_digest"].hex()


def main():
    args = sys.argv[1:]
    baseline = None
    expect_cert = None
    expect_type = None
    no_tpm = False
    if "--baseline" in args:
        i = args.index("--baseline")
        baseline = args[i + 1]
        del args[i:i + 2]
    if "--expect-ek-cert" in args:
        expect_cert = True
        args.remove("--expect-ek-cert")
    if "--no-ek-cert" in args:
        if expect_cert is True:
            sys.exit("--expect-ek-cert and --no-ek-cert are exclusive")
        expect_cert = False
        args.remove("--no-ek-cert")
    if "--expect-ak-type" in args:
        i = args.index("--expect-ak-type")
        expect_type = args[i + 1]
        if expect_type not in ("ecc_p256", "rsa2048"):
            sys.exit("--expect-ak-type must be ecc_p256 or rsa2048")
        del args[i:i + 2]
    if "--no-tpm" in args:
        no_tpm = True
        args.remove("--no-tpm")
    if no_tpm:
        if len(args) != 1:
            sys.exit(__doc__)
        log = open(args[0], "rb").read().decode("utf-8", "replace")
        try:
            verify_no_tpm(log)
        except Fail as exc:
            print("FAIL %s" % exc)
            sys.exit(1)
        return
    if len(args) != 2:
        sys.exit(__doc__)
    log = open(args[0], "rb").read().decode("utf-8", "replace")
    try:
        digest = verify(log, args[1], baseline, expect_type)
        verify_ek(log, expect_cert)
    except Fail as exc:
        print("FAIL %s" % exc)
        sys.exit(1)
    print("digest=%s" % digest)


if __name__ == "__main__":
    main()
