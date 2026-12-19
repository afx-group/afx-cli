#!/bin/bash
# afx-tracked-build-lint.sh: fail when git TRACKS build, test or report output.
#
#   scripts/afx-guard/afx-tracked-build-lint.sh [repo-root ...]            (default: the repo containing the cwd)
#   scripts/afx-guard/afx-tracked-build-lint.sh --ref origin/main <root>   count the files tracked at a ref instead of HEAD
#   scripts/afx-guard/afx-tracked-build-lint.sh --count-only <root>        print only the number (for scripts; exit 0)
#
# Rule (every repo's AGENTS.md): no build, test or report output in git. Tracked means any path under dist/, build/,
# test-results/ or .gate-logs/ at any depth. Read-only: it only runs `git ls-files` / `git ls-tree`.
# Exceptions: <repo>/.afx/tracked-build-allow.txt, one glob per line (bash `case` pattern, `*` also crosses `/`).
# Every pattern needs a reason: a comment line `# why` directly above it, or a trailing `# why` on the same line.
# An allowlist pattern without a reason is itself an error. Blank lines and comment-only lines are ignored.
# Output: one line per repo `<name>: <N> tracked build file(s) (<A> allowed)`; exit 1 when any repo has N > 0 or a bad
# allowlist, exit 2 on a usage or non-repo error. See docs/BUILD_OUTPUT_POLICY.md in afx-template.
# Portable to bash 3.2 / Git Bash.
set -u

REF=""; COUNT_ONLY=0; ROOTS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF="${2:-}"; [ -n "$REF" ] || { echo "afx-tracked-build-lint: --ref needs a value" >&2; exit 2; }; shift 2;;
    --count-only) COUNT_ONLY=1; shift;;
    -h|--help) sed -n 2,16p "$0"; exit 0;;
    -*) echo "afx-tracked-build-lint: unknown option $1" >&2; exit 2;;
    *) ROOTS+=("$1"); shift;;
  esac
done
[ ${#ROOTS[@]} -eq 0 ] && ROOTS=("$(git rev-parse --show-toplevel 2>/dev/null || pwd)")

is_build_path() { case "/$1" in */dist/*|*/build/*|*/test-results/*|*/.gate-logs/*) return 0;; esac; return 1; }

FAIL=0
for root in "${ROOTS[@]}"; do
  if ! git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then echo "afx-tracked-build-lint: $root is not a git repo" >&2; exit 2; fi
  name=$(basename "$(git -C "$root" rev-parse --show-toplevel)")

  # allowlist (working tree copy), with the reason rule
  PATS=(); BAD=0; prev_comment=0; allow="$root/.afx/tracked-build-allow.txt"
  if [ -f "$allow" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      t="${line#"${line%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
      case "$t" in
        "") prev_comment=0; continue;;
        "#"*) prev_comment=1; continue;;
      esac
      pat="${t%%[[:space:]]#*}"; pat="${pat%"${pat##*[![:space:]]}"}"
      if [ "$pat" != "$t" ] || [ "$prev_comment" = 1 ]; then PATS+=("$pat"); else
        echo "$name: allowlist entry has no reason (add a '# why' line above or after it): $t" >&2; BAD=1
      fi
      prev_comment=0
    done < "$allow"
  fi

  N=0; A=0; SAMPLE=""
  while IFS= read -r -d '' f; do
    is_build_path "$f" || continue
    ok=0
    for p in ${PATS[@]+"${PATS[@]}"}; do
      # shellcheck disable=SC2254
      case "$f" in $p) ok=1; break;; esac
    done
    if [ "$ok" = 1 ]; then A=$((A+1)); else
      N=$((N+1)); [ "$N" -le 3 ] && SAMPLE="$SAMPLE $f"
    fi
  done < <(if [ -n "$REF" ]; then git -C "$root" ls-tree -r -z --name-only "$REF" 2>/dev/null; else git -C "$root" ls-files -z; fi)

  if [ "$COUNT_ONLY" = 1 ]; then echo "$N"; continue; fi
  echo "$name: $N tracked build file(s) ($A allowed)"
  if [ "$N" -gt 0 ]; then FAIL=1; echo "  e.g.:$SAMPLE" >&2; fi
  [ "$BAD" = 1 ] && FAIL=1
done
[ "$COUNT_ONLY" = 1 ] && exit 0
[ "$FAIL" = 1 ] && exit 1
exit 0
