#!/usr/bin/env bash
# Behavioral regressions for the boot-chain scripts and Secure Boot assets:
#   - boot script success paths and on-demand DHCPv6 option 59 fallback
#   - alternate controller retry after concurrent family initialization
#   - data-plane URI host derivation and fail-closed menu validation
#   - atomic component download cache handling
#   - Secure Boot component validation before embedding and during verification
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/test-boot-chain.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

python3 - "$ROOT" "$TMP" <<'PY'
import base64
import hashlib
import ipaddress
import pathlib
import re
import subprocess
import sys
import os

ROOT = pathlib.Path(sys.argv[1])
TMP = pathlib.Path(sys.argv[2])
fail = 0


def pass_(msg):
    print(f"PASS: {msg}")


def bad(msg, detail=""):
    global fail
    fail = 1
    print(f"FAIL: {msg}", file=sys.stderr)
    if detail:
        print(detail, file=sys.stderr)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


class Jump(Exception):
    def __init__(self, label):
        self.label = label


class StopResult(Exception):
    def __init__(self, kind, rc=0):
        self.kind = kind
        self.rc = rc


def inet_value_ok(value, version):
    if not value or any(ch in value for ch in "[]/%"):
        return False
    try:
        addr = ipaddress.ip_address(value)
    except ValueError:
        return False
    return addr.version == version


