"""Read the distributions with pinned Secure Boot components from the lock."""
import hashlib
import pathlib
import re
import sys

LOCK = pathlib.Path(__file__).with_name("sb-components.lock")


def _read_lock():
    try:
        return LOCK.read_text().splitlines()
    except OSError as exc:
        sys.exit(f"sb_lock: cannot read {LOCK}: {exc}")


def components():
    """Return {distro: {"shim": sha256, "grub": sha256}} from the lock."""
    result = {}
    for lineno, line in enumerate(_read_lock(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        fields = [part.strip() for part in stripped.split("|")]
        if len(fields) != 7:
            sys.exit(
                f"sb_lock: {LOCK}:{lineno}: expected 7 pipe-separated fields, "
                f"found {len(fields)}"
            )
        distro, kind, pkg_name, url, pkg_sha, member, efi_sha = fields
        if not distro or not pkg_name or not url or not member:
            sys.exit(f"sb_lock: {LOCK}:{lineno}: empty required field")
        if kind not in ("shim", "grub"):
            sys.exit(f"sb_lock: {LOCK}:{lineno}: unknown component kind {kind!r}")
        if not re.fullmatch(r"[0-9a-fA-F]{64}", pkg_sha) or not re.fullmatch(
                r"[0-9a-fA-F]{64}", efi_sha):
            sys.exit(f"sb_lock: {LOCK}:{lineno}: invalid SHA-256 digest")
        kinds = result.setdefault(distro, {})
        if kind in kinds:
            sys.exit(f"sb_lock: {LOCK}:{lineno}: duplicate {distro} {kind}")
        kinds[kind] = efi_sha.lower()
    if not result:
        sys.exit(f"sb_lock: no distributions listed in {LOCK}")
    for distro, kinds in result.items():
        if set(kinds) != {"shim", "grub"}:
            sys.exit(
                f"sb_lock: {distro} must list both shim and grub in {LOCK}"
            )
    return result


def distros():
    return set(components())


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_components(sb_dir):
    """Validate dist/sb components against the lock and SHA256SUMS manifest."""
    sb_dir = pathlib.Path(sb_dir)
    expected = components()
    expected_assets = {}
    for distro, kinds in expected.items():
        expected_assets[f"{distro}/shimx64.efi"] = kinds["shim"]
        expected_assets[f"{distro}/grubx64.efi"] = kinds["grub"]

    errors = []
    manifest = sb_dir / "SHA256SUMS"
    listed = {}
    if not manifest.is_file():
        errors.append(f"missing Secure Boot component manifest: {manifest}")
    else:
        for lineno, raw in enumerate(manifest.read_text().splitlines(), 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(None, 1)
            if (len(parts) != 2 or
                    not re.fullmatch(r"[0-9a-fA-F]{64}", parts[0])):
                errors.append(f"{manifest}:{lineno}: malformed checksum line")
                continue
            digest = parts[0].lower()
            rel = parts[1].strip()
            if rel.startswith("./"):
                rel = rel[2:]
            if rel.startswith("*"):
                rel = rel[1:]
            if rel in listed:
                errors.append(f"{manifest}:{lineno}: duplicate entry {rel}")
                continue
            listed[rel] = digest
        missing = sorted(set(expected_assets) - set(listed))
        extra = sorted(set(listed) - set(expected_assets))
        if missing:
            errors.append(f"{manifest}: missing entries: {', '.join(missing)}")
        if extra:
            errors.append(
                f"{manifest}: unexpected entries: {', '.join(extra)}"
            )

    for rel, want_sha in sorted(expected_assets.items()):
        path = sb_dir / rel
        if not path.is_file():
            errors.append(f"missing Secure Boot component: {path}")
            continue
        got_sha = sha256_file(path)
        if got_sha != want_sha:
            errors.append(
                f"{path}: sha256 {got_sha} does not match lock {want_sha}"
            )
        if rel in listed and listed[rel] != want_sha:
            errors.append(
                f"{manifest}: {rel} sha256 {listed[rel]} does not match "
                f"lock {want_sha}"
            )
    return errors
