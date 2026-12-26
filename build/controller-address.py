#!/usr/bin/env python3
"""Normalize and validate controller IP literals shared by build and verify."""

import ipaddress
import sys


def normalize(raw):
    if any(ch in raw for ch in "/%[]"):
        raise ValueError("must be a bare IP literal")
    try:
        addr = ipaddress.ip_address(raw)
    except ValueError as exc:
        raise ValueError(f"is not a valid IP address literal ({exc})") from exc
    if isinstance(addr, ipaddress.IPv6Address):
        if addr.ipv4_mapped is not None:
            raise ValueError("must not be an IPv4-mapped IPv6 address")
        if addr.scope_id is not None:
            raise ValueError("must not include an IPv6 zone id")
    if addr.is_link_local:
        raise ValueError("must not be link-local")
    if addr.is_unspecified:
        raise ValueError("must not be unspecified")
    if addr.is_multicast:
        raise ValueError("must not be multicast")
    if addr.is_loopback:
        raise ValueError("must not be loopback")
    if addr.version == 4 and str(addr) == "255.255.255.255":
        raise ValueError("must not be broadcast")
    host = f"[{addr}]" if addr.version == 6 else str(addr)
    return str(addr), host


def main(argv):
    if len(argv) == 3 and argv[1] == "build":
        raw = argv[2]
        try:
            normalized, host = normalize(raw)
        except ValueError as exc:
            print(f"CONTROLLER_IP {exc}: {raw}", file=sys.stderr)
            return 1
        print(f"{normalized} {host}")
        return 0
    if len(argv) == 4 and argv[1] == "verify":
        controller, controller_url_host = argv[2:]
        try:
            normalized, host = normalize(controller)
        except ValueError as exc:
            print(f"controller {exc}: {controller!r}", file=sys.stderr)
            return 1
        if controller != normalized:
            print(
                f"controller must be normalized: {controller!r} != {normalized!r}",
                file=sys.stderr,
            )
            return 1
        if controller_url_host != host:
            print(
                "controller_url_host is inconsistent with controller: "
                f"{controller_url_host!r} != {host!r}",
                file=sys.stderr,
            )
            return 1
        return 0
    print(
        "usage: controller-address.py build <ip> | "
        "verify <controller> <controller_url_host>",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
