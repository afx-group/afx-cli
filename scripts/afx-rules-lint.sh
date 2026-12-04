#!/bin/bash
# afx-rules-lint.sh: lint the generated rules file CORE.md (rule R52, docs/RULES_GOVERNANCE.md). Read-only, no network, no model calls.
#   afx-rules-lint.sh [--core FILE] [--template FILE] [--root DIR] [--baseline FILE] [--external-root DIR]
# Fails (exit 1) when:
#   1. a rule block in CORE.md lacks a "- **Why:**", "- **How to apply:**" or "- **Check:**" line (blocks listed as legacy in the baseline are only warned about);
#   2. an R-number is declared twice (two `### R<nn>` headings, or one id in two registry rows) or skipped inside the declared range
#      (gaps listed as `reserved|R<nn>|reason` in the baseline are allowed);
#   3. the template block names an R-id that CORE.md does not declare;
#   4. a Check line (or a registry Enforcer cell) names a script or file that does not exist. A file in another repo is written
#      `<repo>:<path>`; it is verified only when --external-root DIR (the folder holding the clones) is given, else reported as INFO (ref for the git lookup: $AFX_RULES_EXTERNAL_REF, default origin/main).
# Baseline file (default scripts/afx-guard/agent-rules/rules-lint-baseline.txt), one entry per line, `#` comments:
#   legacy|<exact ### heading>      block that predates the Why/How/Check format (warned, not failed; remove the line when you add the lines)
#   reserved|R<nn>|<reason>         an R-number deliberately not in CORE.md
# Exit codes: 0 clean (warnings allowed), 1 findings, 2 usage or unreadable input. Works with bash 3.2 and BSD awk/sed/grep.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CORE=""; TEMPLATE=""; BASELINE=""; EXT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --core) CORE="${2:-}"; shift 2;;
    --template) TEMPLATE="${2:-}"; shift 2;;
    --root) ROOT="${2:-}"; shift 2;;
    --baseline) BASELINE="${2:-}"; shift 2;;
    --external-root) EXT="${2:-}"; shift 2;;
    -h|--help) sed -n '2,17p' "$0"; exit 0;;
    *) echo "afx-rules-lint: unknown argument: $1" >&2; exit 2;;
  esac
done
[ -n "$CORE" ] || CORE="$ROOT/artifacts/afx-website/docs/rules/CORE.md"
[ -n "$TEMPLATE" ] || TEMPLATE="$ROOT/scripts/afx-guard/agent-rules/afx-agent-rules.template.md"
[ -n "$BASELINE" ] || BASELINE="$ROOT/scripts/afx-guard/agent-rules/rules-lint-baseline.txt"
[ -r "$CORE" ] || { echo "afx-rules-lint: cannot read CORE.md: $CORE" >&2; exit 2; }
[ -r "$TEMPLATE" ] || { echo "afx-rules-lint: cannot read template: $TEMPLATE" >&2; exit 2; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
: > "$T/base"; [ -r "$BASELINE" ] && grep -v '^[[:space:]]*#' "$BASELINE" > "$T/base"
FIND=0; WARNS=0
bad() { echo "LINT $*"; FIND=$((FIND+1)); }
warn() { echo "WARN $*"; WARNS=$((WARNS+1)); }

# Split the "Rules (full text)" part of CORE.md into one file per "### " block: $T/blk.N (first line = heading).
awk -v d="$T" '
  /^## Rules \(full text\)/ {on=1; next}
  /^## / && on {on=0}
  on && /^### / {n++; f=d "/blk." n}
  on && n>0 {print > f}
' "$CORE"
NB=0; for f in "$T"/blk.*; do [ -f "$f" ] && NB=$((NB+1)); done
[ "$NB" -gt 0 ] || { echo "LINT CORE.md: no rule blocks found under '## Rules (full text)'"; exit 1; }

resolve() { # $1 path -> 0 when it exists somewhere a Check may name
  for b in "" "scripts/afx-guard/" "scripts/afx-guard/claude-hooks/" "scripts/" "artifacts/afx-website/"; do
    [ -e "$ROOT/$b$1" ] && return 0
  done
  return 1
}
check_token() { # $1 where, $2 token (path or repo:path)
  local tok="$2" repo path
  case "$tok" in
    *:*) repo="${tok%%:*}"; path="${tok#*:}"
         if [ -n "$EXT" ]; then
           ref="${AFX_RULES_EXTERNAL_REF:-origin/main}"
           [ -e "$EXT/$repo/$path" ] || git -C "$EXT/$repo" cat-file -e "$ref:$path" 2>/dev/null || bad "$1: Check names a file that does not exist in $repo (working tree or $ref): $path"
         else echo "INFO $1: external check not verified (no --external-root): $tok"; fi;;
    *) resolve "$tok" || bad "$1: Check names a file that does not exist in the hub: $tok";;
  esac
}
EXTRE='[A-Za-z0-9_./-]+(:[A-Za-z0-9_./-]+)?\.(sh|mjs|json|md|txt|ts)'

