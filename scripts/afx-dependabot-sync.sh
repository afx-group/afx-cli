#!/bin/bash
# afx-dependabot-sync.sh: put the AFX standard .github/dependabot.yml into a repo (2026-11-08, "49 open PRs, 25 of them dependabot majors nobody owned").
#   afx-dependabot-sync.sh [--write] <repo-path>   write .github/dependabot.yml from dependabot/dependabot.venture.yml (default)
#   afx-dependabot-sync.sh --check <repo-path>     read-only; exit 1 if the file is missing or differs (a skipped custom file counts as current)
#   afx-dependabot-sync.sh --list                  print the managed file (repo-relative)
# Standard: weekly (monday), ONE grouped PR for minor+patch, semver-major ignored (majors are listed once a month by afx-major-digest.mjs instead of opening
# bot PRs), framework-coupled minors held (Expo / React Native), open-pull-requests-limit 5, no target-branch (everything lands on main).
# Safety: an existing file that is NOT marked "AFX-DEPENDABOT-STANDARD" and declares an ecosystem other than npm at "/" (pip, gradle, a sub-directory...)
# is custom work: it is left alone and reported as SKIP (review by hand). An unmarked npm-only file is replaced. Never runs git, never deletes.
# Roll out to every repo: afx-propagate.sh dependabot --apply (one config-only PR per repo, landed one at a time).
# Exit: 0 ok / in sync, 1 drift (--check only), 2 usage error.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="${AFX_DEPENDABOT_SRC:-$HERE/dependabot/dependabot.venture.yml}"
MODE=write; REPO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --write) MODE=write;; --check) MODE=check;; --list) MODE=list;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    -*) echo "afx-dependabot-sync: unknown option $1" >&2; exit 2;;
    *) REPO="$1";;
  esac; shift
done
REL=".github/dependabot.yml"
[ "$MODE" = list ] && { echo "$REL"; exit 0; }
[ -n "$REPO" ] && [ -d "$REPO" ] || { echo "usage: afx-dependabot-sync.sh [--write|--check] <repo-path>" >&2; exit 2; }
[ -f "$SRC" ] || { echo "afx-dependabot-sync: standard not found: $SRC" >&2; exit 2; }
DEST="$REPO/$REL"
custom() {  # 0 when the existing file is custom work we must not overwrite
  [ -f "$DEST" ] || return 1
  grep -q 'AFX-DEPENDABOT-STANDARD' "$DEST" && return 1
  grep -E '^[[:space:]]*-?[[:space:]]*package-ecosystem:' "$DEST" | grep -vE 'package-ecosystem:[[:space:]]*"?npm"?[[:space:]]*$' | grep -q . && return 0
  # every directory must be "/" for an npm-only file to be replaced
  grep -E '^[[:space:]]*directory:' "$DEST" | grep -vE 'directory:[[:space:]]*"?/"?[[:space:]]*$' | grep -q . && return 0
  return 1
}
if [ "$MODE" = check ]; then
  if custom; then echo "afx-dependabot-sync: SKIP $REL is custom (non-npm ecosystem or sub-directory): review by hand"; exit 0; fi
  if [ -f "$DEST" ] && cmp -s "$SRC" "$DEST"; then echo "afx-dependabot-sync: $REL is current"; exit 0; fi
  echo "afx-dependabot-sync: $REL ${DEST:+differs or is missing}"; exit 1
fi
if custom; then echo "afx-dependabot-sync: SKIP $REL is custom (non-npm ecosystem or sub-directory): review by hand"; exit 0; fi
mkdir -p "$REPO/.github" && cp "$SRC" "$DEST" && echo "afx-dependabot-sync: wrote $REL"
exit 0
