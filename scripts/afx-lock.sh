#!/bin/bash
# afx-lock.sh — the portfolio-wide Xcode/simulator lock. It replaces hand-rolled
# "while [ -f lock ]" loops. Only ONE xcodebuild / simulator job may run on this
# Mac at a time.
#
#   source scripts/afx-guard/afx-lock.sh
#   afx_lock_acquire "PYP" "archive-202609251728" || exit 1   # waits up to AFX_LOCK_WAIT_S
#   ... work ...
#   afx_lock_release
#
# Lock file format (one line): <owner> <pid> <UTC ISO start> <label>
# A lock is STALE, and is removed automatically, when its pid is no longer alive (judged by afx_platform_proc_alive: MSYS pid, Windows pid via
# tasklist, host and process start time from <lock>.meta, so a reused pid does not keep a dead holder alive) or it is older than AFX_LOCK_MAX_AGE_S. A dead holder (for example an agent
# killed mid-run) must never block the fleet. That happened on 2026-09-25.
#
# Portable: name of the lock notwithstanding ("Xcode/simulator"), the lock
# primitive itself (stale-pid detection, max-age, single-writer release) is
# generic and used on Linux repls and Windows/Git Bash too (e.g. the heavy-
# build lock). Date parsing (BSD `date -j -f` vs GNU `date -d`) goes through
# afx-platform.sh so this file is unchanged across platforms.

_AFX_LOCK_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_LOCK_DIR/afx-platform.sh"

AFX_LOCK_FILE="${AFX_LOCK_FILE:-/tmp/afx-xcodebuild.lock}"
AFX_LOCK_WAIT_S="${AFX_LOCK_WAIT_S:-3600}"      # how long to wait for a live holder
AFX_LOCK_MAX_AGE_S="${AFX_LOCK_MAX_AGE_S:-5400}" # 90 min: no single job legitimately holds longer

# Holder record (2026-11-19): ${AFX_LOCK_FILE}.meta = "msys_pid=.. win_pid=.. host=.. proc_start=.." next to the one-line lock (whose format is unchanged).
_afx_lock_meta_get() {  # <key> <pid>: a value from the meta file, only when it belongs to this pid
  local m="${AFX_LOCK_FILE}.meta"
  [ -f "$m" ] && grep -q "msys_pid=$2 " "$m" 2>/dev/null && tr ' ' '\n' < "$m" | sed -n "s/^$1=//p" | head -n 1
}
_afx_lock_is_stale() {
  [ -f "$AFX_LOCK_FILE" ] || return 1
  local pid started now age ep w st h
  pid=$(awk '{print $2}' "$AFX_LOCK_FILE" 2>/dev/null)
  started=$(awk '{print $3}' "$AFX_LOCK_FILE" 2>/dev/null)
  w=$(_afx_lock_meta_get win_pid "$pid"); st=$(_afx_lock_meta_get proc_start "$pid"); h=$(_afx_lock_meta_get host "$pid")
  if [ -z "$pid" ] || ! afx_platform_proc_alive "$pid" "$w" "$st" "$h"; then
    echo "afx-lock: holder pid ${pid:-?}${w:+ (windows pid $w)} is gone or was reused (host ${h:-?}) -> stale, reclaiming" >&2; return 0
  fi
  if [ -n "$started" ]; then
    now=$(date -u +%s)
    ep=$(afx_platform_date_to_epoch "$started" 2>/dev/null)
    case "$ep" in ''|*[!0-9]*) ep=$(_afx_lock_mtime "$AFX_LOCK_FILE") ;; esac   # an unparsable start time must not make the lock immortal (age 0): fall back to the file's mtime
    age=$(( now - ep ))
    if [ "$age" -gt "$AFX_LOCK_MAX_AGE_S" ]; then
      echo "afx-lock: held ${age}s (> ${AFX_LOCK_MAX_AGE_S}s) by live pid $pid -> treat as hung, report it" >&2; return 0
    fi
  fi
  return 1
}

# FIFO queue (2026-11-03: under contention a waiter starved 55 min while others re-acquired). Every waiter drops a ticket
# ${AFX_LOCK_FILE}.queue/<epoch-ns>-<pid> (content: "<pid> <owner> <label>", mtime refreshed on every poll as the heartbeat) and may take the lock
# only while it holds the OLDEST live ticket. A ticket is dead when its pid is gone or its heartbeat is older than AFX_LOCK_TICKET_TTL_S
# (covers pid reuse); dead tickets are removed by whoever notices. Only the head waiter removes a stale lock and writes the lock file.
AFX_LOCK_POLL_S="${AFX_LOCK_POLL_S:-15}"
AFX_LOCK_TICKET_TTL_S="${AFX_LOCK_TICKET_TTL_S:-600}"

_afx_lock_now_ns() {
  local t; t=$(date +%s%N 2>/dev/null)
  case "$t" in ''|*[!0-9]*) t=$(python3 -c 'import time;print(time.time_ns())' 2>/dev/null) ;; esac
  case "$t" in ''|*[!0-9]*) t=$(perl -MTime::HiRes=time -e 'printf "%d", time()*1e9' 2>/dev/null) ;; esac
  case "$t" in ''|*[!0-9]*) t="$(date +%s)000000000" ;; esac
  printf '%019d' "$t"
}