class Interp:
    """Small iPXE script interpreter for the command subset used here."""

    TYPES = ("uristring", "string", "hexraw", "base64", "ipv4", "ipv6")

    def __init__(self, lines, variables=None, hooks=None):
        self.lines = lines
        self.vars = variables if variables is not None else {}
        self.hooks = hooks or {}
        self.ifconf_calls = []
        self.ifopen_calls = 0
        self.chain_urls = []
        self.sanboot_paths = []
        self.actions = []
        self.labels = {}
        for index, raw in enumerate(lines):
            stripped = raw.strip()
            if stripped.startswith(":"):
                name = stripped[1:].split()[0] if stripped[1:].split() else ""
                if name:
                    self.labels[name] = index

    def expand(self, token):
        pattern = re.compile(r"\$\{([^}]*)\}")

        def repl(match):
            name = match.group(1)
            if name in self.vars:
                return self.vars[name]
            if ":" in name:
                base, typ = name.rsplit(":", 1)
                if typ in self.TYPES and base in self.vars:
                    value = self.vars[base]
                    if typ == "uristring":
                        from urllib.parse import quote
                        return quote(value, safe="")
                    return value
            return ""

        return pattern.sub(repl, token)

    def run(self, start=None, max_steps=4000):
        pc = 0
        if start is not None:
            if start not in self.labels:
                raise RuntimeError(f"missing start label :{start}")
            pc = self.labels[start]
        steps = 0
        while pc < len(self.lines):
            steps += 1
            if steps > max_steps:
                raise RuntimeError("script exceeded step limit")
            cmdline = self.lines[pc].strip()
            pc += 1
            if not cmdline or cmdline.startswith("#") or cmdline.startswith(":"):
                continue
            try:
                rc = self.exec_line(cmdline)
            except Jump as jump:
                if jump.label not in self.labels:
                    raise RuntimeError(f"missing label :{jump.label}")
                pc = self.labels[jump.label]
                continue
            except StopResult as stop:
                return stop
            if rc != 0:
                return StopResult("failed", rc)
        return StopResult("end", 0)

    def exec_line(self, cmdline):
        raw_tokens = cmdline.split()
        commands = []
        current = []
        for token in raw_tokens:
            if token.startswith("#"):
                break
            if token in ("&&", "||", ";"):
                commands.append((current, token))
                current = []
            else:
                current.append(token)
        commands.append((current, None))

        rc = 0
        process = True
        for argv_raw, sep in commands:
            if process:
                argv = [self.expand(token) for token in argv_raw]
                rc = self.exec_cmd(argv)
            if sep is None:
                break
            if sep == "&&":
                process = rc == 0
            elif sep == "||":
                process = rc != 0
            else:
                process = True
        return rc

    def exec_cmd(self, argv):
        if not argv or not argv[0]:
            return 0
        cmd = argv[0]
        args = argv[1:]
        if cmd == "set":
            if not args:
                return 1
            name = args[0]
            value = " ".join(args[1:])
            if ":" in name:
                base, typ = name.rsplit(":", 1)
                if typ in ("ipv4", "ipv6"):
                    if not value:
                        self.vars.pop(base, None)
                        return 0
                    version = 4 if typ == "ipv4" else 6
                    if not inet_value_ok(value, version):
                        return 1
                    self.vars[base] = value
                    return 0
            if value == "":
                self.vars.pop(name, None)
            else:
                self.vars[name] = value
            return 0
        if cmd == "isset":
            return 0 if (args and args[0]) else 1
        if cmd == "iseq":
            return 0 if len(args) >= 2 and args[0] == args[1] else 1
        if cmd == "goto":
            if not args:
                return 1
            raise Jump(args[0])
        if cmd == "echo":
            self.actions.append(("echo", " ".join(args)))
            return 0
        if cmd == "ifconf":
            kind = "any" if "--any" in args else (
                args[args.index("-c") + 1] if "-c" in args else "default")
            self.ifconf_calls.append(kind)
            hook = self.hooks.get("ifconf")
            rc = hook(self, kind, args) if hook else 0
            if rc != 0:
                self.closed = True
            return rc
        if cmd == "ifopen":
            self.ifopen_calls += 1
            self.closed = False
            hook = self.hooks.get("ifopen")
            return hook(self, args) if hook else 0
        if cmd == "chain":
            if not args:
                return 1
            url = args[-1]
            self.chain_urls.append(url)
            hook = self.hooks.get("chain")
            return hook(self, url) if hook else 0
        if cmd == "akgen":
            hook = self.hooks.get("akgen")
            return hook(self, args) if hook else 0
        if cmd == "akpub":
            hook = self.hooks.get("akpub")
            if hook:
                return hook(self, args)
            self.vars.setdefault("sb", "0")
            self.vars.setdefault("ak-public", "FAKEAK")
            self.vars.setdefault("ak-name", "fake-ak")
            self.vars.setdefault("ak-type", "ecdsa-sha256-p256")
            return 0
        if cmd == "ekpub":
            hook = self.hooks.get("ekpub")
            if hook:
                return hook(self, args)
            self.vars.setdefault("ek-public-fingerprint", "FAKEEK")
            return 0
        if cmd == "quote":
            hook = self.hooks.get("quote")
            if hook:
                return hook(self, args)
            self.vars.setdefault("quote", "FAKEQUOTE")
            self.vars.setdefault("quote-sig", "FAKESIG")
            return 0
        if cmd == "sanboot":
            path = " ".join(args)
            self.sanboot_paths.append(path)
            hook = self.hooks.get("sanboot")
            rc = hook(self, path) if hook else 0
            if rc == 0:
                raise StopResult("sanboot", 0)
            return rc
        if cmd in ("menu", "item"):
            return 0
        if cmd == "choose":
            hook = self.hooks.get("choose")
            if hook:
                return hook(self, args)
            if "selected" in args:
                self.vars["selected"] = "boot-os"
            return 0
        if cmd == "exit":
            code = 0
            if args and args[0].isdigit():
                code = int(args[0])
            raise StopResult("exit", code)
        if cmd == "shell":
            raise StopResult("shell", 0)
        if cmd == "reboot":
            raise StopResult("reboot", 0)
        raise RuntimeError(f"unsupported iPXE command in test interpreter: {cmd}")


def read_script(rel):
    return (ROOT / rel).read_text().splitlines()


def base_auto_vars():
    return {
        "netX/mac": "00:11:22:33:44:55",
        "netX.dhcpv6/bootfile-host": "",
        "next-server": "",
        "ip": "",
        "ip6": "",
    }


def run_auto(script_rel, scenario):
    hooks = {
        "ifconf": scenario["ifconf"],
        "chain": scenario["chain"],
    }
    interp = Interp(read_script(script_rel), base_auto_vars(), hooks)
    return interp, interp.run()


