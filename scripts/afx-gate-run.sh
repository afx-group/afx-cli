#!/bin/bash
# afx-gate-run.sh <REPO> <label> -- <command...>: run ONE heavy command inside a gate slot and print its real exit code.
# This is the form the Claude policy hook recognises as "slot-wrapped" (heavy-work load gate honours the slots).
#
# Output discipline (token saving, deterministic, no model): the command's FULL output (secrets masked) goes to a log
# file and stdout carries only a digest from afx-digest.mjs plus three literal lines:
#   <digest: counts / failing names / last lines, chosen by command type>
#   LOG: <path>        LINES: <n>        EXIT: <rc>      (EXIT is always the last line)
# The digest never contains a verdict; the exit code is the command's own.
#   AFX_GATE_LOG=<path>       log file (default: $PWD/.gate-logs/<label>.log)
#   AFX_GATE_BASELINE=<file>  tsc baseline log -> adds net-new vs baseline to the digest
#   AFX_GATE_TYPE=<type>      force digest type: tsc|node-test|vitest|install|tail (default: auto from the command + log)
#   AFX_GATE_KIND=android     also take one of the Android sub-slots (heavy-android-N.lock; Lenovo: 1) on top of the shared pool slot
#   AFX_WORKER_CAP=<n>        override the computed worker cap (default max(1, cores / slots)); see afx-capacity.sh --worker-cap
#   AFX_GATE_VERBOSE=1        print everything as before (output streams to stdout, then "EXIT: <rc>"); no log file.
# Hung-gate watchdog (2026-10-28: gates sat 1-26 h at 0% CPU holding slots). While the command runs, the CPU time of its whole
# process tree is sampled; if it has not advanced AND nothing was written to the log for AFX_GATE_IDLE_MIN minutes, or the
# command passes AFX_GATE_MAX_MIN minutes of wall time, the tree is killed (TERM, KILL after 10 s), the slot is released, the line
# "AFX-GATE-HUNG: killed after N min idle|wall-time (label, pid)" goes to the log and stdout, and the exit code is 124.
# The line ends with io_stall=<N>, the count of processes in uninterruptible I/O wait (afx-io-stall-check.sh --count; "n/a" if not measurable).
# A slow but busy gate (CPU or output advancing) is never killed. Without a usable `ps` (Git Bash) only the wall cap applies.
#   AFX_GATE_IDLE_MIN=15      idle minutes before the kill (0 disables)        AFX_GATE_MAX_MIN=90   wall-time cap in minutes (0 disables)
#   AFX_GATE_SAMPLE_S=60      CPU sample interval                              AFX_GATE_IDLE_CPU_CS=50  CPU growth per sample (1/100 s) that counts as busy
#   AFX_GATE_IDLE_S / AFX_GATE_MAX_S   same limits in seconds (tests; take precedence over the _MIN knobs)
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
[ $# -ge 4 ] && [ "$3" = "--" ] || { echo "usage: afx-gate-run.sh <REPO> <label> -- <command...>" >&2; exit 2; }
. "$D/afx-gate-slots.sh"
REPO="$1"; LABEL="$2"; shift 3
OWNS_GATE_SLOT=0
if [ "${AFX_IN_GATE_SLOT:-0}" != 1 ]; then
  afx_gate_acquire "$REPO" "$LABEL" || exit 97
  OWNS_GATE_SLOT=1
fi
export AFX_IN_GATE_SLOT=1   # nested gate commands reuse the already-held slot
# D1 worker caps (owner decision 2026-11-19): this job gets its share of the cores, max(1, floor(cores / slots)), so N concurrent jobs do not each start a worker per core.
# Exports VITEST_MAX_WORKERS/THREADS/FORKS, AFX_NODE_TEST_CONCURRENCY, JEST_WORKERS, METRO_MAX_WORKERS, AFX_WORKER_CAP and GRADLE_OPTS -Dorg.gradle.workers.max (afx-capacity.sh afx_capacity_export_caps).
if type afx_capacity_export_caps >/dev/null 2>&1; then afx_capacity_export_caps; fi
# Placeholder env for repos whose tests only need a variable to exist (KB-034/KB-039): gate-env-defaults.txt, never overriding a set value.
_GE_NAME="$(basename "$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" 2>/dev/null)" 2>/dev/null)"
[ -n "$_GE_NAME" ] && [ -d "$REPO" ] || _GE_NAME="$(basename "$REPO")"
if [ -f "${AFX_GATE_ENV_DEFAULTS:-$D/gate-env-defaults.txt}" ]; then
  while IFS='|' read -r _ge_repo _ge_var _ge_val; do
    case "$_ge_repo" in ''|'#'*) continue;; esac
    [ "$_ge_repo" = "$_GE_NAME" ] || [ "$_ge_repo" = "$(basename "$REPO")" ] || continue
    [ -z "${!_ge_var:-}" ] && export "$_ge_var=$_ge_val"
  done < "${AFX_GATE_ENV_DEFAULTS:-$D/gate-env-defaults.txt}"
