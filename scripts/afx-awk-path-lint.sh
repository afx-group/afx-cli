#!/bin/bash
# afx-awk-path-lint.sh: fail `awk '{print $N}'`-style field extraction
# applied to command output that can contain a path (worktree list, find,
# ls, or any line that visibly carries a filesystem path) inside
# scripts/afx-guard.
#
#   scripts/afx-guard/afx-awk-path-lint.sh [scripts/afx-guard-dir ...]
#     (default: this script's own directory)
#
# A-XPLAT-13 (hub #206, afx-worktree-clean.sh): awk splits on whitespace, so
# a worktree path containing a space ("How To Raise") was silently truncated
# to "How" — nothing errored, the tool just reported/acted on the wrong
# path. Use `sed -n 's/^prefix //p'` to take "everything after a known
# prefix" instead; see afx-fragment-audit.sh / afx-preserve-all.sh /
# afx-worktree-clean.sh for the fixed pattern.
#
# Deliberately scoped, not a blanket "awk print $N" ban: afx-lock.sh (pid
# extraction), afx-platform.sh (numeric disk/load/memory fields) and
# afx-sim-check.sh all use `awk '{print $N}'` correctly on fixed-format,
# space-free numeric/token output — those are NOT path-bearing and are not
# flagged. This only flags awk piped directly from a command whose output is
# a filesystem path (worktree list/add/remove, find, ls, realpath, pwd,
# dirname/basename), which is exactly the class of value that can contain
# spaces on this portfolio (repo names like "How To Raise", "Park Your Pup").
#
#   scripts/afx-guard/afx-awk-path-lint.sh [dir-or-file ...]   (default: scripts/afx-guard)
#
#   Files are scanned in one grep pass (not one process per file); the
#   pre-commit hook passes only the staged files.
set -u
DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$DIR/afx-platform.sh" || { echo "$(basename "$0"): cannot source afx-platform.sh" >&2; exit 2; }

# Machinery check: a missing tool must fail loudly (exit 2), never look like a clean pass.
for _c in find sort xargs awk grep; do
  command -v "$_c" >/dev/null 2>&1 || { echo "afx-awk-path-lint: required command '$_c' not found (lint cannot run)" >&2; exit 2; }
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
[ ${#ROOTS[@]} -eq 0 ] && ROOTS=("$DIR")

PATH_SOURCE_RE='(worktree (list|add|remove)|find[[:space:]]|[[:space:]]ls[[:space:]]|realpath|dirname|basename|[[:space:]]pwd([[:space:]]|$))'
AWK_PRINT_RE='awk[^|]*print[[:space:]]+\$[0-9]'

FILES=()
while IFS= read -r _f; do FILES+=("$_f"); done < <(for root in "${ROOTS[@]}"; do
  if [ "${AFX_LINT_STAGED:-0}" = "1" ] && [ -d "$root" ] && git -C "$root" rev-parse --show-toplevel >/dev/null 2>&1; then
    staged_files_for_root "$root"; continue
  fi
  find "$root" \( -name node_modules -o -name .git -o -path "$root/*/.claude/worktrees/*" \) -prune -o -type f \( -name "*.sh" -o -name "*.bash" \) -print 2>/dev/null
done | sort -u)

HITS=0
if [ ${#FILES[@]} -gt 0 ]; then
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    echo "AWK_ON_PATH $hit"
    HITS=$((HITS + 1))
  done < <(printf '%s\0' "${FILES[@]+"${FILES[@]}"}" | xargs -0 grep -nHE "$PATH_SOURCE_RE" 2>/dev/null | grep -E "$AWK_PRINT_RE")
fi

echo "afx-awk-path-lint: $HITS awk-print-on-path-output pattern(s) found (see A-XPLAT-13)."
[ "$HITS" -gt 0 ] && exit 1
exit 0