# [1] Non-Secure-Boot auto scripts: primary path and on-demand option 59.
for script_rel in ("embed/auto.ipxe", "embed/auto-noshell.ipxe"):
    fail_kind = "shell" if "noshell" not in script_rel else "reboot"
    name = pathlib.Path(script_rel).name

    def primary_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            interp.vars["next-server"] = "192.0.2.10"
            return 0
        return 1

    interp, stop = run_auto(script_rel, {
        "ifconf": primary_ifconf,
        "chain": lambda interp, url: 0,
    })
    if (stop.kind == "exit" and stop.rc == 0 and
            interp.ifconf_calls == ["any"] and
            interp.chain_urls == ["tftp://192.0.2.10/boot.ipxe"]):
        pass_(f"{name} keeps the next-server primary path")
    else:
        bad(f"{name} primary path regressed (stop={stop.kind}/{stop.rc}, "
            f"ifconf={interp.ifconf_calls}, chains={interp.chain_urls})")

    def fallback_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            interp.vars["next-server"] = "192.0.2.10"
            return 0
        if kind == "ipv6":
            interp.vars["netX.dhcpv6/bootfile-host"] = "2001:db8::1"
            interp.vars["netX.dhcpv6/filename"] = \
                "https://[2001:db8::1]:8443/boot.ipxe"
            return 0
        return 1

    def fallback_chain(interp, url):
        return 0 if url == "https://[2001:db8::1]:8443/boot.ipxe" else 1

    interp, stop = run_auto(script_rel, {
        "ifconf": fallback_ifconf,
        "chain": fallback_chain,
    })
    if (stop.kind == "exit" and stop.rc == 0 and
            interp.ifconf_calls == ["any", "ipv6"] and
            interp.chain_urls == [
                "tftp://192.0.2.10/boot.ipxe",
                "https://[2001:db8::1]:8443/boot.ipxe",
            ]):
        pass_(f"{name} reacquires DHCPv6 option 59 after TFTP failure")
    else:
        bad(f"{name} option 59 fallback regressed (stop={stop.kind}/{stop.rc}, "
            f"ifconf={interp.ifconf_calls}, chains={interp.chain_urls})")

    def fallback_fail_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            interp.vars["next-server"] = "192.0.2.10"
            return 0
        if kind == "ipv6":
            return 1
        return 1

    interp, stop = run_auto(script_rel, {
        "ifconf": fallback_fail_ifconf,
        "chain": lambda interp, url: 1,
    })
    if (stop.kind == fail_kind and stop.rc == 0 and
            interp.ifconf_calls == ["any", "ipv6"] and
            interp.ifopen_calls >= 1 and
            interp.chain_urls == ["tftp://192.0.2.10/boot.ipxe"]):
        pass_(f"{name} fails closed when the option 59 reacquisition fails")
    else:
        bad(f"{name} option 59 failure closure regressed "
            f"(stop={stop.kind}/{stop.rc}, ifconf={interp.ifconf_calls}, "
            f"ifopen={interp.ifopen_calls}, chains={interp.chain_urls})")

    def no_tftp_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            return 0
        if kind == "ipv6":
            interp.vars["netX.dhcpv6/bootfile-host"] = "2001:db8::1"
            interp.vars["netX.dhcpv6/filename"] = \
                "https://[2001:db8::1]:8443/boot.ipxe"
            return 0
        return 1

    interp, stop = run_auto(script_rel, {
        "ifconf": no_tftp_ifconf,
        "chain": fallback_chain,
    })
    if (stop.kind == "exit" and stop.rc == 0 and
            interp.ifconf_calls == ["any", "ipv6"] and
            interp.chain_urls == ["https://[2001:db8::1]:8443/boot.ipxe"]):
        pass_(f"{name} still tries IPv6 when DHCPv4 has no next-server")
    else:
        bad(f"{name} DHCPv4-without-next-server fallback regressed "
            f"(stop={stop.kind}/{stop.rc}, ifconf={interp.ifconf_calls}, "
            f"chains={interp.chain_urls})")


