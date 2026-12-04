#!/bin/bash
# afx-security-baseline-sweep.sh: REPORT-ONLY fleet runner for the template's security-baseline conformance checker
# (platform-kit/templates/security-baseline/conformance/afx-security-check.mjs). For every git repo directly under the
# clones root it exports origin/main with `git archive` into a temp dir (the checkout is never touched), runs the checker
# (node only, no installs) with --json and prints a table: repo x check id = finding count ("." pass, "-" n/a).
#
#   afx-security-baseline-sweep.sh [--json] [--strict] [--checker security|interconnect|both] [--repo NAME]... [--ref REF]
#     --checker security (default) runs the security-baseline checker; interconnect runs the template's afx-interconnect-check.mjs
#               (platform-kit/templates/interconnect-kit/conformance, check id no-handwritten-venture-fetch) the same hermetic way;
#               both runs the two and merges their check ids per repo. --strict only looks at the two security ids.
#     --json    machine-readable aggregate (file:line + message per finding, never secret values) instead of the table
#     --strict  exit 1 when any repo has a no-tracked-env or no-unverified-email-true finding (default: always exit 0)
#     --repo    only that directory name (repeatable)      --ref  ref to export (default origin/main)
#   Env: AFX_CLONES_ROOT (default: the machine registry root via afx-platform.sh), AFX_TEMPLATE_CLONE (default
#   $AFX_CLONES_ROOT/afx-template; the checker is exported from its origin/main), AFX_SECURITY_CHECKER (override: path
#   to a checker file, used by tests), AFX_INTERCONNECT_CHECKER (same, for the interconnect checker). Repos without the ref are listed as skipped. Heuristic leads, not verdicts.
# Exit 0 (2 usage, 3 checker not found). bash 3.2 safe.
set -u
export LC_ALL=C GIT_TERMINAL_PROMPT=0
_D="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
JSON=0; STRICT=0; REF=origin/main; ONLY=(); WHICH=security
while [ $# -gt 0 ]; do case "$1" in
  --json) JSON=1 ;; --strict) STRICT=1 ;; --repo) shift; ONLY+=("${1:-}") ;; --ref) shift; REF="${1:-origin/main}" ;;
  --checker) shift; WHICH="${1:-}" ;;
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
  *) echo "afx-security-baseline-sweep: unknown argument $1" >&2; exit 2 ;; esac; shift; done
if [ -n "${AFX_CLONES_ROOT:-}" ]; then CLONES="$AFX_CLONES_ROOT"; else . "$_D/afx-platform.sh"; CLONES="$(afx_platform_clones_root)"; fi
[ -d "$CLONES" ] || { echo "afx-security-baseline-sweep: no clones root ($CLONES)" >&2; exit 2; }
unset $(git rev-parse --local-env-vars 2>/dev/null) GIT_PREFIX 2>/dev/null || true
case "$WHICH" in security|interconnect|both) ;; *) echo "afx-security-baseline-sweep: --checker must be security, interconnect or both" >&2; exit 2 ;; esac
W="$(mktemp -d "${TMPDIR:-/tmp}/afx-secsweep.XXXXXX")"; trap 'rm -rf "$W"' EXIT
TPL="${AFX_TEMPLATE_CLONE:-$CLONES/afx-template}"
KINDS=""; { [ "$WHICH" = security ] || [ "$WHICH" = both ]; } && KINDS="security"
{ [ "$WHICH" = interconnect ] || [ "$WHICH" = both ]; } && KINDS="$KINDS interconnect"
# resolve one checker file per kind: env override, else exported from the template's REF
resolve_chk() { # kind -> path on stdout
  local k="$1" ov rel f
  if [ "$k" = security ]; then ov="${AFX_SECURITY_CHECKER:-}"; rel=platform-kit/templates/security-baseline/conformance; f=afx-security-check.mjs
  else ov="${AFX_INTERCONNECT_CHECKER:-}"; rel=platform-kit/templates/interconnect-kit/conformance; f=afx-interconnect-check.mjs; fi
  if [ -n "$ov" ]; then echo "$ov"; return; fi
  mkdir -p "$W/tpl-$k"
  git -C "$TPL" archive "$REF" "$rel" 2>/dev/null | tar -x -C "$W/tpl-$k" 2>/dev/null
  echo "$W/tpl-$k/$rel/$f"
}
for k in $KINDS; do
  c="$(resolve_chk "$k")"
  [ -f "$c" ] || { echo "afx-security-baseline-sweep: $k checker not found ($c); check AFX_TEMPLATE_CLONE / $REF" >&2; exit 3; }
  eval "CHK_$k=\"\$c\""
