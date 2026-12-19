#!/bin/bash
# afx-guard-drift-check.sh: read-only. The hub copy of the policy guard is the ONE source; the copy a session loads from
# ~/.claude/hooks/afx-guard is synced from it. Fail (exit 1) when they differ, so a live hand-patch cannot silently outlive or diverge from the hub.
#   afx-guard-drift-check.sh [--installed DIR] [--source DIR]
#   Compared byte for byte: claude-hooks/afx-policy-guard.mjs, claude-hooks/afx-policy-guard.test.mjs is not installed (skipped),
#   registry/remote-gate-wrappers.txt (installed as remote-gate-wrappers.txt).
#   Default --source is this script's folder (the hub tree); default --installed is ~/.claude/hooks/afx-guard (AFX_GUARD_INSTALLED overrides).
#   Fix a DIFFERS the right way: port the change into the hub, land it, then run the guard installer; never edit the installed copy.
# Exit: 0 identical, 1 differs or missing, 2 usage.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="$HERE"; DEST="${AFX_GUARD_INSTALLED:-$HOME/.claude/hooks/afx-guard}"
while [ $# -gt 0 ]; do
  case "$1" in
    --installed) DEST="${2:-}"; shift 2;;
    --source) SRC="${2:-}"; shift 2;;
    -h|--help) sed -n '2,10p' "$0"; exit 0;;
    *) echo "afx-guard-drift-check: unknown argument: $1" >&2; exit 2;;
  esac
done
rc=0
chk() {  # chk <hub-relative file> <installed name>
  local a="$SRC/$1" b="$DEST/$2"
  if [ ! -f "$a" ]; then echo "  MISSING-IN-HUB  $1"; rc=1
  elif [ ! -f "$b" ]; then echo "  NOT-INSTALLED   $2 (hub has $1)"; rc=1
  elif cmp -s "$a" "$b"; then echo "  same            $2"
  else echo "  DIFFERS         $2 (hub $1 vs installed; port the installed change into the hub, land it, then reinstall)"; rc=1
  fi
}
echo "afx-guard-drift-check: source=$SRC installed=$DEST"
chk claude-hooks/afx-policy-guard.mjs afx-policy-guard.mjs
chk registry/remote-gate-wrappers.txt remote-gate-wrappers.txt
[ "$rc" = 0 ] && echo "  result: identical" || echo "  result: DRIFT"
exit $rc
