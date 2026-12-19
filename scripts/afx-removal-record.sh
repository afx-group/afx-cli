#!/bin/bash
# afx-removal-record.sh: SOURCE this file. Two small helpers shared by every AFX script that creates or deletes a worktree / gate dir.
#
#   afx_owner_marker_write <dir> <script>   write the ownership marker: <git-dir>/afx-owner for a git checkout/worktree, <dir>/.afx-owner otherwise.
#                                           Content (no pid, no secrets): creator=<script>, created=<ISO-UTC>, by=<script>. Best effort, always returns 0.
#   afx_owner_marker_has <dir>              0 when the dir carries a marker whose by= line names an afx script (afx-*), else 1.
#   afx_unique_work <dir> [base-ref]        0 (and prints a short detail) when git cannot prove the checkout holds nothing unique: uncommitted or
#                                           untracked files, or a tip that is not an ancestor of base-ref (default refs/remotes/origin/main). 1 = proven empty.
#                                           A dir that is not a git checkout is never provable: returns 0.
#   afx_removed_log <verb> <path> <branch|-> <head|-> <reason>   append ONE tab-separated line to the removal ledger:
#                                           ISO-UTC time, verb/script, absolute path, branch, head sha, reason, pid.
#                                           Ledger: $AFX_REMOVED_LOG, default ~/.afx/logs/removed-worktrees.log. A write failure warns on stderr, never aborts.
#   afx_removed_snapshot <dir>              sets RS_BRANCH and RS_HEAD ('-' when unknown) so the caller can log AFTER the directory is gone.
# The remote (Replit) copies of these helpers live in afx-remote-ops-remote.sh (ledger ~/.afx-ops/removed.log) and in the afx-remote-gate.sh heredoc.
# Removal ledger lines are one per removal; the file is append-only and never rotated by these scripts.

# R83: standard ~/.afx paths come from the registry (afx_home), never a literal
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
afx_owner_gitdir() {  # $1 dir -> absolute git dir on stdout, or nothing
  git -C "$1" rev-parse --absolute-git-dir 2>/dev/null
}
afx_owner_marker_write() {
  local d="$1" s="${2:-unknown}" gd f
  [ -d "$d" ] || return 0
  gd="$(afx_owner_gitdir "$d")"
  if [ -n "$gd" ] && [ -d "$gd" ]; then f="$gd/afx-owner"; else f="$d/.afx-owner"; fi
  { printf 'creator=%s\ncreated=%s\nby=%s\n' "$s" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$s" > "$f"; } 2>/dev/null \
    || echo "afx-owner-marker: could not write $f" >&2
  return 0
}
afx_owner_marker_has() {
  local d="$1" gd f
  gd="$(afx_owner_gitdir "$d")"
  if [ -n "$gd" ] && [ -f "$gd/afx-owner" ]; then f="$gd/afx-owner"; elif [ -f "$d/.afx-owner" ]; then f="$d/.afx-owner"; else return 1; fi
  grep -Eq '^by=afx-' "$f" 2>/dev/null
}
afx_unique_work() {
  local d="$1" base="${2:-refs/remotes/origin/main}" n
  git -C "$d" rev-parse --git-dir >/dev/null 2>&1 || { echo "not-a-git-checkout"; return 0; }
  n=$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  [ "${n:-0}" = 0 ] || { echo "uncommitted-or-untracked=$n"; return 0; }
  git -C "$d" merge-base --is-ancestor HEAD "$base" 2>/dev/null || { echo "tip-not-in-$(basename "$base")"; return 0; }
  return 1
}
afx_removed_snapshot() {
  RS_BRANCH="$(git -C "$1" branch --show-current 2>/dev/null)"; [ -n "$RS_BRANCH" ] || RS_BRANCH="-"
  RS_HEAD="$(git -C "$1" rev-parse --short=12 HEAD 2>/dev/null)"; [ -n "$RS_HEAD" ] || RS_HEAD="-"
}
afx_removed_log() {
  local f="${AFX_REMOVED_LOG:-$(afx_home logs)/removed-worktrees.log}" ts v p b h r
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  v="$(printf '%s' "$1" | tr '\t\n' '  ')"; p="$(printf '%s' "$2" | tr '\t\n' '  ')"
  b="$(printf '%s' "${3:--}" | tr '\t\n' '  ')"; h="$(printf '%s' "${4:--}" | tr '\t\n' '  ')"; r="$(printf '%s' "${5:--}" | tr '\t\n' '  ')"
  ( umask 077; mkdir -p "$(dirname "$f")" 2>/dev/null; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "$v" "$p" "${b:--}" "${h:--}" "${r:--}" "$$" >> "$f" ) 2>/dev/null \
    || echo "afx-removed-log: WARNING could not append to $f" >&2
  return 0
}
