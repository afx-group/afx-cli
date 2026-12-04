#!/bin/bash
# afx-finish.sh: end a task the one right way: land it and PROVE it is done. "Done means merged": in main, branch deleted, clone back on main. Single-clone rule: it runs IN the repo's one clone and creates or leaves no worktree or _wt checkout.
#
#   scripts/afx-guard/afx-finish.sh [--gate "<cmd>"] [--title T] [--body-file F] [--gate-docs-only] [--fixes-main] [--dry-run]
#
# Run inside the task's worktree (or the Replit branch) after committing. It
#   1 lists uncommitted files (other sessions' work in the shared clone: never landed, never touched; AFX_FINISH_CLEAN=1 refuses instead) and refuses a branch with nothing to land
#   2 calls afx-land.sh (toolkit index autosync commit in the hub, fresh base, gate, push, PR with Evidence, merge, cleanup); --gate may be omitted when main-gates.txt has one row
#   3 on a stop, prints which of the three blocker classes it is and the one command that fixes it, and exits with afx-land's code
#   4 on success, verifies against GitHub (never from memory): the branch tip is in origin/main, the remote branch is gone, the worktree
#     is gone, and prints a report line to paste: FINISH: DONE landed PR #N SHA <merge sha>
# Env: AFX_LAND (test seam), AFX_GH (gh override), AFX_PR_FOOTER (text appended to the generated PR body).
set -u
# (d) SC6: a landing launched from a shared clone runs the installed guard export (a copy of origin/main), never the working-tree scripts another agent may be editing.
# AFX_LAND_FROM_TREE=1 keeps the tree's own scripts (testing a branch's own changes). Only when this script lives in the repo being landed.
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
_AFX_X="${AFX_GUARD_EXPORT_DIR:-$(afx_home afx-guard)}"; _AFX_SD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
if [ "${AFX_LAND_FROM_TREE:-0}" != 1 ] && [ -z "${AFX_LAND_FROM_EXPORT:-}" ] && [ -f "$_AFX_X/afx-finish.sh" ] && [ "$_AFX_SD" != "$(cd "$_AFX_X" 2>/dev/null && pwd -P)" ]; then
  _AFX_ST="$(git -C "$_AFX_SD" rev-parse --show-toplevel 2>/dev/null)"; _AFX_PT="$(git rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$_AFX_ST" ] && [ "$_AFX_ST" = "$_AFX_PT" ]; then
    echo "afx-finish: running the installed guard export ($_AFX_X), not this working tree's scripts (AFX_LAND_FROM_TREE=1 keeps the tree's)" >&2
    export AFX_LAND_FROM_EXPORT=1; exec bash "$_AFX_X/afx-finish.sh" "$@"
  fi
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
LAND="${AFX_LAND:-$HERE/afx-land.sh}"; GH="${AFX_GH:-gh}"
export AFX_LAND_FOREGROUND=1   # afx-finish needs the land's exit code, so a --branch landing must not detach here (afx-land.sh detaches --branch by default, 2026-11-29)
PASS=(); TITLE=""; BODY=""; DRY=0; BRANCH_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --gate|--base) case "${2:-}" in ""|-*) echo "afx-finish: $1 needs a value, got '${2:-}'. A flag (--help, -h) is never a value; run afx-finish.sh --help for usage" >&2; exit 2;; esac; PASS+=("$1" "$2"); shift 2;;
    --gate-docs-only|--fixes-main|--no-ratchet|--full-gate) PASS+=("$1"); shift;;
    --title) TITLE="${2:-}"; shift 2;;
    --body-file) BODY="${2:-}"; shift 2;;
    --dry-run) DRY=1; shift;;
    --branch) BRANCH_ARG="${2:-}"; [ -n "$BRANCH_ARG" ] || { echo "afx-finish: --branch needs a branch name" >&2; exit 2; }; shift 2;;
    -h|--help) sed -n 2,15p "$0"; exit 0;;
    *) echo "afx-finish: unknown argument $1" >&2; exit 2;;
  esac
done
# WARN when this script is read from a hub clone that is on a non-main branch while landing ANOTHER repo: the file can change under a running landing; use the installed guard.
{ _sd="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; _st="$(git -C "$_sd" rev-parse --show-toplevel 2>/dev/null)"; _ct="$(git rev-parse --show-toplevel 2>/dev/null)"; _sb="$(git -C "$_sd" branch --show-current 2>/dev/null)"
  if [ -n "$_st" ] && [ -n "$_ct" ] && [ "$_st" != "$_ct" ] && [ -n "$_sb" ] && [ "$_sb" != main ] && [ "$_sb" != master ]; then
    echo "WARN: $(basename "$0") is running from the hub clone on branch $_sb while landing another repo; that file can change mid-run. Use the installed guard: bash ~/.afx/afx-guard/$(basename "$0") (or guard/current once migrated)." >&2
  fi; unset _sd _st _ct _sb; }