# Secure Boot helpers
def render_sb_boot(override="# No build-time CONTROLLER_IP override."):
    text = (ROOT / "embed/secureboot/sb-boot.ipxe.cfg").read_text()
    text = text.replace("@BOOT_HTTPS_PORT@", "4443")
    text = text.replace("@CONTROLLER_OVERRIDE@", override)
    return text.splitlines()


def sb_vars(**overrides):
    variables = {
        "netX/mac": "00:11:22:33:44:55",
        "netX/chip": "fake-nic",
        "netX/busid": "0000:00:03.0",
        "uuid": "11111111-2222-3333-4444-555555555555",
        "manufacturer": "Fake",
        "product": "Fake",
        "serial": "001",
        "cpumodel": "Fake CPU",
        "mem-total": "1G",
        "mem-type": "DDR4",
        "mem-speed": "2400",
        "hostname": "worker-1",
        "next-server": "",
        "netX.dhcpv6/bootfile-host": "",
        "netX.dhcpv6/bootfile-uri-host": "",
        "netX.dhcpv6/filename": "",
    }
    variables.update(overrides)
    return variables


def sb_chain_hook(boot_vars=None, fail_primary_phase=False):
    def hook(interp, url):
        if "boot/phase" in url:
            if fail_primary_phase and "192.0.2.10" in url:
                return 1
            return 0
        if "devices/challenge" in url:
            interp.vars["nonce"] = "testnonce"
            return 0
        if "boot-vars" in url and boot_vars:
            for key, value in boot_vars.items():
                interp.vars[key] = value
            return 0
        return 0
    return hook


# [2] Secure Boot sb-boot: alternate controller retry reacquires DHCPv6.
def sb_ifconf_success(interp, kind, args):
    if kind == "ipv6":
        interp.vars["netX.dhcpv6/bootfile-host"] = "2001:db8::10"
        interp.vars["netX.dhcpv6/bootfile-uri-host"] = "[2001:db8::10]"
        interp.vars["netX.dhcpv6/filename"] = "https://[2001:db8::10]:4443/boot.ipxe"
        return 0
    return 1


interp = Interp(render_sb_boot(), sb_vars(**{"next-server": "192.0.2.10"}), {
    "ifconf": sb_ifconf_success,
    "chain": sb_chain_hook(fail_primary_phase=True),
})
stop = interp.run()
if (stop.kind == "end" and stop.rc == 0 and
        interp.ifconf_calls == ["ipv6"] and
        "https://[2001:db8::10]:4443/boot/phase" in interp.chain_urls and
        interp.vars.get("controller_ip") == "2001:db8::10" and
        interp.vars.get("controller_uri_host") == "[2001:db8::10]" and
        interp.vars.get("storager-uri-host") == "[2001:db8::10]"):
    pass_("sb-boot reacquires option 59 and retries the alternate controller")
else:
    bad("sb-boot alternate controller retry regressed "
        f"(stop={stop.kind}/{stop.rc}, ifconf={interp.ifconf_calls}, "
        f"chains={interp.chain_urls}, vars={interp.vars})")

interp = Interp(render_sb_boot(), sb_vars(**{"next-server": "192.0.2.10"}), {
    "ifconf": lambda interp, kind, args: 1,
    "chain": sb_chain_hook(fail_primary_phase=True),
})
stop = interp.run()
if (stop.kind == "end" and stop.rc == 0 and
        interp.ifconf_calls == ["ipv6"] and
        interp.ifopen_calls >= 1 and
        "https://[2001:db8::10]:4443/boot/phase" not in interp.chain_urls):
    pass_("sb-boot reopens the netdev when alternate discovery fails closed")
else:
    bad("sb-boot alternate discovery failure handling regressed "
        f"(stop={stop.kind}/{stop.rc}, ifconf={interp.ifconf_calls}, "
        f"ifopen={interp.ifopen_calls}, chains={interp.chain_urls})")


# [3] Data-plane URI host derivation in sb-boot and both menu variants.
def menu_vars(data_ip, adrfam=None, uri_host=None):
    variables = sb_vars(**{
        "storager-ip": data_ip,
        "nvmeof-tls-port": "4420",
        "nvmeof-tls-psk": "fake-psk",
        "disk-nqn": "nqn.test:disk0",
        "base-iqn": "iqn.test",
        "initiator-iqn": "iqn.test:worker-1",
    })
    if adrfam is not None:
        variables["data-plane-adrfam"] = adrfam
    if uri_host is not None:
        variables["storager-uri-host"] = uri_host
    return variables


