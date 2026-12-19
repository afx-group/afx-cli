#!/bin/bash
# afx-land.sh: land the current branch on the default branch, safely, from any machine or agent. THE one way to merge.
# Owner decision 2026-10-08: every machine/agent may merge its own code. This script is what makes that safe: it does
# the steps people and agents skip (fresh base, gate, evidence, rules, cleanup), so merging never creates divergence.
#
#   scripts/afx-guard/afx-land.sh --gate "<command>" [--title T] [--body-file F] [--slug owner/repo] [--base main] [--dry-run] [--keep-branch]
#   scripts/afx-guard/afx-land.sh [--no-ratchet] ...           skip the optional error ratchet (see step 3b)
#   OFFICIAL LANDING POLICY (owner 2026-11-08, rule R66), data-driven: where the main-gates row runs comes from THIS machine's profile in
#                                                              registry/fleet.json (afx-land-profile.sh; `afx-land.sh --explain-profile` prints it and why):
#                                                              gateHost local = row runs here through the gate-slot lock, at most maxLocalGates at once;
#                                                              runner/none = push and HAND OFF (exit 9), the lead machine gates; Replit is a gate host only
#                                                              by AFX_LAND_ROW_REMOTE=1. Env overrides: AFX_LAND_ROW_LOCAL=1|0, AFX_LAND_ROW_REMOTE=1,
#                                                              AFX_LAND_QUEUE=1, AFX_LAND_LOCAL_GATES=N. The queue is off unless the profile says remote or
#                                                              AFX_LAND_QUEUE=1. After the merge sync Replit with afx-remote-ops.sh <VENTURE> align-main --apply.
#   MERGE-ORDER QUEUE + AREA-SCOPED RE-CHECK (2026-11-29): in the hub a landing takes a ticket (refs/afx/land-queue/<repo>/..., afx-land-queue.sh) BEFORE its gate, gates in parallel
#                                                              with the others and merges only at the head of the queue (stale tickets: dead pid here, no heartbeat, or older than 6 h; released on
#                                                              exit; AFX_LAND_MERGE_QUEUE=0|1 off/on for any repo). When origin/<base> moved while gating, step 6b maps the new commits' files and this
#                                                              change's files to gate areas (afx-land-recheck.sh): disjoint = merge + git diff --check + typecheck steps only; overlap = only the
#                                                              overlapping areas' steps; AFX_LAND_RECHECK=full (or any doubt) = the old full re-run. The branch must be this session's claim (exit 5, afx-claim.sh landcheck).
#   AFX_RATCHET_REMOTE=1|0 (or machine.conf heavy_local=none)   run the ratchet on the venture's Replit workspace after the push (step 4c) instead of locally;
#                                                              for a machine that cannot install dependencies. The ratchet still runs; this is not --no-ratchet.
#   scripts/afx-guard/afx-land.sh --shots ...                  OPT-IN advisory (step 9): after a landing, if the repo has shots.config.json and the
#                                                              merged diff touches app source, print the exact afx-shots command (docs/AFX_SHOTS.md)
#   scripts/afx-guard/afx-land.sh --status                    READ-ONLY: every landing in flight on this machine: repo, branch, stage (queued /
#                                                              gate running / ratchet / merging), elapsed time and the last log line, plus the
#                                                              machine load and gate slots (records in ~/.afx/land-status, AFX_LAND_STATUS_DIR)
#   scripts/afx-guard/afx-land.sh --no-preflight [...]        skip the cheap pre-check (AFX_LAND_NO_PREFLIGHT=1), see "preflight" below
#   scripts/afx-guard/afx-land.sh --gate-docs-only  [...]     (only when every changed file is a .md or under docs/)
#   scripts/afx-guard/afx-land.sh --cleanup [--discard-churn] [--base main] [--no-janitor] [--janitor-hours N]
#                                                              remove THIS worktree and its local branch, but only after confirming
#                                                              the tip is in origin/<base> or equals the pushed remote branch (exit 7 otherwise).
#                                                              Then runs afx-worktree-clean.sh over the repo (merged + clean + idle >= N hours,
#                                                              default 24; skip with --no-janitor). If the folder cannot be deleted ("Directory not
#                                                              empty", "Permission denied") the exact one-line manual command is printed and the exit is 8.
#
# Steps, in order; it stops at the first failure and says why (exit codes below):
#   1 preflight   inside a git repo, on a work branch (never the default branch), no modified tracked files, fetch origin
#   2 fresh base  if origin/<base> is not already in this branch, merge it in; a merge CONFLICT is not resolved by the tool:
#                 the merge is aborted and the author fixes it (exit 3)
#   3 gate        --gate runs through afx-gate-run.sh (the 3-slot lock) when present; its exit code must be 0 (exit 4).
#                 No gate, no merge: --gate-docs-only is the only exception and it checks the files really are docs.
#   3b ratchet    OPTIONAL: only when the target repo has .afx/ratchet-baseline.json. afx-ratchet.sh run --lower re-runs the stored
#                 typecheck/test commands and fails (exit 4) on any NEW tsc error or newly failing test; a lower count is committed
#                 into the branch as the new baseline. Repos without that file are untouched. Docs-only landings skip it.
#   4 push        plain push of this branch, never a force (exit 6 if it is rejected)
#   5 pull request  created or reused; an Evidence section with the literal gate command and EXIT code is written into its body
#   6 rules       afx-pr-ready.sh --pr N must say READY: clean, Evidence with a literal EXIT 0, and none of the hard stops (secret or .env value,
#                 destructive SQL without a "snapshot: <ref>" line naming an existing origin archive/ or refs/afx/ ref) unless the owner put the label `owner-ok` (exit 5)
#   7 merge       `gh pr merge --merge` (a normal merge commit), then verify the branch tip really is in origin/<base> (exit 6)
#   8 cleanup     delete THIS branch on the remote (never rescue/ preserve/ archive/ backup/ salvage/ prefixes); report
# DEPENDENCY MAJORS (HUB-1202): afx-dep-major-check.sh stops (exit 5) a branch that bumps a dependency across a semver major (dependabot or human; Expo/React Native minors count) unless the PR body has `owner-approved-upgrade: <reason>`; --fixes-main does not exempt it.
# --fixes-main (2026-10-13): when afx-main-health.sh recorded that this repo's current main fails its full gate, afx-land.sh stops
#   (exit 5) unless the change is marked as that fix with --fixes-main (stated in the PR Evidence). Main stays green. A repo with an
#   error-ratchet baseline is in a burn-down: its ratchet already blocks any new error, so the red-main block does not apply there.
# --cleanup extras (2026-10-13): works on a detached HEAD whose commit is in origin/<base>; never deletes a local branch with a protected
#   prefix; copies gitignored env/key files to ~/.afx/set-aside/<date>/<repo>/<worktree>/secrets before removing the folder.
#   --cleanup --discard-churn also clears small generated edits: the tracked diff is saved as tracked-edits.patch and untracked files are
#   moved (not deleted) into the same set-aside folder. It refuses migrations/SQL/env edits and anything over 25 files or 600 lines
#   (AFX_CHURN_MAX_FILES / AFX_CHURN_MAX_LINES), so real work is committed and pushed, never discarded.
# After ANY stop (exit 3 to 6) the commits may exist only in this worktree: never remove it or delete the branch by hand
# (on 2026-10-08 a cleanup line run after a failed gate deleted the only copy of a commit). Use --cleanup, which checks first.
#   9 shots       OPT-IN, advisory, never changes the exit code: with --shots, when <repo>/shots.config.json exists and the merged diff touches
#                 files outside docs, print `afx-shots run <venture> --changed-since <pre-merge sha> --diff` (docs/AFX_SHOTS.md "Maintenance loop")
#   7b verify     (2026-10-15) after the merge, afx-main-health.sh --only <repo> runs the repo's gate row against the merged main in the
#                 background; RED writes ~/.afx/alerts/<repo>-<sha>.txt, notifies and shows in the afx-where-am-i banner.
#   4b main row   (2026-10-15) the repo's main-gates.txt row is the MINIMUM gate: when --gate does not contain it, the row runs too (Replit via
#                 afx-remote-gate.sh for a hosted repo, local otherwise) after the push; the PR Evidence names both. Gate text always runs
#                 under `bash -o pipefail -c`; an empty or no-op gate (true, :, exit 0, echo ...) is refused unless --gate-docs-only.
#   2d queue      (2026-10-31; OFF by default since 2026-11-08, AFX_LAND_QUEUE=1 opts in): before a heavy gate a FIFO ticket on origin
#                 (refs/afx/land-queue/<repo>/*, afx-land-queue.sh) is taken; the landing waits its turn, merges origin/<base> on getting it, then
#                 gates, so concurrent landings stop invalidating each other's 15-25 minute gate. Ticket released on any exit; stale ones reclaimed.
#   6b lock       (2026-10-15; mode chosen per machine 2026-10-21) on a machine with under 16 GB RAM (fleet registry) a per-repo landing
#                 lock (afx-lock.sh, ~/.afx/locks/land-<repo>.lock) is held across the merge; on 16 GB and up no lock is taken. In both
#                 modes, if origin/<base> moved meanwhile it is merged in and the whole flow re-runs (max 3 passes), so each landing is
#                 gated against the main it lands on. Released on exit; a dead holder is reclaimed.
# Process-speed additions (2026-10-28, owner: gates and landing hinder progress):
#   light gate    when EVERY changed path matches light-gate-paths.txt (config/docs only; never source, lockfiles, migrations, hooks) the
#                 cheap gate runs (git diff --check + JSON/TOML parse) INSTEAD of --gate and the main-gates row; the PR Evidence says
#                 "light gate (config-only)". Any unknown path, or a missing parser, fails closed to the full gate. --full-gate forces the full one.
#   default gate  --gate may be omitted when main-gates.txt has exactly one row for the repo; an explicit --gate always wins.
#   auto-cleanup  after LANDED the --cleanup logic runs by itself (it re-verifies the tip is in origin/<base>). A folder git cannot delete
#                 is never rm -rf'd: the one-line Finder-trash command is logged. --no-auto-cleanup / AFX_LAND_NO_AUTOCLEANUP=1 skips it.
#   align hint    after LANDED, when main-gates.txt gives the repo a Replit venture, the exact afx-remote-ops.sh align-main/install/status
#                 lines are printed. --align-workspace runs them (dry run first; stops on ALIGN_NEEDS_RESCUE=yes unless --align-workspace=preserve).
#   heartbeat     a one-line progress print every AFX_LAND_HEARTBEAT_S seconds (default 300) while a gate runs: elapsed, gate-slot state, load.
# Landing-speed additions (2026-10-28, second pass):
#   load cap      a heavy local gate does not start while the 1-minute load average is over a ceiling (default 1.2 x logical CPUs, so 12 on
#                 a 10-core M1 Max; AFX_GATE_LOAD_MAX, AFX_GATE_LOAD_WAIT_S, AFX_GATE_LOAD_WAIT=0 off) and at most the slot count run at once;
#                 it queues with "waiting for load to drop (load X, ceiling Y)" lines (afx-gate-slots.sh / afx-capacity.sh).
#   preflight     before any gate: git diff --check, merge-conflict markers, lockfile vs package.json (only when one changed), declared
#                 check:generated script (afx-land-preflight.sh). A failure prints the exact fix command and stops with exit 4.
#   scoped rows  (2026-11-03) scoped-gates.txt lists "repo|path-prefix|reason". When every changed path is under a listed prefix or is docs/**/*.md,
#                 the full main-gates row is skipped and the caller's --gate is the gate; --full-gate forces the row; post-merge verification (7b) still runs it (hub: nightly only, R82).
#   targeted      (2026-11-29, R75 amended) in a repo listed in AFX_LAND_TARGETED_REPOS (default: afx-hub), a caller-supplied --gate that
#                 exits 0 is the merge gate: the full main-gates row runs on main nightly instead; --full-gate / AFX_LAND_TARGETED=0 restore it.
#   light lane    the REMOTE main-gates row runs in the light lane (AFX_GATE_CLASS=light, no install, own lock) when every changed path is
#                 docs/**, *.md or scripts/**/*.sh (renames counted both ways) and the row command needs no pnpm/npm/npx/yarn/tsc/vitest/jest/
#                 node_modules; anything else, or an unreadable list, stays heavy. The Evidence says "GATE_CLASS light|heavy".
#   status        --status above. Stage records are written by every landing; a dead process shows as "gone".
# Exit codes: 0 landed (or dry-run passed), 2 usage/preflight, 3 conflict, 4 gate failed or missing, 5 rules say not ready, 6 push/merge failed,
#             7 --cleanup refused (the tip is not on GitHub), 8 --cleanup done on GitHub's side but the worktree folder could not be deleted
#             (the manual command is printed; nothing is lost), 9 HANDOFF: this machine's profile (fleet.json) is not a landing gate host; the branch is pushed
#             and the lead machine gates and merges it (afx-land.sh --explain-profile prints the profile and why),
#             10 GATE_NEEDS_MISSING: the repo is gate_host=local in gate-hosts.txt (its row always runs on this machine) and a sibling checkout named in
#             gate_needs is not a clone under the clones root here; nothing is merged (clone it, or land from a machine that has it).
#             5 also GATE_HOST_LOCAL_REFUSED (2026-11-29): the repo is gate_host=local but this machine's profile forbids heavy local gates (machine.conf heavy_local=none,
#             or a runner/none registry profile); stops before any install with 'platform-evidence: deferred-to <machine> <branch>' naming a local-gating machine.
#             12 android router missing: afx-android-route.sh is not an executable file beside afx-land.sh (reinstall the guard); fail closed.
#             11 ANDROID_HOST: the diff has Android code (a .kt/.kts/.gradle/.java file, AndroidManifest.xml, or a non-.md file under artifacts/*-android/) and this
#             machine is not the Android host (the Lenovo PC by default); land from the Lenovo. *.md under an Android folder stays docs-only (afx-android-route.sh).
#             13 STALE_OVERWRITE (rule N12, step 2a2): landing would discard code origin/<base> gained after the branch forked (files named on stderr); a file
#             that matches registry/generated-files.txt is exempt (regenerated, not hand-written); override with `stale-overwrite: intended <reason>` in the PR body (afx-stale-overwrite.sh).
# Portable to bash 3.2 / Git Bash. `gh` is overridable with AFX_GH for tests.
# Windows (Git Bash) defaults Python to cp1252: a refusal text with an emoji or non-Latin letters raised UnicodeEncodeError and hid the reason (Lenovo, 2026-11-19).
# Force UTF-8 for every python helper this script (and the scripts it calls) runs, whatever the caller's environment says.
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
SELF="${BASH_SOURCE[0]:-$0}"; case "$SELF" in /*) ;; *) SELF="$PWD/$SELF";; esac
# (d) SC6 (2026-11-29): in a SHARED clone other agents edit the working tree while a landing runs, so a landing launched from the clone's own scripts re-executes itself from the
# installed guard export (~/.afx/afx-guard, a copy of origin/main) and never runs half-edited code. AFX_LAND_FROM_TREE=1 keeps the tree's own scripts (testing a branch's own
# changes, e.g. the bundle that carries this very change). Only when the script lives in the repo being landed (cwd's repo == the script's repo); tests and other repos are unaffected.
_AFX_X="${AFX_GUARD_EXPORT_DIR:-$(afx_home afx-guard)}"; _AFX_SD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
if [ "${AFX_LAND_FROM_TREE:-0}" != 1 ] && [ -z "${AFX_LAND_FROM_EXPORT:-}" ] && [ -f "$_AFX_X/afx-land.sh" ] && [ "$_AFX_SD" != "$(cd "$_AFX_X" 2>/dev/null && pwd -P)" ]; then
  _AFX_ST="$(git -C "$_AFX_SD" rev-parse --show-toplevel 2>/dev/null)"; _AFX_PT="$(git rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$_AFX_ST" ] && [ "$_AFX_ST" = "$_AFX_PT" ]; then
    echo "afx-land: running the installed guard export ($_AFX_X, exported from $(cat "$_AFX_X/.exported-from-sha" 2>/dev/null | cut -c1-9)), not this working tree's scripts (AFX_LAND_FROM_TREE=1 keeps the tree's)" >&2
    export AFX_LAND_FROM_EXPORT=1; exec bash "$_AFX_X/afx-land.sh" "$@"
  fi
fi
ORIG_ARGS=("$@")   # kept for step 6b, which re-runs this script when origin moved while it waited for the landing lock
# A Windows-style path in AFX_GUARD_DIR / AFX_REMOTE_GATE / AFX_MAIN_GATES (C:\Users\x\afx-guard, C:/x) made every `[ -x ... ]` and `.` on it fail
# in Git Bash, so the main-gates row silently ran locally instead of on Replit (Lenovo, 2026-11-03). Convert to the POSIX form first.
_afx_posix_path() {
  case "$1" in
    *\\*|[A-Za-z]:[\\/]*)
      if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1" 2>/dev/null && return 0; fi
      printf '%s' "$1" | sed -e 's#\\#/#g' -e 's#^\([A-Za-z]\):#/\1#' | awk '{ if (match($0, /^\/[A-Za-z]\//)) $0 = "/" tolower(substr($0, 2, 1)) substr($0, 3); print }';;
    *) printf '%s\n' "$1";;
  esac
}
[ -n "${AFX_GUARD_DIR:-}" ] && AFX_GUARD_DIR="$(_afx_posix_path "$AFX_GUARD_DIR")"
[ -n "${AFX_REMOTE_GATE:-}" ] && AFX_REMOTE_GATE="$(_afx_posix_path "$AFX_REMOTE_GATE")"
[ -n "${AFX_MAIN_GATES:-}" ] && AFX_MAIN_GATES="$(_afx_posix_path "$AFX_MAIN_GATES")"
_AFX_LAND_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_AFX_LAND_DIR="${AFX_GUARD_DIR:-$_AFX_LAND_SELF_DIR}"
# Still not a directory holding this guard (a typo, a path from another machine): say which path was tested and use this script's own directory.
if [ ! -f "$_AFX_LAND_DIR/afx-platform.sh" ]; then
  echo "afx-land: AFX_GUARD_DIR='${AFX_GUARD_DIR:-}' is not a directory holding afx-platform.sh (tested '$_AFX_LAND_DIR'); using this script's own directory '$_AFX_LAND_SELF_DIR'" >&2
  _AFX_LAND_DIR="$_AFX_LAND_SELF_DIR"
fi
if [ -n "${AFX_GUARD_DIR:-}" ]; then export AFX_GUARD_DIR="$_AFX_LAND_DIR"; fi   # the scripts this one runs (gate slots, capacity) read it too: hand them the usable path
. "$_AFX_LAND_DIR/afx-platform.sh"
# PR lookup/create/merge: retry once, then the REST pulls endpoint; prints gh's real error. Loaded from this script's own directory
# (it ships beside afx-land.sh), so an AFX_GUARD_DIR install older than this script can never leave the functions undefined.
. "$_AFX_LAND_SELF_DIR/afx-gh-pr.sh"
# merge of origin/<base> into the branch: a conflict only in registered generated files is regenerated and committed (afx-land-merge.sh, KB-001);
# a real conflict aborts as before. The plain fallback keeps this script working if the helper is missing.
[ -r "$_AFX_LAND_DIR/afx-land-merge.sh" ] && . "$_AFX_LAND_DIR/afx-land-merge.sh"
# background jobs this script starts after a merge (post-merge verification, rules rollout) run from the MAIN checkout, never from the worktree being
# landed: a job left standing in the worktree keeps it busy and the auto-cleanup cannot remove it (afx-land-detach.sh; hub #1246 and #1247, exit 8).
[ -r "$_AFX_LAND_DIR/afx-land-detach.sh" ] && . "$_AFX_LAND_DIR/afx-land-detach.sh"
type afx_land_detach >/dev/null 2>&1 || afx_land_detach() { local l="$1"; shift; ( nohup "$@" > "$l" 2>&1 < /dev/null & ) >/dev/null 2>&1; return 0; }
type afx_merge_base >/dev/null 2>&1 || afx_merge_base() { git merge --no-edit -q "$1" >/dev/null 2>&1 || { git merge --abort >/dev/null 2>&1; return 1; }; }
[ -f "$_AFX_LAND_DIR/afx-removal-record.sh" ] && . "$_AFX_LAND_DIR/afx-removal-record.sh"
GH="${AFX_GH:-gh}"
BRANCH_ARG=""; GATE=""; DOCS_ONLY=0; TITLE=""; BODY_FILE=""; SLUG="${AFX_LAND_SLUG:-}"; BASE=""; DRY=0; KEEP=0; CLEANUP=0; DISCARD=0; FIXES_MAIN=0; NO_RATCHET=0; SHOTS=0; JANITOR=1; JANITOR_H=24; FULL_GATE=0; STATUS=0; DOCTOR=0; NO_PREFLIGHT=0; AUTO_CLEANUP=1; ALIGN_WS=0; ALIGN_PRESERVE=0
[ -n "${AFX_LAND_NO_AUTOCLEANUP:-}" ] && AUTO_CLEANUP=0; NOAC_FLAG=0
[ -n "${AFX_LAND_NO_PREFLIGHT:-}" ] && NO_PREFLIGHT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --gate) [ $# -ge 2 ] || set -- --gate -; case "${2:-}" in -*) echo "afx-land: --gate needs the gate command, got '${2:-}'. A flag (--help, -h) is never a gate command; run afx-land.sh --help for usage" >&2; exit 2;; esac; GATE="$2"; shift 2;;
    --gate-docs-only) DOCS_ONLY=1; shift;;
    --title) TITLE="$2"; shift 2;;
    --body-file) BODY_FILE="$2"; shift 2;;
    --slug) SLUG="$2"; shift 2;;
    --base) BASE="$2"; shift 2;;
    --dry-run) DRY=1; shift;;
    --keep-branch) KEEP=1; shift;;
    --cleanup) CLEANUP=1; shift;;
    --discard-churn) DISCARD=1; shift;;
    --fixes-main) FIXES_MAIN=1; shift;;
    --no-ratchet) NO_RATCHET=1; shift;;
    --shots) SHOTS=1; shift;;
    --no-janitor) JANITOR=0; shift;;
    --full-gate) FULL_GATE=1; shift;;
    --no-auto-cleanup) AUTO_CLEANUP=0; NOAC_FLAG=1; shift;;
    --status) STATUS=1; shift;;
    --branch) BRANCH_ARG="${2:-}"; [ -n "$BRANCH_ARG" ] || { echo "afx-land: --branch needs a branch name" >&2; exit 2; }; shift 2;;
    --doctor) DOCTOR=1; shift;;
    --explain-profile) bash "$_AFX_LAND_DIR/afx-land-profile.sh" --explain; exit 0;;
    --no-preflight) NO_PREFLIGHT=1; shift;;
    --align-workspace) ALIGN_WS=1; shift;;
    --align-workspace=preserve) ALIGN_WS=1; ALIGN_PRESERVE=1; shift;;
    --janitor-hours) JANITOR_H="$2"; shift 2;;
    -h|--help) sed -n '2,/^# Portable/p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "afx-land: unknown argument $1" >&2; exit 2;;
  esac
done
# WARN when this script is read from a hub clone that is on a non-main branch while landing ANOTHER repo: the file can change under a running landing; use the installed guard.
{ _st="$(git -C "$_AFX_HD" rev-parse --show-toplevel 2>/dev/null)"; _ct="$(git rev-parse --show-toplevel 2>/dev/null)"; _sb="$(git -C "$_AFX_HD" branch --show-current 2>/dev/null)"
  if [ -n "$_st" ] && [ -n "$_ct" ] && [ "$_st" != "$_ct" ] && [ -n "$_sb" ] && [ "$_sb" != main ] && [ "$_sb" != master ]; then
    echo "WARN: $(basename "$0") is running from the hub clone on branch $_sb while landing another repo; that file can change mid-run. Use the installed guard: bash ~/.afx/afx-guard/$(basename "$0") (or guard/current once migrated)." >&2
  fi; unset _st _ct _sb; }
# PR body without --body-file (2026-11-23: the standard sprint command has no flag for it, so Android build evidence could not reach rule N7):
# AFX_LAND_BODY_FILE, else <checkout>/.claude/scratch/land-body.md when it exists. Build evidence goes under an "## Evidence" or "## Verification" heading.
if [ -z "$BODY_FILE" ]; then
  if [ -n "${AFX_LAND_BODY_FILE:-}" ]; then BODY_FILE="$AFX_LAND_BODY_FILE"
  else _lb="$(git rev-parse --show-toplevel 2>/dev/null)/.claude/scratch/land-body.md"; [ -f "$_lb" ] && { BODY_FILE="$_lb"; echo "afx-land: PR body from $_lb" >&2; }; fi
fi
# In-place landing (single-clone model; owner 2026-11-26, typed: "Every machine ... need every repo copied to the _clones directory and that's where all
# work is supposed to occur. No temp folders, no worktrees or alternate checkouts"). This script NO LONGER creates a lander checkout under <clones>/_wt/<repo>:
# it lands from the checkout it was started in (the repo's one clone). When started from the clone on its wip/ branch it re-runs itself in place
# (AFX_LAND_IN_WT=1) and, when it exits, puts the clone back on the default branch fast-forwarded if the branch merged, or leaves it on the branch if not
# (only when the tree is clean). Run from an existing linked worktree it does nothing here (that checkout is the place; afx-land.sh --cleanup removes old ones).
# AFX_LAND_NO_LANDER_WT=1 opts out of the post-landing switch. A leftover <clones>/_wt/<repo> folder from the old lander is removed when it holds no work.
_afx_lander_rm() {  # _afx_lander_rm <wt> <tip>: remove an OLD lander checkout: plain remove; then --force only when the tree is clean (ignored build output left); then the Windows remover
  local wt="$1" tip="${2:-}" mw
  [ -d "$wt" ] || return 0
  git -C "$AFX_LANDER_CLONE" worktree remove "$wt" >/dev/null 2>&1
  if [ -d "$wt" ] && [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then git -C "$AFX_LANDER_CLONE" worktree remove --force "$wt" >/dev/null 2>&1; fi
  if [ -d "$wt" ] && [ "$(afx_platform_os)" = windows ] && command -v powershell >/dev/null 2>&1; then
    mw="$_AFX_LAND_DIR/windows/afx-worktree-remove.ps1"
    if [ -f "$mw" ]; then
      _pw() { command -v cygpath >/dev/null 2>&1 && cygpath -m "$1" || printf '%s' "$1"; }
      powershell -NoProfile -ExecutionPolicy Bypass -File "$(_pw "$mw")" -RepoPath "$(_pw "$AFX_LANDER_CLONE")" -WorktreePath "$(_pw "$wt")" -TipCommit "$tip" >/dev/null 2>&1
    fi
  fi
  [ ! -d "$wt" ]
}
_afx_lander_cleanup() {  # runs once when the in-place landing ends: no checkout to remove, only the clone's final branch
  [ -n "${AFX_LANDER_CLONE:-}" ] || return 0
  local clone="$AFX_LANDER_CLONE" br="$AFX_LANDER_BRANCH" def="$AFX_LANDER_DEF"
  AFX_LANDER_CLONE=""   # idempotent: runs once
  if [ -n "$(git -C "$clone" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    # Shared clone (owner 2026-11-29): other sessions' uncommitted work stays where it is. A landed branch is fast-forwarded onto the new
    # origin/<def> and kept checked out, so the remaining sharers carry on; git refuses the ff by itself if it would touch their files.
    if [ "${AFX_LAND_SHARED_DIRTY:-0}" = 1 ] && [ "$(git -C "$clone" symbolic-ref -q --short HEAD)" = "$br" ]; then
      git -C "$clone" fetch -q origin >/dev/null 2>&1
      if git -C "$clone" merge-base --is-ancestor "refs/heads/$br" "origin/$def" 2>/dev/null && git -C "$clone" merge --ff-only -q "origin/$def" >/dev/null 2>&1; then
        echo "afx-land: shared clone: kept on $br, fast-forwarded to origin/$def ($(git -C "$clone" rev-parse --short HEAD)); the other sessions' uncommitted files are untouched"
      else
        echo "afx-land: shared clone: kept on $br as is (other sessions' uncommitted files are untouched)"
      fi
    fi
    return 0   # never touch a clone someone changed meanwhile
  fi
  git -C "$clone" fetch -q origin >/dev/null 2>&1
  if git -C "$clone" rev-parse --verify -q "refs/heads/$br" >/dev/null && ! git -C "$clone" merge-base --is-ancestor "refs/heads/$br" "origin/$def" 2>/dev/null; then
    [ "$(git -C "$clone" symbolic-ref -q --short HEAD)" = "$br" ] || git -C "$clone" switch -q "$br" >/dev/null 2>&1
    echo "afx-land: clone $clone is on $br (not landed): keep working in place"
  else
    if git -C "$clone" show-ref --verify -q "refs/heads/$def"; then git -C "$clone" switch -q "$def" >/dev/null 2>&1; else git -C "$clone" switch -q -c "$def" --track "origin/$def" >/dev/null 2>&1; fi
    git -C "$clone" merge --ff-only -q "origin/$def" >/dev/null 2>&1
    echo "afx-land: clone $clone is back on $def ($(git -C "$clone" rev-parse --short HEAD))"
  fi
  return 0
}
afx_land_lander_wrap() {
  [ "${AFX_LAND_IN_WT:-0}" = 1 ] && return 0
  [ "${AFX_LAND_NO_LANDER_WT:-0}" = 1 ] && return 0
  { [ "$STATUS" = 1 ] || [ "$DOCTOR" = 1 ] || [ "$CLEANUP" = 1 ]; } && return 0
  local gd cm top br def repo wtroot wt rc
  gd=$(cd "$(git rev-parse --git-dir 2>/dev/null)" 2>/dev/null && pwd) || return 0
  cm=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd) || return 0
  [ "$gd" = "$cm" ] || return 0
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  br=$(git symbolic-ref -q --short HEAD) || return 0
  def="${BASE:-main}"; case "$br" in "$def"|master|staging) return 0;; esac
  # --branch <other> lands that branch from its pushed ref: the clone is on someone else's branch, which must not be adopted, landed or switched
  # away from afterwards (HUB-1201-CLONE-SWITCH: the sprint flusher ran from a clone on a live wip/ branch and left it on main).
  [ -n "${BRANCH_ARG:-}" ] && [ "$BRANCH_ARG" != "$br" ] && return 0
  [ "${AFX_LAND_SHARED_DIRTY:-0}" = 1 ] || [ -z "$(git status --porcelain --untracked-files=no 2>/dev/null)" ] || return 0   # dirty: the normal preflight refuses with its own message (shared clone: lands in place, others' files untouched)
  repo=$(basename "$top"); wtroot=$(afx_wt_root 2>/dev/null); [ -n "$wtroot" ] || wtroot="$(dirname "$top")/_wt"
  wt="$wtroot/$repo"
  if [ -e "$wt" ]; then   # leftover of the OLD lander (single-clone model never creates it): remove it only when it holds no uncommitted work
    AFX_LANDER_CLONE="$top" _afx_lander_rm "$wt" "" || echo "afx-land: WARNING an old lander checkout $wt is left (uncommitted work in it? look, then remove it with git worktree remove); landing continues in the clone" >&2
    AFX_LANDER_CLONE=""
  fi
  rm -f "$wtroot/$repo.lander.pid" 2>/dev/null
  AFX_LANDER_CLONE="$top"; AFX_LANDER_BRANCH="$br"; AFX_LANDER_DEF="$def"
  trap '_afx_lander_cleanup' EXIT
  trap '_afx_lander_cleanup; exit 130' INT TERM
  echo "afx-land: landing in place in the clone $top (no lander checkout is created)"
  ( AFX_LAND_IN_WT=1 AFX_LAND_FROM_CLONE="$top" bash "$SELF" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"} ); rc=$?
  _afx_lander_cleanup
  exit "$rc"
}
afx_land_lander_wrap

# afx_land_merge_base <ref>: merge <ref>, and when the merge changed pnpm-lock.yaml reinstall with the frozen lockfile, so the gate does not run
# on a stale install (KB-009). Advisory on the reinstall: a failed install is reported and the gate shows the real error.
# R85 sprint v2: a merge of origin/<base> that conflicts ONLY in the root <KEY>_MASTER_SPRINT.csv/.md is not an author problem: re-merge, take main's sheet and re-apply this branch's own
# rows (afx-sprint-row.mjs resolve-merge), commit the merge. Anything else conflicting stays exit 3. afx_merge_base already aborted, so the merge is redone here.
afx_land_sprint_merge_retry() {
  [ -f "$_AFX_LAND_DIR/afx-sprint-row.mjs" ] && command -v node >/dev/null 2>&1 || return 1
  git merge --no-edit -q "$1" >/dev/null 2>&1 && return 0
  if node "$_AFX_LAND_DIR/afx-sprint-row.mjs" resolve-merge --root "$(git rev-parse --show-toplevel)" >/dev/null 2>&1 && git commit -q --no-edit >/dev/null 2>&1; then
    say "sprint: merged $1 with a sprint sheet conflict; main's sheet taken and this branch's own rows re-applied"; return 0
  fi
  git merge --abort >/dev/null 2>&1; return 1
}
afx_land_merge_base() {
  local lk0 lk1
  lk0="$(git rev-parse -q --verify HEAD:pnpm-lock.yaml 2>/dev/null)"
  afx_merge_base "$1" || afx_land_sprint_merge_retry "$1" || return 1
  lk1="$(git rev-parse -q --verify HEAD:pnpm-lock.yaml 2>/dev/null)"
  if [ -n "$lk1" ] && [ "$lk0" != "$lk1" ] && [ -d "$ROOT/node_modules" ] && command -v pnpm >/dev/null 2>&1; then
    say "pnpm-lock.yaml changed in the merge of $1: reinstalling with the frozen lockfile"
    CI=true pnpm --dir "$ROOT" install --frozen-lockfile --silent >/dev/null 2>&1 || say "WARN: the reinstall after merging $1 failed; the gate will show the real error"
  fi
  return 0
}
# afx_die_hints: advisory known-issues hint (afx-kb.sh, R67) for the STOP message plus the tail of the gate log. Never changes the exit code.
afx_die_hints() {
  [ -f "$_AFX_LAND_DIR/afx-kb.sh" ] || return 0
  { printf '%s\n' "$1"; [ -n "${GATE_LOG:-}" ] && [ -r "$GATE_LOG" ] && tail -n 200 "$GATE_LOG"; } | bash "$_AFX_LAND_DIR/afx-kb.sh" hint 2>/dev/null | sed 's/^/afx-land: /' >&2
  return 0
}
die() { code="$1"; shift; [ -n "${HB_PID:-}" ] && kill "$HB_PID" >/dev/null 2>&1; echo "afx-land: STOP ($code): $*" >&2
  afx_die_hints "$*"
  type afx_final >/dev/null 2>&1 && afx_final stopped "$code" "$*"
  case "$code" in 3|4|5|6|11) echo "afx-land: KEEP this worktree and branch: the commits may exist only here. Fix and re-run; remove them only with 'afx-land.sh --cleanup', which checks they are on GitHub first." >&2;; esac
  exit "$code"; }
LAND_REC=""; LAND_LOG=""; LAND_START=""; LAND_REPO=""; LAND_STAGE=""
say() { echo "afx-land: $*"; if [ -n "$LAND_LOG" ]; then echo "afx-land: $*" >> "$LAND_LOG" 2>/dev/null; fi; return 0; }

# In-flight record (2026-10-28): every landing keeps ~/.afx/land-status/<pid>.rec (repo, branch, stage, times, the log being written) and
# <pid>.log (its progress lines) while it runs, so `afx-land.sh --status` can show all landings without anyone reading logs. Best effort:
# a failure to write never affects the landing. Removed on exit; a record whose process died is shown as "gone".
AFX_LAND_STATUS_DIR="${AFX_LAND_STATUS_DIR:-$(afx_home land-status)}"
afx_stage() {  # afx_stage <queued|gate running|ratchet|merging|...> [live log file to tail]
  [ -n "$LAND_REC" ] || return 0
  LAND_STAGE="$1"
  printf 'repo=%s\nbranch=%s\nstage=%s\nstart=%s\nstage_since=%s\npid=%s\nglog=%s\nlog=%s\nclone=%s\n' "$LAND_REPO" "$BRANCH" "$1" "$LAND_START" "$(date +%s)" "$$" "${2:-}" "$LAND_LOG" "${LAND_CLONE:-}" > "$LAND_REC.tmp" 2>/dev/null && mv -f "$LAND_REC.tmp" "$LAND_REC" 2>/dev/null
  return 0
}
afx_status_open() {
  mkdir -p "$AFX_LAND_STATUS_DIR" 2>/dev/null || return 0
  # Duplicate-work guard (2026-11-08: two sessions both tried to land the same eight Hub PRs): a LIVE landing of the same repo and branch refuses this one
  # and names the other process, its start time and command so its session can be found (afx-board.sh status / ps).
  local _r _p _rb _rr _rp _rc
  LAND_CLONE="$(git rev-parse --show-toplevel 2>/dev/null)"
  for _r in "$AFX_LAND_STATUS_DIR"/*.rec; do
    [ -f "$_r" ] || continue
    _rp=$(sed -n 's/^pid=//p' "$_r" | head -1); [ -n "$_rp" ] && [ "$_rp" != "$$" ] || continue
    kill -0 "$_rp" 2>/dev/null || continue
    _rr=$(sed -n 's/^repo=//p' "$_r" | head -1); _rb=$(sed -n 's/^branch=//p' "$_r" | head -1)
    if [ "$_rr" = "${SLUG##*/}" ] && [ "$_rb" = "$BRANCH" ] && [ -z "${AFX_LAND_ALLOW_DUPLICATE:-}" ]; then
      die 2 "this branch is already being landed: pid $_rp (started $(sed -n 's/^start=//p' "$_r" | head -1 | awk '{print strftime("%H:%M:%S", $1)}' 2>/dev/null), stage $(sed -n 's/^stage=//p' "$_r" | head -1)): $(ps -o command= -p "$_rp" 2>/dev/null | cut -c1-120). Wait for it (afx-land-wait.sh) or ask that session; AFX_LAND_ALLOW_DUPLICATE=1 overrides."
    fi
    # Same-clone guard (owner 2026-11-29: three sessions landed in place in the one hub clone at once): a LIVE in-place landing (its record names this clone) refuses
    # this one. --branch landings never check out the clone and carry no clone= line, so they are not counted here.
    _rc=$(sed -n 's/^clone=//p' "$_r" | head -1)
    if [ -n "$_rc" ] && [ "$_rc" = "$LAND_CLONE" ] && [ -z "${AFX_LAND_ALLOW_SAME_CLONE:-}" ]; then
      die 6 "another landing (pid $_rp, branch $_rb) is running in this clone; land with afx-finish.sh --branch wip/<topic> instead"
    fi
  done
  LAND_REC="$AFX_LAND_STATUS_DIR/$$.rec"; LAND_LOG="$AFX_LAND_STATUS_DIR/$$.log"; LAND_REPO="${SLUG##*/}"
  # MAC-1124-011: every run already has its own log; print it so agents read that instead of redirecting to a shared file.
  echo "afx-land: this run's own log: $LAND_LOG (kept after the run as $AFX_LAND_STATUS_DIR/<repo>-<branch>.log); no need to redirect output to a shared file"
  LAND_START=$(sed -n 's/^start=//p' "$LAND_REC" 2>/dev/null | head -1)   # a re-exec'd pass (same pid) keeps its start time
  case "$LAND_START" in ''|*[!0-9]*) LAND_START=$(date +%s);; esac
  afx_stage queued
}
# Final status (R64, 2026-11-08: landings stopped and nobody read the log for 30+ minutes). Every STOP path (die), a kill signal and the LANDED line
# write ONE JSON line to ~/.afx/land-status/<repo>-<branch>.json: {repo,branch,state running|landed|stopped,exit,reason,log,pid,time}. The in-flight
# log is copied next to it (<repo>-<branch>.log) because the pid log is removed on exit. On a final state the board gets a message
# (afx-board.sh post ${AFX_LAND_NOTIFY_TO:-coord}) when this session has a board identity. afx-land-wait.sh blocks on the file. Dry runs write nothing.
afx_final() {  # afx_final <running|landed|stopped> <exit> <reason>
  [ -n "$LAND_REPO" ] && [ -n "${BRANCH:-}" ] && [ "$DRY" = 0 ] || return 0
  local key f log esc
  key=$(printf '%s-%s' "$LAND_REPO" "$BRANCH" | tr -c 'A-Za-z0-9._-' '_'); f="$AFX_LAND_STATUS_DIR/$key.json"; log=""
  mkdir -p "$AFX_LAND_STATUS_DIR" 2>/dev/null || return 0
  if [ "$1" != running ] && [ -n "$LAND_LOG" ] && [ -f "$LAND_LOG" ]; then cp "$LAND_LOG" "$AFX_LAND_STATUS_DIR/$key.log" 2>/dev/null && log="$AFX_LAND_STATUS_DIR/$key.log"; fi
  esc=$(printf '%s' "$3" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | cut -c1-500)
  printf '{"repo":"%s","branch":"%s","state":"%s","exit":%s,"reason":"%s","log":"%s","pid":%s,"time":"%s"}\n' "$LAND_REPO" "$BRANCH" "$1" "$2" "$esc" "$log" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null
  if [ "$1" != running ] && [ -z "${AFX_LAND_NO_BOARD:-}" ]; then
    local BB="${AFX_BOARD_BIN:-$_AFX_LAND_DIR/afx-board.sh}"
    if [ -x "$BB" ] || [ -f "$BB" ]; then
      if bash "$BB" whoami >/dev/null 2>&1; then
        bash "$BB" post "${AFX_LAND_NOTIFY_TO:-coord}" "land $1: $LAND_REPO $BRANCH (exit $2)" "$esc. Status: $f${log:+ log: $log}. Wait with: afx-land-wait.sh $f" >/dev/null 2>&1 || true
      fi
    fi
  fi
  return 0
}
afx_status_close() { [ -n "$LAND_REC" ] && rm -f "$LAND_REC" "$LAND_REC.tmp" "$LAND_LOG" 2>/dev/null; return 0; }