fi
unset _GE_NAME _ge_repo _ge_var _ge_val
SAFE="$(printf '%s' "$LABEL" | tr -c 'A-Za-z0-9._-' '_')"
VERBOSE="${AFX_GATE_VERBOSE:-0}"
LOG="${AFX_GATE_LOG:-$PWD/.gate-logs/$SAFE.log}"
if [ "$VERBOSE" != 1 ] && ! mkdir -p "$(dirname "$LOG")" 2>/dev/null; then LOG="${TMPDIR:-/tmp}/afx-gate-$SAFE.$$.log"; fi
. "$D/afx-proc-tree.sh"
. "$D/afx-platform.sh"
_num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }
# A10 (2026-11-29): a command that only polls a remote gate (afx-remote-gate.sh) has no local CPU and prints between steps, so 15 idle minutes is normal for it: default 60
# (it also prints a heartbeat line every 2 minutes, which counts as output). An explicit AFX_GATE_IDLE_MIN or AFX_GATE_IDLE_S always wins.
_IDLE_DEF=15; case " $* " in *afx-remote-gate*) _IDLE_DEF=60;; esac
IDLE_S="$(_num "${AFX_GATE_IDLE_S:-}" "$(( $(_num "${AFX_GATE_IDLE_MIN:-}" "$_IDLE_DEF") * 60 ))")"
MAX_S="$(_num "${AFX_GATE_MAX_S:-}" "$(( $(_num "${AFX_GATE_MAX_MIN:-}" 90) * 60 ))")"
SAMPLE_S="$(_num "${AFX_GATE_SAMPLE_S:-}" 60)"; [ "$SAMPLE_S" -ge 1 ] || SAMPLE_S=1
CPU_THR="$(_num "${AFX_GATE_IDLE_CPU_CS:-}" 50)"
HUNGF="$(mktemp "${TMPDIR:-/tmp}/afx-gate-hung.XXXXXX")"; : > "$HUNGF"
ACT="$LOG"
if [ "$VERBOSE" = 1 ]; then ACT="$(mktemp "${TMPDIR:-/tmp}/afx-gate-act.XXXXXX")"; else : > "$LOG"; fi
_fsize() { wc -c < "$1" 2>/dev/null | tr -d ' '; }
exec 3<&0
# The command runs in a backgrounded subshell so a watcher can kill its tree; stdin is passed through via fd 3.
if [ "$VERBOSE" = 1 ]; then
  ( "$@" 2>&1 | tee "$ACT"; exit "${PIPESTATUS[0]}" ) <&3 &
else
  ( "$@" 2>&1 | "$D/afx-mask-secrets.sh" > "$LOG"; exit "${PIPESTATUS[0]}" ) <&3 &
