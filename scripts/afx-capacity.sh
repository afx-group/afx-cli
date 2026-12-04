#!/bin/bash
# afx-capacity.sh: how many heavy gates (install / typecheck / test) THIS machine should run at once, and whether it may take
# another one right now. Two parts, so no machine needs a hand-tuned number:
#   1. ceiling: derived from RAM (and overridden by `gate_slots=` in machine.conf, or AFX_GATE_SLOTS in the environment)
#   2. admission: a slot beyond the first is granted only while load, swap and free memory are healthy (live, per check)
# Slot 0 is always allowed, so a gate never starves; admission only holds back the extra parallel ones.
#
#   afx-capacity.sh [--json]      ceiling, ram, cpus and the live admission verdict
#   afx-capacity.sh --slots       just the ceiling (an integer >= 1)
#   afx-capacity.sh --build-budget  one advisory line: machine id and live build headroom in MiB (afx-build-budget.sh; no gate reads it)
#   afx-capacity.sh --locks [--json]  every lock with its holders and waiters (queue depth), read-only (afx-capacity-guardrails.mjs locks)
#   afx-capacity.sh --admit       exit 0 and print "admit" when another gate may start now, exit 1 and print "defer: <why>" otherwise
#   source afx-capacity.sh        afx_capacity_slots, afx_capacity_admit, afx_capacity_ram_gb
#
# Ceiling by RAM: under 12 GB -> 1, under 24 -> 2, under 48 -> 3, otherwise RAM/6 (64 GB -> 10), capped at the logical CPU count (one heavy gate per
# core at most; a 10-core 64 GB Mac gets 10). Owner 2026-11-16: "the slot limitation is our own doing and needs to be lifted/increased"; the old
# RAM/10 capped at 8 was a hand number. The real limits stay: admission below refuses an extra slot while CPU idle, swap or free memory cross their thresholds.
# Admission (extra slots only): load1 < 0.85 x cpus, swap used < AFX_ADMIT_MAX_SWAP_GB (default 3), available memory >=
# AFX_ADMIT_MIN_FREE_GB (default 2) where it can be read. AFX_GATE_ADMIT=0 turns admission off.
_AFX_CAP_D="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_CAP_D/afx-platform.sh"

_afx_cap_conf() {  # _afx_cap_conf <key>
  local conf="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
  [ -f "$conf" ] && sed -n "s/^$1=//p" "$conf" | tail -1
}

afx_capacity_ram_gb() {  # whole GB of physical RAM; AFX_RAM_GB overrides; 8 when it cannot be read (the safe small answer)
  local v="${AFX_RAM_GB:-}" kb
  if [ -z "$v" ]; then
    case "$(afx_platform_os)" in
      mac) v="$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%d", $1/1073741824 + 0.5}')" ;;
      linux) kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)"; [ -n "$kb" ] && v="$(awk -v k="$kb" 'BEGIN{printf "%d", k/1048576 + 0.5}')" ;;
      windows) v="$(powershell.exe -NoProfile -Command "[math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB)" 2>/dev/null | tr -d '\r' | head -1)" ;;
    esac
  fi
  case "$v" in ''|*[!0-9]*) v=8 ;; esac
  echo "$v"
}

afx_capacity_slots() {
  local v ram ncpu
  v="${AFX_GATE_SLOTS:-}"; [ -n "$v" ] || v="$(_afx_cap_conf gate_slots)"
  case "$v" in ''|*[!0-9]*) v="" ;; esac
  # D1 (owner decision 2026-11-19): the registry profile names the heavy-job slots for this machine (fleet.json heavySlots: Max 3, Lenovo 2, 8 GB Mac 1);
  # env and machine.conf above still win, the RAM tiers below are the fallback for a machine with no heavySlots. AFX_CAP_HEAVY_SLOTS is set by
  # afx-land-profile.sh (which already read the registry) so the two never call each other in a loop.
  if [ -z "$v" ]; then
    v="${AFX_CAP_HEAVY_SLOTS-$(_afx_cap_prof heavySlots 0)}"
    case "$v" in ''|*[!0-9]*|0) v="" ;; esac
  fi
  if [ -z "$v" ]; then
    ram="$(afx_capacity_ram_gb)"
    if   [ "$ram" -lt 12 ]; then v=1
    elif [ "$ram" -lt 24 ]; then v=2
    elif [ "$ram" -lt 48 ]; then v=3
    else
      v=$(( ram / 6 ))
      ncpu="${AFX_NCPU:-$(afx_platform_ncpu 2>/dev/null)}"; case "$ncpu" in ''|*[!0-9]*) ncpu=8 ;; esac
      [ "$v" -gt "$ncpu" ] && v="$ncpu"
      [ "$v" -lt 4 ] && v=4
    fi
  fi
  [ "$v" -ge 1 ] || v=1
  echo "$v"
}