afx_land_status() {  # read-only overview of every landing in flight
  local dir="$AFX_LAND_STATUS_DIR" gdir f pid repo br stage start since glog log now el last n=0 alive ld ceil held tot ml
  gdir="${AFX_GATE_DIR:-${AFX_CLONES_ROOT:-$(afx_platform_clones_root)}/.caches/lead-agent}"
  now=$(date +%s)
  if [ -f "$_AFX_LAND_DIR/afx-capacity.sh" ]; then
    ( . "$_AFX_LAND_DIR/afx-capacity.sh" 2>/dev/null; echo "$(afx_platform_load1) $(afx_capacity_load_ceiling) $(afx_capacity_slots)" ) > "${TMPDIR:-/tmp}/afx-land-status.$$" 2>/dev/null
    read -r ld ceil tot < "${TMPDIR:-/tmp}/afx-land-status.$$"; rm -f "${TMPDIR:-/tmp}/afx-land-status.$$"
  fi
  held=0
  for f in "$gdir"/heavy-gate*.lock; do
    [ -f "$f" ] || continue; pid=$(awk '{print $2; exit}' "$f" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) continue;; esac; kill -0 "$pid" 2>/dev/null && held=$((held+1))
  done
  echo "afx-land --status: machine load ${ld:-?} (ceiling ${ceil:-?}), gate slots held ${held}/${tot:-?}"
  for f in "$dir"/*.rec; do
    [ -f "$f" ] || continue
    pid=$(sed -n 's/^pid=//p' "$f" | head -1); repo=$(sed -n 's/^repo=//p' "$f" | head -1); br=$(sed -n 's/^branch=//p' "$f" | head -1)
    stage=$(sed -n 's/^stage=//p' "$f" | head -1); start=$(sed -n 's/^start=//p' "$f" | head -1); since=$(sed -n 's/^stage_since=//p' "$f" | head -1)
    glog=$(sed -n 's/^glog=//p' "$f" | head -1); log=$(sed -n 's/^log=//p' "$f" | head -1)
    alive=yes; case "$pid" in ''|*[!0-9]*) alive=no;; *) kill -0 "$pid" 2>/dev/null || alive=no;; esac
    # a gate that is still waiting for a slot or for the load to drop is "queued", not "gate running"
    if [ "$alive" = yes ] && [ "$stage" = "gate running" ] && grep -ls "\"state\":\"waiting\".*\"label\":\"land-$br\"" "$gdir"/gate-activity/*.json >/dev/null 2>&1; then stage="queued (gate slot / load)"; fi
    [ "$alive" = no ] && stage="gone (process died during: $stage)"
    last=""
    if [ -n "$glog" ] && [ -r "$glog" ] && [ "$stage" != queued ]; then last=$(tr -d '\r' < "$glog" 2>/dev/null | awk 'NF{l=$0} END{print l}'); fi
    # A8 (2026-11-29): a gate step file (<repo>-<branch>.steps, written by afx-remote-gate.sh) shows "step N/M" and how long that step has run
    case "$glog" in *.steps) [ -r "$glog" ] && last=$(awk -v now="$now" 'NF>=4{t=$1; split($3,a,"/"); k=$4; $1=$2=""; line=$0; if (k=="START") {cur="step " a[1] "/" a[2] " running " int((now-t)/60) "m" ((now-t)%60) "s:" substr(line, index(line,"START")+5)} else if (k=="EXIT"||k=="CACHED") {cur="step " a[1] "/" a[2] " " tolower(k) ", next starting"}} END{print cur}' "$glog" 2>/dev/null);; esac
    [ -n "$last" ] || { [ -r "$log" ] && last=$(awk 'NF{l=$0} END{print l}' "$log" 2>/dev/null); }
    case "$start" in ''|*[!0-9]*) el="?";; *) el=$(( now - start )); el="$((el/60))m$(printf '%02d' $((el%60)))s";; esac
    echo "  ${repo:-?} | ${br:-?} | ${stage:-?} | ${el} | last: $(printf '%s' "$last" | cut -c1-110)"
    n=$((n+1))
  done
  [ "$n" -gt 0 ] || echo "  no landing in flight"
  return 0
}
[ "$STATUS" = 1 ] && { afx_land_status; exit 0; }

# Landing-lock mode (owner 2026-10-21: the lock is not a fixed rule; it follows the machine). "off" when the machine has
# 16 GB RAM or more, "exclusive" otherwise or when the machine is unknown. RAM comes from the fleet registry
# (registry/fleet.json, ramGb, via the registry=<key> line in machine.conf); with no registry entry, from hw.memsize.
# AFX_LAND_LOCK=off|exclusive overrides it, and AFX_LAND_NO_LOCK=1 means off. The stale-base re-check and the
# post-merge verification run in both modes.
afx_land_lock_mode() {
  [ -n "${AFX_LAND_NO_LOCK:-}" ] && { echo off; return; }   # an explicit skip beats the mode override (afx-land-lock.test.sh)
  [ -n "${AFX_LAND_LOCK:-}" ] && { echo "$AFX_LAND_LOCK"; return; }
  local key ram=""
  key=$(sed -n 's/^registry=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
  if [ -n "$key" ] && [ -f "$_AFX_LAND_DIR/registry/fleet.json" ]; then
    ram=$(python3 -c 'import json,sys
print(next((str(d.get("ramGb","")) for d in json.load(open(sys.argv[2], encoding="utf-8-sig"))["devices"] if d.get("key")==sys.argv[1]), ""))' "$key" "$_AFX_LAND_DIR/registry/fleet.json" 2>/dev/null)
  fi
  [ -z "$ram" ] && ram=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 ))
  case "$ram" in ''|*[!0-9]*) echo exclusive; return;; esac
  if [ "$ram" -ge 16 ]; then echo off; else echo exclusive; fi
}

# SC6: land a branch from its pushed ref, nothing checked out (afx-land-branch.sh)
if [ -n "$BRANCH_ARG" ]; then
  # A9 (2026-11-29): a --branch landing runs DETACHED by default (nohup, own session where setsid exists) and returns at once with its status path: an agent's monitor or tool call
  # that expires used to kill a land that was already past the gate. AFX_LAND_FOREGROUND=1 (or a dry run) keeps it in the foreground; afx-land-wait.sh <status json> blocks on the result.
  if [ "${AFX_LAND_FOREGROUND:-0}" != 1 ] && [ "${AFX_LAND_DETACHED:-0}" != 1 ] && [ "${AFX_SPRINT_STAMPING:-0}" != 1 ] && [ "$DRY" != 1 ] && [ -z "${AFX_AUTOLAND:-}" ]; then
    _dk=$(printf '%s-%s' "$(basename "$(git rev-parse --show-toplevel 2>/dev/null || echo "${SLUG##*/}")")" "$BRANCH_ARG" | tr -c 'A-Za-z0-9._-' '_'); mkdir -p "$AFX_LAND_STATUS_DIR" 2>/dev/null
    _dlog="$AFX_LAND_STATUS_DIR/$_dk.land.log"; : > "$_dlog" 2>/dev/null
    _dsh=(bash -c 'AFX_LAND_DETACHED=1 bash "$0" "$@"; echo "$?" > "$AFX_LAND_RC_FILE"' "$_AFX_LAND_DIR/afx-land-branch.sh" "${ORIG_ARGS[@]}")
    ( cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" && AFX_LAND_RC_FILE="$AFX_LAND_STATUS_DIR/$_dk.rc" AFX_LAND_DETACHED=1 nohup $(command -v setsid 2>/dev/null) "${_dsh[@]}" > "$_dlog" 2>&1 < /dev/null & ) >/dev/null 2>&1 # portable-ok: setsid only when command -v finds it
    echo "afx-land: --branch $BRANCH_ARG is landing in the background (detached; closing this session does not stop it)"
    echo "afx-land: log:    $_dlog"
    echo "afx-land: result: $AFX_LAND_STATUS_DIR/$_dk.json (state running|landed|stopped; exit code also in $AFX_LAND_STATUS_DIR/$_dk.rc)"
    echo "afx-land: watch:  bash $_AFX_LAND_DIR/afx-land.sh --status   |   wait: bash $_AFX_LAND_DIR/afx-land-wait.sh $AFX_LAND_STATUS_DIR/$_dk.json"
    exit 0
  fi
  exec bash "$_AFX_LAND_DIR/afx-land-branch.sh" "${ORIG_ARGS[@]}"
fi
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die 2 "not inside a git repository"
cd "$ROOT" || die 2 "cannot enter $ROOT"
afx_git_fix_credential_helper   # a relative .git/credentials helper breaks in worktrees (lesson 28)
BRANCH=$(git branch --show-current 2>/dev/null); [ -z "$BRANCH" ] && [ "$CLEANUP" != 1 ] && die 2 "detached HEAD: switch to a work branch first"
# wrong-branch guard (2026-11-29): refuse (exit 5) to land a branch that another live session claimed, or when this session's own claim is on another branch
# (the clone was switched under it). afx-claim.sh landcheck; AFX_LAND_ANY_BRANCH=1 skips it.
if [ -n "$BRANCH" ] && [ "$CLEANUP" != 1 ] && [ "$STATUS" != 1 ] && [ -f "$_AFX_LAND_SELF_DIR/afx-claim.sh" ]; then
  _CGC0="$(git rev-parse --git-common-dir 2>/dev/null)"; _CREPO0="$(basename "$(cd "$_CGC0/.." 2>/dev/null && pwd)")"
  if [ -n "$_CREPO0" ]; then _CC_OUT=$(bash "$_AFX_LAND_SELF_DIR/afx-claim.sh" landcheck "$_CREPO0" "$BRANCH" 2>&1 >/dev/null); _CC_RC=$?; [ "$_CC_RC" = 5 ] && die 5 "${_CC_OUT#afx-claim: STOP (5): }"; fi
fi
# R76 peer review (d): removing the worktree after a merge is MANDATORY. Skipping it needs a reason (AFX_LAND_KEEP_WORKTREE_REASON="why", logged); without one the skip is ignored.
if [ "$NOAC_FLAG" = 1 ] && [ "$CLEANUP" != 1 ] && [ "$STATUS" != 1 ]; then
  if [ -n "${AFX_LAND_KEEP_WORKTREE_REASON:-}" ]; then
    mkdir -p "$(afx_home logs)" 2>/dev/null; printf '%s\t%s\t%s\n' "$(date +%FT%T)" "$(basename "$PWD")" "$AFX_LAND_KEEP_WORKTREE_REASON" >> "${AFX_LAND_KEEP_LOG:-$(afx_home logs)/land-keep-worktree.log}" 2>/dev/null
  else AUTO_CLEANUP=1; echo "afx-land: worktree removal after a merge is mandatory (R76); --no-auto-cleanup ignored. A real need: AFX_LAND_KEEP_WORKTREE_REASON=\"why\" (logged)" >&2; fi
fi
[ "$DISCARD" = 1 ] && [ "$CLEANUP" != 1 ] && { echo "afx-land: --discard-churn only works with --cleanup" >&2; exit 2; }
if [ -z "$BASE" ]; then
  BASE=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  # origin/HEAD can point at a branch that no longer exists (seen: origin/Claude-Code); fall back to main, then master
  if [ -z "$BASE" ] || ! git rev-parse --verify -q "refs/remotes/origin/$BASE" >/dev/null; then
    for cand in main master; do git rev-parse --verify -q "refs/remotes/origin/$cand" >/dev/null && { BASE="$cand"; break; }; done
  fi
  [ -z "$BASE" ] && BASE=main
fi
# Workspace node_modules completeness (2026-11-08 root cause of three ratchet failures: the install left lib/mobile-core-screens/node_modules missing, the ratchet
# then counted "Cannot find module react-native" as 36 REGRESSIONS). afx_nm_missing lists every tracked package.json directory that declares dependencies but
# has no node_modules; afx_verify_node_modules repairs (APFS-clone from the main checkout when its lockfile is identical, else a forced frozen install) and
# stops with exit 5 "environment incomplete" naming the packages, so a missing install is never reported as a code regression.
afx_nm_missing() {
  local py=""; for c in python3 python py; do command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1 && { py="$c"; break; }; done
  [ -n "$py" ] || return 0
  git ls-files -- '*package.json' 'package.json' 2>/dev/null | grep -v 'node_modules/' | head -400 | "$py" -c '
import json, os, sys, re
globs, neg = [], []
if os.path.isfile("pnpm-workspace.yaml"):
    on = False
    for ln in open("pnpm-workspace.yaml", encoding="utf-8-sig"):
        if re.match(r"^packages\s*:", ln): on = True; continue
        if on and re.match(r"^\S", ln): on = False
        m = re.match(r"^\s*-\s*[\x27\"]?([^\x27\"#]+?)[\x27\"]?\s*(#.*)?$", ln) if on else None
        if m:
            g = m.group(1).strip()
            (neg if g.startswith("!") else globs).append(g.lstrip("!").rstrip("/"))
def rx(g):  # pnpm glob: * is one path level, ** is any depth
    return re.compile("^" + re.escape(g).replace("\\*\\*", "\0").replace("\\*", "[^/]*").replace("\0", ".*") + "$")
def member(d):
    if d == ".": return True
    if not globs: return False
    return any(rx(g).match(d) for g in globs) and not any(rx(g).match(d) for g in neg)
for line in sys.stdin:
    f = line.strip()
    d = os.path.dirname(f) or "."
    if not member(d): continue
    try: j = json.load(open(f, encoding="utf-8-sig"))
    except Exception: continue
    n = sum(len(j.get(k) or {}) for k in ("dependencies", "devDependencies", "optionalDependencies"))
    if n > 0 and not os.path.isdir(os.path.join(d, "node_modules")): print(d)
'
}
afx_verify_node_modules() {  # afx_verify_node_modules <what for>
  local miss main_co n
  [ -f "$ROOT/pnpm-lock.yaml" ] || [ -f "$ROOT/package-lock.json" ] || return 0
  miss=$(afx_nm_missing); [ -z "$miss" ] && return 0
  say "node_modules incomplete in $(printf '%s\n' "$miss" | wc -l | tr -d ' ') workspace package(s) (first: $(printf '%s' "$miss" | head -3 | tr '\n' ' ')): repairing before $1"
  main_co=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd)
  if [ -n "$main_co" ] && [ "$main_co" != "$ROOT" ] && [ -f "$main_co/pnpm-lock.yaml" ] && cmp -s "$main_co/pnpm-lock.yaml" "$ROOT/pnpm-lock.yaml"; then
    printf '%s\n' "$miss" | while IFS= read -r n; do [ -d "$main_co/$n/node_modules" ] && [ ! -e "$ROOT/$n/node_modules" ] && cp -cR "$main_co/$n/node_modules" "$ROOT/$n/node_modules" 2>/dev/null; done
    say "cloned node_modules from the main checkout (identical lockfile)"
  fi
  miss=$(afx_nm_missing)
  if [ -n "$miss" ] && [ -f "$ROOT/pnpm-lock.yaml" ]; then
    say "still incomplete: forced frozen install (pnpm install --frozen-lockfile --force)"
    (cd "$ROOT" && env CI=true nice -n 10 pnpm install --frozen-lockfile --force --silent) > "$GATE_LOG.install2" 2>&1 || tail -n 6 "$GATE_LOG.install2" | sed 's/^/    | /'
    rm -f "$GATE_LOG.install2"; miss=$(afx_nm_missing)
  fi
  [ -z "$miss" ] && return 0
  die 5 "environment incomplete before $1: no node_modules in: $(printf '%s' "$miss" | tr '\n' ' '). This is an install problem, not a code regression. Fix: in the worktree run 'CI=true pnpm install --frozen-lockfile --force', or clone them from a main checkout with the same lockfile ('cp -cR <main>/<pkg>/node_modules <pkg>/node_modules'), then re-run."
}
# --doctor (2026-11-08): check this worktree BEFORE any gate and print one fix command per problem; changes nothing, exit 0 clean / 1 problems.
if [ "$DOCTOR" = 1 ]; then
  _dp=0
  echo "afx-land --doctor: profile"; bash "$_AFX_LAND_DIR/afx-land-profile.sh" --explain | sed 's/^/  /'
  _m=$(afx_nm_missing)
  if [ -n "$_m" ]; then _dp=$((_dp+1)); echo "PROBLEM node_modules missing in: $(printf '%s' "$_m" | tr '\n' ' ')"; echo "  FIX: CI=true pnpm install --frozen-lockfile --force   (or clone from a main checkout with the same lockfile: cp -cR <main>/<pkg>/node_modules <pkg>/node_modules)"; else echo "ok   node_modules present in every workspace package that declares dependencies"; fi
  git fetch -q origin 2>/dev/null; _b=$(git rev-list --count "HEAD..origin/${BASE:-main}" 2>/dev/null || echo 0)
  if [ "${_b:-0}" -gt 0 ]; then _dp=$((_dp+1)); echo "PROBLEM base is $_b commit(s) behind origin/${BASE:-main}"; echo "  FIX: git merge origin/${BASE:-main}   (afx-land merges it itself; regenerate generated files afterwards)"; else echo "ok   base is current"; fi
  if [ -n "$(git status --porcelain -uno 2>/dev/null)" ]; then _dp=$((_dp+1)); echo "PROBLEM modified tracked files"; echo "  FIX: git add <explicit paths> && git commit"; else echo "ok   working tree clean"; fi
  for _g in scripts/mobile/generate-mobile-parity-snapshot.mjs; do [ -f "$_g" ] && { node "$_g" --check >/dev/null 2>&1 && echo "ok   $_g --check" || { _dp=$((_dp+1)); echo "PROBLEM generated file stale: $_g --check fails"; echo "  FIX: node $_g   (then commit the regenerated file on this branch)"; }; }; done
  [ "$_dp" = 0 ] && echo "afx-land --doctor: clean" || echo "afx-land --doctor: $_dp problem(s)"
  [ "$_dp" = 0 ]; exit $?
