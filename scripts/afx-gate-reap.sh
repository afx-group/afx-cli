#!/bin/bash
# afx-gate-reap.sh: find (and optionally kill) HUNG gate-slot holders left by other sessions.
# Symptom: the machine crawls while load is low and `ls $AFX_GATE_DIR/heavy-gate*.lock` shows holders hours old
# (2026-10-28: a land-chore gate held a slot 26 h at 0% CPU, a test:chunks gate sat 1 h 12 m idle).
#
#   scripts/afx-guard/afx-gate-reap.sh            dry run (default): list every slot holder with age, label, worktree, CPU verdict
#   scripts/afx-guard/afx-gate-reap.sh --apply    kill ONLY hung holders' processes that belong to the current user; log each kill
#
# A holder is HUNG when its process tree (lock pid + descendants) shows no CPU growth over a sample window
# (AFX_GATE_REAP_SAMPLE_S, default 20 s; growth below AFX_GATE_IDLE_CPU_CS=50 centiseconds counts as idle) AND it is older than
# AFX_GATE_REAP_MIN_AGE_MIN (default 30) AND either an earlier run of this script already saw it idle for >= AFX_GATE_IDLE_MIN
# minutes (default 15; state kept in <gate dir>/gate-reap-state/) or its age is past 2 x AFX_GATE_MAX_MIN (default 180 min,
# i.e. beyond the hard cap the gate watchdog would have enforced). Run it twice, 15+ minutes apart, or on a schedule.
# A tree with ANY process in uninterruptible disk wait (ps state U, or D on Linux), seen at either sample of a pass, counts as ACTIVE
# (2026-11-03: 90 node processes blocked on disk I/O were mistaken for a hang): it resets the idle clock and the verdict says why.
# A tree whose pid set changes between the two samples (new non-sleep processes: a test script forking short-lived children, whose CPU is not in the tree total) counts as ACTIVE too.
# The holder pid must still look like a gate (command contains afx-gate / afx_gate) or it is skipped as a reused pid.
# --apply: TERM, 10 s grace, KILL; appends to <gate dir>/gate-reaper.log (AFX_GATE_REAP_LOG); then removes the dead holder's slot lock file if it still names that pid. The Claude hook policy may block `kill` or demand the
# owner's words (AFX_OWNER_OK="<owner words>" on that one command): that is the policy working, do not route around it.
# Test knobs: AFX_GATE_REAP_MIN_AGE_S, AFX_GATE_IDLE_S, AFX_GATE_MAX_S (seconds). Exit: 0 ok, 2 usage. Portable bash; needs a usable ps.
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
APPLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --help|-h) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]:-$0}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: afx-gate-reap.sh [--apply]" >&2; exit 2 ;;
  esac
done
. "$D/afx-platform.sh"
. "$D/afx-proc-tree.sh"
GATE_DIR="${AFX_GATE_DIR:-${AFX_CLONES_ROOT:-$(afx_platform_clones_root)}/.caches/lead-agent}"
_num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }
IDLE_S="$(_num "${AFX_GATE_IDLE_S:-}" "$(( $(_num "${AFX_GATE_IDLE_MIN:-}" 15) * 60 ))")"
MAX_S="$(_num "${AFX_GATE_MAX_S:-}" "$(( $(_num "${AFX_GATE_MAX_MIN:-}" 90) * 60 ))")"
MIN_AGE_S="$(_num "${AFX_GATE_REAP_MIN_AGE_S:-}" "$(( $(_num "${AFX_GATE_REAP_MIN_AGE_MIN:-}" 30) * 60 ))")"
SAMPLE_S="$(_num "${AFX_GATE_REAP_SAMPLE_S:-}" 20)"
CPU_THR="$(_num "${AFX_GATE_IDLE_CPU_CS:-}" 50)"
LOGF="${AFX_GATE_REAP_LOG:-$GATE_DIR/gate-reaper.log}"
STATE="$GATE_DIR/gate-reap-state"
ME="$(id -u)"
afx_proc_tree_available || { echo "afx-gate-reap: ps -o pid,ppid,uid,time is unusable on this machine; cannot judge idleness" >&2; exit 0; }
ls "$GATE_DIR"/heavy-gate*.lock >/dev/null 2>&1 || { echo "afx-gate-reap: no slot lock files in $GATE_DIR"; exit 0; }

