#!/bin/bash
# afx-land-reuse.sh: decides whether a passing gate still holds after origin/<base> moved (sourced by afx-land.sh).
#   afx_land_reuse_reason "<files that moved on base>" "<files this change touches>"
# Prints a one-line reason and returns 0 when the gate may be reused; prints nothing and returns 1 when the full gate must re-run.
# Reuse only when the two file sets live in different top-level units (artifacts/<x>, packages/<x>, apps/<x>, or the first path segment)
# and neither side touches lib/, a root file, a lockfile, a workspace or tsconfig file, CI, .afx/, or the guard scripts.

# Windows (Git Bash) defaults Python to cp1252: a refusal text with an emoji or non-Latin letters raised UnicodeEncodeError and hid the reason (Lenovo, 2026-11-19).
# Force UTF-8 for every python helper this script (and the scripts it calls) runs, whatever the caller's environment says.
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
_afx_reuse_risky() {
  printf '%s\n' "$1" | grep -Eq '^(lib/|\.github/|\.afx/|scripts/afx-guard/|[^/]+$)|(^|/)(package\.json|pnpm-lock\.yaml|pnpm-workspace\.yaml|tsconfig[^/]*\.json|main-gates\.txt)$'
}
_afx_reuse_units() {
  printf '%s\n' "$1" | awk -F/ 'NF>1{ if ($1=="artifacts"||$1=="packages"||$1=="apps") print $1"/"$2; else print $1 }' | sort -u
}
afx_land_reuse_reason() {
  local moved="$1" changed="$2" um uc
  [ -n "$moved" ] && [ -n "$changed" ] || return 1
  _afx_reuse_risky "$moved" && return 1
  _afx_reuse_risky "$changed" && return 1
  um=$(_afx_reuse_units "$moved"); uc=$(_afx_reuse_units "$changed")
  [ -n "$um" ] && [ -n "$uc" ] || return 1
  [ -z "$(comm -12 <(printf '%s\n' "$um") <(printf '%s\n' "$uc"))" ] || return 1
  echo "origin moved only in other units ($(printf '%s' "$um" | tr '\n' ' ')), this change touches ($(printf '%s' "$uc" | tr '\n' ' ')); no shared lib, lockfile, workspace, tsconfig or CI file on either side"
}

# afx_land_ratchet_scopes "<baseline file>" "<files this change touches>"
# Path-scoped ratchet (2026-10-26): when every changed file sits inside the directory of a leaf app scope (artifacts/<x>) in the
# baseline and none is a risky shared file (lib/, root file, lockfile, workspace/tsconfig, CI, .afx/, guard scripts), only those scopes
# can be affected by this change, so the ratchet need only run them. Prints the scope names (space separated); prints nothing and
# returns 1 when the whole baseline must run (anything shared, unmatched, a library, or no python3).
afx_land_ratchet_scopes() {
  local base="$1" changed="$2" py=""
  [ -f "$base" ] && [ -n "$changed" ] || return 1
  _afx_reuse_risky "$changed" && return 1
  for c in python3 python; do command -v "$c" >/dev/null 2>&1 && py="$c" && break; done
  [ -n "$py" ] || return 1
  printf '%s\n' "$changed" | "$py" -c '
import json, sys
scopes = json.load(open(sys.argv[1], encoding="utf-8-sig")).get("scopes", {})
leaf = {n: s.get("dir", "") for n, s in scopes.items() if s.get("dir", "").startswith("artifacts/")}
hit = set()
for f in (l.strip() for l in sys.stdin):
    if not f: continue
    m = [n for n, d in leaf.items() if f == d or f.startswith(d + "/")]
    if not m: sys.exit(1)
    hit.add(m[0])
if not hit: sys.exit(1)
print(" ".join(sorted(hit)))
' "$base"
}