fi
case "$JANITOR_H" in ''|*[!0-9]*) echo "afx-land: --janitor-hours needs a whole number" >&2; exit 2;; esac
case "$BRANCH" in "$BASE"|main|master|staging) die 2 "refusing to land from '$BRANCH': work on a wip/<topic> branch";; esac

# --cleanup: remove this worktree and its local branch, only when nothing can be lost.
if [ "$CLEANUP" = 1 ]; then
  afx_platform_timeout 120 git fetch -q origin || die 7 "--cleanup refused: could not fetch origin, so the tip cannot be confirmed"
  TIP=$(git rev-parse HEAD)
  WHERE=""
  if git merge-base --is-ancestor "$TIP" "origin/$BASE" 2>/dev/null; then WHERE="in origin/$BASE"
  elif [ -n "$BRANCH" ] && [ "$(git ls-remote origin "refs/heads/$BRANCH" 2>/dev/null | cut -f1)" = "$TIP" ]; then WHERE="pushed as origin/$BRANCH (not merged yet)"
  fi
  # A detached HEAD has no branch to push, so it can be cleaned up only when its commit is already in the base branch.
  [ -z "$WHERE" ] && [ -z "$BRANCH" ] && die 7 "--cleanup refused: detached HEAD $TIP is not in origin/$BASE. It exists only here; put it on a branch and push or land it first."
  [ -z "$WHERE" ] && die 7 "--cleanup refused: $TIP on $BRANCH is neither in origin/$BASE nor pushed to origin/$BRANCH. It exists only here; push or land it first."
  # --discard-churn (owner decision 2026-10-13: "discard churn edits once the patch is saved"). The sanctioned way to clear a leftover
  # worktree whose commits are safe on GitHub but which still holds small generated edits (a build-number bump, a regenerated sitemap or
  # manifest, a lockfile tweak). Nothing is deleted: the tracked diff is saved as a patch and untracked files are MOVED, both into the
  # set-aside folder. It refuses anything that looks like real work, so judging "is this churn" is not left to the caller alone.
  if [ "$DISCARD" = 1 ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    SA=$(afx_platform_set_aside_dest "$ROOT"); MAXF="${AFX_CHURN_MAX_FILES:-25}"; MAXL="${AFX_CHURN_MAX_LINES:-600}"
    CH_FILES=$(git diff --name-only HEAD 2>/dev/null)
    RISKY=$(printf '%s\n' "$CH_FILES" | grep -E '(^|/)migrations?/|\.sql$|(^|/)\.env(\.|$)' | head -3 | tr '\n' ' ')
    [ -n "$RISKY" ] && die 7 "--discard-churn refused: the edits touch a migration, SQL or env file ($RISKY). That is never churn: commit and push it, or ask the owner."
    UNTR=$(git ls-files --others --exclude-standard --directory 2>/dev/null)
    UNTR_REAL=$(printf '%s\n' "$UNTR" | grep -vE '(^|/)(node_modules|build|dist|ios|android|static-build|shots|__pycache__|\.gate-logs|\.expo|\.husky|\.turbo|\.next|coverage)/$' | grep -vE '(^|/)\.(agents|cursor|github|claude)/skills/' | grep -c .)
    NF=$(printf '%s\n' "$CH_FILES" | grep -c .); NL=$(git diff --numstat HEAD 2>/dev/null | awk '{a+=$1+$2} END{print a+0}')
    if [ "$((NF+UNTR_REAL))" -gt "$MAXF" ] || [ "$NL" -gt "$MAXL" ]; then
      die 7 "--discard-churn refused: $NF edited file(s), $UNTR_REAL new file(s), $NL changed line(s) is more than churn (limits: $MAXF files, $MAXL lines). Commit and push it on a branch instead."
    fi
    mkdir -p "$SA" || die 7 "--discard-churn refused: cannot create $SA"
    if [ "$NF" -gt 0 ]; then
      git diff --binary HEAD > "$SA/tracked-edits.patch" 2>/dev/null; [ -s "$SA/tracked-edits.patch" ] || die 7 "--discard-churn refused: could not save the patch to $SA/tracked-edits.patch"
    fi
    printf '%s\n' "$UNTR" | while IFS= read -r u; do
      [ -n "$u" ] || continue; u="${u%/}"
      mkdir -p "$SA/untracked/$(dirname "$u")" && mv "$ROOT/$u" "$SA/untracked/$u" || exit 1
    done || die 7 "--discard-churn stopped: an untracked file could not be moved to $SA/untracked (nothing was discarded)"
    [ "$NF" -gt 0 ] && { git restore --staged --worktree -- :/ 2>/dev/null || die 7 "--discard-churn stopped: git restore failed (the patch is in $SA)"; }
    say "discard-churn: saved $NF edited file(s) as $SA/tracked-edits.patch and moved $(printf '%s\n' "$UNTR" | grep -c .) untracked item(s) to $SA/untracked"
  fi
  [ -n "$(git status --porcelain 2>/dev/null)" ] && die 7 "--cleanup refused: this worktree has uncommitted or untracked files (generated churn only? re-run with --cleanup --discard-churn, which saves a patch first)"
  COMMON=$(cd "$(git rev-parse --git-common-dir)" && pwd); GITDIR=$(cd "$(git rev-parse --git-dir)" && pwd)
  if [ "$COMMON" = "$GITDIR" ]; then
    if [ "$WHERE" = "in origin/$BASE" ] && [ -n "$BRANCH" ] && [ "$BRANCH" != "$BASE" ] && git show-ref --verify -q "refs/heads/$BASE"; then
      # the single clone (no worktree to remove): the tip is on GitHub in base, so put the clone back on base and drop the merged local branch
      git switch -q "$BASE" >/dev/null 2>&1 && git merge --ff-only -q "origin/$BASE" >/dev/null 2>&1
      case "$BRANCH" in rescue/*|preserve/*|archive/*|backup/*|salvage/*|recovered-*) ;; *) [ "$(git symbolic-ref -q --short HEAD)" = "$BASE" ] && git branch -D "$BRANCH" >/dev/null 2>&1;; esac
      say "cleanup: $TIP is $WHERE. The clone is back on $(git symbolic-ref -q --short HEAD) (local branch $BRANCH deleted when merged); nothing else to remove."
      exit 0
    fi
    say "cleanup: $TIP is $WHERE. This is the main checkout, not a worktree: nothing removed. Switch it to $BASE with afx-sync-clones.sh."
    exit 0
  fi
  MAIN_WT=$(dirname "$COMMON")
  cd "$MAIN_WT" || die 7 "--cleanup refused: cannot enter the main checkout $MAIN_WT"
  # gitignored env/key files do not show in `git status` and would be deleted with the folder: keep a copy first.
  SA_MSG=$(afx_platform_set_aside_secrets "$ROOT") || die 7 "--cleanup refused: an env/key file in this worktree could not be copied to the set-aside folder"
  [ -n "$SA_MSG" ] && say "cleanup: $SA_MSG"
  RS_BRANCH="-"; RS_HEAD="-"; command -v afx_removed_snapshot >/dev/null 2>&1 && afx_removed_snapshot "$ROOT"
  RM_ERR=$(git worktree remove "$ROOT" 2>&1) && RM_OK=1 || RM_OK=0
  # Gitignored leftovers (.gate-logs, build output) make the first attempt end "Directory not empty" and used to leave an ORPHAN FOLDER
  # that needed a Finder one-liner (2026-10-23, twice). The tree is clean (checked above) and env/key files were copied aside, so a
  # second, forced attempt can only delete ignored files.
  if [ "$RM_OK" = 0 ] && [ -d "$ROOT" ] && [ -z "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then
    git worktree remove --force "$ROOT" >/dev/null 2>&1 && RM_OK=1
  fi
  # git can fail half way ("failed to delete ...: Directory not empty", "Permission denied" on Windows when an editor or antivirus holds a file).
  # Judge by the disk, not by the exit code: if the folder is gone the cleanup is done.
  if [ ! -d "$ROOT" ]; then REMOVED=yes; else REMOVED=no; fi
  # Windows: git's own delete dies on pnpm's deeply nested hardlinked node_modules ("failed to delete ...: Result too large", the Windows
  # deletion API; lessons A-XPLAT-1) and used to leave the folder behind with exit 8 and a one-liner for a human. The same helper that the
  # one-liner names does the safe thing: it re-checks every file (by content, against origin/main and the merged tip), REFUSES on anything not
  # in git, and otherwise moves the folder to the Recycle Bin and prunes git's records. Run it here, once, only on Windows and only for a delete
  # failure. AFX_LAND_NO_WIN_FALLBACK=1 skips it. A refusal keeps the folder and falls through to the exit-8 report below.
  if [ "$REMOVED" = no ] && [ "${AFX_LAND_NO_WIN_FALLBACK:-0}" != 1 ] && [ "$(afx_platform_os)" = windows ] \
     && printf '%s' "$RM_ERR" | grep -qE 'Result too large|Directory not empty|Permission denied|failed to delete'; then
    _GW=""
    for _c in "$_AFX_LAND_DIR" "$MAIN_WT/scripts/afx-guard" "$(afx_home afx-guard)"; do
      case "$_c" in "$ROOT"/*) continue;; esac
      [ -f "$_c/windows/afx-worktree-remove.ps1" ] && { _GW="$_c"; break; }
    done
    if [ -n "$_GW" ] && command -v powershell >/dev/null 2>&1; then
      say "cleanup: git could not delete the folder; running windows/afx-worktree-remove.ps1 (verifies by content, then Recycle Bin)"
      _p() { command -v cygpath >/dev/null 2>&1 && cygpath -m "$1" || printf '%s' "$1"; }
      powershell -NoProfile -ExecutionPolicy Bypass -File "$(_p "$_GW")/windows/afx-worktree-remove.ps1" -RepoPath "$(_p "$MAIN_WT")" -WorktreePath "$(_p "$ROOT")" -TipCommit "$TIP" 2>&1 | sed 's/^/    | /'
      [ ! -d "$ROOT" ] && REMOVED=yes
    fi
  fi
  # R76 peer review (a): a platform-independent second fallback (robocopy mirror of an empty folder, then git) once the tip is PROVEN in origin/<base>
  # 2026-11-20: OFF by default (AFX_LAND_ROBOCOPY_FALLBACK=1 turns it on). A robocopy /MIR without /XJ followed pnpm's node_modules junctions and purged tracked lib/* files in four
  # canonical clones; the remover now unlinks links first and passes /XJ, but the mirror stays opt-in until that has proven itself. Off: name the leftover folder, never fail the land.
  # AFX_ROBOCOPY=false is the agents' stopgap and stays a no-op that is allowed.
  # AFX-LAND-ROBOCOPY-FALLBACK-BEGIN (the gate test extracts this block)
  if [ "$REMOVED" = no ] && [ "${AFX_ROBOCOPY:-}" != false ] && { [ -n "${AFX_ROBOCOPY:-}" ] || command -v robocopy >/dev/null 2>&1; } && [ -f "$_AFX_LAND_DIR/afx-worktree-remove-merged.sh" ] && ! case "$_AFX_LAND_DIR" in "$ROOT"/*) true;; *) false;; esac; then
    if [ "${AFX_LAND_ROBOCOPY_FALLBACK:-0}" = 1 ]; then
      say "cleanup: git could not delete the folder; trying afx-worktree-remove-merged.sh (proves the tip is in origin/$BASE, then junction-safe robocopy mirror)"
      bash "$_AFX_LAND_DIR/afx-worktree-remove-merged.sh" "$ROOT" --base "$BASE" --apply 2>&1 | sed 's/^/    | /'
      [ ! -d "$ROOT" ] && REMOVED=yes
    else
      say "cleanup: leftover folder $ROOT could not be deleted by git; the robocopy fallback is off (set AFX_LAND_ROBOCOPY_FALLBACK=1 to allow it); remove it by hand later with afx-worktree-remove-merged.sh"
    fi
  fi
  # AFX-LAND-ROBOCOPY-FALLBACK-END
  [ "$REMOVED" = yes ] && command -v afx_removed_log >/dev/null 2>&1 && afx_removed_log afx-land.sh "$ROOT" "$RS_BRANCH" "$RS_HEAD" "cleanup:tip-confirmed-on-github"
  # -D is safe here: the tip was just confirmed on GitHub, and -d would refuse a merge-commit merge the local main has not fetched.
  # If git still has the worktree registered with this branch checked out, git refuses and the branch is simply kept.
  git worktree prune >/dev/null 2>&1
  # rescue/ preserve/ archive/ backup/ salvage/ recovered-* are permanent history: only the owner deletes them, local or remote.
  case "$BRANCH" in
    "") BR_GONE="n/a (detached HEAD)";;
    rescue/*|preserve/*|archive/*|backup/*|salvage/*|recovered-*) BR_GONE="no (protected prefix: kept)";;
    *) git branch -D "$BRANCH" >/dev/null 2>&1 && BR_GONE=yes || BR_GONE=no;;
  esac
  # Remote branch (R64/H5, 2026-11-08: six wip branches were left on GitHub because they were merged through an integration PR, not a PR of their
  # own): delete origin/<branch> when ITS tip is an ancestor of origin/<base>, whatever PR merged it. Otherwise it stays. Exact name, never forced.
  case "$BRANCH" in
    ""|rescue/*|preserve/*|archive/*|backup/*|salvage/*|recovered-*|replit-export/*) ;;
    *) RT=$(git ls-remote origin "refs/heads/$BRANCH" 2>/dev/null | cut -f1)
       if [ -n "$RT" ] && git merge-base --is-ancestor "$RT" "origin/$BASE" 2>/dev/null; then
         # R76 peer review (b): the delete is retried (3 tries, short backoff) and READ BACK with ls-remote; the nightly consolidate retires any leftover.
         _del=no; for _try in 1 2 3; do
           git push -q origin --delete "$BRANCH" >/dev/null 2>&1
           [ -z "$(git ls-remote origin "refs/heads/$BRANCH" 2>/dev/null)" ] && { _del=yes; break; }
           sleep "${AFX_LAND_DELETE_RETRY_S:-2}"
         done
         if [ "$_del" = yes ]; then say "cleanup: deleted origin/$BRANCH (its tip ${RT:0:12} is an ancestor of origin/$BASE; read back with ls-remote)"; else say "cleanup: could not delete origin/$BRANCH after 3 tries (kept; the nightly afx-consolidate retires it)"; fi
       fi;;
  esac
  say "cleanup: $TIP is $WHERE. worktree-removed=$REMOVED local-branch-deleted=$BR_GONE"
  if [ "$REMOVED" = yes ] && [ "$JANITOR" = 1 ] && [ -x "$_AFX_LAND_DIR/afx-worktree-clean.sh" ]; then
    say "janitor: afx-worktree-clean.sh over $MAIN_WT (merged + clean + idle >= ${JANITOR_H}h only; --no-janitor skips this)"
    afx_platform_timeout 300 bash "$_AFX_LAND_DIR/afx-worktree-clean.sh" "$MAIN_WT" --base "$BASE" --min-age-hours "$JANITOR_H" 2>&1 | sed 's/^/    | /'
  fi
  if [ "$REMOVED" = no ]; then
    echo "afx-land: ORPHAN FOLDER left behind (nothing is lost: the tip is $WHERE). git said: $(printf '%s' "$RM_ERR" | tr '\n' ' ' | cut -c1-300)" >&2
    echo "afx-land: close any editor/terminal/antivirus using $ROOT, retry '$0 --cleanup' from the main checkout, or run this ONE line (moves it to the Trash, then prunes git's records):" >&2
    # The script directory may be INSIDE the worktree that failed to delete (this very script was run from it): point the one-liner at
    # the main checkout's copy, else the installed copy, never at a path that no longer resolves.
    _G="$_AFX_LAND_DIR"
    [ -f "$_G/windows/afx-worktree-remove.ps1" ] && case "$_G" in "$ROOT"/*) _G="";; esac || _G=""
    [ -z "$_G" ] && [ -f "$MAIN_WT/scripts/afx-guard/windows/afx-worktree-remove.ps1" ] && _G="$MAIN_WT/scripts/afx-guard"
    [ -z "$_G" ] && [ -f "$(afx_home afx-guard)/windows/afx-worktree-remove.ps1" ] && _G="$(afx_home afx-guard)"
    # The merged tip lets the Windows helper prove the leftover files are already in main (it also derives it from the PR when omitted).
    echo "    $(AFX_GUARD_DIR="${_G:-$_AFX_LAND_DIR}" afx_platform_trash_cmd "$ROOT" "$MAIN_WT" "$TIP")" >&2
    echo "afx-land: list every leftover folder across all repos (read-only): bash $_AFX_LAND_DIR/afx-worktree-clean.sh --orphans <clones-root>" >&2
    exit 8
  fi
  exit 0
fi
if [ -z "$SLUG" ]; then
  SLUG=$(git remote get-url origin 2>/dev/null | sed -e 's#^git@github.com:#github.com/#' -e 's#^https\{0,1\}://##' -e 's#^[^/]*@##' -e 's#^github.com/##' -e 's#\.git$##')
fi
[ -z "$SLUG" ] && die 2 "cannot tell owner/repo from origin; pass --slug owner/repo"
afx_status_open
afx_final running 0 "landing started"
trap 'afx_final stopped 143 "killed by a signal (TERM/INT/HUP)"; exit 143' TERM INT HUP
trap 'afx_status_close' EXIT   # early stops (conflict, no gate, pre-check) must not leave a record behind; later traps repeat this
# Gates run `pnpm install`, which can rewrite pnpm-lock.yaml (pnpm version drift). If that lockfile is the ONLY modified tracked file,
# save its edit as a patch (nothing is lost) and restore it, so a retried landing is not blocked by generated churn (2026-10-24).
_mod=$(git status --porcelain -uno 2>/dev/null)
if [ -n "$_mod" ] && [ "$(printf '%s\n' "$_mod" | sed -e 's/^...//' | sort -u)" = "pnpm-lock.yaml" ]; then
  _sa="$(afx_home set-aside)/$(date +%Y-%m-%d)/lockfile-churn"; mkdir -p "$_sa"
  git diff -- pnpm-lock.yaml > "$_sa/pnpm-lock.$(date +%H%M%S).patch" 2>/dev/null
  git checkout HEAD -- pnpm-lock.yaml >/dev/null 2>&1 && echo "afx-land: restored generated pnpm-lock.yaml churn (patch saved in $_sa)"
fi
if [ "${AFX_LAND_SHARED_DIRTY:-0}" = 1 ] && [ -n "$(git status --porcelain -uno 2>/dev/null)" ]; then
  echo "afx-land: shared clone: modified tracked files are NOT landed and are left untouched (another session's in-progress work):"; git status --short -uno | sed 's/^/    /'
else
  [ -n "$(git status --porcelain -uno 2>/dev/null)" ] && die 2 "modified tracked files: commit or stash them first (nothing is discarded for you; a shared clone sets AFX_LAND_SHARED_DIRTY=1 via afx-finish.sh)"
fi
# OFFICIAL LANDING POLICY (owner 2026-11-08, rule R66), DATA-DRIVEN: where the gate runs comes from this machine's profile in registry/fleet.json
# (afx-land-profile.sh; `afx-land.sh --explain-profile` prints it and why). gateHost local = the main-gates row runs here through the gate-slot lock
# (at most maxLocalGates at once); runner/none = never here: the branch is pushed and the lead machine gates it (exit 9); remote = the Replit row (only by
# AFX_LAND_ROW_REMOTE=1 or AFX_LAND_ROW_LOCAL=0). Env beats the profile. No machine name or RAM size is written in this script.
# AUTO-REMOTE (R82, owner 2026-11-24 "faster"): when neither AFX_LAND_ROW_REMOTE nor AFX_RATCHET_REMOTE nor AFX_LAND_ROW_LOCAL is set, the repo is not the hub,
# main-gates.txt gives it a Replit venture, and `afx-remote-ops.sh <venture> status` says SYNC: OK or SYNC: BEHIND within 30 s, act as if both remote vars were 1
# (row and ratchet run on Replit; the Mac installs and tests nothing). Any probe failure or timeout keeps today's behaviour. AFX_LAND_AUTO_REMOTE=0 disables it.
if [ "${AFX_LAND_AUTO_REMOTE:-1}" != 0 ] && [ -z "${AFX_LAND_ROW_REMOTE:-}" ] && [ -z "${AFX_RATCHET_REMOTE:-}" ] && [ -z "${AFX_LAND_ROW_LOCAL:-}" ] \
   && [ "${DOCS_ONLY:-0}" = 0 ] && [ "$DRY" = 0 ]; then
  case "${SLUG##*/}" in afx-hub) ;; *)
    _AR_V=$(awk -F'|' -v r="${SLUG##*/}" '$1==r{print $2; exit}' "${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}" 2>/dev/null)
    if [ -n "$_AR_V" ] && [ "$_AR_V" != "-" ]; then
      _AR_OPS="${AFX_REMOTE_OPS:-$_AFX_LAND_DIR/afx-remote-ops.sh}"
      if [ -f "$_AR_OPS" ]; then
        _AR_SYNC=$(afx_platform_timeout 30 bash "$_AR_OPS" "$_AR_V" status 2>/dev/null </dev/null | grep -E '(^|[^A-Za-z_])SYNC: ' | head -1)
        case "$_AR_SYNC" in
          *"SYNC: OK"*|*"SYNC: BEHIND"*)
            export AFX_LAND_ROW_REMOTE=1 AFX_RATCHET_REMOTE=1
            echo "afx-land: auto-remote: $_AR_V Replit in sync, row and ratchet run there (R82; AFX_LAND_AUTO_REMOTE=0 to disable)";;
        esac
      fi
    fi;;
  esac
