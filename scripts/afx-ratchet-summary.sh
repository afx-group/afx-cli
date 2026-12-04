#!/bin/bash
# afx-ratchet-summary.sh: print WHY a ratchet failed, from its captured output (KB-002).
#   afx-ratchet-summary.sh <ratchet-output-file>     (or pipe the output on stdin)
# afx-ratchet.sh prints one row per package; the clean ones ("0 -> 0 (+0)  new=0") fill the log tail and hide the failing row. This prints
# only what matters: rows with new errors/tests, the NEW lines, PRE-EXISTING notes, INSTALL failures and the verdict line. The leading
# "| " that afx-land adds to relayed lines is stripped. Always exits 0 (diagnostic only); prints nothing when there is nothing to explain.
set -u
if [ $# -gt 0 ] && [ -f "$1" ]; then SRC="$1"; else SRC="/dev/stdin"; fi
out="$(sed -e 's/^[[:space:]]*|[[:space:]]\{0,1\}//' "$SRC" 2>/dev/null | grep -E 'new=[1-9]|NEW (tsc|failing|test)|PRE-EXISTING|RATCHET: (FAIL|INSTALL)|INSTALL FAIL|crashed' || true)"
[ -n "$out" ] || exit 0
echo "afx-ratchet: why it failed (clean rows omitted):"
printf '%s\n' "$out" | sed 's/^/  /' | cut -c1-260
echo "afx-ratchet: reproduce: bash scripts/afx-guard/afx-ratchet.sh run --baseline .afx/ratchet-baseline.json   (never --lower, never raise the baseline)"
exit 0