def run_menu(script_rel, variables):
    interp = Interp(read_script(script_rel), variables, {})
    stop = interp.run(start="boot-os")
    return interp, stop


interp = Interp(render_sb_boot(), sb_vars(**{"next-server": "192.0.2.10"}), {
    "chain": sb_chain_hook(boot_vars={"storager-ip": "2001:db8::20"}),
})
stop = interp.run()
if (stop.kind == "end" and stop.rc == 0 and
        interp.vars.get("data-plane-adrfam") == "ipv6" and
        interp.vars.get("storager-uri-host") == "[2001:db8::20]"):
    pass_("sb-boot derives IPv6 data-plane family and bracketed URI host")
else:
    bad("sb-boot data-plane IPv6 derivation regressed "
        f"(stop={stop.kind}/{stop.rc}, vars={interp.vars})")

for menu_rel in ("embed/secureboot/sb-menu.ipxe",
                 "embed/secureboot/sb-menu-noshell.ipxe"):
    name = pathlib.Path(menu_rel).name
    fail_kind = "shell" if name == "sb-menu.ipxe" else "reboot"
    vars_ipv6 = menu_vars("2001:db8::20", adrfam="ipv6")
    vars_ipv6.pop("storager-uri-host", None)
    menu_interp, stop = run_menu(menu_rel, vars_ipv6)
    expected = ("nvme://[2001:db8::20]:4420/nqn.test:disk0"
                "?tls_psk=fake-psk&tls_trsvcid=4420")
    if (stop.kind == "sanboot" and stop.rc == 0 and
            menu_interp.sanboot_paths == [expected] and
            "netX/gateway" not in menu_interp.vars):
        pass_(f"{name} brackets the IPv6 data-plane URI host")
    else:
        bad(f"{name} IPv6 data-plane URI host regressed "
            f"(stop={stop.kind}/{stop.rc}, sanboot={menu_interp.sanboot_paths}, "
            f"vars={menu_interp.vars})")

    vars_ipv4 = menu_vars("192.0.2.30", adrfam="ipv4")
    menu_interp, stop = run_menu(menu_rel, vars_ipv4)
    expected4 = ("nvme://192.0.2.30:4420/nqn.test:disk0"
                 "?tls_psk=fake-psk&tls_trsvcid=4420")
    if (stop.kind == "sanboot" and stop.rc == 0 and
            menu_interp.sanboot_paths == [expected4] and
            menu_interp.vars.get("netX/gateway") == "192.0.2.30"):
        pass_(f"{name} keeps the IPv4 data-plane URI host and gateway")
    else:
        bad(f"{name} IPv4 data-plane handling regressed "
            f"(stop={stop.kind}/{stop.rc}, sanboot={menu_interp.sanboot_paths}, "
            f"vars={menu_interp.vars})")

    missing_family = menu_vars("2001:db8::20")
    menu_interp, stop = run_menu(menu_rel, missing_family)
    if (stop.kind == fail_kind and not menu_interp.sanboot_paths):
        pass_(f"{name} fails closed when data-plane-adrfam is missing")
    else:
        bad(f"{name} accepted a missing data-plane family "
            f"(stop={stop.kind}/{stop.rc}, sanboot={menu_interp.sanboot_paths})")

    mismatch = menu_vars("2001:db8::20", adrfam="ipv4",
                         uri_host="[2001:db8::20]")
    menu_interp, stop = run_menu(menu_rel, mismatch)
    if (stop.kind == fail_kind and not menu_interp.sanboot_paths):
        pass_(f"{name} fails closed on an inconsistent data-plane family")
    else:
        bad(f"{name} accepted an inconsistent data-plane family "
            f"(stop={stop.kind}/{stop.rc}, sanboot={menu_interp.sanboot_paths})")

    missing_ip = menu_vars("", adrfam="ipv4")
    missing_ip.pop("storager-ip", None)
    menu_interp, stop = run_menu(menu_rel, missing_ip)
    if (stop.kind == fail_kind and not menu_interp.sanboot_paths):
        pass_(f"{name} fails closed when storager-ip is missing")
    else:
        bad(f"{name} accepted a missing storager-ip "
            f"(stop={stop.kind}/{stop.rc}, sanboot={menu_interp.sanboot_paths})")