fi
_PROF=$(bash "$_AFX_LAND_DIR/afx-land-profile.sh" 2>/dev/null)
_pget() { printf '%s\n' "$_PROF" | sed -n "s/^$1=//p" | head -1; }
ROW_HOST=$(_pget gateHost); ROW_MAXLOCAL=$(_pget maxLocalGates); PROF_QUEUE=$(_pget queue); PROF_SRC=$(_pget source)
[ -n "$ROW_HOST" ] || { ROW_HOST=local; ROW_MAXLOCAL=1; }   # no profile script output: behave like a single-gate local machine
case "$ROW_MAXLOCAL" in ''|*[!0-9]*) ROW_MAXLOCAL=1;; esac
[ "$PROF_QUEUE" = remote ] && [ -z "${AFX_LAND_QUEUE:-}" ] && export AFX_LAND_QUEUE=1
if [ "$ROW_HOST" = local ]; then ROW_LOCAL_EFF=1; else ROW_LOCAL_EFF=0; fi
ROW_HANDOFF=0; case "$ROW_HOST" in runner|none) ROW_HANDOFF=1;; esac
# per-repo gate_host=local (gate-hosts.txt, 2026-11-19): the repo's row needs sibling checkouts no repl has, so it ALWAYS runs on this machine,
# whatever AFX_LAND_ROW_REMOTE / the profile's remote setting say. A machine that never gates (runner/none) still hands off (exit 9).
GATE_HOST_LOCAL=0
if [ "$(bash "$_AFX_LAND_DIR/afx-gate-host.sh" host "${SLUG##*/}" 2>/dev/null)" = local ]; then GATE_HOST_LOCAL=1; [ "$ROW_HANDOFF" = 1 ] || ROW_LOCAL_EFF=1; fi
# gate_host=local on a machine whose OWN profile forbids heavy local gates (2026-11-29, afx-housing on the 8 GB Mac): AFX_LAND_ROW_REMOTE=1 / AFX_LAND_ROW_LOCAL
# cannot lift that, or the full row (pnpm install, typecheck, tests, build) would run here. Refuse BEFORE any install, with an N7-shaped deferral naming a machine that
# may gate locally. "Forbids" = machine.conf heavy_local=none, or the machine's registry profile (env overrides ignored) has gateHost runner/none.
if [ "$GATE_HOST_LOCAL" = 1 ] && [ "${DOCS_ONLY:-0}" = 0 ] && [ "$DRY" = 0 ] && [ -z "${AFX_LAND_NO_MAIN_ROW:-}" ]; then
  _GH_MC="${AFX_MACHINE_CONF:-$_AFX_LAND_DIR/machine.conf}"; [ -f "$_GH_MC" ] || _GH_MC="$HOME/.claude/hooks/afx-guard/machine.conf"
  _GH_HL=$(sed -n 's/^heavy_local=//p' "$_GH_MC" 2>/dev/null | head -1 | tr -d '\r')
  _GH_KEY="${AFX_MACHINE_KEY:-$(sed -n 's/^registry=//p' "$_GH_MC" 2>/dev/null | head -1 | tr -d '\r')}"
  _GH_BASE=""; [ -z "$_GH_KEY" ] || _GH_BASE=$(env -u AFX_LAND_ROW_LOCAL -u AFX_LAND_ROW_REMOTE AFX_MACHINE_KEY="$_GH_KEY" AFX_MACHINE_CONF="$_GH_MC" bash "$_AFX_LAND_DIR/afx-land-profile.sh" --get gateHost 2>/dev/null | head -1)
  if [ "$_GH_HL" = none ] || [ "$_GH_BASE" = runner ] || [ "$_GH_BASE" = none ]; then
    _GH_FLEET="${AFX_FLEET_JSON:-$_AFX_LAND_DIR/registry/fleet.json}"
    _GH_OK=$(python3 - "$_GH_FLEET" 2>/dev/null <<'PYGH'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
    ok = [x["key"] for x in d.get("devices", []) if isinstance(x.get("profile"), dict) and x["profile"].get("gateHost") == "local"]
    ok.sort(key=lambda k: (0 if any(x["key"] == k and x["profile"].get("agentRole") == "lead" for x in d["devices"]) else 1, k))
    print(ok[0] if ok else "")
except Exception:
    print("")
PYGH
)
    [ -n "$_GH_OK" ] || _GH_OK="a machine whose profile has gateHost=local"
    die 5 "GATE_HOST_LOCAL_REFUSED: ${SLUG##*/} is gate_host=local (gate-hosts.txt: its row cannot run on Replit) but this machine's profile forbids heavy local gates (heavy_local=${_GH_HL:-unset}, gateHost=${_GH_BASE:-unset}); the row would install and build here. Nothing was installed, pushed or merged. Deferral: push ${BRANCH} and let ${_GH_OK} land it. Add this line to the PR body: 'platform-evidence: deferred-to ${_GH_OK} ${BRANCH}' (and run afx-land.sh there)."
  fi
fi
# per-repo, per-OS default (gate_host_<os>=remote in gate-hosts.txt, 2026-11-19, one venture on a Mac): the profile says gateHost=local but this repo's row cannot pass here, so the
# DEFAULT is the Replit row. An explicit AFX_LAND_ROW_LOCAL=1|on|yes still runs it here; a runner/none machine still hands off; gate_host=local (above) wins.
GATE_HOST_OS_REMOTE=0
if [ "$GATE_HOST_LOCAL" = 0 ] && [ "$ROW_HANDOFF" = 0 ] && [ "$(bash "$_AFX_LAND_DIR/afx-gate-host.sh" os-host "${SLUG##*/}" 2>/dev/null)" = remote ]; then
  case "${AFX_LAND_ROW_LOCAL:-}" in 1|on|yes) ;; *) GATE_HOST_OS_REMOTE=1; ROW_LOCAL_EFF=0; echo "afx-land: ${SLUG##*/}: gate-hosts.txt places the row on Replit by default on this OS (gate_host_<os>=remote; AFX_LAND_ROW_LOCAL=1 runs it here)";; esac
fi
# --gate is optional when main-gates.txt has exactly one row for this repo (2026-10-28: runs stopped on "no gate given"). An explicit --gate wins.
GATE_DEFAULTED=0
if [ -z "$GATE" ] && [ "$DOCS_ONLY" = 0 ]; then
  _MGF="${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"
  if [ -f "$_MGF" ] && [ "$(awk -F'|' -v r="${SLUG##*/}" '$1==r{n++} END{print n+0}' "$_MGF")" = 1 ]; then
    GATE=$(awk -F'|' -v r="${SLUG##*/}" '$1==r{sub(/^[^|]*\|[^|]*\|/,""); print; exit}' "$_MGF"); GATE_DEFAULTED=1
    echo "afx-land: no --gate given: using the repo's only main-gates.txt row (pass --gate to override)"
    # A row with a Replit host is built for that host (pnpm install + typecheck + tests): in a fresh local worktree it fails on missing
    # node_modules (seen 2026-10-28, hub: exit 254). The row runs on the host after the push (step 4b) as for every landing, so the local
    # gate is the cheap `git diff --check`. AFX_LAND_DEFAULT_LOCAL=1 keeps the old behaviour (row runs locally).
    _DV=$(awk -F'|' -v r="${SLUG##*/}" '$1==r{print $2; exit}' "$_MGF")
    if [ -n "$_DV" ] && [ "$_DV" != "-" ] && [ -z "${AFX_LAND_DEFAULT_LOCAL:-}" ] && { [ "$ROW_LOCAL_EFF" = 1 ] || [ "$ROW_HANDOFF" = 1 ]; }; then
      echo "afx-land: landing policy: the default row runs LOCALLY on this machine after the push (profile ${PROF_SRC}; AFX_LAND_ROW_REMOTE=1 opts in to Replit ($_DV)); the pre-push gate is 'git diff --check'"
      GATE="git diff --check origin/${BASE:-main}...HEAD"; GATE_DEFAULTED=3
    elif [ -n "$_DV" ] && [ "$_DV" != "-" ] && [ -z "${AFX_LAND_DEFAULT_LOCAL:-}" ] && [ -x "${AFX_REMOTE_GATE:-$_AFX_LAND_DIR/afx-remote-gate.sh}" ]; then
      echo "afx-land: the default row belongs to Replit ($_DV): it runs there after the push (opt-in or override; profile ${PROF_SRC}); the local gate is 'git diff --check' (AFX_LAND_ROW_LOCAL=1 runs the row locally)"
      GATE="git diff --check origin/${BASE:-main}...HEAD"; GATE_DEFAULTED=2
    fi
  fi
fi

say "fetching origin"
afx_platform_timeout 180 git fetch -q origin || die 2 "git fetch failed"
git rev-parse --verify -q "origin/$BASE" >/dev/null || die 2 "origin/$BASE not found"

# 1b light gate decision (2026-10-28): every changed path in the config-only allowlist -> cheap gate instead of the full gate.
# The allowlist is read from this script's directory (the installed/hub copy), so a PR cannot widen its own allowlist: a PR that edits
# light-gate-paths.txt also changes a path that is not on the list and gets the full gate.
LIGHT=0; LIGHT_FILES=""
_LGP="${AFX_LIGHT_GATE_PATHS:-$_AFX_LAND_DIR/light-gate-paths.txt}"
afx_light_path_ok() {  # afx_light_path_ok <path>: 0 only if the path is allowlisted AND not in the built-in never list
  local f="$1" pat
  case "$f" in
    *[!A-Za-z0-9._/@+-]*|/*|*..*) return 1;;
    # never light, whatever the file says: lockfiles, migrations, SQL, hooks, source code, scripts, workflows, env/key files
    .github/dependabot.yml) ;;   # 2026-11-08: exactly this config file may go light (the dependabot standard rollout); every other .github/* path is never light
    *lock*|*migrat*|*.sql|*hook*|.husky/*|*/.husky/*|.github/*|*.env|.env*|*/.env*|*.pem|*.key|*secret*|\
    *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.sh|*.py|*.swift|*.kt|*.java|*.rb|*.go|*.rs|*.sql|package.json|*/package.json|tsconfig*.json|*/tsconfig*.json|scripts/*|*/scripts/*) return 1;;
  esac
  [ -f "$_LGP" ] || return 1
  while IFS= read -r pat; do
    pat="${pat%%#*}"; pat=$(printf '%s' "$pat" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ -z "$pat" ] && continue
    # shellcheck disable=SC2254
    case "$f" in $pat) return 0;; esac
  done < "$_LGP"
  return 1
}
if [ "$DOCS_ONLY" = 0 ] && [ "$FULL_GATE" = 0 ] && [ -z "${AFX_LAND_FULL_GATE:-}" ] && [ -z "${AFX_LAND_REUSE_GATE:-}" ]; then
  _EARLY=$(git diff --name-only "origin/$BASE...HEAD" 2>/dev/null)
  if [ -n "$_EARLY" ]; then
    LIGHT=1
    while IFS= read -r _f; do afx_light_path_ok "$_f" || { LIGHT=0; break; }; done <<LGP
$_EARLY
LGP
    # parsers must exist for the files present, else fail closed to the full gate
    if [ "$LIGHT" = 1 ]; then
      if printf '%s\n' "$_EARLY" | grep -q '\.json$' && ! command -v node >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then LIGHT=0; fi
      if printf '%s\n' "$_EARLY" | grep -q '\.toml$' && ! python3 -I -X utf8 -c 'import tomllib' >/dev/null 2>&1; then LIGHT=0; say "light gate not usable: no TOML parser (python3 tomllib): full gate"; fi
    fi
    # 2026-11-12 (a venture main went red, PR #190): a changed file that a test file mentions by name (a generated manifest compared to its generator,
    # a fixture, a snapshot) must get the full gate, even when the allowlist matches it. Markdown is exempt (docs).
    if [ "$LIGHT" = 1 ]; then
      while IFS= read -r _f; do
        case "$_f" in *.md|*.mdc) continue;; esac
        _b="${_f##*/}"
        if git grep -qF -e "$_b" HEAD -- ':(glob)**/*.test.*' ':(glob)**/*.spec.*' ':(glob)**/test/**' ':(glob)**/tests/**' ':(glob)**/__tests__/**' 2>/dev/null; then
          LIGHT=0; say "light gate not usable: a test file references $_b (generated or compared file): full gate"; break
        fi
      done <<LGT
$_EARLY
LGT
    fi
  fi
fi
if [ "$LIGHT" = 0 ]; then
  if [ -z "$GATE" ] && [ "$DOCS_ONLY" = 0 ]; then
    _MGF2="${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"
    _NROWS=0; [ -f "$_MGF2" ] && _NROWS=$(awk -F'|' -v r="${SLUG##*/}" '$1==r{n++} END{print n+0}' "$_MGF2")
    if [ "$_NROWS" = 0 ]; then die 4 "no gate given and main-gates.txt has NO row for ${SLUG##*/} ($_MGF2): pass --gate \"<command>\" (or --gate-docs-only for a docs-only change), or add a '${SLUG##*/}|<venture or ->|<command>' row. No gate, no merge. Nothing was gated, pushed or merged."
    elif [ "$_NROWS" -gt 1 ]; then die 4 "no gate given and main-gates.txt has $_NROWS rows for ${SLUG##*/} (so there is no single default): pass --gate \"<command>\" using one of these rows: $(awk -F'|' -v r="${SLUG##*/}" '$1==r{sub(/^[^|]*\|[^|]*\|/,""); printf "[%s] ", substr($0,1,70)}' "$_MGF2"). Nothing was gated, pushed or merged."
    else die 4 "no gate given: pass --gate \"<command>\" (or --gate-docs-only for docs). No gate, no merge."; fi
  fi
# A gate that proves nothing is refused (2026-10-15: gates ended in a pipe or were `true`). Every `&&`/`;`/`||` segment of the gate text
# must be a real command: an empty, `true`, `:`, `exit 0`, `echo ...` or `printf ...` segment alone never counts. --gate-docs-only is the
# one sanctioned way to land docs without a code gate.
if [ "$DOCS_ONLY" = 0 ]; then
  REAL_SEG=0
  while IFS= read -r seg; do
    seg=$(printf '%s' "$seg" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$seg" in ''|true|:|'exit 0'|echo|echo\ *|printf\ *) ;; *) REAL_SEG=1;; esac
  done <<GATESEG
$(printf '%s\n' "$GATE" | awk '{gsub(/&&|\|\||;/,"\n"); print}')
GATESEG
  [ "$REAL_SEG" = 0 ] && die 4 "the gate is empty or a no-op ($GATE): it proves nothing. Pass the real gate (the repo's main-gates.txt row is the minimum), or --gate-docs-only for a docs-only change. No gate, no merge."
fi
fi

# 2 fresh base
MERGED_BASE=0
if ! git merge-base --is-ancestor "origin/$BASE" HEAD; then
  say "origin/$BASE moved: merging it into $BRANCH"
  if ! afx_land_merge_base "origin/$BASE"; then
    git merge --abort >/dev/null 2>&1
    die 3 "merge conflict with origin/$BASE. The merge was aborted and nothing was changed. The author resolves it, then re-run."
  fi
  MERGED_BASE=1
fi
# 2a2 stale-overwrite (rule N12, owner 2026-11-19): a merge that would overwrite newer main code is refused (exit 13). afx-stale-overwrite.sh
# compares the branch with origin/<base> against the branch's true fork point; `stale-overwrite: intended <reason>` in the PR body overrides it.
if [ -f "$_AFX_LAND_DIR/afx-stale-overwrite.sh" ] && [ "${AFX_LAND_NO_STALE_CHECK:-0}" != 1 ]; then
  _SO_PRB=""
  if [ -n "$SLUG" ] && [ -n "$BRANCH" ]; then
    _SO_PRB="${TMPDIR:-/tmp}/afx-land-so-prbody.$$"
    "$GH" pr view "$BRANCH" -R "$SLUG" --json body --jq .body > "$_SO_PRB" 2>/dev/null || : > "$_SO_PRB"
  fi
  _SO_OUT=$(bash "$_AFX_LAND_DIR/afx-stale-overwrite.sh" --base "$BASE" --body-file "$BODY_FILE" --pr-body-file "$_SO_PRB" 2>&1); _SO_RC=$?
  [ -n "$_SO_PRB" ] && rm -f "$_SO_PRB"
  if [ "$_SO_RC" -eq 13 ]; then printf '%s
' "$_SO_OUT" >&2; die 13 "STALE_OVERWRITE: this branch would discard newer origin/$BASE code (files above). Nothing was pushed or merged."; fi
  [ "$_SO_RC" -eq 0 ] && say "$(printf '%s' "$_SO_OUT" | head -1)"
fi
# 2b agent-rules drift (owner 2026-10-19): the AFX rules block must match the hub template in this repo's AGENTS.md, replit.md,
# Cursor, Copilot and CONVENTIONS.md files, as merged with origin/$BASE. AFX_LAND_NO_RULES_CHECK=1 is for the throwaway repos in tests only. Fix: afx-agent-rules-sync.sh --write <repo>, commit, land.
if [ -z "${AFX_LAND_NO_RULES_CHECK:-}" ] && [ -x "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" ]; then
  RULES_OUT=$(bash "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" --check "$ROOT" 2>&1); RULES_RC=$?
  # The hub carries the template and the renderer itself. A hub PR that changes them together with the generated blocks can never match
  # the installed (older) copies, so when the installed checker disagrees, let the hub's OWN checker and template judge it (2026-10-26).
  # The generated blocks are hygiene, not a security boundary, and afx-agent-rules-sync.test.sh runs in the hub's main-gates row.
  if [ "$RULES_RC" -ne 0 ] && [ -x "$ROOT/scripts/afx-guard/afx-agent-rules-sync.sh" ] && [ -f "$ROOT/scripts/afx-guard/agent-rules/afx-agent-rules.template.md" ]; then
    if AFX_AGENT_RULES_TEMPLATE="$ROOT/scripts/afx-guard/agent-rules/afx-agent-rules.template.md" bash "$ROOT/scripts/afx-guard/afx-agent-rules-sync.sh" --check "$ROOT" >/dev/null 2>&1; then
      say "agent-rules block differs from the INSTALLED template but matches this hub checkout's own template and renderer (installed guard is older than this change)"
      RULES_RC=0
    fi
  fi
  # 2026-11-13 (owner: "continually iterate and evolve" the guards): the block is GENERATED text and drifted on nearly every branch, so when
  # drift is the only failure here (every earlier preflight passed) and the worktree was clean, run the sync, commit exactly the files it
  # changed as their own commit, and continue (the normal push below carries it). AFX_LAND_NO_RULES_AUTOSYNC=1 restores the old STOP.
  # Proof first (hub-lead review 2026-11-13): only drift that is byte-identical to an EARLIER hub template is repaired; a hand edit, unknown
  # content, a missing file, an unreachable hub, or an installed guard that is older than hub origin/main (a sync would downgrade the block) STOPs.
  _RS_PROVEN=0
  if [ "$RULES_RC" -ne 0 ] && [ "${AFX_LAND_NO_RULES_AUTOSYNC:-}" != 1 ] && [ -z "$(git status --porcelain 2>/dev/null)" ] && [ -f "$_AFX_LAND_DIR/afx-agent-rules-stale-proof.sh" ]; then
    [ -f "$_AFX_LAND_DIR/afx-hub-path.sh" ] && . "$_AFX_LAND_DIR/afx-hub-path.sh"
    # AFX_HUB / AFX_AGENT_RULES_TEMPLATE are honoured only under AFX_TEST_MODE=1: an agent must not point the proof at a fake hub or template.
    if [ "${AFX_TEST_MODE:-}" != 1 ]; then
      [ -n "${AFX_HUB:-}" ] && say "AFX_HUB is a test-only override and is ignored (AFX_TEST_MODE is not 1): resolving the hub with afx-hub-path.sh"
      _RS_HUB="$(unset AFX_HUB; afx_hub_path 2>/dev/null)"; _RS_E=(env -u AFX_HUB -u AFX_AGENT_RULES_TEMPLATE -u AFX_AGENT_RULES_TEMPLATE_PATH)
    else
      _RS_HUB="$(afx_hub_path 2>/dev/null)"; _RS_E=(env)
    fi
    _RS_PROOF=$("${_RS_E[@]}" bash "$_AFX_LAND_DIR/afx-agent-rules-stale-proof.sh" "$ROOT" "$_RS_HUB" "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" 2>&1); _RS_PRC=$?
    case "$(printf '%s\n' "$_RS_PROOF" | head -1)" in
      STALE-TEMPLATE) _RS_PROVEN=1; printf '%s\n' "$_RS_PROOF" | sed 1d | while IFS= read -r _l; do say "$_l"; done;;
      STALE-GUARD) die 5 "installed guard is stale: run afx-guard-refresh.sh (its agent-rules template differs from the hub's origin/main template, so an autosync would downgrade this repo's block). Then re-run.";;
      *) say "agent-rules autosync not used: $(printf '%s\n' "$_RS_PROOF" | tr '\n' ' ')";;
    esac
  fi
  if [ "$_RS_PROVEN" = 1 ]; then
    _RS_LIST=$("${_RS_E[@]}" bash "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" --list 2>/dev/null | grep -E '^[^ ()]+\.(md|mdc)$')
    "${_RS_E[@]}" bash "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" --write "$ROOT" >/dev/null 2>&1
    _RS_CH=$(git status --porcelain -uall 2>/dev/null | sed -e 's/^...//')
    _RS_OK=1
    [ -n "$_RS_CH" ] || _RS_OK=0
    while IFS= read -r _f; do [ -z "$_f" ] && continue; printf '%s\n' "$_RS_LIST" | grep -Fxq -- "$_f" || _RS_OK=0; done <<RSCH
$_RS_CH
RSCH
    if [ "$_RS_OK" = 1 ]; then
      _RS_MSG=$(mktemp)
      { printf 'chore: sync AFX agent-rules block from the hub template\n\n'
        if [ -n "${AFX_COMMIT_TRAILERS:-}" ]; then printf '%s\n' "$AFX_COMMIT_TRAILERS"; else printf 'Automated-By: afx-land.sh (agent-rules autosync)\n'; fi; } > "$_RS_MSG"
      _RS_ARGS=(); while IFS= read -r _f; do [ -n "$_f" ] && _RS_ARGS+=("$_f"); done <<RSCH2
$_RS_CH
RSCH2
      if git add -- "${_RS_ARGS[@]}" >/dev/null 2>&1 && git commit -q -F "$_RS_MSG" -- "${_RS_ARGS[@]}" >/dev/null 2>&1 \
         && "${_RS_E[@]}" bash "$_AFX_LAND_DIR/afx-agent-rules-sync.sh" --check "$ROOT" >/dev/null 2>&1; then
        say "agent-rules drift auto-synced and committed on their own ($(printf '%s' "$_RS_CH" | tr '\n' ' ')): 'chore: sync AFX agent-rules block from the hub template'"
        RULES_RC=0; RULES_OUT=""
      else say "agent-rules autosync could not commit cleanly; falling back to the STOP below"; fi
      rm -f "$_RS_MSG"
    else
      say "agent-rules autosync skipped: the sync changed nothing, or a file outside the managed targets"
    fi
  fi
  if [ "$RULES_RC" -ne 0 ]; then
    printf '%s\n' "$RULES_OUT" | head -8 >&2
    _RK=$(python3 -c 'import json,sys
for p in json.load(open(sys.argv[1],encoding="utf-8-sig"))["projects"]:
    if p.get("repo")==sys.argv[2] or p.get("key")==sys.argv[2]: print(p["key"]); break' "$_AFX_LAND_DIR/registry/projects.json" "${SLUG##*/}" 2>/dev/null); _RK="${_RK:-<key>}"
    say "a rules rollout is probably running: \`afx-agent-rules-rollout.sh --only $_RK --apply\` fixes just this repo"
    die 5 "the AFX agent-rules block in this repo has drifted from the hub template (sync --check EXIT $RULES_RC). Run 'bash $_AFX_LAND_DIR/afx-agent-rules-sync.sh --write $ROOT', commit those files with explicit paths, then re-run (afx-land does this itself on a clean worktree unless AFX_LAND_NO_RULES_AUTOSYNC=1). If the hub clone is stale, update it first."
  fi
  say "agent-rules block in sync (sync --check EXIT 0)"
fi
# 2d2 toolkit index autosync (R74, 2026-11-16): in the hub, new scripts get an inferred index entry and module-map entry (internal / private,
# marked "inferred" for review), dead ones are dropped, and the generated toolkit docs are regenerated, committed as their own commit so this
# PR carries them. Before this, every PR that added a hub file turned main red until the lander hand-edited the index. AFX_LAND_NO_TOOLKIT_SYNC=1 skips it.
if [ -z "${AFX_LAND_NO_TOOLKIT_SYNC:-}" ] && [ "$DRY" = 0 ] && [ -f "$ROOT/scripts/afx-guard/afx-toolkit-autosync.sh" ]; then
  _TS_OUT=$(bash "$ROOT/scripts/afx-guard/afx-toolkit-autosync.sh" --repo-root "$ROOT" 2>&1); _TS_RC=$?
  [ "$_TS_RC" -eq 0 ] || { printf '%s\n' "$_TS_OUT" | tail -n 6 >&2; die 5 "toolkit index autosync failed (EXIT $_TS_RC): run 'node scripts/afx-guard/afx-toolkit.mjs --sync' and read the error"; }
  printf '%s\n' "$_TS_OUT" | grep -q 'committed' && say "toolkit index autosynced and committed on its own: $(printf '%s' "$_TS_OUT" | grep committed | sed 's/^afx-toolkit-autosync: //')"
fi
BASE_SHA=$(git rev-parse "origin/$BASE")
CHANGED=$(git diff --name-only "origin/$BASE...HEAD")
[ -z "$CHANGED" ] && die 2 "no changes relative to origin/$BASE: nothing to land"
# dependency majors (HUB-1202-LAND-REFUSE-DEP-MAJOR): a bot or human bump across a semver major (Expo/React Native minors count) is never landed without
# `owner-approved-upgrade: <reason>` in the PR body (exit 5). Not conditioned on any other flag, so a fixes-main landing is checked like any other.
if [ -f "$_AFX_LAND_DIR/afx-dep-major-check.sh" ]; then
  _DM_OUT=$(bash "$_AFX_LAND_DIR/afx-dep-major-check.sh" "$ROOT" "origin/$BASE" HEAD "$BODY_FILE" --branch "$BRANCH" --title "$TITLE" 2>&1); _DM_RC=$?
  [ "$_DM_RC" -eq 1 ] && die 5 "${_DM_OUT#afx-dep-major-check: REFUSE: } Nothing was pushed or merged."
  [ "$_DM_RC" -eq 0 ] && say "$_DM_OUT"
fi
# R91 reminder (owner 2026-12-01, advisory only): a PR that ADDS a report/audit/handoff/plan markdown whose open items carry no sprint row id gets a reminder; it never blocks.
if [ -f "$_AFX_LAND_DIR/afx-report-rows-lint.sh" ]; then
  for _RRF in $(git diff --name-only --diff-filter=A "origin/$BASE...HEAD" 2>/dev/null | grep -iE '(REPORT|AUDIT|HANDOFF|PLAN|FINDINGS)[^/]*\.md$|(^|/)(reports|audits|handoffs)/[^/]+\.md$' | head -5); do
    _RRT=$(mktemp "${TMPDIR:-/tmp}/afx-rr.XXXXXX"); git show "HEAD:$_RRF" > "$_RRT" 2>/dev/null
    _RRN=$(bash "$_AFX_LAND_DIR/afx-report-rows-lint.sh" "$_RRT" 2>/dev/null | grep -c '^FAIL ')
    rm -f "$_RRT"
    [ "${_RRN:-0}" -gt 0 ] && say "R91 reminder: $_RRF adds $_RRN open task line(s) with no sprint row id: write the rows first (afx-sprint.sh set <ROW> --create --repo <repo> ...) and cite the id on each line; run afx-report-rows-lint.sh $_RRF"
  done
fi
# 2a-android (2b, 2026-11-19): Android code lands only from the Android host (the Lenovo PC by default; machine.conf android_host= overrides; owner 2026-11-19: Android work is done on the Lenovo). Android code in the diff lands only from there;
# *.md under an Android folder stays docs-only. afx-android-route.sh prints none|docs|here|refuse (AFX_ANDROID_HOST stubs the host in tests). Never runs Gradle.
# Fail closed: a missing or non-executable router is a stop, never a silent skip (an old ~/.afx/afx-guard copy would otherwise let Android code through).
[ -x "$_AFX_LAND_DIR/afx-android-route.sh" ] || die 12 "android router missing: reinstall guard ($_AFX_LAND_DIR/afx-android-route.sh is not an executable file). Run afx-guard-refresh.sh --if-stale (or afx-bootstrap.sh) and re-run."
if [ "$(printf '%s
' "$CHANGED" | bash "$_AFX_LAND_DIR/afx-android-route.sh")" = refuse ]; then
  die 11 "Android change: land from the Lenovo PC (Android toolchain: SDK, JDK 17, KEY2 on adb; machine.conf android_host=). This diff has Android code; this machine is not the Android host. Nothing was gated, pushed or merged."
fi

# 2e main-health gate for light landings (R64, 2026-11-08: a venture main was red for two days while docs-only landings merged on top,
# because a docs-only gate runs no tests and the record said "unknown: gate timed out", which nothing treated as a problem). Reads the repo's
# record (afx-main-health.sh --status; AFX_LAND_HEALTH_BIN overrides the script). RED at the current main = STOP (only --fixes-main lands; never
# --no-health). unknown / no record / older than AFX_HEALTH_MAX_AGE_H (default 24) = a visible WARN and the landing continues, unless
# AFX_HEALTH_STRICT=1 (then it stops). A repo in an error-ratchet burn-down keeps its old exemption for HEAVY landings only: docs-only and
# light landings run no ratchet, so they are never exempt. --fixes-main and AFX_LAND_NO_HEALTH_GATE=1 skip the whole check.
if [ "$FIXES_MAIN" = 0 ] && [ -z "${AFX_LAND_NO_HEALTH_GATE:-}" ]; then
  _MHS="${AFX_LAND_HEALTH_BIN:-$_AFX_LAND_DIR/afx-main-health.sh}"; _HR="${SLUG##*/}"
  if [ -f "$_MHS" ]; then
    _HL=$(bash "$_MHS" --status 2>/dev/null | awk -v r="$_HR" '$1==r{print; exit}')
    _HST=$(printf '%s' "$_HL" | awk '{print $2}'); _HSHA=$(printf '%s' "$_HL" | awk '{for(i=1;i<=NF;i++) if($i=="main"){print $(i+1); exit}}')
    _HWHEN=$(printf '%s' "$_HL" | sed -n 's/.*(\([0-9-]* [0-9:]*\))[[:space:]]*$/\1/p')
    _HMAXH="${AFX_HEALTH_MAX_AGE_H:-24}"; _HLIGHT=0; { [ "$DOCS_ONLY" = 1 ] || [ "${LIGHT:-0}" = 1 ]; } && _HLIGHT=1
    _HAGE_H=""
    if [ -n "$_HWHEN" ]; then
      _HE=$(date -j -f "%Y-%m-%d %H:%M" "$_HWHEN" +%s 2>/dev/null || date -d "$_HWHEN" +%s 2>/dev/null)
      case "$_HE" in ''|*[!0-9]*) ;; *) _HAGE_H=$(( ( ${AFX_HEALTH_NOW_S:-$(date +%s)} - _HE ) / 3600 ));; esac
    fi
    _HCUR=$(git rev-parse "origin/$BASE" 2>/dev/null | cut -c1-12)
    _HRATCHET=0; [ -f "$ROOT/.afx/ratchet-baseline.json" ] && [ "$_HLIGHT" = 0 ] && _HRATCHET=1
    # 2026-12-01 (HUB-1201-LAND-RED-MAIN-GUARD): sprint-stamp commits (sheet-only) move main past the RED sha without running any gate, so the record
    # said "older main" and docs batches merged onto a still-red HTR. A RED record whose sha is an ancestor of the current main, with only
    # sprint sheet files changed since, still describes the current main. The sprint-stamp lander itself (AFX_SPRINT_STAMPING=1, or a sheet-only
    # diff on a wip/sprint-stamp-* branch) is exempt: a stamp changes no code.
    _HINHERIT=0
    if [ "$_HST" = RED ] && [ -n "$_HSHA" ] && [ "$_HSHA" != "$_HCUR" ] && git merge-base --is-ancestor "$_HSHA" "origin/$BASE" 2>/dev/null; then
      _HNONSHEET=$(git diff --name-only "$_HSHA" "origin/$BASE" 2>/dev/null | grep -v -E '(^|/)[A-Z0-9_]*MASTER_SPRINT\.(csv|md)$|^sprints/' | head -1)
      [ -z "$_HNONSHEET" ] && _HINHERIT=1
    fi
    _HSTAMP=0
    if [ "${AFX_SPRINT_STAMPING:-0}" = 1 ]; then _HSTAMP=1
    elif case "${BRANCH:-$BRANCH_ARG}" in wip/sprint-stamp-*) true;; *) false;; esac && [ -n "${CHANGED:-}" ] && ! printf '%s\n' "$CHANGED" | grep -v -E '(^|/)[A-Z0-9_]*MASTER_SPRINT\.(csv|md)$|^sprints/' | grep -q .; then _HSTAMP=1; fi
    if [ "$_HST" = RED ] && [ "$_HRATCHET" = 0 ] && [ "$_HSTAMP" = 0 ] && { [ -z "$_HSHA" ] || [ "$_HSHA" = "$_HCUR" ] || [ "$_HINHERIT" = 1 ]; }; then
      die 5 "main of $_HR is RED: it fails its full gate (record: $_HL). A landing that skips tests (docs-only, light) or any other change must not land on a red main. Only the fix lands now: re-run with --fixes-main if this branch IS the fix; otherwise land the fix first. Never bypass with --no-health. Nothing was pushed or merged."
    fi
    _HWARN=""
    case "$_HST" in
      RED) [ "$_HRATCHET" = 1 ] || _HWARN="the RED record is for an older main ($_HSHA, now $_HCUR): re-run afx-main-health.sh --only $_HR --force";;
      GREEN) ;;
      UNKNOWN) _HWARN="main-health is UNKNOWN for $_HR ($_HL): the last gate never ran its tests";;
      *) _HWARN="no main-health record for $_HR: nothing proves its main is green";;
    esac
    if [ -z "$_HWARN" ] && { [ -z "$_HAGE_H" ] || [ "$_HAGE_H" -gt "$_HMAXH" ]; }; then _HWARN="the main-health record for $_HR is stale (${_HAGE_H:-unknown age} h old, limit ${_HMAXH} h)"; fi
    if [ -n "$_HWARN" ]; then
      if [ "${AFX_HEALTH_STRICT:-0}" = 1 ]; then die 5 "$_HWARN, and AFX_HEALTH_STRICT=1. Run: bash $_MHS --only $_HR --force, then re-run. Nothing was pushed or merged."; fi
      say "WARN main-health: $_HWARN. Continuing (AFX_HEALTH_STRICT=1 would stop here). Refresh: afx-main-health.sh --only $_HR --force"
    else say "main-health: $_HR is $_HST at $_HSHA (record age ${_HAGE_H:-?} h)"; fi
  fi