# --branch wip/x (SC6): land a branch from its PUSHED ref; the clone, its branch and its tree are neither read as "the task" nor touched.
if [ -n "$BRANCH_ARG" ]; then
  git rev-parse --show-toplevel >/dev/null 2>&1 || { echo "afx-finish: not inside a git repo" >&2; exit 2; }
  git fetch -q origin || { echo "afx-finish: git fetch origin failed" >&2; exit 2; }
  git fetch -q origin "+refs/heads/$BRANCH_ARG:refs/remotes/origin/$BRANCH_ARG" 2>/dev/null || { echo "afx-finish: $BRANCH_ARG is not on origin: push it first (afx-commit.sh --push)" >&2; exit 2; }
  SHA="$(git rev-parse "origin/$BRANCH_ARG")"; AHEAD="$(git rev-list --count "origin/main..$SHA")"
  [ "$AHEAD" -gt 0 ] || { echo "afx-finish: $BRANCH_ARG has nothing ahead of origin/main; nothing to land" >&2; exit 2; }
  [ -n "$TITLE" ] || TITLE="$([ "$AHEAD" = 1 ] && git log -1 --format=%s "$SHA" || echo "$BRANCH_ARG")"
  if [ -z "$BODY" ]; then BODY="$(mktemp "${TMPDIR:-/tmp}/afx-finish-body.XXXXXX")"; { echo "## Goal"; echo "(landed from the pushed ref $BRANCH_ARG)"; echo; echo "## Changes"; git log --format='- %s' "origin/main..$SHA"; [ -n "${AFX_PR_FOOTER:-}" ] && { echo; printf '%s\n' "$AFX_PR_FOOTER"; }; } > "$BODY"; fi
  ARGS=("${PASS[@]+"${PASS[@]}"}" --branch "$BRANCH_ARG" --title "$TITLE" --body-file "$BODY"); [ "$DRY" = 1 ] && ARGS+=(--dry-run)
  bash "$LAND" "${ARGS[@]}"; RC=$?
  if [ "$RC" -ne 0 ]; then echo "FINISH: NOT DONE (afx-land --branch exit $RC). Branch $BRANCH_ARG at $SHA is preserved on origin. The 'afx-land: STOP' line above names the cause." >&2; exit "$RC"; fi
  [ "$DRY" = 1 ] && { echo "FINISH: dry run passed; nothing merged"; exit 0; }
  git fetch -q origin; OK=1; WHY=""
  git merge-base --is-ancestor "$SHA" origin/main 2>/dev/null || git merge-base --is-ancestor "$(git rev-parse "origin/$BRANCH_ARG" 2>/dev/null || echo "$SHA")" origin/main 2>/dev/null || { OK=0; WHY="$WHY tip-not-in-origin/main"; }
  git ls-remote --exit-code --heads origin "$BRANCH_ARG" >/dev/null 2>&1 && [ "${KEEP_REMOTE:-0}" != 1 ] && { OK=0; WHY="$WHY remote-branch-still-exists"; }
  PRN="$($GH pr list --state merged --head "$BRANCH_ARG" --json number -q '.[0].number' 2>/dev/null || true)"
  if [ "$OK" = 1 ]; then echo "FINISH: DONE landed PR #${PRN:-?} SHA $(git rev-parse --short origin/main); branch deleted; the clone was not touched"; exit 0; fi
  echo "FINISH: LANDED BUT NOT CLEAN:$WHY." >&2; exit 9
fi
WT="$(cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && pwd -P)" || { echo "afx-finish: not inside a git repo" >&2; exit 2; }
GC="$(git rev-parse --git-common-dir)"; ROOT="$(cd "$GC/.." && pwd -P)"
BR="$(git symbolic-ref -q --short HEAD)" || { echo "afx-finish: detached HEAD; switch to your task branch" >&2; exit 2; }
case "$BR" in main|master|staging) echo "afx-finish: on $BR; finish runs on a task branch" >&2; exit 2;; esac
# wrong-branch guard (2026-11-29): the clone may have been switched under this session; never land a branch another live session claimed
_CGC0="$(git rev-parse --git-common-dir)"; _CREPO0="$(basename "$(cd "$_CGC0/.." && pwd)")"
if [ -f "$HERE/afx-claim.sh" ]; then
  _CC_OUT=$(bash "$HERE/afx-claim.sh" landcheck "$_CREPO0" "$BR" 2>&1 >/dev/null); _CC_RC=$?
  if [ "$_CC_RC" = 5 ]; then echo "afx-finish: ${_CC_OUT#afx-claim: }" >&2; echo "FINISH: NOT DONE (exit 5): wrong branch for this session; nothing was landed." >&2; exit 5; fi
