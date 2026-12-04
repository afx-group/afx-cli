#!/bin/bash
# afx-agent-rules-stale-proof.sh: decide whether a repo's agent-rules drift is PROVABLY a stale template (safe for afx-land to auto-sync)
# or anything else (a hand edit, unknown content, a missing file, an unreachable hub, a stale installed guard).
#
#   afx-agent-rules-stale-proof.sh <repo> <hub-clone> <sync-script> [N]
#
# Prints exactly one verdict line first, then detail lines. Exit 0 only for STALE-TEMPLATE.
#   STALE-TEMPLATE        every drifted file is byte-identical to what an EARLIER hub template (last N commits of the template file on the
#                         hub's origin/main, default 30) renders for it. Re-syncing only moves the block forward.
#   STALE-GUARD           the installed template (next to <sync-script>) differs from the hub's origin/main template: syncing with it would
#                         DOWNGRADE the block. Run afx-guard-refresh.sh first.
#   NOT-PROVEN <files>    a file is missing, or its content matches no earlier template (a hand edit or unknown content).
#   NO-HUB                the hub clone is missing, cannot be fetched, or has no template history.
# Read-only for <repo>; the hub clone only gets `git fetch origin main`.
# Test-only overrides (honoured ONLY with AFX_TEST_MODE=1, ignored otherwise so an agent cannot point the proof at a fake hub or template):
#   AFX_AGENT_RULES_TEMPLATE_PATH  template path inside the hub (default scripts/afx-guard/agent-rules/afx-agent-rules.template.md)
#   AFX_AGENT_RULES_TEMPLATE       the installed template (default: agent-rules/ next to <sync-script>)
# Line endings: compared CR-insensitively, the same rule as afx-agent-rules-sync.sh --check (a CRLF checkout is not a hand edit).
set -u
if [ "${AFX_TEST_MODE:-}" != 1 ]; then unset AFX_AGENT_RULES_TEMPLATE AFX_AGENT_RULES_TEMPLATE_PATH AFX_HUB; fi
REPO="${1:-}"; HUB="${2:-}"; SYNC="${3:-}"; N="${4:-30}"
TPL_REL="${AFX_AGENT_RULES_TEMPLATE_PATH:-scripts/afx-guard/agent-rules/afx-agent-rules.template.md}"
[ -d "$REPO" ] && [ -f "$SYNC" ] || { echo "NOT-PROVEN (usage: <repo> <hub-clone> <sync-script>)"; exit 2; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
DRIFTED="$(bash "$SYNC" --check "$REPO" 2>/dev/null | sed -n 's/^DRIFT \([^ ]*\) (\(.*\))$/\1 \2/p')"
[ -n "$DRIFTED" ] || { echo "NOT-PROVEN (no drift reported)"; exit 1; }
MISSING="$(printf '%s\n' "$DRIFTED" | awk '$2=="missing"{print $1}' | tr '\n' ' ')"
FILES="$(printf '%s\n' "$DRIFTED" | awk '{print $1}')"
if [ -n "$MISSING" ]; then echo "NOT-PROVEN $MISSING"; echo "missing file(s): nothing to prove stale"; exit 1; fi
git -C "$HUB" rev-parse --git-dir >/dev/null 2>&1 || { echo "NO-HUB"; echo "no hub clone at '$HUB'"; exit 1; }
[ "$(git -C "$HUB" rev-parse --is-shallow-repository 2>/dev/null)" = true ] && { echo "NO-HUB"; echo "hub clone '$HUB' is shallow: the template history is unavailable (run: git -C '$HUB' fetch --unshallow origin main)"; exit 1; }
git -C "$HUB" fetch -q origin main >/dev/null 2>&1 || { echo "NO-HUB"; echo "cannot fetch origin main in the hub clone"; exit 1; }
git -C "$HUB" show "origin/main:$TPL_REL" > "$T/hub.tpl" 2>/dev/null || { echo "NO-HUB"; echo "origin/main has no $TPL_REL"; exit 1; }
SYNC_DIR="$(cd "$(dirname "$SYNC")" && pwd)"
INSTALLED="${AFX_AGENT_RULES_TEMPLATE:-$SYNC_DIR/agent-rules/afx-agent-rules.template.md}"
if [ ! -f "$INSTALLED" ] || ! cmp -s "$INSTALLED" "$T/hub.tpl"; then
  echo "STALE-GUARD"; echo "installed guard is stale: run afx-guard-refresh.sh (installed template differs from hub origin/main)"; exit 1
fi
COMMITS="$(git -C "$HUB" log --format=%H -n "$N" origin/main -- "$TPL_REL" 2>/dev/null)"
[ -n "$COMMITS" ] || { echo "NO-HUB"; echo "no template history on hub origin/main"; exit 1; }
PROVEN=""
for c in $COMMITS; do
  git -C "$HUB" show "$c:$TPL_REL" > "$T/old.tpl" 2>/dev/null || continue
  rm -rf "$T/s"; mkdir -p "$T/s"
  for f in $FILES; do mkdir -p "$T/s/$(dirname "$f")"; cp "$REPO/$f" "$T/s/$f"; done
  AFX_AGENT_RULES_TEMPLATE="$T/old.tpl" AFX_RULES_REPO_SLUG="" bash "$SYNC" --write "$T/s" >/dev/null 2>&1 || continue
  for f in $FILES; do
    case " $PROVEN " in *" $f "*) continue;; esac
    if cmp -s <(tr -d '\r' < "$REPO/$f") <(tr -d '\r' < "$T/s/$f"); then PROVEN="$PROVEN $f"; echo "matched earlier template ${c:0:12}: $f" >> "$T/detail"; fi
  done
done
UNPROVEN=""
for f in $FILES; do case " $PROVEN " in *" $f "*) ;; *) UNPROVEN="$UNPROVEN $f";; esac; done
if [ -n "$UNPROVEN" ]; then echo "NOT-PROVEN${UNPROVEN}"; echo "content matches no earlier hub template (hand edit or unknown content)"; exit 1; fi
echo "STALE-TEMPLATE"; cat "$T/detail" 2>/dev/null
exit 0