fi
# 2c preflight (2026-10-28): cheap local checks BEFORE any gate is queued; a failure names the exact fix command. --no-preflight skips.
if [ "$NO_PREFLIGHT" = 0 ] && [ -f "$_AFX_LAND_DIR/afx-land-preflight.sh" ]; then
  PF_OUT=$(bash "$_AFX_LAND_DIR/afx-land-preflight.sh" --root "$ROOT" --base "$BASE" 2>&1); PF_RC=$?
  printf '%s\n' "$PF_OUT" | sed 's/^/    | /' | tail -n 12
  [ "$PF_RC" -ne 0 ] && die 4 "the pre-check failed (see the PREFLIGHT FAIL lines and their 'fix:' commands above). No gate was started; nothing was pushed or merged. (--no-preflight skips the pre-check.)"
fi
afx_stage queued

# light gate checks (see 1b): fails on whitespace errors/conflict markers, unparsable JSON, unparsable TOML. Deleted files are skipped.
afx_light_gate() {
  local f rc=0 py=""
  git diff --check "origin/$BASE...HEAD" || { echo "light gate: git diff --check failed"; rc=1; }
  command -v python3 >/dev/null 2>&1 && py=python3
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    case "$f" in
      *.json)
        if command -v node >/dev/null 2>&1; then node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' "$f" 2>&1 || { echo "light gate: invalid JSON: $f"; rc=1; }
        else "$py" -I -X utf8 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$f" 2>&1 || { echo "light gate: invalid JSON: $f"; rc=1; }; fi;;
      *.toml) python3 -I -X utf8 -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$f" 2>&1 || { echo "light gate: invalid TOML: $f"; rc=1; };;
    esac
    # a NUL byte or a conflict marker in any text config is never right
    if LC_ALL=C grep -qE '^(<<<<<<< |>>>>>>> )' "$f" 2>/dev/null; then echo "light gate: conflict marker in $f"; rc=1; fi
  done <<LGF
$CHANGED
LGF
  echo "light gate (config-only) EXIT: $rc"
  return $rc
}

# progress heartbeat (2026-10-28): while a long gate runs, one line every AFX_LAND_HEARTBEAT_S seconds (default 300, 0 = off) so a waiting
# caller can tell hung from slow: elapsed time, whether this landing is still waiting for a gate slot, log growth, machine load.
HB_PID=""
afx_hb_start() {  # afx_hb_start <label> <logfile>
  local iv="${AFX_LAND_HEARTBEAT_S:-300}" label="$1" lg="$2"
  case "$iv" in ''|*[!0-9]*|0) return 0;; esac
  (
    t0=$(date +%s); last=-1; SP=""
    # the sleep is a child of this subshell: kill it with the subshell, else it keeps a caller's $(...) pipe open for a full interval
    trap '[ -n "$SP" ] && kill "$SP" >/dev/null 2>&1; exit 0' TERM
    while :; do
      sleep "$iv" & SP=$!; wait "$SP" || exit 0
      el=$(( $(date +%s) - t0 )); sz=$(wc -c < "$lg" 2>/dev/null | tr -d ' '); [ -z "$sz" ] && sz=0
      if [ "$sz" = "$last" ]; then act="no new output since the last tick"; else act="output growing (${sz} bytes)"; fi; last="$sz"
      ld=$(uptime 2>/dev/null | sed -n 's/.*load averages*: *//p' | cut -d' ' -f1 | tr -d ,)
      if grep -q 'slots busy, waiting' "$lg" 2>/dev/null && ! grep -q 'EXIT' "$lg" 2>/dev/null; then st="queued for a gate slot"; else st="running"; fi
      hbl="afx-land: [progress] $label: $((el/60)) min elapsed, $st, $act, load ${ld:-?}"
      echo "$hbl"; if [ -n "$LAND_LOG" ]; then echo "$hbl" >> "$LAND_LOG" 2>/dev/null; fi
    done
  ) &
  HB_PID=$!
}
afx_hb_stop() { [ -n "$HB_PID" ] && { kill "$HB_PID" >/dev/null 2>&1; wait "$HB_PID" 2>/dev/null; HB_PID=""; }; return 0; }

# 2c tracked build output (2026-10-28): the target repo must not track dist/, build/, test-results/ or .gate-logs/ (allowlist: .afx/tracked-build-allow.txt).
# A ratchet, not a wall: existing debt only WARNS; the landing fails (exit 4) only when this branch tracks MORE such files than origin/$BASE.
# AFX_LAND_NO_BUILD_LINT=1 is for the throwaway repos in tests only.
if [ -z "${AFX_LAND_NO_BUILD_LINT:-}" ] && [ -x "$_AFX_LAND_DIR/afx-tracked-build-lint.sh" ]; then
  TB_NOW=$(bash "$_AFX_LAND_DIR/afx-tracked-build-lint.sh" --count-only "$ROOT" 2>/dev/null | head -1)
  TB_BASE=$(bash "$_AFX_LAND_DIR/afx-tracked-build-lint.sh" --count-only --ref "origin/$BASE" "$ROOT" 2>/dev/null | head -1)
  case "$TB_NOW$TB_BASE" in
    ''|*[!0-9]*) say "tracked build output: check skipped (could not count)";;
    *) if [ "$TB_NOW" -gt "$TB_BASE" ]; then
         bash "$_AFX_LAND_DIR/afx-tracked-build-lint.sh" "$ROOT" 2>&1 | head -4 | sed 's/^/    | /'
         die 4 "this branch tracks $TB_NOW build/test output file(s) under dist/, build/, test-results/ or .gate-logs/ versus $TB_BASE on origin/$BASE. Untrack the new ones (git rm -r --cached) and ignore the folder, or list a deliberate exception with a reason in .afx/tracked-build-allow.txt. Nothing was pushed or merged."
       elif [ "$TB_NOW" -gt 0 ]; then
         say "WARNING tracked build output: $TB_NOW file(s) in this repo (origin/$BASE has $TB_BASE; not an increase, so not blocked). Burn it down: docs/BUILD_OUTPUT_POLICY.md in afx-template."
       else say "tracked build output: none"; fi;;
  esac
fi

# 2e hub cheap set (HUB-1202-LAND-GUARD-CHEAPSET): a change under scripts/afx-guard/** always passes the hub's cheap checks (name lint, portability lint, gate-areas and gate-unrun
# tests) by ref BEFORE any gate, whatever --gate says: a custom --gate skips the cheap preflight and two guard changes reached a red main that way. A --gate adds to this set,
# never replaces it; no env var skips it; only --fixes-main does. A repo whose main-gates row lacks those steps is untouched. (afx-gate-order.sh cheapset)
if [ "$DOCS_ONLY" = 0 ] && [ -f "$_AFX_LAND_DIR/afx-gate-order.sh" ]; then
  _CS_ARGS=(--ref HEAD --base "origin/$BASE" --repo "$ROOT" --name "${SLUG##*/}"); [ -n "${AFX_MAIN_GATES:-}" ] && _CS_ARGS+=(--main-gates "$AFX_MAIN_GATES"); [ "$FIXES_MAIN" = 1 ] && _CS_ARGS+=(--fixes-main)
  _CS_OUT=$(bash "$_AFX_LAND_DIR/afx-gate-order.sh" cheapset "${_CS_ARGS[@]}" 2>&1); _CS_RC=$?
  printf '%s\n' "$_CS_OUT" | sed 's/^/afx-land: /' | tail -n 20
  [ "$_CS_RC" -eq 0 ] || die 4 "the hub cheap set failed (step named above) before the gate ran. A custom --gate cannot replace it. Fix it and re-land; nothing was pushed or merged."
fi

# a NEW guard file, or more than AFX_LAND_FULLROW_GUARD_FILES (10) changed guard files, forces the full row (--full-gate); only --fixes-main skips this
if [ "$DOCS_ONLY" = 0 ] && [ -f "$_AFX_LAND_DIR/afx-gate-order.sh" ]; then
  _FR_ARGS=(--ref HEAD --base "origin/$BASE" --repo "$ROOT" --name "${SLUG##*/}"); [ -n "${AFX_MAIN_GATES:-}" ] && _FR_ARGS+=(--main-gates "$AFX_MAIN_GATES"); [ "$FIXES_MAIN" = 1 ] && _FR_ARGS+=(--fixes-main)
  if _FR_LINE="$(bash "$_AFX_LAND_DIR/afx-gate-order.sh" fullrow "${_FR_ARGS[@]}" 2>/dev/null)"; then say "$_FR_LINE"; FULL_GATE=1; fi
fi

# 3 gate
GATE_LOG="$(mktemp)"; trap 'rm -f "$GATE_LOG" "$GATE_LOG.body"; afx_status_close; type afx_lq_release >/dev/null 2>&1 && afx_lq_release; type afx_lock_release >/dev/null 2>&1 && afx_lock_release' EXIT
# 2d landing queue (2026-10-31): before a heavy gate, wait for a turn (FIFO ticket on origin), then merge origin/<base> so the gate runs
# on the tip this landing will merge onto. See afx-land-queue.sh. OFF by default (landing policy 2026-11-08); AFX_LAND_QUEUE=1 opts in; light/docs gates skip it.
if [ "$DOCS_ONLY" = 0 ] && [ "${LIGHT:-0}" = 0 ] && [ "$DRY" = 0 ] && [ -z "${AFX_LAND_REUSE_GATE:-}" ] && [ -r "$_AFX_LAND_DIR/afx-land-queue.sh" ]; then
  . "$_AFX_LAND_DIR/afx-land-queue.sh"
  if afx_lq_enabled "${SLUG##*/}"; then
    afx_stage "queued (landing queue)"
    afx_lq_enter "${SLUG##*/}" "$BRANCH" || die 6 "landing queue: no turn within ${AFX_LAND_QUEUE_WAIT_S:-10800}s (see above). Nothing was gated or merged; re-run later, or AFX_LAND_QUEUE=0 to skip the queue."
    if [ -n "${AFX_LQ_REF:-}" ]; then
      afx_platform_timeout 180 git fetch -q origin || die 6 "git fetch failed after getting the queue turn"
      if ! git merge-base --is-ancestor "origin/$BASE" HEAD; then
        say "queue: origin/$BASE moved while waiting: merging it into $BRANCH before the gate"
        if ! afx_land_merge_base "origin/$BASE"; then
          git merge --abort >/dev/null 2>&1
          die 3 "merge conflict with origin/$BASE. The merge was aborted and nothing was changed. The author resolves it, then re-run."
        fi
        MERGED_BASE=1
      fi
      BASE_SHA=$(git rev-parse "origin/$BASE")
    fi
  elif afx_lq_merge_enabled "${SLUG##*/}"; then
    # merge-order queue (2026-11-29): take a ticket now, gate in parallel with the other landers, and wait for the head of the queue only at step 6b (before the merge)
    afx_lq_enqueue "${SLUG##*/}" "$BRANCH"
  fi
fi
if [ "$DOCS_ONLY" = 1 ]; then
  # Library content (content/library/**) counts as docs: markdown plus taxonomy/pack JSON. Changed .json files are parsed below (a real check).
  # the two files afx-land's own toolkit auto-sync (step 2d2) writes are generated, so a docs-only change that only gained them is still docs-only (2026-11-29, Lenovo lead)
  _DOCS_RE='(\.mdc?$|^docs/|/docs/|^content/library/|/content/library/|^[A-Z0-9][A-Z0-9_]*_MASTER_SPRINT\.csv$|^sprints/(machines|archive)/[^/]*\.csv$|^scripts/afx-guard/modules\.json$|^scripts/afx-guard/registry/toolkit-index\.json$|^\.github/dependabot\.ya?ml$)'
  echo "$CHANGED" | grep -Evq "$_DOCS_RE" && die 4 "--gate-docs-only but non-doc files changed: $(echo "$CHANGED" | grep -Ev "$_DOCS_RE" | head -3 | tr '\n' ' ')"
  GATE_DESC="docs-only change (no code gate): git diff --check + JSON parse of changed content/library json"
  ( git diff --check "origin/$BASE...HEAD"; _JRC=$?
    for _jf in $(echo "$CHANGED" | grep -E '(^|/)content/library/.*\.json$'); do
      [ -f "$_jf" ] || continue
      node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' "$_jf" || { echo "invalid JSON: $_jf"; _JRC=1; }
    done
    exit $_JRC ) > "$GATE_LOG" 2>&1; GRC=$?
elif [ "$LIGHT" = 1 ]; then
  # LIGHT GATE (config-only): every changed path is on the allowlist. Cheap checks only; the full row does not run.
  _NFILES=$(printf '%s\n' "$CHANGED" | grep -c .)
  GATE_DESC="light gate (config-only): git diff --check + JSON/TOML parse of ${_NFILES} allowlisted file(s); the full main-gates row did not run"
  say "light gate (config-only): all ${_NFILES} changed path(s) are on the allowlist ($_LGP); full gate skipped (--full-gate forces it)"
  afx_light_gate > "$GATE_LOG" 2>&1; GRC=$?
elif [ -n "${AFX_LAND_REUSE_GATE:-}" ] && [ "${AFX_LAND_FULL_RERUN:-0}" != 1 ]; then
  # origin/<base> moved while a PASSING gate was running, and the moved files are disjoint from this change (see the re-exec block
  # below for the rule). Re-running the same gate proves nothing new, so it is not re-run; the PR evidence says so.
  GATE_DESC="$GATE (reused from the previous pass: ${AFX_LAND_REUSE_GATE})"
  say "gate not re-run: ${AFX_LAND_REUSE_GATE}. Set AFX_LAND_FULL_RERUN=1 to force a full re-run."
  echo "gate reused" > "$GATE_LOG"; GRC=0
else
  GATE_DESC="$GATE"
  [ "$GATE_DEFAULTED" = 1 ] && GATE_DESC="$GATE (default: the repo's only main-gates.txt row)"
  [ "$GATE_DEFAULTED" = 3 ] && GATE_DESC="$GATE (default gate: the repo's only main-gates.txt row runs locally after the push, see below)"
  [ "$GATE_DEFAULTED" = 2 ] && GATE_DESC="$GATE (default gate: the repo's only main-gates.txt row runs on its Replit host after the push, see below)"
  afx_hb_start "gate" "$GATE_LOG"; afx_stage "gate running" "$GATE_LOG"
  if [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
    say "running the gate through afx-gate-run.sh (slot-locked)"
    AFX_GATE_VERBOSE=1 "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "land-$BRANCH" -- bash -o pipefail -c "$GATE" > "$GATE_LOG" 2>&1; GRC=$?
  else
    say "running the gate (afx-gate-run.sh not found next to this script)"
    bash -o pipefail -c "$GATE" > "$GATE_LOG" 2>&1; GRC=$?
  fi
  afx_hb_stop
fi
# 255 (ssh/remote transport), 97 (afx-remote-gate: no GATE_EXIT marker) and 143 (the gate process was TERMed from outside: Replit killed it
# under memory pressure, 2026-11-08 hub accent landing: tests 1109 pass, 0 fail, then "no GATE_EXIT marker") are INFRASTRUCTURE failures, not
# test results: say so and retry once before STOP (2026-10-15: long Replit rows came back 255 although the same gate passed when run directly).
_gate_memnote() {  # print the gate's own low-memory / kill notes so the cause is in the landing log, not only in the gate log
  grep -E 'GATE_NOTE low memory|GATE_OVERLOADED|GATE_CMD_TIMEOUT|no GATE_EXIT marker|Killed|out of memory' "$GATE_LOG" 2>/dev/null | tail -n 4 | sed 's/^/    memory note: /'
}
if [ "$DOCS_ONLY" = 0 ] && [ "$LIGHT" = 0 ] && { [ "$GRC" -eq 255 ] || [ "$GRC" -eq 97 ] || [ "$GRC" -eq 143 ]; }; then
  say "gate exit $GRC = infrastructure (ssh/remote transport or the gate was killed from outside), not a test failure: retrying once"
  _gate_memnote
  say "memory hint: afx-remote-ops.sh <VENTURE> procs   # top RSS on the repl; the gate only ever stops processes it started itself"
  if [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
    AFX_GATE_VERBOSE=1 "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "land-$BRANCH" -- bash -o pipefail -c "$GATE" > "$GATE_LOG" 2>&1; GRC=$?
  else bash -o pipefail -c "$GATE" > "$GATE_LOG" 2>&1; GRC=$?; fi
  GATE_DESC="$GATE (first attempt exit 255/97/143 = infrastructure, retried once)"
fi
tail -n 12 "$GATE_LOG" | sed 's/^/    | /'
if [ "$GRC" -ne 0 ]; then
  if [ "$GRC" -eq 255 ] || [ "$GRC" -eq 97 ] || [ "$GRC" -eq 98 ] || [ "$GRC" -eq 143 ]; then _gate_memnote; die 4 "gate exited $GRC twice: that is infrastructure (ssh/remote transport lost, or the repl killed the gate under memory pressure), not a test failure. Re-run the landing; check the repl with afx-remote-ops.sh <VENTURE> status and procs. Nothing was pushed or merged."; fi
  die 4 "gate exited $GRC. Nothing was pushed or merged."
fi
# MAC-1124-013 (owner 2026-11-24): a landing should tick off the backlog item it finishes. Notice only, never a stop: when the repo keeps a
# BACKLOG.md and this branch did not change it, remind the author to move the finished item to Done in this same PR.
if [ -f "$ROOT/BACKLOG.md" ] && ! git -C "$ROOT" diff --quiet "origin/${BASE:-main}...HEAD" -- BACKLOG.md 2>/dev/null; then :; elif [ -f "$ROOT/BACKLOG.md" ]; then
  say "notice: this repo keeps BACKLOG.md and this branch does not change it; if this change finishes a backlog item, move it to Done (with the sprint id) in this PR"
fi
# MAC-1124-008: when the row runs after the push, the pre-push gate is only `git diff --check`; say so, or "gate EXIT: 0" reads as "the tests passed".
case "${GATE_DEFAULTED:-}" in
  2|3) say "gate EXIT: 0 (pre-push check only: git diff --check; the repo's full main-gates row has NOT run yet, it runs after the push)" ;;
  *) say "gate EXIT: 0" ;;
