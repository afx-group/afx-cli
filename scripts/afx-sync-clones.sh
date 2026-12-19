#!/bin/bash
# afx-sync-clones.sh: bring every registered canonical clone onto a current default branch, but ONLY when that cannot lose work.
#
#   scripts/afx-guard/afx-sync-clones.sh [--registry FILE | --clones-root DIR] [--only KEY] [--apply] [--no-fetch]
#   --clones-root DIR  for machines with no registry: every git repo directly under DIR is a clone (default branch from origin/HEAD, else main)
#
# Default is a dry run that says what it would do. With --apply it does exactly these two safe things and nothing else:
#   FAST-FORWARD   the clone is on the default branch with no modified tracked files and is behind origin: `merge --ff-only`.
#   SWITCH+FF      the clone is on another branch that is FULLY contained in origin/<default> (e.g. the retired `staging`),
#                  has no modified tracked files, and has no commits missing from GitHub: switch to the default, fast-forward.
# Single-clone model (owner 2026-11-19): agents now work IN the clone on a wip/ branch, so a clone is also left alone, and reported, when
#   IN-PLACE-WORK    its current branch is a wip/ or replit/ task branch (even an empty one that looks "fully merged"), EXCEPT the MERGED-GONE class:
#                    the branch is absent from `git ls-remote --heads origin`, HEAD is fully in origin/<default>, no modified tracked file, no untracked file
#                    that is not ignored, no commit on no remote, no live claim (HELD wins) -> dry run WOULD-SWITCH-MERGED, --apply SWITCH+FF (MAX-1201-CONS-04)
#   HELD             any live claim exists for the repo (afx-claim.sh list): an agent holds it; it is synced after it lands
# Everything else is only reported, never touched:
#   DIRTY            modified tracked files (someone's uncommitted work)
#   UNPUSHED-WORK    commits that exist on no remote branch: push or preserve them first
#   UNMERGED-PUSHED  branch has commits not in the default branch, but they are safe on GitHub: land them with afx-land.sh
#   DIVERGED         the local default branch cannot fast-forward
#   BLOCKED          the default branch is checked out in another worktree
# STALE-INDEX class (afx-stale-index.sh, owner 2026-11-30: "a safer method than a blanket reset"): a clone with STAGED changes whose index tree is exactly a
# tree origin/<default> already had (last 2000 first-parent commits), HEAD already in origin/<default>, working tree equal to the index, no untracked files,
# no live claim. Dry run says WOULD-ALIGN. With --apply it FIRST saves the staged tree as a commit on origin (refs/afx/snapshot/stale-index-<date>/<key>,
# read back with ls-remote; no read-back = nothing touched), THEN moves the clone to <default> with `git read-tree -m -u <index-tree> origin/<default>`
# plus update-ref/symbolic-ref (no reset, restore, checkout -- or clean) and says ALIGNED. Any other staged clone says STALE-INDEX-HELD with the reason.
# Master copies (owner, 2026-11-21: "we are now going to mirror the Mac's and have a dedicated _clones directory in the downloads folder to work
# in and the versions within 05_TE will instead be the master local copies of origin/main."): a registry project may carry a "masterPath". It is
# synced as its own entry named master-<key>, with the same default branch and EXACTLY the same safe handling as a clone (fast-forward only;
# DIRTY, IN-PLACE-WORK, UNPUSHED-WORK and the rest are reported, never touched). Nobody works in a master copy.
# It never runs reset, clean, stash, checkout --, branch -D, or touches untracked files, stashes or other branches.
# Needs nothing but git and python (to read the registry). Portable to bash 3.2 / Git Bash.
set -u
_AFX_SC_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_SC_DIR/afx-platform.sh"
[ -f "$_AFX_SC_DIR/afx-case-collision.sh" ] && . "$_AFX_SC_DIR/afx-case-collision.sh"   # CASE-COLLISION: paths differing only in case are not dirt (2026-11-30)
type afx_cc_status >/dev/null 2>&1 || { afx_cc_status() { local r="$1"; shift; git -C "$r" status --porcelain "$@" 2>/dev/null; }; afx_cc_artifacts() { :; }; }
[ -f "$_AFX_SC_DIR/afx-clone-hold.sh" ] && . "$_AFX_SC_DIR/afx-clone-hold.sh"
[ -f "$_AFX_SC_DIR/afx-stale-index.sh" ] && . "$_AFX_SC_DIR/afx-stale-index.sh"
REGISTRY="${AFX_REGISTRY:-}"; ONLY=""; APPLY=0; FETCH=1; CLONES_ROOT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --registry) REGISTRY="$2"; shift 2;;
    --clones-root) CLONES_ROOT="$2"; shift 2;;
    --only) ONLY="$2"; shift 2;;
    --apply) APPLY=1; shift;;
    --no-fetch) FETCH=0; shift;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "afx-sync-clones: unknown argument $1" >&2; exit 64;;
  esac
