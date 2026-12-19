#!/bin/bash
# afx-agent-roster-lint.sh: lint the reusable subagent definitions in .claude/agents (rule R61). Read-only, no network, no model calls.
#   afx-agent-roster-lint.sh [--dir DIR] [--today YYYY-MM-DD] [--max-age-days N]
# Fails (exit 1) when a *.md file (README.md excluded) lacks frontmatter name, description, a model of haiku or sonnet,
# a "Last verified: YYYY-MM-DD" line or a "Lessons" line. Warns when Last verified is older than --max-age-days (default 90).
# Exit codes: 0 clean (warnings allowed), 1 findings, 2 usage. Works with bash 3.2 and BSD tools.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
DIR="$HERE/../../.claude/agents"; TODAY="$(date +%Y-%m-%d)"; MAXAGE=90
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:-}"; shift 2;;
    --today) TODAY="${2:-}"; shift 2;;
    --max-age-days) MAXAGE="${2:-}"; shift 2;;
    -h|--help) sed -n '2,6p' "$0"; exit 0;;
    *) echo "afx-agent-roster-lint: unknown argument: $1" >&2; exit 2;;
  esac
done
[ -d "$DIR" ] || { echo "afx-agent-roster-lint: no such directory: $DIR" >&2; exit 2; }
epoch() { date -j -f %Y-%m-%d "$1" +%s 2>/dev/null || date -d "$1" +%s 2>/dev/null; }
FIND=0; WARNS=0; N=0
bad() { echo "LINT $*"; FIND=$((FIND+1)); }
for f in "$DIR"/*.md; do
  [ -e "$f" ] || continue
  b="$(basename "$f")"; [ "$b" = "README.md" ] && continue
  N=$((N+1))
  fm="$(awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} NR>1{print}' "$f")"
  [ -n "$fm" ] || { bad "$b: no frontmatter"; continue; }
  echo "$fm" | grep -q '^name:[[:space:]]*[^[:space:]]' || bad "$b: frontmatter name missing"
  echo "$fm" | grep -q '^description:[[:space:]]*[^[:space:]]' || bad "$b: frontmatter description missing"
  echo "$fm" | grep -Eq '^model:[[:space:]]*(haiku|sonnet)[[:space:]]*$' || bad "$b: model must be haiku or sonnet"
  grep -Eq 'Lessons' "$f" || bad "$b: no Lessons line"
  lv="$(grep -Eo 'Last verified:[[:space:]]*[0-9]{4}-[0-9]{2}-[0-9]{2}' "$f" | head -1 | grep -Eo '[0-9]{4}-[0-9]{2}-[0-9]{2}')"
  if [ -z "$lv" ]; then bad "$b: no 'Last verified: YYYY-MM-DD' line"; continue; fi
  a="$(epoch "$lv")"; t="$(epoch "$TODAY")"
  if [ -n "$a" ] && [ -n "$t" ] && [ $(( (t - a) / 86400 )) -gt "$MAXAGE" ]; then
    echo "WARN $b: last verified $lv is over $MAXAGE days old; refresh or delete it"; WARNS=$((WARNS+1))
  fi
done
echo "afx-agent-roster-lint: $N agent file(s), $FIND finding(s), $WARNS warning(s)"
[ "$FIND" -eq 0 ]
