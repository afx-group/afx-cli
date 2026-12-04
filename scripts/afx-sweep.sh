#!/bin/bash
# afx-sweep.sh: the ONE scheduled R20 sweep per machine (docs/AFX_WORKING_LOCATIONS.md §4).
# Run every 2h by launchd (Mac: afx-sweep.plist.template) or Task Scheduler (Lenovo, Git Bash).
#   every run  : afx-fragment-audit.sh + 2/4/8h stale-work tiers for every worktree
#                → $AFX_SWEEP_REPORT (default _readiness/FRAGMENTS_LATEST.md)
#   every 8h   : afx-preserve-all.sh (pushes each work branch itself; uncommitted files go to one rolling, self-expiring
#                refs/afx/snapshot/<machine>/<worktree> ref, which is not a branch; never touches worktrees)
#   every run  : afx-ops-commands.sh (hub ops control plane executor; own 5 min stamp, off unless ops_commands=1), afx-heartbeat.sh (R84 a) and afx-recover.sh preserve (R84 b2): dry-run report; --apply only with machine.conf recover_apply=on
#   every 24h  : afx-prod-drift-daily.sh (live build vs main; alert file + one board post per drift state)
#   every 24h  : opt-in (machine.conf backup_bundles=<dir>): afx-backup-bundles.sh writes <dir>/<repo>-main.bundle (git bundle of origin/main) per clone
#   every 7d   : afx-proof-ledger.sh (read-only gh/git proof line, stamp proof-ledger); afx-home-audit.sh --apply (R83 three places); pnpm store prune; secret scan over origin branches + archive tags (afx-secret-scan-refs.sh --scheduled; opt-in secret_scan_refs=1 in machine.conf)
# Report-only apart from preserve's archive branches. Never deletes, never edits a worktree.
# Skips everything (and says so in the report) when preflight says the machine is busy,
# e.g. during an Xcode ship, so it can't compete with real work.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
_AFX_S_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_S_DIR/afx-platform.sh"
# launchd runs the installed copy (~/.claude/hooks/afx-guard) with no AFX_GUARD_DIR, and that dir holds only part of the guard. Scripts that live only in the
# guard export (~/.afx/afx-guard) were skipped silently. _afx_s_find <name> prints the first existing path in _AFX_S_DIR, then the export; none found -> the _AFX_S_DIR path.
_AFX_S_EXPORT="${AFX_GUARD_EXPORT_DIR:-$(afx_home afx-guard)}"
_afx_s_find() { if [ -e "$_AFX_S_DIR/$1" ]; then printf '%s' "$_AFX_S_DIR/$1"; elif [ -e "$_AFX_S_EXPORT/$1" ]; then printf '%s' "$_AFX_S_EXPORT/$1"; else printf '%s' "$_AFX_S_DIR/$1"; fi; }

