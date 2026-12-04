#!/bin/bash
# afx-io-stall-check.sh: is this machine stalled on disk I/O, or just busy? (R23)
# Observation (2026-10-28, 64 GB Mac): gates and tests crawled with an idle-looking CPU and `ps` showed 99 processes in state U
# (uninterruptible I/O wait): 98 node (88 under the clones tree) and fseventsd. Later measurement showed the same 99 U processes, all
# under a day old, with 138 node workers, 14 pnpm installs and 6/6 gate slots held, and pausing Google Drive did NOT drain them. So a high U
# count alone also fires on ordinary heavy load. This check therefore calls the machine STALLED only when the U count is high AND the
# U processes' CPU time barely grows over a short sample AND little work is runnable; otherwise it says "busy, not stalled" and reports the
# number of concurrent heavy workers. The cause of the original slowness is not proven; Google Drive, fileproviderd, Time Machine and
# Spotlight are listed as suspects only.
#
#   scripts/afx-guard/afx-io-stall-check.sh [--json] [--count] [--clones-root <dir>]
#     --json    machine-readable result
#     --count   print only the number of processes in uninterruptible state (or "n/a" where not measurable); no sampling; used by afx-gate-run.sh
# Counts processes whose ps state starts with U (macOS/BSD) or D (Linux), groups them by command and by whether the command line
# is under the clones root, lists suspects and checks whether the clones root sits in a cloud-synced or backed-up location.
#   AFX_IO_WARN=10       U count at which an idle sample gives WARN (exit 1)     AFX_IO_STALL=40   U count at which an idle sample gives STALLED (exit 2)
#   AFX_IO_SAMPLE_S=3    seconds between the two CPU samples (0 = no wait)       AFX_IO_IDLE_CS=50  max CPU growth of all U processes together
#                                                                                 over the sample, in 1/100 s, that still counts as idle
#   AFX_IO_RUNNABLE_MAX  runnable (state R) processes at or above which the machine counts as busy (default: cores / 2, at least 2)
#   AFX_IO_PS_CMD / AFX_IO_PS_CMD2  commands printing `ps -Ao pid=,stat=,pcpu=,time=,command=` style rows for sample 1 / 2 (tests; the
#                                   default is the real ps; sample 2 defaults to sample 1's command)
#   AFX_IO_OS            mac|linux|windows override (tests)       AFX_IO_NCPU  core count override (tests)
# Exit: 0 ok or busy-not-stalled (or not measurable here), 1 warn, 2 stalled. Windows Git Bash prints "not measurable here" and exits 0;
# look at Resource Monitor (Disk, "Disk Queue Length" and the busiest processes) and the OneDrive/Dropbox sync state instead.
# Only the OWNER changes Drive, Time Machine or Spotlight settings; this script and the agents never do.
set -u
DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$DIR/afx-platform.sh"
JSON=0; COUNT_ONLY=0; CLONES_ROOT=""
while [ $# -gt 0 ]; do case "$1" in
  --json) JSON=1; shift;;
  --count) COUNT_ONLY=1; shift;;
  --clones-root) CLONES_ROOT="${2:-}"; shift 2;;
  *) shift;;
esac; done
num() { case "$1" in ''|*[!0-9]*) echo "$2";; *) echo "$1";; esac; }
WARN="$(num "${AFX_IO_WARN:-}" 10)"; STALL="$(num "${AFX_IO_STALL:-}" 40)"
OS="${AFX_IO_OS:-$(afx_platform_os)}"
[ -n "$CLONES_ROOT" ] || CLONES_ROOT="$(afx_platform_clones_root 2>/dev/null)"
jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

if [ "$OS" = windows ] || [ "$OS" = unknown ]; then
  if [ "$COUNT_ONLY" = 1 ]; then echo "n/a"; exit 0; fi
  MSG="not measurable here (Windows): open Resource Monitor > Disk and read the disk queue and the busiest processes, and check the OneDrive/Dropbox sync state for the clones folder"
  if [ "$JSON" = 1 ]; then printf '{"status":"unmeasurable","uninterruptible":null,"diagnosis":"%s"}\n' "$(jesc "$MSG")"; else echo "io-stall: $MSG"; fi
  exit 0
fi