esac

# Scoped rows (owner 2026-11-03: "Correct the rules so they work in our favor"): a change that touches ONLY a path listed for this repo in
# scoped-gates.txt (plus docs/**, *.md) cannot affect the repo's full main-gates row, so the row is skipped and the caller's own --gate
# (which must be a real gate for that path) is the gate. Fail closed: any other changed path, a renamed path outside the scope, a missing
# or unreadable list, or --full-gate keeps the full row. main stays protected: step 7b still runs the FULL row against the merged main.
afx_scoped_skip() {  # prints the matching scope prefix and returns 0 only when every changed path is in scope or docs
  local sg="${AFX_SCOPED_GATES:-$_AFX_LAND_DIR/scoped-gates.txt}" repo="${SLUG##*/}" files f scopes hit
  [ -f "$sg" ] && [ "$FULL_GATE" = 0 ] && [ -z "${AFX_LAND_FULL_GATE:-}" ] || return 1
  scopes=$(awk -F'|' -v r="$repo" '$1==r && $2!="" {print $2}' "$sg")
  [ -n "$scopes" ] || return 1
  files=$(git diff --name-only "origin/$BASE...HEAD" 2>/dev/null) || return 1
  [ -n "$files" ] || return 1
  hit=""
  while IFS= read -r f; do
    case "$f" in *[!A-Za-z0-9._/@+-]*|/*|*..*) return 1;; esac
    case "$f" in *.md|docs/*) continue;; esac
    # a manifest or lockfile can turn a scoped dir into a workspace package or change the dependency graph: never scoped
    case "${f##*/}" in package.json|pnpm-lock.yaml|pnpm-workspace.yaml|package-lock.json|yarn.lock|.npmrc) return 1;; esac
    local in=0 sc
    while IFS= read -r sc; do case "$f" in "$sc"*) in=1; hit="$sc"; break;; esac; done <<SCOPES
$scopes
SCOPES
    [ "$in" = 1 ] || return 1
  done <<SFILES
$files
SFILES
  [ -n "$hit" ] || return 1
  echo "$hit"
}

afx_ensure_node_modules() {  # afx_ensure_node_modules <what the install is for>: frozen install in a fresh worktree (shared by the ratchet and the local main-gates row)
  if [ ! -d "$ROOT/node_modules" ]; then
    INST=""
    if [ -f "$ROOT/pnpm-lock.yaml" ]; then INST="env CI=true pnpm install --frozen-lockfile --silent"
    elif [ -f "$ROOT/package-lock.json" ]; then
      INST="npm ci --silent --no-audit --no-fund"
      # Lockfiles written on Replit resolve every package through its private mirror
      # (http://package-firewall.replit.local/npm/<pkg>), which does not resolve off Replit. Install from a temporary
      # copy that points at the public registry; the tracked lockfile is restored right after (same packages, same
      # versions, same integrity hashes).
      if grep -q 'package-firewall\.replit\.local/npm/' "$ROOT/package-lock.json"; then
        INST="cp package-lock.json .package-lock.afx-orig && sed -i.bak 's#http://package-firewall.replit.local/npm/#https://registry.npmjs.org/#g' package-lock.json && rm -f package-lock.json.bak; npm ci --silent --no-audit --no-fund; r=\$?; mv -f .package-lock.afx-orig package-lock.json; exit \$r"
      fi
    fi
    # MAC-1124-018 (owner 2026-11-24: "the queue is restricting us and was improperly designed"): every landing used to reinstall the same
    # packages from nothing into a fresh worktree, holding a heavy slot for minutes. A per-repo cache keyed by the lockfile hash is cloned in
    # copy-on-write (APFS `cp -c`, near instant, no extra disk) and the install then only finishes links offline. Any failure falls back to the
    # full install. AFX_LAND_NM_CACHE=0 turns the cache off.
    _NMC=""; _NMC_HIT=0
    if [ "${AFX_LAND_NM_CACHE:-1}" = 1 ] && [ -f "$ROOT/pnpm-lock.yaml" ] && [ "$(uname -s 2>/dev/null)" = Darwin ]; then
      _nmroot="${AFX_LAND_NM_CACHE_DIR:-$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")/../.caches/node-modules}"
      _nmkey="$(basename "$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")")-$(shasum "$ROOT/pnpm-lock.yaml" 2>/dev/null | cut -c1-12)"
      _NMC="$_nmroot/$_nmkey"
      if [ -d "$_NMC/node_modules" ] && cp -cR "$_NMC/node_modules" "$ROOT/node_modules" 2>/dev/null; then
        _NMC_HIT=1; INST="env CI=true pnpm install --frozen-lockfile --offline --silent"
        say "node_modules cloned from the package cache ($_nmkey, copy-on-write); finishing links offline"
      fi
    fi
    if [ -n "$INST" ]; then
      say "no node_modules in this worktree: installing before $1 ($INST). This install is expected: the ratchet type-checks and tests this branch on this machine; do not stop it (MAC-1124-011)"
      if [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
        "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "install-$BRANCH" -- bash -c "cd '$ROOT' && nice -n 10 $INST" > "$GATE_LOG.install" 2>&1; IRC=$?
      else
        (cd "$ROOT" && nice -n 10 bash -c "$INST") > "$GATE_LOG.install" 2>&1; IRC=$?
      fi
      if [ "$IRC" -ne 0 ] && [ "$_NMC_HIT" = 1 ]; then   # cached tree did not fit: drop it and do the full install once
        say "package cache did not fit ($_nmkey, exit $IRC): full install instead"
        rm -rf "$ROOT/node_modules"; INST="env CI=true pnpm install --frozen-lockfile --silent"; _NMC_HIT=0
        if [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
          "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "install-$BRANCH" -- bash -c "cd '$ROOT' && nice -n 10 $INST" > "$GATE_LOG.install" 2>&1; IRC=$?
        else (cd "$ROOT" && nice -n 10 bash -c "$INST") > "$GATE_LOG.install" 2>&1; IRC=$?; fi
      fi
      [ "$IRC" -ne 0 ] && { tail -n 8 "$GATE_LOG.install" | sed 's/^/    | /'; rm -f "$GATE_LOG.install"; die 4 "install before $1 failed (exit $IRC). Nothing was pushed or merged."; }
      rm -f "$GATE_LOG.install"
      # Fill the cache after a full install (never overwrite an existing entry; a partial copy is never left behind).
      if [ -n "$_NMC" ] && [ "$_NMC_HIT" = 0 ] && [ ! -d "$_NMC/node_modules" ] && mkdir -p "$_NMC.tmp.$$" 2>/dev/null; then
        if cp -cR "$ROOT/node_modules" "$_NMC.tmp.$$/node_modules" 2>/dev/null && mv "$_NMC.tmp.$$" "$_NMC" 2>/dev/null; then say "package cache filled ($_nmkey)"; else rm -rf "$_NMC.tmp.$$"; fi
      fi
    fi
  fi
}
# 3b optional error ratchet: only when the repo carries a baseline file (repos without one are unaffected)
RATCHET_FILE="$ROOT/.afx/ratchet-baseline.json"; RATCHET_EV=""
[ "$NO_RATCHET" = 1 ] && [ -f "$RATCHET_FILE" ] && RATCHET_EV="SKIPPED by --no-ratchet (visible to reviewers)"
# The ratchet re-runs the repo's typecheck and tests, which needs node_modules. A change made ONLY of guard tooling
# (scripts/afx-guard/**) and docs is covered by the guard's own test suites in --gate and cannot move the app's numbers, so the
# ratchet is skipped for exactly that case and the PR says so. Any other file, of any type, keeps the ratchet.
if [ "$LIGHT" = 1 ] && [ "$NO_RATCHET" = 0 ] && [ -f "$RATCHET_FILE" ]; then NO_RATCHET=1; RATCHET_EV="SKIPPED automatically: light gate (config-only), no source changed"; fi
# Scoped change (2026-11-03, Lenovo Android lead): a standalone Gradle/Xcode dir listed in scoped-gates.txt cannot change any TypeScript error or test count,
# so the ratchet is skipped like the main row. Fail closed: the skip needs python3 to read the baseline, and no changed path may sit inside any baseline scope.
if [ "$DOCS_ONLY" = 0 ] && [ "$NO_RATCHET" = 0 ] && [ -f "$RATCHET_FILE" ] && RSH=$(afx_scoped_skip) && command -v python3 >/dev/null 2>&1; then
  # A baseline scope whose dir is the repo root (e.g. a scope "libs" with dir ".") would otherwise count EVERY path as inside it and the skip could
  # never fire. A path under a prefix this repo declares standalone in scoped-gates.txt, or a *.md / docs/* file (the same docs the main-row
  # skip already ignores), is not inside a root scope; any path inside a non-root scope dir still keeps the ratchet.
  SCOPED_PFX=$(awk -F'|' -v r="${SLUG##*/}" '$1==r && $2!="" {print $2}' "${AFX_SCOPED_GATES:-$_AFX_LAND_DIR/scoped-gates.txt}" 2>/dev/null)
  if git diff --name-only "origin/$BASE...HEAD" 2>/dev/null | python3 -c 'import json,sys
S=json.load(open(sys.argv[1], encoding="utf-8-sig")).get("scopes",{})
pf=[p for p in sys.argv[2].split("\n") if p]
xs=[x for k,v in S.items() for x in (k,(v or {}).get("dir","."))]
fs=[f.strip() for f in sys.stdin]
def exempt(f): return f.endswith(".md") or f.startswith("docs/") or any(f.startswith(p) for p in pf)
def inside(f,x): return f==x or f.startswith(x.rstrip("/")+"/")
sys.exit(1 if any((not exempt(f)) if x in (".","") else inside(f,x) for f in fs for x in xs) else 0)' "$RATCHET_FILE" "$SCOPED_PFX"; then
    NO_RATCHET=1; RATCHET_EV="SKIPPED automatically: scoped change (only ${RSH}** and docs changed, none inside a ratchet scope); post-merge verification still runs"
    say "ratchet skipped: scoped change (only ${RSH}** + docs, outside every ratchet scope)"
  fi
fi
if [ "$NO_RATCHET" = 0 ] && [ -f "$RATCHET_FILE" ]; then
  RATCHET_ALL=$(git diff --name-only "origin/$BASE...HEAD" 2>/dev/null | grep -c .)
  RATCHET_HITS=$(git diff --name-only "origin/$BASE...HEAD" 2>/dev/null | grep -vcE '^scripts/afx-guard/|^docs/|\.mdc?$')
  if [ "${RATCHET_ALL:-0}" -gt 0 ] && [ "${RATCHET_HITS:-1}" = 0 ]; then NO_RATCHET=1; RATCHET_EV="SKIPPED automatically: every changed file is guard tooling (scripts/afx-guard), docs or rendered rules files (.md/.mdc)"; say "ratchet skipped: only guard tooling and docs changed"; fi
fi
# A machine that cannot install dependencies (machine.conf heavy_local=none, e.g. the retired 8 GB Mac) cannot run the ratchet locally.
# It runs it on the venture's Replit workspace instead, after the push (step 4c), through the same disposable gate worktree as the
# main-gates row. AFX_RATCHET_REMOTE=1 forces that anywhere; AFX_RATCHET_REMOTE=0 forces the local run. This is not --no-ratchet:
# the ratchet still runs, only elsewhere, and a failure there stops the landing the same way.
RATCHET_DEFER=0
if [ "$DOCS_ONLY" = 0 ] && [ "$NO_RATCHET" = 0 ] && [ -f "$RATCHET_FILE" ]; then
  RMC="${AFX_MACHINE_CONF:-$_AFX_LAND_DIR/machine.conf}"; [ -f "$RMC" ] || RMC="$HOME/.claude/hooks/afx-guard/machine.conf"
  RHL=$(sed -n 's/^heavy_local=//p' "$RMC" 2>/dev/null | head -1 | tr -d '\r')
  # Windows never runs a native `pnpm install` (the rules forbid it: it corrupted a disk once and stopped the afx-legal landing 2026-11-30, LNV-1130-12),
  # so on Windows (uname MINGW/MSYS/CYGWIN, or machine.conf registry=*windows*; AFX_RATCHET_WINDOWS=1|0 overrides) the ratchet defaults to Replit like AFX_RATCHET_REMOTE=1.
  RWIN="${AFX_RATCHET_WINDOWS:-}"
  if [ -z "$RWIN" ]; then
    RWIN=0
    case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) RWIN=1;; esac
    sed -n 's/^registry=//p' "$RMC" 2>/dev/null | head -1 | tr -d '
' | grep -qi windows && RWIN=1
  fi
  if [ "${AFX_RATCHET_REMOTE:-}" = 1 ] || { [ "$RHL" = none ] && [ "${AFX_RATCHET_REMOTE:-}" != 0 ]; } || { [ "$RWIN" = 1 ] && [ "${AFX_RATCHET_REMOTE:-}" != 0 ]; }; then
    RATCHET_DEFER=1; say "ratchet: this machine does not install dependencies (heavy_local=${RHL:-unset}, windows=$RWIN, AFX_RATCHET_REMOTE=${AFX_RATCHET_REMOTE:-unset}): it will run on Replit after the push"
  fi
fi
if [ "$DOCS_ONLY" = 0 ] && [ "$NO_RATCHET" = 0 ] && [ -f "$RATCHET_FILE" ] && [ -x "$_AFX_LAND_DIR/afx-ratchet.sh" ] && [ "$RATCHET_DEFER" = 0 ]; then
  say "ratchet baseline found: checking for regressions"; afx_stage ratchet "$GATE_LOG.ratchet"
  RL=""; [ "$DRY" = 0 ] && RL="--lower"
  # The ratchet runs the repo's own tsc and test runner, so a fresh worktree without node_modules made it crash
  # ("tsc: command not found", exit 4/127) four times on 2026-10-15. Install first, frozen, with the repo's own lockfile.
  afx_ensure_node_modules "the ratchet"
  afx_verify_node_modules "the ratchet"
  # the ratchet re-runs a failing command on origin/<base> in the same environment: what fails there too is pre-existing, not new
  export AFX_RATCHET_BASE_REF="${AFX_RATCHET_BASE_REF:-origin/$BASE}"
  # Git Bash: mktemp gives /tmp/... which bash maps to its own temp dir, but the python ratchet resolves /tmp to C:\tmp, so it wrote the
  # marker elsewhere (its write error is swallowed) and the stale env was reported as a regression. Hand python the Windows form.
  rm -f "$GATE_LOG.ratchet.stale"; _AFX_MK="$GATE_LOG.ratchet.stale"; command -v cygpath >/dev/null 2>&1 && _AFX_MK="$(cygpath -m "$_AFX_MK" 2>/dev/null || echo "$_AFX_MK")"; export AFX_RATCHET_MARKER="$_AFX_MK"
  if [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
    AFX_GATE_VERBOSE=1 "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "ratchet-$BRANCH" -- "$_AFX_LAND_DIR/afx-ratchet.sh" run --baseline "$RATCHET_FILE" $RL > "$GATE_LOG.ratchet" 2>&1; KRC=$?
  else
    "$_AFX_LAND_DIR/afx-ratchet.sh" run --baseline "$RATCHET_FILE" $RL > "$GATE_LOG.ratchet" 2>&1; KRC=$?
  fi
  tail -n 14 "$GATE_LOG.ratchet" | sed 's/^/    | /'
  # stale environment: ONLY when the ratchet exited 4 AND wrote its dedicated marker (exactly "stale <root>") AND the anchored line is in the log.
  # Output of the repo's own tsc/tests can never forge this: it cannot write the marker file.
  if [ "$KRC" -eq 4 ] && [ -f "$GATE_LOG.ratchet.stale" ] && grep -q '^stale ' "$GATE_LOG.ratchet.stale" && grep -q '^afx-ratchet: ratchet environment stale' "$GATE_LOG.ratchet"; then
    _STALE=$(grep -m1 '^afx-ratchet: ratchet environment stale' "$GATE_LOG.ratchet" | sed 's/^afx-ratchet: //'); rm -f "$GATE_LOG.ratchet" "$GATE_LOG.ratchet.stale"
    die 4 "$_STALE. An environment problem, not a regression. Nothing was pushed or merged."
  fi
  rm -f "$GATE_LOG.ratchet.stale"
  [ "$KRC" -ne 0 ] && { [ -f "$_AFX_LAND_DIR/afx-ratchet-summary.sh" ] && bash "$_AFX_LAND_DIR/afx-ratchet-summary.sh" "$GATE_LOG.ratchet" 2>/dev/null | sed 's/^/    | /' >&2; rm -f "$GATE_LOG.ratchet"; { [ "$KRC" -eq 6 ] && die 4 "error ratchet could not install a scope's dependencies (exit 6; see RATCHET: INSTALL FAILED above): an environment problem, not a regression. Nothing was pushed or merged."; die 4 "error ratchet exited $KRC: a new typecheck error or failing test (or a crashed command). Nothing was pushed or merged."; }; }
  RATCHET_EV=$(grep -E '^(tsc|tests) |^RATCHET' "$GATE_LOG.ratchet" | head -8)
  if [ "$DRY" = 0 ] && [ -n "$(git status --porcelain -- .afx/ratchet-baseline.json 2>/dev/null)" ]; then
    git add .afx/ratchet-baseline.json && git commit -q -m "ratchet: lower the error baseline (burn-down locked in by afx-land.sh)" && say "ratchet baseline lowered and committed"
  fi
  rm -f "$GATE_LOG.ratchet"
fi

# 3c main stays green (owner rule 2026-10-13): when afx-main-health.sh recorded that THIS repo's current main fails its full gate,
# only the fix may land. Mark it with --fixes-main; the PR Evidence says so. A record for an older main commit does not block.
# Exception: a repo with an error-ratchet baseline (.afx/ratchet-baseline.json) is in a burn-down. Its ratchet (step 3b) already
# refuses any change that adds an error or a failing test, so ordinary work may continue while main is red, and main only improves.
if [ "$FIXES_MAIN" = 0 ] && [ ! -f "$ROOT/.afx/ratchet-baseline.json" ] && [ -x "$_AFX_LAND_DIR/afx-main-health.sh" ] && [ -n "$SLUG" ]; then
  MAIN_SHA=$(git rev-parse "origin/$BASE" 2>/dev/null)
  if [ -n "$MAIN_SHA" ] && "$_AFX_LAND_DIR/afx-main-health.sh" --is-red "${SLUG##*/}" "$MAIN_SHA" >/dev/null 2>&1; then
    die 5 "main of ${SLUG##*/} fails its full gate (afx-main-health.sh --status). Owner rule: main stays green, so only the fix lands now. If this branch IS that fix, re-run with --fixes-main; otherwise land the fix first. Nothing was pushed or merged."
  fi
fi

# 3d platform evidence (rule N7, owner 2026-11-19; afx-template #504 landed regenerated Compose code with no Android build and the Lenovo fixed a test in #508):
# generated or platform code (Kotlin/Gradle, Swift/Xcode, generated TypeScript; registry/platform-evidence.json plus the repo's own .afx/platform-evidence.json)
# merges only with that platform's build or test EXIT 0 in the Evidence, from a machine allowed to run it (fleet.json devices[].platforms). The evidence is the
# --gate command with its exit code plus the lines of --body-file. The only escape is a body line "platform-evidence: deferred-to <machine> <branch>": then this
# machine stops and that machine lands it. Docs-only landings are exempt (they cannot touch platform code).
if [ "$DOCS_ONLY" != 1 ]; then
  _PE_BIN="${AFX_PLATFORM_EVIDENCE_BIN:-$_AFX_LAND_DIR/afx-platform-evidence.mjs}"
  if [ -f "$_PE_BIN" ]; then
    _PE_EV="$GATE_LOG.platform-ev"; _PE_PATHS="$GATE_LOG.platform-paths"
    { [ -n "$BODY_FILE" ] && [ -f "$BODY_FILE" ] && cat "$BODY_FILE"; printf '\n## Evidence\n- gate: %s\n- EXIT: %s\n' "$GATE" "$GRC"; } > "$_PE_EV"
    printf '%s\n' "$CHANGED" > "$_PE_PATHS"
    _PE_OUT=$(node "$_PE_BIN" --paths-file "$_PE_PATHS" --evidence-file "$_PE_EV" --repo-root "$ROOT" 2>&1); _PE_RC=$?
    rm -f "$_PE_EV" "$_PE_PATHS"
    case "$_PE_RC" in
      0) say "$_PE_OUT";;
      3) printf '%s\n' "$_PE_OUT" >&2; die 5 "platform code changed and the build evidence is deferred (rule N7): push the branch and let the named machine land it with the evidence. Nothing was pushed or merged.";;
      *) printf '%s\n' "$_PE_OUT" >&2; die 5 "platform code changed without that platform's build/test EXIT 0 (rule N7: generated or platform code merges only with the build evidence, from a machine allowed to run it). Run the required command above on an allowed machine and give its EXIT one of three ways: in --gate; or in the PR body under a heading named exactly '## Evidence' or '## Verification' (the body comes from --body-file, AFX_LAND_BODY_FILE, or <checkout>/.claude/scratch/land-body.md); or add 'platform-evidence: deferred-to <machine> <branch>' to the body. Lines under any other heading are not read. Nothing was pushed or merged.";;
    esac
  fi
fi

# 4 push
HEAD_SHA=$(git rev-parse HEAD)
if [ "$DRY" = 1 ]; then say "dry run: would push $BRANCH ($HEAD_SHA), open/update the PR, check the rules and merge."; fi
if [ "$DRY" = 0 ]; then
  git push -q -u origin HEAD 2>/dev/null || die 6 "push rejected (someone pushed this branch first?). Not forcing."
fi

# Remote gate class (2026-10-28, docs/ops/AFX_GATE_QUEUEING.md "Proposal for LANE 1"): the light lane (no install, its own lock, so it does
# not queue behind another lane's long gate) only when it is provably safe. Fail closed: every changed path (renames counted both ways) must be
# docs/**, *.md or scripts/**/*.sh and not code under docs/, and the row command must not need dependencies. A caller's AFX_GATE_CLASS wins.
afx_remote_gate_class() {  # afx_remote_gate_class "<row command>" -> prints light|heavy
  local cmd="$1" files f
  [ -n "${AFX_GATE_CLASS:-}" ] && { echo "$AFX_GATE_CLASS"; return; }
  printf '%s' "$cmd" | grep -Eqi 'pnpm|npm|npx|yarn|corepack|tsc|vitest|jest|node_modules|bun ' && { echo heavy; return; }
  files=$(git diff --no-renames --name-only "origin/$BASE...HEAD" 2>/dev/null) || { echo heavy; return; }
  [ -n "$files" ] || { echo heavy; return; }
  while IFS= read -r f; do
    case "$f" in
      *[!A-Za-z0-9._/@+-]*|/*|*..*) echo heavy; return;;
      *lock*|*.env|.env*|*/.env*|*.pem|*.key|*secret*) echo heavy; return;;
      docs/*.ts|docs/*.tsx|docs/*.js|docs/*.jsx|docs/*.mjs|docs/*.cjs|docs/*.py) echo heavy; return;;
      docs/*|*.md|scripts/*.sh) ;;
      *) echo heavy; return;;
    esac
  done <<LIGHTFILES
$files
LIGHTFILES
  echo light
}

# 4b the repo's main-gates.txt row is the MINIMUM gate (2026-10-15: a PR passed typecheck only while main-health also runs the
# api-server tests, and main went red). When --gate does not contain the row command, run the row command too: on the venture's Replit
# workspace through afx-remote-gate.sh (it tests the pushed branch, hence after the push), or locally for a repo without a host.
MAIN_ROW_EV=""
if [ "$LIGHT" = 1 ]; then MAIN_ROW_EV="main-gates.txt row skipped: light gate (config-only)"
elif [ "$DOCS_ONLY" = 0 ] && [ -z "${AFX_LAND_NO_MAIN_ROW:-}" ] && SCOPE_HIT=$(afx_scoped_skip); then
  MAIN_ROW_EV="main-gates.txt row skipped: scoped change (only ${SCOPE_HIT}** and docs changed, listed in scoped-gates.txt); the caller's --gate ran; post-merge verification still runs the full row"
  say "scoped change: only ${SCOPE_HIT}** (+ docs) changed; the full main-gates row is skipped (--full-gate forces it; the full row still runs post-merge)"
elif [ "$DOCS_ONLY" = 0 ] && [ -z "${AFX_LAND_NO_MAIN_ROW:-}" ] && [ "$GATE_DEFAULTED" = 0 ] && [ "$FULL_GATE" = 0 ] && [ -z "${AFX_LAND_FULL_GATE:-}" ] \
     && [ "${AFX_LAND_TARGETED:-1}" != 0 ] && case " ${AFX_LAND_TARGETED_REPOS:-afx-hub} " in *" ${SLUG##*/} "*) true;; *) false;; esac; then
  # Targeted landing (owner 2026-11-29: "These damn landings are taking way too long" ... "Do 1-3"): in a listed repo, the caller's
  # --gate (the targeted checks for the change, already EXIT 0 above) is the merge gate; the full main-gates row does not run before the
  # merge. The full row runs on main nightly (afx-main-health-timer.sh, R75) and a RED main stops every landing but the fix.
  # --full-gate, AFX_LAND_FULL_GATE=1 or AFX_LAND_TARGETED=0 restore the pre-merge row.
  MAIN_ROW_EV="main-gates.txt row not run before the merge: targeted landing (the caller's --gate ran and exited 0; the full row runs on main nightly, R75 amended 2026-11-29); --full-gate forces it"
  say "targeted landing: your --gate passed, so the full main-gates row is not run before the merge (it runs on main nightly); --full-gate forces it"
elif [ "$DOCS_ONLY" = 0 ] && [ -z "${AFX_LAND_NO_MAIN_ROW:-}" ] && [ "$ROW_HANDOFF" = 1 ] && [ "$DRY" = 0 ] && [ -f "${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}" ] && awk -F'|' -v r="${SLUG##*/}" '$1==r{f=1} END{exit !f}' "${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"; then
  # profile gateHost runner/none: the branch is pushed (step 4); the lead machine runs the row and merges. Nothing is merged here.
  afx_final stopped 9 "HANDOFF: profile ${PROF_SRC} gateHost=${ROW_HOST}; branch ${BRANCH} pushed; the lead machine gates and merges it"
  echo "afx-land: HANDOFF (9): this machine's profile (${PROF_SRC}) has gateHost=${ROW_HOST}, so it never runs the main-gates row. Branch ${BRANCH} is pushed to origin."
  echo "afx-land: the lead machine lands it in its single clone (no worktree): run scripts/afx-guard/afx-start.sh <topic> there (it checks out the pushed ${BRANCH} when it is on origin, else cut a new wip/ branch), then scripts/afx-guard/afx-land.sh; on an 8 GB-type machine set AFX_LAND_ROW_REMOTE=1 and land here instead"
  echo "afx-land: see afx-land.sh --explain-profile; docs/ops/MACHINE_PROFILES.md. (Runner automation that gates a pushed branch by itself is not built yet: the lead runs the command above.)"
  afx_status_close; trap - EXIT; exit 9
