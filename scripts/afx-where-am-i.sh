#!/bin/bash
# afx-where-am-i.sh: is this an approved place for an agent to work? (R20 working locations)
#
#   scripts/afx-guard/afx-where-am-i.sh [path]      classify a path (default: $PWD)
#   scripts/afx-guard/afx-where-am-i.sh --hook      Claude Code PreToolUse/SessionStart hook:
#                                                   reads the hook JSON on stdin, blocks writes
#                                                   outside the allowlist (exit 2, reason on stderr)
#
# Classes (printed as "<CLASS> <path> — <why>"):
#   WORKTREE   <clones>/<repo>/.claude/worktrees/<name>         code work goes here          exit 0
#              <clones>/_wt/<repo>-<topic> (afx-start.sh checkout; must be a git checkout)          exit 0
#   CHECKOUT   <clones>/<repo> main checkout                    read/fetch only, never edit  exit 3
#   DEPLOY     Replit ~/workspace                               deploy target, never edit    exit 3
#   GATE       Replit ~/gate-* or ~/e2e-* disposable clones     gates/E2E only               exit 0
#   SCRATCH    Claude session scratchpad                        logs/previews, never code    exit 0
#   DOCS       <projects root>/_readiness, HUMAN_ACTIONS.md, ~/.claude  coordination docs/memory     exit 0
#              the synced docs root (config docsRootMac/docsRootWindows; AFX: <projects root>/_docs, R79)  exit 0
#   WORKTREE   also: the clone itself while afx-start.sh has it on a wip/* branch (single-clone model, 2026-11-19)
#   HOME       $HOME itself                                     launch/coordinate, no files  exit 3
#   COORDINATOR  a start folder for cross-venture orchestration (exact folder only): Windows C:\Windows\System32; Mac/Linux /;
#              add more with AFX_COORDINATOR_ROOTS="p1;p2" or coordinator=<path> in machine.conf    launch/coordinate, no files  exit 3
#   BLOCKED    anything else (/tmp, Desktop, other Downloads folders, stray clones, …)     exit 2
#
# Uncommitted-work age tiers (owner, 2026-09-27: "every 2-4-8 hours"), checked at
# session start and on manual runs only, never per edit, so it adds no per-write cost:
#   >= 2h NOTICE    commit + push a WIP commit to your branch
#   >= 4h WARN      same, louder; the fragment audit lists it for the coordinator
#   >= 8h PRESERVE  snapshot via afx-preserve-all.sh to archive/<machine>/* (the
#                   worktree itself is never touched) and it is escalated
# Override with AFX_STALE_TIERS="2 4 8".
# Policy: docs/AFX_WORKING_LOCATIONS.md. Portable: macOS, Linux (Replit), Git Bash.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
_AFX_W_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_W_DIR/afx-platform.sh"
[ -f "$_AFX_W_DIR/afx-case-collision.sh" ] && . "$_AFX_W_DIR/afx-case-collision.sh"   # CASE-COLLISION: paths differing only in case are not dirt (2026-11-30)
type afx_cc_status >/dev/null 2>&1 || { afx_cc_status() { local r="$1"; shift; git -C "$r" status --porcelain "$@" 2>/dev/null; }; afx_cc_artifacts() { :; }; }

OS=$(afx_platform_os)
read -r T1 T2 T3 <<< "${AFX_STALE_TIERS:-2 4 8}"
CHECK_STALE=1

clones_root() {
  if [ -n "${AFX_CLONES_ROOT:-}" ]; then echo "$AFX_CLONES_ROOT"; return; fi
  # machine.conf `clones=` (2026-11-19) or the older `root=` is the single per-machine destination (set by afx-new-mac-setup.sh).
  local mc; mc=$(sed -n 's/^clones=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
  [ -n "$mc" ] || mc=$(sed -n 's/^root=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
  if [ -n "$mc" ]; then echo "${mc/#\~/$HOME}"; return; fi
  local _c   # config keys clonesRootMac / clonesRootWindows (defaults: the AFX layout; afx-projects.json "root" on Windows)
  case "$OS" in
    mac) _c=$(afx_config_get clonesRootMac); echo "${_c/#\~/$HOME}" ;;
    windows) _c=$(afx_config_get clonesRootWindows); echo "${_c/#\~/$HOME}" ;;
    *) echo "" ;;                                # Replit repls have no clones root
  esac
}

abspath() {
  local p="$1"
  if [ -d "$p" ]; then (cd "$p" 2>/dev/null && pwd -P) && return; fi
  local d; d=$(dirname "$p")
  while [ ! -d "$d" ] && [ "$d" != "/" ] && [ "$d" != "." ]; do d=$(dirname "$d"); done
  local rest="${p#"$d"}"
  echo "$( (cd "$d" 2>/dev/null && pwd -P) )$rest"
}

