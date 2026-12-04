#!/bin/bash
# afx-worktree-remove.sh: Claude Code WorktreeRemove hook, pair of afx-worktree-create.sh. Plain `git worktree remove` (never --force, so a
# dirty worktree is kept and the hook fails loudly). Input JSON: "worktree_path" (falls back to "path").
set -u
IN="$(cat)"
P="$(printf '%s' "$IN" | sed -n 's/.*"worktree_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
[ -n "$P" ] || P="$(printf '%s' "$IN" | sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
[ -n "$P" ] && [ -d "$P" ] || exit 0
case "$P" in */wt/*|*/.claude/worktrees/*) ;; *) echo "afx-worktree-remove: refusing a path outside wt/ or .claude/worktrees/: $P" >&2; exit 2;; esac
git -C "$P" worktree remove "$P" >&2 || { echo "afx-worktree-remove: kept $P (dirty or locked; resolve by hand)" >&2; exit 3; }
