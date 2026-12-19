#!/bin/bash
# afx-replit-kit-sync.sh: put the scripts a Replit agent needs into a venture repo, so every command the rules name exists there.
#   afx-replit-kit-sync.sh [--write] <repo-path>   copy the kit into <repo>/scripts/afx-guard/ (default)
#   afx-replit-kit-sync.sh --check <repo-path>     read-only; exit 1 if a kit file is missing or differs
#   afx-replit-kit-sync.sh --list                  print the kit files (repo-relative)
# Kit (owner 2026-11-04: Replit agents wasted time on rules that named commands the repo did not contain; 2026-11-29: plus the lock, the Replit Agent
# preflight and the strict Publish preflight the generated top section names):
#   scripts/afx-guard/afx-start.sh             hub copy; on Replit it opens replit/<topic>-<date> in the workspace checkout
#   scripts/afx-guard/afx-workspace-status.sh  hub copy; the post-checkout hook's guard, platform-aware (a replit/* branch is fine)
#   scripts/afx-guard/afx-finish.sh            shim from replit-kit/: Replit pushes and prints the PR link; the Mac hands off to the hub
#   scripts/afx-guard/afx-workspace-lock.sh, afx-replit-agent-preflight.sh, afx-publish-preflight.sh, afx-publish-guard.sh   hub copies (rules top section, steps 1, 2 and 6)
# Never touches the hub itself (it already has the real scripts), never runs git, never deletes. Exit: 0 ok / in sync, 1 drift, 2 usage.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
MODE=write; REPO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --write) MODE=write ;; --check) MODE=check ;; --list) MODE=list ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "afx-replit-kit-sync: unknown option $1" >&2; exit 2 ;;
    *) REPO="$1" ;;
  esac; shift
done
# kit file (repo-relative)|source in the hub
KIT="scripts/afx-guard/afx-start.sh|$HERE/afx-start.sh
scripts/afx-guard/afx-workspace-status.sh|$HERE/afx-workspace-status.sh
scripts/afx-guard/afx-finish.sh|$HERE/replit-kit/afx-finish.sh
scripts/afx-guard/afx-workspace-lock.sh|$HERE/afx-workspace-lock.sh
scripts/afx-guard/afx-replit-agent-preflight.sh|$HERE/afx-replit-agent-preflight.sh
scripts/afx-guard/afx-publish-preflight.sh|$HERE/afx-publish-preflight.sh
scripts/afx-guard/afx-publish-guard.sh|$HERE/afx-publish-guard.sh"
if [ "$MODE" = list ]; then printf '%s\n' "$KIT" | cut -d'|' -f1; exit 0; fi
[ -n "$REPO" ] && [ -d "$REPO" ] || { echo "usage: afx-replit-kit-sync.sh [--write|--check] <repo-path>" >&2; exit 2; }
HUBROOT="$(cd "$HERE/../.." && pwd)"
[ "$(cd "$REPO" && pwd)" = "$HUBROOT" ] && { echo "afx-replit-kit-sync: $REPO is the hub itself: it already carries the real scripts"; exit 0; }
drift=0
while IFS='|' read -r rel src; do
  [ -f "$src" ] || { echo "afx-replit-kit-sync: hub source missing: $src" >&2; exit 2; }
  dst="$REPO/$rel"
  if [ "$MODE" = check ]; then
    if [ ! -f "$dst" ]; then echo "MISSING $rel"; drift=1
    elif ! cmp -s "$src" "$dst"; then echo "DIFFERS $rel"; drift=1; fi
  else
    mkdir -p "$(dirname "$dst")"
    if ! cmp -s "$src" "$dst" 2>/dev/null; then cp "$src" "$dst" && chmod +x "$dst" && echo "wrote   $rel"; fi
  fi
done <<EOK
$KIT
EOK
[ "$MODE" = check ] && { [ "$drift" = 0 ] && echo "kit in sync" ; exit "$drift"; }
exit 0
