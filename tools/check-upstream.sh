#!/usr/bin/env bash
# Report drift between the pinned iPXE baseline and upstream master.
#
# Usage: tools/check-upstream.sh
#
# Prints the baseline, the upstream head, commit and file counts, and the
# files that upstream changed inside the patch set (patches/ and
# patches/secureboot/). Read-only.
#
# Exit codes:
#   0  upstream changes do not intersect the patch set
#   2  baseline not found or the GitHub API call failed
#   3  upstream changes intersect the patch set, or the file list is truncated

set -u -o pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
baseline=$(sed -n 's/^UPSTREAM_COMMIT=.*\([0-9a-f]\{40\}\).*/\1/p' "$root/build/build.sh" | head -1)
if [ -z "$baseline" ]; then
    echo "ERROR: UPSTREAM_COMMIT not found in build/build.sh" >&2
    exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! gh api "repos/ipxe/ipxe/compare/${baseline}...master" --jq \
        '[.base_commit.commit.committer.date, .ahead_by, .behind_by, (.commits[-1].sha // ""), (.commits[-1].commit.committer.date // "")] | @tsv' \
        > "$tmp/meta" 2> "$tmp/err"; then
    echo "ERROR: GitHub API call failed" >&2
    sed 's/^/  /' "$tmp/err" >&2
    exit 2
fi

base_date=$(cut -f1 "$tmp/meta")
ahead=$(cut -f2 "$tmp/meta")
behind=$(cut -f3 "$tmp/meta")
head_sha=$(cut -f4 "$tmp/meta" | cut -c1-12)
head_date=$(cut -f5 "$tmp/meta")

echo "baseline: ${baseline:0:12} ($base_date)"
if [ "$ahead" -eq 0 ] && [ "$behind" -eq 0 ]; then
    echo "upstream: at the baseline"
    echo "verdict: no upstream drift"
    exit 0
fi
echo "upstream: ${head_sha:-unknown} ($head_date)"

if ! gh api "repos/ipxe/ipxe/compare/${baseline}...master" \
        --jq '.files[].filename' 2> "$tmp/err" | sort -u > "$tmp/changed"; then
    echo "ERROR: could not read the changed-file list" >&2
    sed 's/^/  /' "$tmp/err" >&2
    exit 2
fi

shopt -s nullglob
patch_files=("$root"/patches/*.patch "$root"/patches/secureboot/*.patch)
shopt -u nullglob
if [ "${#patch_files[@]}" -eq 0 ]; then
    echo "ERROR: no patch files found under patches/" >&2
    exit 2
fi
grep -h '^+++ b/' "${patch_files[@]}" | sed 's#^+++ b/##' | sort -u > "$tmp/patched"
grep -Fxf "$tmp/changed" "$tmp/patched" > "$tmp/overlap" || true

changed_count=$(wc -l < "$tmp/changed")
overlap_count=$(wc -l < "$tmp/overlap")

echo "ahead: ${ahead} commits, ${changed_count} changed files"
echo "patched files: $(wc -l < "$tmp/patched")"
echo "overlap: ${overlap_count}"

if [ "$changed_count" -ge 300 ]; then
    echo "WARNING: the compare API stops listing files at 300; the overlap may be incomplete" >&2
    exit 3
fi

if [ "$overlap_count" -gt 0 ]; then
    echo "upstream changes that intersect the patch set:"
    sed 's/^/  /' "$tmp/overlap"
    exit 3
fi

echo "verdict: upstream changes do not intersect the patch set"