# U on macOS/BSD, D on Linux. Rows: pid stat pcpu command...
case "$OS" in linux) STATE=D;; *) STATE=U;; esac
if [ -n "${AFX_IO_PS_CMD:-}" ]; then PSOUT="$(bash -c "$AFX_IO_PS_CMD" 2>/dev/null)"; else PSOUT="$(ps -Ao pid=,stat=,pcpu=,time=,command= 2>/dev/null)"; fi
if [ -z "$PSOUT" ]; then
  if [ "$COUNT_ONLY" = 1 ]; then echo "n/a"; exit 0; fi
  if [ "$JSON" = 1 ]; then printf '{"status":"unmeasurable","uninterruptible":null,"diagnosis":"ps is not usable here"}\n'; else echo "io-stall: not measurable here (ps unusable)"; fi
  exit 0
fi

# One awk pass: U-state rows, grouped. Output lines: T total, C under-clones count, G <count> <name> ..., K <culprit>.
AWKCS='function cs(t,   a, b, d, h, m, s, n) { d = 0; h = 0; m = 0; s = 0
      if (index(t, "-")) { split(t, a, "-"); d = a[1]; t = a[2] }
      n = split(t, b, ":"); if (n == 3) { h = b[1]; m = b[2]; s = b[3] } else if (n == 2) { m = b[1]; s = b[2] } else { s = b[1] }
      return int((((d * 24 + h) * 60 + m) * 60 + s) * 100 + 0.5) }'
