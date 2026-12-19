#!/bin/bash
# afx-start.sh: begin a task the one right way, so an agent never has to re-read how preflight, branches and the single clone work.
#
#   scripts/afx-guard/afx-start.sh <topic> [--row <SPRINT-ID>] [--goal "what will be true when done"] [--repo <path>] [--wait] [--resume] [--no-hooks] [--tool <name>]
#
# Run it from the repo's clone. It then
#   1 fetches origin (a failed fetch stops: never build on an unknown main)
#   2 local machine: runs afx-preflight.sh (stops with its report when the machine is unhealthy), then works IN the repo's single clone
#     (single-clone rule, owner 2026-11-25, hub #1646/#1683: no worktree, no <clones>/_wt checkout, no .claude/worktrees; supersedes the
#     2026-11-19 automatic own-checkout model). Decision, first row that matches wins:
#       resume   branch wip/<topic> is already checked out in the clone: resumed, nothing created
#       resume   (2026-11-29) wip/<topic> already exists in the clone or on origin (not checked out): switched to automatically when the clone is free
#                and clean and the claim is yours or free; --resume makes it required (exit 2 when the branch exists nowhere)
#       in place clone free (clean, at or behind origin/main or on an already-landed branch, no live claim by another agent):
#                wip/<topic> is created IN the clone from fresh origin/main. A multi-repo task does this per repo.
#       shared   (2026-11-29, default) clone dirty, on unlanded work, or another live agent holds it: the clone is NOT switched; wip/<topic> is
#                created as a branch ref from origin/main (or resumed), and the agent commits its own paths with afx-commit.sh (no checkout,
#                no shared index). AFX_START_SHARED=0 restores the busy exit below.
#       busy     (with --wait or AFX_START_SHARED=0) clone dirty, on unlanded work, or another live agent holds it: exit 6 naming the holder; --wait polls (bounded,
#                AFX_START_WAIT_S) until it is free. --isolated, --tool and destructive goals no longer get a separate checkout: they stay
#                in the clone and keep every removal reversible (a notice is printed). AFX_START_PLACE=legacy-worktree is ignored.
#     afx-land.sh lands in place and checks the clone back out to main after the merge; it and the nightly afx-consolidate.sh remove any
#     leftover old-model checkout once its branch is merged.
#   3 Replit (REPL_ID / REPLIT_DEV_DOMAIN set, or AFX_START_MODE=replit): switches the workspace checkout to replit/<topic>-<date> from
#     fresh origin/main, refusing when the tree is dirty
#   4 records the goal in the clone's git dir (not tracked, so the tree stays clean) for afx-finish.sh
#   5 prints WORKTREE (the clone path) / BRANCH / PLACE / GOAL and the one command that ends the task: afx-finish.sh
#   R88 (2026-11-29) stamps the sprint row In progress through afx-sprint.sh start (instant stamp, batched, never blocks): --row <ID>, else the id found in the
#     branch/topic name (PERSONA-1129-17), else it asks when a terminal is attached, else it prints how to stamp. AFX_SPRINT_STAMP=0 skips it.
#   0 (2026-11-08) claims the branch with afx-claim.sh first: a branch another LIVE session already claimed is refused (exit 5)
#   --no-hooks (docs-only work, 2026-11-12): switches branches with git hooks disabled (core.hooksPath=/dev/null), so a slow post-checkout hook is skipped.
# Exit: 0 ready, 2 usage or fetch failed, 3 dirty Replit tree, 4 preflight refused, 5 branch claimed by another live session, 6 clone busy (holder named; --wait).
# Env: AFX_CLONES_ROOT (else machine.conf clones=), AFX_START_ISOLATED=1, AFX_START_TOOL, AFX_START_PLACE, AFX_START_LOG, AFX_PREFLIGHT (test seam), AFX_START_MODE=local|replit, AFX_CLAIMS_DIR, AFX_CLAIM_FORCE=1, AFX_AGENT_NAME.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TOPIC=""; ROW=""; GOAL=""; REPO=""; NOHOOKS=0; WAIT=0; RESUME=0; ISOLATED="${AFX_START_ISOLATED:-0}"; TOOL="${AFX_START_TOOL:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --goal) GOAL="${2:-}"; shift 2;;
    --row) ROW="${2:-}"; shift 2;;
    --repo) REPO="${2:-}"; shift 2;;
    --no-hooks) NOHOOKS=1; shift;;
    --wait) WAIT=1; shift;;
    --resume) RESUME=1; shift;;
    --isolated) ISOLATED=1; shift;;
    --tool) TOOL="${2:-}"; shift 2;;
    -h|--help) sed -n 2,34p "$0"; exit 0;;
    -*) echo "afx-start: unknown flag $1" >&2; exit 2;;
    *) [ -z "$TOPIC" ] && TOPIC="$1" || { echo "afx-start: one topic only" >&2; exit 2; }; shift;;
  esac
