#!/bin/bash
# afx-finish.sh (venture kit shim; hub source: scripts/afx-guard/replit-kit/afx-finish.sh, copied by afx-replit-kit-sync.sh).
# One name, two places:
#   Replit  commit, push, print the PR link. No gate, no merge, no worktree: the Mac lander (afx-land.sh) gates and merges.
#   Mac     hand off to the hub's real afx-finish.sh (gate, land, cleanup, verified report) with the same arguments.
# Exit: 0 pushed (or nothing to land), 2 not on a replit/* task branch or the network failed, 3 uncommitted changes, 4 push failed.
# Env: AFX_START_MODE=local|replit (else REPL_ID / REPLIT_DEV_DOMAIN decide), AFX_HUB (hub clone on the Mac).
set -u
mode="${AFX_START_MODE:-}"
if [ -z "$mode" ]; then if [ -n "${REPL_ID:-}${REPLIT_DEV_DOMAIN:-}" ]; then mode=replit; else mode=local; fi; fi
if [ "$mode" != replit ]; then
  hub="${AFX_HUB:-$(sed -n 's/^hub=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)}"
  real="$hub/scripts/afx-guard/afx-finish.sh"
  [ -n "$hub" ] && [ -f "$real" ] || { echo "afx-finish: the hub's afx-finish.sh was not found (set AFX_HUB to the afx-hub clone, or run it by its hub path)" >&2; exit 2; }
  exec bash "$real" "$@"
fi
br="$(git symbolic-ref -q --short HEAD 2>/dev/null)"
case "$br" in
  replit/*) ;;
  *) echo "afx-finish: on '${br:-a detached HEAD}', not a replit/<topic> task branch. Run scripts/afx-guard/afx-start.sh <topic> first; never commit on main." >&2; exit 2 ;;
esac
if [ -n "$(git status --porcelain)" ]; then
  echo "afx-finish: uncommitted changes (below). Stage explicit paths, commit, then rerun afx-finish.sh:" >&2
  git status --short >&2; exit 3
fi
git fetch -q origin || { echo "afx-finish: git fetch origin failed; fix the network or remote, then rerun" >&2; exit 2; }
ahead="$(git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)"; behind="$(git rev-list --count HEAD..origin/main 2>/dev/null || echo 0)"
if [ "$ahead" = 0 ]; then echo "afx-finish: nothing to land: $br has no commits beyond origin/main"; exit 0; fi
git push -u origin HEAD || { echo "afx-finish: git push failed (output above); report the exact error, do not force-push" >&2; exit 4; }
slug="$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://([^@/]*@)?github\.com/)##; s#\.git$##')"
echo "FINISH: PUSHED $br ($ahead commit(s) ahead of main, $behind behind)"
echo "PR: https://github.com/$slug/compare/main...$br?expand=1"
echo "NEXT: report the branch and PR link. Gates and the merge run on the Mac (afx-land.sh); do not run gates or merge from Replit."
exit 0
