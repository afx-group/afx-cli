#!/bin/bash
# afx-land-queue.sh: FIFO landing queue, sourced by afx-land.sh (2026-10-31). Not run on its own.
#
# Problem: the hub gate takes 15-25 minutes. Four agents landing at once each gated, then found origin/main had moved (another PR merged
# first) and re-ran the whole gate, repeatedly. Fix: take a ticket BEFORE the gate, wait for your turn, merge origin/<base> right after
# getting it, then gate. Only the ticket holder gates and merges, so the tip it gated is the tip it lands on.
#
# Where the ticket lives: a ref on origin, refs/afx/land-queue/<repo>/<epoch>-<host>-<pid>. Every agent (Mac or Replit) reaches origin, so
# the queue works across machines with no shared disk and no extra service (the same namespace already carries branch snapshots,
# refs/afx/branch/*). A ticket is a commit whose message is "<host> <pid> <epoch>"; the queue order is the ref name order (sorted by the
# zero-padded epoch). Whoever has the lowest live ticket holds the turn.
#   heartbeat   a background loop adds a fast-forward commit to the ticket every AFX_LAND_QUEUE_BEAT_S (60), never a force-push.
#   stale       a ticket is dropped by anyone when its newest commit is older than AFX_LAND_QUEUE_STALE_S (900), or at once when it names
#               THIS host and its pid is dead. kill -9 on the holder is covered: its heartbeat loop sees the parent gone and deletes the ticket.
#   timeout     AFX_LAND_QUEUE_WAIT_S (10800) then exit 6 with the holder named; progress line every 60 s.
#   fail open   if origin cannot be reached or the ref cannot be pushed (permissions, offline) the landing continues WITHOUT a turn and
#               says so: the queue speeds landings up, it is not a safety gate (step 6b still re-checks origin/<base> and re-merges).
#   default OFF (landing policy 2026-11-08). Opt in: AFX_LAND_QUEUE=1 (any repo) or AFX_LAND_QUEUE_REPOS="afx-hub ..."; AFX_LAND_QUEUE=0 forces off.
# Trade-off: a git ref needs no new infrastructure and survives a machine going away (the stale rule reclaims it), but it is polled
# (10 s), and holders on different machines are compared by commit time, so keep clocks roughly right. A GitHub label/comment ticket would
# need the API and rate limits and offers no better ordering; a lock file on one machine would be invisible to Replit agents.

# R83: standard ~/.afx paths come from the registry (afx_home), never a literal
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
_lq_now() { date +%s; }
_lq_host() { hostname -s 2>/dev/null || echo host; }

afx_lq_enabled() {  # afx_lq_enabled <repo-name>
  # OFF by default (owner 2026-11-08, landing policy): the local gate slot lock bounds the work, so no cross-machine queue. Opt in with AFX_LAND_QUEUE=1
  # (any repo) or by naming repos in AFX_LAND_QUEUE_REPOS.
  case "${AFX_LAND_QUEUE:-}" in 0|off|no) return 1;; 1|on|yes) return 0;; esac
  case " ${AFX_LAND_QUEUE_REPOS:-} " in *" $1 "*) return 0;; esac
  return 1
}

# --prune: a ticket deleted on origin (finished or dropped by its owner) must vanish from the local mirror or it ghosts the queue (lesson 27)
_lq_fetch() { git fetch --prune -q origin "+refs/afx/land-queue/$AFX_LQ_REPO/*:refs/afx-lq/$AFX_LQ_REPO/*" 2>/dev/null; }
_lq_list() { git for-each-ref --format='%(refname)' "refs/afx-lq/$AFX_LQ_REPO/" 2>/dev/null | sort; }  # local mirror names, oldest first
_lq_remote_ref() { echo "refs/afx/land-queue/$AFX_LQ_REPO/${1##*/}"; }