done
case "$TOPIC" in ""|[!a-z0-9]*|*[!a-z0-9._-]*) echo "afx-start: usage: afx-start.sh <topic> [--goal \"...\"] (topic: lowercase letters, digits, . _ -)" >&2; exit 2;; esac
[ -n "$REPO" ] && cd "$REPO" 2>/dev/null || [ -z "$REPO" ] || { echo "afx-start: cannot enter $REPO" >&2; exit 2; }
GC="$(git rev-parse --git-common-dir 2>/dev/null)" || { echo "afx-start: not inside a git repo" >&2; exit 2; }
ROOT="$(cd "$GC/.." && pwd)"
[ -f "$HERE/afx-platform.sh" ] && { . "$HERE/afx-platform.sh"; afx_git_fix_credential_helper; }
[ -f "$HERE/afx-clone-hold.sh" ] && . "$HERE/afx-clone-hold.sh"   # relative .git/credentials breaks in worktrees (lesson 28)
DATE="$(date +%Y-%m-%d)"
MODE="${AFX_START_MODE:-}"
if [ -z "$MODE" ]; then if [ -n "${REPL_ID:-}${REPLIT_DEV_DOMAIN:-}" ]; then MODE=replit; else MODE=local; fi; fi
# Speed (LNV-1130-14, afx-start took 3m50s on Windows, each network call ~4 s and each claim list ~20-45 s): the claim list is asked of origin ONCE per
# start (AFX_CLAIM_LIST_CACHE, dropped by any claim/release), the preflight runs while the fetch does, and only the default branch is fetched.
_ST_TMP="$(mktemp -d 2>/dev/null || echo "${TMPDIR:-/tmp}/afx-start.$$")"; mkdir -p "$_ST_TMP"
export AFX_CLAIM_LIST_CACHE="${AFX_CLAIM_LIST_CACHE:-$_ST_TMP/claims.list}"
PF="${AFX_PREFLIGHT:-$HERE/afx-preflight.sh}"; _PF_PID=""
if [ "$MODE" != replit ] && { [ -x "$PF" ] || [ -f "$PF" ]; }; then ( bash "$PF" --edit-only > "$_ST_TMP/pf.out" 2>&1; echo $? > "$_ST_TMP/pf.rc" ) & _PF_PID=$!; fi
_DEFB="$(git -C "$ROOT" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"; [ -n "$_DEFB" ] || _DEFB=main
# the same call also brings wip/<topic> when origin has it (a glob refspec: no match is no error), so a resume from origin needs no second round trip
git -C "$ROOT" fetch -q origin "$_DEFB" "+refs/heads/wip/${TOPIC}*:refs/remotes/origin/wip/${TOPIC}*" || { echo "afx-start: git fetch origin failed; fix the network or remote, then rerun" >&2; exit 2; }

