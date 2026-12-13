"""Read the distributions with pinned Secure Boot components from the lock."""
import pathlib
import sys

LOCK = pathlib.Path(__file__).with_name("sb-components.lock")


def distros():
    try:
        lines = LOCK.read_text().splitlines()
    except OSError as exc:
        sys.exit(f"sb_lock: cannot read {LOCK}: {exc}")
    names = set()
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        names.add(line.split("|", 1)[0].strip())
    if not names:
        sys.exit(f"sb_lock: no distributions listed in {LOCK}")
    return names
