#!/bin/bash
# afx-hub-rename-clone.sh: rename this machine's hub clone folder afx-holding-group -> afx-hub and leave a link at the old name.
#   afx-hub-rename-clone.sh            dry run: say what would happen and what blocks it (changes nothing)
#   afx-hub-rename-clone.sh --apply    do it
# Why: GitHub renamed the repo to afx-hub (docs/ops/HUB_RENAME_2026-10-13.md, step 1). Tools find the hub under either name
# (afx-hub-path.sh), so this is tidiness, not a fix; the link keeps every old absolute path (sessions, worktree records, launch agents) working.
# It REFUSES while: the folder is not a git clone; the main checkout is dirty or not on main; any worktree under .claude/worktrees has
# uncommitted changes; or another process has its working folder inside the clone (close those sessions first, then re-run).
# It never deletes anything: the old name becomes a symlink to the new folder. macOS, Linux and Git Bash with symlinks enabled.
# On Windows (the Lenovo) use a junction instead: close sessions, rename the folder in Explorer, then
#   cmd /c mklink /J "<root>\afx-holding-group" "<root>\afx-hub"     (the hub folder may sit in a nested 05_TECHNOLOGY layout; machine.conf hub= names it)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
APPLY=0; OLD="${AFX_HUB_OLD_NAME:-afx-holding-group}"; NEW="afx-hub"
for a in "$@"; do case "$a" in --apply) APPLY=1;; -h|--help) sed -n 2,13p "$0"; exit 0;; *) echo "afx-hub-rename-clone: unknown option $a" >&2; exit 2;; esac; done
say() { printf '%s\n' "$*"; }
refuse() { say "REFUSED: $*"; BLOCK=1; }
BLOCK=0

. "$HERE/afx-hub-path.sh"
HUB="$(afx_hub_path)" || { say "no hub clone found (expected $HUB); nothing to do"; exit 0; }
PARENT="$(dirname "$HUB")"; NAME="$(basename "$HUB")"
OLDP="$PARENT/$OLD"; NEWP="$PARENT/$NEW"

if [ -L "$HUB" ]; then HUB="$(cd "$HUB" && pwd -P)"; NAME="$(basename "$HUB")"; fi
if [ "$NAME" = "$NEW" ]; then
  if [ -e "$OLDP" ] || [ -L "$OLDP" ]; then say "already renamed: $NEWP exists and so does the old name ($OLDP). Nothing to do."; exit 0; fi
  say "already renamed: $NEWP. No link at the old name ($OLDP); old absolute paths in sessions or launch agents would not resolve."
  say "  to add the link: ln -s $NEW $OLDP"; [ "$APPLY" = 1 ] && { ln -s "$NEW" "$OLDP" && say "linked $OLDP -> $NEW"; }
  exit 0
fi
[ "$NAME" = "$OLD" ] || { say "the hub folder is called '$NAME', neither $OLD nor $NEW; refusing to guess"; exit 2; }
[ -e "$NEWP" ] || [ -L "$NEWP" ] && refuse "$NEWP already exists; rename by hand after checking what it is"

git -C "$HUB" rev-parse --git-dir >/dev/null 2>&1 || refuse "$HUB is not a git clone"
if [ "$BLOCK" = 0 ]; then
  br="$(git -C "$HUB" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  [ "$br" = main ] || refuse "the main checkout is on '$br', not main"
  [ -z "$(git -C "$HUB" status --porcelain 2>/dev/null)" ] || refuse "the main checkout has uncommitted changes: $(git -C "$HUB" status --porcelain 2>/dev/null | head -3 | tr "\n" ";")"
  for w in "$HUB"/.claude/worktrees/*/; do
    [ -d "$w" ] || continue
    [ -z "$(git -C "$w" status --porcelain 2>/dev/null)" ] || refuse "worktree $(basename "$w") has uncommitted changes (land or commit it first)"
  done
  if command -v lsof >/dev/null 2>&1; then
    # Working folders of all processes (fast; no tree scan). This script and the shell that started it are not counted.
    busy="$(lsof -d cwd -Fcn 2>/dev/null | awk -v h="$HUB" -v me="$$" -v par="$PPID" '/^p/{pid=substr($0,2)} /^c/{c=substr($0,2)} /^n/{n=substr($0,2); if (pid!=me && pid!=par && (n==h || index(n,h"/")==1)) print c" (pid "pid")"}' | sort -u | head -8 | tr '\n' ',')"
    [ -z "$busy" ] || refuse "processes have their working folder inside the clone: ${busy%,} (close those sessions, then re-run)"
  fi
fi

say "plan: $HUB -> $NEWP, then link $OLDP -> $NEW, then 'git worktree repair', then rewrite machine.conf hub= if it names the old path"
CONF="${AFX_GUARD_DEST:-$HOME/.claude/hooks/afx-guard}/machine.conf"
if [ -f "$CONF" ] && grep -q "^hub=.*/$OLD\$" "$CONF"; then say "  machine.conf hub= names the old folder: it will be rewritten (backup beside it)"; fi
n=0; for p in "$HOME"/Library/LaunchAgents/com.afx.*.plist; do [ -f "$p" ] && grep -q "/$OLD/" "$p" 2>/dev/null && { say "  launch agent still names the old path (works through the link): $(basename "$p")"; n=$((n+1)); }; done
[ "$BLOCK" = 0 ] || { say "blocked: nothing was changed"; exit 3; }
[ "$APPLY" = 1 ] || { say "dry run: nothing changed. Re-run with --apply when no session is working inside the hub."; exit 0; }

mv "$HUB" "$NEWP" || { say "mv failed; nothing changed"; exit 4; }
ln -s "$NEW" "$OLDP" || { say "link failed: moving back"; mv "$NEWP" "$HUB"; exit 4; }
git -C "$NEWP" worktree repair >/dev/null 2>&1; say "git worktree repair exit $?"
if [ -f "$CONF" ] && grep -q "^hub=.*/$OLD\$" "$CONF"; then cp "$CONF" "$CONF.bak-hub-rename" && sed -i.tmp "s#^\(hub=.*\)/$OLD\$#\1/$NEW#" "$CONF" && rm -f "$CONF.tmp" && say "machine.conf hub= updated (backup: $CONF.bak-hub-rename)"; fi
say "done: $NEWP (link: $OLDP -> $NEW). Verify: bash $NEWP/scripts/afx-guard/afx-where-am-i.sh; git -C $NEWP worktree list"