# claim the branch before preparing it, so two sessions do not build the same work (KB-021). Advisory: a broken claims dir never blocks.
claim_or_stop() {
  [ -f "$HERE/afx-claim.sh" ] || return 0
  bash "$HERE/afx-claim.sh" claim "$(basename "$ROOT")" "$1" --ttl-h 72 --name "${AFX_AGENT_NAME:-}" >/dev/null 2>"${TMPDIR:-/tmp}/afx-start-claim.$$"
  local rc=$?
  if [ "$rc" -eq 1 ]; then cat "${TMPDIR:-/tmp}/afx-start-claim.$$" >&2; rm -f "${TMPDIR:-/tmp}/afx-start-claim.$$"; echo "afx-start: $1 is already claimed by another live session (exit 5). Resume or take another topic; AFX_CLAIM_FORCE=1 only for an abandoned session the owner confirmed." >&2; exit 5; fi
  rm -f "${TMPDIR:-/tmp}/afx-start-claim.$$"
}
if [ "$MODE" = replit ]; then
  BR="replit/$TOPIC-$DATE"; WT="$ROOT"; claim_or_stop "$BR"
  if [ "$(git -C "$ROOT" symbolic-ref -q --short HEAD)" != "$BR" ]; then
    if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
      echo "afx-start: this workspace has uncommitted changes (list below). Commit or report them; never discard what you did not make." >&2
      git -C "$ROOT" status --short >&2; exit 3
    fi
    git -C "$ROOT" switch -q -c "$BR" origin/main || { echo "afx-start: could not create $BR" >&2; exit 2; }
  fi