# Single per-machine destination: env, then machine.conf `root=` (launchd has no env), then default.
_MC_ROOT=$(sed -n 's/^clones=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)   # clones= (2026-11-19) wins over root=
[ -n "$_MC_ROOT" ] || _MC_ROOT=$(sed -n 's/^root=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
ROOT="${AFX_CLONES_ROOT:-${_MC_ROOT:-$(afx_platform_clones_root)}}"
ROOT="${ROOT/#\~/$HOME}"
MACH="${AFX_MACHINE:-$(afx_platform_os)}"
REPORT="${AFX_SWEEP_REPORT:-$(dirname "$ROOT")/_readiness/FRAGMENTS_LATEST.md}"
STATE="$ROOT/.caches/afx-sweep"
# Status that must survive a privacy-blocked ~/Downloads: kept under ~/.claude (not TCC-protected).
# The briefing and status line read this, so a blind sweep is visible instead of silently stale.
STATUS="$HOME/.claude/hooks/afx-guard/sweep-status"
mkdir -p "$(dirname "$STATUS")"
if ! ls "$ROOT" >/dev/null 2>&1 || [ -z "$(ls "$ROOT" 2>/dev/null)" ]; then
  printf 'BLIND %s: cannot read %s (macOS privacy protection on a background job). Grant /bin/bash Full Disk Access or move the AFX root out of ~/Downloads. Nothing was audited or preserved.\n' "$(date '+%Y-%m-%d %H:%M')" "$ROOT" > "$STATUS"
  exit 3
fi
mkdir -p "$STATE" "$(dirname "$REPORT")"
now=$(date +%s)
due() { # due <stamp> <seconds>
  local last=0; [ -f "$STATE/$1" ] && last=$(cat "$STATE/$1" 2>/dev/null || echo 0)
  [ $(( now - last )) -ge "$2" ]
}
# Remote-wake bundling (owner 2026-11-29: "we must limit any costs"): everything that touches a billed app (the Replit step of the consolidation, the KPI POST to the hub)
# runs only on the CONSOLIDATOR machine (machine.conf `consolidator=true`) and only in the 09:00-09:15 local window, so all wakes happen together once a day. The sweep ticks every
# 2 h, so a 15 minute window can be missed: a stamp older than 48 h counts as a missed window and lets the next tick run it (catch-up). AFX_SWEEP_LOCAL_HM (HHMM) is the test clock.
_SW_CONF="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
sweep_consolidator() { [ "$(sed -n 's/^consolidator=//p' "$_SW_CONF" 2>/dev/null | head -1 | tr -d '\r ')" = true ]; }
sweep_in_window() { local hm; hm="${AFX_SWEEP_LOCAL_HM:-$(date +%H%M)}"; hm=$((10#$hm)); [ "$hm" -ge 900 ] && [ "$hm" -le 915 ]; }
sweep_remote_ok() { # sweep_remote_ok <stamp>: this tick may wake billed apps
  sweep_consolidator || return 1
  sweep_in_window && return 0
  # catch-up: a window missed for 48 h (the stamp, or for a machine that never ran it the first tick seen here, is older than that)
  local last=0 wc; [ -f "$STATE/$1" ] && last=$(cat "$STATE/$1" 2>/dev/null || echo 0)
  [ -f "$STATE/wake-clock" ] || echo "$now" > "$STATE/wake-clock"; wc=$(cat "$STATE/wake-clock" 2>/dev/null || echo "$now")
  [ "$wc" -gt "$last" ] && last="$wc"
  [ $(( now - last )) -ge 172800 ]
}

tmp="$REPORT.tmp.$$"
{
  echo "# Fragment sweep: $MACH, $(date '+%Y-%m-%d %H:%M %Z')"
  echo
  echo "Generated by scripts/afx-guard/afx-sweep.sh. Policy: docs/AFX_WORKING_LOCATIONS.md."
  echo
  # Control-plane heartbeat (Phase 1): additive, best-effort; a failure is logged, never aborts the sweep.
  hb=$("$(_afx_s_find afx-orchestrate.sh)" heartbeat 2>&1) && echo "Heartbeat: $hb" || echo "Heartbeat failed (ignored): $hb"
  echo
  # Runs first (owner 2026-10-20): it is a light file copy, so it must not wait behind the fragment audit and the
  # daily census (up to 40 min) or be skipped when preflight says the machine is busy.
  # Self-update: reinstall the guard when hub main has a newer copy, so a rule merged once
  # reaches every machine within 2h. Reads origin/main via git objects only (the hub main
  # checkout's working tree is never touched), exported to a temp dir and installed from there.
  # machine.conf hub= for nested layouts (the Lenovo keeps the hub under AFX Group\05_TE\AFX Code); flat _clones default.
  _MC_HUB=$(sed -n 's/^hub=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)
  # afx-hub-path.sh (installed beside this script) finds the hub under either name; the inline fallback keeps an old install working.
  if [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ]; then . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh"; HUB="$(AFX_CLONES_ROOT="$ROOT" afx_hub_path)"
  else HUB="${AFX_HUB:-${_MC_HUB:-$ROOT/afx-hub}}"; [ -d "$HUB" ] || HUB="$ROOT/afx-holding-group"; fi   # name-lint: ok
  if [ -d "$HUB/.git" ] && afx_platform_timeout 60 git -C "$HUB" fetch -q origin main 2>/dev/null; then
    new=$(git -C "$HUB" rev-parse --short origin/main:scripts/afx-guard 2>/dev/null)
    have=$(cat "$STATE/guard-tree" 2>/dev/null)
    if [ -n "$new" ] && [ "$new" != "$have" ]; then
      echo
      echo "## Guard self-update"
      tmpd=$(mktemp -d)
      sha=$(git -C "$HUB" rev-parse --short origin/main)
      if git -C "$HUB" archive origin/main scripts/afx-guard | tar -x -C "$tmpd" && AFX_SOURCE_SHA="$sha" bash "$tmpd/scripts/afx-guard/afx-install-claude-hooks.sh" 2>&1; then
        echo "$new" > "$STATE/guard-tree"; echo "installed guard tree $new from origin/main $sha"
        printf '%s %s guard tree %s -> %s (hub %s)\n' "$(date '+%Y-%m-%d %H:%M')" "$MACH" "${have:-none}" "$new" "$sha" >> "$(dirname "$REPORT")/GUARD_UPDATES.log"
      else echo "guard self-update FAILED (kept the installed copy)"; fi
      rm -rf "$tmpd"
    fi
  fi

  # Rules propagation (owner 2026-11-16, docs: ops/RULES_PROPAGATION.md): everything the hub says about THIS machine that is not a hook file.
  # Light, read-only against the hub checkout (origin/main objects only), a failure is logged and never aborts the sweep. Before the busy check on purpose.
  #  1. the bootstrap export ~/.afx/afx-guard (what afx-land, afx-propagate and afx-sync-clones run from); only the hourly autorefresh did this, and
  #     the Lenovo has no autorefresh task, so it depended on a landing happening on this machine
  #  2. ~/.claude/skills (afx-playbook and the other managed skills); same story, it was 7 weeks old on the Lenovo
  #  3. machine.conf budget thresholds from registry/fleet.json, and the machine rules block in ~/.claude/CLAUDE.md (afx-machine-sync.mjs)
  if [ -d "$HUB/.git" ]; then
    echo
    echo "## Rules propagation"
    [ -f "$(_afx_s_find afx-guard-refresh.sh)" ] && bash "$(_afx_s_find afx-guard-refresh.sh)" --export-only --repo "$HUB" 2>&1 | tail -1
    [ -f "$(_afx_s_find afx-skills-sync.sh)" ] && bash "$(_afx_s_find afx-skills-sync.sh)" --apply --hub "$HUB" 2>&1 | tail -1
    if [ -f "$(_afx_s_find afx-machine-sync.mjs)" ] && command -v node >/dev/null 2>&1; then
      AFX_HUB="$HUB" node "$(_afx_s_find afx-machine-sync.mjs)" --apply 2>&1 | tail -4
    fi
  fi

  # R84 (a) machine heartbeat + (b2) crash recovery. Light, before the busy check on purpose. The heartbeat writes ~/.afx/state/heartbeat.json, copies it to
  # _docs/fleet/heartbeat/ and raises the alerts (its hub POST stays off unless machine.conf heartbeat_post=on). Recovery REPORTS (dry run) every cycle and
  # applies (commit dirty wip/ work, push unpushed, mark dead landings, release stale claims) only when machine.conf says recover_apply=on.
  if [ -f "$(_afx_s_find afx-heartbeat.sh)" ]; then
    echo
    echo "## Heartbeat (R84 a)"
    echo '```'
    afx_platform_timeout 120 bash "$(_afx_s_find afx-heartbeat.sh)" 2>&1 | tail -8
    echo '```'
  fi
  # Hub ops control plane executor (owner 2026-11-29): pulls this machine's commands from the hub, runs the allow-listed ones, posts the agent snapshot. At most one
  # cycle per 5 minutes (its own stamp), off unless machine.conf ops_commands=1, silent without hub_url + device token. Same light slot as the heartbeat.
  if [ -f "$(_afx_s_find afx-ops-commands.sh)" ]; then
    echo
    echo "## Ops commands (hub control plane)"
    echo '```'
    afx_platform_timeout 900 bash "$(_afx_s_find afx-ops-commands.sh)" 2>&1 | tail -12
    echo '```'
  fi
  if [ -f "$(_afx_s_find afx-recover.sh)" ]; then
    _ra=""; [ "$(sed -n 's/^recover_apply=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1 | tr -d '\r')" = on ] && _ra="--apply"
    echo
    echo "## Recover preserve (R84 b2, ${_ra:+apply}${_ra:-dry-run report})"
    echo '```'
    AFX_CLONES_ROOT="$ROOT" afx_platform_timeout 600 bash "$(_afx_s_find afx-recover.sh)" preserve $_ra 2>&1 | tail -25
    echo '```'
  fi

  if ! "$(_afx_s_find afx-preflight.sh)" --clones-root "$ROOT" >/dev/null 2>&1; then
    echo "**Skipped:** preflight says the machine is busy (load/disk). Next run retries."
    exit 0
  fi

  echo "## Stale uncommitted work (2h notice / 4h warn / 8h preserve)"
  echo '```'
  find "$ROOT" -mindepth 3 -maxdepth 4 -type d -path "*/.claude/worktrees/*" 2>/dev/null | while IFS= read -r wt; do
    [ -e "$wt/.git" ] || continue
    "$(_afx_s_find afx-where-am-i.sh)" "$wt" 2>&1 >/dev/null
  done
  echo '```'
  echo
  echo "## Fragments (unpushed, stashes, dirty, stray)"
  echo '```'
  afx_platform_timeout 1200 nice -n 15 "$(_afx_s_find afx-fragment-audit.sh)" "$ROOT" 2>&1
  echo '```'

  # Branch census (daily): classify every remote branch of every registered repo against its default branch and
  # check the registry against reality (afx-branch-census.sh). Report-only; needs allforx-projects.json, so it runs
  # on the machines that have the registry (the Windows PC) and is skipped elsewhere.
  CREG="${AFX_REGISTRY:-}"
  if [ -z "$CREG" ]; then [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ] && . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" 2>/dev/null; if command -v afx_registry_path >/dev/null 2>&1; then _c="$(afx_registry_path)" && CREG="$_c"; fi; fi
  if [ -n "$CREG" ] && due census 86400; then
    CENSUS_OUT="$(dirname "$REPORT")/BRANCH_CENSUS_LATEST.md"
    echo
    echo "## Branch census (daily)"
    if afx_platform_timeout 2400 nice -n 15 "$(_afx_s_find afx-branch-census.sh)" --registry "$CREG" --registry-check --scan-root "$ROOT" --out "$CENSUS_OUT" >/dev/null 2>&1; then
      echo "$now" > "$STATE/census"; echo "written: $CENSUS_OUT"; grep -m1 '^Flagged items' "$CENSUS_OUT"
    else echo "census failed or timed out (report-only; retried next day)"; fi
  fi

  # Nightly consolidation (R76 phase 2, owner 2026-11-19: no fragmented code, maintained automatically every day): the existing sweep runs the timer wrapper once
  # a day, so NO extra scheduled task is needed on either machine. The wrapper keeps its own posture gate (live machines only), load check and single-run lock.
  if [ ! -f "$(_afx_s_find afx-consolidate-timer.sh)" ]; then
    echo
    echo "## Consolidate: SKIPPED (afx-consolidate-timer.sh not found in $_AFX_S_DIR, $_AFX_S_EXPORT)"
    mkdir -p "$(afx_home alerts)" 2>/dev/null
    printf '%s sweep: consolidate SKIPPED, afx-consolidate-timer.sh not found in %s or %s\n' "$(date '+%Y-%m-%d %H:%M')" "$_AFX_S_DIR" "$_AFX_S_EXPORT" > "$(afx_home alerts)/sweep-consolidate-skipped.txt" 2>/dev/null
  elif ! sweep_consolidator; then
    echo
    echo "## Consolidate: skipped (this machine is not the consolidator: set consolidator=true in machine.conf on the ONE machine that should run it)"
  elif due consolidate 86400 && ! sweep_remote_ok consolidate; then
    echo
    echo "## Consolidate: waiting for the 09:00-09:15 local window (all remote wakes are bundled into it; catch-up after 48 h)"
  elif due consolidate 86400; then
    rm -f "$(afx_home alerts)/sweep-consolidate-skipped.txt" 2>/dev/null
    echo
    echo "## Consolidate (daily, apply)"
    echo '```'
    afx_platform_timeout 14400 nice -n 15 bash "$(_afx_s_find afx-consolidate-timer.sh)" 2>&1 | tail -5; echo "$now" > "$STATE/consolidate"
    tail -12 "$(afx_home logs)/consolidate-timer.log" 2>/dev/null
    [ -f "$(_afx_s_find afx-autoland.sh)" ] && afx_platform_timeout 14400 nice -n 15 bash "$(_afx_s_find afx-autoland.sh)" --scheduled --apply 2>&1 | tail -8   # R84 f: L2 auto-land (consolidator only, own gates)
    [ -f "$(_afx_s_find afx-lifecycle-tick.sh)" ] && bash "$(_afx_s_find afx-lifecycle-tick.sh)" 2>&1 | tail -6   # lifecycle controls: expiries, cost, live sessions, timers drift (read-only, never fails the sweep)
    echo '```'
  fi

  # Production drift (daily, MAX-1129-A06): is any live build behind main? The wrapper keeps its own daily stamp, writes
  # ~/.afx/alerts/prod-drift.txt and posts each distinct drift state to the board once (both machines share the board, so one post).
  if [ -f "$(_afx_s_find afx-prod-drift-daily.sh)" ]; then
    echo
    echo "## Production drift (daily)"
    afx_platform_timeout 600 bash "$(_afx_s_find afx-prod-drift-daily.sh)" 2>&1 | tail -15
  fi

  # KPI publish (god-mode AI-efficiency): generate the efficiency envelope to a TEMP file (the repo
  # is never touched, nothing is git-pushed -- protected main rejects that) and POST it to the live
  # hub, signed with the AFX hub-keys scheme (purpose "kpi"): NO separate KPI secret. Best-effort: every
  # failure is reported and the sweep carries on. Needs this machine's hub key and the hub URL, each from
  # env (AFX_HUB_KEY / AFX_HUB_URL), else machine.conf `hub_key=` / `hub_url=` (read like `root=` above);
  # skips cleanly with one line when either is absent. The key goes to the signer through its environment
  # only, and the signature headers to curl on stdin (-K -): neither is ever in argv or the report.
  _MC_HKEY=$(sed -n 's/^hub_key=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1 | tr -d '\r')
  _MC_HURL=$(sed -n 's/^hub_url=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1 | tr -d '\r')
  KPI_HUB_KEY="${AFX_HUB_KEY:-$_MC_HKEY}"
  KPI_HUB_URL="${AFX_HUB_URL:-$_MC_HURL}"
  KPI_PATH="/api/admin/ai-efficiency"
  # Cost posture (owner directive 2026-10-21): each POST wakes the paid hub app, and two machines sent. At most one POST per day, whatever the posture. The stamp is written after every attempt that
  # reached curl (success or not), so a failing hub is not hit every 2 h cycle; override the floor with AFX_KPI_FLOOR_S (tests).
  KPI_POSTURE=$(afx_posture_resolve | cut -d' ' -f1)
  # 2026-11-29: a 24 h floor in EVERY posture (was 6 h when live), sent only from the consolidator machine inside the 09:00-09:15 window (sweep_remote_ok).
  KPI_FLOOR_S="${AFX_KPI_FLOOR_S:-86400}"
  PUB="$HUB/scripts/afx-guard/afx-publish-kpis.sh"
  SIGNER="$(_afx_s_find afx-kpi-sign.mjs)"
  echo
  if [ -z "$KPI_HUB_KEY" ] || [ -z "$KPI_HUB_URL" ]; then
    echo "## KPI publish: skipped (no hub_key/hub_url: set AFX_HUB_KEY + AFX_HUB_URL or hub_key=/hub_url= in machine.conf; see HUMAN_ACTIONS.md)"
  elif ! sweep_consolidator; then
    echo "## KPI publish: skipped (not the consolidator machine; consolidator=true in machine.conf names the one that sends)"
  elif ! due kpi-sent "$KPI_FLOOR_S"; then
    echo "## KPI publish: skipped (already sent within the last $((KPI_FLOOR_S/3600))h; posture $KPI_POSTURE; stamp $STATE/kpi-sent)"
  elif ! sweep_remote_ok kpi-sent; then
    echo "## KPI publish: waiting for the 09:00-09:15 local window (bundled with the other remote wakes; catch-up after 48 h)"
  elif [ ! -x "$PUB" ] || [ ! -f "$SIGNER" ] || ! command -v curl >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    echo "## KPI publish: skipped (publisher, signer, curl or node missing)"
  else
    echo "## KPI publish (god-mode AI-efficiency)"
    kpitmp=$(mktemp "${TMPDIR:-/tmp}/afx-kpi.XXXXXX"); chmod 600 "$kpitmp"
    if afx_platform_timeout 90 bash "$PUB" --out "$kpitmp" >/dev/null 2>&1 && [ -s "$kpitmp" ]; then
      kpihdrs=$(AFX_HUB_KEY="$KPI_HUB_KEY" afx_platform_timeout 20 node "$SIGNER" --venture ops-sweep --path "$KPI_PATH" --body "$kpitmp" 2>/dev/null)
      if [ -z "$kpihdrs" ]; then
        echo "kpi-publish: signing failed (check hub_key) -- skipped (best-effort)"
      else
        kpicode=$(printf '%s\n' "$kpihdrs" | sed 's/^\(.*\)$/header = "\1"/' \
          | afx_platform_timeout 60 curl -sS -K - --max-time 30 -o /dev/null -w '%{http_code}' \
              -X POST -H 'Content-Type: application/json' --data-binary "@$kpitmp" "${KPI_HUB_URL%/}$KPI_PATH" 2>/dev/null)
        kpirc=$?
        echo "$now" > "$STATE/kpi-sent"
        echo "kpi-publish: curl exit=$kpirc http_status=${kpicode:-none}"
        case "${kpicode:-}" in
          200) echo "kpi-publish: published" ;;
          *)   echo "kpi-publish: NOT published (best-effort, sweep continues; retry after the daily window; posture $KPI_POSTURE)" ;;
        esac
      fi
    else echo "kpi-publish: generator errored or timed out -- skipped (best-effort)"; fi
    rm -f "$kpitmp"
  fi
  unset KPI_HUB_KEY _MC_HKEY

  # Neon compute budget (daily, consolidator only, 09:00 window): the Neon MANAGEMENT API does not wake a compute, so it is cheap. RED (>= 80% of a project's free CU-hours)
  # writes ~/.afx/alerts/neon-budget.txt for afx brief. Key: <afx home>/secrets/neon-api-key (no key = one SKIPPED line).
  if [ -f "$(_afx_s_find afx-neon-budget.sh)" ] && sweep_consolidator && due neon-budget 86400 && sweep_remote_ok neon-budget; then
    echo
    echo "## Neon compute budget (daily)"
    afx_platform_timeout 120 bash "$(_afx_s_find afx-neon-budget.sh)" 2>&1 | head -30; echo "$now" > "$STATE/neon-budget"
  fi

  if due preserve 28800; then
    echo
    echo "## Preserve (every 8h)"
    echo '```'
    afx_platform_timeout 1800 nice -n 15 "$(_afx_s_find afx-preserve-all.sh)" "$MACH" "$ROOT" 2>&1 && echo "$now" > "$STATE/preserve"
    echo '```'
  fi

  # Git integrity (weekly, read-only): the 2026-09-27 NTFS/Drive incident left a corrupt pack in the Lenovo hub clone
  # that went unnoticed until a checkout failed on 2026-10-20. fsck --connectivity-only reads every object's links;
  # failures go to the report and to ~/.claude/hooks/afx-guard/git-integrity, which the session briefing shows in red.
  # Cloudflare bot-rule canary (every 6 h): one scraper-UA GET per venture zone, answered 403 by the edge so no Replit origin is touched.
  # A zone that stops blocking, loses its proxy or stops answering writes ~/.afx/alerts/cf-canary-<zone>.txt (shown in the briefing).
  if [ -x "$(_afx_s_find afx-zone-canary.sh)" ] && due cfcanary 21600; then
    echo
    echo "## Cloudflare bot-rule canary (6-hourly)"
    echo '```'
    afx_platform_timeout 300 bash "$(_afx_s_find afx-zone-canary.sh)" 2>&1 | tail -14 && echo "$now" > "$STATE/cfcanary"
    echo '```'
  fi
  # A BAD flag is re-checked on every sweep for just the flagged clones (2026-10-23: two clones were repaired and the briefing stayed red
  # until the next weekly run). Cheap, read-only; clears to OK only when every flagged clone passes now.
  GI0="$HOME/.claude/hooks/afx-guard/git-integrity"
  if [ -f "$GI0" ] && head -1 "$GI0" | grep -q '^BAD '; then
    still=""; for r in $(head -1 "$GI0" | sed 's/^BAD [^ ]* [^ ]*: *//'); do
      [ -d "$r/.git" ] || continue
      afx_platform_timeout 900 nice -n 15 git -C "$r" fsck --connectivity-only --no-dangling >/dev/null 2>&1 || still="$still $r"
    done
    if [ -z "$still" ]; then printf 'OK %s: previously flagged clones now pass\n' "$(date '+%Y-%m-%d %H:%M')" > "$GI0"; echo "## Git integrity: flagged clones repaired, flag cleared"
    else printf 'BAD %s:%s\n' "$(date '+%Y-%m-%d %H:%M')" "$still" > "$GI0"; fi
  fi
  if due fsck 604800; then
    echo
    echo "## Git integrity (weekly fsck --connectivity-only)"
    GI="$HOME/.claude/hooks/afx-guard/git-integrity"; bad=""; n=0
    while IFS= read -r g; do
      r=$(dirname "$g"); n=$((n+1))
      afx_platform_timeout 900 nice -n 15 git -C "$r" fsck --connectivity-only --no-dangling >/dev/null 2>&1 || bad="$bad $r"
    done < <(find "$ROOT" -mindepth 2 -maxdepth 5 -type d -name .git -not -path "*/node_modules/*" -not -path "*/.claude/worktrees/*" 2>/dev/null)
    if [ -n "$bad" ]; then
      printf 'BAD %s:%s\n' "$(date '+%Y-%m-%d %H:%M')" "$bad" > "$GI"; echo "FAILED:$bad (of $n clones). Do not gc or prune; see docs/AFX_SESSION_QUICKSTART.md troubleshooting."
    else
      printf 'OK %s: %s clones\n' "$(date '+%Y-%m-%d %H:%M')" "$n" > "$GI"; echo "OK: $n clones"
    fi
    echo "$now" > "$STATE/fsck"
  fi

  if [ -f "$(_afx_s_find afx-home-audit.sh)" ] && due home-audit 604800; then
    echo
    echo "## Three places audit (R83, weekly; --apply prunes only expired set-aside, extra guard backups and empty worktree shells)"
    afx_platform_timeout 300 bash "$(_afx_s_find afx-home-audit.sh)" --apply 2>&1 | head -60
    echo "$now" > "$STATE/home-audit"
  fi

  if due prune 604800 && command -v pnpm >/dev/null 2>&1; then
    echo
    echo "## pnpm store prune (weekly)"
    echo '```'
    afx_platform_timeout 900 nice -n 15 pnpm store prune 2>&1 | tail -3 && echo "$now" > "$STATE/prune"
    echo '```'
  fi

  if due secret-scan-refs 604800 && [ -f "$(_afx_s_find afx-secret-scan-refs.sh)" ] && grep -qx 'secret_scan_refs=1' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null; then
    echo
    echo "## Secret scan over origin branches and archive tags (weekly, read-only; hits go to $(afx_home owner-list.txt), path + rule only)"
    echo '```'
    _ssf="$(mktemp)"; afx_platform_timeout 3300 nice -n 15 bash "$(_afx_s_find afx-secret-scan-refs.sh)" --scheduled >/dev/null 2>"$_ssf"; _ssrc=$?
    tail -3 "$_ssf"; rm -f "$_ssf"
    # exit 0 or 1 (hits listed in the owner list) means the scan ran; any other exit is a failure and is retried next sweep
    case "$_ssrc" in 0|1) echo "$now" > "$STATE/secret-scan-refs" ;; *) echo "secret scan failed (exit $_ssrc); will retry" ;; esac
    echo '```'
  fi

  # Official offline backup (opt-in, daily): backup_bundles=<dir> in machine.conf; one `git bundle` of origin/main per clone (afx-backup-bundles.sh).
  _bb=$(sed -n 's/^backup_bundles=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1 | tr -d '\r'); _bb="${_bb/#\~/$HOME}"
  if [ -n "$_bb" ] && [ -f "$(_afx_s_find afx-backup-bundles.sh)" ] && due backup-bundles 86400; then
    echo
    echo "## Backup bundles (daily, opt-in backup_bundles=; read-only on the clones)"
    echo '```'
    afx_platform_timeout 1800 nice -n 15 bash "$(_afx_s_find afx-backup-bundles.sh)" --clones-root "$ROOT" --to "$_bb" 2>&1 | tail -40 && echo "$now" > "$STATE/backup-bundles"
    echo '```'
  fi

  if due sprint-sweep 604800 && command -v node >/dev/null 2>&1 && [ -f "$(_afx_s_find afx-sprint-sweep.mjs)" ]; then
    echo
    echo "## Sprint sweep (weekly, report only; nothing is edited or closed)"
    echo '```'
    if _ss="$(afx_platform_timeout 60 node "$(_afx_s_find afx-sprint-sweep.mjs)" 2>&1)"; then printf '%s\n' "$_ss" | head -12; echo "$now" > "$STATE/sprint-sweep"; else echo "sprint sweep failed (not recorded as done): $(printf '%s' "$_ss" | head -2)"; fi
    node "$(_afx_s_find afx-sprint-reminders.mjs)" --who owner --max 5 2>/dev/null
    echo '```'
  fi
  # Proof ledger (weekly, read-only): one dated line of proof per afx-group repo (afx-proof-ledger.sh: git ls-remote, gh pr list, gh api trees;
  # no production, Neon or app traffic). Stamp in the sweep cache; the stamp is written only after a successful run, so a failure retries next cycle.
  if due proof-ledger 604800 && command -v gh >/dev/null 2>&1 && command -v node >/dev/null 2>&1 && [ -f "$(_afx_s_find afx-proof-ledger.sh)" ]; then
    echo
    echo "## Proof ledger (weekly, read-only)"
    echo '```'
    if _pl="$(afx_platform_timeout 300 bash "$(_afx_s_find afx-proof-ledger.sh)" 2>&1)"; then printf '%s\n' "$_pl" | tail -3; echo "$now" > "$STATE/proof-ledger"; else echo "proof ledger failed (not recorded as done): $(printf '%s' "$_pl" | tail -1)"; fi
    echo '```'
  fi
  # R85 sprint v2: the machine's generated sprint view (~/Downloads/AFX_<MACHINE>_MASTER_SPRINT.csv/.md) is rebuilt every run (read-only on the clones, one line);
  # the daily stamp (Done + merge sha for merged PRs, archive of closed rows, one commit per repo through the landing queue) runs on the consolidator inside the 09:00-10:59 window.
  if command -v node >/dev/null 2>&1 && [ -f "$(_afx_s_find afx-sprint-machine.mjs)" ]; then
    echo
    echo "## Sprint view (R85)"
    echo '```'
    afx_platform_timeout 120 node "$(_afx_s_find afx-sprint-machine.mjs)" --clones "$ROOT" 2>&1 | tail -3
    _hh="$(date +%H)"
    if [ "$_hh" -ge 9 ] && [ "$_hh" -le 10 ] && grep -q '^posture=live' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null && grep -q '^registry=macbook-pro-max' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null && [ -f "$(_afx_s_find afx-sprint-stamp.sh)" ]; then
      afx_platform_timeout 3000 nice -n 15 bash "$(_afx_s_find afx-sprint-stamp.sh)" --apply 2>&1 | tail -12
    fi
    echo '```'
  fi
} > "$tmp" 2>&1
if mv "$tmp" "$REPORT" 2>/dev/null || { cat "$tmp" > "$REPORT" 2>/dev/null && rm -f "$tmp"; }; then
  printf 'OK %s: %s\n' "$(date '+%Y-%m-%d %H:%M')" "$REPORT" > "$STATUS"
else
  mv "$tmp" "$HOME/.claude/hooks/afx-guard/FRAGMENTS_LATEST.md" 2>/dev/null
  printf 'BLIND %s: could not write %s (privacy protection); report kept at ~/.claude/hooks/afx-guard/FRAGMENTS_LATEST.md\n' "$(date '+%Y-%m-%d %H:%M')" "$REPORT" > "$STATUS"
fi
