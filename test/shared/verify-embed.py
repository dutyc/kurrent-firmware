#!/usr/bin/env python3
"""Verify the generated golden image setup scripts.

Each generated script carries base64 copies of the initramfs-nvmeof components,
the shared golden-common library, and either the Secure Boot shim/GRUB pair or
the generic GRUB BOOTX64 image so it can run as a single file on the golden
image. A stale copy silently ships an old component, so check the decoded
SHA-256 against the repository sources, the verified dist/sb payloads, and the
pinned generic EFI image. Secure Boot components are also verified against the
EFI SHA-256 values in sb-components.lock and the component SHA256SUMS manifest,
so a lock or asset mismatch fails verification.

Usage: python3 test/shared/verify-embed.py [--dir DIR] [--efi FILE] [--sb-dir DIR]

Default DIR is dist/golden; every golden template must have a generated
counterpart there. Exit status is non-zero if a payload is missing, malformed,
stale or does not match its source.
"""
import argparse
import base64
import binascii
import hashlib
import pathlib
import re
import sys

repo = pathlib.Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(repo / "golden" / "shared"))
from sb_lock import check_components, distros  # noqa: E402

templates = sorted(repo.glob("golden/*/golden-image-setup-*.sh"))

SB_DISTROS = distros()

sources = {
    "EMBED_B64_CONNECT": repo / "initramfs-nvmeof" / "nvmeof-connect",
    "EMBED_B64_RUNTIME": repo / "initramfs-nvmeof" / "nvmeof-runtime",
}
# Optional payloads: checked when present, ignored when a script does not use
# them. initramfs-tools scripts embed the hook pair; the Arch script embeds the
# mkinitcpio pair instead.
optional_sources = {
    "EMBED_B64_HOOK": repo / "initramfs-nvmeof" / "initramfs" / "hooks" / "nvmeof",
    "EMBED_B64_LOCALTOP": repo / "initramfs-nvmeof" / "initramfs" / "scripts" / "local-top" / "nvmeof",
    "EMBED_B64_COMMON": repo / "golden" / "shared" / "golden-common.sh",
    "EMBED_B64_MKINITCPIO_INSTALL": repo / "golden" / "archlinux" / "mkinitcpio-nvmeof" / "install" / "nvmeof",
    "EMBED_B64_MKINITCPIO_HOOK": repo / "golden" / "archlinux" / "mkinitcpio-nvmeof" / "hooks" / "nvmeof",
}


def lock_sha256():
    text = (repo / "golden" / "shared" / "grub-efi.lock").read_text()
    m = re.search(r'^GRUB_EFI_SHA256="([0-9a-f]{64})"$', text, flags=re.M)
    if not m:
        sys.exit("ERROR: GRUB_EFI_SHA256 missing from golden/shared/grub-efi.lock")
    return m.group(1)


def check_payload(script, text, var, src, failed):
    found = re.findall(rf"^{var}='([^']*)'", text, flags=re.M)
    if len(found) != 1:
        print(f"FAIL {script.name}: {var} found {len(found)} times")
        return True
    if not src.is_file():
        print(f"FAIL {script.name}: source missing {src}")
        return True
    try:
        data = base64.b64decode(found[0], validate=True)
    except (binascii.Error, ValueError) as exc:
        print(f"FAIL {script.name}: {var} is not valid base64 ({exc})")
        return True
    if hashlib.sha256(data).hexdigest() != hashlib.sha256(src.read_bytes()).hexdigest():
        print(f"FAIL {script.name}: {var} payload does not match {src}")
        return True
    print(f"ok   {script.name}: {var}")
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=pathlib.Path, default=repo / "dist" / "golden")
    parser.add_argument(
        "--efi",
        type=pathlib.Path,
        default=repo / "dist" / "grub" / "BOOTX64-2.14-generic.EFI",
    )
    parser.add_argument(
        "--sb-dir",
        type=pathlib.Path,
        default=repo / "dist" / "sb",
    )
    args = parser.parse_args()

    failed = False
    if SB_DISTROS:
        errors = check_components(args.sb_dir)
        if errors:
            for error in errors:
                print(f"FAIL {error}")
            failed = True
        else:
            print(f"ok   {args.sb_dir}: components match lock and SHA256SUMS")

    efi = args.efi
    if not efi.is_file():
        sys.exit(f"ERROR: GRUB EFI missing: {efi}")
    got = hashlib.sha256(efi.read_bytes()).hexdigest()
    want = lock_sha256()
    if got != want:
        print(f"FAIL {efi}: sha256 {got} != lock {want}")
        failed = True
    else:
        print(f"ok   {efi.name}: sha256 matches lock")

    scripts = {t.parent.name: args.dir / t.parent.name / t.name for t in templates}
    if not scripts:
        sys.exit("ERROR: no golden-image-setup templates found")

    for distro, script in scripts.items():
        if not script.is_file():
            print(f"FAIL {script}: generated script missing")
            failed = True
            continue
        text = script.read_text()
        for var, src in {**sources, **optional_sources}.items():
            if var in optional_sources and not re.search(rf"^{var}='", text, flags=re.M):
                continue
            failed = check_payload(script, text, var, src, failed)
        if distro in SB_DISTROS:
            sb_dir = args.sb_dir / distro
            failed = check_payload(script, text, "EMBED_B64_SHIM", sb_dir / "shimx64.efi", failed)
            failed = check_payload(script, text, "EMBED_B64_GRUB", sb_dir / "grubx64.efi", failed)
        else:
            failed = check_payload(script, text, "EMBED_B64_BOOTX64", efi, failed)

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
