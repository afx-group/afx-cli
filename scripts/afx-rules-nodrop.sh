#!/bin/bash
# afx-rules-nodrop.sh: prove that moving a repo's agent rules around (old CLAUDE.md -> new CLAUDE.md + AGENTS.md + generated block) dropped no rule.
#
#   afx-rules-nodrop.sh <repo-dir> --old <file>        <file> = the repo's CLAUDE.md as it was before the move
#   afx-rules-nodrop.sh <repo-dir> --old-ref <git-ref> same, read with `git show <ref>:CLAUDE.md` inside <repo-dir>
#   ... --allow-reworded <substring>                   (repeatable) a missing old line containing <substring> is a justified rewording: it is listed
#                                                      separately under "allowed" and does not make the exit 1. Plain substring match, case-sensitive;
#                                                      give enough text to match only the line you mean (a reworded intro sentence, not a rule).
#
# The recipe (docs: artifacts/afx-website/docs/rules/README.md, "No rule dropped"):
#   1. Normalise old and new: CR removed, runs of blanks collapsed, ends trimmed, empty lines dropped, and the generated rules blocks
#      (AFX-AGENT-RULES and AFX-AGENT-RULES-LINK markers) cut out of every file, because step 2 and 3 check those separately.
#   2. comm -23 <old lines> <CLAUDE.md lines + AGENTS.md lines>: every old line that is in neither new file. The list must hold only
#      lines you can name as reworded intro lines; anything else is a dropped rule.
#   3. The generated block in AGENTS.md / CLAUDE.md / replit.md is exactly what afx-agent-rules-sync.sh renders (that is `sync --check`
#      reporting 0 drifted files), so the generated-block diff is empty.
# Exit: 0 nothing missing (or only allowed rewordings) and 0 drift; 1 old lines missing (listed; judge each one); 3 drift in the generated blocks; 2 usage.
# It never writes in the repo. Portable: bash 3.2, sed, sort, comm.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO=""; OLD=""; OLDREF=""; ALLOWED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --old) OLD="${2:-}"; shift ;;
    --old-ref) OLDREF="${2:-}"; shift ;;
    --allow-reworded) [ -n "${2:-}" ] || { echo "afx-rules-nodrop: --allow-reworded needs a substring" >&2; exit 2; }; ALLOWED="$ALLOWED${ALLOWED:+
}$2"; shift ;;
    -h|--help) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]:-$0}" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
    -*) echo "afx-rules-nodrop: unknown option $1" >&2; exit 2 ;;
    *) REPO="$1" ;;
  esac; shift
done
[ -d "$REPO" ] || { echo "usage: afx-rules-nodrop.sh <repo-dir> (--old <file> | --old-ref <git-ref>)" >&2; exit 2; }
[ -n "$OLD$OLDREF" ] || { echo "afx-rules-nodrop: give --old <file> or --old-ref <git-ref>" >&2; exit 2; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
if [ -n "$OLDREF" ]; then git -C "$REPO" show "$OLDREF:CLAUDE.md" > "$T/old.raw" 2>/dev/null || { echo "afx-rules-nodrop: cannot read CLAUDE.md at $OLDREF" >&2; exit 2; }
else [ -f "$OLD" ] || { echo "afx-rules-nodrop: no such file: $OLD" >&2; exit 2; }; cp "$OLD" "$T/old.raw"; fi
norm() {  # norm <file>: normalised lines, generated blocks cut out, sorted unique
  tr -d '\r' < "$1" | awk '
    index($0, "<!-- AFX-AGENT-RULES:BEGIN") == 1 || index($0, "<!-- AFX-AGENT-RULES-LINK:BEGIN") == 1 { skip = 1; next }
    skip && (index($0, "<!-- AFX-AGENT-RULES:END") == 1 || index($0, "<!-- AFX-AGENT-RULES-LINK:END") == 1) { skip = 0; next }
    !skip { print }' | sed -e 's/[[:space:]][[:space:]]*/ /g' -e 's/^ //' -e 's/ $//' | sed '/^$/d' | sort -u
}
norm "$T/old.raw" > "$T/old"
: > "$T/new.raw"; for f in CLAUDE.md AGENTS.md; do [ -f "$REPO/$f" ] && cat "$REPO/$f" >> "$T/new.raw"; printf '\n' >> "$T/new.raw"; done
norm "$T/new.raw" > "$T/new"
comm -23 "$T/old" "$T/new" > "$T/missing"
# split the missing lines: ones containing an --allow-reworded substring are allowed, the rest are dropped rules
: > "$T/allowed"; : > "$T/dropped"
printf '%b\n' "$ALLOWED" > "$T/allow.pat"
while IFS= read -r line; do
  hit=0
  if [ -n "$ALLOWED" ]; then while IFS= read -r pat; do [ -n "$pat" ] && case "$line" in *"$pat"*) hit=1; break;; esac; done < "$T/allow.pat"; fi
  if [ "$hit" = 1 ]; then printf '%s\n' "$line" >> "$T/allowed"; else printf '%s\n' "$line" >> "$T/dropped"; fi
done < "$T/missing"
N="$(wc -l < "$T/dropped" | tr -d ' ')"; NA="$(wc -l < "$T/allowed" | tr -d ' ')"
bash "$HERE/afx-agent-rules-sync.sh" --check "$REPO" > "$T/sync" 2>&1; SRC=$?
echo "nodrop: old lines $(wc -l < "$T/old" | tr -d ' '), missing from CLAUDE.md + AGENTS.md: $N$([ "$NA" -gt 0 ] && echo " (+ $NA allowed rewording(s))")"
[ "$NA" -gt 0 ] && { echo "--- allowed (justified rewordings, matched by --allow-reworded), $NA line(s):"; cat "$T/allowed"; }
[ "$N" -gt 0 ] && { echo "--- old lines in neither new file (must be reworded intro lines only):"; cat "$T/dropped"; }
tail -n 1 "$T/sync"
if [ "$SRC" -ne 0 ]; then echo "nodrop: generated block drift (sync --check exit $SRC):"; grep '^DRIFT' "$T/sync"; exit 3; fi
[ "$N" -gt 0 ] && exit 1
echo "nodrop: OK"
exit 0
