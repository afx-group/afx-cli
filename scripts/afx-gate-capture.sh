#!/bin/bash
# afx-gate-capture.sh: run ONE gate command and print its REAL exit code,
# unconditionally — so a pipe (`cmd | tail -5 && echo OK`) can never mask a
# failure again.
#
#   scripts/afx-guard/afx-gate-capture.sh <name> -- <cmd...>
#
# L-021 (2026-09-17): a session ran
#   npx tsc --noEmit 2>&1 | tail -5 && echo "TypeScript OK"
# watched real `error TS1005` lines scroll past, and still reported "0
# errors / ALL GATES PASS" — because `tail`'s own exit code (0) is what
# `&&` sees, not tsc's. 47 real type errors shipped. This wraps a command so
# the ONLY thing printed at the end is `GATE <name> rc=<n>`, straight from
# `$?` of the command itself, never from a pipeline stage after it.
#
# Prints the command's own stdout/stderr as it runs (nothing is swallowed —
# use this in place of the bare command, not as a silence wrapper), then the
# `GATE` line. Exit code is the wrapped command's own exit code, unchanged,
# so `afx-gate-capture.sh foo -- some-cmd` is a drop-in replacement for
# `some-cmd` in a larger `&&`/`;` chain — the difference is purely that the
# real number gets printed and can't be lost to a downstream pipe.
#
#   scripts/afx-guard/afx-gate-capture.sh typecheck -- npx tsc --noEmit
#   scripts/afx-guard/afx-gate-capture.sh tests -- npm test
#
# Chaining multiple gates and wanting to know which one (if any) failed:
#   scripts/afx-guard/afx-gate-capture.sh typecheck -- npx tsc --noEmit \
#     && scripts/afx-guard/afx-gate-capture.sh tests -- npm test
# (each prints its own GATE line regardless of whether it's reached; a
# gate after a `&&` simply never runs — and never prints — if the one
# before it failed, which is the correct, honest behavior: it means "not
# run", not "passed".)
set -u
NAME="${1:-}"; shift 2>/dev/null || true
if [ "${1:-}" = "--" ]; then shift; fi
[ -n "$NAME" ] && [ $# -gt 0 ] || { echo "usage: afx-gate-capture.sh <name> -- <cmd...>" >&2; exit 3; }

# Typecheck summary for the error ratchet (2026-11-14): when this wraps the step named "typecheck" inside a git checkout, the step's output is also
# kept in <dir>/tsc-<sha>.XXXXXX and <dir>/tsc-summary-<sha>.json (sha, tree, head start/end, rc, log hash, cmd, repo toplevel, pnpm-lock hash,
# digest of ignored generated files, summary hash; afx-tsc-fingerprint.sh writes it), so afx-ratchet.sh can count tsc errors from it at the SAME
# commit, in the SAME checkout, instead of re-running tsc. <dir> = AFX_TSC_SUMMARY_DIR or ~/.afx-gate-logs (mode 0700). AFX_TSC_SUMMARY=0 turns it off.
# THREAT MODEL (honest): integrity against stale or mismatched files, NOT against code running in the same row. The PR's own code runs in this row
# and can write a clean log and a matching summary; the hashes only catch a wrong commit, another worktree, changed lockfile/generated files or a
# damaged log. Follow-up for the real fix: run the ratchet from the trusted base copy in the process that ran the row.
# The command's own exit code is unchanged. The summary is written only for a clean checkout whose HEAD and tree did not move during the step.
TSC_SHA=""; TSC_DIR="${AFX_TSC_SUMMARY_DIR:-$HOME/.afx-gate-logs}"; TSC_FP="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/afx-tsc-fingerprint.sh"
if [ "$NAME" = typecheck ] && [ "${AFX_TSC_SUMMARY:-1}" != 0 ] && [ -x "$TSC_FP" ]; then
  TSC_SHA=$(git rev-parse HEAD 2>/dev/null) && TSC_TREE=$(git rev-parse 'HEAD^{tree}' 2>/dev/null) && [ -z "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ] \
    && mkdir -p "$TSC_DIR" 2>/dev/null && chmod 700 "$TSC_DIR" 2>/dev/null && TSC_LOG=$(mktemp "$TSC_DIR/tsc-$TSC_SHA.XXXXXX") || TSC_SHA=""
fi
if [ -n "$TSC_SHA" ]; then
  rm -f "$TSC_DIR/tsc-summary-$TSC_SHA.json"
  "$@" 2>&1 | tee "$TSC_LOG"; RC=${PIPESTATUS[0]}
  END_SHA=$(git rev-parse HEAD 2>/dev/null); END_TREE=$(git rev-parse 'HEAD^{tree}' 2>/dev/null)
  if [ "$END_SHA" = "$TSC_SHA" ] && [ "$END_TREE" = "$TSC_TREE" ] && [ -z "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
    bash "$TSC_FP" write "$TSC_DIR" "$TSC_SHA" "$TSC_TREE" "$RC" "$TSC_LOG" "$(printf '%s' "$*" | tr -d '\n\r\t')" || rm -f "$TSC_DIR/tsc-summary-$TSC_SHA.json"
  fi
else
  "$@"; RC=$?
fi
echo "GATE $NAME rc=$RC"
exit "$RC"