else
  pf_check() {   # the preflight started above has had the fetch AND the holder check to finish; its verdict is needed only before the claim
   if [ -n "$_PF_PID" ]; then
    wait "$_PF_PID" 2>/dev/null; _PF_PID=""; PFOUT="$(cat "$_ST_TMP/pf.out" 2>/dev/null)"; PFRC="$(cat "$_ST_TMP/pf.rc" 2>/dev/null || echo 0)"   # started above, in parallel with the fetch; edit-only: swap/load/io/sim conditions block builds and gates, never the branch switch (2026-11-12)
    if [ "$PFRC" -ne 0 ]; then echo "$PFOUT" >&2; echo "afx-start: preflight refused (exit $PFRC). The report above says what to free; do not start heavy work until it passes." >&2; exit 4; fi
   fi
  }
  BR="wip/$TOPIC"; REPONAME="$(basename "$ROOT")"; PLACE=""; WT=""
  DEF="$(git -C "$ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"; [ -n "$DEF" ] || DEF=main
  CLONES="$(afx_clones_root 2>/dev/null)"; [ -n "$CLONES" ] || CLONES="$(dirname "$ROOT")"
  XWT="$CLONES/_wt/$REPONAME-$TOPIC"; LEG="$ROOT/.claude/worktrees/$TOPIC"
  _cur="$(git -C "$ROOT" symbolic-ref -q --short HEAD)"
  # where to work (single-clone rule, owner 2026-11-26: "Every machine ... need every repo copied to the _clones directory and that's where all work is
  # supposed to occur. No temp folders, no worktrees or alternate checkouts"). Nothing is ever created besides the wip/ branch IN the clone.
  [ "${AFX_START_PLACE:-}" = legacy-worktree ] && echo "afx-start: AFX_START_PLACE=legacy-worktree is ignored: worktrees and _wt checkouts are no longer created (single-clone rule)" >&2
  [ "$ISOLATED" = 1 ] && echo "afx-start: --isolated is ignored: no separate checkout is created (single-clone rule); keep the work on $BR in the clone" >&2
  if [ -d "$LEG" ]; then PLACE=legacy; WT="$LEG"        # an OLD checkout is resumed, never created; afx-land --cleanup removes it
  elif [ -d "$XWT" ]; then PLACE=extra; WT="$XWT"
  elif [ "$_cur" = "$BR" ]; then PLACE=inplace; WT="$ROOT"
  else
    _r="$(afx_destructive_reason "$GOAL $TOPIC" "$TOOL")" && echo "afx-start: destructive class ($_r): no separate checkout; work on $BR in the clone and keep every removal reversible" >&2
    WAIT_S="${AFX_START_WAIT_S:-1800}"; POLL_S="${AFX_START_POLL_S:-15}"; _t0=$(date +%s)
    while _busy="$(afx_clone_busy "$ROOT" "$REPONAME")"; do
      # shared place (owner 2026-11-29: one clone per repo, several agents at once): the clone stays on its branch; this agent gets its own
      # wip/<topic> branch ref (no checkout) and commits its own paths with afx-commit.sh. --wait keeps the old wait-for-a-free-clone behaviour.
      if [ "$WAIT" != 1 ] && [ "${AFX_START_SHARED:-1}" = 1 ]; then PLACE=shared; WT="$ROOT"; SHARED_WITH="$(printf '%s' "$_busy" | head -1 | cut -c1-140)"; break; fi
      if [ "$WAIT" != 1 ] || [ $(( $(date +%s) - _t0 )) -ge "$WAIT_S" ]; then
        echo "afx-start: the clone $ROOT is busy (it is never worked around with a worktree or _wt checkout):" >&2
        printf '  %s\n' "$_busy" >&2
        if [ "$WAIT" = 1 ]; then echo "afx-start: gave up waiting after ${WAIT_S}s (exit 6). Ask the holder to commit or finish, then rerun." >&2
        else echo "afx-start: wait for it with:  afx-start.sh $TOPIC --wait   (polls every ${POLL_S}s, up to ${WAIT_S}s)" >&2; fi
        afx_log_decision "$REPONAME $TOPIC clone busy ($(printf '%s' "$_busy" | head -1))"; exit 6
      fi
      echo "afx-start: the clone is busy, waiting ($(printf '%s' "$_busy" | head -1 | cut -c1-110))" >&2; sleep "$POLL_S"
    done
    [ "$PLACE" = shared ] || { PLACE=inplace; WT="$ROOT"; }
  fi
  pf_check
  _nco=$(git -C "$ROOT" worktree list --porcelain 2>/dev/null | grep -c '^worktree ')
  _nco=$((_nco-1)); [ "$_nco" -lt 0 ] && _nco=0
  # the claim list only feeds the warning below, which can fire only when there are extra checkouts: skip the network round trip when there are none (the rule)
  _CL_LIST=""; [ "$_nco" -gt 0 ] && _CL_LIST="$(cd "$ROOT" 2>/dev/null && bash "$HERE/afx-claim.sh" list 2>/dev/null)"   # read BEFORE the claim (the claim drops the per-run cache)
  claim_or_stop "$BR"
  # soft warning only (owner 2026-11-19: no cap, never refuse, never wait): more checkouts than live claims means some checkout has no owner;
  # the nightly afx-consolidate.sh removes the merged or unclaimed ones, and checkouts older than 24 h with no live claim raise the fragmentation alert.
  _ncl=$(printf '%s
' "$_CL_LIST" | awk -v r="$REPONAME" '$1==r' | wc -l | tr -d ' ')
  printf '%s
' "$_CL_LIST" | awk -v r="$REPONAME" -v k="$BR" '$1==r && $2==k{f=1} END{exit f?0:1}' || _ncl=$((_ncl+1))   # my own claim, just made, is a live claim too
  [ "$_nco" -gt "${_ncl:-0}" ] && echo "afx-start: WARNING $REPONAME has $_nco extra checkout(s) but only ${_ncl:-0} live claim(s): the ones without a claim are removed by the nightly afx-consolidate.sh (or now: afx-worktree-clean.sh $ROOT --dry-run)" >&2
  if [ "$PLACE" = inplace ]; then
    if [ "$_cur" = "$BR" ]; then echo "afx-start: resuming $BR in place"
    else
      [ "$_cur" = "$DEF" ] && git -C "$ROOT" merge --ff-only -q "origin/$DEF" >/dev/null 2>&1
      if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$BR"; then
        # resume (2026-11-29): wip/<topic> already exists in this clone. The clone is free (busy check above) and the claim is ours (claim_or_stop): switch to it, never recreate it.
        git -C "$ROOT" switch -q "$BR" || { echo "afx-start: could not switch to the existing $BR (commit or stash what is in the way; nothing was discarded)" >&2; exit 2; }
        echo "afx-start: resuming existing branch $BR (switched from ${_cur:-detached}; its commits are untouched)"
        afx_log_decision "$REPONAME $TOPIC resumed local branch (was on ${_cur:-detached})"
      elif git -C "$ROOT" show-ref --verify --quiet "refs/remotes/origin/$BR"; then
        git -C "$ROOT" switch -q -c "$BR" --track "origin/$BR" || { echo "afx-start: could not check out origin/$BR" >&2; exit 2; }
        echo "afx-start: resuming $BR from origin (a branch another clone pushed; it is checked out as is)"
        afx_log_decision "$REPONAME $TOPIC resumed origin branch (was on ${_cur:-detached})"
      elif [ "$RESUME" = 1 ]; then
        echo "afx-start: --resume: no branch $BR in this clone or on origin; run without --resume to start it" >&2; exit 2
      else
        git -C "$ROOT" switch -q -c "$BR" "origin/$DEF" || { echo "afx-start: could not create $BR in the clone" >&2; exit 2; }
        afx_log_decision "$REPONAME $TOPIC in place (was on ${_cur:-detached})"
      fi
    fi
  elif [ "$PLACE" = shared ]; then
    # the branch is a ref only: the clone's checkout, its staging area and every file on disk are left exactly as they are
    if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$BR"; then echo "afx-start: resuming $BR as a shared-clone branch (not checked out)"
    elif git -C "$ROOT" show-ref --verify --quiet "refs/remotes/origin/$BR"; then git -C "$ROOT" branch -q --no-track "$BR" "origin/$BR" || { echo "afx-start: could not create $BR from origin" >&2; exit 2; }; echo "afx-start: resuming $BR from origin as a shared-clone branch (not checked out)"
    elif [ "$RESUME" = 1 ]; then echo "afx-start: --resume: no branch $BR in this clone or on origin; run without --resume to start it" >&2; exit 2
    else git -C "$ROOT" branch -q --no-track "$BR" "origin/$DEF" || { echo "afx-start: could not create $BR" >&2; exit 2; }
    fi
    echo "afx-start: the clone is in use (${SHARED_WITH:-another agent}); it was NOT switched. Work in it on your own files and commit them to $BR with afx-commit.sh."
    afx_log_decision "$REPONAME $TOPIC shared place (clone stays on ${_cur:-detached})"
  else echo "afx-start: resuming existing worktree $WT (old checkout; nothing new created)"
  fi
fi
GD="$(git -C "$WT" rev-parse --absolute-git-dir)"
# ownership marker (see afx-removal-record.sh): delete paths remove only dirs they can prove they own or that hold no unique work
[ "$MODE" = local ] && [ "${PLACE:-}" != inplace ] && [ -f "$HERE/afx-removal-record.sh" ] && { . "$HERE/afx-removal-record.sh"; [ -f "$GD/afx-owner" ] || afx_owner_marker_write "$WT" afx-start.sh; }
# R76(a): record which session created this worktree, so afx-session-end.sh can list exactly this session's unfinished worktrees
_sid="${CLAUDE_CODE_SESSION_ID:-${AFX_SESSION_ID:-${AFX_CLAIM_OWNER:-}}}"
[ "$MODE" = local ] && [ "${PLACE:-}" != inplace ] && [ -n "$_sid" ] && [ -f "$GD/afx-owner" ] && ! grep -q '^session=' "$GD/afx-owner" 2>/dev/null && printf 'session=%s\n' "$_sid" >> "$GD/afx-owner"
[ "$MODE" = local ] && [ "${PLACE:-}" != inplace ] && [ -n "${AFX_AGENT_NAME:-}" ] && [ -f "$GD/afx-owner" ] && ! grep -q '^agent=' "$GD/afx-owner" 2>/dev/null && printf 'agent=%s\n' "$AFX_AGENT_NAME" >> "$GD/afx-owner"
[ -n "$GOAL" ] && printf '%s\n' "$GOAL" > "$GD/afx-goal"
echo "WORKTREE $WT"
echo "BRANCH   $BR (from origin/main $(git -C "$WT" rev-parse --short origin/main))"
if [ "$MODE" = local ]; then
  case "${PLACE:-}" in
    inplace) _pd="the repo's single clone, no extra checkout";;
    shared) _pd="the repo's single clone, shared: it stays on $(git -C "$ROOT" symbolic-ref -q --short HEAD || echo detached); your branch is a ref, not checked out";;
    extra) _pd="the one extra checkout for this repo; afx-finish removes it on merge";;
    *) _pd="legacy worktree under .claude/worktrees";;
  esac
  echo "PLACE    ${PLACE:-?} ($_pd)"