_afx_lock_mtime() {
  if afx_platform_is_bsd; then stat -f %m "$1" 2>/dev/null || date -u +%s; else stat -c %Y "$1" 2>/dev/null || date -u +%s; fi
}

# Prints the name of the oldest live ticket (removing dead ones on the way); nothing when the queue is empty.
_afx_lock_queue_head() {
  local q="${AFX_LOCK_FILE}.queue" f name pid now mt
  now=$(date -u +%s)
  for f in $(ls "$q" 2>/dev/null | sort); do
    name="$f"; pid="${name##*-}"
    mt=$(_afx_lock_mtime "$q/$f")
    if ! kill -0 "$pid" 2>/dev/null || [ $(( now - mt )) -gt "$AFX_LOCK_TICKET_TTL_S" ]; then
      echo "afx-lock: ticket $name is dead -> removed" >&2; rm -f "$q/$f"; continue
    fi
    echo "$name"; return 0
  done
  return 0
}

afx_lock_acquire() {
  local owner="$1" label="$2" waited=0 q="${AFX_LOCK_FILE}.queue" head
  mkdir -p "$q" 2>/dev/null
  _AFX_LOCK_TICKET="$q/$(_afx_lock_now_ns)-$$"
  _AFX_LOCK_TICKET_FILE="$AFX_LOCK_FILE"
  echo "$$ $(printf '%s' "$owner" | tr -c 'A-Za-z0-9._:-' '_') $(printf '%s' "$label" | tr -c 'A-Za-z0-9._:-' '_')" > "$_AFX_LOCK_TICKET"   # first word stays the pid; owner and label let `afx capacity` say who is waiting
  # No EXIT trap while waiting: it would replace the caller's own trap and, on a failed acquire, skip the caller's cleanup
  # (afx-remote-ops left its scratch dir behind on "lock held -> exit 5"). A waiter that dies leaves a ticket whose pid is
  # gone; _afx_lock_queue_head removes it. The release trap is set only once the lock is held (same as before the FIFO change).
  # A waiter that is killed removes its own ticket (so `afx capacity` never shows a dead waiter), but only when the caller has no handler of its own for the
  # signal; the handlers are dropped again before the lock is taken. The EXIT trap stays untouched while waiting, as explained above.
  local _t_set="" _sig; for _sig in TERM INT HUP; do
    [ -z "$(trap -p $_sig)" ] && { trap 'rm -f "$_AFX_LOCK_TICKET"; exit 143' $_sig; _t_set="$_t_set $_sig"; }
  done
  while :; do
    touch "$_AFX_LOCK_TICKET" 2>/dev/null     # heartbeat
    head=$(_afx_lock_queue_head)
    if [ "$head" = "$(basename "$_AFX_LOCK_TICKET")" ]; then
      if [ -f "$AFX_LOCK_FILE" ] && _afx_lock_is_stale; then
        echo "afx-lock: removing stale lock: $(cat "$AFX_LOCK_FILE")" >&2; rm -f "$AFX_LOCK_FILE" "${AFX_LOCK_FILE}.meta"
      fi
      [ -f "$AFX_LOCK_FILE" ] || break
    fi
    if [ "$waited" -ge "$AFX_LOCK_WAIT_S" ]; then
      echo "afx-lock: gave up after ${waited}s; holder: $(cat "$AFX_LOCK_FILE" 2>/dev/null) (queue head: ${head:-none})" >&2
      [ -n "$_t_set" ] && trap - $_t_set; rm -f "$_AFX_LOCK_TICKET"; _AFX_LOCK_TICKET=""; return 1
    fi
    [ $(( waited % 300 )) -eq 0 ] && echo "afx-lock: waiting on $(cat "$AFX_LOCK_FILE" 2>/dev/null) (${waited}s, queue head ${head:-none})" >&2
    sleep "$AFX_LOCK_POLL_S"; waited=$(( waited + AFX_LOCK_POLL_S ))
  done
  [ -n "$_t_set" ] && trap - $_t_set
  echo "$owner $$ $(date -u +%Y-%m-%dT%H:%M:%SZ) $label" > "$AFX_LOCK_FILE"
  afx_platform_proc_record "$$" > "${AFX_LOCK_FILE}.meta" 2>/dev/null || true
  rm -f "$_AFX_LOCK_TICKET"; _AFX_LOCK_TICKET=""
  # Remember WHICH file we locked: callers often pass AFX_LOCK_FILE as a one-call
  # prefix (AFX_LOCK_FILE=... afx_lock_acquire), which does not persist to the
  # EXIT trap. Releasing the default file instead leaked /tmp/afx-heavy-build.lock
  # on 2026-09-26 and stalled the next build for 19 minutes.
  _AFX_LOCK_HELD="$AFX_LOCK_FILE"
  trap 'afx_lock_release' EXIT
}

afx_lock_release() {
  # Only remove the lock if WE hold it (same pid), never someone else's. Also drop our ticket if we die while still queued.
  local f="${_AFX_LOCK_HELD:-$AFX_LOCK_FILE}"
  [ -n "${_AFX_LOCK_TICKET:-}" ] && rm -f "$_AFX_LOCK_TICKET"; _AFX_LOCK_TICKET=""
  if [ -f "$f" ] && [ "$(awk '{print $2}' "$f")" = "$$" ]; then rm -f "$f" "$f.meta"; fi
  _AFX_LOCK_HELD=""
}
