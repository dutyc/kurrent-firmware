#!/usr/bin/env python3
"""Self-contained tests for Secure Boot component validation and manifests.

Each fixture builds a tiny temporary repository tree with a synthetic lock,
synthetic EFI components and the real validation scripts, so the tests do not
depend on downloaded dist assets.
"""
import base64
import hashlib
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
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


def run(cmd, env=None):
    return subprocess.run(
        [str(part) for part in cmd],
        capture_output=True,
        text=True,
        env=env,
    )


def create_fixture(root):
    sources = {
        "initramfs-nvmeof/nvmeof-connect": "fixture connect\n",
        "initramfs-nvmeof/nvmeof-runtime": "fixture runtime\n",
        "initramfs-nvmeof/initramfs/hooks/nvmeof": "fixture hook\n",
        "initramfs-nvmeof/initramfs/scripts/local-top/nvmeof": "fixture local-top\n",
        "golden/shared/golden-common.sh": "fixture common\n",
        "golden/archlinux/mkinitcpio-nvmeof/install/nvmeof": "fixture arch install\n",
        "golden/archlinux/mkinitcpio-nvmeof/hooks/nvmeof": "fixture arch hook\n",
    }
    for rel, text in sources.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    for rel, src in (
        ("golden/shared/sb_lock.py", ROOT / "golden/shared/sb_lock.py"),
        (
            "golden/shared/embed-components.py",
            ROOT / "golden/shared/embed-components.py",
        ),
        ("test/shared/verify-embed.py", ROOT / "test/shared/verify-embed.py"),
        (
            "golden/almalinux10/golden-image-setup-almalinux10.sh",
            ROOT / "golden/almalinux10/golden-image-setup-almalinux10.sh",
        ),
    ):
        dst = root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)

    shim = b"fixture signed shim\n"
    grub = b"fixture signed grub\n"
    (root / "golden/shared/sb-components.lock").write_text(
        "# Synthetic lock for component validation tests.\n"
        f"almalinux10|shim|fixture-shim.pkg|https://example.invalid/shim|"
        f"{'1' * 64}|path/shim.efi|{sha256_bytes(shim)}\n"
        f"almalinux10|grub|fixture-grub.pkg|https://example.invalid/grub|"
        f"{'2' * 64}|path/grub.efi|{sha256_bytes(grub)}\n"
    )
    sb_dir = root / "dist/sb"
    for rel, data in (
        ("almalinux10/shimx64.efi", shim),
        ("almalinux10/grubx64.efi", grub),
    ):
        path = sb_dir / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    (sb_dir / "SHA256SUMS").write_text(
        f"{sha256_bytes(shim)}  ./almalinux10/shimx64.efi\n"
        f"{sha256_bytes(grub)}  ./almalinux10/grubx64.efi\n"
    )

    efi = root / "dist/grub/BOOTX64-2.14-generic.EFI"
    efi.parent.mkdir(parents=True, exist_ok=True)
    efi_data = b"fixture generic grub efi\n"
    efi.write_bytes(efi_data)
    (root / "golden/shared/grub-efi.lock").write_text(
        f'GRUB_EFI_SHA256="{sha256_bytes(efi_data)}"\n'
        'GRUB_EFI_NAME="BOOTX64-2.14-generic.EFI"\n'
    )
    return {
        "root": root,
        "sb_dir": sb_dir,
        "efi": efi,
        "shim": shim,
        "grub": grub,
    }


def make_sb_variant(fixture, dest, corrupt=None, manifest_override=None):
    dest.mkdir(parents=True, exist_ok=True)
    entries = []
    for rel in ("almalinux10/shimx64.efi", "almalinux10/grubx64.efi"):
        source = fixture["sb_dir"] / rel
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        if corrupt == rel:
            data = b"tampered-component\n"
            target.write_bytes(data)
        else:
            data = source.read_bytes()
            shutil.copy2(source, target)
        entries.append((f"./{rel}", data))
    lines = []
    override = manifest_override or {}
    for relpath, data in entries:
        if relpath in override:
            continue
        lines.append(f"{sha256_bytes(data)}  {relpath}")
    for relpath, digest in override.items():
        if digest is not None:
            lines.append(f"{digest}  {relpath}")
    (dest / "SHA256SUMS").write_text("\n".join(lines) + "\n")


