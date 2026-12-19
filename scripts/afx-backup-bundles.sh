#!/bin/bash
# afx-backup-bundles.sh: write one `git bundle` of origin/main per clone into a backup folder (the official offline backup of the single-clone model).
#
#   scripts/afx-guard/afx-backup-bundles.sh [--clones-root DIR] --to DIR [--only REPO]
#
# Owner 2026-11-19: local clones are not the master; the official versions in each venture's 05_TE folder are the backups. The Lenovo Lead's proposal is a
# nightly `git bundle create <05_TE>/<repo>-main.bundle origin/main`. This is that step. It runs from afx-sweep.sh as an OPT-IN, daily (`due backup-bundles
# 86400`) job: set `backup_bundles=<dir>` in machine.conf (default off). Read-only on the clones (never fetches, never switches branches); the bundle is
# written to a temp file and moved into place, so a failed run never replaces a good bundle. Clones without a local origin/main are skipped and said so.
# Exit 0 (all done or skipped), 1 when at least one bundle failed, 2 usage.
set -u
_D="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_D/afx-platform.sh"
ROOT=""; TO=""; ONLY=""
while [ $# -gt 0 ]; do case "$1" in
  --clones-root) ROOT="${2:-}"; shift 2;; --to) TO="${2:-}"; shift 2;; --only) ONLY="${2:-}"; shift 2;;
  -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
  *) echo "afx-backup-bundles: unknown argument $1" >&2; exit 2;; esac; done
[ -n "$ROOT" ] || ROOT="$(afx_clones_root)"
[ -n "$TO" ] && [ -d "$ROOT" ] || { echo "afx-backup-bundles: need --to DIR and an existing clones root (got '$ROOT')" >&2; exit 2; }
mkdir -p "$TO" || { echo "afx-backup-bundles: cannot create $TO" >&2; exit 2; }
ok=0; bad=0; skip=0
for d in "$ROOT"/*/; do
  d="${d%/}"; n="$(basename "$d")"; [ "$n" = _wt ] && continue; [ -e "$d/.git" ] || continue
  [ -n "$ONLY" ] && [ "$ONLY" != "$n" ] && continue
  if ! git -C "$d" rev-parse --verify -q origin/main >/dev/null; then echo "SKIP   $n (no origin/main here)"; skip=$((skip+1)); continue; fi
  tmp="$TO/.$n-main.bundle.tmp"
  if git -C "$d" bundle create "$tmp" origin/main >/dev/null 2>&1 && git bundle verify "$tmp" >/dev/null 2>&1; then
    mv -f "$tmp" "$TO/$n-main.bundle" && { echo "BUNDLE $n $(git -C "$d" rev-parse --short origin/main)"; ok=$((ok+1)); }
  else rm -f "$tmp"; echo "FAILED $n"; bad=$((bad+1)); fi
done
echo "afx-backup-bundles: $ok written, $skip skipped, $bad failed -> $TO"
[ "$bad" = 0 ]