fi
if [ -n "$(git status --porcelain)" ]; then
  if [ "${AFX_FINISH_CLEAN:-0}" = 1 ]; then
    echo "afx-finish: uncommitted changes (AFX_FINISH_CLEAN=1). Commit them with explicit paths, then rerun:" >&2
    git status --short >&2
    echo "  git add <file> [<file>...] && git commit -m \"<subject>\"" >&2; exit 3
  fi
  # Shared clone (owner 2026-11-29): other sessions' in-progress files never block a landing. Only COMMITS land; these stay in place, untouched.
  echo "afx-finish: shared clone: these uncommitted files are NOT landed and are left untouched (another session's in-progress work, or yours: commit it first if it belongs in this landing):" >&2
  git status --short >&2
  export AFX_LAND_SHARED_DIRTY=1
fi
git fetch -q origin || { echo "afx-finish: git fetch origin failed" >&2; exit 2; }
AHEAD="$(git rev-list --count origin/main..HEAD)"
[ "$AHEAD" -gt 0 ] || { echo "afx-finish: no commits ahead of origin/main; nothing to land" >&2; exit 2; }
SHA="$(git rev-parse HEAD)"
[ -n "$TITLE" ] || TITLE="$([ "$AHEAD" = 1 ] && git log -1 --format=%s || echo "$BR")"
if [ -z "$BODY" ]; then
  GD="$(git rev-parse --absolute-git-dir)"; BODY="$(mktemp "${TMPDIR:-/tmp}/afx-finish-body.XXXXXX")"
  { echo "## Goal"; [ -f "$GD/afx-goal" ] && cat "$GD/afx-goal" || echo "(not recorded)"; echo; echo "## Changes"; git log --format='- %s' origin/main..HEAD; [ -n "${AFX_PR_FOOTER:-}" ] && { echo; printf '%s\n' "$AFX_PR_FOOTER"; }; } > "$BODY"
fi
# advisory: warn about banned reporting phrases in the PR body (never blocks)
[ -f "$HERE/afx-report-lint.sh" ] && { bash "$HERE/afx-report-lint.sh" --file "$BODY" >&2 || echo "afx-finish: ADVISORY: the PR body above uses banned phrases; add proof: lines or reword (landing continues)" >&2; }
ARGS=("${PASS[@]+"${PASS[@]}"}" --title "$TITLE" --body-file "$BODY"); [ "$DRY" = 1 ] && ARGS+=(--dry-run)
bash "$LAND" "${ARGS[@]}"; RC=$?
if [ "$RC" -ne 0 ]; then
  case "$RC" in
    3) HINT="a merge conflict is yours to resolve: merge origin/main, keep both sides' quality code, commit, rerun afx-finish.sh";;
    4) HINT="the gate failed or none is configured. Read the gate output above, fix the cause (also fix a failure that exists on origin/main only if it blocks you; say so in the PR), rerun";;
    5) HINT="the wrong-branch guard or the rules check stopped it (a 'STOP (5)' line above says which): the 'afx-land: STOP (5)' line above names the cause and usually the exact fix command (for example a drifted rules block: run the sync command it prints, commit, rerun). A secret in the diff or destructive SQL without a snapshot line is OWNER-ONLY";;
    6) HINT="push or merge failed: show the error above; a network or GitHub outage is EXTERNAL, anything else is yours";;
    *) HINT="see the afx-land output above";;
  esac
  echo "FINISH: NOT DONE (afx-land exit $RC). $HINT. Branch tip $SHA is preserved; do not delete the worktree by hand."; exit "$RC"
fi
[ "$DRY" = 1 ] && { echo "FINISH: dry run passed; nothing merged"; exit 0; }
cd "$ROOT" || exit 2
git fetch -q origin
OK=1; WHY=""
git merge-base --is-ancestor "$SHA" origin/main 2>/dev/null || { OK=0; WHY="$WHY tip-not-in-origin/main"; }
git ls-remote --exit-code --heads origin "$BR" >/dev/null 2>&1 && { OK=0; WHY="$WHY remote-branch-still-exists"; }
[ -d "$WT" ] && [ "$WT" != "$ROOT" ] && { OK=0; WHY="$WHY worktree-still-exists"; }
# single-clone rule (owner 2026-11-26): the lander never leaves a checkout under <clones>/_wt/<repo>; flag one if an old lander left it
[ -d "$(dirname "$ROOT")/_wt/$(basename "$ROOT")" ] && { OK=0; WHY="$WHY lander-checkout-_wt-still-exists (remove with: git worktree remove <path>)"; }
PRN="$($GH pr list --state merged --head "$BR" --json number -q '.[0].number' 2>/dev/null || true)"
MSHA="$(git rev-parse --short origin/main)"
if [ "$OK" = 1 ]; then echo "FINISH: DONE landed PR #${PRN:-?} SHA $MSHA; branch deleted; worktree removed"; exit 0; fi
echo "FINISH: LANDED BUT NOT CLEAN:$WHY. Run: $LAND --cleanup (from the worktree) and rerun afx-finish.sh to re-verify." >&2; exit 9