# [4] Secure Boot auto stages: primary chain order remains intact.
for auto_rel, menu_name in (
        ("embed/secureboot/auto.ipxe", "sb-menu.ipxe"),
        ("embed/secureboot/auto-noshell.ipxe", "sb-menu-noshell.ipxe")):
    name = pathlib.Path(auto_rel).name

    def sb_auto_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            interp.vars["next-server"] = "192.0.2.10"
            return 0
        return 1

    interp = Interp(read_script(auto_rel), base_auto_vars(), {
        "ifconf": sb_auto_ifconf,
        "chain": lambda interp, url: 0,
    })
    stop = interp.run()
    if (stop.kind == "exit" and stop.rc == 0 and
            interp.chain_urls == ["sb-boot.ipxe.cfg", menu_name]):
        pass_(f"secureboot {name} chains sb-boot then {menu_name} on the primary path")
    else:
        bad(f"secureboot {name} primary chain regressed "
            f"(stop={stop.kind}/{stop.rc}, chains={interp.chain_urls})")

# [4b] Full secureboot variant: concurrent DHCPv4 pass, phase failure on the
# primary controller, option 59 reacquisition, alternate retry, then menu
# boot with the overridden IPv6 data-plane address.
for auto_rel, menu_rel in (
        ("embed/secureboot/auto.ipxe", "sb-menu.ipxe"),
        ("embed/secureboot/auto-noshell.ipxe", "sb-menu-noshell.ipxe")):
    name = pathlib.Path(auto_rel).name
    variables = sb_vars(**{"next-server": ""})
    parent = None

    def merge_traces(child):
        parent.ifconf_calls.extend(child.ifconf_calls)
        parent.ifopen_calls += child.ifopen_calls
        parent.chain_urls.extend(child.chain_urls)
        parent.sanboot_paths.extend(child.sanboot_paths)
        parent.actions.extend(child.actions)

    def integration_ifconf(interp, kind, args):
        if kind == "any":
            interp.vars["ip"] = "192.0.2.2"
            interp.vars["next-server"] = "192.0.2.10"
            return 0
        if kind == "ipv6":
            interp.vars["netX.dhcpv6/bootfile-host"] = "2001:db8::10"
            interp.vars["netX.dhcpv6/bootfile-uri-host"] = "[2001:db8::10]"
            interp.vars["netX.dhcpv6/filename"] = \
                "https://[2001:db8::10]:4443/boot.ipxe"
            return 0
        return 1

    def integration_chain(interp, url):
        if url == "sb-boot.ipxe.cfg":
            child = Interp(render_sb_boot(), variables, integration_hooks)
            stop = child.run()
            merge_traces(child)
            return 0 if stop.kind in ("end", "exit") and stop.rc == 0 else 1
        if url == menu_rel:
            child = Interp(read_script("embed/secureboot/" + menu_rel),
                           variables, integration_hooks)
            stop = child.run()
            merge_traces(child)
            return 0 if stop.kind == "sanboot" else 1
        return integration_sb_chain(interp, url)

    integration_sb_chain = sb_chain_hook(
        boot_vars={
            "storager-ip": "2001:db8::20",
            "nvmeof-tls-port": "4420",
            "nvmeof-tls-psk": "fake-psk",
            "disk-nqn": "nqn.test:disk0",
            "os": "ubuntu",
        },
        fail_primary_phase=True)
    integration_hooks = {
        "ifconf": integration_ifconf,
        "chain": integration_chain,
    }
    parent = Interp(read_script(auto_rel), variables, integration_hooks)
    stop = parent.run()
    expected = ("nvme://[2001:db8::20]:4420/")
    if (stop.kind == "exit" and stop.rc == 0 and
            parent.ifconf_calls == ["any", "ipv6"] and
            any(url.startswith("https://[2001:db8::10]:4443/boot/phase")
                for url in parent.chain_urls) and
            len(parent.sanboot_paths) == 1 and
            parent.sanboot_paths[0].startswith(expected)):
        pass_(f"secureboot {name} completes alternate-controller boot end to end")
    else:
        bad(f"secureboot {name} end-to-end alternate boot regressed "
            f"(stop={stop.kind}/{stop.rc}, ifconf={parent.ifconf_calls}, "
            f"sanboot={parent.sanboot_paths}, "
            f"data-plane-adrfam={parent.vars.get('data-plane-adrfam')}, "
            f"storager-uri-host={parent.vars.get('storager-uri-host')}, "
            f"chains={parent.chain_urls})")