# Start folders for cross-venture orchestration (owner decision 2026-11-12: sessions may start in C:\Windows\System32 so one
# session can orchestrate every venture). One POSIX path per line. Sources, all additive: $AFX_COORDINATOR_ROOTS (";"-separated,
# any OS), `coordinator=<path>` lines in machine.conf (one per line, per machine), then the OS default below.
coordinator_roots() {
  local list="${AFX_COORDINATOR_ROOTS:-}" mc
  mc=$(sed -n 's/^coordinator=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | tr '\n' ';')
  [ -n "$mc" ] && list="$list;$mc"
  case "$OS" in
    windows) list="$list;${SYSTEMROOT:-${SystemRoot:-C:\\Windows}}\\System32" ;;
    mac|linux) list="$list;/" ;;   # launchers and Replit shells often start at / ; matched exactly, never its children
  esac
  printf '%s\n' "$list" | tr ';' '\n' | while IFS= read -r r; do
    [ -n "$r" ] || continue
    r="${r/#\~/$HOME}"
    r=$(norm_hook_path "$r")
    abspath "$r"
  done
}

is_coordinator_root() { # is_coordinator_root <abs path>: exact match only, so nothing under System32 or / becomes writable
  local p="$1" r
  [ "$OS" = windows ] && p=$(printf '%s' "$p" | tr 'A-Z' 'a-z')
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "$OS" = windows ] && r=$(printf '%s' "$r" | tr 'A-Z' 'a-z')
    [ "$p" = "$r" ] && return 0
  done < <(coordinator_roots)
  return 1
}

stale_check() {
  [ "$CHECK_STALE" = 1 ] || return 0
  local wt="$1" now oldest=0 f m h
  now=$(date +%s)
  while IFS= read -r f; do
    [ -e "$wt/$f" ] || continue
    m=$(afx_platform_stat_mtime "$wt/$f" 2>/dev/null) || continue
    { [ "$oldest" = 0 ] || [ "$m" -lt "$oldest" ]; } && oldest=$m
  done < <(afx_cc_status "$wt" | sed 's/^...//; s/.* -> //' | head -200)
  [ "$oldest" = 0 ] && return 0
  h=$(( (now - oldest) / 3600 ))
  if [ "$h" -ge "$T3" ]; then
    echo "PRESERVE uncommitted work in $wt is ${h}h old (>= ${T3}h): commit and push now, or run afx-preserve-all.sh to snapshot it to archive/*; escalate to the coordinator" >&2
  elif [ "$h" -ge "$T2" ]; then
    echo "WARN uncommitted work in $wt is ${h}h old (>= ${T2}h): commit and push a WIP commit to your branch" >&2
  elif [ "$h" -ge "$T1" ]; then
    echo "NOTICE uncommitted work in $wt is ${h}h old (>= ${T1}h): commit and push when you reach a stable point" >&2
  fi
}

# docs_root: the synced folder for non-repo documents (R79, owner 2026-11-24). AFX_DOCS_ROOT overrides; then machine.conf `docs=`;
# then config docsRootMac / docsRootWindows. Empty = this machine has none.
docs_root() {
  if [ -n "${AFX_DOCS_ROOT:-}" ]; then echo "$AFX_DOCS_ROOT"; return; fi
  local mc; mc=$(sed -n 's/^docs=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
  if [ -n "$mc" ]; then echo "${mc/#\~/$HOME}"; return; fi
  local _d
  case "$OS" in
    mac) _d=$(afx_config_get docsRootMac) ;;
    windows) _d=$(afx_config_get docsRootWindows) ;;
    *) _d="" ;;
  esac
  [ -n "$_d" ] && echo "${_d/#\~/$HOME}"
}