_lq_stale() {  # _lq_stale <local mirror ref>: 0 when the ticket's owner is gone
  local r="$1" msg host pid ts newest age first
  msg="$(git log -1 --format=%s "$r" 2>/dev/null)"; host="${msg%% *}"; pid="${msg#* }"; pid="${pid%% *}"
  if [ "$host" = "$(_lq_host)" ] && [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then return 0; fi
  # a ticket older than AFX_LAND_QUEUE_MAX_S (6 h) is dropped on any machine, whatever its heartbeat says (a wedged lander must not hold the queue)
  first="${r##*/}"; first="${first%%-*}"; case "$first" in ''|*[!0-9]*) :;; *) first=$(( 10#$first )); [ $(( $(_lq_now) - first )) -gt "${AFX_LAND_QUEUE_MAX_S:-21600}" ] && return 0;; esac
  newest="$(git log -1 --format=%ct "$r" 2>/dev/null)"; [ -z "$newest" ] && return 0
  age=$(( $(_lq_now) - newest ))
  [ "$age" -gt "${AFX_LAND_QUEUE_STALE_S:-900}" ]
}

_lq_commit() {  # _lq_commit [parent]: a new ticket commit on the empty tree
  local tree; tree="$(git mktree </dev/null)" || return 1
  GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-afx-land}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-afx-land@localhost}" \
  GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-afx-land}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-afx-land@localhost}" \
    git commit-tree "$tree" ${1:+-p "$1"} -m "$(_lq_host) $$ $(_lq_now) ${AFX_LQ_LABEL:-}$(_lq_turn_suffix)" 2>/dev/null
}

# Turn marker (2026-11-08): the heartbeat copies " TURN=<epoch>" into every beat once this landing has the turn, so every waiter can compute
# HOW LONG the holder has held it (ticket age alone includes its own wait). The file lives in the local git dir; the heartbeat subshell reads it.
_lq_turn_suffix() { local f="${AFX_LQ_TURNFILE:-}" t; [ -n "$f" ] && [ -s "$f" ] && { t="$(cat "$f" 2>/dev/null)"; printf ' TURN=%s' "$t"; }; return 0; }

