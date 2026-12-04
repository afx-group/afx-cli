#!/bin/bash
# afx-worktree-clean.sh: list every worktree under a repo, flag which ones are
# safe to remove (branch merged into the base branch, or its remote branch is
# gone with no commit outside the base, AND the working tree is clean), and remove only those. A dirty
# worktree, or one on a branch that's still live, is reported and left alone
# — this script never deletes anything it isn't sure about.
#
#   scripts/afx-guard/afx-worktree-clean.sh [repo-path] [--base <branch>] [--dry-run]
#                                           [--keep NAME]... [--min-age-hours N]
#   scripts/afx-guard/afx-worktree-clean.sh --fleet <clones-root> [--apply-fleet] [--keep NAME]... [--min-age-hours N]
#   scripts/afx-guard/afx-worktree-clean.sh --orphans <clones-root> [--wt-subdir .claude/worktrees] [--apply]
#
# --keep NAME          never remove a worktree whose directory name or branch equals NAME (repeatable).
# --min-age-hours N    never remove a worktree with activity in the last N hours (default 24): a merged,
#                      clean worktree can still be one a running session is about to use. Activity = the
#                      newest of its last commit and its git HEAD/index/reflog files. Use 0 to disable.
# --fleet ROOT         run over every git clone directly under ROOT. This is a DRY RUN unless
#                      --apply-fleet is also given: a fleet-wide real run removed worktrees other
#                      sessions were using on 2026-10-08, so it must be asked for explicitly.
#
# --orphans ROOT      READ-ONLY unless --apply is given (see below). For every git clone directly under ROOT, list each folder under
#                      <clone>/.claude/worktrees that git no longer knows as a worktree (the "Directory not empty" leftover that
#                      `git worktree remove` can leave behind, usually a pnpm node_modules tree), with the one-line command that
#                      disposes of it (Trash, never rm -rf) and the count. Exit 0 always; the last line is ORPHANS=<n>.
#
# --orphans ROOT --apply   MOVE (mv, never rm -rf) each orphan to ~/.Trash/afx-orphans-<date>/<repo>/<name> (AFX_ORPHAN_TRASH replaces
#                      ~/.Trash), one removal-ledger line per move. An orphan moves only when ALL hold: it has no .git DIRECTORY of its own (not a
#                      real repo; the dangling .git file is fine), git has no worktree registered at that path, the folder is older than
#                      --min-age-hours (default 24) and no file inside it is newer than that. Anything else prints SKIP with the reason.
#                      Without --apply it prints WOULD-MOVE / SKIP lines only.
#
# Default repo-path is the current directory. Default base branch is
# origin/HEAD's default branch (falls back to origin/main). --dry-run prints
# what WOULD be removed without removing anything.
#
# Portable: macOS, Linux and Windows/Git Bash — plain `git` plumbing only.
# This is the generalized version of the "remove merged worktrees" advice
# afx-preflight.sh and afx-fragment-audit.sh already print as a hint; this
# script is what actually does it, safely. It complements (does not replace)
# windows/afx-worktree-remove.ps1, which handles ONE Windows-specific
# deletion failure (pnpm hardlink paths) once a worktree has already been
# identified as safe to remove — that logic can be layered under this
# script's removal step on Windows if needed.
# 2026-11-14 notes (hub lead review of #1447):
#  - `git worktree remove` without --force still deletes GITIGNORED files in the worktree (node_modules is intended; a gitignored .env.local or
#    scratch output goes with it). Env/key files are copied to the set-aside folder first; anything else gitignored you care about must be committed or moved.
#  - The "in use" checks read AFX_LAND_STATUS_DIR and AFX_AGENT_STATUS_DIR; pointing them elsewhere can only REDUCE the safety check. That is
#    acceptable because only the owner or the scheduled job runs --apply-fleet; keep the fleet pass in dry-run for a week of clean reports first.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "$0")" && pwd)}"
. "$DIR/afx-platform.sh"
for _r in "$DIR" "$(cd "$(dirname "$0")" && pwd)"; do [ -f "$_r/afx-removal-record.sh" ] && { . "$_r/afx-removal-record.sh"; break; }; done
command -v afx_removed_log >/dev/null 2>&1 || { echo "afx-worktree-clean: afx-removal-record.sh not found next to this script; refusing to remove anything" >&2; exit 2; }