# classify <abs path>  → prints line, returns class exit code
classify() {
  local p="$1" root; root=$(clones_root)
  [ -n "$root" ] && root=$(abspath "$root")
  local scratch_re="^(/private)?/tmp/claude-[0-9]+/|^${TMPDIR:-/nonexistent}claude-|^/tmp/claude/|/[Tt]emp/claude/"

  # DOCS root first (R79): it may sit inside the clones root (e.g. a Windows layout), so it must win over the clones checks.
  # Documents only: a git checkout placed inside it is not a sanctioned clone and stays blocked.
  local droot; droot=$(docs_root)
  if [ -n "$droot" ]; then
    droot=$(abspath "$droot")
    case "$p/" in
      "$droot"/*)
        if git -C "$( [ -d "$p" ] && echo "$p" || dirname "$p")" rev-parse --show-toplevel >/dev/null 2>&1; then
          echo "BLOCKED $p — a git checkout inside the docs root; clones live only in $root"; return 2
        fi
        echo "DOCS $p — synced docs root (R79): sprint briefs and reports, handoffs, owner decisions; no code"; return 0 ;;
    esac
  fi

  if [ -n "$root" ] && case "$p/" in "$root"/*) true ;; *) false ;; esac; then
    local rel="${p#"$root"/}"
    case "$rel" in
      */.claude/worktrees/*|_wt|_wt/*)
        # Single-clone rule (owner 2026-11-25, hub #1646/#1683): afx-start.sh no longer creates worktrees or <clones>/_wt checkouts; code work
        # happens only in the repo's single clone on wip/<topic>. A leftover checkout is a waiting room, not a work place: edits there are
        # blocked; land what it holds (git commit + afx-land.sh run inside it still work) or start the topic in the clone.
        echo "BLOCKED $p — legacy worktree/_wt checkout (single-clone rule): land its branch with afx-land.sh, then work in the clone via afx-start.sh <topic>"; return 2 ;;
      */.claude/scratch|*/.claude/scratch/*)
        echo "SCRATCH $p — repo-local scratch; never the only copy of work"; return 0 ;;
    esac
    local top; top=$(git -C "$( [ -d "$p" ] && echo "$p" || dirname "$p")" rev-parse --show-toplevel 2>/dev/null)
    if [ -n "$top" ]; then
      # Single-clone model (owner 2026-11-19): afx-start.sh puts wip/<topic> directly in the clone when it is free. Editing is
      # allowed there while the clone is on a wip/* branch; on main (or any other branch) it stays read/fetch only.
      local br; br=$(git -C "$top" symbolic-ref --quiet --short HEAD 2>/dev/null)
      case "$br" in
        wip/?*) echo "WORKTREE $p — $(basename "$top") clone on $br (afx-start single-clone checkout): code work belongs here"; stale_check "$top"; return 0 ;;
      esac
      echo "CHECKOUT $p — main checkout of $(basename "$top"): read/fetch only; start a branch with afx-start.sh <topic>"; return 3
    fi
    echo "CHECKOUT $p — inside the clones root but not in a repo; don't create files here"; return 3
  fi

  if [ "$OS" = linux ]; then
    case "$p/" in
      "$HOME/workspace/"*) echo "DEPLOY $p — Replit ~/workspace is the deploy target: never create or edit files here"; return 3 ;;
      "$HOME"/gate-*|"$HOME"/e2e-*) echo "GATE $p — disposable gate/E2E clone; delete after the run"; return 0 ;;
    esac
  fi

  if echo "$p/" | grep -Eq "$scratch_re"; then
    echo "SCRATCH $p — session scratchpad: logs/previews only, never the only copy of code"; return 0
  fi

  local _mr _afxbase; _mr=$(afx_config_get clonesRootMac); _afxbase=$(dirname "${_mr/#\~/$HOME}")   # the folder holding the clones root
  case "$p/" in
    "$_afxbase/_readiness/"*|"$_afxbase/HUMAN_ACTIONS.md/"|"$HOME/.claude/"*|"$HOME/.ssh/"*)
      echo "DOCS $p — coordination docs / agent memory"; return 0 ;;
  esac

  # BRIEFS (2026-10-23): ~/.afx/briefs/ is where the coordinator keeps shared agent briefs. It holds no code and sits outside every repo, so
  # Write/Edit there is allowed; the rest of ~/.afx (agents, locks, set-aside, ship-approvals, config) stays script-written only.
  case "$p/" in
    "$(afx_home briefs)/"*) echo "BRIEFS $p — shared agent briefs (coordination docs, no code)"; return 0 ;;
  esac

  # DOWNLOADS (owner decision 2026-10-26): files directly in ~/Downloads (a handoff or report the owner asked to find there) are allowed.
  # Subfolders stay blocked, so Downloads never becomes a working tree.
  case "$p" in
    "$HOME/Downloads/"*/*) ;;
    "$HOME/Downloads/"*) echo "DOWNLOADS $p — top-level handoff/report file the owner asked for (no subfolders, no code)"; return 0 ;;
  esac

  if is_coordinator_root "$p"; then
    echo "COORDINATOR $p — start folder for cross-venture orchestration: read, fetch and launch from here; edit only in a worktree by absolute path; create no files here"; return 3
  fi

  if [ "$p" = "$HOME" ] || [ "$p" = "$(abspath "$HOME")" ]; then
    echo "HOME $p — launch/coordination only: switch to a worktree before editing"; return 3
  fi

  echo "BLOCKED $p — not an approved AFX working location (see docs/AFX_WORKING_LOCATIONS.md)"
  return 2
}

