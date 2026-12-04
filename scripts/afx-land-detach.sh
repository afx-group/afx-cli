#!/bin/bash
# afx-land-detach.sh: SOURCED helper (afx-land.sh). Not run on its own.
#
#   afx_land_detach <logfile> <command> [args...]
#
# Starts <command> detached (nohup, stdin from /dev/null, stdout and stderr to <logfile>) FROM THE REPO'S MAIN CHECKOUT, never from the current
# directory. A background job started inside a worktree keeps that worktree as its working directory for as long as it runs. The post-merge
# verification (afx-main-health.sh) runs for minutes, so afx-land's auto-cleanup could not remove the worktree it had just landed from:
# "worktree-removed=no", exit 8, "LANDED BUT NOT CLEAN" (2026-11-10, hub #1246 and #1247). Starting the job from the main checkout leaves the
# worktree free to be removed the moment the merge is verified.
# Never fails the caller: this is the same fire-and-forget as the inline launches it replaces.
afx_land_detach() {
  local log="$1" gc co
  shift
  gc="$(git rev-parse --git-common-dir 2>/dev/null)"
  co="$(cd "$gc/.." 2>/dev/null && pwd -P)"
  [ -n "$co" ] || co=/
  ( cd "$co" || exit 0; nohup "$@" > "$log" 2>&1 < /dev/null & ) >/dev/null 2>&1
  return 0
}