def test_component_validation(tmp):
    fixture = create_fixture(tmp / "fixture")
    embed_script = fixture["root"] / "golden/shared/embed-components.py"
    verify_script = fixture["root"] / "test/shared/verify-embed.py"

    bad_asset_sb = tmp / "sb-bad-asset"
    make_sb_variant(
        fixture, bad_asset_sb, corrupt="almalinux10/shimx64.efi"
    )
    out_bad = tmp / "embed-bad-asset"
    proc = run([
        sys.executable, embed_script, "--out", out_bad,
        "--efi", fixture["efi"], "--sb-dir", bad_asset_sb,
    ])
    written = sorted(out_bad.rglob("*.sh")) if out_bad.exists() else []
    output = proc.stdout + proc.stderr
    if proc.returncode != 0 and not written and (
            "does not match lock" in output or "sb-components.lock" in output):
        pass_("embed-components rejects a component that mismatches the lock")
    else:
        bad(
            "embed-components accepted a lock-mismatched component "
            f"(rc={proc.returncode}, files={written})",
            output,
        )

    bad_manifest_sb = tmp / "sb-bad-manifest"
    make_sb_variant(
        fixture,
        bad_manifest_sb,
        manifest_override={"./almalinux10/grubx64.efi": "0" * 64},
    )
    out_bad_manifest = tmp / "embed-bad-manifest"
    proc = run([
        sys.executable, embed_script, "--out", out_bad_manifest,
        "--efi", fixture["efi"], "--sb-dir", bad_manifest_sb,
    ])
    output = proc.stdout + proc.stderr
    if proc.returncode != 0 and "SHA256SUMS" in output:
        pass_("embed-components rejects a component manifest hash mismatch")
    else:
        bad(
            "embed-components accepted a mismatched component SHA256SUMS",
            output,
        )

    gen_dir = tmp / "embed-gen"
    proc = run([
        sys.executable, embed_script, "--out", gen_dir,
        "--efi", fixture["efi"], "--sb-dir", fixture["sb_dir"],
    ])
    if proc.returncode == 0:
        pass_("embed-components generates scripts from lock-valid components")
    else:
        bad(
            "embed-components rejected lock-valid components",
            proc.stdout + proc.stderr,
        )
        return

    proc = run([
        sys.executable, verify_script, "--dir", gen_dir,
        "--efi", fixture["efi"], "--sb-dir", fixture["sb_dir"],
    ])
    if proc.returncode == 0:
        pass_("verify-embed accepts scripts generated from lock-valid components")
    else:
        bad(
            "verify-embed rejected lock-valid generated scripts",
            proc.stdout + proc.stderr,
        )

    alma_script = (
        gen_dir / "almalinux10" / "golden-image-setup-almalinux10.sh"
    )
    text = alma_script.read_text()
    fake_b64 = base64.b64encode(b"tampered-component\n").decode()
    text, count = re.subn(
        r"^EMBED_B64_SHIM='[^']*'",
        f"EMBED_B64_SHIM='{fake_b64}'",
        text,
        count=1,
        flags=re.M,
    )
    if count != 1:
        bad("could not patch generated almalinux shim payload")
    else:
        alma_script.write_text(text)
        proc = run([
            sys.executable, verify_script, "--dir", gen_dir,
            "--efi", fixture["efi"], "--sb-dir", bad_asset_sb,
        ])
        output = proc.stdout + proc.stderr
        if proc.returncode != 0 and "does not match lock" in output:
            pass_(
                "verify-embed rejects a script embedding a lock-mismatched "
                "component"
            )
        else:
            bad(
                "verify-embed accepted a lock-mismatched embedded component",
                output,
            )

    gen_dir2 = tmp / "embed-gen2"
    proc = run([
        sys.executable, embed_script, "--out", gen_dir2,
        "--efi", fixture["efi"], "--sb-dir", fixture["sb_dir"],
    ])
    if proc.returncode != 0:
        bad(
            "embed-components failed while preparing verify-embed manifest case",
            proc.stdout + proc.stderr,
        )
    else:
        proc = run([
            sys.executable, verify_script, "--dir", gen_dir2,
            "--efi", fixture["efi"], "--sb-dir", bad_manifest_sb,
        ])
        output = proc.stdout + proc.stderr
        if proc.returncode != 0 and "SHA256SUMS" in output:
            pass_("verify-embed rejects a component manifest mismatch")
        else:
            bad(
                "verify-embed accepted a mismatched component manifest",
                output,
            )


def test_atomic_component_cache(tmp):
    stub = tmp / "cache-bin"
    stub.mkdir()
    curl = stub / "curl"
    curl.write_text(
        "#!/bin/sh\n"
        "out=\n"
        "while [ $# -gt 0 ]; do\n"
        "    case \"$1\" in\n"
        "    -o) out=$2; shift 2 ;;\n"
        "    *) shift ;;\n"
        "    esac\n"
        "done\n"
        "[ -n \"$out\" ] && printf 'partial-download' > \"$out\"\n"
        "exit \"${CURL_EXIT:-0}\"\n"
    )
    curl.chmod(0o755)
    for label, curl_exit in (("hash-mismatch", "0"), ("curl-failure", "1")):
        out_dir = tmp / f"sb-out-{label}"
        env = dict(os.environ)
        env["PATH"] = f"{stub}:{env.get('PATH', '')}"
        env["CURL_EXIT"] = curl_exit
        env.pop("HTTPS_PROXY", None)
        proc = run([
            "bash", ROOT / "golden/shared/build-sb-components.sh",
            "--out", out_dir,
        ], env=env)
        leftovers = (
            sorted(
                str(path.relative_to(out_dir))
                for path in out_dir.rglob("*")
                if path.is_file()
            )
            if out_dir.exists()
            else []
        )
        if proc.returncode != 0 and not leftovers:
            pass_(f"build-sb-components leaves no partial cache on {label}")
        else:
            bad(
                "build-sb-components cache atomicity regressed on "
                f"{label} (rc={proc.returncode}, files={leftovers})",
                proc.stdout + proc.stderr,
            )


def main():
    with tempfile.TemporaryDirectory(prefix="test-sb-components.") as tmpdir:
        tmp = pathlib.Path(tmpdir)
        test_atomic_component_cache(tmp)
        test_component_validation(tmp)
    if fail:
        sys.exit(1)
    print("test-secureboot-components: OK")


if __name__ == "__main__":
    main()
