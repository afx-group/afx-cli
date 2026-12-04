#!/bin/bash
# afx-gate-slots.sh: counting lock for install/typecheck/test gates on this Mac (slot count from afx-capacity.sh: by RAM and CPU (64 GB, 10 cores: 10), machine.conf gate_slots= or AFX_GATE_SLOTS override; extra slots only while load, swap and memory allow. Was a fixed 3, then a fixed 5 on 2026-10-26)
# Lives in scripts/afx-guard/ so every checkout has it. Xcode archives and simulators keep the separate
# single afx-lock.sh Xcode lock; this one only bounds concurrent install/tsc/test jobs.
#
#   source scripts/afx-guard/afx-gate-slots.sh
#   afx_gate_acquire "<REPO>" "<label>" || exit 97      # waits up to AFX_GATE_WAIT_S (default 3600)
#   ... ONE install OR one tsc/test pass ...
#   afx_gate_release
# or the wrapper:  scripts/afx-guard/afx-gate-run.sh <REPO> <label> -- <command...>
#
# Acquire and release inside ONE bash invocation (the lock is pid-based; a dead holder is reclaimed by afx-lock.sh).
# Slot count: afx_capacity_slots (env AFX_GATE_SLOTS, machine.conf gate_slots=, then the registry profile heavySlots: Max 3, Lenovo 2 (owner decision D1, 2026-11-19)).
# Slot 0 is the original heavy-gate.lock, so agents on the old single-lock recipe still count as a slot.
_AFX_GATE_GUARD="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_GATE_GUARD/afx-platform.sh"
. "$_AFX_GATE_GUARD/afx-lock.sh"
# afx-capacity.sh may be missing from an older installed export: fall back to the old fixed 3 slots with no admission check
if [ -f "$_AFX_GATE_GUARD/afx-capacity.sh" ]; then . "$_AFX_GATE_GUARD/afx-capacity.sh"
else afx_capacity_slots() { echo "${AFX_GATE_SLOTS:-3}"; }; afx_capacity_admit() { echo admit; return 0; }; fi
_AFX_GATE_DIR="${AFX_GATE_DIR:-${AFX_CLONES_ROOT:-$(afx_platform_clones_root)}/.caches/lead-agent}"

# Liveness markers (2026-10-23): while this shell waits for or holds a slot it keeps $_AFX_GATE_DIR/gate-activity/<pid>.json
# {pid,state waiting|holding,owner,label,cwd,since}. afx-status-collect.sh and the health reaper read them so a slot-starved agent is not
# reported stale or reaped. Best effort only (never fails or delays the gate); a marker whose pid is gone is ignored by the readers.
_afx_gate_mark() {  # _afx_gate_mark <waiting|holding> <owner> <label>
  local d="$_AFX_GATE_DIR/gate-activity" o l c
  o="$(printf '%s' "$2" | tr -d '"\\\n')"; l="$(printf '%s' "$3" | tr -d '"\\\n')"; c="$(printf '%s' "$PWD" | tr -d '"\\\n')"
  mkdir -p "$d" 2>/dev/null && printf '{"pid":%s,"state":"%s","owner":"%s","label":"%s","cwd":"%s","since":%s}\n' "$$" "$1" "$o" "$l" "$c" "$(date +%s)" > "$d/$$.json.tmp" 2>/dev/null && mv -f "$d/$$.json.tmp" "$d/$$.json" 2>/dev/null
  return 0
}
_afx_gate_unmark() { rm -f "$_AFX_GATE_DIR/gate-activity/$$.json" 2>/dev/null; return 0; }