REPO="."
BASE=""
DRY_RUN=0
KEEP=""          # newline-separated names
MIN_AGE_H=24
FLEET=""
APPLY_FLEET=0
ORPHANS=""
APPLY=0
WT_SUBDIR=".claude/worktrees"
ARGS_FWD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep) KEEP="$KEEP
$2"; shift 2 ;;
    --min-age-hours) MIN_AGE_H="$2"; shift 2 ;;
    --fleet) FLEET="$2"; shift 2 ;;
    --apply-fleet) APPLY_FLEET=1; shift ;;
    --orphans) ORPHANS="$2"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    --wt-subdir) WT_SUBDIR="$2"; shift 2 ;;
    *) REPO="$1"; shift ;;
  esac
done
case "$MIN_AGE_H" in ''|*[!0-9]*) echo "afx-worktree-clean: --min-age-hours needs a whole number" >&2; exit 64 ;; esac

if [ -n "$ORPHANS" ]; then
  [ -d "$ORPHANS" ] || { echo "not a directory: $ORPHANS" >&2; exit 2; }
  n_orph=0; n_moved=0; ODATE="$(date +%Y-%m-%d)"; OTRASH="${AFX_ORPHAN_TRASH:-$HOME/.Trash}/afx-orphans-$ODATE"
  for d in "$ORPHANS"/*/; do
    d="${d%/}"
    [ -d "$d/.git" ] || continue                       # a real clone (a worktree has a .git FILE and is not a clone root)
    [ -d "$d/$WT_SUBDIR" ] || continue
    reg="$(git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r w; do (cd "$w" 2>/dev/null && pwd -P) || echo "$w"; done)"
    for w in "$d/$WT_SUBDIR"/*/ "$d/$WT_SUBDIR"/.[!.]*/; do
      w="${w%/}"; [ -d "$w" ] || continue
      real="$(cd "$w" && pwd -P)"
      if printf '%s\n' "$reg" | grep -qxF -- "$real"; then continue; fi
      cnt=$(ls -A "$w" 2>/dev/null | wc -l | tr -d ' '); nm="no"; [ -d "$w/node_modules" ] && nm="yes"
      gitfile="no"; [ -e "$w/.git" ] && gitfile="yes"
      n_orph=$((n_orph+1))
      echo "ORPHAN  $w [repo=$(basename "$d") entries=$cnt node_modules=$nm .git=$gitfile] not a registered worktree of $(basename "$d")"
      echo "        dispose (after checking nothing in it is unpushed): $(afx_platform_trash_cmd "$w" "$d")"
      skip=""
      if [ -d "$w/.git" ]; then skip="has its own .git directory (a real repo)"
      elif git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | grep -qxF -- "$w"; then skip="git has a worktree registered at this path"
      elif [ "$MIN_AGE_H" != 0 ] && [ -n "$(find "$w" -maxdepth 0 -mmin -$(( MIN_AGE_H * 60 )) 2>/dev/null)" ]; then skip="folder is newer than ${MIN_AGE_H}h"
      elif [ "$MIN_AGE_H" != 0 ] && [ -n "$(find "$w" -mmin -$(( MIN_AGE_H * 60 )) -print -quit 2>/dev/null)" ]; then skip="contains a file changed within ${MIN_AGE_H}h"
      fi
      if [ -n "$skip" ]; then echo "SKIP    $w — $skip"; continue; fi
      dest="$OTRASH/$(basename "$d")/$(basename "$w")"
      if [ "$APPLY" != 1 ]; then echo "WOULD-MOVE $w -> $dest (re-run with --apply)"; continue; fi
      [ -e "$dest" ] && dest="$dest-$$"
      afx_removed_snapshot "$w"
      if mkdir -p "$(dirname "$dest")" && mv "$w" "$dest"; then
        afx_removed_log "afx-worktree-clean.sh --orphans" "$w" "-" "-" "orphan worktree folder moved to $dest"
        n_moved=$((n_moved+1)); echo "MOVED   $w -> $dest"
      else echo "FAILED-MOVE $w -> $dest (left in place)"; fi
    done
  done
  echo "ORPHANS=$n_orph"
  [ "$APPLY" = 1 ] && echo "MOVED=$n_moved"
  exit 0
fi