# pass 1: read holders, first CPU sample
H=""; n=0
for f in "$GATE_DIR"/heavy-gate*.lock; do
  [ -f "$f" ] || continue
  set -- $(cat "$f" 2>/dev/null); owner="${1:-?}"; pid="${2:-}"; iso="${3:-}"; shift 3 2>/dev/null; label="$*"
  case "$pid" in ''|*[!0-9]*) continue ;; esac
  kill -0 "$pid" 2>/dev/null || { echo "slot $(basename "$f"): holder pid $pid is dead (afx-lock reclaims it on next acquire)"; continue; }
  snap="$(afx_proc_tree "$pid" "$ME")" || continue
  n=$(( n + 1 )); eval "F_$n=\$f; P_$n=\$pid; I_$n=\$iso; L_$n=\$label; O_$n=\$owner; C0_$n=\${snap%% *}; S0_$n=\${snap#* }; W0_$n=\$(afx_proc_dwait \$pid)"
done
[ "$n" -gt 0 ] || { echo "afx-gate-reap: no live slot holders"; exit 0; }
sleep "$SAMPLE_S"

now=$(date +%s); hung=0
mkdir -p "$STATE" 2>/dev/null
i=1
while [ "$i" -le "$n" ]; do
  eval "f=\$F_$i; pid=\$P_$i; iso=\$I_$i; label=\$L_$i; owner=\$O_$i; c0=\$C0_$i; s0=\$S0_$i; w0=\$W0_$i"
  i=$(( i + 1 ))
  snap="$(afx_proc_tree "$pid" "$ME")" || { echo "slot $(basename "$f"): holder $pid ended during the sample"; continue; }
  c1="${snap%% *}"; pids="${snap#* }"; [ "$pids" != "$snap" ] || pids=""
  started="$(afx_platform_date_to_epoch "$iso" 2>/dev/null)"; [ -n "$started" ] || started="$now"
  age=$(( now - started ))
  wt="$(sed -n 's/.*"cwd":"\([^"]*\)".*/\1/p' "$GATE_DIR/gate-activity/$pid.json" 2>/dev/null | head -n 1)"; [ -n "$wt" ] || wt="?"
  delta=$(( c1 - c0 )); busy=0; { [ "$delta" -lt 0 ] || [ "$delta" -ge "$CPU_THR" ]; } && busy=1
  # uninterruptible disk wait (state U/D) at either sample: blocked on I/O, not hung
  w1="$(afx_proc_dwait "$pid")"; dw="$w0"; [ "${w1:-0}" -gt "${dw:-0}" ] && dw="$w1"; dwait=0
  [ "${dw:-0}" -gt 0 ] && { busy=1; dwait="$dw"; }
  # process churn: pids in the tree now that were not there at the first sample (the heartbeat `sleep` ignored). A test script that forks
  # hundreds of short-lived children (afx-land.test.sh) shows ~0 CPU growth in the TREE TOTAL: a child's CPU leaves the total when it exits.
  # 2026-11-11 evidence: a Hub row was killed as "cpu +3cs in 20s, idle observed 641s" while afx-land.test.sh ran, and the tree sampled during
  # that test changes pid every few seconds. New pids mean the gate is working, not hung.
  # Counted even when the CPU delta already marked the tree busy (a child exiting makes the tree total DROP, delta < 0): the verdict must still
  # name the churn, otherwise it reads as plain "cpu +-3cs" and the evidence is lost (2026-11-12 flake in afx-gate-watchdog-auto.test.sh 5d).
  churn=0
  for np in $pids; do
    case " $s0 " in *" $np "*) continue ;; esac
    cm="$(ps -o comm= -p "$np" 2>/dev/null)"; case "${cm##*/}" in ''|sleep) continue ;; esac
    churn=$(( churn + 1 ))
  done
  [ "$churn" -gt 0 ] && busy=1
  # remote-gate wrapper in the tree (afx-remote-gate.sh polls the repl with short ssh calls): the work and its CPU are on Replit, so a quiet
  # local tree is expected. Spared until the hard cap (age >= 2 x AFX_GATE_MAX_MIN) and by the wrapper's own deadline; the REMOTE half of
  # afx-gate-watchdog.sh judges the repl side. Why: 2026-11-11 hypothesis for kills at "idle observed 644s".
  rwrap="$(afx_proc_has_cmd "$pid" 'afx-remote-gate')"
  if [ "${rwrap:-0}" -gt 0 ] && { [ "$MAX_S" -le 0 ] || [ "$age" -lt $(( MAX_S * 2 )) ]; }; then busy=1; fi
  # idle-since state: the time of the last busy observation (or first sight)
  sf="$STATE/$pid"; since="$now"
  [ -f "$sf" ] && since="$(cat "$sf" 2>/dev/null)"; case "$since" in ''|*[!0-9]*) since="$now" ;; esac
  [ "$busy" = 1 ] && since="$now"
  echo "$since" > "$sf" 2>/dev/null
  idle_for=$(( now - since ))
  cmdline="$(ps -o command= -p "$pid" 2>/dev/null)"
  verdict="busy (cpu +${delta}cs in ${SAMPLE_S}s)"
  [ "$churn" -gt 0 ] && verdict="busy (spared: $churn new process(es) since the first sample, short-lived children; tree cpu +${delta}cs in ${SAMPLE_S}s)"
  [ "${rwrap:-0}" -gt 0 ] && [ "$busy" = 1 ] && [ "$dwait" = 0 ] && [ "$delta" -ge 0 ] && [ "$delta" -lt "$CPU_THR" ] && verdict="busy (spared: remote-gate wrapper in the tree, work runs on the repl; cpu +${delta}cs in ${SAMPLE_S}s)"
  [ "$dwait" -gt 0 ] && verdict="busy (spared: $dwait process(es) in uninterruptible disk wait, state U/D; cpu +${delta}cs in ${SAMPLE_S}s)"
  if [ "$busy" = 0 ]; then
    verdict="idle (cpu +${delta}cs in ${SAMPLE_S}s, idle observed ${idle_for}s)"
    if [ "$age" -ge "$MIN_AGE_S" ] && { [ "$idle_for" -ge "$IDLE_S" ] || { [ "$MAX_S" -gt 0 ] && [ "$age" -ge $(( MAX_S * 2 )) ]; }; }; then
      verdict="HUNG (${verdict})"; hung=$(( hung + 1 ))
      isgate=0; case "$cmdline" in *afx-gate*|*afx_gate*) isgate=1 ;; esac
      echo "$(basename "$f")  pid=$pid  age=$(( age / 60 ))m  label=$label  owner=$owner  worktree=$wt  $verdict"
      if [ "$isgate" = 0 ]; then echo "  SKIP: pid $pid does not look like a gate ('$cmdline'): possible pid reuse"
      elif [ -z "$pids" ]; then echo "  SKIP: no processes of uid $ME in the tree (not owned by this user)"
      elif [ "$APPLY" = 1 ]; then
        # shellcheck disable=SC2086
        afx_proc_kill_tree 10 $pids
        mkdir -p "$(dirname "$LOGF")" 2>/dev/null
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) killed slot=$(basename "$f") pid=$pid age=${age}s label=$label worktree=$wt pids=$pids" >> "$LOGF"
        rm -f "$sf" 2>/dev/null
        # release the slot: drop the lock file ONLY if it still names this dead holder (never a lock a new gate took meanwhile)
        if ! kill -0 "$pid" 2>/dev/null; then set -- $(cat "$f" 2>/dev/null); [ "${2:-}" = "$pid" ] && rm -f "$f" 2>/dev/null && echo "  slot lock $(basename "$f") released"; fi
        echo "  KILLED pids:$pids (logged to $LOGF)"
      else echo "  would kill pids:$pids (dry run; re-run with --apply)"; fi
      continue
    fi
  fi
  echo "$(basename "$f")  pid=$pid  age=$(( age / 60 ))m  label=$label  owner=$owner  worktree=$wt  $verdict"
done
echo "afx-gate-reap: $n holder(s), $hung hung$([ "$APPLY" = 1 ] || echo ' (dry run)')"
exit 0
