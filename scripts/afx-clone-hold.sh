#!/bin/bash
# afx-clone-hold.sh: sourced helpers for the single-clone model (owner 2026-11-19: "solely using the clones directory should be the default",
# a separate checkout, made automatically, only for destructive work or when another live agent holds the clone; nobody waits). Used by afx-start.sh,
# afx-sync-clones.sh and afx-consolidate.sh.
# Needs afx-platform.sh sourced first (afx_clones_root). Functions print a result and return 0, or print nothing and return 1.
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
_AFX_CH_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"

# afx_destructive_reason <goal> [tool]: prints why the work is in a destructive/risky class (registry/destructive-goals.json), else returns 1.
afx_destructive_reason() {
  local goal="${1:-}" tool="${2:-}" reg="${AFX_DESTRUCTIVE_REGISTRY:-$_AFX_CH_DIR/registry/destructive-goals.json}" py out
  py=$(command -v python3 || command -v python) || return 1
  [ -f "$reg" ] || return 1
  out=$("$py" -c 'import json,re,sys
d=json.load(open(sys.argv[1],encoding="utf-8-sig")); goal=sys.argv[2]; tool=sys.argv[3]
if tool and tool in d.get("tools",[]): print("tool " + tool); sys.exit(0)
for p in d.get("goalPatterns",[]):
    if re.search(p, goal, re.I): print("goal matches /" + p + "/"); sys.exit(0)
sys.exit(1)' "$reg" "$goal" "$tool" 2>/dev/null) || return 1
  printf '%s\n' "$out"
}

# afx_claim_owner: the same owner identity afx-claim.sh uses.
afx_claim_owner() { printf '%s' "${CLAUDE_CODE_SESSION_ID:-${AFX_CLAIM_OWNER:-$(id -un 2>/dev/null)@$(hostname -s 2>/dev/null)}}"; }

# afx_repo_holders <repo root> <repo name> [all]: live claims on this repo by ANOTHER agent, one "key owner name age" line each (empty and return 1 when
# none). With "all" every live claim counts, mine too (afx-sync-clones: a clone with any active claim is not touched).
afx_repo_holders() {
  local root="$1" name="$2" me out
  if [ "${3:-}" = all ]; then me=""; else me="$(afx_claim_owner)"; fi
  [ -f "$_AFX_CH_DIR/afx-claim.sh" ] || return 1
  out=$(cd "$root" 2>/dev/null && bash "$_AFX_CH_DIR/afx-claim.sh" list 2>/dev/null | awk -v r="$name" -v me="$me" '$1==r && $3!=("owner=" me) {print $2, $3, $4, $5}')
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# afx_clone_state <repo root> <default branch>: prints "ok" when the clone is free to take a new wip/ branch in place (no tracked changes, untracked
# only gitignored; on the default branch at or behind origin, or on a branch already fully in origin/<default>), else a one-line reason, and returns 1.
afx_clone_state() {
  local root="$1" def="$2" cur n
  n=$(git -C "$root" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  [ "${n:-0}" = 0 ] || { echo "the clone has $n uncommitted or untracked (not gitignored) path(s)"; return 1; }
  cur=$(git -C "$root" symbolic-ref -q --short HEAD)
  git -C "$root" rev-parse --verify -q "origin/$def" >/dev/null || { echo "origin/$def is unknown here"; return 1; }
  # a branch that has a live claim is somebody's task (even an empty one that looks "already landed"): the clone is not free
  if [ -n "$cur" ] && [ "$cur" != "$def" ] && afx_live_claim_keys "$root" "$(basename "$root")" | grep -qxF "$cur"; then echo "the clone is on '$cur', which has a live claim"; return 1; fi
  if git -C "$root" merge-base --is-ancestor HEAD "origin/$def" 2>/dev/null; then echo ok; return 0; fi
  if [ "$cur" = "$def" ]; then echo "local $def has commits origin/$def lacks"; else echo "the clone is on '${cur:-detached HEAD}', which is not yet in origin/$def (land it first)"; fi
  return 1
}

# afx_clone_busy <repo root> <repo name>: single-clone rule (owner 2026-11-26). Busy means ONLY: uncommitted or untracked (not gitignored) files, OR the
# clone is checked out on a branch that another session holds a live claim on. Prints a multi-line "who holds it" report and returns 0 when busy; prints
# nothing and returns 1 when free. A claim on some OTHER branch never blocks a clean clone (new branches are cut from origin/main in place).
afx_clone_busy() {
  local root="$1" name="$2" cur dirty holders out=""
  cur=$(git -C "$root" symbolic-ref -q --short HEAD)
  dirty=$(git -C "$root" status --porcelain 2>/dev/null)
  if [ -n "$dirty" ]; then
    out="the clone has uncommitted or untracked (not gitignored) files, so another session (or you) is mid-edit:
$(printf '%s\n' "$dirty" | head -8 | sed 's/^/    /')"
    holders=$(afx_repo_holders "$root" "$name" 2>/dev/null) && out="$out
  live claims on $name by other sessions: $(printf '%s' "$holders" | head -3 | tr '\n' ';')"
  fi
  # No claim list (a network round trip, 20-45 s on Windows) when the clone is on the default branch or detached: nobody claims `main`, so the list
  # could not change the answer (LNV-1130-14). A dirty clone still asked above; a clone on a wip/ branch still asks here.
  local _def; _def="$(git -C "$root" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"; [ -n "$_def" ] || _def=main
  if [ -n "$cur" ] && [ "$cur" != "$_def" ]; then
    holders=$(afx_repo_holders "$root" "$name" 2>/dev/null | awk -v b="$cur" '$1==b') || holders=""
    [ -n "$holders" ] && out="${out:+$out
}the clone is checked out on '$cur', which another session holds a live claim on: $(printf '%s' "$holders" | head -1)"
  fi
  # A live afx-land run for this repo: it checks the clone back out to main after the merge, which would flip a branch started meanwhile.
  local _ld="${AFX_LAND_STATUS_DIR:-$(afx_home land-status)}" _rf _rp _rr _rb _l
  for _rf in "$_ld"/*.rec; do
    [ -f "$_rf" ] || continue
    _rr=""; while IFS= read -r _l || [ -n "$_l" ]; do case "$_l" in repo=*) _rr="${_l#repo=}"; break;; esac; done < "$_rf"   # no sed/head process per record (LNV-1130-14: ~70 s over 80 records on Windows)
    [ "$_rr" = "$name" ] || continue
    _rp="${_rf##*/}"; _rp="${_rp%.rec}"; case "$_rp" in ''|*[!0-9]*) continue;; esac
    type afx_platform_proc_alive >/dev/null 2>&1 || . "$_AFX_CH_DIR/afx-platform.sh"
    afx_platform_proc_alive "$_rp" || continue
    _rb=""; while IFS= read -r _l || [ -n "$_l" ]; do case "$_l" in branch=*) _rb="${_l#branch=}"; break;; esac; done < "$_rf"
    out="${out:+$out
}an afx-land run for $name is live (pid $_rp, branch ${_rb:-?}); it checks the clone back out to main when it finishes: wait for it (afx-land.sh --status)"
  done
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# afx_log_decision <line>: append to the start-decisions log (documented overrides are logged here).
afx_log_decision() {
  local f="${AFX_START_LOG:-$(afx_home logs)/start-decisions.log}"
  mkdir -p "$(dirname "$f")" 2>/dev/null; printf '%s\t%s\n' "$(date +%FT%T)" "$1" >> "$f" 2>/dev/null; return 0
}

# afx_live_claim_keys <repo root> <repo name>: the claim keys (branches) that are live on this repo, one per line (any owner).
afx_live_claim_keys() { (cd "$1" 2>/dev/null && bash "$_AFX_CH_DIR/afx-claim.sh" list 2>/dev/null | awk -v r="$2" '$1==r{print $2}'); }

# afx_checkout_idle_hours <worktree>: hours since its HEAD or reflog changed (a commit or branch switch). Not the index: any `git status` rewrites it.
afx_checkout_idle_hours() {
  local gd newest=0 f m now; gd="$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" || { echo 0; return; }
  for f in HEAD logs/HEAD; do m=$(afx_platform_stat_mtime "$gd/$f" 2>/dev/null); case "$m" in ''|*[!0-9]*) m=0;; esac; [ "$m" -gt "$newest" ] && newest="$m"; done
  now=$(date +%s); echo $(( (now - newest) / 3600 ))
}
