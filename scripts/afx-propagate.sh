#!/bin/bash
# afx-propagate.sh: push a hub change out to every live repo with ONE command and a short answer (token-light for agents).
#   afx-propagate.sh rules|kit|dependabot [--apply] [--only key[,key...]] [--title TEXT]
# rules: re-render the shared agent-rules block into every live repo's rules files (AGENTS.md, replit.md, Cursor rule, Copilot
#   instructions, CONVENTIONS.md): one docs-only pull request per repo, landed one at a time (afx-agent-rules-rollout.sh).
#   It always runs the CURRENT rollout script and template, exported from the hub's origin/main, never a stale checkout.
#   Without --apply it only reports which repos have a clone on this machine (read-only; it compares LOCAL files, and clones can lag
#   origin/main, so "differs" can be a false alarm: --apply checks origin/main and skips repos already current).
#   The full per-repo output goes to ~/.afx/logs/propagate-rules-<stamp>.log; this script prints the summary only.
# kit: the same rollout for the Replit kit (afx-replit-kit-sync.sh): afx-start.sh, afx-workspace-status.sh and the afx-finish.sh shim, so every
#   command a venture's rules name exists in its own checkout (and so in its Replit workspace after align-main). Gated with bash -n.
# dependabot (2026-11-08): the AFX standard .github/dependabot.yml (weekly, minor+patch grouped, semver-major ignored; afx-dependabot-sync.sh), one
#   config-only PR per repo; a repo with a custom dependabot.yml (pip, sub-directories) is skipped. Majors go to afx-major-digest.mjs, monthly.
# Env: AFX_HUB (hub clone), AFX_PROJECTS_JSON (this machine's registry), AFX_COMMIT_TRAILER (attribution lines for each commit),
#      AFX_PROPAGATE_SCRIPTS (use this scripts/afx-guard folder instead of exporting origin/main; tests).
# Exit: 0 ok, 1 a repo failed, 2 usage / hub not found.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home); a stale AFX_GUARD_DIR export without it falls back to this script's own folder
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
G="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
[ -f "$G/afx-platform.sh" ] && . "$G/afx-platform.sh"

what="${1:-}"; [ $# -gt 0 ] && shift
APPLY=0; ONLY=""; TITLE="docs(rules): refresh the shared agent-rules block (afx propagate rules)"
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --title) TITLE="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "afx propagate: unknown argument $1" >&2; exit 2 ;;
  esac
done
KITARG=""
case "$what" in
  rules) ;;
  kit) KITARG="--kit"; [ "$TITLE" = "docs(rules): refresh the shared agent-rules block (afx propagate rules)" ] && TITLE="chore(replit-kit): carry the Replit task scripts the rules name (start, finish, workspace guard)" ;;
  dependabot) KITARG="--dependabot"; [ "$TITLE" = "docs(rules): refresh the shared agent-rules block (afx propagate rules)" ] && TITLE="chore(deps): AFX dependabot standard (weekly, grouped minor+patch, majors in the monthly digest)" ;;
  *) echo "usage: afx propagate rules|kit|dependabot [--apply] [--only key,key]" >&2; exit 2 ;;
esac

HUB="${AFX_HUB:-$(sed -n 's/^hub=//p' "$HOME/.claude/hooks/afx-guard/machine.conf" 2>/dev/null | head -1)}"
REG="${AFX_PROJECTS_JSON:-}"
if [ -z "$REG" ] && type afx_config_get >/dev/null 2>&1; then REG=$(afx_config_get registryFile 2>/dev/null); REG="${REG/#\~/$HOME}"; fi
LOGDIR="$(afx_home logs)"; mkdir -p "$LOGDIR" "$(afx_home build)"
LOG="$LOGDIR/propagate-rules-$(date +%Y%m%d-%H%M%S)-$$.log"

SCRIPTS="${AFX_PROPAGATE_SCRIPTS:-}"; TMP=""
if [ -z "$SCRIPTS" ]; then
  [ -n "$HUB" ] && [ -d "$HUB/.git" ] || { echo "afx propagate: hub clone not found (set hub= in machine.conf or AFX_HUB)" >&2; exit 2; }
  TMP="$(afx_home build)/propagate.$$"; mkdir -p "$TMP"
  git -C "$HUB" fetch -q origin main 2>/dev/null
  git -C "$HUB" archive origin/main scripts/afx-guard | tar -x -C "$TMP" || { echo "afx propagate: could not export origin/main from $HUB" >&2; rm -rf "$TMP"; exit 2; }
  SCRIPTS="$TMP/scripts/afx-guard"
fi
trap '[ -n "$TMP" ] && rm -rf "$TMP"' EXIT
ROLL="$SCRIPTS/afx-agent-rules-rollout.sh"
[ -f "$ROLL" ] || { echo "afx propagate: $ROLL not found" >&2; exit 2; }

args=(--projects "$SCRIPTS/registry/projects.json" --title "$TITLE")
# A configured registry path that does not exist made the rollout exit "no registry"; skip it so the rollout falls back to
# ~/afx-projects.json, ~/allforx-projects.json, ~/Projects/*.
[ -n "$REG" ] && [ -f "$REG" ] && args+=(--registry "$REG")
[ -n "$KITARG" ] && args+=("$KITARG")
[ -n "$ONLY" ] && args+=(--only "$ONLY")
[ "$APPLY" = 1 ] && args+=(--apply)
bash "$ROLL" "${args[@]}" > "$LOG" 2>&1
rc=$?

if [ "$APPLY" = 1 ]; then
  summary=$(grep -E '^rollout:' "$LOG" | tail -1)
  echo "$what: ${summary:-no summary line (see log)}"
  failed=$(grep -E '^failed ' "$LOG" | sed -E 's/^failed +([^:]+):.*/\1/' | tr '\n' ' ')
  [ -n "$failed" ] && echo "failed: $failed"
  echo "log: $LOG"
else
  n=$(grep -cE '^(DIFFERS|current) ' "$LOG"); d=$(grep -cE '^DIFFERS ' "$LOG")
  echo "$what (dry run, local clones): $d of $n differ. Run: afx propagate $what --apply   (it checks origin/main and skips repos already current)"
  echo "log: $LOG"
fi
exit $rc