fi
CMDPID=$!
exec 3<&-
WATCHPID=""
if [ "$IDLE_S" -gt 0 ] || [ "$MAX_S" -gt 0 ]; then
  (
    start=$(date +%s); last_prog=$start; prev_cpu=""; prev_size="$(_fsize "$ACT")"
    cpu_ok=0; [ "$IDLE_S" -gt 0 ] && afx_proc_tree_available && cpu_ok=1
    while kill -0 "$CMDPID" 2>/dev/null; do
      sleep "$SAMPLE_S"
      kill -0 "$CMDPID" 2>/dev/null || break
      now=$(date +%s); why=""
      if [ "$cpu_ok" = 1 ]; then
        snap="$(afx_proc_tree "$CMDPID")" || snap=""
        cpu="${snap%% *}"
        if [ -n "$cpu" ]; then
          if [ -z "$prev_cpu" ] || [ "$cpu" -lt "$prev_cpu" ] || [ $(( cpu - prev_cpu )) -ge "$CPU_THR" ]; then last_prog=$now; fi
          prev_cpu="$cpu"
        fi
        size="$(_fsize "$ACT")"; [ "$size" = "$prev_size" ] || { last_prog=$now; prev_size="$size"; }
        [ $(( now - last_prog )) -ge "$IDLE_S" ] && why="idle"
      fi
      [ -z "$why" ] && [ "$MAX_S" -gt 0 ] && [ $(( now - start )) -ge "$MAX_S" ] && why="wall-time"
      if [ -n "$why" ]; then
        if [ "$why" = idle ]; then mins=$(( (now - last_prog) / 60 )); else mins=$(( (now - start) / 60 )); fi
        # io_stall=<N>: processes in uninterruptible I/O wait right now ("n/a" where not measurable), so a killed gate says whether the machine was stalled (R23).
        ios="$(afx_platform_timeout 15 bash "$D/afx-io-stall-check.sh" --count 2>/dev/null)"; ios="$(_num "$ios" "n/a")"
        echo "AFX-GATE-HUNG: killed after $mins min $why ($LABEL, pid $CMDPID) io_stall=$ios" > "$HUNGF"
        pids="$(afx_proc_tree "$CMDPID" | cut -d' ' -f2-)"
        # shellcheck disable=SC2086
        afx_proc_kill_tree 10 $pids
        break
      fi
    done
  ) >/dev/null 2>&1 &
  WATCHPID=$!
fi
wait "$CMDPID"; rc=$?
[ -z "$WATCHPID" ] || { kill "$WATCHPID" 2>/dev/null; wait "$WATCHPID" 2>/dev/null; }
HUNG=""
if [ -s "$HUNGF" ]; then HUNG="$(cat "$HUNGF")"; rc=124; fi
rm -f "$HUNGF"
[ "$VERBOSE" != 1 ] || rm -f "$ACT"
[ -z "$HUNG" ] || { [ "$VERBOSE" = 1 ] || echo "$HUNG" >> "$LOG"; echo "$HUNG"; }
[ "$OWNS_GATE_SLOT" -eq 0 ] || afx_gate_release
if [ "$VERBOSE" = 1 ]; then echo "EXIT: $rc"; exit $rc; fi
N="$(wc -l < "$LOG" | tr -d ' ')"
DARGS=(--cmd "$*")
[ -n "${AFX_GATE_TYPE:-}" ] && DARGS+=(--type "$AFX_GATE_TYPE")
[ -n "${AFX_GATE_BASELINE:-}" ] && DARGS+=(--baseline "$AFX_GATE_BASELINE")
if command -v node >/dev/null 2>&1; then
  # The log is already masked and the digest only quotes it, so the digest is not masked again (the masker
  # would rewrite harmless "pass=2" counters).
  node "$D/afx-digest.mjs" "${DARGS[@]}" < "$LOG" || { echo "digest unavailable; last 40 lines:"; tail -n 40 "$LOG"; }
else
  echo "digest unavailable (no node); last 40 lines:"; tail -n 40 "$LOG"
fi
echo "LOG: $LOG"
echo "LINES: $N"
echo "EXIT: $rc"
exit $rc
