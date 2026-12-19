#!/bin/bash
# afx-name-lint.sh: keep the retired hub folder name (afx-holding-group) out of live docs and scripts.
#   afx-name-lint.sh [--root DIR] [--config FILE]       report stale names; exit 1 if any, 0 if clean (read-only)
#   afx-name-lint.sh --fix [--root DIR] [--config FILE] rewrite them to the new name in place (never touches allowed lines or skipped files)
# What is scanned, skipped and allowed is in registry/name-lint.txt (meanings: docs/ops/HUB_RENAME_2026-10-13.md). Scans tracked files
# only (git grep), so build output and untracked scratch never count. No network, no model calls. Portable: macOS bash 3.2, Linux, Git Bash.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT=""; CFG="$HERE/registry/name-lint.txt"; FIX=0
while [ $# -gt 0 ]; do
  case "$1" in
    --fix) FIX=1; shift;;
    --root) ROOT="${2:?--root needs a folder}"; shift 2;;
    --config) CFG="${2:?--config needs a file}"; shift 2;;
    -h|--help) sed -n 2,6p "$0"; exit 0;;
    *) echo "afx-name-lint: unknown option $1" >&2; exit 2;;
  esac
done
[ -n "$ROOT" ] || ROOT="$(git -C "$HERE" rev-parse --show-toplevel 2>/dev/null)" || { echo "afx-name-lint: not in a git checkout; pass --root" >&2; exit 2; }
[ -f "$CFG" ] || { echo "afx-name-lint: config not found: $CFG" >&2; exit 2; }
OLD=""; NEW=""; ALLOW=""; SPECS=()
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  case "$line" in
    ''|'#'*) ;;
    OLD=*) OLD="${line#OLD=}";;
    NEW=*) NEW="${line#NEW=}";;
    ALLOW=*) ALLOW="${line#ALLOW=}";;
    +*) SPECS+=(":(glob)${line#+}");;
    -*) SPECS+=(":(exclude,glob)${line#-}");;
  esac
done < "$CFG"
[ -n "$OLD" ] && [ -n "$NEW" ] || { echo "afx-name-lint: OLD= and NEW= must be set in $CFG" >&2; exit 2; }

# Every tracked line that holds the old name and is not an allowed (rename-explaining) line.
HITS="$(git -C "$ROOT" grep -n -I -F -e "$OLD" -- "${SPECS[@]}" 2>/dev/null | { if [ -n "$ALLOW" ]; then grep -v -E -- "$ALLOW"; else cat; fi; })"
if [ -z "$HITS" ]; then echo "afx-name-lint: clean (no stale '$OLD' in the scanned set)"; exit 0; fi

if [ "$FIX" = 0 ]; then
  n=$(printf '%s\n' "$HITS" | wc -l | tr -d ' '); f=$(printf '%s\n' "$HITS" | cut -d: -f1 | sort -u | wc -l | tr -d ' ')
  printf '%s\n' "$HITS" | cut -c1-220
  echo "afx-name-lint: $n stale '$OLD' line(s) in $f file(s). Use '$NEW' (formerly $OLD), or run: scripts/afx-guard/afx-name-lint.sh --fix" >&2
  exit 1
fi

TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT
changed=0
for rel in $(printf '%s\n' "$HITS" | cut -d: -f1 | sort -u); do
  f="$ROOT/$rel"; [ -f "$f" ] || continue
  awk -v old="$OLD" -v new="$NEW" -v allow="${ALLOW:-^$}" '{ if ($0 !~ allow) gsub(old, new); print }' "$f" > "$TMP" || continue
  if ! cmp -s "$f" "$TMP"; then cat "$TMP" > "$f"; changed=$((changed+1)); fi
done
echo "afx-name-lint: rewrote '$OLD' -> '$NEW' in $changed file(s); review with git diff"
exec "$0" --root "$ROOT" --config "$CFG"