fi
echo "GOAL     $( [ -f "$GD/afx-goal" ] && cat "$GD/afx-goal" || echo '(none recorded: pass --goal next time; state it in your first message)')"
if [ "$MODE" = replit ]; then
  echo "NEXT     edit here (this branch is the sanctioned place on Replit; no worktree needed). Commit with explicit paths, then: $HERE/afx-finish.sh   (pushes and prints the PR link; the Mac lander gates and merges)"
elif [ "${PLACE:-}" = shared ]; then
  echo "NEXT     edit only the files of your task in WORKTREE; commit them with: $HERE/afx-commit.sh --branch $BR -m \"<message>\" --push -- <paths>"
  echo "         (for a file other agents also edit, commit only your hunks: --patch <file>); then land with: $HERE/afx-finish.sh --branch $BR"
else
  echo "NEXT     work in WORKTREE, commit with explicit paths, then: $HERE/afx-finish.sh   (gate, land, cleanup, verified report)"
fi
# R88: the sprint row goes In progress now, by the tool (instant stamp: queued, batched into one docs-only hub commit; a failure never blocks the start)
if [ "${AFX_SPRINT_STAMP:-1}" = 1 ] && [ -f "$HERE/afx-sprint.sh" ]; then
  _ROWID="$(printf '%s' "$ROW" | tr 'a-z' 'A-Z')"
  [ -n "$_ROWID" ] || _ROWID="$(printf '%s %s' "$BR" "$TOPIC" | grep -Eio '[a-z]{2,}[a-z0-9]*-[0-9]{4}-[0-9]+(-[0-9]+)?' | head -1 | tr 'a-z' 'A-Z')"
  if [ -z "$_ROWID" ] && [ -t 0 ] && [ -t 1 ]; then printf 'afx-start: sprint row id for %s (for example PERSONA-1129-17; empty = none): ' "$BR"; read -r _ROWID; fi
  if [ -n "$_ROWID" ]; then
    ( cd "$WT" 2>/dev/null && bash "$HERE/afx-sprint.sh" start "$_ROWID" --branch "$BR" --title "${GOAL:-$TOPIC}" ) 2>&1 | sed 's/^/SPRINT   /' || true
    echo "SPRINT   commit with the trailer:  Sprint: $_ROWID   (afx-commit.sh adds it for you)"
  else echo "SPRINT   no row recorded. Stamp one now:  afx-sprint.sh start <ROW-ID> --branch $BR   (R88: a branch with commits and no row is listed by afx-sprint.sh status)"; fi
fi
exit 0