elif [ "$DOCS_ONLY" = 0 ] && [ -z "${AFX_LAND_NO_MAIN_ROW:-}" ]; then
  MG_FILE="${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"
  MG_ROW=$([ -f "$MG_FILE" ] && awk -F'|' -v r="${SLUG##*/}" '$1==r{print; exit}' "$MG_FILE")
  if [ -n "$MG_ROW" ]; then
    MG_VENTURE=$(printf '%s' "$MG_ROW" | cut -d'|' -f2); MG_CMD=$(printf '%s' "$MG_ROW" | cut -d'|' -f3-)
    # area-split rows (gate-areas.txt, afx-gate-areas.sh): only the touched areas' steps + the always steps; any doubt, a carve-out path, --full-gate or AFX_LAND_FULL_GATE=1 => the FULL row. Post-merge (7b) always runs the full row.
    MG_NARROW_EV=""; if [ "$FULL_GATE" = 0 ] && [ -z "${AFX_LAND_FULL_GATE:-}" ] && [ -f "$_AFX_LAND_DIR/afx-gate-areas.sh" ]; then MG_NOTE="$GATE_LOG.areas"; rm -f "$MG_NOTE"; MG_AREA=$(AFX_GATE_AREAS_NOTE_FILE="$MG_NOTE" bash "$_AFX_LAND_DIR/afx-gate-areas.sh" --repo "${SLUG##*/}" --base "origin/$BASE" --main-gates "$MG_FILE") && [ -n "$MG_AREA" ] && [ "$MG_AREA" != "$MG_CMD" ] && [ -s "$MG_NOTE" ] && { MG_NARROW_EV=" $(cat "$MG_NOTE")"; MG_CMD="$MG_AREA"; }; rm -f "$MG_NOTE"; fi
    case "$GATE" in
      *"$MG_CMD"*) MAIN_ROW_EV="main-gates.txt row for ${SLUG##*/}: already contained in --gate${MG_NARROW_EV}";;
      *)
        say "--gate does not contain the main-gates.txt row for ${SLUG##*/}; running it too:${MG_NARROW_EV} $MG_CMD"
        if [ "$GATE_HOST_LOCAL" = 1 ]; then
          say "main-gates row: gate_host=local for ${SLUG##*/} (gate-hosts.txt): always runs on this machine, never on Replit"
          GN_MISS=$(bash "$_AFX_LAND_DIR/afx-gate-host.sh" check "${SLUG##*/}" 2>/dev/null | tr '\n' ' ')
          [ -z "$GN_MISS" ] || die 10 "GATE_NEEDS_MISSING: ${SLUG##*/} is gate_host=local and its row needs sibling checkout(s) not found on this machine: ${GN_MISS}(looked under the clones root, ${AFX_CLONES_ROOT:-$(afx_platform_clones_root)}). Clone them there (git clone <org>/<name>) or land from a machine that has them. Nothing was merged."
          eval "$(bash "$_AFX_LAND_DIR/afx-gate-host.sh" env "${SLUG##*/}" | sed 's/^/export /')"
        fi
        if [ "$DRY" = 1 ]; then MAIN_ROW_EV="main-gates.txt row for ${SLUG##*/} (dry run: not run):${MG_NARROW_EV} $MG_CMD"
        else
          MG_LOG="$GATE_LOG.row"; afx_hb_start "main-gates row" "$MG_LOG"; afx_stage "gate running" "$MG_LOG"
          if [ "$ROW_LOCAL_EFF" = 1 ] && [ "$MG_VENTURE" != "-" ]; then say "main-gates row: landing policy: running the FULL row on this machine (profile ${PROF_SRC}), not on Replit ($MG_VENTURE); the row is unchanged"; fi
          if [ "$MG_VENTURE" != "-" ] && [ "$ROW_LOCAL_EFF" = 0 ] && [ -x "${AFX_REMOTE_GATE:-$_AFX_LAND_DIR/afx-remote-gate.sh}" ]; then
            MG_TRY=0; MG_INFRA=""; MG_CLASS=$(afx_remote_gate_class "$MG_CMD")
            # row durations feed the queue ETA (median of the last 5 clean heavy rows per repo; afx-land-queue.sh)
            command -v afx_lq_record_duration >/dev/null 2>&1 || { [ -r "$_AFX_LAND_DIR/afx-land-queue.sh" ] && . "$_AFX_LAND_DIR/afx-land-queue.sh"; }
            say "main-gates row: GATE_CLASS $MG_CLASS (light = docs/scripts only and the row needs no install; AFX_GATE_CLASS overrides)"
            while :; do
              MG_TRY=$((MG_TRY+1)); MG_T0=$(date +%s)
              ( cd "$ROOT" || exit 99; AFX_GATE_CLASS="$MG_CLASS" AFX_GATE_INCLUDE_DOCS="${AFX_GATE_INCLUDE_DOCS:-1}" bash "${AFX_REMOTE_GATE:-$_AFX_LAND_DIR/afx-remote-gate.sh}" "$MG_VENTURE" "$BRANCH" "export CI=true && $MG_CMD" ) > "$MG_LOG" 2>&1; MGRC=$?; MG_WHERE="on Replit ($MG_VENTURE), GATE_CLASS $MG_CLASS"
              [ "$MG_CLASS" = heavy ] && command -v afx_lq_record_duration >/dev/null 2>&1 && afx_lq_record_duration "${SLUG##*/}" "$(( $(date +%s) - MG_T0 ))" "$MGRC"
              if { [ "$MGRC" -eq 255 ] || [ "$MGRC" -eq 97 ] || [ "$MGRC" -eq 143 ]; } && [ "$MG_TRY" -lt 2 ]; then
                say "main-gates row exit $MGRC = infrastructure (ssh/remote transport lost, or the repl killed the gate: 143 / no GATE_EXIT marker), not a test failure: retrying once"
                grep -E 'GATE_NOTE low memory|GATE_OVERLOADED|GATE_CMD_TIMEOUT|no GATE_EXIT marker' "$MG_LOG" 2>/dev/null | tail -n 4 | sed 's/^/    memory note: /'
                say "memory hint: afx-remote-ops.sh $MG_VENTURE procs   # top RSS on the repl (chromium and dev servers); the gate only stops processes it started itself"
                MG_INFRA=" (first attempt exit $MGRC = infrastructure, retried once)"; continue
              fi
              break
            done
            { [ "$MGRC" -eq 255 ] || [ "$MGRC" -eq 97 ] || [ "$MGRC" -eq 143 ]; } && MG_WHERE="on Replit ($MG_VENTURE), infrastructure failure twice: the transport to the repl was lost or the repl killed the gate, not a test failure"
          else
            # a heavy local row waits for the load to drop, like every gate (afx-capacity.sh)
            [ -f "$_AFX_LAND_DIR/afx-capacity.sh" ] && bash "$_AFX_LAND_DIR/afx-capacity.sh" --load-wait "main-gates row" 2>&1 | sed 's/^/afx-land: /'
            if [ "$MG_VENTURE" != "-" ] && printf '%s' "$MG_CMD" | grep -Eqi 'pnpm|npm|npx|yarn|corepack|tsc|vitest|jest|node_modules|bun '; then afx_ensure_node_modules "the main-gates row"; afx_verify_node_modules "the main-gates row"; fi
            if [ "$MG_VENTURE" != "-" ] && [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
              # local gates are bounded by free memory through the slot lock: at most the profile maxLocalGates (auto = afx-capacity.sh slots; AFX_LAND_LOCAL_GATES overrides) landing rows at once; the rest queue HERE
              say "main-gates row: local, slot-locked (max ${ROW_MAXLOCAL} concurrent landing rows on this machine)"
              AFX_GATE_SLOTS="$ROW_MAXLOCAL" AFX_GATE_VERBOSE=1 "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "row-$BRANCH" -- bash -o pipefail -c "export CI=true; $MG_CMD" > "$MG_LOG" 2>&1; MGRC=$?; MG_WHERE="locally"
            else
              ( cd "$ROOT" || exit 99; bash -o pipefail -c "$MG_CMD" ) > "$MG_LOG" 2>&1; MGRC=$?; MG_WHERE="locally"
            fi
          fi
          afx_hb_stop
          tail -n 8 "$MG_LOG" | sed 's/^/    | /'
          # Keep the FULL row output on failure (2026-11-24: a flaky afx-housing test could not be named because only these 8 tail lines survived):
          # ~/.afx/land-status/<repo>-<branch>.row.log, next to the status json; overwritten by the next failed row of the same branch.
          if [ "$MGRC" -ne 0 ]; then
            MG_KEEP=""
            if [ "$DRY" = 0 ] && mkdir -p "$AFX_LAND_STATUS_DIR" 2>/dev/null; then
              MG_KEEP="$AFX_LAND_STATUS_DIR/$(printf '%s-%s' "${LAND_REPO:-${SLUG##*/}}" "$BRANCH" | tr -c 'A-Za-z0-9._-' '_').row.log"
              cp "$MG_LOG" "$MG_KEEP" 2>/dev/null && say "main-gates row: full output kept at $MG_KEEP" || MG_KEEP=""
            fi
            rm -f "$MG_LOG"; die 4 "the repo's main-gates.txt row failed $MG_WHERE (exit $MGRC): $MG_CMD. That is the minimum gate for ${SLUG##*/}.${MG_KEEP:+ Full output: $MG_KEEP.} The branch is pushed but nothing was merged."
          fi
          case "$MG_WHERE" in "on Replit"*) MG_TAG=" [machine=replit]";; *) MG_TAG="";; esac   # SC6 (b): N7 takes the Replit typecheck as evidence from the virtual machine "replit"
          rm -f "$MG_LOG"; MAIN_ROW_EV="main-gates.txt row for ${SLUG##*/} ran $MG_WHERE, EXIT: 0:${MG_NARROW_EV} $MG_CMD${MG_INFRA:-}${MG_TAG}"
          say "main-gates row EXIT: 0 ($MG_WHERE)"
        fi;;
    esac
  fi
fi

# 4c the error ratchet on Replit, for a machine that cannot install dependencies (decided in 3b). Runs the repo's own ratchet against the
# pushed branch in the disposable gate worktree. A transport failure (255/97) is retried once; a regression stops the landing.
# Skipped entirely when the main-gates row already ran on Replit on the pushed branch and its command includes the typecheck: that run is the same
# install and tsc the ratchet would repeat there (LNV-1130-12). Any other case (row local, row without typecheck, no row) still runs the ratchet.
RATCHET_COVERED=0
if [ "$RATCHET_DEFER" = 1 ] && [ "$DRY" = 0 ]; then
  case "${MG_WHERE:-}" in "on Replit"*) printf '%s' "${MG_CMD:-}" | grep -Eqi 'typecheck|tsc' && [ "${MGRC:-1}" = 0 ] && RATCHET_COVERED=1;; esac
fi
if [ "$RATCHET_COVERED" = 1 ]; then
  RATCHET_EV="SKIPPED automatically: the main-gates row already ran on Replit ($MG_WHERE) with the typecheck, EXIT: 0 ($MG_CMD); this machine does not install dependencies, so the ratchet is not repeated"
  say "ratchet skipped: the Replit main-gates row already covered the typecheck"
elif [ "$RATCHET_DEFER" = 1 ]; then
  afx_stage ratchet
  if [ "$DRY" = 1 ]; then RATCHET_EV="error ratchet (dry run: not run; would run on Replit after the push)"
  else
    RV="${AFX_RATCHET_VENTURE:-}"
    [ -n "$RV" ] || RV=$(awk -F'|' -v r="${SLUG##*/}" '$1==r{print $2; exit}' "${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}" 2>/dev/null)
    RGATE="${AFX_REMOTE_GATE:-$_AFX_LAND_DIR/afx-remote-gate.sh}"
    { [ -n "$RV" ] && [ "$RV" != "-" ] && [ -x "$RGATE" ]; } || die 4 "the error ratchet cannot run here and ${SLUG##*/} has no Replit host in main-gates.txt (set AFX_RATCHET_VENTURE=<venture>), so it cannot run anywhere. The branch is pushed but nothing was merged."
    # A venture repo vendors only part of the guard and has no afx-ratchet.sh: send this checkout's copy with the command (decoded into the
    # disposable gate worktree) instead of failing with "No such file". Repos that carry the script run their own copy as before.
    RR_SH="bash scripts/afx-guard/afx-ratchet.sh"; RR_PRE=""
    if [ ! -f "$ROOT/scripts/afx-guard/afx-ratchet.sh" ] && [ -f "$_AFX_LAND_DIR/afx-ratchet.sh" ]; then
      RR_PRE="mkdir -p .afx-gate-tools && echo '$(base64 < "$_AFX_LAND_DIR/afx-ratchet.sh" | tr -d '\n')' | base64 -d > .afx-gate-tools/afx-ratchet.sh && "
      RR_SH="bash .afx-gate-tools/afx-ratchet.sh"
    fi
    RR_CMD="export CI=true; unset AFX_MCP_EDITION; ${RR_PRE}AFX_RATCHET_BASE_REF=origin/$BASE $RR_SH run --baseline .afx/ratchet-baseline.json"
    # Path-scoped ratchet: a change confined to leaf app directories runs only those baseline scopes (AFX_RATCHET_FULL=1 runs all).
    RR_SCOPES=""
    if [ "${AFX_RATCHET_FULL:-0}" != 1 ] && [ -r "$_AFX_LAND_DIR/afx-land-reuse.sh" ]; then
      . "$_AFX_LAND_DIR/afx-land-reuse.sh"
      RR_SCOPES=$(afx_land_ratchet_scopes "$RATCHET_FILE" "$CHANGED") || RR_SCOPES=""
    fi
    if [ -n "$RR_SCOPES" ]; then
      RR_CMD="export CI=true; unset AFX_MCP_EDITION; export AFX_RATCHET_BASE_REF=origin/$BASE; ${RR_PRE}true"
      for _s in $RR_SCOPES; do RR_CMD="$RR_CMD && $RR_SH run --baseline .afx/ratchet-baseline.json --scope $_s"; done
      say "ratchet scoped to the changed apps: $RR_SCOPES (AFX_RATCHET_FULL=1 runs every scope)"
    fi
    RR_LOG="$GATE_LOG.rratchet"; RR_TRY=0
    while :; do
      RR_TRY=$((RR_TRY+1))
      ( cd "$ROOT" || exit 99; AFX_GATE_INCLUDE_DOCS="${AFX_GATE_INCLUDE_DOCS:-1}" bash "$RGATE" "$RV" "$BRANCH" "$RR_CMD" ) > "$RR_LOG" 2>&1; RRC=$?  # keep docs/ like the main-gates run: tests that read docs/ (a venture master sprint test) passed in the baseline and must not fail here
      if { [ "$RRC" -eq 255 ] || [ "$RRC" -eq 97 ]; } && [ "$RR_TRY" -lt 2 ]; then say "ratchet on Replit exit $RRC = infrastructure (transport lost), not a regression: retrying once"; continue; fi
      break
    done
    tail -n 14 "$RR_LOG" | sed 's/^/    | /'
    if [ "$RRC" -ne 0 ]; then
      { [ "$RRC" -eq 255 ] || [ "$RRC" -eq 97 ]; } && { rm -f "$RR_LOG"; die 4 "error ratchet on Replit ($RV): the transport was lost twice (exit $RRC), which is infrastructure, not a regression. The branch is pushed but nothing was merged; re-run the landing."; }
      rm -f "$RR_LOG"; die 4 "error ratchet on Replit ($RV) exited $RRC: a new typecheck error or failing test (or the ratchet could not run there). The branch is pushed but nothing was merged."
    fi
    RATCHET_EV="ran on Replit ($RV)${RR_SCOPES:+, scoped to $RR_SCOPES (the change touches only those apps)}, baseline not lowered remotely:
$(grep -E '^(tsc|tests) |^RATCHET' "$RR_LOG" | head -8)"
    rm -f "$RR_LOG"; say "ratchet on Replit EXIT: 0 ($RV)"
  fi
fi

# 5 PR + evidence
afx_stage merging
[ -z "$TITLE" ] && TITLE=$(git log -1 --format=%s)
# Run report: when this worktree was started from an Intent Card (AFX Desktop), the card's report goes into the PR body, BEFORE the
# Evidence section (afx-pr-ready.sh reads only what follows the Evidence heading, so a [BLOCKED] line quoting a non-zero EXIT in the
# report is shown to the reviewer in full and cannot be mistaken for a failed gate). No card, no shim, or any error: no section.
RUN_REPORT=""
_INTENT="${AFX_INTENT_BIN:-$(afx_home bin)/afx-intent}"
if [ -x "$_INTENT" ]; then RUN_REPORT=$(afx_platform_timeout 20 "$_INTENT" report 2>/dev/null) || RUN_REPORT=""; fi
{
  [ -n "$BODY_FILE" ] && [ -f "$BODY_FILE" ] && cat "$BODY_FILE" || printf '## Summary\n%s\n' "$(git log --format='- %s' "origin/$BASE..HEAD" | head -20)"
  if [ -n "$RUN_REPORT" ]; then
    printf '\n## Run report (Intent Card)\n'
    printf 'Written by `afx-intent report` from this session'"'"'s Intent Card. [BUILT] means the criterion'"'"'s literal gate exited 0 and the exit was recorded; [PARTIAL] and [BLOCKED] are stated limits, not failures; [OPEN] was never verified.\n\n```text\n%s\n```\n' "$RUN_REPORT"
  fi
  printf '\n## Evidence (written by afx-land.sh)\n'
  printf -- '- base: origin/%s %s%s\n' "$BASE" "$BASE_SHA" "$([ "$MERGED_BASE" = 1 ] && echo ' (merged into this branch before gating)')"
  printf -- '- head: %s\n' "$HEAD_SHA"
  printf -- '- gate: %s\n' "$GATE_DESC"
  printf -- '- EXIT: %s\n' "$GRC"
  [ -n "$MAIN_ROW_EV" ] && printf -- '- %s\n' "$MAIN_ROW_EV"
  [ "$FIXES_MAIN" = 1 ] && printf -- '- main health: this change is marked as the fix for a red main (--fixes-main)\n'
  [ -n "$RATCHET_EV" ] && { case "$RATCHET_EV" in SKIPPED*) printf -- '- error ratchet: %s\n' "$RATCHET_EV";; *) printf -- '- error ratchet (EXIT: 0):\n'; printf '%s\n' "$RATCHET_EV" | sed 's/^/    /';; esac; }
  printf -- '- machine: %s, author: %s\n' "$(afx_platform_os)" "${GIT_AUTHOR_NAME:-$(git config user.name)}"
  printf '\n```\n'; tail -n 12 "$GATE_LOG"; printf '```\n'
  printf '\n%s\n' "Generated with afx-land.sh"
} > "$GATE_LOG.body"
if [ "$DRY" = 1 ]; then say "dry run: PR body would end with the Evidence section above; stopping before any remote write."; exit 0; fi
PRN=$(afx_pr_find "$SLUG" "$BRANCH") || die 6 "could not look up the pull request for $BRANCH (gh and the REST fallback both failed; the error is printed above)"
if [ -z "$PRN" ] || [ "$PRN" = "null" ]; then
  AFX_WIP_CAP_MODE=warn AFX_WIP_EXEMPT="$FIXES_MAIN" afx_pr_wip_check "$SLUG" "$BRANCH" || true   # landing is never refused by the cap (warn only)
  PRN=$(afx_pr_create "$SLUG" "$BASE" "$BRANCH" "$TITLE" "$GATE_LOG.body")
  [ -z "$PRN" ] && die 6 "could not create the pull request (gh and the REST fallback both failed; the error is printed above)"
  say "opened PR #$PRN"
else
  "$GH" api -X PATCH "repos/$SLUG/pulls/$PRN" -F "body=@$GATE_LOG.body" >/dev/null 2>&1 || say "could not refresh the PR body (continuing)"
  say "reusing PR #$PRN"
fi

# 5b sprint v2 (R85, owner 2026-11-29): the lint (afx-sprint-lint.mjs, the shared gate check) runs on the branch before the PR is judged: one active sprint per repo, its view not hand-edited, no Done
# row without proof, no code reading an old sprint path. A repo with no root <KEY>_MASTER_SPRINT.csv yet is skipped (--optional). The row itself is stamped at merge by afx-sprint.sh land (step 7c).
# AFX_LAND_NO_SPRINT_LINT=1 skips it; AFX_LAND_ROW_LOCAL=1 still selects where the GATE row runs and is ignored for sprint rows. A lint FAIL stops the landing (exit 4).
afx_land_sprint_lint() {
  [ -f "$_AFX_LAND_DIR/afx-sprint-lint.mjs" ] && command -v node >/dev/null 2>&1 || return 0
  [ -n "${AFX_LAND_NO_SPRINT_LINT:-}" ] && return 0
  local out; out="$(node "$_AFX_LAND_DIR/afx-sprint-lint.mjs" --repo "$(git rev-parse --show-toplevel)" --optional 2>&1)" || { printf '%s\n' "$out" >&2; die 4 "sprint lint failed (R85): one active sprint per repo, the root <KEY>_MASTER_SPRINT.csv; fix the lines above"; }
  say "$(printf '%s' "$out" | tail -1)"
}
afx_land_sprint_lint

# 6 rules (give GitHub a moment to compute mergeability)
i=0; while [ $i -lt 20 ]; do
  m=$("$GH" api "repos/$SLUG/pulls/$PRN" --jq '.mergeable' 2>/dev/null); [ "$m" = "true" ] || [ "$m" = "false" ] && break; i=$((i+1)); sleep 3
done
PRREADY="${AFX_PR_READY_BIN:-$_AFX_LAND_DIR/afx-pr-ready.sh}"   # AFX_PR_READY_BIN: test seam only
"$PRREADY" --repo "$SLUG" --pr "$PRN" > "$GATE_LOG.rules" 2>&1; RRC=$?
# A PR that changes the readiness rules must also be judged by its OWN new rules (bootstrap gap found 2026-10-08: the PR that made the
# registry a protected path was merged under the old rules). If this branch carries its own copy, it must say READY too.
OWN_RULES="$ROOT/scripts/afx-guard/afx-pr-ready.sh"
if [ -f "$OWN_RULES" ] && ! cmp -s "$OWN_RULES" "$_AFX_LAND_DIR/afx-pr-ready.sh"; then
  AFX_GUARD_DIR="$ROOT/scripts/afx-guard" bash "$OWN_RULES" --repo "$SLUG" --pr "$PRN" > "$GATE_LOG.rules2" 2>&1; RRC2=$?
  if [ "$RRC2" -ne 0 ]; then RRC=$RRC2; echo "(the readiness rules in this branch are stricter than the installed ones:)" >> "$GATE_LOG.rules"; cat "$GATE_LOG.rules2" >> "$GATE_LOG.rules"; fi
  rm -f "$GATE_LOG.rules2"
fi
# Owner approval in the command (2026-10-14): when the run is prefixed with AFX_OWNER_OK="<owner's words>" (the policy hook has
# already checked those words against what the owner typed in the last 24h) and the only thing missing is the owner-ok label,
# add the label, log it to _readiness/OVERRIDES.log and judge the rules again. Without AFX_OWNER_OK nothing changes.
if [ "$RRC" -ne 0 ] && [ -n "${AFX_OWNER_OK:-}" ] && grep -q "label owner-ok needed" "$GATE_LOG.rules"; then
  if "$GH" pr edit "$PRN" -R "$SLUG" --add-label owner-ok >/dev/null 2>&1; then
    say "owner approval given (AFX_OWNER_OK): added the label owner-ok to PR #$PRN"
    OVR="${AFX_READINESS_DIR:-$_AFX_LAND_DIR/../../ops/readiness/_readiness}/OVERRIDES.log"
    [ -d "$(dirname "$OVR")" ] && printf '%s\t%s\towner-ok label via afx-land\t%s#%s\t%s\n' "$(date -u '+%F %H:%M')" "${AFX_SESSION_NAME:-agent}" "$SLUG" "$PRN" "$AFX_OWNER_OK" >> "$OVR"
    "$PRREADY" --repo "$SLUG" --pr "$PRN" > "$GATE_LOG.rules" 2>&1; RRC=$?
  fi
fi
# Standing owner approval (owner 2026-11-16: "You can add the owner-ok labels. I want the process automated so I can be hands off with git
# maintenance."): with owner_ok_auto=1 in machine.conf (env AFX_OWNER_OK_AUTO=1|0 wins), the label is added automatically, but ONLY when
# the owner-ok stop is the sole reason the PR is not ready (the gate already passed to get here) and none of the stop reasons is a secret
# or .env value in the diff or destructive SQL without a snapshot ref. Those two always stop (exit 5): fix the diff. Conflicts, a stale
# base, drafts, missing Evidence and hold labels are separate reasons and are never waived. The label, its reasons and a PR comment are logged.
if [ "$RRC" -ne 0 ] && grep -q "label owner-ok needed" "$GATE_LOG.rules"; then
  OKAUTO="${AFX_OWNER_OK_AUTO:-}"
  if [ -z "$OKAUTO" ]; then
    OKC="${AFX_MACHINE_CONF:-$_AFX_LAND_DIR/machine.conf}"; [ -f "$OKC" ] || OKC="$HOME/.claude/hooks/afx-guard/machine.conf"
    OKAUTO=$(sed -n 's/^owner_ok_auto=//p' "$OKC" 2>/dev/null | head -1 | tr -d '\r ')
  fi
  OKLINE=$(grep -m1 "label owner-ok needed" "$GATE_LOG.rules" | sed 's/^[[:space:]]*//')
  case "$OKLINE" in
    "hard stop, label owner-ok needed: "*) OKONLY=1;;   # first (so only) reason on its line: nothing else is wrong with the PR
    *) OKONLY=0;;
  esac
  if [ "$OKAUTO" = 1 ] && [ "$OKONLY" = 1 ]; then
    OKSTOPS="${OKLINE#hard stop, label owner-ok needed: }"
    if printf '%s' "$OKSTOPS" | grep -qiE 'secret|\.env|destructive SQL|backup reference|snapshot'; then
      say "owner_ok_auto is on but the stop is a secret/.env value or destructive SQL: never waived automatically. Fix the diff (or add a real 'snapshot: archive/<name>' line to the PR body)."
    elif "$GH" pr edit "$PRN" -R "$SLUG" --add-label owner-ok >/dev/null 2>&1; then
      say "owner standing approval 2026-11-16 (owner_ok_auto=1): added the label owner-ok to PR #$PRN"
      OVR="${AFX_READINESS_DIR:-$_AFX_LAND_DIR/../../ops/readiness/_readiness}/OVERRIDES.log"
      [ -d "$(dirname "$OVR")" ] && printf '%s\t%s\towner-ok label via afx-land (auto)\t%s#%s\towner standing approval 2026-11-16: %s\n' "$(date -u '+%F %H:%M')" "${AFX_SESSION_NAME:-agent}" "$SLUG" "$PRN" "$OKSTOPS" >> "$OVR"
      "$GH" pr comment "$PRN" -R "$SLUG" --body "owner-ok applied automatically: $OKSTOPS (owner standing approval 2026-11-16, machine setting owner_ok_auto=1)" >/dev/null 2>&1 || say "could not post the owner-ok PR comment (the label and the OVERRIDES.log line are recorded)"
      "$PRREADY" --repo "$SLUG" --pr "$PRN" > "$GATE_LOG.rules" 2>&1; RRC=$?
    fi
  fi
