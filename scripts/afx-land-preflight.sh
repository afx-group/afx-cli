#!/bin/bash
# afx-land-preflight.sh: cheap local pre-check run by afx-land.sh BEFORE any gate is queued (2026-10-28: a 20-minute gate was spent on
# failures a few seconds of checking would have named). Read-only; prints one block per failure and exits 1 if any check failed.
#
#   afx-land-preflight.sh [--root DIR] [--base main]       compares HEAD with origin/<base> (merge-base diff), like afx-land.sh
#
# Checks:
#   1 whitespace    git diff --check (trailing whitespace, space-before-tab, conflict markers git recognises)
#   2 markers       an added line that starts with <<<<<<< or >>>>>>> (an unresolved merge)
#   3 lockfile      only when a package.json or pnpm-lock.yaml changed: `pnpm install --lockfile-only --frozen-lockfile --ignore-scripts`
#                   in a gate slot (the load cap applies). Fails when the lockfile is out of sync with package.json.
#   4 generated     only when the repo declares a check script in the root package.json (check:generated, generated:check, catalog:check,
#                   codegen:check ...) AND node_modules exists: `pnpm run <that script>` in a gate slot. Fails when generated files are
#                   stale; the fix names the repo's own regenerate script when one exists. Never installs anything.
# Every failure prints "PREFLIGHT FAIL <check>: <what>" and "  fix: <exact command>". AFX_PREFLIGHT_PNPM overrides the pnpm binary (tests).
# AFX_LAND_NO_PREFLIGHT=1 (or afx-land.sh --no-preflight) skips it.
# Windows (Git Bash) defaults Python to cp1252: a refusal text with an emoji or non-Latin letters raised UnicodeEncodeError and hid the reason (Lenovo, 2026-11-19).
# Force UTF-8 for every python helper this script (and the scripts it calls) runs, whatever the caller's environment says.
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT="$PWD"; BASE=main
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="$2"; shift 2;;
    --base) BASE="$2"; shift 2;;
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0;;
    *) echo "afx-land-preflight: unknown argument $1" >&2; exit 2;;
  esac
done
cd "$ROOT" || { echo "afx-land-preflight: cannot enter $ROOT" >&2; exit 2; }
PNPM="${AFX_PREFLIGHT_PNPM:-pnpm}"
RANGE="origin/$BASE...HEAD"
CHANGED=$(git diff --name-only "$RANGE" 2>/dev/null)
FAILS=0
fail() {  # fail <check> <what> <fix>
  FAILS=$((FAILS+1)); echo "PREFLIGHT FAIL $1: $2"; echo "  fix: $3"
}
say() { echo "preflight: $*"; }

# 1 whitespace errors
WS=$(git diff --check "$RANGE" 2>&1); WRC=$?
if [ "$WRC" -ne 0 ]; then
  fail "git diff --check" "$(printf '%s\n' "$WS" | head -5 | tr '\n' ' ')" "fix the lines listed by 'git diff --check origin/$BASE...HEAD', then 'git add <those files>' and commit"
fi

# 2 conflict markers on added lines
MK=$(git diff -U0 "$RANGE" 2>/dev/null | awk '/^\+\+\+ /{f=substr($0,7); next} /^\+(<<<<<<<|>>>>>>>)( |$)/{print f; }' | sort -u | head -5 | tr '\n' ' ')
[ -n "$MK" ] && fail "merge-conflict markers" "unresolved <<<<<<< / >>>>>>> lines in: $MK" "open those files, resolve the conflict, remove the markers, 'git add <files>' and commit"

