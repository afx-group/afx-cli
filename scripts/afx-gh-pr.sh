#!/bin/bash
# afx-gh-pr.sh: pull-request lookup, create and merge for afx-land.sh, robust to a GitHub GraphQL outage.
# Why (2026-11-25): `gh pr list/create/merge` go through GraphQL. A GraphQL 502 stopped four landings with a silent
# "STOP (6)" because afx-land sent gh's stderr to /dev/null; the REST pulls endpoint kept working the whole time.
# Each function: try gh (GraphQL) -> wait AFX_GH_BACKOFF seconds (default 5) and try once more -> fall back to REST.
# Before a fallback create or merge it re-reads the PR over REST, because a 502 can arrive AFTER GitHub did the work.
# Every failure prints gh's real error to stderr ("afx-gh-pr: ..."). Sourced; needs GH (gh binary) set by the caller.
# Functions print the result on stdout: afx_pr_find/afx_pr_create print the PR number; afx_pr_merge prints nothing.

_AFX_GHPR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_afx_gh_err() { printf 'afx-gh-pr: %s\n' "$*" >&2; }
_afx_gh_owner() { printf '%s' "${1%%/*}"; }

# _afx_gh_try <errfile> <cmd...>: run twice (backoff between); stdout of the first success; 1 if both fail.
_afx_gh_try() {
  local ef="$1"; shift
  local out
  if out=$("$@" 2>"$ef"); then printf '%s' "$out"; return 0; fi
  sleep "${AFX_GH_BACKOFF:-5}"
  if out=$("$@" 2>"$ef"); then printf '%s' "$out"; return 0; fi
  return 1
}

# Open PR number for <slug> <branch> over REST, or empty.
_afx_pr_find_rest() {
  "${GH:-gh}" api "repos/$1/pulls?state=open&head=$(_afx_gh_owner "$1"):$2" --jq '.[0].number // empty' 2>/dev/null
}

# afx_pr_find <slug> <branch>: open PR number, or empty (no open PR). Returns 1 only when GitHub could not be asked.
afx_pr_find() {
  local slug="$1" br="$2" ef out; ef="$(mktemp)"
  if out=$(_afx_gh_try "$ef" "${GH:-gh}" pr list -R "$slug" --head "$br" --state open --json number --jq '.[0].number // empty'); then
    rm -f "$ef"; printf '%s' "$out"; return 0
  fi
  _afx_gh_err "gh pr list failed twice: $(tr '\n' ' ' < "$ef"); trying the REST pulls endpoint"
  if out=$("${GH:-gh}" api "repos/$slug/pulls?state=open&head=$(_afx_gh_owner "$slug"):$br" --jq '.[0].number // empty' 2>"$ef"); then
    rm -f "$ef"; printf '%s' "$out"; return 0
  fi
  _afx_gh_err "REST PR lookup failed too: $(tr '\n' ' ' < "$ef")"; rm -f "$ef"; return 1
}

# afx_pr_wip_check <slug> [branch]: WIP cap (owner 2026-12-02): refuse to open a NEW review PR in a repo that already has AFX_WIP_CAP (default 3) open agent
# PRs (head wip/* or replit/*). The cap applies ONLY to new non-landing PRs, through afx_pr_open_new / `afx-scenario.sh pr-open`. It is NEVER applied to a landing
# (afx-land.sh, afx-land-branch.sh, afx-autoland.sh call it with AFX_WIP_CAP_MODE=warn, which only prints), so a backlog cannot freeze landing; wip/sprint-stamp-*
# branches and AFX_WIP_EXEMPT=1 (--fixes-main) are always exempt. AFX_WIP_CAP_MODE=enforce|warn|off, default warn for the generic check; afx_pr_open_new defaults
# to enforce. Fails OPEN: when GitHub cannot be asked or answers with something that is not a number, it returns 0.
afx_pr_wip_check() {
  local slug="$1" br="${2:-}" cap="${AFX_WIP_CAP:-3}" mode="${AFX_WIP_CAP_MODE:-warn}" n
  [ "$mode" = off ] && return 0
  [ "${AFX_WIP_EXEMPT:-0}" = 1 ] && return 0
  case "$br" in wip/sprint-stamp-*) return 0;; esac
  case "$cap" in ''|*[!0-9]*) cap=3;; esac
  [ "$cap" -gt 0 ] || return 0
  n=$("${GH:-gh}" api "repos/$slug/pulls?per_page=100&state=open" --jq '[.[] | select(.head.ref | test("^(wip|replit)/"))] | length' 2>/dev/null) || return 0
  case "$n" in ''|*[!0-9]*) return 0;; esac
  if [ "$n" -lt "$cap" ]; then afx_pr_wip_portfolio "$br"; return $?; fi
  if [ "$mode" = warn ]; then
    _afx_gh_err "WIP cap WARN: $slug already has $n open agent PRs (cap $cap); opening ${br:-another} anyway (AFX_WIP_CAP_MODE=warn). Land or close one first."
    return 0
  fi
  _afx_gh_err "WIP cap: $slug already has $n open agent PRs (cap $cap), so a new PR for ${br:-this branch} is not opened. Land or close one first (afx-land.sh on an open branch, or gh pr close). Override once: AFX_WIP_CAP_MODE=warn."
  return 1
}

