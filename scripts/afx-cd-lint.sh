#!/bin/bash
# afx-cd-lint.sh: find bare `cd` calls — ones with no `|| exit`/`|| return`
# guard — in our own shell scripts AND in agent-authored heredoc templates
# (the `cat <<EOF ... cd ... EOF` blocks that get shipped to a Replit repl
# over SSH). A coordinator slip committed onto a MAIN checkout on
# 2026-09-27 because a worktree-creation heredoc `cd`'d into a path without
# checking the worktree actually got created first — this script is the
# grep-based guard against a repeat.
#
#   scripts/afx-guard/afx-cd-lint.sh [path-or-root ...]   (default: repo root)
#
# Exit 0: no bare `cd` found. Exit 1: at least one found (printed as
# file:line). This is intentionally a blunt grep, not a shell parser — it
# will have false positives on a `cd` that IS guarded on the next line
# rather than the same line (e.g. `if ! cd "$X"; then exit; fi` across
# lines), and on a `cd` inside a string/comment. Treat a hit as "go look",
# not an automatic bug; the pattern this actually catches (a raw `cd $dir`
# with nothing after it) has caused two real incidents in this portfolio
# (L-015's HTR workspace commit, and the 2026-09-27 main-checkout commit),
# so a few false positives are an acceptable cost for catching those.
#
#   Arguments may be directories (searched recursively) or individual files
#   (the pre-commit hook passes only the staged files). Every file is read in
#   ONE awk pass (not one process per file), and nothing is written to /tmp.
#
# A "safe" cd line: followed on the SAME line by `||` guard logic, or `cd -`
# (return to OLDPWD), or inside a comment. We flag anything that is NOT that.
set -u

# History / imported material that is not live code: never scanned (matched anywhere in a file's path).
# Add a directory here (trailing slash, repo-relative) to exclude it from every mode (full, staged, advisory).
EXCLUDE_PATHS=(
  "artifacts/afx-website/docs/archive/"   # archived legacy docs and scripts
  "ops/readiness/_readiness/"             # generated readiness history
  "_imports/"                             # imported third-party / legacy exports
)
EXCLUDE_RE="(^|/)($(printf '%s|' "${EXCLUDE_PATHS[@]}" | sed 's/|$//'))"

DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$DIR/afx-platform.sh" || { echo "$(basename "$0"): cannot source afx-platform.sh" >&2; exit 2; }

# Machinery check: a missing tool must fail loudly (exit 2), never look like a clean pass.
for _c in find sort xargs awk grep; do
  command -v "$_c" >/dev/null 2>&1 || { echo "afx-cd-lint: required command '$_c' not found (lint cannot run)" >&2; exit 2; }
done

# AFX_LINT_STAGED=1 (pre-commit hook): scan only files staged in the git work tree containing the root, never a tree walk.
# Prints staged .sh/.bash files under a directory root (as root-relative paths joined to root); returns 1 if not staged-mode/not git.
staged_files_for_root() {
  local root="$1" f
  [ "${AFX_LINT_STAGED:-0}" = "1" ] || return 1
  [ -d "$root" ] || return 1
  git -C "$root" rev-parse --show-toplevel >/dev/null 2>&1 || return 1
  git -C "$root" diff --cached --relative --name-only --diff-filter=ACMR -- . 2>/dev/null \
    | grep -E '\.(sh|bash)$' | grep -vE '(^|/)(node_modules|dist|Pods|build)/|(^|/)\.claude/worktrees/' \
    | while IFS= read -r f; do printf '%s\n' "${root%/}/$f"; done
  return 0
}

ROOTS=("$@")
[ ${#ROOTS[@]} -eq 0 ] && ROOTS=(".")

# *.sh / *.bash files under each root (a file root is itself if it matches).
SH_FILES=()
while IFS= read -r _f; do SH_FILES+=("$_f"); done < <(for root in "${ROOTS[@]}"; do
  if [ "${AFX_LINT_STAGED:-0}" = "1" ] && [ -d "$root" ] && git -C "$root" rev-parse --show-toplevel >/dev/null 2>&1; then
    staged_files_for_root "$root"; continue
  fi
  find "$root" \
    \( -name node_modules -o -name .git -o -name Pods -o -name build -o -path "$root/.claude/worktrees/*" -o -path "$root/*/.claude/worktrees/*" -o -path "*/dist/*" \) -prune -o \
    -type f \( -name "*.sh" -o -name "*.bash" \) -print 2>/dev/null
done | sort -u | grep -vE "$EXCLUDE_RE")

HITS=0
if [ ${#SH_FILES[@]} -gt 0 ]; then
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    echo "BARE_CD $hit"
    HITS=$((HITS + 1))
  done < <(printf '%s\0' "${SH_FILES[@]}" | xargs -0 awk '
    {
      line = $0
      code = line
      sub(/^[[:space:]]*#.*/, "", code)
      if (code ~ /(^|[;&|[:space:]])cd([[:space:]]|$)/) {
        if (code !~ /\|\|/ && code !~ /^[[:space:]]*cd[[:space:]]+-([[:space:]]|$)/) {
          print FILENAME ":" FNR ":" line
        }
      }
    }' 2>/dev/null)
fi

# Advisory: bare cd inside heredoc templates in *.md / *.mjs / *.py (printed, not counted).
DOC_FILES=()
# advisory tree walk is skipped in staged (pre-commit) mode
[ "${AFX_LINT_STAGED:-0}" = "1" ] || while IFS= read -r _f; do DOC_FILES+=("$_f"); done < <(for root in "${ROOTS[@]}"; do
  find "$root" \( -name node_modules -o -name .git \) -prune -o -type f \( -name "*.md" -o -name "*.mjs" -o -name "*.py" \) -print 2>/dev/null
done | sort -u | grep -vE "$EXCLUDE_RE")
if [ ${#DOC_FILES[@]} -gt 0 ]; then
  printf '%s\0' "${DOC_FILES[@]}" \
    | xargs -0 grep -lE "<<[-~]?['\"]?[A-Za-z_]+['\"]?" 2>/dev/null \
    | tr '\n' '\0' \
    | xargs -0 -r awk '
      FNR == 1 { in_heredoc = 0 }
      /<<[-~]?['"'"'"]?[A-Za-z_]+['"'"'"]?/ { in_heredoc = 1 }
      in_heredoc {
        code = $0
        sub(/^[[:space:]]*#.*/, "", code)
        if (code ~ /(^|[;&|[:space:]])cd([[:space:]]|$)/ && code !~ /\|\|/ && code !~ /^[[:space:]]*cd[[:space:]]+-([[:space:]]|$)/) {
          print "BARE_CD_IN_HEREDOC " FILENAME ":" FNR ":" $0
        }
      }' 2>/dev/null
fi

echo "afx-cd-lint: $HITS bare 'cd' found in *.sh/*.bash (heredoc-in-other-filetypes hits, if any, printed above are advisory only and not counted)."
[ "$HITS" -gt 0 ] && exit 1
exit 0