json_field() { # json_field <name> : first string value of "name" in stdin JSON (no jq dependency)
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1
}

# Hook JSON on Windows carries JSON-escaped Windows paths ("C:\\Users\\x\\y"). json_field above returns them still escaped, so
# without this every path looked like one odd file name and nothing matched /.claude/worktrees/. Normalise to the POSIX form
# Git Bash uses (C:\Users\x -> /c/Users/x). POSIX paths pass through unchanged.
norm_hook_path() {
  local p="$1"
  p="${p//\\\\//}"   # JSON-escaped backslash pairs
  p="${p//\\//}"       # remaining backslashes
  if [[ "$p" =~ ^([A-Za-z]):/(.*)$ ]]; then
    # cygpath uses the same mount table as `pwd -P` (e.g. %TEMP% is /tmp in Git Bash), so classify() compares like with like.
    if command -v cygpath >/dev/null 2>&1; then
      p=$(cygpath -u "$p" 2>/dev/null || printf '%s' "$p")
    else
      local d; d=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-Z' 'a-z')
      p="/$d/${BASH_REMATCH[2]}"
    fi
  fi
  printf '%s' "$p"
}

# ws_status <dir> <session 1|0>: one advisory line from afx-workspace-status.sh (fetch is rate limited there). Fail-open: never blocks.
ws_status() {
  local ws="$_AFX_W_DIR/afx-workspace-status.sh"
  [ -f "$ws" ] || return 0
  AFX_WS_SESSION="$2" bash "$ws" "$1" --hook-line --ff 2>/dev/null || true
}

if [ "${1:-}" = "--hook" ]; then
  input=$(cat)
  event=$(printf '%s' "$input" | json_field hook_event_name)
  tool=$(printf '%s' "$input" | json_field tool_name)
  cwd=$(norm_hook_path "$(printf '%s' "$input" | json_field cwd)")
  target=$(norm_hook_path "$(printf '%s' "$input" | json_field file_path)")
  [ -z "$target" ] && target=$(norm_hook_path "$(printf '%s' "$input" | json_field notebook_path)")
  [ -z "$target" ] && target="${cwd:-$PWD}"
  if [ "$event" = SessionStart ]; then
    # Never block a session from starting; tell the agent where it is (+ stale-work tiers).
    line=$(classify "$(abspath "$target")" 2>&1)
    echo "afx-where-am-i: $line"
    # owner-action queue (R84 G2): one cheap local line; silent when the script or registry is not installed
    if [ -f "$_AFX_W_DIR/afx-owner-actions.sh" ]; then
      _oa=$(bash "$_AFX_W_DIR/afx-owner-actions.sh" count 2>/dev/null || true)
      [ -n "$_oa" ] && echo "afx-where-am-i: $_oa"
    fi
    # always on origin/main (owner rule 2026-10-15): fetch, fast-forward a clean main that is behind, say what to do otherwise. Never destructive.
    ws_status "${cwd:-$PWD}" 1
    # red mains (afx-main-health.sh writes <alerts>/<repo>-<sha>.txt, a green run removes them): shown at every session start
    for al in "${AFX_ALERT_DIR:-$(afx_home alerts)}"/*.txt; do
      [ -f "$al" ] || continue
      echo "afx-where-am-i: RED MAIN $(head -1 "$al"). Only its fix lands (afx-land.sh --fixes-main). Details: $al"
    done
    for al in "${AFX_ALERT_DIR:-$(afx_home alerts)}"/*.unknown; do
      [ -f "$al" ] || continue
      echo "afx-where-am-i: MAIN HEALTH $(head -1 "$al")"
    done
    exit 0
  fi
  if [ "$event" = UserPromptSubmit ]; then ws_status "${cwd:-$PWD}" 0; exit 0; fi
  CHECK_STALE=0   # per-edit checks stay a cheap path match
  line=$(classify "$(abspath "$target")"); rc=$?
  case "$tool" in
    Write|Edit|MultiEdit|NotebookEdit)
      if [ $rc = 2 ] || [ $rc = 3 ]; then echo "afx-where-am-i blocked $tool: $line" >&2; exit 2; fi ;;
    # Bash is not gated: commands legitimately read anywhere and sessions often
    # start in ~. File writes are what create fragments, so Write/Edit are gated,
    # and afx-fragment-audit.sh sweeps for anything a shell command left behind.
  esac
  exit 0
fi

classify "$(abspath "${1:-$PWD}")"
