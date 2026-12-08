#!/usr/bin/env python3
"""Generate the single-file golden image setup scripts.

The tracked golden/<distro>/golden-image-setup-*.sh files are templates whose
EMBED_B64_* variables are empty. This tool fills them from the repository
sources, the pinned GRUB EFI image in dist/grub, and the verified Secure Boot
components in dist/sb (built by golden/shared/build-sb-components.sh), writing
the runnable scripts to --out (default dist/golden). The tracked files are
never modified.

Distributions in SB_DISTROS embed their official shim and GRUB images and use
the Secure Boot ESP chain. Arch has no SB component set yet and keeps the
generic GRUB image.

Usage: python3 golden/shared/embed-components.py [--out DIR] [--efi FILE] [--sb-dir DIR]
"""
import argparse
import base64
import pathlib
import re
import sys

repo = pathlib.Path(__file__).resolve().parent.parent.parent
setups = sorted(repo.glob("golden/*/golden-image-setup-*.sh"))
comp = repo / "initramfs-nbft"

SB_DISTROS = {
    "almalinux10",
    "debian12",
    "debian13",
    "opensuse-leap16",
    "ubuntu2604",
    "ubuntu2404",
    "fedora44",
}

items = {
    "EMBED_B64_CONNECT": comp / "nbft-connect",
}
# Scripts that source golden/shared/golden-common.sh also carry an embedded copy
# so they stay runnable as a single file; scripts without the marker are left
# untouched. The initramfs-tools hook pair is only used by the initramfs-tools
# distributions (Arch uses the mkinitcpio hooks below).
optional = {
    "EMBED_B64_HOOK": comp / "initramfs/hooks/nbft",
    "EMBED_B64_LOCALTOP": comp / "initramfs/scripts/local-top/nbft",
    "EMBED_B64_COMMON": repo / "golden" / "shared" / "golden-common.sh",
    "EMBED_B64_MKINITCPIO_INSTALL": repo / "golden" / "archlinux" / "mkinitcpio-nbft" / "install" / "nbft",
    "EMBED_B64_MKINITCPIO_HOOK": repo / "golden" / "archlinux" / "mkinitcpio-nbft" / "hooks" / "nbft",
}


def fill(text, var, src, optional_var=False):
    if not src.is_file():
        sys.exit(f"ERROR: source missing: {src}")
    b64 = base64.b64encode(src.read_bytes()).decode()
    text, n = re.subn(rf"^{var}='[^']*'", f"{var}='{b64}'", text, count=1, flags=re.M)
    if n != 1 and not optional_var:
        sys.exit(f"ERROR: placeholder {var} not found")
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=pathlib.Path, default=repo / "dist" / "golden")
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

    if not setups:
        sys.exit("ERROR: no golden/*/golden-image-setup-*.sh templates")

    efi = args.efi
    if not efi.is_file() and any(p.parent.name not in SB_DISTROS for p in setups):
        sys.exit(
            f"ERROR: GRUB EFI missing: {efi} "
            "(run golden/shared/build-grub-efi.sh)"
        )

    args.out.mkdir(parents=True, exist_ok=True)
    for setup in setups:
        distro = setup.parent.name
        text = setup.read_text()
        for var, path in items.items():
            text = fill(text, var, path)
        for var, path in optional.items():
            text = fill(text, var, path, optional_var=True)
        if distro in SB_DISTROS:
            sb_dir = args.sb_dir / distro
            text = fill(text, "EMBED_B64_SHIM", sb_dir / "shimx64.efi")
            text = fill(text, "EMBED_B64_GRUB", sb_dir / "grubx64.efi")
        else:
            text = fill(text, "EMBED_B64_BOOTX64", efi)
        dest = args.out / distro / setup.name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(text)
        dest.chmod(0o755)
        print(f"  {dest}: EMBED OK")
    print(f"generated {len(setups)} scripts under {args.out}")


if __name__ == "__main__":
    main()
