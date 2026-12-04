#!/bin/bash
# afx-preserve-all.sh: copy every piece of machine-local code to GitHub WITHOUT touching anyone's
# working tree, index, or branches. Safe to run while other sessions are working.
# Since 2026-10-13 it creates NO branches (the old archive/<machine>/snapshot-<worktree>-<time> branches reached 1,804):
#   - unpushed commits on a work branch -> the branch itself is pushed (origin/<branch>), nothing else.
#   - everything else goes to refs/afx/*, a ref namespace GitHub stores but does not list as branches, so it never shows up
#     in branch lists, counts or `git clone`:
#       refs/afx/snapshot/<machine>/<worktree>  uncommitted tracked + untracked files (respecting .gitignore), built from a
#                                               TEMPORARY index; ONE rolling ref per worktree, pushed only when the files changed
#       refs/afx/stash/<machine>/<n>            one rolling ref per stash slot
#       refs/afx/branch/<machine>/<branch>      only when the branch itself cannot be pushed (remote diverged, or it is the default branch)
#   - snapshots expire by themselves: when the worktree is clean again (the work was committed, and the branch is pushed above)
#     the ref is deleted; when the worktree is gone it is deleted 14 days after it was taken (AFX_SNAPSHOT_KEEP_DAYS).
#   - clones whose origin is not an AFX account (third-party tools such as ComfyUI) are skipped: we cannot push there.
# Read one back:  git fetch origin refs/afx/snapshot/<machine>/<worktree> && git diff HEAD FETCH_HEAD
# List them:      git ls-remote origin 'refs/afx/*'
#   scripts/afx-guard/afx-preserve-all.sh [--dry-run] [machine-label] [root] [skip-path-substring]
#   --dry-run (2026-11-12): report what WOULD be pushed, snapshotted or expired; it reads the remote and writes nothing (no push, no
#   delete, no git objects, no refs). Lines read "would PUSH / would STASH / would SNAPSHOT / would EXPIRE". Before this the word was taken
#   as the machine label, so a "dry run" really pushed (stray archive/--dry-run/* branches).
#
# 2026-12-02 (P0, HUB-1202-PRESERVE-RESURRECT): a branch that afx-branch-retire.sh already retired on GitHub was re-created from the
#   LOCAL branch the retire tool leaves behind. Now a local branch is SKIPPED (line "SKIP-RETIRED <repo> <branch> (tip in <ref>)") when
#   its tip is already contained in another origin ref (one `git ls-remote origin` per repo): an archive/* tag, a refs/afx/* ref other
#   than snapshot/stash (those hold uncommitted work on top of HEAD, they do not preserve the branch), or the default branch (live sha,
#   or the cached origin/<default>); or when the branch name is listed for this repo in a retire manifest
#   (~/.afx/branch-retire/retire-manifest-*.tsv, AFX_RETIRE_DIR overrides): local-only commits then stay local. Local branches are
#   never deleted here. Objects are not fetched: a ref whose object is not local is only matched by equal sha.
#
# Portable: runs on macOS, Linux (Replit repls over SSH) and Windows (Git Bash).
# Every network call goes through afx_platform_timeout instead of a bare
# `timeout`, which is not guaranteed present on macOS or Windows/Git Bash.
set -u
# 2026-12-01: "--help" was taken as the machine label and ran a REAL pass (refs/afx/snapshot/--help/* on GitHub). --help/-h
# now prints usage; any other word starting with "-" is refused (exit 64) and nothing runs.
DRY=0; _a=(); for _x in "$@"; do
  case "$_x" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]:-$0}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "afx-preserve-all: unknown option $_x (nothing was run). Usage: afx-preserve-all.sh [--dry-run] [machine-label] [root] [skip-path-substring]" >&2; exit 64 ;;
    *) _a+=("$_x") ;;
  esac
