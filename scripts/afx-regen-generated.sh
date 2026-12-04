#!/bin/bash
# afx-regen-generated.sh: finish a merge of origin/main whose ONLY conflicts are generated files (KB-001).
#
#   afx-regen-generated.sh [--repo-root DIR] [--slug SLUG] [--registry FILE] [--dry-run]
#
# Run inside a merge that stopped on conflicts. It
#   1 lists the conflicted paths; every one must match a row of registry/generated-files.txt for this repo, else it changes NOTHING and exits 1
#      (a human resolves a conflict in a file that is not purely derived)
#   2 takes main's version of each conflicted file (git checkout --theirs: during `git merge origin/main`, theirs = main)
#   3 installs dependencies once if a matching row needs them and node_modules is missing (AFX_REGEN_INSTALL_CMD overrides the command)
#   4 runs each distinct generator command once, in registry order, at the repo root; any failure exits 1
#   5 stages the conflicted paths plus any tracked file the generators changed that matches a registry row (explicit paths, never -A)
# The caller commits (git commit --no-edit) or, on exit 1, runs `git merge --abort`. Never pushes, never touches the gate.
# Exit: 0 resolved and staged (--dry-run: resolvable), 1 not resolvable (reasons on stderr), 2 usage.
# Env: AFX_REGEN_REGISTRY (registry file), AFX_REGEN=0 disables the merge helper (afx-land-merge.sh), not this script.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT=""; SLUG=""; REG="${AFX_REGEN_REGISTRY:-$HERE/registry/generated-files.txt}"; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo-root) ROOT="${2:-}"; shift 2;;
    --slug) SLUG="${2:-}"; shift 2;;
    --registry) REG="${2:-}"; shift 2;;
    --dry-run) DRY=1; shift;;
    -h|--help) sed -n 2,17p "$0"; exit 0;;
    *) echo "afx-regen: unknown argument $1" >&2; exit 2;;
  esac
done
[ -f "$REG" ] || { echo "afx-regen: no registry at $REG" >&2; exit 1; }
[ -n "$ROOT" ] || ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "afx-regen: not in a git repo" >&2; exit 2; }
cd "$ROOT" || exit 2
if [ -z "$SLUG" ]; then
  SLUG="$(git remote get-url origin 2>/dev/null | sed -e 's#/*$##' -e 's#\.git$##' -e 's#.*/##')"
fi

CONF="$(git diff --name-only --diff-filter=U)"
[ -n "$CONF" ] || { echo "afx-regen: no conflicted files (is a merge in progress?)" >&2; exit 1; }

ROWS="$(grep -vE '^[[:space:]]*(#|$)' "$REG" | awk -F'@@' -v s="$SLUG" '$1==s || $1=="*"')"
[ -n "$ROWS" ] || { echo "afx-regen: no registry rows for repo '$SLUG'" >&2; exit 1; }

# 1 classify (no changes yet)
UNMATCHED=""; USED_CMDS=""; NEED_INSTALL=0; PATTERNS=""
while IFS= read -r r; do
  PATTERNS="$PATTERNS
$(printf '%s' "$r" | awk -F'@@' '{print $2}')"
done <<EOF
$ROWS
EOF
while IFS= read -r f; do
  [ -n "$f" ] || continue
  hit=0
  while IFS= read -r r; do
    pat="$(printf '%s' "$r" | awk -F'@@' '{print $2}')"
    if printf '%s\n' "$f" | grep -Eq -- "$pat"; then hit=1; break; fi
  done <<EOF
$ROWS
EOF
  [ "$hit" = 1 ] || UNMATCHED="$UNMATCHED $f"
done <<EOF
$CONF
EOF
if [ -n "$UNMATCHED" ]; then
  echo "afx-regen: not resolvable automatically; these conflicted files are not generated files:$UNMATCHED" >&2
  exit 1
fi

# rows actually needed, in registry order, each distinct command once
CMD_FILE="$(mktemp "${TMPDIR:-/tmp}/afx-regen.XXXXXX")"; trap 'rm -f "$CMD_FILE"' EXIT
while IFS= read -r r; do
  pat="$(printf '%s' "$r" | awk -F'@@' '{print $2}')"
  cmd="$(printf '%s' "$r" | awk -F'@@' '{print $3}')"
  inst="$(printf '%s' "$r" | awk -F'@@' '{print $4}')"
  used=0
  while IFS= read -r f; do
    [ -n "$f" ] && printf '%s\n' "$f" | grep -Eq -- "$pat" && { used=1; break; }
  done <<EOF
$CONF
EOF
  [ "$used" = 1 ] || continue
  [ "$inst" = yes ] && NEED_INSTALL=1
  grep -qxF -- "$cmd" "$CMD_FILE" 2>/dev/null || printf '%s\n' "$cmd" >> "$CMD_FILE"
done <<EOF
$ROWS
EOF

if [ "$DRY" = 1 ]; then
  echo "afx-regen: resolvable. Conflicted generated files:"; printf '  %s\n' $CONF
  echo "afx-regen: would run:"; sed 's/^/  /' "$CMD_FILE"
  exit 0
fi

# 2 take main's version
while IFS= read -r f; do
  [ -n "$f" ] || continue
  git checkout --theirs -- "$f" 2>/dev/null || { echo "afx-regen: main has no version of $f (deleted?); a human resolves this one" >&2; exit 1; }
done <<EOF
$CONF
EOF

# 3 install once if needed
if [ "$NEED_INSTALL" = 1 ] && [ ! -d node_modules ]; then
  echo "afx-regen: installing dependencies (a generator needs them)" >&2
  if [ -n "${AFX_REGEN_INSTALL_CMD:-}" ]; then bash -c "$AFX_REGEN_INSTALL_CMD" >&2 || { echo "afx-regen: install failed" >&2; exit 1; }
  else CI=true pnpm install --frozen-lockfile --silent >&2 || { echo "afx-regen: install failed" >&2; exit 1; }; fi
fi

# 4 run each generator once
while IFS= read -r cmd; do
  [ -n "$cmd" ] || continue
  echo "afx-regen: running: $cmd" >&2
  bash -c "$cmd" >&2 || { echo "afx-regen: generator failed: $cmd" >&2; exit 1; }
done < "$CMD_FILE"

# 5 stage explicit paths: the conflicted files plus tracked files a generator changed that match a registry pattern
ADD=""
while IFS= read -r f; do [ -n "$f" ] && ADD="$ADD
$f"; done <<EOF
$CONF
EOF
while IFS= read -r f; do
  [ -n "$f" ] || continue
  while IFS= read -r pat; do
    [ -n "$pat" ] && printf '%s\n' "$f" | grep -Eq -- "$pat" && { ADD="$ADD
$f"; break; }
  done <<EOF
$PATTERNS
EOF
done <<EOF
$(git ls-files -m)
EOF
printf '%s\n' "$ADD" | grep -v '^$' | sort -u | while IFS= read -r f; do git add -- "$f"; done
echo "afx-regen: resolved by regeneration:$(printf ' %s' $CONF)" >&2
exit 0
