#!/bin/bash
# afx-claude-md-install.sh: install the generated per-machine rules into ~/.claude/CLAUDE.md (every Claude Code session reads that file).
#   afx-claude-md-install.sh                    dry run: which profile, what would change (changes nothing)
#   afx-claude-md-install.sh --apply            write it (a backup of the old file is kept beside it)
#   afx-claude-md-install.sh --profile NAME     force a profile (default: registry= in machine.conf); NAME is a file in agent-rules/profiles/
#   afx-claude-md-install.sh --replace-legacy   with --apply: a file that has no AFX markers is replaced whole (after the backup) instead of appended to
#   afx-claude-md-install.sh --dest FILE        another target file (tests, or a project CLAUDE.md)
# Only the text between the AFX-CLAUDE-MD markers is owned by this script; anything else in the file survives. The profile text is built
# by afx-rules-build.mjs from agent-rules/sections and agent-rules/profiles (one source for every machine). Never deletes a file; no network.
# Exit: 0 ok / nothing to do, 1 a refusal or error, 2 usage. Portable: macOS bash 3.2, Linux, Git Bash.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
APPLY=0; PROFILE=""; LEGACY=0; DEST="${AFX_CLAUDE_MD:-$HOME/.claude/CLAUDE.md}"
CONF="${AFX_MACHINE_CONF:-$HERE/machine.conf}"; [ -f "$CONF" ] || CONF="$HOME/.claude/hooks/afx-guard/machine.conf"
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1;; --replace-legacy) LEGACY=1;;
    --profile) PROFILE="${2:?--profile needs a name}"; shift;;
    --dest) DEST="${2:?--dest needs a file}"; shift;;
    -h|--help) sed -n 2,12p "$0"; exit 0;;
    *) echo "afx-claude-md-install: unknown option $1" >&2; exit 2;;
  esac; shift
done
if [ -z "$PROFILE" ] && [ -f "$CONF" ]; then PROFILE="$(sed -n 's/^registry=//p' "$CONF" | head -1 | tr -d '\r')"; fi
[ -n "$PROFILE" ] || { echo "afx-claude-md-install: no profile: pass --profile NAME (files in agent-rules/profiles) or set registry= in machine.conf" >&2; exit 1; }
SRC="$HERE/agent-rules/generated/CLAUDE.$PROFILE.md"
[ -f "$SRC" ] || { echo "afx-claude-md-install: no generated profile for '$PROFILE' ($SRC). Known: $(ls "$HERE/agent-rules/generated" 2>/dev/null | sed -n 's/^CLAUDE\.\(.*\)\.md$/\1/p' | tr '\n' ' ')" >&2; exit 1; }
BEGIN='<!-- AFX-CLAUDE-MD:BEGIN'; END='<!-- AFX-CLAUDE-MD:END -->'
TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT
if [ -f "$DEST" ] && grep -qF "$BEGIN" "$DEST"; then
  awk -v b="$BEGIN" -v e="$END" -v blk="$SRC" '
    index($0,b)==1 && !done { while ((getline l < blk) > 0) print l; skip=1; done=1; next }
    skip && index($0,e)==1 { skip=0; next }
    !skip { print }' "$DEST" > "$TMP"; MODE="update the managed block"
elif [ -f "$DEST" ] && [ "$LEGACY" = 1 ]; then cp "$SRC" "$TMP"; MODE="replace the whole file (no AFX markers found; --replace-legacy)"
elif [ -f "$DEST" ]; then { cat "$DEST"; [ -n "$(tail -c1 "$DEST")" ] && echo; echo; cat "$SRC"; } > "$TMP"; MODE="append the managed block (the file has no AFX markers; its own text stays)"
else cp "$SRC" "$TMP"; MODE="create the file"
fi
if [ -f "$DEST" ] && cmp -s "$DEST" "$TMP"; then echo "afx-claude-md-install: $DEST already current (profile $PROFILE)"; exit 0; fi
echo "afx-claude-md-install: profile=$PROFILE target=$DEST: $MODE ($(wc -l < "$TMP" | tr -d ' ') lines after)"
[ "$APPLY" = 1 ] || { echo "dry run: nothing changed. Re-run with --apply."; exit 0; }
mkdir -p "$(dirname "$DEST")" || exit 1
if [ -f "$DEST" ]; then BK="$DEST.bak-afx-$(date +%Y%m%d-%H%M%S)"; cp "$DEST" "$BK" || exit 1; echo "backup: $BK"; fi
cat "$TMP" > "$DEST" || exit 1
echo "installed profile $PROFILE into $DEST"