done
PY=""; for c in python3 python; do if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi; done
[ -z "$PY" ] && { echo "afx-sync-clones: python is needed to read the registry" >&2; exit 2; }
if [ -z "$REGISTRY" ] && [ -z "$CLONES_ROOT" ]; then [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ] && . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" 2>/dev/null; if command -v afx_registry_path >/dev/null 2>&1; then c="$(afx_registry_path)" && REGISTRY="$c"; fi; fi
if [ -z "$REGISTRY" ] && [ -z "$CLONES_ROOT" ]; then _acr="$(afx_clones_root 2>/dev/null)"; [ -n "$_acr" ] && [ -d "$_acr" ] && CLONES_ROOT="$_acr"; fi   # machine.conf clones= (afx_clones_root)
[ -z "$REGISTRY" ] && [ -z "$CLONES_ROOT" ] && { echo "afx-sync-clones: no registry found (pass --registry FILE or --clones-root DIR)" >&2; exit 2; }
to_unix() { if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1" 2>/dev/null || echo "$1"; else echo "$1"; fi; }
LIST="$(mktemp)"; trap 'rm -f "$LIST"' EXIT
if [ -n "$CLONES_ROOT" ]; then
  for d in "$CLONES_ROOT"/*/; do
    [ -e "${d}.git" ] || continue
    d="${d%/}"; def=$(git -C "$d" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'); [ -z "$def" ] && def=main
    printf '%s\t%s\t%s\n' "$(basename "$d")" "$d" "$def" >> "$LIST"
  done
else
"$PY" - "$REGISTRY" <<'PYEOF' > "$LIST"
import json, sys
sys.stdout.reconfigure(newline=chr(10))  # Windows Python would otherwise emit CRLF and bash would read a stray CR
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
for p in d.get("projects", []):
    if p.get("paused"): continue
    print("\t".join([p.get("key", "") or "-", p.get("path") or "-", p.get("defaultBranch") or "main"]))
    if p.get("masterPath"):
        print("\t".join(["master-" + (p.get("key", "") or "-"), p["masterPath"], p.get("defaultBranch") or "main"]))
PYEOF
fi

line() { printf '%-28s %-16s %s\n' "$1" "$2" "$3"; }
n_ok=0; n_act=0; n_rep=0
while IFS="$(printf '\t')" read -r key path def; do
  [ -z "$key" ] || [ "$key" = "-" ] && continue
  [ "$path" = "-" ] && path=""
  [ -n "$ONLY" ] && [ "$ONLY" != "$key" ] && continue
  p="$(to_unix "$path")"
  git -C "$p" rev-parse --git-dir >/dev/null 2>&1 || { line "$key" "NOT-A-REPO" "$path"; n_rep=$((n_rep+1)); continue; }
  [ "$FETCH" = 1 ] && afx_platform_timeout 240 git -C "$p" fetch -q --prune origin 2>/dev/null
  git -C "$p" rev-parse --verify -q "origin/$def" >/dev/null || { line "$key" "NO-REMOTE-REF" "origin/$def missing"; n_rep=$((n_rep+1)); continue; }
  cur=$(git -C "$p" branch --show-current 2>/dev/null)
  if type afx_repo_holders >/dev/null 2>&1; then
    held=$(AFX_CLAIM_REPO_ROOT="$p" afx_repo_holders "$p" "$(basename "$p")" all | head -1)
    if [ -n "$held" ]; then line "$key" "HELD" "live claim: $held; left alone until it lands"; n_rep=$((n_rep+1)); continue; fi
  fi
  if type afx_si_check >/dev/null 2>&1; then
    afx_si_check "$p" "$def"; _si=$?
    if [ "$_si" = 0 ]; then
      if [ "$APPLY" != 1 ]; then line "$key" "WOULD-ALIGN" "stale index${SI_HEAD_VIA:+ (HEAD safe via $SI_HEAD_VIA)} on '${cur:-detached}' == origin/$def tree of ${SI_MATCH:0:9}; would snapshot to origin, then move to $def"; n_act=$((n_act+1)); continue; fi
      if ! afx_si_snapshot "$p" "$key"; then line "$key" "STALE-INDEX-HELD" "$SI_WHY; left alone"; n_rep=$((n_rep+1)); continue; fi
      if afx_si_align "$p" "$def"; then line "$key" "ALIGNED" "stale index of '${cur:-detached}' saved as ${SI_SNAP_REF} (${SI_SNAP_SHA:0:9}), clone now on $def at origin/$def"; n_act=$((n_act+1))
      else line "$key" "STALE-INDEX-HELD" "$SI_WHY"; n_rep=$((n_rep+1)); fi
      continue
    elif [ "$_si" = 2 ]; then
      # HISTORY-ONLY (afx-stale-index.sh): staged and/or edited paths whose every blob is already in origin/<default> history
      if type afx_hi_check >/dev/null 2>&1 && afx_hi_check "$p" "$def"; then
        if [ "$APPLY" != 1 ]; then line "$key" "WOULD-ALIGN-HISTORY" "$HI_N changed path(s) on '${cur:-detached}', every index and working-tree blob is in origin/$def history; would snapshot both to origin, then move to $def"; n_act=$((n_act+1)); continue; fi
        if ! afx_hi_snapshot "$p" "$key"; then line "$key" "STALE-INDEX-HELD" "$HI_WHY; left alone"; n_rep=$((n_rep+1)); continue; fi
        if afx_hi_align "$p" "$def"; then line "$key" "HISTORY-ALIGNED" "$HI_N path(s) of '${cur:-detached}' saved as ${HI_SNAP_REF} (${HI_SNAP_SHA:0:9}), clone now on $def at origin/$def"; n_act=$((n_act+1))
        else line "$key" "STALE-INDEX-HELD" "$HI_WHY"; n_rep=$((n_rep+1)); fi
        continue
      fi
      line "$key" "STALE-INDEX-HELD" "staged changes on '${cur:-detached}' but not aligned: $SI_WHY; history-only: ${HI_WHY:-n/a}; left alone"; n_rep=$((n_rep+1)); continue
    fi
  fi
  merged_gone=0
  case "$cur" in wip/*|replit/*)
    # MERGED-GONE (owner 2026-12-01, MAX-1201-CONS-04): a task branch that was merged and DELETED on GitHub is not in-place work. Every condition must hold,
    # else the IN-PLACE-WORK report below stays exactly as before: branch absent from `git ls-remote --heads origin` (asked live; an unreachable origin
    # counts as "still there"), HEAD fully in origin/<default>, no modified tracked file, no untracked file that is not ignored, no commit on no remote.
    # (A live claim on the repo, this branch included, was already reported as HELD above.)
    if _lr=$(afx_platform_timeout 60 git -C "$p" ls-remote --heads origin "refs/heads/$cur" 2>/dev/null) && [ -z "$_lr" ] \
       && git -C "$p" merge-base --is-ancestor HEAD "origin/$def" 2>/dev/null \
       && [ "$(git -C "$p" rev-list --count HEAD --not --remotes 2>/dev/null)" = 0 ] \
       && [ -z "$(afx_cc_status "$p" | grep -v '^!!')" ]; then   # porcelain without -uno: tracked edits and untracked-not-ignored
      merged_gone=1
    else
      line "$key" "IN-PLACE-WORK" "on '$cur' (an agent works in this clone); left alone"; n_rep=$((n_rep+1)); continue
    fi;;
  esac
  dirty=$(afx_cc_status "$p" -uno | wc -l | tr -d ' ')
  cc=$(afx_cc_artifacts "$p" | grep -c .); [ "${cc:-0}" -gt 0 ] && line "$key" "CASE-COLLISION" "$cc tracked path(s) differ only in case; one shows modified on this disk (both blobs in HEAD): not dirty"
  behind=$(git -C "$p" rev-list --count "HEAD..origin/$def" 2>/dev/null)
  if [ "$dirty" != 0 ]; then
    top=$(afx_cc_status "$p" -uno | sed 's/^...//' | awk -F/ '{ if (NF > 1) print $1 "/" $2; else print $1 }' | sort | uniq -c | sort -nr | head -3 | awk '{printf "%s%s %s", (NR>1 ? ", " : ""), $2, $1}')
    line "$key" "DIRTY" "$dirty modified tracked file(s) on '${cur:-detached}' (top: $top); left alone"; n_rep=$((n_rep+1)); continue
  fi
  unpushed=$(git -C "$p" rev-list --count HEAD --not --remotes 2>/dev/null)
  if [ "${unpushed:-0}" != 0 ]; then line "$key" "UNPUSHED-WORK" "$unpushed commit(s) on '${cur:-detached}' exist on no remote branch; push or preserve them first"; n_rep=$((n_rep+1)); continue; fi
  if [ "$cur" = "$def" ]; then
    if [ "${behind:-0}" = 0 ]; then line "$key" "UP-TO-DATE" "$def @ $(git -C "$p" rev-parse --short HEAD)"; n_ok=$((n_ok+1)); continue; fi
    if ! git -C "$p" merge-base --is-ancestor HEAD "origin/$def"; then line "$key" "DIVERGED" "local $def has commits origin/$def lacks"; n_rep=$((n_rep+1)); continue; fi
    if [ "$APPLY" = 1 ] && git -C "$p" merge --ff-only -q "origin/$def" >/dev/null 2>&1; then line "$key" "FAST-FORWARD" "$def moved forward $behind commit(s)"; n_act=$((n_act+1))
    else line "$key" "WOULD-FF" "$def is $behind behind origin/$def"; n_act=$((n_act+1)); fi
    continue
  fi
  # on another branch
  if git -C "$p" merge-base --is-ancestor HEAD "origin/$def"; then
    if [ "$APPLY" = 1 ]; then
      if git -C "$p" show-ref --verify -q "refs/heads/$def"; then
        if ! git -C "$p" merge-base --is-ancestor "$def" "origin/$def"; then line "$key" "DIVERGED" "local $def has commits origin/$def lacks (still on '$cur')"; n_rep=$((n_rep+1)); continue; fi
        if git -C "$p" switch -q "$def" >/dev/null 2>&1 && git -C "$p" merge --ff-only -q "origin/$def" >/dev/null 2>&1; then line "$key" "SWITCH+FF" "'$cur' (fully merged) -> $def, fast-forwarded $behind commit(s)"; n_act=$((n_act+1))
        else line "$key" "BLOCKED" "could not switch to $def (checked out in another worktree?) from '$cur'"; n_rep=$((n_rep+1)); fi
      else
        if git -C "$p" switch -q -c "$def" --track "origin/$def" >/dev/null 2>&1; then line "$key" "SWITCH+FF" "'$cur' (fully merged) -> new local $def tracking origin/$def"; n_act=$((n_act+1))
        else line "$key" "BLOCKED" "could not create $def from origin/$def"; n_rep=$((n_rep+1)); fi
      fi
    elif [ "$merged_gone" = 1 ]; then line "$key" "WOULD-SWITCH-MERGED" "'$cur' is merged into origin/$def and deleted on origin; would switch to $def and fast-forward ($behind behind)"; n_act=$((n_act+1))
    else line "$key" "WOULD-SWITCH" "'$cur' is fully merged into origin/$def; would switch to $def and fast-forward ($behind behind)"; n_act=$((n_act+1)); fi
    continue
  fi
  ahead=$(git -C "$p" rev-list --count "origin/$def..HEAD" 2>/dev/null)
  line "$key" "UNMERGED-PUSHED" "'$cur' has $ahead commit(s) not in origin/$def (safe on GitHub); land them with afx-land.sh; $behind behind"
  n_rep=$((n_rep+1))
done < "$LIST"
echo
echo "afx-sync-clones: up-to-date $n_ok, $([ "$APPLY" = 1 ] && echo "acted on" || echo "would act on") $n_act, reported only $n_rep$([ "$APPLY" = 1 ] || echo ' (dry run: pass --apply)')"
# The clones above are now current, so the installed guard (~/.claude/hooks/afx-guard) can converge too: install it when it differs from the
# hub checkout, which the installer itself refuses unless that checkout is clean and contained in origin/main. This is what makes a guard change
# landed on ANOTHER machine arrive here without anyone typing a command. Never fails the sync.
# Run from the bootstrap export (~/.afx/afx-guard, no .git) this used to print "GUARD_REFRESH failed not in a git repo" every time (Lenovo, 2026-11-16), so a
# guard change landed elsewhere only arrived through the sweep. When this folder is not a checkout, use the hub clone (AFX_HUB, else machine.conf hub=).
if [ "$APPLY" = 1 ] && [ -x "$_AFX_SC_DIR/afx-guard-refresh.sh" ]; then
  _SC_REPO="$_AFX_SC_DIR"
  if ! git -C "$_SC_REPO" rev-parse --git-dir >/dev/null 2>&1; then
    _SC_REPO="${AFX_HUB:-$(sed -n 's/^hub=//p' "${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}" 2>/dev/null | head -1 | tr -d '
')}"
  fi
  bash "$_AFX_SC_DIR/afx-guard-refresh.sh" --if-stale --repo "${_SC_REPO:-$_AFX_SC_DIR}" 2>&1 | tail -1
fi
exit 0
