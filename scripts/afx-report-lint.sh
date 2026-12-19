#!/bin/bash
# afx-report-lint.sh: flag final reports and PR bodies that use the owner-banned phrases which hide deferral or unproven claims.
#
#   scripts/afx-guard/afx-report-lint.sh [--file F] [--plan-check]      (no --file: read stdin)
#   --plan-check (rule R46): instead of the phrase lint, require a `Plan:` line or block (the line and the next 6 lines) that names
#   scope, agents (subagents), model and ETA, with no timeline in weeks or months. Exit 0 ok, 1 missing parts, 2 usage.
#
# Also banned (R47): "asked of peers" / "limits / asked": a report may not end with leftovers for owner work.
# Banned (rules: agent-rules sections 13-gates-honesty and the Completion contract, item 4 and 5):
#   "pre-existing"   "out of scope"   "will follow up" / "follow-up PR"   "should work"   "looks good"
#   "&& echo PASSED"   "deferred"   "left as is"
# A line is allowed when it also carries `proof:`, `evidence:` or an `EXIT:` marker (the literal check that backs the claim).
# Output: one `LINT <line>: <phrase> | <text>` per hit. Exit 0 clean, 1 hits found, 2 usage or unreadable file.
# Session naming (docs/ops/AFX_SESSION_NAMING.md), ADVISORY for now: a line that names "the lead", "the Max", "a peer", "the 8 GB lead",
# "opus-8gb" and similar gets `NAME <line>: ... use the full name` on stderr; it never changes the exit code. Add `naming-ok:` to a line to silence it.
# Advisory by design when called from afx-finish.sh; this script itself only reports.
set -u
FILE=""; PLAN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --file) FILE="${2:-}"; [ -n "$FILE" ] || { echo "afx-report-lint: --file needs a path" >&2; exit 2; }; shift 2;;
    --plan-check) PLAN=1; shift;;
    -h|--help) sed -n 2,15p "$0"; exit 0;;
    *) echo "afx-report-lint: unknown argument $1" >&2; exit 2;;
  esac
done
if [ -n "$FILE" ]; then [ -r "$FILE" ] || { echo "afx-report-lint: cannot read $FILE" >&2; exit 2; }; exec <"$FILE"; fi
PHRASES='pre-existing|preexisting|out of scope|will follow up|follow-up pr|follow up pr|should work|looks good|&& echo passed|deferred|left as is|asked of peers|asked of the peers|limits / asked'
EVID='proof:|evidence:|exit:'
if [ "$PLAN" = 1 ]; then
  TXT="$(cat)"
  BLK="$(printf '%s\n' "$TXT" | awk 'tolower($0) ~ /(^|[^a-z])plan:/ {c=7} c>0 {print; c--}' | tr '[:upper:]' '[:lower:]')"
  [ -n "$BLK" ] || { echo "afx-report-lint: no 'Plan:' line (R46: scope, agents, model, ETA)" >&2; exit 1; }
  MISS=""
  printf '%s' "$BLK" | grep -q 'scope' || MISS="$MISS scope"
  printf '%s' "$BLK" | grep -q -E 'agent|subagent' || MISS="$MISS agents"
  printf '%s' "$BLK" | grep -q -E 'model|haiku|sonnet|opus' || MISS="$MISS model"
  printf '%s' "$BLK" | grep -q -E 'eta|minutes|min\b|hours|hour' || MISS="$MISS eta"
  [ -z "$MISS" ] || { echo "afx-report-lint: plan lacks:$MISS" >&2; exit 1; }
  if printf '%s' "$BLK" | grep -q -E 'week|month'; then echo "afx-report-lint: plan timeline must be minutes or hours, never weeks or months" >&2; exit 1; fi
  exit 0
fi
NAMES='the (hub |other |main |8 ?gb |64 ?gb |max )?lead\b|the max\b|\b(a|the|another|other) peer\b|the (8|64) ?gb (peer|session|mac)|\b(opus|sonnet|haiku)-(8|64)?gb\b|\b(opus|sonnet|haiku)-(max|lenovo)\b'
N=0; HITS=0
while IFS= read -r LINE || [ -n "$LINE" ]; do
  N=$((N+1))
  LC="$(printf '%s' "$LINE" | tr '[:upper:]' '[:lower:]')"
  NM="$(printf '%s\n' "$LC" | grep -o -E "$NAMES" | head -1)"
  if [ -n "$NM" ] && ! printf '%s\n' "$LC" | grep -q 'naming-ok:'; then
    echo "NAME $N: \"$NM\" is not a session name; use the full name, e.g. 'AFX Hub Lead (64 GB Mac)' (advisory) | $LINE" >&2
  fi
  M="$(printf '%s\n' "$LC" | grep -o -E "$PHRASES" | head -1)"
  [ -n "$M" ] || continue
  if printf '%s\n' "$LC" | grep -q -E "$EVID"; then continue; fi
  HITS=$((HITS+1))
  echo "LINT $N: \"$M\" needs proof: or evidence: on the same line | $LINE"
done
[ "$HITS" -eq 0 ] && exit 0
echo "afx-report-lint: $HITS banned phrase line(s). Replace the claim with the literal check (command + EXIT), or add 'proof: <check>' to the line." >&2
exit 1
