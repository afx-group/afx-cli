#!/bin/bash
# afx-gate-locked.sh: run ONE remote gate while holding a per-repo lock, so two agents never start gates for the same repo at once
# (R59: one remote gate per workspace). Venture-generic wrapper around afx-remote-gate.sh; the policy guard exempts it from the
# heavy_local=none block because it is listed in registry/remote-gate-wrappers.txt AND its text calls the dispatcher below.
#   scripts/afx-guard/afx-gate-locked.sh <REPO> <branch> '<gate commands, run from the repo root>'     ('-' = the venture's test_cmd)
#   Accepted command shape (the guard recognises exactly this): [ENV=val ...] [bash ]scripts/afx-guard/afx-gate-locked.sh REPO BRANCH 'cmds'
#   optionally after `cd <dir> &&`; nothing local may be chained before or after it. docs/ops/GATE_LOCKED_WRAPPER.md
# Lock: mkdir ${AFX_GATE_LOCK_DIR:-$HOME/.afx/locks}/gate-<repo>.lock.d (one per repo key). Waits up to AFX_GATE_LOCK_WAIT_S (default 1800 = 30 min),
#   polling every AFX_GATE_LOCK_POLL_S (default 2). A lock whose pid is dead is stale and is taken over. ALWAYS released by a trap (success,
#   failure, signal). Timeout: exit 75, no gate run.
# Env passed through to the gate untouched (AFX_GATE_INCLUDE_DOCS, AFX_GATE_WORKDIR, ...). AFX_REMOTE_GATE overrides the dispatcher path (tests only).
# Output: the dispatcher's output, then a final line GATE_EXIT=<rc> (the dispatcher's own line is kept; one is added only if it printed none).
# Exit: the gate's own exit code; 75 lock timeout; 64 usage.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home), never a literal
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
D="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REMOTE_GATE="${AFX_REMOTE_GATE:-$D/afx-remote-gate.sh}"
[ $# -ge 3 ] || { echo "usage: afx-gate-locked.sh <REPO> <branch> '<commands>'" >&2; exit 64; }
REPO="$1"; BRANCH="$2"; CMDS="$3"
KEY="$(printf '%s' "$REPO" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-64)"
LOCKROOT="${AFX_GATE_LOCK_DIR:-$(afx_home locks)}"; mkdir -p "$LOCKROOT" 2>/dev/null || { echo "afx-gate-locked: cannot create $LOCKROOT" >&2; exit 64; }
LOCK="$LOCKROOT/gate-$KEY.lock.d"
WAIT="${AFX_GATE_LOCK_WAIT_S:-1800}"; POLL="${AFX_GATE_LOCK_POLL_S:-2}"
HELD=0
# Wait marker for `afx capacity`: $LOCKROOT/gate-<key>.marks/<pid>.json {pid,state waiting|holding,label,since}. Written when the wait starts, flipped to
# holding on acquire, removed by the EXIT trap (success, failure, INT, TERM). A marker whose pid is gone is shown as stale and ignored by the readers.
MARKS="$LOCKROOT/gate-$KEY.marks"
mark() { mkdir -p "$MARKS" 2>/dev/null && printf '{"pid":%s,"state":"%s","owner":"%s","label":"%s","since":%s}\n' "$$" "$1" "$(printf '%s' "$REPO" | tr -d '"\\')" "$(printf '%s' "$BRANCH" | tr -d '"\\')" "${SINCE:-$(date +%s)}" > "$MARKS/$$.json" 2>/dev/null; return 0; }
release() { rm -f "$MARKS/$$.json" 2>/dev/null; rmdir "$MARKS" 2>/dev/null; [ "$HELD" = 1 ] && { rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null; HELD=0; }; return 0; }
trap release EXIT
trap 'exit 130' INT; trap 'exit 143' TERM
waited=0; SINCE="$(date +%s)"; mark waiting
while :; do
  if mkdir "$LOCK" 2>/dev/null; then echo "$$" > "$LOCK/pid"; HELD=1; mark holding; break; fi
  opid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$opid" ] && ! kill -0 "$opid" 2>/dev/null; then rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null; continue; fi
  if [ "$waited" -ge "$WAIT" ]; then echo "afx-gate-locked: waited ${waited}s for the $REPO gate lock held by pid ${opid:-?}; giving up" >&2; echo "GATE_EXIT=75"; exit 75; fi
  [ "$waited" = 0 ] && echo "afx-gate-locked: $REPO gate lock held by pid ${opid:-?}; waiting (up to ${WAIT}s)" >&2
  sleep "$POLL"; waited=$((waited + POLL))
done
OUT="$(mktemp "${TMPDIR:-/tmp}/afx-gate-locked.XXXXXX")"
bash "$REMOTE_GATE" "$REPO" "$BRANCH" "$CMDS" 2>&1 | tee "$OUT"
rc=${PIPESTATUS[0]}
grep -q '^GATE_EXIT=' "$OUT" || echo "GATE_EXIT=$rc"
rm -f "$OUT"
exit "$rc"