if [ -n "$FLEET" ]; then
  [ -d "$FLEET" ] || { echo "not a directory: $FLEET" >&2; exit 2; }
  [ "$APPLY_FLEET" = 1 ] || echo "afx-worktree-clean: --fleet without --apply-fleet is a DRY RUN; nothing will be removed"
  for d in "$FLEET"/*/; do
    [ -e "${d}.git" ] || continue
    set -- "${d%/}" --min-age-hours "$MIN_AGE_H"
    [ "$APPLY_FLEET" = 1 ] || set -- "$@" --dry-run
    [ -n "$BASE" ] && set -- "$@" --base "$BASE"
    OLDIFS="$IFS"; IFS='
'
    for k in $KEEP; do [ -n "$k" ] && set -- "$@" --keep "$k"; done
    IFS="$OLDIFS"
    bash "$DIR/afx-worktree-clean.sh" "$@"
  done
  exit 0
fi

is_kept() {  # $1 worktree dir name, $2 branch
  OLDIFS="$IFS"; IFS='
'
  for k in $KEEP; do
    if [ -n "$k" ] && { [ "$k" = "$1" ] || [ "$k" = "$2" ]; }; then IFS="$OLDIFS"; return 0; fi
  done
  IFS="$OLDIFS"; return 1
}
is_recent() {  # $1 worktree path: 0 (true) when it saw activity within MIN_AGE_H hours
  [ "$MIN_AGE_H" = 0 ] && return 1
  _gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  _ct=$(git -C "$1" log -1 --format=%ct 2>/dev/null); _now=$(date +%s)
  [ -n "$_ct" ] && [ $(( _now - _ct )) -lt $(( MIN_AGE_H * 3600 )) ] && return 0
  for _f in "$_gd/HEAD" "$_gd/index" "$_gd/logs/HEAD"; do
    [ -e "$_f" ] && [ -n "$(find "$_f" -mmin -$(( MIN_AGE_H * 60 )) 2>/dev/null)" ] && return 0
  done
  return 1
}
_re_esc() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }
# names_it <worktree path> <branch>   (text to search on stdin): 0 when the text names the worktree PATH (also as a parent of a longer path) or the BRANCH as a WHOLE name.
# A branch is never matched as a substring: running `afx-land ... wip/plain-prod-approval-hub-mac` must not make the worktree of `wip/plain` look in use
# (2026-11-15: that made afx-removal-ledger.test fail 39/49 inside the land gate while one of the owner's own lands was running).
names_it() {
  _txt=$(cat); _pr=$(_re_esc "$1"); _br=$(_re_esc "$2")
  printf '%s\n' "$_txt" | grep -qE "(^|[^A-Za-z0-9._-])${_pr}($|[^A-Za-z0-9._-])" && return 0
  printf '%s\n' "$_txt" | grep -qE "(^|[^A-Za-z0-9._/-])${_br}($|[^A-Za-z0-9._/-])" && return 0
  return 1
}
in_use() {  # $1 worktree path, $2 branch: 0 (true) when something may be using it. Unreadable evidence counts as in use.
  _p="$1"; _b="$2"
  if ps -axo command= 2>/dev/null | grep -E 'afx-(finish|land|gate-run)' | grep -v grep | names_it "$_p" "$_b"; then echo "a running afx-finish/afx-land/afx-gate-run names it"; return 0; fi
  for _f in "${AFX_LAND_STATUS_DIR:-$(afx_home land-status)}"/*.json; do
    [ -f "$_f" ] || continue
    if names_it "$_p" "$_b" < "$_f" 2>/dev/null && grep -qiE '"(state|status)"[[:space:]]*:[[:space:]]*"(running|started|in[-_ ]progress)"' "$_f" 2>/dev/null; then echo "land-status $(basename "$_f") is running for it"; return 0; fi
  done
  for _f in "${AFX_AGENT_STATUS_DIR:-$(afx_home agents)}"/*; do
    [ -f "$_f" ] || continue
    names_it "$_p" "branch-that-cannot-exist-$$" < "$_f" 2>/dev/null && { echo "agent status file $(basename "$_f") names it"; return 0; }
  done
  _cw=$(afx_platform_timeout 20 lsof -w -Fn -d cwd 2>/dev/null); _rc=$?
  if [ "$_rc" != 0 ] && [ -z "$_cw" ]; then echo "process cwd scan unreadable"; return 0; fi
  if printf '%s\n' "$_cw" | sed -n 's/^n//p' | grep -qE "^$(printf '%s' "$_p" | sed 's/[][\\.^$*+?(){}|]/\\&/g')(/|$)"; then echo "a process has its cwd inside it"; return 0; fi
  return 1
}
REPO="$(cd "$REPO" && pwd)" || { echo "not a directory: $REPO" >&2; exit 2; }
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repo: $REPO" >&2; exit 2; }

if [ -z "$BASE" ]; then
  BASE=$(git -C "$REPO" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  [ -z "$BASE" ] && BASE=main
fi
# A dry run must not change refs: --prune deletes remote-tracking branches, which is what the "gone" check reads.
if [ "$DRY_RUN" = 1 ]; then afx_platform_timeout 60 git -C "$REPO" fetch -q origin "$BASE" 2>/dev/null
else afx_platform_timeout 60 git -C "$REPO" fetch -q origin "$BASE" --prune 2>/dev/null; fi

MAIN_WT="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)"
echo "afx-worktree-clean: repo=$REPO base=origin/$BASE dry_run=$DRY_RUN min_age_hours=$MIN_AGE_H"

# A-XPLAT-13: `awk '{print $N}'` splits on whitespace, so a worktree path
# containing a space ("How To Raise") was silently truncated to "How" here —
# nothing errored, the tool just reported/acted on the wrong path. Extract
# "everything after the 'worktree ' prefix" with sed instead, exactly like
# afx-fragment-audit.sh / afx-preserve-all.sh already do. (Also fixed
# independently on main by hub #206 — same content, this keeps the comment.)
git -C "$REPO" worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r wt; do
  [ "$wt" = "$MAIN_WT" ] && continue   # never touch the primary checkout
  if [ ! -d "$wt" ]; then
    echo "MISSING $wt (registered but the directory is gone — 'git worktree prune' will clear this)"
    continue
  fi

  BRANCH=$(git -C "$wt" branch --show-current 2>/dev/null)
  DIRTY=$(git -C "$wt" status --porcelain 2>/dev/null | wc -l | tr -d ' ')

  if [ "${DIRTY:-0}" != 0 ]; then
    echo "KEEP    $wt [branch=${BRANCH:-detached}] — $DIRTY dirty/untracked path(s), never auto-removed"
    continue
  fi
  if [ -z "$BRANCH" ]; then
    echo "KEEP    $wt [detached HEAD] — no branch to check merge/gone status against, review manually"
    continue
  fi

  # "Gone": the branch's upstream tracking ref no longer exists on the remote.
  GONE=0
  git -C "$wt" for-each-ref --format='%(upstream:track)' "refs/heads/$BRANCH" 2>/dev/null | grep -q '\[gone\]' && GONE=1

  # "Merged": every commit on this branch is already reachable from origin/$BASE.
  MERGED=0
  if git -C "$REPO" merge-base --is-ancestor "$BRANCH" "origin/$BASE" 2>/dev/null; then MERGED=1; fi

  # A deleted remote branch proves nothing about the commits: they may exist only here. Count commits with no
  # patch-equivalent in the base; any of them keeps the worktree (squash merges land here too: dispose via afx-land --cleanup).
  UNIQUE=0
  if [ "$MERGED" != 1 ] && [ "$GONE" = 1 ]; then
    UNIQUE=$(git -C "$REPO" cherry "origin/$BASE" "$BRANCH" 2>/dev/null | grep -c '^+')
    if [ "${UNIQUE:-0}" != 0 ]; then
      echo "KEEP    $wt [branch=$BRANCH] — remote branch gone but $UNIQUE commit(s) are not in origin/$BASE (unique work)"
      continue
    fi
  fi
  # 2026-11-14 sprawl fix: a branch that is not merged by ancestry can still hold nothing worth a 1 GB folder:
  #   SQUASH = every commit has a patch-equivalent in origin/BASE (squash/rebase merge);
  #   PUSHED = the remote branch tip equals this worktree's HEAD, so the work survives on origin and the folder is only a copy.
  # Both need the clean tree already proven above; neither ever forces a removal.
  SQUASH=0; PUSHED=0
  if [ "$MERGED" != 1 ] && [ "$GONE" != 1 ]; then
    _rt=$(afx_platform_timeout 30 git -C "$wt" ls-remote --heads origin "$BRANCH" 2>/dev/null | cut -f1 | head -1)
    _lh=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
    [ -n "$_rt" ] && [ "$_rt" = "$_lh" ] && PUSHED=1
    # patch-equivalence counts as merged only while the branch still exists on origin or an archive tag does (hub lead, 2026-11-14)
    if [ "$(git -C "$REPO" cherry "origin/$BASE" "$BRANCH" 2>/dev/null | grep -c '^+')" = 0 ]; then
      if [ -n "$_rt" ] || [ -n "$(git -C "$REPO" tag --list "archive/*${BRANCH#wip/}*" "archive/$BRANCH" 2>/dev/null | head -1)" ]; then SQUASH=1
      else echo "REPORT  $wt [branch=$BRANCH] — every commit is patch-equivalent in origin/$BASE, but the branch is not on origin and no archive tag exists: kept; push or tag it first"; fi
    fi
    if [ "$SQUASH" != 1 ] && [ "$PUSHED" != 1 ]; then
      if [ -z "$_rt" ]; then echo "KEEP    $wt [branch=$BRANCH] — UNPUSHED: branch is not on origin and has commits outside origin/$BASE; push it first (git push -u origin $BRANCH)"
      else echo "KEEP    $wt [branch=$BRANCH] — UNPUSHED: local HEAD differs from origin/$BRANCH; push or reconcile first"; fi
      continue
    fi
  fi
  if [ "$MERGED" = 1 ] || [ "$GONE" = 1 ] || [ "$SQUASH" = 1 ] || [ "$PUSHED" = 1 ]; then
    # Ownership: a worktree an AFX script created (marker) may go on the checks above. A markerless one is removed only when git proves it
    # holds no unique work: clean, nothing untracked (both already shown by DIRTY=0) and the tip contained in origin/BASE.
    if [ "$PUSHED" != 1 ] && ! afx_owner_marker_has "$wt" && UW=$(afx_unique_work "$wt" "refs/remotes/origin/$BASE"); then
      echo "KEEP    $wt [branch=$BRANCH] — no-owner-marker+unique-work ($UW)"
      continue
    fi
    REASON="merged into origin/$BASE"; [ "$MERGED" != 1 ] && REASON="remote branch gone, no commits outside origin/$BASE"
    [ "$PUSHED" = 1 ] && REASON="pushed to origin (tip identical), clean, idle: the branch survives on the remote"
    [ "$SQUASH" = 1 ] && REASON="every commit has a patch-equivalent in origin/$BASE (squash merge); branch kept on origin/archive tag"
    if is_kept "$(basename "$wt")" "$BRANCH"; then
      echo "KEEP    $wt [branch=$BRANCH] — $REASON, clean tree, but named by --keep"
      continue
    fi
    if _iu=$(in_use "$wt" "$BRANCH"); then
      echo "KEEP    $wt [branch=$BRANCH] — $REASON, clean tree, but in use: $_iu"
      continue
    fi
    if is_recent "$wt"; then
      echo "KEEP    $wt [branch=$BRANCH] — $REASON, clean tree, but active within the last ${MIN_AGE_H}h (--min-age-hours)"
      continue
    fi
    if [ "$DRY_RUN" = 1 ]; then
      echo "WOULD-REMOVE $wt [branch=$BRANCH] — $REASON, clean tree"
      continue
    fi
    # gitignored env/key files are invisible to `git status` and would be deleted with the folder: keep a copy first.
    if ! SA_MSG=$(afx_platform_set_aside_secrets "$wt"); then
      echo "KEEP    $wt [branch=$BRANCH] — $REASON, but an env/key file could not be copied to the set-aside folder"
      continue
    fi
    [ -n "$SA_MSG" ] && echo "NOTE    $SA_MSG"
    afx_removed_snapshot "$wt"; OWN="markerless-proven-empty"; afx_owner_marker_has "$wt" && OWN="afx-marker"
    if git -C "$REPO" worktree remove "$wt" 2>/tmp/afx-wt-clean-err.$$; then
      afx_removed_log afx-worktree-clean.sh "$wt" "$RS_BRANCH" "$RS_HEAD" "$REASON;$OWN"
      mkdir -p "${AFX_LOGS_DIR:-$(afx_home logs)}" 2>/dev/null && printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$wt" "$BRANCH" "$(git -C "$REPO" rev-parse "$BRANCH" 2>/dev/null)" "$REASON" >> "${AFX_LOGS_DIR:-$(afx_home logs)}/worktree-clean.log"
      echo "REMOVED $wt [branch=$BRANCH] — $REASON"
    else
      echo "FAILED-REMOVE $wt [branch=$BRANCH] — $REASON, but removal itself failed (never forced; inspect it): $(cat /tmp/afx-wt-clean-err.$$ 2>/dev/null | tr '\n' ' ')"
      echo "HUSK    $wt size=$(du -sh "$wt" 2>/dev/null | cut -f1) (git no longer tracks it if the error was 'Directory not empty'; the leftover is usually node_modules. Report only: the owner disposes of it, nothing is moved or deleted)"
    fi
    rm -f "/tmp/afx-wt-clean-err.$$"
  else
    echo "KEEP    $wt [branch=$BRANCH] — not merged into origin/$BASE and not marked gone"
  fi
done