# [5] build-sb-components.sh: failed downloads leave no partial cache files.
stub = TMP / "cache-bin"
stub.mkdir()
curl = stub / "curl"
curl.write_text("""#!/bin/sh
out=
while [ $# -gt 0 ]; do
    case "$1" in
    -o) out=$2; shift 2 ;;
    *) shift ;;
    esac
done
[ -n "$out" ] && printf 'partial-download' > "$out"
exit "${CURL_EXIT:-0}"
""")
curl.chmod(0o755)

for label, curl_exit in (("hash-mismatch", "0"), ("curl-failure", "1")):
    out_dir = TMP / f"sb-out-{label}"
    env = dict(os.environ)
    env["PATH"] = f"{stub}:{env.get('PATH', '')}"
    env["CURL_EXIT"] = curl_exit
    env.pop("HTTPS_PROXY", None)
    proc = subprocess.run(
        ["bash", str(ROOT / "golden/shared/build-sb-components.sh"), "--out", str(out_dir)],
        env=env, capture_output=True, text=True)
    cache_dir = out_dir / "cache"
    leftovers = sorted(
        str(p.relative_to(out_dir)) for p in out_dir.rglob("*") if p.is_file()) \
        if out_dir.exists() else []
    if proc.returncode != 0 and not leftovers:
        pass_(f"build-sb-components leaves no partial cache on {label}")
    else:
        bad(f"build-sb-components cache atomicity regressed on {label} "
            f"(rc={proc.returncode}, files={leftovers})",
            proc.stdout + proc.stderr)

# [6] Lock and dist manifest validation in embed-components and verify-embed.
sys.path.insert(0, str(ROOT / "golden" / "shared"))
import sb_lock  # noqa: E402

lock = sb_lock.components()
efi = ROOT / "dist" / "grub" / "BOOTX64-2.14-generic.EFI"


def make_sb_dir(dest, corrupt=None, manifest_override=None):
    dest.mkdir(parents=True)
    entries = []
    for distro, kinds in sorted(lock.items()):
        for kind, want in sorted(kinds.items()):
            filename = "shimx64.efi" if kind == "shim" else "grubx64.efi"
            target = dest / distro / filename
            target.parent.mkdir(parents=True, exist_ok=True)
            if corrupt == (distro, kind):
                data = b"tampered-component"
                target.write_bytes(data)
            else:
                source = ROOT / "dist" / "sb" / distro / filename
                target.symlink_to(source)
                data = source.read_bytes()
            entries.append((f"./{distro}/{filename}", sha256_bytes(data)))
    lines = []
    override = manifest_override or {}
    for relpath, digest in entries:
        if relpath in override:
            continue
        lines.append(f"{digest}  {relpath}")
    for relpath, digest in override.items():
        if digest is not None:
            lines.append(f"{digest}  {relpath}")
    (dest / "SHA256SUMS").write_text("\n".join(lines) + "\n")


def run_py(script, *args):
    return subprocess.run(
        [sys.executable, str(ROOT / script), *map(str, args)],
        capture_output=True, text=True)

valid_sb = TMP / "sb-valid"
make_sb_dir(valid_sb)

bad_asset_sb = TMP / "sb-bad-asset"
make_sb_dir(bad_asset_sb, corrupt=("almalinux10", "shim"))