# 1 + 4: per-block checks
for f in "$T"/blk.*; do
  [ -f "$f" ] || continue
  head1="$(head -1 "$f")"
  title="${head1#\#\#\# }"
  if grep -q -x -F "legacy|$title" "$T/base"; then
    warn "legacy block without Why/How/Check (baseline): $title"
    continue
  fi
  missing=""
  grep -q '^- \*\*Why:\*\*' "$f" || missing="$missing Why"
  grep -q '^- \*\*How to apply:\*\*' "$f" || missing="$missing How-to-apply"
  grep -q '^- \*\*Check:\*\*' "$f" || missing="$missing Check"
  if [ -n "$missing" ]; then bad "block '$title' lacks:$missing"; fi
  chk="$(grep '^- \*\*Check:\*\*' "$f" | head -1)"
  [ -n "$chk" ] || continue
  toks="$(printf '%s\n' "$chk" | grep -o '`[^`]*`' | tr -d '`' | awk '{print $1}' | grep -E "^$EXTRE\$" | sort -u)"
  if [ -z "$toks" ]; then
    printf '%s' "$chk" | grep -q -i 'review' || bad "block '$title': Check names no script or file (name one, or say review and who)"
  else
    for t in $toks; do check_token "block '$title'" "$t"; done
  fi
done

# 2: ids. Rule headings (### R<nn>) and registry rows.
grep -h '^### R[0-9][0-9] ' "$T"/blk.* 2>/dev/null | sed -E 's/^### (R[0-9][0-9]).*/\1/' | sort | uniq -d > "$T/dupheads"
while IFS= read -r id; do [ -n "$id" ] && bad "rule heading $id is declared twice"; done < "$T/dupheads"
# registry table: | Section | Rule ids | Status | Enforcer | Applies |
awk -F'|' '/^## Registry/ {on=1; next} /^## / && on {on=0} on && /^\| / && $3 ~ /[RU]-?[0-9][0-9]/ {print $3 "\t" $2 "\t" $5}' "$CORE" > "$T/reg"
: > "$T/rids"
while IFS="$(printf '\t')" read -r ids title enf; do
  for id in $(printf '%s' "$ids" | tr ',' ' '); do
    case "$id" in R[0-9][0-9]) echo "$id" >> "$T/rids";; esac
  done
done < "$T/reg"
sort "$T/rids" | uniq -d | while IFS= read -r id; do [ -n "$id" ] && echo "LINT rule id $id appears in more than one registry row"; done > "$T/dupreg"
cat "$T/dupreg"; FIND=$((FIND+$(wc -l < "$T/dupreg" | tr -d ' ')))
sort -u "$T/rids" > "$T/rset"
if [ -s "$T/rset" ]; then
  lo="$(head -1 "$T/rset" | sed 's/R//; s/^0//')"; hi="$(tail -1 "$T/rset" | sed 's/R//; s/^0//')"
  i="$lo"
  while [ "$i" -le "$hi" ]; do
    id="R$i"; [ "$i" -lt 10 ] && id="R0$i"
    if ! grep -q -x -F "$id" "$T/rset"; then
      grep -q -F "reserved|$id|" "$T/base" || bad "R-number $id is skipped (declare it, or add 'reserved|$id|<reason>' to the baseline)"
    fi
    i=$((i+1))
  done
fi
# A reserved id that is now declared is stale
grep '^reserved|' "$T/base" | while IFS='|' read -r _ rid _; do grep -q -x -F "$rid" "$T/rset" && echo "LINT baseline reserves $rid but CORE.md declares it (remove the baseline line)"; done > "$T/stale"
cat "$T/stale"; FIND=$((FIND+$(wc -l < "$T/stale" | tr -d ' ')))

# 3: template references
grep -o -w 'R[0-9][0-9]' "$TEMPLATE" | sort -u | while IFS= read -r id; do
  grep -q -x -F "$id" "$T/rset" || echo "LINT template names $id, which CORE.md does not declare"
done > "$T/tref"
cat "$T/tref"; FIND=$((FIND+$(wc -l < "$T/tref" | tr -d ' ')))

# 4b: registry Enforcer cells must name existing hub scripts (bare afx-*.sh / .mjs names)
while IFS="$(printf '\t')" read -r ids title enf; do
  for n in $(printf '%s' "$enf" | grep -o -E 'afx-[a-z0-9-]+\.(sh|mjs)' | sort -u); do
    resolve "$n" || echo "LINT registry enforcer of '$(echo $title)' names a script that does not exist in the hub: $n"
  done
done < "$T/reg" > "$T/enf"
cat "$T/enf"; FIND=$((FIND+$(wc -l < "$T/enf" | tr -d ' ')))

echo "afx-rules-lint: $NB block(s), $FIND finding(s), $WARNS warning(s)"
[ "$FIND" -eq 0 ]
