#!/bin/bash
# afx-agent-rules-rollout.sh: after the hub's agent-rules template changes, bring every live registered repo's rules block current,
# as ONE docs-only pull request per repo, sequentially (one landing at a time; no parallel installs or builds).
#   afx-agent-rules-rollout.sh [--apply] [--kit|--dependabot] [--only key[,key...]] [--projects FILE] [--registry FILE] [--title TEXT]
#   --kit  roll out the Replit kit (afx-replit-kit-sync.sh: afx-start.sh, afx-workspace-status.sh, afx-finish.sh) instead of the rules
#          block. The files are scripts, so each PR is gated with `bash -n` on them plus `git diff --check`, not --gate-docs-only.
#   --dependabot  roll out the AFX standard .github/dependabot.yml (afx-dependabot-sync.sh, 2026-11-08): weekly, minor+patch grouped, semver-major ignored.
#          A config-only file: gated with `git diff --check`; afx-land treats exactly .github/dependabot.yml as a light-gate path. A repo with a custom
#          dependabot.yml (pip, sub-directories) is skipped by the sync and reported as already current.
# Without --apply it only reports, per repo, whether its block differs from the template (read-only). With --apply, for each live,
# unpaused repo that has a clone on this machine: a worktree off origin/main under <clone>/.claude/worktrees/, afx-agent-rules-sync.sh
# --write there, an explicit-path commit, afx-land.sh --gate-docs-only, then --cleanup. A repo whose block is already current is
# skipped; a repo that fails is reported and the loop continues. Exit 1 if any repo failed. Makes no model calls.
#   AFX_COMMIT_TRAILER   optional text appended to each commit message (for example attribution lines)
# --projects: the shared registry (default: scripts/afx-guard/registry/projects.json, for status and paused).
# --registry: this machine's composed file, for each clone's folder (default: $AFX_REGISTRY, else <AllForX root>/afx-projects.json (afx_registry_path in afx-hub-path.sh;
#   legacy places are still read, with a one-line warning; the older allforx-projects.json name is also read). A repo is joined to its folder by key OR alias, in either direction: the shared
#   key "app" finds the local entry keyed "my-app" (or one that lists "app" as an alias), so the two files need not
#   spell a key the same way. An exact key match always wins over an alias match.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
APPLY=0; KIT=0; DEPBOT=0; ONLY=""; PROJECTS="$HERE/registry/projects.json"; REGISTRY="${AFX_REGISTRY:-}"
TITLE="docs(agent-rules): refresh the AFX rules block from the hub template"
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift;;
    --kit) KIT=1; shift;;
    --dependabot) DEPBOT=1; shift;;
    --only) ONLY="$2"; shift 2;;
    --projects) PROJECTS="$2"; shift 2;;
    --registry) REGISTRY="$2"; shift 2;;
    --title) TITLE="$2"; shift 2;;
    -h|--help) sed -n '2,13p' "$0"; exit 0;;
    *) echo "afx-agent-rules-rollout: unknown argument: $1" >&2; exit 2;;
  esac
done
if [ -z "$REGISTRY" ]; then
  [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ] && . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" 2>/dev/null
  if command -v afx_registry_path >/dev/null 2>&1; then REGISTRY="$(afx_registry_path)"; else REGISTRY="$HOME/Projects/afx-projects.json"; fi
fi
[ -f "$PROJECTS" ] || { echo "afx-agent-rules-rollout: no projects file: $PROJECTS" >&2; exit 2; }
[ -f "$REGISTRY" ] || { echo "afx-agent-rules-rollout: no registry: $REGISTRY" >&2; exit 2; }
SYNC="$HERE/afx-agent-rules-sync.sh"; LAND="$HERE/afx-land.sh"; BRP="rules-rollout"; WHAT="rules block"
if [ "$KIT" = 1 ]; then
  SYNC="$HERE/afx-replit-kit-sync.sh"; BRP="kit-rollout"; WHAT="Replit kit"
  [ "$TITLE" = "docs(agent-rules): refresh the AFX rules block from the hub template" ] && TITLE="chore(replit-kit): carry the Replit task scripts the rules name (start, finish, workspace guard)"
  GATECMD="bash -n scripts/afx-guard/afx-start.sh && bash -n scripts/afx-guard/afx-workspace-status.sh && bash -n scripts/afx-guard/afx-finish.sh && git diff --check origin/main"
fi
if [ "$DEPBOT" = 1 ]; then
  SYNC="$HERE/afx-dependabot-sync.sh"; BRP="dependabot-rollout"; WHAT="dependabot standard"
  [ "$TITLE" = "docs(agent-rules): refresh the AFX rules block from the hub template" ] && TITLE="chore(deps): AFX dependabot standard (weekly, grouped minor+patch, majors in the monthly digest)"
  GATECMD="git diff --check origin/main"
fi
DAY=$(date -u +%Y-%m-%d)