done
set -- ${_a[@]+"${_a[@]}"}
DRYTAG=""; [ "$DRY" = 1 ] && DRYTAG="[dry-run, nothing pushed] "
W_PUSH="PUSHED"; W_STASH="STASH"; W_SNAP="SNAPSHOT"; W_EXP="SNAPSHOT-EXPIRED"
[ "$DRY" = 1 ] && { W_PUSH="would PUSH"; W_STASH="would STASH"; W_SNAP="would SNAPSHOT"; W_EXP="would EXPIRE"; }
afx_pa_net() { if [ "$DRY" = 1 ]; then return 0; fi; afx_platform_timeout "$@"; }
_AFX_PA_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_PA_DIR/afx-platform.sh"
MACH="${1:-$(afx_platform_os)}"; ROOT="${2:-$(afx_platform_clones_root)}"; SKIP="${3:-/nonexistent-skip/}"
TS=$(date +%Y%m%d-%H%M)
# 180s was too tight for a repo with several-to-tens-of-MB objects already in its
# history (confirmed on two repos, 2026-09-27): the
# push itself succeeds fine when run untimed, it just needs longer than 180s to
# transfer. None of these are anywhere near GitHub's 100MB hard limit -- that's a
# separate, unrelated failure mode (see a project's baseline-results.json
# incident) that this timeout bump does not and should not paper over.
PUSH_TIMEOUT="${AFX_PRESERVE_PUSH_TIMEOUT:-600}"
KEEP_DAYS="${AFX_SNAPSHOT_KEEP_DAYS:-14}"
# 2026-12-01: test fixtures that ran git inside a real clone left branches whose tip author is a test identity, and this
# script pushed them to GitHub as ordinary branches. A branch whose tip author email matches this pattern is never pushed.
SKIP_AUTHORS="${AFX_PRESERVE_SKIP_AUTHORS:-^(t@t|test@.*|.*@localhost|.*@example\.(invalid|com|org)|x@x)$}"
RETIRE_DIR="${AFX_RETIRE_DIR:-$(afx_home branch-retire)}"
# afx_pa_contained <repo-dir> <tip> <default-branch> <ls-remote output>: prints the origin ref that already holds <tip>, returns 0; else 1
afx_pa_contained() {
  local d="$1" tip="$2" def="$3" ls="$4" sha ref
  while read -r sha ref; do
    [ -n "$ref" ] || continue
    case "$ref" in
      refs/afx/snapshot/*|refs/afx/stash/*) continue ;;
      "refs/heads/$def"|refs/tags/archive/*|refs/afx/*) ;;
      *) continue ;;
    esac
    ref="${ref%^\{\}}"
    if [ "$sha" = "$tip" ] || { git -C "$d" cat-file -e "$sha^{commit}" 2>/dev/null && git -C "$d" merge-base --is-ancestor "$tip" "$sha" 2>/dev/null; }; then printf '%s' "$ref"; return 0; fi
  done <<EOF2
$ls
EOF2
  if git -C "$d" merge-base --is-ancestor "$tip" "refs/remotes/origin/$def" 2>/dev/null; then printf 'refs/heads/%s' "$def"; return 0; fi
  return 1
}
OWNERS="${AFX_GH_OWNERS:-$(afx_owner_regex)}"   # origins we own; anything else is a third-party clone
find "$ROOT" -maxdepth 8 \( -name node_modules -o -name .claude -o -name Pods -o -name build \) -prune -o -type d -name .git -print 2>/dev/null | sed 's#/\.git$##' | while IFS= read -r r; do
  n=$(basename "$r")
  [ "$n" = "." ] && n=$(basename "$(cd "$r" && pwd)")
  url=$(git -C "$r" remote get-url origin 2>/dev/null)
  if ! printf '%s' "$url" | grep -qiE "$OWNERS"; then echo "$n SKIPPED third-party origin (nothing is pushed there)"; continue; fi
  DEF=$(git -C "$r" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'); DEF="${DEF:-main}"
  LSALL=$(afx_platform_timeout 60 git -C "$r" ls-remote origin 2>/dev/null)
  RETIRED=$(cat "$RETIRE_DIR"/retire-manifest-*.tsv 2>/dev/null | awk -F'\t' -v n="$n" '$1==n && substr($1,1,1)!="#" {print $2}')
  # 1) unpushed branches: push the branch itself; a rolling archive copy only when that is not possible
  git -C "$r" for-each-ref --format='%(refname:short)' refs/heads | while IFS= read -r b; do
    c=$(git -C "$r" rev-list --count "$b" --not --remotes 2>/dev/null)
    [ "${c:-0}" = 0 ] && continue
    tip=$(git -C "$r" rev-parse "refs/heads/$b" 2>/dev/null)
    if [ -n "$RETIRED" ] && printf '%s\n' "$RETIRED" | grep -qxF -- "$b"; then echo "SKIP-RETIRED $n $b (listed in a retire manifest; local-only commits stay local)"; continue; fi
    if held=$(afx_pa_contained "$r" "$tip" "$DEF" "$LSALL"); then echo "SKIP-RETIRED $n $b (tip in $held)"; continue; fi
    ae=$(git -C "$r" log -1 --format=%ae "refs/heads/$b" 2>/dev/null)
    if printf '%s' "$ae" | grep -qiE "$SKIP_AUTHORS"; then echo "$n SKIPPED $b (tip author $ae is a test identity: fixture branch, not pushed)"; continue; fi
    case "$b" in "$DEF"|main|master|staging) own=0;; *) own=1;; esac
    if [ "$DRY" = 1 ]; then
      if [ "$own" = 1 ]; then echo "$n ${DRYTAG}$W_PUSH $b ($c commits, as its own branch)"
      else echo "$n ${DRYTAG}$W_PUSH $b -> refs/afx/branch/$MACH/$(echo "$b" | tr ':' '-') ($c commits, rolling copy, not a branch)"; fi
      continue
    fi
    if [ "$own" = 1 ] && afx_pa_net "$PUSH_TIMEOUT" git -C "$r" push -q origin "refs/heads/$b:refs/heads/$b" 2>/dev/null; then
      echo "$n ${DRYTAG}$W_PUSH $b ($c commits, as its own branch)"; continue
    fi
    dest="refs/afx/branch/$MACH/$(echo "$b" | tr ':' '-')"
    afx_pa_net "$PUSH_TIMEOUT" git -C "$r" push -q origin "+refs/heads/$b:$dest" 2>/dev/null && echo "$n ${DRYTAG}$W_PUSH $b -> $dest ($c commits, rolling copy, not a branch)" || echo "$n PUSH-FAILED $b"
  done
  # 2) stashes: one rolling ref per stash slot
  i=0
  while git -C "$r" rev-parse -q --verify "stash@{$i}" >/dev/null 2>&1; do
    sha=$(git -C "$r" rev-parse "stash@{$i}")
    afx_pa_net "$PUSH_TIMEOUT" git -C "$r" push -q origin "+$sha:refs/afx/stash/$MACH/$i" 2>/dev/null && echo "$n ${DRYTAG}$W_STASH $i -> refs/afx/stash/$MACH/$i" || echo "$n STASH-PUSH-FAILED $i"
    i=$((i+1))
  done
  # 3) snapshot dirty/untracked worktrees via a temp index (worktree + real index untouched)
  git -C "$r" worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r wt; do
    [ -d "$wt" ] || continue
    case "$wt" in *"$SKIP"*) echo "$n SKIPPED $wt"; continue;; esac
    [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] && continue
    if [ "$DRY" = 1 ]; then echo "$n ${DRYTAG}$W_SNAP $(basename "$wt") -> refs/afx/snapshot/$MACH/$(basename "$wt") (uncommitted files present; nothing measured or written in dry-run)"; continue; fi
    tmpidx=$(mktemp); cp "$(git -C "$wt" rev-parse --path-format=absolute --git-path index)" "$tmpidx" 2>/dev/null
    # source only: skip regenerable build output, native projects, logs and archives. .claude/worktrees is skipped because each
    # worktree gets its own snapshot: without this a main checkout's snapshot swallowed every worktree under it.
    GIT_INDEX_FILE="$tmpidx" git -C "$wt" add -A -- . ':!.claude/worktrees/**' ':!**/.gate-logs/**' ':!**/build/**' ':!**/build-sim*/**' ':!**/.build/**' ':!**/ios/**' ':!**/android/**' ':!**/DerivedData/**' ':!**/*.xcarchive/**' ':!**/*.log' ':!**/dist/**' ':!**/node_modules/**' >/dev/null 2>&1
    tree=$(GIT_INDEX_FILE="$tmpidx" git -C "$wt" write-tree 2>/dev/null)
    head=$(git -C "$wt" rev-parse HEAD)
    rm -f "$tmpidx"
    [ -z "$tree" ] && { echo "$n SNAPSHOT-FAILED $wt"; continue; }
    [ "$tree" = "$(git -C "$wt" rev-parse HEAD^{tree})" ] && continue
    wname=$(basename "$wt"); ref="refs/afx/snapshot/$MACH/$wname"
    # one rolling ref per worktree: skip the push when it already holds exactly these files
    prev=$(afx_platform_timeout 60 git -C "$r" ls-remote origin "$ref" 2>/dev/null | cut -f1)
    if [ -n "$prev" ] && [ "$(git -C "$r" rev-parse -q --verify "$prev^{tree}" 2>/dev/null)" = "$tree" ]; then echo "$n SNAPSHOT-UNCHANGED $wname"; continue; fi
    msg="snapshot of uncommitted work in $wt on $MACH at $TS (preserved by afx-preserve-all; working tree untouched)"
    commit=$(git -C "$wt" commit-tree "$tree" -p "$head" -m "$msg")
    afx_pa_net "$PUSH_TIMEOUT" git -C "$r" push -q origin "+$commit:$ref" 2>/dev/null && echo "$n ${DRYTAG}$W_SNAP $wname -> $ref" || echo "$n SNAPSHOT-PUSH-FAILED $wname"
  done
  # 4) expire this machine's snapshots that no longer describe anything
  afx_platform_timeout 60 git -C "$r" ls-remote origin "refs/afx/snapshot/$MACH/*" 2>/dev/null | while read -r sha ref; do
    [ -n "$ref" ] || continue; wname="${ref##*/}"; wtp=""
    wtp=$(git -C "$r" worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r w; do [ "$(basename "$w")" = "$wname" ] && [ -d "$w" ] && { echo "$w"; break; }; done)
    if [ -n "$wtp" ]; then
      [ -z "$(git -C "$wtp" status --porcelain 2>/dev/null)" ] || continue          # still dirty: the snapshot above is current
      why="the worktree is clean again"
    else
      when=$(git -C "$r" log -1 --format=%ct "$sha" 2>/dev/null) || when=""
      [ -n "$when" ] || continue                                                    # taken on another clone: not ours to judge
      [ $(( ($(date +%s) - when) / 86400 )) -ge "$KEEP_DAYS" ] || continue
      why="the worktree is gone and the snapshot is older than $KEEP_DAYS days"
    fi
    afx_pa_net 120 git -C "$r" push -q origin --delete "$ref" 2>/dev/null && echo "$n ${DRYTAG}$W_EXP $wname ($why)"
  done
done