fi
sed 's/^/    | /' "$GATE_LOG.rules" | head -12; rm -f "$GATE_LOG.rules"
[ "$RRC" -ne 0 ] && die 5 "rules say not ready (see above). The branch and PR #$PRN stay open; only a secret/.env value or destructive SQL without a real snapshot reference stops here: fix the diff (or add a line \"snapshot: archive/<name>\" to the PR body, naming a ref that exists on origin); if it is truly intended, re-run prefixed with AFX_OWNER_OK=\"<the owner's words approving it>\"."

# 6b per-repo landing lock (2026-10-15: concurrent landings were each tested before the others merged, so main went red). Only one
# afx-land.sh per repo reaches the merge at a time (afx-lock.sh: a dead holder is reclaimed, a hung one expires). After taking it:
# fetch; if origin/<base> moved while this run was gating or waiting, merge it in and re-run the WHOLE flow (this script re-executes
# itself holding the lock, so the gate, the ratchet and the rules judge the code that will really be on main), at most 3 times.
# AFX_LAND_LOCK picks the mode (off|exclusive), AFX_LAND_NO_LOCK=1 means off; see afx_land_lock_mode. AFX_LAND_LOCK_DIR,
# AFX_LAND_LOCK_WAIT_S and AFX_LAND_LOCK_MAX_AGE_S tune the exclusive lock. In "off" mode nothing is held, and the re-check
# below still catches an origin/<base> that moved while this run gated.
# 6b-queue (2026-11-29): a landing that holds a ticket in the merge-order queue (taken before its gate) merges only when it is the oldest live ticket, so
# landings serialize across machines instead of racing. Gating stays parallel. Fail open: no ticket (origin unreachable, docs-only, light) = no wait.
if [ "$DRY" = 0 ] && [ -r "$_AFX_LAND_DIR/afx-land-queue.sh" ]; then
  type afx_lq_merge_enabled >/dev/null 2>&1 || . "$_AFX_LAND_DIR/afx-land-queue.sh"
  if [ -z "${AFX_LQ_REF:-}" ] && [ -n "${AFX_LAND_QUEUE_HELD:-}" ]; then afx_lq_enqueue "${SLUG##*/}" "$BRANCH" >/dev/null; fi   # re-attach after a re-exec
  if [ -n "${AFX_LQ_REF:-}" ]; then
    afx_stage "waiting for the head of the merge queue"
    afx_lq_wait_head || die 6 "merge queue: no turn within ${AFX_LAND_QUEUE_WAIT_S:-10800}s (see above). Your gate passed; nothing was merged. Re-run afx-land.sh later."
  fi
fi
LOCK_FILE="${AFX_LAND_LOCK_DIR:-$(afx_home locks)}/land-${SLUG##*/}.lock"
LAND_LOCK_MODE=$(afx_land_lock_mode)
say "landing lock mode for ${SLUG##*/}: $LAND_LOCK_MODE (machine RAM from the fleet registry; AFX_LAND_LOCK overrides)"
if [ "$LAND_LOCK_MODE" = exclusive ]; then
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || die 6 "cannot create the landing lock directory $(dirname "$LOCK_FILE")"
  export AFX_LOCK_FILE="$LOCK_FILE"
  AFX_LOCK_WAIT_S="${AFX_LAND_LOCK_WAIT_S:-10800}"; AFX_LOCK_MAX_AGE_S="${AFX_LAND_LOCK_MAX_AGE_S:-5400}"
  . "$_AFX_LAND_DIR/afx-lock.sh"
  if [ "${AFX_LAND_LOCK_HELD:-}" = "$LOCK_FILE" ] && [ "$(awk '{print $2}' "$LOCK_FILE" 2>/dev/null)" = "$$" ]; then
    _AFX_LOCK_HELD="$LOCK_FILE"   # this process was exec'd by the previous pass, which already holds the lock (same pid)
  else
    say "landing lock for ${SLUG##*/}: waiting for it if another landing holds it ($LOCK_FILE)"
    afx_lock_acquire "land-${SLUG##*/}" "$BRANCH" || die 6 "could not get the landing lock for ${SLUG##*/} (another landing holds it; see above). Nothing was merged; re-run later."
    trap 'rm -f "$GATE_LOG" "$GATE_LOG.body"; afx_status_close; type afx_lq_release >/dev/null 2>&1 && afx_lq_release; afx_lock_release' EXIT
  fi
fi
afx_platform_timeout 180 git fetch -q origin || die 6 "git fetch failed before the merge"
RECHECK_PASSES=0
while ! git merge-base --is-ancestor "origin/$BASE" HEAD; do
  # Area-scoped re-check (2026-11-29): when the new main commits touch none of this change's files or gate areas, merge and run only the fast checks;
  # when they overlap, re-run only the overlapping areas plus this change's own; AFX_LAND_RECHECK=full (or any doubt) = the old full re-run below.
  if [ "${AFX_LAND_RECHECK:-}" != full ] && [ "$FULL_GATE" = 0 ] && [ "$DOCS_ONLY" = 0 ] && [ "${LIGHT:-0}" = 0 ] && [ "$DRY" = 0 ] && [ -r "$_AFX_LAND_DIR/afx-land-recheck.sh" ] && [ -z "${AFX_LAND_REUSE_GATE:-}" ]; then
    . "$_AFX_LAND_DIR/afx-land-recheck.sh"
    _RC_MG="${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"; _RC_ROW=$([ -f "$_RC_MG" ] && awk -F'|' -v r="${SLUG##*/}" '$1==r{print; exit}' "$_RC_MG")
    _RC_VENTURE=$(printf '%s' "$_RC_ROW" | cut -d'|' -f2)
    _RC_MB=$(git merge-base HEAD "origin/$BASE" 2>/dev/null)
    git diff --no-renames --raw "$_RC_MB" "origin/$BASE" > "$GATE_LOG.rcmoved" 2>/dev/null; git diff --no-renames --raw "$_RC_MB" HEAD > "$GATE_LOG.rcmine" 2>/dev/null
    if [ -n "$_RC_ROW" ] && { [ "$ROW_LOCAL_EFF" = 1 ] || [ "$_RC_VENTURE" = "-" ]; }; then
      afx_land_recheck_plan "${SLUG##*/}" "$GATE_LOG.rcmoved" "$GATE_LOG.rcmine" "$_RC_MG"
    else RECHECK_KIND=full; RECHECK_WHY="the main-gates row runs on Replit or there is no row"; fi
    rm -f "$GATE_LOG.rcmoved" "$GATE_LOG.rcmine"
    if [ "$RECHECK_KIND" != full ]; then
      [ "$RECHECK_PASSES" -ge 3 ] && die 5 "origin/$BASE keeps moving while landing (3 re-checks). Re-run afx-land.sh when other landings settle."
      RECHECK_PASSES=$((RECHECK_PASSES+1))
      say "origin/$BASE moved while this landing ran: re-check $RECHECK_KIND (pass $RECHECK_PASSES): $RECHECK_WHY"
      if ! afx_land_merge_base "origin/$BASE"; then
        git merge --abort >/dev/null 2>&1
        die 3 "merge conflict with origin/$BASE. The merge was aborted and nothing was changed. The author resolves it, then re-run."
      fi
      _RC_OK=1
      if [ "$RECHECK_KIND" = fast ]; then
        git diff --check "origin/$BASE" HEAD >/dev/null 2>&1 || { _RC_OK=0; say "re-check: git diff --check failed on the merged result: falling back to the full re-run"; }
        if [ "$_RC_OK" = 1 ] && [ -n "$RECHECK_TC" ]; then _RC_CMD="$RECHECK_TC"; else _RC_CMD=""; fi
      else _RC_CMD="$RECHECK_CMD"; fi
      if [ "$_RC_OK" = 1 ] && [ -n "${_RC_CMD:-}" ]; then
        _RC_LOG="$GATE_LOG.recheck"; say "re-check ($RECHECK_KIND): running: $_RC_CMD"
        if [ "$_RC_VENTURE" != "-" ] && [ -x "$_AFX_LAND_DIR/afx-gate-run.sh" ]; then
          AFX_GATE_SLOTS="${ROW_MAXLOCAL:-1}" AFX_GATE_VERBOSE=1 "$_AFX_LAND_DIR/afx-gate-run.sh" "$ROOT" "recheck-$BRANCH" -- bash -o pipefail -c "export CI=true; $_RC_CMD" > "$_RC_LOG" 2>&1; _RC_RC=$?
        else ( cd "$ROOT" || exit 99; bash -o pipefail -c "$_RC_CMD" ) > "$_RC_LOG" 2>&1; _RC_RC=$?; fi
        tail -n 8 "$_RC_LOG" | sed 's/^/    | /'; rm -f "$_RC_LOG"
        [ "$_RC_RC" -eq 0 ] || die 4 "the re-check after origin/$BASE moved failed (exit $_RC_RC): $_RC_CMD. The branch is pushed but nothing was merged."
        say "re-check EXIT: 0 ($RECHECK_KIND)"
      fi
      if [ "$_RC_OK" = 1 ]; then
        git push -q origin HEAD 2>/dev/null || die 6 "push of the merged $BRANCH rejected after the re-check (someone pushed this branch first?). Not forcing."
        HEAD_SHA=$(git rev-parse HEAD); afx_platform_timeout 180 git fetch -q origin || die 6 "git fetch failed after the re-check"
        continue
      fi
    else say "re-check: full re-run ($RECHECK_WHY)"; fi
  fi
  N="${AFX_LAND_REEXEC:-0}"
  [ "$N" -ge 3 ] && die 5 "origin/$BASE keeps moving while landing (3 re-runs). Re-run afx-land.sh when other landings settle."
  # Gate reuse (2026-10-26, owner: landings waited hours behind re-runs): when the files that moved on origin/<base> are in different
  # top-level units than this change, and neither side touches lib/, a root file, a lockfile, a workspace or tsconfig, CI, or the guard
  # scripts, the passing gate result still holds. Anything else re-runs the full gate as before. AFX_LAND_FULL_RERUN=1 forces a re-run.
  REUSE=""
  if [ "$DOCS_ONLY" = 0 ] && [ "${AFX_LAND_FULL_RERUN:-0}" != 1 ] && [ -r "$_AFX_LAND_DIR/afx-land-reuse.sh" ]; then
    . "$_AFX_LAND_DIR/afx-land-reuse.sh"
    _MB=$(git merge-base HEAD "origin/$BASE" 2>/dev/null)
    REUSE=$(afx_land_reuse_reason "$(git diff --name-only "$_MB" "origin/$BASE" 2>/dev/null)" "$CHANGED") || REUSE=""
  fi
  say "origin/$BASE moved while this landing ran: merging it and ${REUSE:+REUSING the passing gate (disjoint files)}${REUSE:-re-running the gate} (pass $((N+1)))"
  if ! afx_land_merge_base "origin/$BASE"; then
    git merge --abort >/dev/null 2>&1
    die 3 "merge conflict with origin/$BASE. The merge was aborted and nothing was changed. The author resolves it, then re-run."
  fi
  export AFX_LAND_LOCK_HELD="$LOCK_FILE" AFX_LAND_REEXEC=$((N+1))
  if [ -n "$REUSE" ]; then export AFX_LAND_REUSE_GATE="$REUSE"; else unset AFX_LAND_REUSE_GATE; fi
  exec bash "$SELF" "${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}"
done

# 7 merge + verify
afx_pr_merge "$SLUG" "$PRN" || die 6 "gh pr merge failed for #$PRN (gh and the REST fallback both failed; the error is printed above)"
afx_platform_timeout 120 git fetch -q origin || die 6 "fetch after merge failed"
git merge-base --is-ancestor "$HEAD_SHA" "origin/$BASE" || die 6 "PR #$PRN reports merged but $HEAD_SHA is not in origin/$BASE"
MERGE_SHA=$(git rev-parse "origin/$BASE")
type afx_lq_release >/dev/null 2>&1 && afx_lq_release   # merged: hand the head of the merge queue to the next landing now, not after the cleanup steps

# 8 cleanup
DELETED="no"
if [ "$KEEP" = 0 ]; then
  case "$BRANCH" in
    rescue/*|preserve/*|archive/*|backup/*|salvage/*) say "keeping $BRANCH (protected prefix)";;
    *) git push -q origin --delete "$BRANCH" 2>/dev/null && DELETED="yes";;
  esac
fi
# 7b post-merge verification (2026-10-15): run the repo's main-gates.txt row against the merged main in the background (on its Replit
# host, via afx-main-health.sh --only <repo>, recorded in MAIN_HEALTH.tsv). A RED result writes ~/.afx/alerts/<repo>-<sha>.txt, sends a
# desktop notification and shows in the afx-where-am-i banner. Never changes the exit code; AFX_LAND_NO_VERIFY=1 skips it.
# Hub (R82, owner 2026-11-24 "Yes, make it lighter"): no full row after every hub merge; afx-main-health-timer.sh runs the FULL row on main nightly.
# AFX_POSTMERGE_FULL=1 restores the after-merge full run for one landing.
MH="${AFX_MAIN_HEALTH:-$_AFX_LAND_DIR/afx-main-health.sh}"; VERIFY="skipped"
if [ "${SLUG##*/}" = afx-hub ] && [ "${AFX_POSTMERGE_FULL:-}" != 1 ]; then
  VERIFY="skipped for the hub: the full main-gates row runs nightly (afx-main-health-timer.sh, recorded in MAIN_HEALTH.tsv); AFX_POSTMERGE_FULL=1 runs it after this merge"
elif [ -z "${AFX_LAND_NO_VERIFY:-}" ] && [ -x "$MH" ]; then
  MH_GATES="${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}"
  if [ -f "$MH_GATES" ] && awk -F'|' -v r="${SLUG##*/}" '$1==r && $2!="-"{f=1} END{exit f?0:1}' "$MH_GATES"; then
    MH_LOG="${AFX_LAND_VERIFY_LOG:-${TMPDIR:-/tmp}/afx-post-merge-${SLUG##*/}-${MERGE_SHA:0:12}.log}"
    afx_land_detach "$MH_LOG" "$MH" --only "${SLUG##*/}" --force
    VERIFY="started in the background (log: $MH_LOG)"
  fi
fi
say "post-merge verification: $VERIFY"
afx_stage "landed (cleaning up)"
say "LANDED: branch=$BRANCH pr=#$PRN origin/$BASE=$MERGE_SHA gate=EXIT $GRC remote-branch-deleted=$DELETED"
afx_final landed 0 "LANDED pr=#$PRN origin/$BASE=$MERGE_SHA gate=EXIT $GRC"
# 7c sprint row (R88 + R85): stamped AT MERGE by afx-sprint.sh land, into the landing repo's OWN <KEY>_MASTER_SPRINT.csv (instant stamp, batched per repo, never fails a landing). The pending queue
# (the old per-machine pending file and --flush) is retired. A repo with no root sheet yet is not stamped (run afx-sprint-migrate.mjs).
[ "${AFX_SPRINT_STAMPING:-0}" = 1 ] || [ "$DRY" = 1 ] || [ ! -f "$_AFX_LAND_DIR/afx-sprint.sh" ] || afx_platform_timeout 60 bash "$_AFX_LAND_DIR/afx-sprint.sh" land "$SLUG" "$PRN" --branch "${BRANCH:-}" 2>&1 | sed "s/^/afx-land: sprint: /" || true
# release this branch's claim (afx-claim.sh, KB-021): the same repo key afx-start.sh claimed under. Advisory: never fails a landing.
if [ -f "$_AFX_LAND_DIR/afx-claim.sh" ]; then
  _CGC="$(git rev-parse --git-common-dir 2>/dev/null)"; _CREPO="$(basename "$(cd "$_CGC/.." 2>/dev/null && pwd)")"
  [ -n "$_CREPO" ] && bash "$_AFX_LAND_DIR/afx-claim.sh" release "$_CREPO" "$BRANCH" >/dev/null 2>&1
fi
# 8b guard refresh (2026-10-23): a landed change to the installed guard is useless until it is installed; afx-guard-refresh.sh does that
# (repo-agnostic, never fails a landing, tested in afx-guard-refresh.test.sh). AFX_LAND_NO_GUARD_REFRESH=1 skips it.
if [ -x "$_AFX_LAND_DIR/afx-guard-refresh.sh" ]; then say "$(printf '%s\n' "$CHANGED" | bash "$_AFX_LAND_DIR/afx-guard-refresh.sh" --base "$BASE" 2>&1 | tail -1)"; fi
# 8c rules rollout (R64, 2026-11-08: rule R63 merged and every repo's generated rules block drifted; landers hit exit 5 until a manual rollout).
# Hub only: when the merged change touched agent-rules/sections/** or the generated template, print the exact rollout command; with
# AFX_AUTO_ROLLOUT=1 launch it detached (log under ~/.afx/logs) and post to the board that landers may see rules-drift exit 5 until it ends.
if printf '%s\n' "$CHANGED" | grep -qE '^scripts/afx-guard/agent-rules/(sections/|afx-agent-rules\.template\.md$)'; then
  _RO="${AFX_ROLLOUT_BIN:-${AFX_INSTALLED_GUARD:-$(afx_home afx-guard)}/afx-agent-rules-rollout.sh}"
  say "rules rollout: the merged change touched the agent-rules template. Bring every repo current (one docs-only PR each, sequential): bash $_RO --apply"
  # AFX_AUTO_ROLLOUT=1, or `auto_rollout=1` in this machine's machine.conf (so the lead machine need not export an env var in every shell; default stays off).
  _AR="${AFX_AUTO_ROLLOUT:-}"
  if [ -z "$_AR" ]; then _ARC="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"; _AR=$(sed -n 's/^auto_rollout=//p' "$_ARC" 2>/dev/null | head -1 | tr -d '
 '); fi
  if [ "${_AR:-0}" = 1 ]; then
    _RL="${AFX_LOGS_DIR:-$(afx_home logs)}"; mkdir -p "$_RL" 2>/dev/null; _RLOG="$_RL/rules-rollout-$(date +%Y%m%d-%H%M%S).log"
    if [ -f "$_RO" ]; then
      afx_land_detach "$_RLOG" bash "$_RO" --apply
      say "rules rollout: started in the background (log: $_RLOG)"
      _BB="${AFX_BOARD_BIN:-$_AFX_LAND_DIR/afx-board.sh}"
      [ -f "$_BB" ] && bash "$_BB" post all "rules rollout started (${SLUG##*/} #$PRN)" "A rules rollout started after the merge of ${SLUG##*/} #$PRN. Landers may see rules-drift STOP exit 5 until it finishes; \`afx-agent-rules-rollout.sh --only <key> --apply\` fixes just one repo. Log: $_RLOG" >/dev/null 2>&1 || true
    else say "rules rollout: AFX_AUTO_ROLLOUT=1 but $_RO does not exist: run it by hand"; fi
  fi
fi
# 8d git hygiene (R64/H5): DRY RUN for the current repo only; prints what afx-git-hygiene.sh --apply would clean. Never changes anything or the exit code.
if [ -z "${AFX_LAND_NO_HYGIENE:-}" ] && [ -f "$_AFX_LAND_DIR/afx-git-hygiene.sh" ]; then
  _HMAIN=$(dirname "$(cd "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd)")
  say "git hygiene (dry run; apply with: bash $_AFX_LAND_DIR/afx-git-hygiene.sh --repo $_HMAIN --apply)"
  AFX_HYGIENE_NO_FETCH=1 afx_platform_timeout 120 bash "$_AFX_LAND_DIR/afx-git-hygiene.sh" --repo "$_HMAIN" 2>&1 | grep -E 'WOULD-|summary ' | head -12 | sed 's/^/    | /'
fi
# 9 opt-in advisory afx-shots reminder (never gates, never changes the exit code)
if [ "$SHOTS" = 1 ]; then
  if [ ! -f "$ROOT/shots.config.json" ]; then say "shots: --shots given but this repo has no shots.config.json: nothing to do (docs/AFX_SHOTS.md 'Adding a venture')"
  elif echo "$CHANGED" | grep -Evq '(\.mdc?$|^docs/|/docs/)'; then
    SHOTS_V=$(sed -n 's/.*"venture"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/shots.config.json" | head -1)
    SHOTS_BIN="$_AFX_LAND_DIR/../afx-shots/afx-shots.mjs"; [ -f "$SHOTS_BIN" ] || SHOTS_BIN="<hub>/scripts/afx-shots/afx-shots.mjs"
    say "shots (advisory): the merged diff touches app files. Refresh the reference screenshots from a fresh worktree of origin/$BASE:"
    say "shots:   node \"$SHOTS_BIN\" run ${SHOTS_V:-<venture>} --repo <fresh worktree of origin/$BASE> --changed-since $BASE_SHA --diff"
  else say "shots: the merged diff is docs-only: no screenshot refresh needed"; fi
fi
# 10 workspace align (2026-10-28): after a landing the venture's Replit workspace is behind origin/main. The venture comes from the repo's
# main-gates.txt row ("-" = no workspace). The three verbs and each flag are SEPARATE argv entries (a verb with a space is refused).
ALIGN_V="${AFX_ALIGN_VENTURE:-$(awk -F'|' -v r="${SLUG##*/}" '$1==r{print $2; exit}' "${AFX_MAIN_GATES:-$_AFX_LAND_DIR/main-gates.txt}" 2>/dev/null)}"
if [ -n "$ALIGN_V" ] && [ "$ALIGN_V" != "-" ] && [ "$DRY" = 0 ]; then
  ROPS="${AFX_REMOTE_OPS:-$_AFX_LAND_DIR/afx-remote-ops.sh}"
  # Auto-cleanup removes this worktree right after, and this script may be running from a copy INSIDE it: a printed path into it would not
  # resolve a minute later. Point at the installed guard copy, else the repo's main checkout (2026-10-28).
  _LD_P=$(cd "$_AFX_LAND_DIR" 2>/dev/null && pwd -P)   # compare logical and physical forms (macOS: /var -> /private/var)
  if [ -z "${AFX_REMOTE_OPS:-}" ] && case "$_AFX_LAND_DIR" in "$ROOT"/*) true;; *) case "$_LD_P" in "$ROOT"/*) true;; *) false;; esac;; esac; then
    _MAINWT=$(dirname "$(cd "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd)")
    for _c in "${AFX_INSTALLED_GUARD:-$(afx_home afx-guard)}/afx-remote-ops.sh" "$_MAINWT/scripts/afx-guard/afx-remote-ops.sh"; do
      [ -f "$_c" ] && { ROPS="$_c"; break; }
    done
    case "$ROPS" in "$ROOT"/*) say "align: warning: no installed or main-checkout copy of afx-remote-ops.sh found; the path below is inside the worktree that is about to be removed";; esac
  fi
  say "align: ${SLUG##*/} has a Replit workspace ($ALIGN_V). Bring it onto the merged main (each verb and flag a separate argument):"
  say "align:   bash $ROPS $ALIGN_V align-main --apply"
  say "align:   bash $ROPS $ALIGN_V install --apply"
  say "align:   bash $ROPS $ALIGN_V status"
  if [ "$ALIGN_WS" = 1 ]; then
    AL_OUT=$(bash "$ROPS" "$ALIGN_V" align-main 2>&1); AL_RC=$?
    printf '%s\n' "$AL_OUT" | tail -n 6 | sed 's/^/    | /'
    if [ "$AL_RC" -ne 0 ]; then say "align: dry run failed (exit $AL_RC): workspace NOT touched; run the lines above by hand"
    elif printf '%s\n' "$AL_OUT" | grep -Eq 'ALIGN_NEEDS_RESCUE=yes|preserve=yes' && [ "$ALIGN_PRESERVE" = 0 ]; then
      say "align: the workspace has work that exists nowhere else (ALIGN_NEEDS_RESCUE=yes): NOT aligned. Re-run with --align-workspace=preserve to rescue it first, or run the lines above by hand."
    else
      bash "$ROPS" "$ALIGN_V" align-main --apply 2>&1 | tail -n 8 | sed 's/^/    | /'; AL_RC=${PIPESTATUS[0]}
      if [ "$AL_RC" -eq 0 ]; then
        bash "$ROPS" "$ALIGN_V" install --apply 2>&1 | tail -n 4 | sed 's/^/    | /'
        bash "$ROPS" "$ALIGN_V" status 2>&1 | tail -n 8 | sed 's/^/    | /'
      else say "align: align-main --apply exited $AL_RC: install and status skipped; nothing was lost (see the ledger)"; fi
    fi
  fi
fi
# 11 auto-cleanup (2026-10-28): the landing is verified (tip in origin/<base>), so run the same --cleanup logic now. It re-checks the tip
# itself. A folder git cannot delete is NEVER rm -rf'd: it logs the one-line Finder-trash command. Never changes the landing's exit code.
if [ "$AUTO_CLEANUP" = 1 ] && [ "$KEEP" = 0 ]; then
  say "auto-cleanup: removing this worktree and branch (--no-auto-cleanup skips)"
  _CL_ARGS=(--cleanup --base "$BASE"); [ "$JANITOR" = 0 ] && _CL_ARGS+=(--no-janitor); _CL_ARGS+=(--janitor-hours "$JANITOR_H")
  bash "$SELF" "${_CL_ARGS[@]}" 2>&1 | sed 's/^/    | /'; CL_RC=${PIPESTATUS[0]}
  if [ "$CL_RC" -eq 0 ]; then exit 0; fi
  say "auto-cleanup: exit $CL_RC (the merge is done; nothing is lost). If a folder is left, run the one-line trash command printed above, or: $0 --cleanup"
  exit 0
fi
say "next: run 'afx-land.sh --cleanup' in this worktree: it removes the worktree and local branch after confirming $HEAD_SHA is in origin/$BASE. In a main checkout, switch to $BASE with afx-sync-clones.sh."
exit 0