# afx_pr_wip_portfolio [branch]: the portfolio ceiling (AFX_WIP_PORTFOLIO_CAP, default 20 open agent PRs across every live registry repo), same modes and same
# fail-open rule as afx_pr_wip_check. Repos: AFX_WIP_PORTFOLIO_REPOS (space separated owner/name; tests) else the live, unpaused repos of registry/projects.json.
afx_pr_wip_portfolio() {
  local br="${1:-}" cap="${AFX_WIP_PORTFOLIO_CAP:-20}" mode="${AFX_WIP_CAP_MODE:-warn}" repos total=0 n s
  [ "$mode" = off ] && return 0
  [ "${AFX_WIP_EXEMPT:-0}" = 1 ] && return 0
  case "$br" in wip/sprint-stamp-*) return 0;; esac
  case "$cap" in ''|*[!0-9]*) cap=20;; esac
  [ "$cap" -gt 0 ] || return 0
  repos="${AFX_WIP_PORTFOLIO_REPOS:-}"
  if [ -z "$repos" ] && command -v node >/dev/null 2>&1 && [ -f "$_AFX_GHPR_DIR/registry/projects.json" ]; then
    repos="$(node -e 'const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log((j.projects||[]).filter(p=>p.status==="live"&&!p.paused&&p.repo).map(p=>p.repo).join(" "))' "$_AFX_GHPR_DIR/registry/projects.json" 2>/dev/null)"
  fi
  [ -n "$repos" ] || return 0
  for s in $repos; do
    n=$("${GH:-gh}" api "repos/$s/pulls?per_page=100&state=open" --jq '[.[] | select(.head.ref | test("^(wip|replit)/"))] | length' 2>/dev/null) || continue
    case "$n" in ''|*[!0-9]*) continue;; esac
    total=$((total+n))
  done
  [ "$total" -ge "$cap" ] || return 0
  if [ "$mode" = warn ]; then
    _afx_gh_err "WIP portfolio cap WARN: $total open agent PRs across the portfolio (cap $cap); opening ${br:-another} anyway (AFX_WIP_CAP_MODE=warn). Land or close one first."
    return 0
  fi
  _afx_gh_err "WIP portfolio cap: $total open agent PRs across the portfolio (cap $cap), so a new PR for ${br:-this branch} is not opened. Land or close one first. Override once: AFX_WIP_CAP_MODE=warn."
  return 1
}

# afx_pr_open_new <slug> <base> <branch> <title> <bodyfile>: the ONLY cap-gated way to open a new review PR (agents). Enforce by default; prints the PR number.
afx_pr_open_new() {
  local n; n="$(afx_pr_find "$1" "$3" 2>/dev/null)"; case "$n" in ''|null) ;; *) printf '%s' "$n"; return 0;; esac
  AFX_WIP_CAP_MODE="${AFX_WIP_CAP_MODE:-enforce}" afx_pr_wip_check "$1" "$3" || return 1
  afx_pr_create "$1" "$2" "$3" "$4" "$5"
}

# afx_pr_create <slug> <base> <branch> <title> <bodyfile>: PR number on stdout, 1 on failure (error printed).
afx_pr_create() {
  local slug="$1" base="$2" br="$3" title="$4" body="$5" ef out n; ef="$(mktemp)"
  if out=$(_afx_gh_try "$ef" "${GH:-gh}" pr create -R "$slug" --base "$base" --head "$br" --title "$title" --body-file "$body"); then
    n=$(printf '%s' "$out" | grep -o '[0-9]*$' | tail -1)
    [ -n "$n" ] && { rm -f "$ef"; printf '%s' "$n"; return 0; }
  fi
  _afx_gh_err "gh pr create failed: $(tr '\n' ' ' < "$ef"); checking over REST, then creating there"
  n=$(_afx_pr_find_rest "$slug" "$br")
  if [ -n "$n" ]; then rm -f "$ef"; printf '%s' "$n"; return 0; fi
  if n=$("${GH:-gh}" api -X POST "repos/$slug/pulls" -f "base=$base" -f "head=$br" -f "title=$title" -F "body=@$body" --jq .number 2>"$ef") && [ -n "$n" ]; then
    rm -f "$ef"; printf '%s' "$n"; return 0
  fi
  _afx_gh_err "REST PR create failed too: $(tr '\n' ' ' < "$ef")"; rm -f "$ef"; return 1
}

# afx_pr_merge <slug> <number>: merge commit (not squash/rebase). 0 when merged (also when GitHub merged it despite an error).
afx_pr_merge() {
  local slug="$1" n="$2" ef st; ef="$(mktemp)"
  if _afx_gh_try "$ef" "${GH:-gh}" pr merge "$n" -R "$slug" --merge >/dev/null; then rm -f "$ef"; return 0; fi
  _afx_gh_err "gh pr merge #$n failed: $(tr '\n' ' ' < "$ef"); checking over REST, then merging there"
  st=$("${GH:-gh}" api "repos/$slug/pulls/$n" --jq '.merged' 2>/dev/null)
  if [ "$st" = "true" ]; then rm -f "$ef"; return 0; fi
  if st=$("${GH:-gh}" api -X PUT "repos/$slug/pulls/$n/merge" -f merge_method=merge --jq '.merged' 2>"$ef") && [ "$st" = "true" ]; then
    rm -f "$ef"; return 0
  fi
  _afx_gh_err "REST merge of #$n failed too: $(tr '\n' ' ' < "$ef")"; rm -f "$ef"; return 1
}