# One awk pass. Lines: T total U, C under clones, F fseventsd, R runnable, H node processes, N pnpm processes, X <pid>=<cs> list, G/U groups, K suspects.
RES="$(printf '%s\n' "$PSOUT" | awk -v st="$STATE" -v root="$CLONES_ROOT" "$AWKCS"'
  NF >= 5 {
    cmd = ""; for (i = 5; i <= NF; i++) cmd = cmd (i > 5 ? " " : "") $i
    lc = tolower(cmd)
    if (lc ~ /google drive|drivefs|googledrive/) { seen["Google Drive"] = 1 }
    if (lc ~ /fileproviderd/) { seen["fileproviderd"] = 1 }
    if (lc ~ /backupd|timemachine/) { seen["Time Machine (backupd)"] = 1 }
    if (lc ~ /mds_stores/ && $3 + 0 >= 50) { seen["Spotlight mds_stores busy (" $3 "% CPU)"] = 1 }
    if (cmd ~ /^node( |$)|\/node( |$)/) heavy++
    if (cmd ~ /pnpm(\.[cm]?js)? (install|i|add)( |$)/) pn++
    if (substr($2, 1, 1) == "R") run++
    if (substr($2, 1, 1) != st) next
    total++
    xs = xs " " $1 "=" cs($4)
    if (lc ~ /fseventsd/) { seen["fseventsd in uninterruptible state"] = 1; fsev = 1 }
    if (lc ~ /google drive|drivefs/) seen["Google Drive in uninterruptible state"] = 1
    if (lc ~ /fileproviderd/) seen["fileproviderd in uninterruptible state"] = 1
    if (lc ~ /backupd/) seen["Time Machine in uninterruptible state"] = 1
    name = cmd
    if (match(cmd, /[^\/]*\.app\//)) { name = substr(cmd, RSTART, RLENGTH - 5) }
    else { split(cmd, w, " "); name = w[1]; n = split(name, pp, "/"); name = pp[n] }
    grp[name]++
    if (root != "" && index(cmd, root) > 0) { under++; ugrp[name]++ }
  }
  END {
    print "T " total + 0
    print "C " under + 0
    print "F " fsev + 0
    print "R " run + 0
    print "H " heavy + 0
    print "N " pn + 0
    print "X" xs
    for (g in grp) print "G " grp[g] " " g
    for (g in ugrp) print "U " ugrp[g] " " g
    for (k in seen) print "K " k
  }')"
TOTAL="$(printf '%s\n' "$RES" | sed -n 's/^T //p')"; TOTAL="$(num "$TOTAL" 0)"
UNDER="$(printf '%s\n' "$RES" | sed -n 's/^C //p')"; UNDER="$(num "$UNDER" 0)"
FSEV="$(printf '%s\n' "$RES" | sed -n 's/^F //p')"; FSEV="$(num "$FSEV" 0)"
if [ "$COUNT_ONLY" = 1 ]; then echo "$TOTAL"; exit 0; fi
RUNNABLE="$(num "$(printf '%s\n' "$RES" | sed -n 's/^R //p')" 0)"
HEAVY="$(num "$(printf '%s\n' "$RES" | sed -n 's/^H //p')" 0)"
PNPM="$(num "$(printf '%s\n' "$RES" | sed -n 's/^N //p')" 0)"
NCPU="${AFX_IO_NCPU:-$(afx_platform_ncpu 2>/dev/null)}"; NCPU="$(num "$NCPU" 4)"
RUN_MAX="$(num "${AFX_IO_RUNNABLE_MAX:-}" $(( NCPU / 2 < 2 ? 2 : NCPU / 2 )))"
IDLE_CS="$(num "${AFX_IO_IDLE_CS:-}" 50)"
# Gate slots held (live holders only), when the lock directory exists.
GATE_DIR="${AFX_GATE_DIR:-${CLONES_ROOT:+$CLONES_ROOT/.caches/lead-agent}}"
SLOTS=0
if [ -n "$GATE_DIR" ] && [ -d "$GATE_DIR" ]; then
  for f in "$GATE_DIR"/heavy-gate*.lock; do
    [ -f "$f" ] || continue
    p="$(sed -n 's/.*\b\([0-9][0-9]*\)\b.*/\1/p' "$f" 2>/dev/null | head -1)"
    if [ -z "$p" ] || kill -0 "$p" 2>/dev/null; then SLOTS=$((SLOTS+1)); fi
  done
fi
# CPU growth of the U processes over a short sample (second ps call). Only needed when the U count is at warn level.
GROWTH=0; SAMPLED=0
if [ "$TOTAL" -ge "$WARN" ]; then
  XLIST="$(printf '%s\n' "$RES" | sed -n 's/^X//p')"
  SAMPLE_S="$(num "${AFX_IO_SAMPLE_S:-}" 3)"; [ "$SAMPLE_S" -gt 0 ] && sleep "$SAMPLE_S"
  PS2="${AFX_IO_PS_CMD2:-${AFX_IO_PS_CMD:-}}"
  if [ -n "$PS2" ]; then PSOUT2="$(bash -c "$PS2" 2>/dev/null)"; else PSOUT2="$(ps -Ao pid=,stat=,pcpu=,time=,command= 2>/dev/null)"; fi
  GROWTH="$(printf '%s\n' "$PSOUT2" | awk -v xl="$XLIST" "$AWKCS"'
    BEGIN { n = split(xl, a, " "); for (i = 1; i <= n; i++) { split(a[i], kv, "="); before[kv[1]] = kv[2] } }
    NF >= 5 && ($1 in before) { d = cs($4) - before[$1]; if (d > 0) g += d; seen = 1 }
    END { print g + 0 }')"
  GROWTH="$(num "$GROWTH" 0)"; SAMPLED=1
fi

# Is the clones root in a cloud-synced or backed-up location?
SYNCED=""
RES_ROOT="$CLONES_ROOT"; [ -n "$RES_ROOT" ] && [ -d "$RES_ROOT" ] && RES_ROOT="$(cd "$RES_ROOT" 2>/dev/null && pwd -P)"
for cand in "$CLONES_ROOT" "$RES_ROOT"; do
  [ -n "$cand" ] || continue
  for d in Downloads Desktop Documents "Library/CloudStorage" "Library/Mobile Documents"; do
    case "$cand" in "$HOME/$d"|"$HOME/$d"/*) SYNCED="~/$d";; esac
  done
  case "$cand" in
    *OneDrive*|*Dropbox*|*"Google Drive"*|*GoogleDrive*|*"iCloud Drive"*|*"Mobile Documents"*|*CloudStorage*) [ -n "$SYNCED" ] || SYNCED="a OneDrive/Dropbox/Drive/iCloud folder";;
  esac
done

STATUS=ok; RC=0; BUSY=0
IDLE=0; [ "$SAMPLED" = 1 ] && [ "$GROWTH" -le "$IDLE_CS" ] && [ "$RUNNABLE" -lt "$RUN_MAX" ] && IDLE=1
if [ "$TOTAL" -ge "$WARN" ]; then
  if [ "$IDLE" = 1 ]; then
    if [ "$TOTAL" -ge "$STALL" ]; then STATUS=stalled; RC=2; else STATUS=warn; RC=1; fi
  else STATUS=busy; BUSY=1; fi
fi
CULPRITS="$(printf '%s\n' "$RES" | sed -n 's/^K //p' | sort)"
EVID="CPU growth of the U processes over the sample: ${GROWTH}/100 s (idle at or below $IDLE_CS); runnable processes: $RUNNABLE (busy at $RUN_MAX or more); node processes: $HEAVY; pnpm installs: $PNPM; gate slots held: $SLOTS"

if [ "$STATUS" = ok ]; then
  DIAG="ok: $TOTAL process(es) in uninterruptible I/O wait (warn at $WARN, stalled at $STALL)."
elif [ "$STATUS" = busy ]; then
  DIAG="busy, not stalled: $TOTAL process(es) are in uninterruptible state but the machine is working ($HEAVY concurrent node workers, $PNPM pnpm installs, $SLOTS gate slot(s) held; U-process CPU grew ${GROWTH}/100 s, $RUNNABLE runnable). A high U count alone is normal under heavy load; wait for the gates to finish or run fewer at once."
else
  DIAG="$STATUS: $TOTAL process(es) are waiting on disk I/O ($UNDER under the clones root), their CPU time barely moved (${GROWTH}/100 s over the sample) and only $RUNNABLE process(es) are runnable, so gates and tests crawl while the CPU is idle."
  [ -n "$CULPRITS" ] && DIAG="$DIAG Suspects running (not proven causes): $(printf '%s' "$CULPRITS" | tr '\n' ';' | sed 's/;$//; s/;/; /g')."
  [ -n "$SYNCED" ] && DIAG="$DIAG The clones root is under $SYNCED, which cloud-sync and backup tools watch (also a suspect, not proven)."
fi
REMED="OWNER action (agents must not do this): test the suspects one at a time (pause Google Drive for desktop sync, then Time Machine) and see whether the U count drops; a pause did not drain it on 2026-10-28, so also look at what the stuck processes wait on (sudo fs_usage -w -f filesys <pid>, or Activity Monitor > Sample). If a suspect clears it, exclude the clones root (${CLONES_ROOT:-the _clones folder}) from Drive backup, Time Machine and Spotlight, or move the clones outside ~/Downloads/~/Desktop/~/Documents. Until then, start no new heavy gates."

if [ "$JSON" = 1 ]; then
  printf '{"status":"%s","uninterruptible":%s,"under_clones":%s,"warn":%s,"stall":%s,"cpu_growth_cs":%s,"runnable":%s,"node_processes":%s,"pnpm_installs":%s,"gate_slots_held":%s,"clones_root":"%s","synced_location":"%s","groups":[' \
    "$STATUS" "$TOTAL" "$UNDER" "$WARN" "$STALL" "$GROWTH" "$RUNNABLE" "$HEAVY" "$PNPM" "$SLOTS" "$(jesc "$CLONES_ROOT")" "$(jesc "$SYNCED")"
  first=1
  printf '%s\n' "$RES" | sed -n 's/^G //p' | sort -rn | head -10 | while read -r c n; do
    [ "$first" = 1 ] || printf ','; first=0; printf '{"command":"%s","count":%s}' "$(jesc "$n")" "$c"
  done
  printf '],"culprits":['
  first=1
  printf '%s\n' "$CULPRITS" | while IFS= read -r k; do
    [ -n "$k" ] || continue; [ "$first" = 1 ] || printf ','; first=0; printf '"%s"' "$(jesc "$k")"
  done
  printf '],"diagnosis":"%s"' "$(jesc "$DIAG")"
  if [ "$RC" -gt 0 ]; then printf ',"owner_remediation":"%s"' "$(jesc "$REMED")"; fi
  printf '}\n'
  exit $RC
fi

echo "io-stall: $TOTAL process(es) in uninterruptible state ($STATE); $UNDER with the clones root in the command line (warn $WARN, stalled $STALL)"
if [ "$TOTAL" -gt 0 ]; then
  echo "  by command:"
  printf '%s\n' "$RES" | sed -n 's/^G //p' | sort -rn | head -8 | while read -r c n; do printf '    %4s  %s\n' "$c" "$n"; done
fi
if [ -n "$CULPRITS" ]; then
  echo "  suspects (not proven causes):"
  printf '%s\n' "$CULPRITS" | while IFS= read -r k; do echo "    - $k"; done
fi
if [ -n "$SYNCED" ]; then echo "  clones root ${CLONES_ROOT} is under $SYNCED (cloud-synced or backed-up location)"; fi
echo "  evidence: $EVID"
echo "  $DIAG"
[ "$RC" -gt 0 ] && echo "  $REMED"
exit $RC
