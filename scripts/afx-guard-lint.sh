#!/bin/bash
# afx-guard-lint.sh: the single local-gate entry point for afx-guard's own
# portable, no-external-dependency lint checks. Run this (not each check
# individually) from a pre-commit hook, afx-remote-gate.sh, or by hand —
# every new grep/lint-style enforcement check added to afx-guard should be
# wired in here so there is one place that runs "all of them," matching this
# portfolio's "local gates only, never .github/workflows" policy.
#
#   scripts/afx-guard/afx-guard-lint.sh [root]             (default: this repo)
#   scripts/afx-guard/afx-guard-lint.sh --files <file>...  (only these files; the pre-commit hook
#                                                          passes the staged scripts/afx-guard files)
#
# Exit 0: every check passed. Exit 1: at least one failed (see which, above).
set -u
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
DIR="${AFX_GUARD_DIR:-$SELF_DIR}"
FILES=()
if [ "${1:-}" = "--files" ]; then
  # --files lints the repo's own copy of the checks (the ones being committed),
  # never an installed copy named by AFX_GUARD_DIR.
  DIR="$SELF_DIR"
  shift
  for f in "$@"; do [ -f "$f" ] && FILES+=("$f"); done
  if [ ${#FILES[@]} -eq 0 ]; then
    echo "afx-guard-lint: --files given no existing files (all staged files deleted?); nothing to lint."
    exit 0
  fi
fi
. "$DIR/afx-platform.sh"
# Default root: the git repo we are run from. Never derive it from DIR: when
# AFX_GUARD_DIR points at an installed copy (~/.afx/afx-guard), DIR/../.. is the
# home folder, and the fake-data scan below then walked the whole home folder.
if [ ${#FILES[@]} -gt 0 ] || [ -z "${1:-}" ]; then
  ROOT="$(git rev-parse --show-toplevel 2>/dev/null || (cd "$SELF_DIR/../.." && pwd))"
else
  ROOT="$1"
fi
# Targets per check: the named files in --files mode, else the folders below.
if [ ${#FILES[@]} -gt 0 ]; then
  CD_TARGETS=("${FILES[@]}"); GUARD_TARGETS=("${FILES[@]}")
else
  CD_TARGETS=("$ROOT"); GUARD_TARGETS=("$DIR")
fi

FAIL=0
run_check() {
  local name="$1"; shift
  echo "--- $name ---"
  "$@"
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "GATE $name rc=$rc"
    FAIL=1
  else
    echo "GATE $name rc=0"
  fi
  echo ""
}

run_check "afx-cd-lint" "$DIR/afx-cd-lint.sh" "${CD_TARGETS[@]}"
# ps1-bom-lint and awk-path-lint are scoped to scripts/afx-guard itself
# (fully enforced, 0 violations there as of this change) rather than the
# whole repo — a repo-wide run surfaces ~36 additional pre-existing .ps1
# violations outside afx-guard (device-optimizer, a legacy archive copy)
# that belong to those files' own owners to ratchet down separately; run
# `afx-ps1-bom-lint.sh <root>` by hand against the whole tree for that audit.
# Portability (2026-11-19): GNU/BSD/bash-4/Git-Bash-only constructs in scripts/afx-guard (ratcheted against afx-portability-lint.baseline.txt). Staged files in --files mode, the whole folder otherwise.
if [ -f "$DIR/afx-portability-lint.sh" ]; then run_check "afx-portability-lint" bash "$DIR/afx-portability-lint.sh" "${GUARD_TARGETS[@]}"; fi
run_check "afx-ps1-bom-lint" "$DIR/afx-ps1-bom-lint.sh" "${GUARD_TARGETS[@]}"
run_check "afx-awk-path-lint" "$DIR/afx-awk-path-lint.sh" "${GUARD_TARGETS[@]}"
# node --test with a bare directory breaks on Node 24 (read as a module path); scans the
# repo's package.json scripts. Skipped when an older installed guard copy lacks the script.
if [ -f "$DIR/afx-node-test-dir-lint.sh" ]; then
  run_check "afx-node-test-dir-lint" "$DIR/afx-node-test-dir-lint.sh" "$ROOT"
fi
# Vendored-drift (sync-guard c): a venture's copy of the shared guard scripts must match the
# hub's origin/main. Self-skips when run in the hub itself, or when no hub checkout is found.
run_check "afx-vendored-drift" "$DIR/afx-vendored-drift-lint.sh" "$ROOT"

# ADVISORY (never sets FAIL): flags hardcoded/fabricated values that may be rendered as
# live metrics (2026-10-01 readiness audit). Prints CANDIDATE lines for human review;
# a nonzero rc from this check is reported but does not fail the gate. Tighten later by
# passing --strict and treating rc=1 like the checks above. Scans $AFX_FAKE_DATA_ROOT
# (default: this repo's artifacts/ + packages/ if present, else the whole root).
if [ ${#FILES[@]} -gt 0 ]; then
  # Commit-time (--files): the advisory app-code scan has nothing to say about the
  # guard scripts being committed; the remote gate still runs it in full.
  echo "GATE afx-fake-data-lint advisory skipped in --files mode"
  exit $FAIL
fi
echo "--- afx-fake-data-lint (advisory) ---"
FD_ROOTS=()
for d in artifacts packages lib apps; do [ -d "$ROOT/$d" ] && FD_ROOTS+=("$ROOT/$d"); done
[ ${#FD_ROOTS[@]} -eq 0 ] && FD_ROOTS=("$ROOT")
[ -n "${AFX_FAKE_DATA_ROOT:-}" ] && FD_ROOTS=("$AFX_FAKE_DATA_ROOT")
FD_OUT="$("$DIR/afx-fake-data-lint.sh" "${FD_ROOTS[@]}" 2>&1)"
printf '%s\n' "$FD_OUT" | grep '^CANDIDATE' | head -n "${AFX_FAKE_DATA_MAX_LINES:-10}"
printf '%s\n' "$FD_OUT" | grep -v '^CANDIDATE'
echo "(first ${AFX_FAKE_DATA_MAX_LINES:-10} shown; run afx-fake-data-lint.sh <root> for all)"
echo "GATE afx-fake-data-lint advisory (never blocks)"
echo ""

exit $FAIL