out_bad = TMP / "embed-bad-asset"
proc = run_py("golden/shared/embed-components.py", "--out", out_bad,
              "--efi", efi, "--sb-dir", bad_asset_sb)
written = sorted(out_bad.rglob("*.sh")) if out_bad.exists() else []
if proc.returncode != 0 and not written and \
        ("does not match lock" in proc.stderr + proc.stdout or
         "sb-components.lock" in proc.stderr + proc.stdout):
    pass_("embed-components rejects a component that mismatches the lock")
else:
    bad("embed-components accepted a lock-mismatched component "
        f"(rc={proc.returncode}, files={written})",
        proc.stdout + proc.stderr)

bad_manifest_sb = TMP / "sb-bad-manifest"
make_sb_dir(bad_manifest_sb, manifest_override={
    "./almalinux10/grubx64.efi": "0" * 64})
out_bad_manifest = TMP / "embed-bad-manifest"
proc = run_py("golden/shared/embed-components.py", "--out", out_bad_manifest,
              "--efi", efi, "--sb-dir", bad_manifest_sb)
if proc.returncode != 0 and "SHA256SUMS" in proc.stderr + proc.stdout:
    pass_("embed-components rejects a component manifest hash mismatch")
else:
    bad("embed-components accepted a mismatched component SHA256SUMS",
        proc.stdout + proc.stderr)

gen_dir = TMP / "embed-gen"
proc = run_py("golden/shared/embed-components.py", "--out", gen_dir,
              "--efi", efi, "--sb-dir", valid_sb)
if proc.returncode == 0:
    pass_("embed-components generates scripts from lock-valid components")
else:
    bad("embed-components rejected lock-valid components",
        proc.stdout + proc.stderr)

proc = run_py("test/shared/verify-embed.py", "--dir", gen_dir,
              "--efi", efi, "--sb-dir", valid_sb)
if proc.returncode == 0:
    pass_("verify-embed accepts scripts generated from lock-valid components")
else:
    bad("verify-embed rejected lock-valid generated scripts",
        proc.stdout + proc.stderr)

# Patch the generated almalinux script to embed the tampered shim, then point
# verify-embed at a matching tampered sb dir. Payload comparison alone would
# pass; the lock hash check must reject it.
alma_script = gen_dir / "almalinux10" / "golden-image-setup-almalinux10.sh"
text = alma_script.read_text()
fake_b64 = base64.b64encode(b"tampered-component").decode()
text, count = re.subn(r"^EMBED_B64_SHIM='[^']*'",
                      f"EMBED_B64_SHIM='{fake_b64}'", text, count=1,
                      flags=re.M)
if count != 1:
    bad("could not patch generated almalinux shim payload")
else:
    alma_script.write_text(text)
    proc = run_py("test/shared/verify-embed.py", "--dir", gen_dir,
                  "--efi", efi, "--sb-dir", bad_asset_sb)
    if proc.returncode != 0 and "does not match lock" in proc.stdout + proc.stderr:
        pass_("verify-embed rejects a script embedding a lock-mismatched component")
    else:
        bad("verify-embed accepted a lock-mismatched embedded component",
            proc.stdout + proc.stderr)

# Manifest-only mismatch with lock-valid assets must also fail verification.
# Regenerate the valid output because the previous case patched one script.
gen_dir2 = TMP / "embed-gen2"
proc = run_py("golden/shared/embed-components.py", "--out", gen_dir2,
              "--efi", efi, "--sb-dir", valid_sb)
if proc.returncode != 0:
    bad("embed-components failed while preparing verify-embed manifest case",
        proc.stdout + proc.stderr)
else:
    proc = run_py("test/shared/verify-embed.py", "--dir", gen_dir2,
                  "--efi", efi, "--sb-dir", bad_manifest_sb)
    if proc.returncode != 0 and "SHA256SUMS" in proc.stdout + proc.stderr:
        pass_("verify-embed rejects a component manifest mismatch")
    else:
        bad("verify-embed accepted a mismatched component manifest",
            proc.stdout + proc.stderr)

if fail:
    sys.exit(1)
print("test-boot-chain-regressions: OK")
PY