# D1 Android sub-limit: how many Android Gradle runs may hold a heavy slot at once. AFX_ANDROID_SLOTS wins, then the registry profile
# (fleet.json androidSlots: Lenovo 1), else 1. Never more than the heavy slots.
afx_capacity_android_slots() {
  local v="${AFX_ANDROID_SLOTS:-}" s
  case "$v" in ''|*[!0-9]*) v="$(_afx_cap_prof androidSlots 0)" ;; esac
  case "$v" in ''|*[!0-9]*|0) v=1 ;; esac
  s="$(afx_capacity_slots)"; [ "$v" -le "$s" ] || v="$s"
  echo "$v"
}

# D1 worker cap: every heavy job gets its share of the cores, max(1, floor(cores / slots)). AFX_WORKER_CAP wins (explicit override).
# One vitest run starts a worker per core (18 for the template), so 2 checks saturated the 10-core Mac (load 35-111, 2026-11-19).
afx_capacity_worker_cap() {  # afx_capacity_worker_cap [ncpu] [slots]
  local n="${1:-${AFX_NCPU:-}}" s="${2:-}" c
  case "${AFX_WORKER_CAP:-}" in ''|*[!0-9]*|0) ;; *) echo "$AFX_WORKER_CAP"; return 0 ;; esac
  [ -n "$n" ] || n="$(afx_platform_ncpu 2>/dev/null)"; case "$n" in ''|*[!0-9]*) n=1 ;; esac
  [ -n "$s" ] || s="$(afx_capacity_slots)"; case "$s" in ''|*[!0-9]*|0) s=1 ;; esac
  c=$(( n / s )); [ "$c" -ge 1 ] || c=1
  echo "$c"
}

# afx_capacity_export_caps: export the cap for each runner the repos use, without overriding a value the caller already set.
#   vitest: VITEST_MAX_WORKERS (v3+), VITEST_MAX_THREADS and VITEST_MAX_FORKS (older pools), VITEST_MIN_THREADS / VITEST_MIN_FORKS held at 1 so min <= max
#   node --test: --test-concurrency is NOT allowed in NODE_OPTIONS (node 26 refuses it), so only AFX_NODE_TEST_CONCURRENCY is exported for scripts that pass the flag
#   jest: has no env var for it (only --maxWorkers), so JEST_WORKERS and AFX_WORKER_CAP are exported for wrappers; metro: METRO_MAX_WORKERS (read by the PYP metro config)
#   gradle: -Dorg.gradle.workers.max=N appended to GRADLE_OPTS (once)
afx_capacity_export_caps() {
  local c; c="$(afx_capacity_worker_cap "$@")"
  export AFX_WORKER_CAP="$c" AFX_NODE_TEST_CONCURRENCY="$c" JEST_WORKERS="$c" METRO_MAX_WORKERS="$c"
  export VITEST_MAX_WORKERS="${VITEST_MAX_WORKERS:-$c}" VITEST_MAX_THREADS="${VITEST_MAX_THREADS:-$c}" VITEST_MAX_FORKS="${VITEST_MAX_FORKS:-$c}"
  export VITEST_MIN_THREADS="${VITEST_MIN_THREADS:-1}" VITEST_MIN_FORKS="${VITEST_MIN_FORKS:-1}"
  case " ${GRADLE_OPTS:-} " in *"-Dorg.gradle.workers.max="*) ;; *) export GRADLE_OPTS="${GRADLE_OPTS:+$GRADLE_OPTS }-Dorg.gradle.workers.max=$c" ;; esac
  return 0
}