done
mkdir -p "$W/out"; : > "$W/skipped"; : > "$W/failed"
for d in "$CLONES"/*/; do
  n="$(basename "$d")"
  if [ "${#ONLY[@]}" -gt 0 ]; then m=0; for o in "${ONLY[@]}"; do [ "$o" = "$n" ] && m=1; done; [ $m = 1 ] || continue; fi
  git -C "$d" rev-parse --git-dir >/dev/null 2>&1 || continue
  sha="$(git -C "$d" rev-parse --verify -q "$REF^{commit}" 2>/dev/null)" || { echo "$n" >> "$W/skipped"; continue; }
  X="$W/x"; rm -rf "$X"; mkdir -p "$X"
  git -C "$d" archive "$REF" 2>/dev/null | tar -x -C "$X" 2>/dev/null
  # the checker's no-tracked-env check lists tracked files from a .git dir: give the export a throwaway index (force-add, ignores .gitignore)
  GIT_CONFIG_GLOBAL=/dev/null git -C "$X" init -q >/dev/null 2>&1 && GIT_CONFIG_GLOBAL=/dev/null git -C "$X" add -f -A >/dev/null 2>&1
  printf '%s' "$sha" > "$W/out/$n.sha"
  for k in $KINDS; do
    eval "c=\$CHK_$k"
    if node "$c" "$X" --json > "$W/out/$n.$k.raw" 2>"$W/err"; [ -s "$W/out/$n.$k.raw" ]; then :
    else echo "$n($k)" >> "$W/failed"; rm -f "$W/out/$n.$k.raw"; fi
  done
  rm -rf "$X"
done
node - "$W" "$JSON" "$STRICT" <<'JS'
const fs = require("fs"), path = require("path");
const [W, json, strict] = [process.argv[2], process.argv[3] === "1", process.argv[4] === "1"];
const lines = (f) => (fs.existsSync(f) ? fs.readFileSync(f, "utf8").split("\n").filter(Boolean) : []);
const repos = {}, ids = [];
for (const f of fs.readdirSync(path.join(W, "out")).filter((x) => x.endsWith(".raw")).sort()) {
  const n = f.replace(/\.(security|interconnect)\.raw$/, ""); let r;
  try { r = JSON.parse(fs.readFileSync(path.join(W, "out", f), "utf8")); } catch { fs.appendFileSync(path.join(W, "failed"), n + "\n"); continue; }
  const sha = fs.readFileSync(path.join(W, "out", n + ".sha"), "utf8").slice(0, 9);
  if (!repos[n]) repos[n] = { sha, filesScanned: 0, checks: {} };
  repos[n].filesScanned = Math.max(repos[n].filesScanned, r.filesScanned || 0);
  for (const c of r.checks) { if (!ids.includes(c.id)) ids.push(c.id); repos[n].checks[c.id] = { status: c.status, count: c.findings.length, findings: c.findings.map((x) => ({ file: x.file, line: x.line, message: x.message || "" })) }; }
}
const skipped = lines(path.join(W, "skipped")), failed = lines(path.join(W, "failed"));
const STRICT_IDS = ["no-tracked-env", "no-unverified-email-true"];
const strictHits = Object.entries(repos).flatMap(([n, r]) => STRICT_IDS.filter((i) => r.checks[i] && r.checks[i].count > 0).map((i) => `${n}:${i}=${r.checks[i].count}`));
if (json) console.log(JSON.stringify({ tool: "afx-security-baseline-sweep", checks: ids, repos, skipped, failed, strictHits }, null, 2));
else {
  const cell = (c) => (!c ? "?" : c.status === "n/a" ? "-" : c.count === 0 ? "." : String(c.count));
  const nameW = Math.max(4, ...Object.keys(repos).map((s) => s.length));
  console.log("repo".padEnd(nameW), "sha      ", ...ids.map((_, i) => "C" + (i + 1)));
  for (const [n, r] of Object.entries(repos)) console.log(n.padEnd(nameW), r.sha.padEnd(9), ...ids.map((i) => cell(r.checks[i]).padStart(2)));
  const tot = ids.map((i) => Object.values(repos).reduce((s, r) => s + ((r.checks[i] && r.checks[i].count) || 0), 0));
  console.log("TOTAL".padEnd(nameW), "".padEnd(9), ...tot.map((t) => String(t).padStart(2)));
  console.log("\nlegend: . pass, - n/a, N findings");
  ids.forEach((i, k) => console.log(`  C${k + 1} = ${i}`));
  if (skipped.length) console.log("skipped (no ref): " + skipped.join(", "));
  if (failed.length) console.log("checker failed/unparseable: " + failed.join(", "));
  if (strictHits.length) console.log("strict hits: " + strictHits.join(" "));
}
fs.writeFileSync(path.join(W, "strict"), strictHits.length ? "1" : "0");
JS
[ "$STRICT" = 1 ] && [ "$(cat "$W/strict" 2>/dev/null)" = 1 ] && exit 1
exit 0