# key|repo|path for every live, unpaused project that has a folder on this machine
PY=python; command -v python >/dev/null 2>&1 || PY=python3
LIST=$($PY - "$PROJECTS" "$REGISTRY" "$ONLY" <<'PY'
import json, os, sys
shared = json.load(open(sys.argv[1], encoding="utf-8-sig"))["projects"]
local = json.load(open(sys.argv[2], encoding="utf-8-sig"))["projects"]
local = list(local.values()) if isinstance(local, dict) else local
def names(p):
    return {str(n).lower() for n in [p.get("key", "")] + list(p.get("aliases") or []) if n}
by_key = {p["key"]: p.get("path", "") for p in local}
def find_path(sp):
    if by_key.get(sp["key"]):
        return by_key[sp["key"]]
    want = names(sp)
    for lp in local:
        if lp.get("path") and want & names(lp):
            return lp["path"]
    return ""
only = {k for k in sys.argv[3].split(",") if k}
for p in shared:
    if p.get("status") != "live" or p.get("paused"):
        continue
    if only and p["key"] not in only:
        continue
    path = find_path(p)
    if path and os.path.isdir(path):
        print(f'{p["key"]}|{p["repo"]}|{path}')
PY
) || { echo "afx-agent-rules-rollout: could not read the registries" >&2; exit 2; }
# python on Windows ends its lines with CRLF; a stray CR would become part of the path ("...repo?") and break every git call
LIST=$(printf '%s\n' "$LIST" | tr -d '\r')
[ -n "$LIST" ] || { echo "afx-agent-rules-rollout: no live repos with a clone here${ONLY:+ matching $ONLY}"; exit 0; }

ok=0; skipped=0; failed=0
while IFS='|' read -r key repo path; do
  [ -n "$key" ] || continue
  if [ "$APPLY" = 0 ]; then
    if bash "$SYNC" --check "$path" >/dev/null 2>&1; then echo "current   $key ($repo)"; else echo "DIFFERS   $key ($repo)"; fi
    continue
  fi
  echo "=== $key ($repo)"
  ferr=$(git -C "$path" fetch origin main -q 2>&1) || { echo "FAILED    $key: fetch failed: $(printf '%s' "$ferr" | tr '\n' ' ' | cut -c1-140)"; failed=$((failed+1)); continue; }
  wt="$path/.claude/worktrees/$BRP-$DAY"; br="wip/$BRP-$DAY"
  if [ -e "$wt" ]; then echo "FAILED    $key: $wt already exists (finish or remove it first)"; failed=$((failed+1)); continue; fi
  git -C "$path" worktree add -b "$br" "$wt" origin/main >/dev/null 2>&1 || { echo "FAILED    $key: could not create the worktree"; failed=$((failed+1)); continue; }
  bash "$SYNC" --write "$wt" >/dev/null 2>&1
  changed=$(git -C "$wt" status --porcelain | sed 's/^...//')
  while IFS= read -r f; do [ -n "$f" ] && git -C "$wt" add -- "$f"; done <<< "$changed"
  # Judge by what git would actually commit: a rewritten file with only line-ending noise stages as nothing.
  if [ -z "$changed" ] || git -C "$wt" diff --cached --quiet; then
    echo "current   $key: already matches the template"
    git -C "$path" worktree remove --force "$wt" >/dev/null 2>&1; git -C "$path" branch -D "$br" >/dev/null 2>&1
    skipped=$((skipped+1)); continue
  fi
  changed=$(git -C "$wt" diff --cached --name-only)
  msg="$TITLE"$'\n\n'"Generated from the hub ($WHAT; $(basename "$SYNC"))."$'\n'"Files: $(printf '%s' "$changed" | tr '\n' ' ')"
  [ -n "${AFX_COMMIT_TRAILER:-}" ] && msg="$msg"$'\n\n'"$AFX_COMMIT_TRAILER"
  git -C "$wt" commit -q -m "$msg" || { echo "FAILED    $key: commit failed"; failed=$((failed+1)); continue; }
  if [ "$KIT" = 1 ] || [ "$DEPBOT" = 1 ]; then out=$(cd "$wt" && bash "$LAND" --gate "$GATECMD" --slug "$repo" --title "$TITLE" 2>&1)
  else out=$(cd "$wt" && bash "$LAND" --gate-docs-only --slug "$repo" --title "$TITLE" 2>&1); fi
  rc=$?
  line=$(printf '%s\n' "$out" | grep -E 'LANDED|STOP \(' | tail -1)
  if [ "$rc" = 0 ] && printf '%s' "$line" | grep -q LANDED; then
    echo "landed    $key: $(printf '%s' "$line" | sed 's/^afx-land: //' | cut -c1-120)"
    (cd "$wt" && bash "$LAND" --cleanup --no-janitor >/dev/null 2>&1) || true
    [ -e "$wt" ] && echo "note      $key: worktree folder left at $wt (use windows/afx-worktree-remove.ps1)"
    ok=$((ok+1))
  else
    echo "FAILED    $key: ${line:-afx-land exit $rc}"; printf '%s\n' "$out" | tail -4 | sed 's/^/    | /'
    failed=$((failed+1))
  fi
done <<< "$LIST"
[ "$APPLY" = 1 ] && echo "rollout: landed $ok, already current $skipped, failed $failed"
[ "$failed" = 0 ]