# afx_capacity_admit: 0 = another gate may start now; 1 = hold it (reason on stdout)
afx_capacity_admit() {
  [ "${AFX_GATE_ADMIT:-1}" = 0 ] && { echo admit; return 0; }
  local load ncpu swap maxswap avail minfree
  load="$(afx_platform_load1)"; ncpu="$(afx_platform_ncpu)"; swap="$(afx_platform_swap_used_gb)"
  maxswap="${AFX_ADMIT_MAX_SWAP_GB:-3}"; minfree="${AFX_ADMIT_MIN_FREE_GB:-2}"
  case "$load" in ''|*[!0-9.]*) load=0 ;; esac
  case "$ncpu" in ''|*[!0-9]*) ncpu=4 ;; esac
  if [ -n "${AFX_FAKE_LOAD1_FILE:-}" ] || [ "${AFX_GATE_LOAD_MODE:-pressure}" = loadavg ]; then
    if awk -v l="$load" -v n="$ncpu" 'BEGIN{exit !(l >= 0.85*n)}'; then echo "defer: load $load is at or over 85% of $ncpu cpus"; return 1; fi
  else
    # swap and free memory are checked below; the raw load rule is replaced by real CPU idle %
    local _idle _mi; _idle="$(_afx_cap_cpu_idle_pct)"; _mi="${AFX_GATE_MIN_CPU_IDLE_PCT:-$(_afx_cap_prof minCpuIdlePct 10)}"
    case "$_idle" in ''|*[!0-9.]*) ;; *) awk -v v="$_idle" -v m="$_mi" 'BEGIN{exit !(v < m)}' && { echo "defer: CPU idle ${_idle}% < ${_mi}%"; return 1; };; esac
  fi
  # swap counts only together with low free memory, as in afx_capacity_pressure: macOS keeps swap allocated after a sleep or
  # hibernate (2026-11-24: 3.5 GB swap with 91% free memory held every extra slot for hours, one gate at a time)
  local _mf; _mf="${AFX_FAKE_MEMFREE_PCT:-$(_afx_cap_memfree_pct)}"; case "$_mf" in ''|*[!0-9.]*) _mf=0 ;; esac
  if [ -n "$swap" ] && awk -v s="$swap" -v m="$maxswap" -v f="$_mf" 'BEGIN{exit !(s >= m && f < 40)}'; then echo "defer: swap used ${swap} GB >= ${maxswap} GB with free memory ${_mf}%"; return 1; fi
  case "$(afx_platform_os)" in
    linux) avail="$(awk '/^MemAvailable:/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null)" ;;
    mac)   avail="$(vm_stat 2>/dev/null | awk '/page size of/{ps=$8} /Pages free/{f=$3} /Pages inactive/{i=$3} /Pages speculative/{s=$3} END{if (ps>0) printf "%.1f", (f+i+s)*ps/1073741824}')" ;;
  esac
  if [ -n "${avail:-}" ] && awk -v a="$avail" -v m="$minfree" 'BEGIN{exit !(a < m)}'; then echo "defer: only ${avail} GB memory available (< ${minfree} GB)"; return 1; fi
  echo admit; return 0
}