_afx_gate_acquire_general() {
  local owner="$1" label="$2" slots="$(afx_capacity_slots)" limit="${AFX_GATE_WAIT_S:-3600}" waited=0 i f
  mkdir -p "$_AFX_GATE_DIR"
  local marked=0
  # Load cap before any slot, slot 0 included (afx-capacity.sh afx_capacity_load_wait). Marked "waiting" so the reapers see a live waiter.
  # An older export without the function skips the cap.
  if type afx_capacity_load_wait >/dev/null 2>&1; then
    _afx_gate_mark waiting "$owner" "$label"; marked=1
    afx_capacity_load_wait "$label" || { _afx_gate_unmark; return 1; }
  fi
  while :; do
    i=0
    while [ "$i" -lt "$slots" ]; do
      # slot 0 is always open; an extra parallel slot is taken only while the machine has headroom (afx-capacity.sh)
      if [ "$i" -ge 1 ] && ! why="$(afx_capacity_admit)"; then [ "${_afx_gate_why:-}" = "$why" ] || { echo "afx-gate: $why; holding extra slots" >&2; _afx_gate_why="$why"; }; break; fi
      if [ "$i" -eq 0 ]; then f="$_AFX_GATE_DIR/heavy-gate.lock"; else f="$_AFX_GATE_DIR/heavy-gate-$i.lock"; fi
      if AFX_LOCK_FILE="$f" AFX_LOCK_WAIT_S=0 afx_lock_acquire "$owner" "$label" 2>/dev/null; then
        _afx_gate_mark holding "$owner" "$label"; echo "afx-gate: slot $i acquired ($f)" >&2; return 0
      fi
      i=$(( i + 1 ))
    done
    [ "$marked" = 1 ] || { _afx_gate_mark waiting "$owner" "$label"; marked=1; }
    if [ "$waited" -ge "$limit" ]; then _afx_gate_unmark; echo "afx-gate: gave up after ${waited}s; all $slots slots busy" >&2; return 1; fi
    [ $(( waited % 300 )) -eq 0 ] && echo "afx-gate: all $slots slots busy, waiting (${waited}s)" >&2
    sleep "${AFX_GATE_POLL_S:-15}"; waited=$(( waited + ${AFX_GATE_POLL_S:-15} ))
  done
}

# D1 (owner decision 2026-11-19): ONE pool covers every heavy step (merge checks, installs, builds, Android Gradle). Every job takes one of the
# slots above; an Android job (AFX_GATE_KIND=android) additionally takes one of afx_capacity_android_slots() sub-locks (heavy-android-N.lock),
# so Android is limited to its sub-limit (Lenovo: 1) while still counting against the same pool. The Android sub-lock is taken FIRST, then a
# pool slot, in that order everywhere, so two jobs cannot wait on each other. Both are pid-based and reclaimed when the holder dies.
_AFX_GATE_ANDROID_HELD=""
afx_gate_acquire() {
  local owner="$1" label="$2" n i f waited=0 limit="${AFX_GATE_WAIT_S:-3600}"
  if [ "${AFX_GATE_KIND:-}" = android ]; then
    n="$(afx_capacity_android_slots 2>/dev/null)"; case "$n" in ''|*[!0-9]*|0) n=1 ;; esac
    mkdir -p "$_AFX_GATE_DIR"
    while :; do
      i=0
      while [ "$i" -lt "$n" ]; do
        f="$_AFX_GATE_DIR/heavy-android-$i.lock"
        if AFX_LOCK_FILE="$f" AFX_LOCK_WAIT_S=0 afx_lock_acquire "$owner" "$label" 2>/dev/null; then
          _AFX_GATE_ANDROID_HELD="$f"; echo "afx-gate: android sub-slot $i of $n acquired ($f)" >&2; break 2
        fi
        i=$(( i + 1 ))
      done
      if [ "$waited" -ge "$limit" ]; then echo "afx-gate: gave up after ${waited}s; all $n android sub-slots busy" >&2; return 1; fi
      [ $(( waited % 300 )) -eq 0 ] && echo "afx-gate: all $n android sub-slots busy, waiting (${waited}s)" >&2
      sleep "${AFX_GATE_POLL_S:-15}"; waited=$(( waited + ${AFX_GATE_POLL_S:-15} ))
    done
  fi
  if ! _afx_gate_acquire_general "$owner" "$label"; then
    if [ -n "$_AFX_GATE_ANDROID_HELD" ]; then _AFX_LOCK_HELD="$_AFX_GATE_ANDROID_HELD"; afx_lock_release; _AFX_GATE_ANDROID_HELD=""; fi
    return 1
  fi
  trap 'afx_gate_release' EXIT
  return 0
}
afx_gate_release() {
  _afx_gate_unmark; afx_lock_release
  if [ -n "$_AFX_GATE_ANDROID_HELD" ]; then _AFX_LOCK_HELD="$_AFX_GATE_ANDROID_HELD"; afx_lock_release; _AFX_GATE_ANDROID_HELD=""; fi
}
