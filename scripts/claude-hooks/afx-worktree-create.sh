#!/bin/bash
# afx-worktree-create.sh: Claude Code WorktreeCreate hook (replaces Claude Code's default worktree creation).
# Why: on a Replit repl, Claude Code sessions run INSIDE ~/workspace and the default location <repo>/.claude/worktrees/<name> lands in the
# directory Replit packages into the deployment image (limit 8 GiB). 2026-10-26: one venture had 14.7 GiB of worktrees there, Hub's Publish failed.
#   Replit (REPL_ID set, or the repo root is ~/workspace):  worktree goes to $HOME/wt/<repo>/<name>   (outside the workspace)
#   everywhere else (Mac):                                  <repo>/.claude/worktrees/<name>          (the existing AFX location policy)
# Input: hook JSON on stdin (uses "name" and "cwd"). Output: the worktree path on stdout (only that). Branch: worktree-<name> off origin's
# default branch. Diagnostics go to stderr. Non-zero exit makes Claude Code fail the creation, so any problem exits non-zero.
# Test: bash scripts/afx-guard/claude-hooks/afx-worktree-create.test.sh
set -u
IN="$(cat)"
jget() { printf '%s' "$IN" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -1; }
NAME="$(jget name)"; CWD="$(jget cwd)"; [ -n "$CWD" ] || CWD="${CLAUDE_PROJECT_DIR:-$PWD}"
NAME="$(printf '%s' "${NAME:-wt-$(date +%s)}" | tr -c 'A-Za-z0-9._-\n' '-' | cut -c1-60)"
ROOT="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null)" || { echo "afx-worktree-create: $CWD is not inside a git repo" >&2; exit 2; }
# a hook run from inside a worktree must create siblings of the MAIN checkout, never nest
COMMON="$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null)"; case "$COMMON" in /*) ;; *) COMMON="$ROOT/$COMMON";; esac
MAIN="$(cd "$COMMON/.." 2>/dev/null && pwd -P)"; [ -n "$MAIN" ] || MAIN="$ROOT"
REPO="$(basename "$MAIN")"
ON_REPLIT=0
if [ -n "${REPL_ID:-}" ] || [ -n "${REPLIT_DEV_DOMAIN:-}" ]; then ON_REPLIT=1; fi
case "$MAIN" in */workspace) ON_REPLIT=1;; esac
if [ "$ON_REPLIT" = 1 ]; then BASE="${AFX_REPLIT_WT_DIR:-$HOME/wt}/$REPO"; else BASE="$MAIN/.claude/worktrees"; fi
WT="$BASE/$NAME"
if [ -e "$WT/.git" ]; then printf '%s\n' "$WT"; exit 0; fi
[ ! -e "$WT" ] || { echo "afx-worktree-create: $WT exists and is not a worktree" >&2; exit 3; }
mkdir -p "$BASE" || exit 4
START="$(git -C "$MAIN" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)"
[ -n "$START" ] || { git -C "$MAIN" rev-parse -q --verify origin/main >/dev/null 2>&1 && START=origin/main; }
[ -n "$START" ] || START=HEAD
git -C "$MAIN" fetch -q origin 2>/dev/null || true
BR="worktree-$NAME"; n=1
while git -C "$MAIN" show-ref -q --verify "refs/heads/$BR"; do n=$((n+1)); BR="worktree-$NAME-$n"; done
git -C "$MAIN" worktree add -q -b "$BR" "$WT" "$START" >&2 || { echo "afx-worktree-create: git worktree add failed" >&2; exit 5; }
[ -d "$WT" ] || { echo "afx-worktree-create: $WT missing after add" >&2; exit 5; }
printf '%s\n' "$WT"