# Real pressure instead of raw load average (2026-11-08: the gate waited on "load 28 vs ceiling 12" while the load was fseventsd, Spotlight, Finder and
# the CI runner's workspace wipe: file-system churn and I/O wait, not our builds). A gate is held only while this machine is really short of
# resources: free memory below minFreeMemPct, swap used at or above maxSwapGb (0 = ignore), or CPU idle below minCpuIdlePct. The thresholds come from
# the machine profile (registry/fleet.json via afx-land-profile.sh; env AFX_GATE_MIN_FREE_MEM_PCT / AFX_GATE_MAX_SWAP_GB / AFX_GATE_MIN_CPU_IDLE_PCT win).
# The load average is still printed, as a logged value only. AFX_GATE_LOAD_MODE=loadavg (or the test hook AFX_FAKE_LOAD1_FILE) keeps the old ceiling check.
# Test hook: AFX_FAKE_PRESSURE_FILE holds "<memfree_pct> <swap_gb> <cpu_idle_pct>".
_afx_cap_prof() {  # _afx_cap_prof <field> <default>
  local v; v="$(bash "$_AFX_CAP_D/afx-land-profile.sh" --get "$1" 2>/dev/null)"; case "$v" in ''|*[!0-9.]*) v="$2";; esac; echo "$v"
}
_afx_cap_memfree_pct() {
  case "$(afx_platform_os)" in
    mac) memory_pressure -Q 2>/dev/null | sed -n 's/.*free percentage: *\([0-9]*\)%.*/\1/p' | head -1 ;;
    linux) awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if (t>0) printf "%d", a*100/t}' /proc/meminfo 2>/dev/null ;;
  esac
}
_afx_cap_cpu_idle_pct() {
  case "$(afx_platform_os)" in
    mac) top -l 2 -n 0 -s 1 2>/dev/null | sed -n 's/.*CPU usage:.*[ ,]\([0-9.]*\)% idle.*/\1/p' | tail -1 | awk '{printf "%d", $1}' ;;
    linux) awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; print t, $5}' /proc/stat; sleep 1; awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; print t, $5}' /proc/stat ;;
  esac | awk 'NF==2{n++; T[n]=$1; I[n]=$2; next} NF==1{print; f=1} END{if(!f && n==2 && T[2]>T[1]) printf "%d", (I[2]-I[1])*100/(T[2]-T[1])}'
}
afx_capacity_top_cpu() {  # the five busiest processes, so a waiting gate can say WHY
  ps -Ao pcpu=,pid=,comm= 2>/dev/null | sort -rn | head -5 | awk '{p=$3; for(i=4;i<=NF;i++) p=p" "$i; n=split(p,a,"/"); printf "    %5s%%  %-7s %s\n", $1, $2, a[n]}'
}
# afx_capacity_pressure: 0 = no pressure; 1 = pressured (the reasons on stdout)
afx_capacity_pressure() {
  local mem swap idle minmem maxswap minidle why=""
  minmem="${AFX_GATE_MIN_FREE_MEM_PCT:-$(_afx_cap_prof minFreeMemPct 15)}"; maxswap="${AFX_GATE_MAX_SWAP_GB:-$(_afx_cap_prof maxSwapGb 3)}"; minidle="${AFX_GATE_MIN_CPU_IDLE_PCT:-$(_afx_cap_prof minCpuIdlePct 10)}"
  if [ -n "${AFX_FAKE_PRESSURE_FILE:-}" ] && [ -r "$AFX_FAKE_PRESSURE_FILE" ]; then read -r mem swap idle < "$AFX_FAKE_PRESSURE_FILE"
  else mem="$(_afx_cap_memfree_pct)"; swap="$(afx_platform_swap_used_gb)"; idle="$(_afx_cap_cpu_idle_pct)"; fi
  case "$mem" in ''|*[!0-9.]*) mem="";; esac; case "$swap" in ''|*[!0-9.]*) swap="";; esac; case "$idle" in ''|*[!0-9.]*) idle="";; esac
  [ -n "$mem" ] && awk -v v="$mem" -v m="$minmem" 'BEGIN{exit !(v < m)}' && why="$why free memory ${mem}% < ${minmem}%;"
  # swap counts only together with low free memory: stale swap on a machine with plenty of free RAM is not thrashing
  [ -n "$swap" ] && awk -v v="$swap" -v m="$maxswap" -v f="${mem:-0}" 'BEGIN{exit !(m > 0 && v >= m && f < 40)}' && why="$why swap used ${swap} GB >= ${maxswap} GB with free memory ${mem:-?}%;"
  [ -n "$idle" ] && awk -v v="$idle" -v m="$minidle" 'BEGIN{exit !(v < m)}' && why="$why CPU idle ${idle}% < ${minidle}%;"
  echo "mem_free=${mem:-?}% swap=${swap:-?}GB cpu_idle=${idle:-?}% load1=$(afx_platform_load1) (load logged only)${why:+ PRESSURE:$why}"
  [ -z "$why" ]
}
# Hard load ceiling (2026-10-28: many gates started at once and the load average hit 20, slowing every landing). Unlike admission, which
# only holds back the EXTRA slots, this holds back every heavy gate, slot 0 included, until the 1-minute load drops under the ceiling.
#   ceiling   AFX_GATE_LOAD_MAX, else gate_load_max= in machine.conf, else 1.2 x logical CPUs (a 10-core M1 Max: 12)
#   max wait  AFX_GATE_LOAD_WAIT_S (default 1800 s). After that the gate starts anyway and says so (a busy machine must not block
#             landings forever); AFX_GATE_LOAD_FAIL=1 makes it give up instead (return 1). AFX_GATE_LOAD_WAIT=0 turns the cap off.
#   poll      AFX_GATE_LOAD_POLL_S (default 15 s); progress line at once and every AFX_GATE_LOAD_REPORT_S (default 300 s).
# The number of gates running at once is the slot ceiling above (afx_capacity_slots); the slot lock queues the rest.
afx_capacity_load_ceiling() {
  local v="${AFX_GATE_LOAD_MAX:-}" ncpu
  [ -n "$v" ] || v="$(_afx_cap_conf gate_load_max)"
  case "$v" in ''|*[!0-9.]*) v="" ;; esac
  if [ -z "$v" ]; then
    ncpu="$(afx_platform_ncpu)"; case "$ncpu" in ''|*[!0-9]*) ncpu=4 ;; esac
    v="$(awk -v n="$ncpu" 'BEGIN{printf "%d", n*1.2 + 0.5}')"
  fi
  echo "$v"
}
# afx_capacity_load_wait [label]: returns 0 when the load is under the ceiling (or the cap is off or the wait ran out), 1 only with AFX_GATE_LOAD_FAIL=1.
afx_capacity_load_wait() {
  local label="${1:-gate}" ceil load waited=0 maxw poll rep next=0
  [ "${AFX_GATE_LOAD_WAIT:-1}" = 0 ] && return 0
  maxw="${AFX_GATE_LOAD_WAIT_S:-1800}"; poll="${AFX_GATE_LOAD_POLL_S:-15}"; rep="${AFX_GATE_LOAD_REPORT_S:-300}"
  case "$maxw" in ''|*[!0-9]*) maxw=1800 ;; esac; case "$poll" in ''|*[!0-9]*|0) poll=15 ;; esac; case "$rep" in ''|*[!0-9]*) rep=300 ;; esac
  ceil="$(afx_capacity_load_ceiling)"
  if [ -z "${AFX_FAKE_LOAD1_FILE:-}" ] && [ "${AFX_GATE_LOAD_MODE:-pressure}" != loadavg ]; then
    local pr
    while :; do
      pr="$(afx_capacity_pressure)" && { [ "$waited" -gt 0 ] && echo "afx-gate: no resource pressure ($pr): starting $label (waited ${waited}s)" >&2; return 0; }
      if [ "$waited" -ge "$maxw" ]; then
        if [ "${AFX_GATE_LOAD_FAIL:-0}" = 1 ]; then echo "afx-gate: gave up after ${waited}s waiting for pressure to drop ($pr): $label not started" >&2; return 1; fi
        echo "afx-gate: still under pressure after the ${maxw}s max wait ($pr): starting $label anyway" >&2; return 0
      fi
      if [ "$waited" -ge "$next" ]; then
        echo "afx-gate: waiting for resource pressure to drop ($pr), $label queued, ${waited}s of max ${maxw}s; top CPU consumers:" >&2
        afx_capacity_top_cpu >&2; next=$(( waited + rep ))
      fi
      sleep "$poll"; waited=$(( waited + poll ))
    done
  fi
  while :; do
    load="$(afx_platform_load1)"; case "$load" in ''|*[!0-9.]*) return 0 ;; esac   # unreadable load: never block on it
    awk -v l="$load" -v c="$ceil" 'BEGIN{exit !(l > c)}' || { [ "$waited" -gt 0 ] && echo "afx-gate: load $load is under the ceiling $ceil: starting $label (waited ${waited}s)" >&2; return 0; }
    if [ "$waited" -ge "$maxw" ]; then
      if [ "${AFX_GATE_LOAD_FAIL:-0}" = 1 ]; then echo "afx-gate: gave up after ${waited}s waiting for load to drop (load $load, ceiling $ceil): $label not started" >&2; return 1; fi
      echo "afx-gate: still loaded after the ${maxw}s max wait (load $load, ceiling $ceil): starting $label anyway" >&2; return 0
    fi
    if [ "$waited" -ge "$next" ]; then echo "afx-gate: waiting for load to drop (load $load, ceiling $ceil), $label queued, ${waited}s of max ${maxw}s" >&2; next=$(( waited + rep )); fi
    sleep "$poll"; waited=$(( waited + poll ))
  done
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  set -u
  case "${1:-}" in
    --slots) afx_capacity_slots ;;
    --android-slots) afx_capacity_android_slots ;;
    --worker-cap) shift; afx_capacity_worker_cap "$@" ;;
    --admit) afx_capacity_admit ;;
    --load-ceiling) afx_capacity_load_ceiling ;;
    --load-wait) afx_capacity_load_wait "${2:-gate}" ;;
    --pressure) afx_capacity_pressure ;;
    --locks) shift; exec node "$_AFX_CAP_D/afx-capacity-guardrails.mjs" locks "$@" ;;
    --top-cpu) afx_capacity_top_cpu ;;
    --build-budget)  # advisory only (never read by a gate): this machine's live headroom for heavy builds; see afx-build-budget.sh
      printf 'build-budget (advisory): %s\n' "$(bash "$_AFX_CAP_D/afx-build-budget.sh" headroom 2>&1)"; exit 0 ;;
    -h|--help) sed -n '2,19p' "$0" ;;
    ""|--json)
      v="$(afx_capacity_admit)"; rc=$?
      printf '{"ramGb":%s,"ncpu":%s,"slots":%s,"admit":%s,"verdict":"%s"}\n' "$(afx_capacity_ram_gb)" "$(afx_platform_ncpu)" "$(afx_capacity_slots)" \
        "$([ "$rc" = 0 ] && echo true || echo false)" "$v" ;;
    *) echo "afx-capacity: unknown argument $1" >&2; exit 2 ;;
  esac
fi
