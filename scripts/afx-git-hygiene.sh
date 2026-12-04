#!/bin/bash
# afx-git-hygiene.sh: keep git tidy without ever losing work (owner question 2026-11-08: "what about maintaining git?"). DRY RUN by default.
#   afx-git-hygiene.sh [--apply] [--repo DIR | --all]
#   --repo DIR  one repository (any checkout of it; the main checkout is found from it). Default: the repository of the current directory.
#   --all       every clone directly under $AFX_CLONES_ROOT (default: the machine's clones root)
# Five checks per repo; with --apply each deletes or moves ONLY what is listed. Never gc, never prune, never a force push, never rm -rf.
#  1 branches   origin/wip/*, replit/*, feat/* (AFX_HYGIENE_PREFIXES, space separated) whose tip is an ancestor of origin/<base> and whose last commit
#               is older than AFX_HYGIENE_MIN_AGE_H (default 24): deleted by EXACT name (git push origin --delete). Never rescue/ preserve/ backup/
#               salvage/ archive/ recovered-* replit-export/ or refs/afx/*; never a branch checked out in a dirty worktree, nor one whose tip IS origin/<base>
#               while a worktree has it (a fresh branch someone is about to use).
#  2 worktrees  afx-worktree-clean.sh (merged + clean + idle, its own safety rules) over the repo; dry-run unless --apply.
#  3 inspection refs/afx/inspect/<KEY>/* older than AFX_HYGIENE_INSPECT_DAYS (default 14) are deleted ONLY when docs/audit/REPLIT_UNIQUE_COMMITS_*.md exists
#               on origin/<base> AND a bundle under $AFX_HYGIENE_SET_ASIDE (default ~/.afx/set-aside) passes `git bundle verify` and lists the ref's sha.
#               Otherwise reported and kept. Local refs and origin's refs are both considered; an unknown age counts as "not old enough".
#  4 untracked  untracked files in the MAIN checkout are reported with a one-line explanation (they make the workspace hook complain on every prompt).
#               With --apply, *.log files named scratchpad-* or land-* are MOVED to $AFX_HYGIENE_LOG_DIR/<repo>/ (default ~/.afx/logs/<repo>/); nothing else.
#  5 summary    one line per repo and a total. Exit 0 (2 for usage errors).
# Env (tests): AFX_HYGIENE_MIN_AGE_H, AFX_HYGIENE_INSPECT_DAYS, AFX_HYGIENE_SET_ASIDE, AFX_HYGIENE_LOG_DIR, AFX_HYGIENE_NOW_S, AFX_HYGIENE_PREFIXES,
#   AFX_HYGIENE_NO_FETCH=1 (skip git fetch), AFX_CLONES_ROOT.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
D="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$D/afx-remote-refs.sh"
APPLY=0; REPO=""; ALL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift;;
    --repo) REPO="${2:-}"; shift 2;;
    --all) ALL=1; shift;;
    -h|--help) sed -n '2,19p' "$0"; exit 0;;
    *) echo "afx-git-hygiene: unknown argument $1" >&2; exit 2;;
  esac
