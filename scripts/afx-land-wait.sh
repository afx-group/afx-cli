#!/bin/bash
# afx-land-wait.sh: block until a landing is final and print ONE result line with the right exit code (R64: stopped landings went unread for
# 30+ minutes; agents wrote ad hoc until-loops). Use it instead of polling a log by hand.
#   afx-land-wait.sh <status.json | log-file> [--timeout S] [--interval S]
# status.json = ~/.afx/land-status/<repo>-<branch>.json written by afx-land.sh (states running|landed|stopped).
# log-file    = a captured afx-land output: waits for the `afx-land: LANDED` or `afx-land: STOP (n)` line.
# Log mode also (2026-11-08, "tasks stall"): every --report-s (300) it prints ONE progress line: the queue position, holder, ETA and holder age read
# from the log's latest `queue: waiting for turn` line (afx-land-queue.sh), else the last log line; a LOUD `STUCK` line when the same holder has held
# the turn longer than --stuck-s (2700 = 45 min; the holder's own `holder_age=` when the line has it, else how long this wait has watched it);
# `LAND EXIT: n` is read as a final line too. A final line of `EXIT: 143`, `exited 143` or `no GATE_EXIT marker` (the repl killed the gate) prints
# `RE-RUN ONCE` for the caller: nothing is retried or merged here. A caller never ends its turn while a landing runs: it calls this script.
# Exit: 0 landed; the landing's own exit code (2..8) when stopped; 99 the landing process died without a final state; 124 timeout (default 3600 s);
#       64 usage. The one-line result goes to stdout: `LANDED ...` / `STOPPED (exit n): reason ... log: path` / `GONE ...` / `TIMEOUT ...`.
set -u
F=""; TMO=3600; IV=5; REP=300; STUCK=2700
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout) TMO="$2"; shift 2;;
    --interval) IV="$2"; shift 2;;
    --report-s) REP="$2"; shift 2;;
    --stuck-s) STUCK="$2"; shift 2;;
    -h|--help) sed -n '2,16p' "$0"; exit 0;;
    -*) echo "afx-land-wait: unknown flag $1 (afx-land-wait.sh --help for usage)" >&2; exit 2;;
    *) F="$1"; shift;;
  esac
done
[ -n "$F" ] || { echo "usage: afx-land-wait.sh <status.json|log-file> [--timeout S] [--interval S]" >&2; exit 64; }
case "$TMO$IV$REP$STUCK" in *[!0-9]*) echo "afx-land-wait: --timeout and --interval need whole seconds" >&2; exit 64;; esac
start=$(date +%s); lastrep=$start; seen_holder=""; seen_since=$start; stuck_said=""
jget() { sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" "$F" | head -1; }
jnum() { sed -n "s/.*\"$1\":\\([0-9]*\\).*/\\1/p" "$F" | head -1; }
infra_hint() {  # the repl killed the gate (exit 143 / no GATE_EXIT marker): the caller re-runs ONCE; nothing is retried or merged here
  # judged on the LAST gate-ish line only, so a 143 that a retry already got past does not tell the caller to re-run a real test failure
  if tr -d '\r' < "$F" | grep -vE 'LAND EXIT' | grep -E 'EXIT: [0-9]+|exited [0-9]+|exit [0-9]+|no GATE_EXIT marker' | tail -1 | grep -qE 'EXIT: 143|exited (143|97)|exit (143|97)|no GATE_EXIT marker'; then
    echo "RE-RUN ONCE: the gate was killed by the infrastructure (exit 143 / no GATE_EXIT marker), not by a test. Run the SAME afx-land command one more time; if it dies the same way, report the memory note and stop. Nothing was merged or retried by this script."
  fi
}
progress() {  # every REP seconds: queue position, ETA, holder age, STUCK; else the last log line
  local now ql holder hage el
  now=$(date +%s)
  ql=$(tr -d '\r' < "$F" | grep 'queue: waiting for turn' | tail -1)
  if [ -n "$ql" ]; then
    holder=$(printf '%s' "$ql" | sed -n 's/.*holder \([^ ]*\) .*/\1/p')
    hage=$(printf '%s' "$ql" | sed -n 's/.*holder_age=\([0-9]*\)s.*/\1/p')
    if [ "$holder" != "$seen_holder" ]; then seen_holder="$holder"; seen_since=$now; stuck_said=""; fi
    el=$(( now - seen_since )); hage="${hage:-0}"; [ "$hage" -lt "$el" ] && hage=$el
    if [ "$hage" -gt "$STUCK" ] && [ "$stuck_said" != "$holder" ]; then
      stuck_said="$holder"
      echo "STUCK !!! queue holder $holder has held the turn for ${hage}s (limit ${STUCK}s). Check it: afx-remote-ops.sh <VENTURE> procs; ask the holder's machine. Do not give up your ticket; do not merge around it."
    fi
  fi
  [ $(( now - lastrep )) -ge "$REP" ] || return 0
  lastrep=$now
  if [ -n "$ql" ]; then echo "WAITING $(( now - start ))s: ${ql#*afx-land: }"
  else echo "WAITING $(( now - start ))s: $(tr -d '\r' < "$F" | awk 'NF{l=$0} END{print substr(l,1,200)}')"; fi
}
while :; do
  if [ -f "$F" ]; then
    case "$F" in
      *.json)
        st=$(jget state)
        if [ "$st" = landed ]; then echo "LANDED $(jget repo) $(jget branch): $(jget reason) ($(jget time))"; exit 0; fi
        if [ "$st" = stopped ]; then
          c=$(jnum exit); case "$c" in ''|0) c=1;; esac
          echo "STOPPED (exit $c): $(jget reason) | repo $(jget repo) branch $(jget branch) log: $(jget log)"; exit "$c"
        fi
        if [ "$st" = running ]; then
          pid=$(jnum pid); if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then echo "GONE: $(jget repo) $(jget branch) landing process $pid is not running and wrote no final state"; exit 99; fi
        fi;;
      *)
        l=$(tr -d '\r' < "$F" | grep -E 'afx-land: (LANDED|STOP \([0-9]+\))|LAND EXIT: [0-9]+' | tail -1)
        case "$l" in
          *"afx-land: LANDED"*) echo "LANDED: ${l#*afx-land: }"; exit 0;;
          *"afx-land: STOP ("*) c=$(printf '%s' "$l" | sed -n 's/.*STOP (\([0-9]*\)).*/\1/p'); echo "STOPPED (exit ${c:-1}): $(printf '%s' "$l" | sed 's/^.*STOP ([0-9]*): //' | cut -c1-300) | log: $F"; infra_hint; exit "${c:-1}";;
          *"LAND EXIT: "*) c=$(printf '%s' "$l" | sed -n 's/.*LAND EXIT: \([0-9]*\).*/\1/p')
            if [ "${c:-1}" = 0 ]; then echo "LANDED: LAND EXIT: 0"; exit 0; fi
            echo "STOPPED (exit ${c:-1}): LAND EXIT: ${c:-1} | log: $F"; infra_hint; exit "${c:-1}";;
        esac
        progress;;
    esac
  fi
  [ $(( $(date +%s) - start )) -ge "$TMO" ] && { echo "TIMEOUT after ${TMO}s waiting for $F"; exit 124; }
  sleep "$IV"
done