# 3 lockfile in sync with package.json (only when either changed)
if printf '%s\n' "$CHANGED" | grep -Eq '(^|/)(package\.json|pnpm-lock\.yaml|pnpm-workspace\.yaml)$' && [ -f "$ROOT/pnpm-lock.yaml" ]; then
  if command -v "$PNPM" >/dev/null 2>&1; then
    LOCKCMD="$PNPM install --lockfile-only --frozen-lockfile --ignore-scripts"
    LL="$(mktemp "${TMPDIR:-/tmp}/afx-preflight-lock.XXXXXX")"
    if [ -x "$D/afx-gate-run.sh" ] && [ "${AFX_PREFLIGHT_NO_SLOT:-0}" != 1 ]; then
      AFX_GATE_VERBOSE=1 "$D/afx-gate-run.sh" "$ROOT" "preflight-lockfile" -- bash -c "cd '$ROOT' && CI=true $LOCKCMD" > "$LL" 2>&1; LRC=$?
    else
      ( cd "$ROOT" || exit 99; CI=true bash -c "$LOCKCMD" ) > "$LL" 2>&1; LRC=$?
    fi
    # A broken pnpm environment (dangling store symlink, permissions, full disk) is not a lockfile problem; telling the agent
    # "lockfile out of sync" sends it to regenerate a lockfile on another machine (2026-11-13: three PRs stalled on a
    # dangling ~/Library/pnpm/store -> _clones/.caches/pnpm-store link).
    ENVERR=$(grep -m1 -E 'ENOTDIR|EACCES|EPERM|ENOSPC|ENOENT: no such file or directory, (mkdir|open) .*store|ERR_PNPM_UNEXPECTED_STORE' "$LL" 2>/dev/null)
    if [ "$LRC" -ne 0 ] && [ -n "$ENVERR" ]; then
      STORE=$( (cd "$ROOT" && "$PNPM" store path) 2>/dev/null )
      fail "pnpm environment broken (not a lockfile problem)" "$(printf '%s' "$ENVERR" | head -c 240)" "repair this machine's pnpm store, then re-run: check 'ls -la $(dirname "${STORE:-$HOME/Library/pnpm/store}")' for a dangling store symlink and recreate its target directory (mkdir -p <target>); do NOT regenerate the lockfile"
    elif [ "$LRC" -ne 0 ]; then
      fail "lockfile out of sync" "pnpm-lock.yaml does not match package.json ($(grep -E 'ERR_PNPM|frozen|outdated|up to date' "$LL" | head -2 | tr '\n' ' '))" "pnpm install --lockfile-only   (then: git add pnpm-lock.yaml package.json && git commit)"
    else say "lockfile in sync (frozen lockfile-only install EXIT 0)"; fi
    rm -f "$LL"
  else
    say "lockfile check skipped: $PNPM not found on PATH (the gate installs with a frozen lockfile anyway)"
  fi
fi

# 4 generated files fresh, when the repo declares a check script
if [ -f "$ROOT/package.json" ] && [ -d "$ROOT/node_modules" ] && command -v "$PNPM" >/dev/null 2>&1; then
  SCRIPT_NAMES=$(python3 -I -X utf8 -c 'import json,sys
d=json.load(open(sys.argv[1], encoding="utf-8-sig")).get("scripts",{})
print("\n".join(d))' "$ROOT/package.json" 2>/dev/null)
  CHK=""; for c in check:generated generated:check check:generate generate:check check-generated catalog:check check:catalog codegen:check check:codegen gen:check check:gen; do
    printf '%s\n' "$SCRIPT_NAMES" | grep -qx "$c" && { CHK="$c"; break; }
  done
  if [ -n "$CHK" ]; then
    REGEN=""; for r in regenerate generate gen codegen catalog:generate generate:catalog regen; do printf '%s\n' "$SCRIPT_NAMES" | grep -qx "$r" && { REGEN="$r"; break; }; done
    GL="$(mktemp "${TMPDIR:-/tmp}/afx-preflight-gen.XXXXXX")"
    if [ -x "$D/afx-gate-run.sh" ] && [ "${AFX_PREFLIGHT_NO_SLOT:-0}" != 1 ]; then
      AFX_GATE_VERBOSE=1 "$D/afx-gate-run.sh" "$ROOT" "preflight-generated" -- bash -c "cd '$ROOT' && CI=true $PNPM run $CHK" > "$GL" 2>&1; GRC=$?
    else
      ( cd "$ROOT" || exit 99; CI=true bash -c "$PNPM run $CHK" ) > "$GL" 2>&1; GRC=$?
    fi
    if [ "$GRC" -ne 0 ]; then
      if [ -n "$REGEN" ]; then FIXC="$PNPM run $REGEN, then git add <the regenerated files> and commit"
      else FIXC="run the generator '$CHK' names, then git add <the regenerated files> and commit"; fi
      fail "generated files stale" "'$PNPM run $CHK' exited $GRC ($(tail -n 2 "$GL" | tr '\n' ' ' | cut -c1-200))" "$FIXC"
    else say "generated files fresh ('$PNPM run $CHK' EXIT 0)"; fi
    rm -f "$GL"
  fi
fi

if [ "$FAILS" -gt 0 ]; then echo "PREFLIGHT: $FAILS check(s) failed. Nothing was gated, pushed or merged; fix the above and re-run afx-land.sh."; exit 1; fi
say "all checks passed"
exit 0