# Gate-duration history (2026-11-08): afx-land.sh appends "<epoch> <repo> <seconds> <rc>" after every heavy gate; the queue ETA is the median of
# the last 5 clean durations of this repo, else AFX_LAND_ETA_DEFAULT_S (1200 = 20 min) per position.
afx_lq_history_file() { echo "${AFX_LAND_HISTORY_FILE:-$(afx_home land-history)/gate-durations.tsv}"; }
afx_lq_record_duration() {  # afx_lq_record_duration <repo> <seconds> <rc>
  local f; f="$(afx_lq_history_file)"; mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  printf '%s %s %s %s\n' "$(_lq_now)" "$1" "$2" "$3" >> "$f" 2>/dev/null; return 0
}
afx_lq_median_s() {  # afx_lq_median_s <repo>: median of the last 5 rc=0 durations, else the default
  local f; f="$(afx_lq_history_file)"
  if [ -r "$f" ]; then
    awk -v r="$1" '$2==r && $4==0 && $3+0>0 {print $3}' "$f" | tail -n 5 | sort -n | awk '{a[NR]=$1} END{ if(NR==0) exit 1; print (NR%2) ? a[(NR+1)/2] : int((a[NR/2]+a[NR/2+1])/2) }' && return 0
  fi
  echo "${AFX_LAND_ETA_DEFAULT_S:-1200}"
}
_lq_holder_age() {  # _lq_holder_age <local mirror ref>: seconds since the holder took its turn (TURN= marker), else the ticket age; prints "<age> <turn|ticket>"
  local r="$1" msg turn first
  msg="$(git log -1 --format=%s "$r" 2>/dev/null)"
  case "$msg" in *" TURN="*) turn="${msg##* TURN=}"; turn="${turn%% *}"; echo "$(( $(_lq_now) - turn )) turn"; return 0;; esac
  first="${r##*/}"; first="${first%%-*}"; first=$(( 10#$first ))
  echo "$(( $(_lq_now) - first )) ticket"
}
_lq_fmt_min() { echo "$(( ($1 + 59) / 60 ))m"; }

afx_lq_release() {
  [ -n "${AFX_LQ_HB:-}" ] && { kill "$AFX_LQ_HB" >/dev/null 2>&1; wait "$AFX_LQ_HB" 2>/dev/null; AFX_LQ_HB=""; }
  if [ -n "${AFX_LQ_REF:-}" ]; then
    git push -q origin --delete "$AFX_LQ_REF" >/dev/null 2>&1
    git update-ref -d "refs/afx-lq/$AFX_LQ_REPO/${AFX_LQ_REF##*/}" >/dev/null 2>&1
    AFX_LQ_REF=""
  fi
  [ -n "${AFX_LQ_TURNFILE:-}" ] && rm -f "$AFX_LQ_TURNFILE" 2>/dev/null
  unset AFX_LAND_QUEUE_HELD AFX_LAND_QUEUE_HB
  return 0
}

_lq_heartbeat() {  # background loop; ends (and deletes the ticket) when the owning afx-land process is gone
  local parent="$1" ref="$2" cur="$3" new
  while :; do
    sleep "${AFX_LAND_QUEUE_BEAT_S:-60}"
    if ! kill -0 "$parent" 2>/dev/null; then git push -q origin --delete "$ref" >/dev/null 2>&1; exit 0; fi
    AFX_LQ_PID="$parent" new="$(_lq_commit "$cur")" && git push -q origin "$new:$ref" >/dev/null 2>&1 && cur="$new"
  done
}

# afx_lq_enqueue <repo-name> <label>: take a ticket and start its heartbeat; does NOT wait. 0 always (fail open: no ticket = no turn needed).
afx_lq_enqueue() {
  local label="${2:-}"
  AFX_LQ_REPO="$1"; AFX_LQ_LABEL="$label"; AFX_LQ_REF=""; AFX_LQ_HB=""
  if [ -n "${AFX_LAND_QUEUE_HELD:-}" ] && git ls-remote --exit-code origin "$AFX_LAND_QUEUE_HELD" >/dev/null 2>&1; then
    # re-exec of the same landing (same pid): the ticket and its heartbeat loop are still ours
    AFX_LQ_REF="$AFX_LAND_QUEUE_HELD"; AFX_LQ_HB="${AFX_LAND_QUEUE_HB:-}"; _lq_fetch
    AFX_LQ_TURNFILE="$(git rev-parse --absolute-git-dir 2>/dev/null)/afx-lq-turn.$$"; export AFX_LQ_TURNFILE
    echo "afx-land: queue: still holding $AFX_LQ_REF (re-run pass)"; return 0
  fi
  local sha ref
  sha="$(_lq_commit)" || { echo "afx-land: queue: cannot create a ticket; continuing WITHOUT a turn (AFX_LAND_QUEUE=0 silences this)"; return 0; }
  ref="refs/afx/land-queue/$AFX_LQ_REPO/$(printf '%012d' "$(_lq_now)")-$(_lq_host)-$$"
  if ! git push -q origin "$sha:$ref" >/dev/null 2>&1; then
    echo "afx-land: queue: could not push a ticket to origin ($ref); continuing WITHOUT a turn. Step 6b still re-checks origin/<base>."; return 0
  fi
  AFX_LQ_REF="$ref"; git update-ref "refs/afx-lq/$AFX_LQ_REPO/${ref##*/}" "$sha" >/dev/null 2>&1
  AFX_LQ_TURNFILE="$(git rev-parse --absolute-git-dir 2>/dev/null)/afx-lq-turn.$$"; rm -f "$AFX_LQ_TURNFILE" 2>/dev/null; export AFX_LQ_TURNFILE
  ( _lq_heartbeat "$$" "$ref" "$sha" ) >/dev/null 2>&1 &
  AFX_LQ_HB=$!; export AFX_LAND_QUEUE_HELD="$ref" AFX_LAND_QUEUE_HB="$AFX_LQ_HB"
  echo "afx-land: queue: enqueued ${ref##*/}"
  return 0
}

# afx_lq_wait_head: block until this landing's ticket is the oldest live one. 0 = its turn (or no ticket: fail open), 1 = timed out (ticket released).
afx_lq_wait_head() {
  local t0 last=-1 waited=0 head pos r n ref="${AFX_LQ_REF:-}"
  [ -n "$ref" ] || return 0
  t0="$(_lq_now)"
  while :; do
    _lq_fetch || echo "afx-land: queue: fetch of the queue failed (retrying)" >&2
    pos=0; head=""
    for r in $(_lq_list); do
      if [ "${r##*/}" != "${ref##*/}" ] && _lq_stale "$r"; then
        echo "afx-land: queue: dropping stale ticket ${r##*/} ($(git log -1 --format=%s "$r" 2>/dev/null))"
        git push -q origin --delete "$(_lq_remote_ref "$r")" >/dev/null 2>&1; git update-ref -d "$r" >/dev/null 2>&1; continue
      fi
      pos=$(( pos + 1 )); [ -z "$head" ] && head="$r"
      [ "${r##*/}" = "${ref##*/}" ] && break
    done
    if [ "${head##*/}" = "${ref##*/}" ]; then [ -n "${AFX_LQ_TURNFILE:-}" ] && _lq_now > "$AFX_LQ_TURNFILE" 2>/dev/null; echo "afx-land: queue: your turn (ticket ${ref##*/}, waited $(( $(_lq_now) - t0 ))s)"; return 0; fi
    waited=$(( $(_lq_now) - t0 ))
    if [ "$waited" -ge "${AFX_LAND_QUEUE_WAIT_S:-10800}" ]; then
      echo "afx-land: queue: gave up after ${waited}s; still behind ${head##*/} ($(git log -1 --format=%s "$head" 2>/dev/null))" >&2
      afx_lq_release; return 1
    fi
    n=$(( waited / 60 ))
    if [ "$n" -ne "$last" ]; then
      local med age kind eta rest
      med="$(afx_lq_median_s "$AFX_LQ_REPO")"; set -- $(_lq_holder_age "$head"); age="$1"; kind="$2"
      rest=$(( med - age )); [ "$kind" = turn ] || rest="$med"; [ "$rest" -lt 0 ] && rest=0
      eta=$(( rest + (pos - 2) * med )); [ "$pos" -le 1 ] && eta=0; [ "$eta" -lt 0 ] && eta=0
      echo "afx-land: queue: waiting for turn, position $pos, holder ${head##*/} (${waited}s) | eta ~$(_lq_fmt_min "$eta") (gate median $(_lq_fmt_min "$med")) | holder_age=${age}s ($kind)"
      last="$n"
    fi
    sleep "${AFX_LAND_QUEUE_POLL_S:-10}"
  done
}

# afx_lq_enter <repo-name> <label>: the original one-step form (take a ticket, wait for the turn): returns 0 with the turn (or failing open), 1 on timeout
afx_lq_enter() {
  afx_lq_enqueue "$@"
  [ -n "${AFX_LQ_REF:-}" ] || return 0
  afx_lq_wait_head
}

# MERGE-ORDER QUEUE (2026-11-29): cross-machine FIFO for the MERGE step only. A lander enqueues BEFORE its gate (afx_lq_enqueue, no wait), gates in
# parallel with the others, and merges only when its ticket is the oldest live one (afx_lq_wait_head, called by afx-land.sh step 6b). Same refs and
# heartbeat as above, so a dead lander's ticket goes away: pid dead on this machine at once, no heartbeat for AFX_LAND_QUEUE_STALE_S (900), or older
# than AFX_LAND_QUEUE_MAX_S (21600 = 6 h) anywhere (_lq_stale). On by default for afx-hub; AFX_LAND_MERGE_QUEUE=1 any repo, =0 off.
afx_lq_merge_enabled() {  # afx_lq_merge_enabled <repo-name>
  case "${AFX_LAND_MERGE_QUEUE:-}" in 0|off|no) return 1;; 1|on|yes) return 0;; esac
  case "${AFX_LAND_QUEUE:-}" in 0|off|no) return 1;; esac
  [ "$1" = afx-hub ]
}
