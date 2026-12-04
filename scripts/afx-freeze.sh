#!/bin/bash
# afx-freeze.sh: declare / lift a machine-wide freeze on heavy local work (R21).
# While a freeze is on, the Claude Code policy hook blocks local pnpm install/build/typecheck/tsc,
# xcodebuild, pod install and expo export/prebuild in every session EXCEPT repos on the allow list.
# Remote gates (afx-remote-gate.sh) and ssh are never blocked.
#   afx-freeze.sh on "<reason>" <repo> [<repo>...]    e.g. on "app 1.0.30 TestFlight ship" my-app
#   afx-freeze.sh off
#   afx-freeze.sh status                              (also shows the prod freeze below)
# PROD freeze (lifecycle control G4, R84 g): a different flag, state/freeze.json {until, scope, reason, set_by}. While it is on for prod-db, afx-remote-ops.sh refuses the
# prod-DB verbs (exit 44), afx-smoke/afx-scheduler/afx-deep-health skip prod, and the policy hook blocks `afx-remote-ops ... --prod`; scope cf-edge refuses cf-edge apply.
#   afx-freeze.sh set --until <ISO|+Nd|+Nh> --scope prod-db[,cf-edge] --reason "<why>" [--by <name>]
#   afx-freeze.sh clear
set -u
_D="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
_SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$_D/afx-platform.sh"
_m=$(afx_config_get clonesRootMac)
ROOT="${AFX_CLONES_ROOT:-${_m/#\~/$HOME}}"
F="$ROOT/.caches/afx-freeze"
case "${1:-status}" in
  on)
    [ $# -ge 3 ] || { echo "usage: afx-freeze.sh on \"<reason>\" <repo> [<repo>...]" >&2; exit 64; }
    reason="$2"; shift 2
    mkdir -p "$(dirname "$F")"
    printf 'reason: %s\nallow: %s\nsince: %s\nby: %s\n' "$reason" "$*" "$(date '+%Y-%m-%d %H:%M %Z')" "${AFX_SESSION_NAME:-$(whoami)}" > "$F"
    cat "$F" ;;
  off)
    if [ -f "$F" ]; then mv "$F" "$F.lifted-$(date +%Y%m%d-%H%M)"; echo "freeze lifted"; else echo "no freeze"; fi ;;
  status)
    if [ -f "$F" ]; then cat "$F"; else echo "no freeze"; fi
    node "$_SELF/afx-freeze-state.mjs" status 2>/dev/null ;;
  set|clear) shift_cmd="$1"; shift; exec node "$_SELF/afx-freeze-state.mjs" "$shift_cmd" "$@" ;;
  *) echo "usage: afx-freeze.sh on|off|status|set|clear" >&2; exit 64 ;;
esac