done
MIN_H="${AFX_HYGIENE_MIN_AGE_H:-24}"; INSP_D="${AFX_HYGIENE_INSPECT_DAYS:-14}"
SETASIDE="${AFX_HYGIENE_SET_ASIDE:-$(afx_home set-aside)}"; LOGROOT="${AFX_HYGIENE_LOG_DIR:-$(afx_home logs)}"
PREFIXES="${AFX_HYGIENE_PREFIXES:-wip replit feat}"
case "$MIN_H$INSP_D" in *[!0-9]*) echo "afx-git-hygiene: AFX_HYGIENE_MIN_AGE_H and AFX_HYGIENE_INSPECT_DAYS need whole numbers" >&2; exit 2;; esac
NOW="${AFX_HYGIENE_NOW_S:-$(date +%s)}"
MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo "DRY-RUN")
protected() { case "$1" in rescue/*|preserve/*|backup/*|salvage/*|archive/*|recovered-*|replit-export/*|refs/afx/*|main|master|staging|HEAD) return 0;; esac; return 1; }

hygiene_repo() {  # hygiene_repo <dir>
  local dir="$1" name base common main_wt br tip age wtp dirty n_br=0 n_br_keep=0 n_wt=0 n_ref=0 n_ref_keep=0 n_unt=0 n_unt_moved=0 line
  common=$(cd "$dir" && git rev-parse --git-common-dir 2>/dev/null) || { echo "SKIP $dir: not a git repository"; return 0; }
  common=$(cd "$dir" || exit 1; cd "$common" || exit 1; pwd); main_wt=$(dirname "$common"); name=$(basename "$main_wt")
  [ "${AFX_HYGIENE_NO_FETCH:-0}" = 1 ] || afx_remote_prune "$main_wt" || echo "  note: git fetch --prune failed; using the refs already here (stale ones may be listed)"
  base=$(git -C "$main_wt" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  if [ -z "$base" ] || ! git -C "$main_wt" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null; then
    base=""; for c in main master; do git -C "$main_wt" rev-parse -q --verify "refs/remotes/origin/$c" >/dev/null && { base="$c"; break; }; done
  fi
  [ -n "$base" ] || { echo "SKIP $name: no origin/main or origin/master"; return 0; }
  local basetip; basetip=$(git -C "$main_wt" rev-parse "origin/$base")
  echo "== $name ($MODE, base origin/$base)"
  # worktree table: path<TAB>branch
  local WT; WT=$(git -C "$main_wt" worktree list --porcelain 2>/dev/null | awk '/^worktree /{p=substr($0,10)} /^branch /{b=$2; sub("refs/heads/","",b); print p "\t" b}')
  # 1 branches
  local pfx
  for pfx in $PREFIXES; do
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue; br="${ref#refs/remotes/origin/}"; protected "$br" && continue
      tip=$(git -C "$main_wt" rev-parse "$ref"); git -C "$main_wt" merge-base --is-ancestor "$tip" "origin/$base" 2>/dev/null || continue
      age=$(( ( NOW - $(git -C "$main_wt" log -1 --format=%ct "$tip" 2>/dev/null || echo "$NOW") ) / 3600 ))
      if [ "$age" -lt "$MIN_H" ]; then echo "  branch KEEP $br: merged but last commit only ${age} h old (< $MIN_H h)"; n_br_keep=$((n_br_keep+1)); continue; fi
      wtp=$(printf '%s\n' "$WT" | awk -F'\t' -v b="$br" '$2==b{print $1; exit}')
      if [ -n "$wtp" ]; then
        dirty=$(git -C "$wtp" status --porcelain 2>/dev/null | head -1)
        if [ -n "$dirty" ] || [ "$tip" = "$basetip" ]; then echo "  branch KEEP $br: checked out in $wtp (${dirty:+dirty}${dirty:-fresh, tip is origin/$base})"; n_br_keep=$((n_br_keep+1)); continue; fi
      fi
      if [ "$APPLY" = 1 ]; then
        if git -C "$main_wt" push -q origin --delete "$br" >/dev/null 2>&1; then echo "  branch DELETED origin/$br (tip $tip is in origin/$base, ${age} h old)"; n_br=$((n_br+1))
        else echo "  branch FAILED to delete origin/$br (kept; protected branch or no access)"; n_br_keep=$((n_br_keep+1)); fi
      else echo "  branch WOULD-DELETE origin/$br (tip ${tip:0:12} is in origin/$base, ${age} h old)"; n_br=$((n_br+1)); fi
    done < <(git -C "$main_wt" for-each-ref --format='%(refname)' "refs/remotes/origin/$pfx/")
  done
  # 2 worktrees
  if [ -x "$D/afx-worktree-clean.sh" ] || [ -f "$D/afx-worktree-clean.sh" ]; then
    local wargs=("$main_wt" --base "$base" --min-age-hours "$MIN_H"); [ "$APPLY" = 1 ] || wargs+=(--dry-run)
    while IFS= read -r line; do
      case "$line" in WOULD-REMOVE*|REMOVED*) n_wt=$((n_wt+1)); echo "  worktree $line";; FAILED-REMOVE*) echo "  worktree $line";; esac
    done < <(bash "$D/afx-worktree-clean.sh" "${wargs[@]}" 2>&1)
  fi
  # 3 inspection refs
  local docs_ok=0 irefs
  git -C "$main_wt" ls-tree -r --name-only "origin/$base" -- docs/audit 2>/dev/null | grep -q 'docs/audit/REPLIT_UNIQUE_COMMITS_.*\.md$' && docs_ok=1
  irefs=$( { git -C "$main_wt" for-each-ref --format='%(objectname) %(refname)' 'refs/afx/inspect/' | sed 's/^/L /'
             git -C "$main_wt" ls-remote origin 'refs/afx/inspect/*' 2>/dev/null | awk '{print "R " $1 " " $2}'; } )
  if [ -n "$irefs" ]; then
    local bundles; bundles=$(find "$SETASIDE" -name '*.bundle' 2>/dev/null)
    local where sha rname ct ageD ok_b b
    while read -r where sha rname; do
      [ -n "$rname" ] || continue
      ct=$(git -C "$main_wt" log -1 --format=%ct "$sha" 2>/dev/null); ageD=""
      case "$ct" in ''|*[!0-9]*) ;; *) ageD=$(( ( NOW - ct ) / 86400 ));; esac
      if [ -z "$ageD" ]; then echo "  inspect KEEP $rname: age unknown (object not fetched)"; n_ref_keep=$((n_ref_keep+1)); continue; fi
      if [ "$ageD" -lt "$INSP_D" ]; then echo "  inspect KEEP $rname: ${ageD} days old (< $INSP_D)"; n_ref_keep=$((n_ref_keep+1)); continue; fi
      if [ "$docs_ok" = 0 ]; then echo "  inspect KEEP $rname: no docs/audit/REPLIT_UNIQUE_COMMITS_*.md on origin/$base"; n_ref_keep=$((n_ref_keep+1)); continue; fi
      ok_b=""; for b in $bundles; do
        git -C "$main_wt" bundle verify "$b" >/dev/null 2>&1 && git -C "$main_wt" bundle list-heads "$b" 2>/dev/null | grep -q "^$sha" && { ok_b="$b"; break; }
      done
      if [ -z "$ok_b" ]; then echo "  inspect KEEP $rname: no verified bundle under $SETASIDE lists $sha"; n_ref_keep=$((n_ref_keep+1)); continue; fi
      if [ "$APPLY" = 1 ]; then
        if [ "$where" = L ]; then git -C "$main_wt" update-ref -d "$rname" "$sha" && { echo "  inspect DELETED local $rname (${ageD} days, bundle $ok_b)"; n_ref=$((n_ref+1)); }
        else if git -C "$main_wt" push -q origin ":$rname" >/dev/null 2>&1; then echo "  inspect DELETED origin $rname (${ageD} days, bundle $ok_b)"; n_ref=$((n_ref+1)); else echo "  inspect FAILED to delete origin $rname (kept)"; n_ref_keep=$((n_ref_keep+1)); fi; fi
      else echo "  inspect WOULD-DELETE $([ "$where" = L ] && echo local || echo origin) $rname (${ageD} days, bundle $ok_b)"; n_ref=$((n_ref+1)); fi
    done <<< "$irefs"
  fi
  # 4 untracked files in the main checkout
  local f bn destd
  while IFS= read -r f; do
    [ -n "$f" ] || continue; n_unt=$((n_unt+1)); bn=$(basename "$f")
    case "$bn" in
      scratchpad-*.log|land-*.log)
        destd="$LOGROOT/$name"
        if [ "$APPLY" = 1 ]; then mkdir -p "$destd" && mv -n "$main_wt/$f" "$destd/$bn" && { echo "  untracked MOVED $f -> $destd/$bn"; n_unt_moved=$((n_unt_moved+1)); }
        else echo "  untracked WOULD-MOVE $f -> $destd/$bn (an agent log written into the main checkout; the workspace hook reports the checkout DIRTY because of it)"; n_unt_moved=$((n_unt_moved+1)); fi;;
      *) echo "  untracked REPORT $f: not an agent log, left alone (commit it, add it to .gitignore, or ask who wrote it)";;
    esac
  done < <(git -C "$main_wt" status --porcelain -uall 2>/dev/null | sed -n 's/^?? //p')
  echo "  summary $name: branches ${n_br} $([ "$APPLY" = 1 ] && echo deleted || echo deletable) ($n_br_keep kept), worktrees ${n_wt} $([ "$APPLY" = 1 ] && echo removed || echo removable), inspect refs ${n_ref} $([ "$APPLY" = 1 ] && echo deleted || echo deletable) ($n_ref_keep kept), untracked ${n_unt} ($n_unt_moved $([ "$APPLY" = 1 ] && echo moved || echo movable))"
  T_BR=$((T_BR+n_br)); T_WT=$((T_WT+n_wt)); T_REF=$((T_REF+n_ref)); T_UNT=$((T_UNT+n_unt)); T_REPOS=$((T_REPOS+1))
  return 0
}

T_BR=0; T_WT=0; T_REF=0; T_UNT=0; T_REPOS=0
if [ "$ALL" = 1 ]; then
  . "$D/afx-platform.sh"; ROOT="${AFX_CLONES_ROOT:-$(afx_platform_clones_root)}"
  for d in "$ROOT"/*/; do [ -d "$d.git" ] && hygiene_repo "${d%/}"; done
elif [ -n "$REPO" ]; then hygiene_repo "$REPO"
else hygiene_repo "$PWD"
fi
echo "afx-git-hygiene total ($MODE): $T_REPOS repo(s), branches $T_BR, worktrees $T_WT, inspect refs $T_REF, untracked $T_UNT. No gc, no prune."
exit 0
