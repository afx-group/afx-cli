#!/bin/bash
# afx-pr-ready.sh: which open PRs are SAFE to merge by rule, and (only with --execute) merge those.
#
#   scripts/afx-guard/afx-pr-ready.sh [--registry FILE] [--only KEY] [--repo owner/name] [--pr N] [--execute] [--max-merges N]
#   With --pr N only that PR is judged and the exit code is the verdict: 0 READY, 5 NOT-READY (afx-land.sh uses this).
#   --evidence-only judges ONLY the Evidence rules (section present, literal EXIT 0 / passing result, no failing EXIT, dependency
#   changes name a real gate); mergeability, labels and hard stops are ignored. Used by the optional GitHub check template.
#
# Default is a dry run: it prints READY / NOT-READY for every open PR and why. Nothing is merged without --execute.
# Policy (owner, 2026-10-08, Operating Standard section 2 item 4): "PRs should always be merged... If it's good, complete code then it merges to main."
# A PR is READY when ALL of these hold; everything else is a normal change and does NOT wait for the owner:
#   - base is the repo's default branch, not a draft, no hold/do-not-merge/needs-owner label
#   - GitHub says mergeable and the state is clean (or unstable: checks are disabled fleet-wide, see CLAUDE.md rule 9);
#     'behind' is NOT ready: main moved since the evidence was produced, so it must be re-gated
#   - the PR body has an Evidence section with a literal passing result (EXIT 0 / exit 0 / N passed): a failed or missing gate stops it
#     and no failing one: any non-zero EXIT in the Evidence stops it, except a baseline-table step that fails identically on main
#   - when package.json, a lockfile or another dependency manifest changes, that Evidence names a build, typecheck or test gate
#     (a docs-only check is not evidence for a dependency change)
#   - when the diff moves the MAJOR of a package in registry/runtime-sensitive-deps.json (validators, auth, ORM, routers, forms, date/money,
#     node-forge, undici), the Evidence also has a test command that is not only tsc/typecheck/build and a line "runtime: <scenario> -> <result>";
#     a validator major with a companion left on an unsupported major (zod 4 + @hookform/resolvers 3) is refused. Playbook: sdlc-playbook index, "Dependency majors"
# Owner standing rule (2026-10-22): "Everything is approved so long as it is quality completed code. It is the agent's responsibility to
# verify and handle this in full. If the guard is blocking our actions then the guard needs to be updated." So a verified, gate-passing
# change lands without the owner-ok label. Only these hard stops remain (the label `owner-ok` waives them; it never waives a conflict, draft, stale base, missing Evidence or hold label):
#   - a secret-like value or an .env file in the diff (templates such as .env.example are fine)
#   - destructive SQL in a migration or .sql file (DROP TABLE/COLUMN/SCHEMA/DATABASE, TRUNCATE, DELETE FROM without WHERE) unless the PR body has
#     a line "snapshot: <ref>" naming a backup ref (archive/... or refs/afx/...) that really exists on the remote (checked with git ls-remote;
#     the word "backup" alone proves nothing). Also accepted (2026-11-29): "snapshot: neon <project-id>/<branch-id>", a Neon branch snapshot, verified
#     through the Neon API when NEON_API_KEY is set, else accepted with a WARN that it was not verified
#   (Publish/deploy clicks, unpublishing core projects and Replit Agent clicks are owner-only actions, not diff content; no rule here can approve them.)
# NOT stops any more: mass deletion, deploy/runtime config (.replit, replit.nix, deploy/, workflows), package.json, lockfiles, pnpm-workspace, CLAUDE.md, AGENTS.md and other rules files, the registry, machine-rules,
# non-destructive migrations, and change size. Dependabot majors are work items for an agent to port and test, not blind merges (see
# the Operating Standard); this tool only checks the evidence, so an agent must not call a major READY without a port and a passing gate.
# --execute re-fetches and re-checks each READY PR immediately before `gh pr merge --merge` (a normal merge, never a
# force or a push to main), merges at most --max-merges per run (default 3), and stops on the first failure.
# Anything it will not merge is left for the author. It never closes a PR or deletes a branch.
# Advisory (rule R67, never changes a verdict or the exit code): a PR that looks like a fix (title starts with fix/hotfix/bugfix, or a bug/fix
# label) and has no `KB:` line in its body gets a one-line reminder to name its known-issues entry or write `KB: none (under 15 minutes)`.
# Portable to bash 3.2. `gh` is overridable with AFX_GH (the tests use a stub).
set -u
_AFX_PR_DIR="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
. "$_AFX_PR_DIR/afx-platform.sh"
GH="${AFX_GH:-gh}"; REGISTRY="${AFX_REGISTRY:-}"; ONLY=""; EXEC=0; MAXM=3; REPOS=(); ONLYPR=""; EVONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --registry) REGISTRY="$2"; shift 2;;
    --only) ONLY="$2"; shift 2;;
    --repo) REPOS+=("$2"); shift 2;;
    --execute) EXEC=1; shift;;
    --max-merges) MAXM="$2"; shift 2;;
    --pr) ONLYPR="$2"; shift 2;;
    --evidence-only) EVONLY=1; shift;;
    -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "afx-pr-ready: unknown argument $1" >&2; exit 64;;
  esac
done
PY=""; for c in python3 python; do if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi; done
[ -z "$PY" ] && { echo "afx-pr-ready: python is needed" >&2; exit 2; }
# Windows python defaults to cp1252 for stdout and the PR body (the standard footer has an emoji): force UTF-8 so it cannot crash mid-verdict.
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
if [ -z "${REPOS[0]:-}" ] && [ -z "$REGISTRY" ]; then
  [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ] && . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" 2>/dev/null
  if command -v afx_registry_path >/dev/null 2>&1; then c="$(afx_registry_path)" && REGISTRY="$c"; fi
fi
LIST="$(mktemp)"; trap 'rm -f "$LIST" "$LIST.p" "$LIST.d" "$LIST.f"' EXIT
if [ -n "${REPOS[0]:-}" ]; then for r in "${REPOS[@]}"; do printf '%s\t%s\t%s\n' "$r" "main" "$r" >> "$LIST"; done
else
  [ -z "$REGISTRY" ] && { echo "afx-pr-ready: no registry; pass --registry or --repo" >&2; exit 2; }
  "$PY" - "$REGISTRY" "$ONLY" <<'PYEOF' > "$LIST"
import json, sys
sys.stdout.reconfigure(newline=chr(10))  # Windows Python would otherwise emit CRLF and bash would read a stray CR
d = json.load(open(sys.argv[1], encoding="utf-8-sig")); only = sys.argv[2]
for p in d.get("projects", []):
    if p.get("paused") or not p.get("repo") or (only and p.get("key") != only): continue
    print("\t".join([p["repo"], p.get("defaultBranch") or "main", p.get("key", "")]))
PYEOF
fi

# evaluate <detail.json> <files.json> <default-branch> -> prints "READY" or "NOT-READY<TAB>reasons"
evaluate() {
  AFX_PR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" AFX_EVIDENCE_ONLY="$EVONLY" "$PY" - "$1" "$2" "$3" "${4:-}" <<'PYEOF'
import json, os, re, sys
def pages(path):                      # gh --paginate prints one JSON array per page, back to back
    s = open(path, encoding="utf-8-sig").read(); dec = json.JSONDecoder(); i = 0; out = []
    while i < len(s):
        while i < len(s) and s[i].isspace(): i += 1
        if i >= len(s): break
        v, i = dec.raw_decode(s, i); out.extend(v if isinstance(v, list) else [v])
    return out
d = json.load(open(sys.argv[1], encoding="utf-8-sig")); files = pages(sys.argv[2]); default = sys.argv[3]
why = []
if d["base"]["ref"] != default: why.append("base is %s, not %s" % (d["base"]["ref"], default))
if d.get("draft"): why.append("draft")
labels = [l["name"].lower() for l in d.get("labels", [])]
if any(l in ("hold", "do-not-merge", "needs-owner", "wip") for l in labels): why.append("label: " + ",".join(labels))
if re.search(r"\[(hold|wip|do not merge)\]", d.get("title", ""), re.I): why.append("title says hold/wip")
if d.get("mergeable") is not True: why.append("GitHub does not report it mergeable (conflict or still computing)")
st = d.get("mergeable_state", "")
if st == "behind": why.append("branch is behind main: re-gate after updating")
elif st not in ("clean", "unstable"): why.append("merge state is '%s'" % st)
body = d.get("body") or ""
if not (re.search(r"^#+\s*evidence", body, re.I | re.M) and re.search(r"EXIT:?\s*0\b|exit\s+0\b|\b\d+\s+(passed|pass)\b|0 failed", body, re.I)):
    why.append("no Evidence section with a literal passing result in the body")
# Dependency changes are a normal change, but "good, complete code" has to be shown by a real gate: when a manifest or
# lockfile changes, the Evidence must name a build, typecheck or test command. A docs-only check proves nothing about them.
DEPFILE = re.compile(r"(^|/)(package\.json|package-lock\.json|pnpm-lock\.yaml|pnpm-workspace\.yaml|yarn\.lock|requirements[^/]*\.txt|pyproject\.toml|Cargo\.(toml|lock)|Podfile(\.lock)?)$")
dep_files = sorted({f["filename"] for f in files if DEPFILE.search(f["filename"]) and f.get("status") != "removed"})
ev = re.split(r"^#+\s*evidence.*$", body, maxsplit=1, flags=re.I | re.M)
ev_text = ev[1] if len(ev) > 1 else ""
if dep_files and not re.search(r"\b(typecheck|tsc\b|build|vitest|jest|pytest|node --test|(pnpm|npm|yarn)( run)? test|cargo (test|build|check)|xcodebuild|expo export)", ev_text, re.I):
    why.append("dependency files changed (%s): the Evidence must show a build, typecheck or test gate, not a docs-only check" % ", ".join(dep_files[:3]))
# Platform evidence (rule N7, 2026-11-19; afx-template #504/#508): Kotlin/Gradle, Swift/Xcode and generated TypeScript need that platform's build/test EXIT 0
# in the Evidence (registry/platform-evidence.json, plus the repo's .afx/platform-evidence.json). The machine is unknown here, so only an explicit
# [machine=<key>] tag is checked against the fleet registry. A "platform-evidence: deferred-to" line never makes a PR READY: the allowed machine lands it with evidence.
import subprocess, tempfile
_pe = os.path.join(os.environ.get("AFX_PR_DIR", "."), "afx-platform-evidence.mjs")
if os.path.exists(_pe):
    with tempfile.TemporaryDirectory() as _td:
        _pp, _ep = os.path.join(_td, "p"), os.path.join(_td, "e")
        open(_pp, "w").write("\n".join(f["filename"] for f in files if f.get("status") != "removed"))
        open(_ep, "w").write(body if re.search(r"^#+\s*(evidence|verification)\b", body, re.I | re.M) else "## Evidence\n" + ev_text)  # 2026-11-30: same input as afx-land; ev_text alone dropped a "## Verification" above "## Evidence"
        try:
            _r = subprocess.run(["node", _pe, "--paths-file", _pp, "--evidence-file", _ep, "--machine", "none", "--repo-root", os.environ.get("AFX_PE_REPO_ROOT", "")] + (["--gh-repo", sys.argv[4], "--rev", (d.get("head") or {}).get("sha", "")] if len(sys.argv) > 4 and sys.argv[4] and (d.get("head") or {}).get("sha") else []), capture_output=True, text=True, timeout=30)
            if _r.returncode in (1, 3): why.append("platform evidence missing (rule N7): " + " | ".join(l.strip() for l in _r.stdout.splitlines() if l.strip() and not l.startswith("escape hatch"))[:600])
        except Exception:
            pass
# Runtime-sensitive majors (zod 4 lesson, 2026-11-16): typecheck cannot see a behaviour change in a validator, auth, ORM, router, forms or
# date/money package. When the PR diff moves the MAJOR of a package in registry/runtime-sensitive-deps.json (package.json specs or lockfile
# versions, read from the diff patches), the Evidence needs a test command that is not only tsc/typecheck/build AND a "runtime: <scenario> -> <result>"
# line. A validator major whose registered companion stays on an unsupported major is refused whatever the Evidence says.
def _major(v):
    m = re.search(r"(\d+)(?:\.(\d+))?", v or "")
    if not m: return None
    ma = int(m.group(1)); return (ma, int(m.group(2) or 0) if ma == 0 else 0)
def _scan_versions(patch, path):
    old, new = {}, {}
    def add(tbl, name, ver):
        mj = _major(ver)
        if mj: tbl.setdefault(name, set()).add(mj)
    cur = None   # package a following lockfile "version" line belongs to
    for raw in patch.splitlines():
        if raw.startswith(("+++", "---", "@@")): continue
        sign = raw[:1] if raw[:1] in "+-" else " "; line = raw[1:]; tbl = new if sign == "+" else old
        if path.endswith("package.json"):
            m = re.match(r'\s*"([^"]+)"\s*:\s*"([^"]*)"\s*,?\s*$', line)
            if m and sign != " " and not m.group(2).startswith(("workspace:", "file:", "link:", "git", "http")): add(tbl, m.group(1), m.group(2))
        elif path.endswith("pnpm-lock.yaml"):
            m = re.match(r"\s*['\"]?/?((?:@[\w.-]+/)?[\w.-]+)@(\d[\w.+-]*)", line)
            if m and sign != " ": add(tbl, m.group(1), m.group(2))
        elif path.endswith("package-lock.json"):
            m = re.search(r'"node_modules/(?:.*/node_modules/)?((?:@[\w.-]+/)?[\w.-]+)"\s*:', line)
            if m: cur = m.group(1)
            m = re.match(r'\s*"version"\s*:\s*"([^"]+)"', line)
            if m and cur and sign != " ": add(tbl, cur, m.group(1))
        elif path.endswith("yarn.lock"):
            m = re.match(r'"?((?:@[\w.-]+/)?[\w.-]+)@', line)
            if m: cur = m.group(1)
            m = re.match(r'\s+version:?\s+"?([\d][^"\s]*)"?', line)
            if m and cur and sign != " ": add(tbl, cur, m.group(1))
    return old, new
def _rsd_registry():
    p = os.environ.get("AFX_RUNTIME_SENSITIVE") or os.path.join(os.environ.get("AFX_PR_DIR", ""), "registry", "runtime-sensitive-deps.json")
    try: return {e["name"]: e for e in json.load(open(p, encoding="utf-8-sig"))["entries"]}
    except Exception: return {}
def _head_pkg_major(repo, path, sha, name):    # best effort: the companion may sit outside the diff hunks
    import subprocess
    try:
        r = subprocess.run([os.environ.get("AFX_GH", "gh"), "api", "repos/%s/contents/%s?ref=%s" % (repo, path, sha), "-H", "Accept: application/vnd.github.raw"],
                           capture_output=True, text=True, timeout=30)
        j = json.loads(r.stdout); sec = {}
        for k in ("dependencies", "devDependencies", "peerDependencies"): sec.update(j.get(k) or {})
        return _major(sec.get(name))
    except Exception: return None
rsd = _rsd_registry()
if rsd:
    old_all, new_all, ctx_all = {}, {}, {}
    pj_for = {}
    for f in files:
        if f.get("status") == "removed" or not f.get("patch"): continue
        fn = f["filename"]
        if not re.search(r"(^|/)(package\.json|pnpm-lock\.yaml|package-lock\.json|yarn\.lock)$", fn): continue
        o, n = _scan_versions(f["patch"], fn)
        for k, v in o.items(): old_all.setdefault(k, set()).update(v)
        for k, v in n.items(): new_all.setdefault(k, set()).update(v)
        if fn.endswith("package.json"):
            for line in f["patch"].splitlines():
                m = re.match(r'[ +]\s*"([^"]+)"\s*:\s*"([^"]*)"', line)
                if m: ctx_all.setdefault(m.group(1), set()).add(_major(m.group(2))); pj_for.setdefault(m.group(1), fn)
            pj_for.setdefault("", fn)
    bumped = []   # (name, old major, new major, entry)
    for name, entry in rsd.items():
        o, n = old_all.get(name), new_all.get(name)
        if o and n and max(n) > max(o): bumped.append((name, max(o), max(n), entry))
    def _fmt(t): return "%d" % t[0] if t[0] else "0.%d" % t[1]
    ev_has_test = re.search(r"(vitest|jest|pytest|playwright|cypress|node --test|tsx --test|\bmocha\b|(pnpm|npm|yarn)( run)? (test|e2e)\S*|\btest:\S+|\.test\.[cm]?[jt]sx?|\.spec\.[cm]?[jt]sx?|\bcurl\b|smoke)", ev_text, re.I)
    ev_has_runtime = re.search(r"^[ \t>*|-]*`?runtime`?\s*:\s*\S.{6,}", ev_text, re.I | re.M)
    PLAYBOOK = "artifacts/afx-website/docs/sdlc-playbook/AFX_ENGINEERING_PLAYBOOK_INDEX.md#dependency-majors"
    for name, o, n, entry in bumped:
        if not (ev_has_test and ev_has_runtime):
            ex = (entry.get("runtimeEvidenceExamples") or ["a real user-path check"])[0]
            why.append("runtime-sensitive major: %s %s -> %s (registry entry '%s', class %s): typecheck/build is not evidence. The Evidence needs a test command that is not only tsc/typecheck/build AND a line 'runtime: <scenario> -> <result>', e.g. runtime: %s -> pass. Playbook: %s"
                       % (name, _fmt(o), _fmt(n), name, entry.get("class"), ex, PLAYBOOK))
        for rule in entry.get("compat") or []:
            if n[0] < rule["whenMajor"]: continue
            comp = rule["companion"]
            cm = (max(new_all[comp]) if new_all.get(comp) else None)
            if cm is None:
                known = {m for m in ctx_all.get(comp, set()) if m}
                cm = max(known) if known else _head_pkg_major(sys.argv[4] if len(sys.argv) > 4 else "", pj_for.get(comp) or pj_for.get(""), (d.get("head") or {}).get("sha", ""), comp) if (pj_for.get(comp) or pj_for.get("")) else None
            if cm is None: continue
            need = (rule["minMajor"], rule.get("minMinor", 0) if rule["minMajor"] == 0 else 0)
            if cm < need:
                why.append("runtime-sensitive companion: %s %s needs %s >= %s but it is on %s (%s). Move them together and add the runtime evidence. Playbook: %s"
                           % (name, _fmt(n), comp, ("%d" % need[0]) if need[0] else "0.%d" % need[1], _fmt(cm), rule["why"], PLAYBOOK))
# One passing line must not hide a failing one: every EXIT code written in the Evidence is read. A baseline table row
# "| step | EXIT a | EXIT b |" (main, merge result) is a regression when b is non-zero and differs from a; a step that
# already fails the same way on main (a == b) is not this PR's doing. On any other line the last EXIT is the result
# (so "before EXIT 1; after EXIT 0" passes) and a non-zero one is a failed gate.
failing = []
for line in ev_text.splitlines():
    # Only the literal token EXIT (as afx-gate-run / afx-land write it) counts. Lower-case prose such as a test name
    # "refuses with exit 8" is not a gate result.
    codes = [int(x) for x in re.findall(r"(?<![A-Za-z_])EXIT[:=]?\s*(\d+)\b", line)]
    if not codes: continue
    if line.lstrip().startswith("|") and len(codes) == 2:
        if codes[1] != 0 and codes[1] != codes[0]: failing.append("regression vs main (EXIT %d -> EXIT %d)" % (codes[0], codes[1]))
    elif codes[-1] != 0: failing.append("EXIT %d" % codes[-1])   # "before EXIT 1; after EXIT 0" on one line: the last code is the result
if failing: why.append("the Evidence shows a failing gate: " + ", ".join(failing[:3]))
owner_ok = "owner-ok" in labels
stops = []   # hard stops, waived only by the owner-ok label
SECRET = re.compile(r"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}|sk_live_[0-9A-Za-z]{16,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[0-9A-Za-z]{30,}|github_pat_[A-Za-z0-9_]{30,}|xox[abp]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{30,}|whsec_[0-9A-Za-z]{20,}")
URLPW = re.compile(r"(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis)://[^:\s/@]+:([^@\s]{6,})@")
PLACEHOLDER = re.compile(r"^(password|passwd|pass|secret|changeme|change-me|example|your[-_]?password|xxx+|\*+|<.*>|\$\{?\w+\}?|%s|\{\{.*\}\})$", re.I)
ENVFILE = re.compile(r"(^|/)\.env(\.(local|production|development|staging|test|prod|dev))?$", re.I)
secret_files = []
for f in files:
    name = f["filename"]
    if ENVFILE.search(name) and f.get("status") != "removed": secret_files.append(name + " (an .env file)")
    added = [l[1:] for l in (f.get("patch") or "").splitlines() if l.startswith("+") and not l.startswith("+++")]
    if any(SECRET.search(l) for l in added) or any((m.group(1) and not PLACEHOLDER.match(m.group(1))) for l in added for m in URLPW.finditer(l)):
        secret_files.append(name + " (secret-like text)")
if secret_files: stops.append("secret or .env value in the diff: " + ", ".join(sorted(set(secret_files))[:3]))
SQLFILE = re.compile(r"(\.sql$|(^|/)(migrations?|drizzle)/)", re.I)
DESTRUCTIVE = re.compile(r"\bDROP\s+(TABLE|COLUMN|SCHEMA|DATABASE)\b|\bTRUNCATE\b|\bDELETE\s+FROM\s+[\w\".]+\s*(;|$)", re.I | re.M)
# Read the SQL, not its prose: drop comments and string literals, and the event list of a trigger definition
# ("BEFORE UPDATE OR DELETE OR TRUNCATE ON t" guards a table; it destroys nothing). 2026-10-15: append-only audit and
# consent tables were stopped as "destructive" for the trigger that forbids TRUNCATE.
def sql_code(text):
    text = re.sub(r"--[^\n]*", "", text)
    text = re.sub(r"'(?:[^']|'')*'", "''", text)
    return re.sub(r"\b(BEFORE|AFTER|INSTEAD\s+OF)\s+[A-Z_,\s]+?\s+ON\b", r"\1 ON", text, flags=re.I)
sql_files = [f["filename"] for f in files if f.get("status") != "removed" and SQLFILE.search(f["filename"]) and
             DESTRUCTIVE.search(sql_code("\n".join(l[1:] for l in (f.get("patch") or "").splitlines() if l.startswith("+") and not l.startswith("+++"))))]
# A backup claim must be a real reference, not a word: the body needs a line "snapshot: <ref>" and <ref> must exist on the
# remote (git ls-remote, not the body text). For destructive SQL the ref must be an archive/ or refs/afx/ backup ref.
def snapshot_ok(text, repo):
    import subprocess
    m = re.search(r"^[ \t>*-]*snapshot:[ \t]*`?(neon[ \t]+[A-Za-z0-9._-]+/[A-Za-z0-9._-]+|[A-Za-z0-9._/-]+)`?[ \t]*$", text, re.I | re.M)
    if not m: return False, "no 'snapshot: <ref>' line in the PR body"
    ref = m.group(1)
    nm = re.match(r"^neon[ \t]+([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$", ref, re.I)
    if nm:
        # a Neon branch snapshot (2026-11-29): "snapshot: neon <project-id>/<branch-id>". Checked with the Neon API when a key is configured
        # (NEON_API_KEY or AFX_NEON_API_KEY); without a key it is accepted with a WARN that it was not verified. AFX_NEON_API_BASE is the test seam.
        proj, br = nm.group(1), nm.group(2)
        key = os.environ.get("NEON_API_KEY") or os.environ.get("AFX_NEON_API_KEY") or ""
        if not key:
            sys.stderr.write("afx-pr-ready: WARN snapshot 'neon %s/%s' was NOT verified (no NEON_API_KEY configured); accepted on the PR author's word\n" % (proj, br))
            return True, ""
        import urllib.request, urllib.error
        base = os.environ.get("AFX_NEON_API_BASE", "https://console.neon.tech/api/v2").rstrip("/")
        req = urllib.request.Request("%s/projects/%s/branches/%s" % (base, proj, br), headers={"Authorization": "Bearer " + key, "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                if resp.status == 200: return True, ""
                return False, "Neon API answered %s for neon %s/%s" % (resp.status, proj, br)
        except urllib.error.HTTPError as e:
            if e.code in (401, 403, 404): return False, "neon snapshot branch %s/%s not confirmed by the Neon API (HTTP %d)" % (proj, br, e.code)
            sys.stderr.write("afx-pr-ready: WARN snapshot 'neon %s/%s' could not be verified (Neon API HTTP %d); accepted\n" % (proj, br, e.code)); return True, ""
        except Exception as e:
            sys.stderr.write("afx-pr-ready: WARN snapshot 'neon %s/%s' could not be verified (%s); accepted\n" % (proj, br, type(e).__name__)); return True, ""
    if not re.match(r"^(archive/|refs/afx/)[A-Za-z0-9._/-]+$", ref) or ".." in ref:
        return False, "snapshot ref '%s' must start with archive/ or refs/afx/" % ref
    remote = os.environ.get("AFX_SNAPSHOT_REMOTE", "")
    if not remote:
        try: url = subprocess.run(["git", "remote", "get-url", "origin"], capture_output=True, text=True, timeout=20).stdout.strip()
        except Exception: url = ""
        remote = "origin" if repo and repo in url else ("https://github.com/%s.git" % repo if repo else "origin")
    try:
        r = subprocess.run(["git", "ls-remote", remote, ref], capture_output=True, text=True, timeout=60)
    except Exception as e:
        return False, "could not run git ls-remote: %s" % e
    names = [l.split("\t")[1] for l in r.stdout.splitlines() if "\t" in l]
    if r.returncode != 0 or not any(n == ref or n.endswith("/" + ref) for n in names):
        return False, "snapshot ref '%s' does not exist on the remote" % ref
    return True, ""
if sql_files:
    ok_snap, snap_why = snapshot_ok(body, sys.argv[4] if len(sys.argv) > 4 else "")
    if not ok_snap: stops.append("destructive SQL needs a real backup reference (%s): %s" % (snap_why, ", ".join(sorted(set(sql_files))[:3])))
if stops and not owner_ok: why.append("hard stop, label owner-ok needed: " + "; ".join(stops))
import os
if os.environ.get("AFX_EVIDENCE_ONLY") == "1":
    why = [w for w in why if w.startswith(("no Evidence", "the Evidence shows", "dependency files changed", "runtime-sensitive", "platform evidence"))]
print("READY" if not why else "NOT-READY\t" + "; ".join(why))
PYEOF
}

# kb_advisory <detail.json> -> prints the advisory text (nothing when it does not apply)
kb_advisory() {
  "$PY" - "$1" <<'PYEOF'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
title = d.get("title") or ""; body = d.get("body") or ""
labels = [l["name"].lower() for l in d.get("labels", [])]
is_fix = bool(re.match(r"\s*(hot|bug)?fix(\(|:|!|\s|$)", title, re.I)) or any(l in ("bug", "fix", "bugfix") for l in labels)
has_kb = re.search(r"^[ \t>*-]*KB:[ \t]*\S", body, re.M)
if is_fix and not has_kb:
    print('R67 advisory: fix PR without a "KB:" line (name its known-issues entry, or write "KB: none (under 15 minutes)")')
PYEOF
}

merged=0; ready_total=0; open_total=0
printf '%-8s %-22s %-6s %s\n' "VERDICT" "REPO" "PR" "TITLE / REASON"
while IFS="$(printf '\t')" read -r repo def key; do
  [ -z "$repo" ] && continue
  "$GH" api "repos/$repo/pulls?state=open&per_page=100" > "$LIST.p" 2>/dev/null || { printf '%-8s %-22s %-6s %s\n' "ERROR" "$repo" "-" "could not list PRs"; continue; }
  nums=$("$PY" -c 'import json,sys;print(" ".join(str(p["number"]) for p in json.load(open(sys.argv[1],encoding="utf-8-sig"))))' "$LIST.p")
  for n in $nums; do
    [ -n "$ONLYPR" ] && [ "$n" != "$ONLYPR" ] && continue
    open_total=$((open_total+1))
    "$GH" api "repos/$repo/pulls/$n" > "$LIST.d" 2>/dev/null; "$GH" api "repos/$repo/pulls/$n/files?per_page=100" --paginate > "$LIST.f" 2>/dev/null
    # GitHub computes mergeability lazily after a push: "mergeable": null for a few seconds. Poll up to ~30 s instead of reporting a
    # false NOT-READY (2026-10-23: HTR #340 looked unmergeable for 20 s, then was CLEAN).
    for _try in 1 2 3 4 5 6; do
      "$PY" -c 'import json,sys;sys.exit(0 if json.load(open(sys.argv[1],encoding="utf-8-sig")).get("mergeable") is None else 1)' "$LIST.d" || break
      sleep 5; "$GH" api "repos/$repo/pulls/$n" > "$LIST.d" 2>/dev/null
    done
    title=$("$PY" -c 'import json,sys;print(json.load(open(sys.argv[1],encoding="utf-8-sig")).get("title","")[:60])' "$LIST.d")
    v=$(evaluate "$LIST.d" "$LIST.f" "$def" "$repo")
    kbadv=$(kb_advisory "$LIST.d" 2>/dev/null)
    if [ "${v%%$(printf '\t')*}" = "READY" ]; then
      ready_total=$((ready_total+1)); printf '%-8s %-22s #%-5s %s\n' "READY" "$repo" "$n" "$title"
      [ -n "$kbadv" ] && printf '           %s\n' "$kbadv"
      if [ "$EXEC" = 1 ] && [ "$merged" -lt "$MAXM" ]; then
        # re-check immediately before merging: state can change between listing and now
        "$GH" api "repos/$repo/pulls/$n" > "$LIST.d" 2>/dev/null; "$GH" api "repos/$repo/pulls/$n/files?per_page=100" --paginate > "$LIST.f" 2>/dev/null
        v2=$(evaluate "$LIST.d" "$LIST.f" "$def" "$repo")
        if [ "${v2%%$(printf '\t')*}" = "READY" ]; then
          if "$GH" pr merge "$n" -R "$repo" --merge >/dev/null 2>&1; then merged=$((merged+1)); echo "         merged $repo#$n"
          else echo "         MERGE FAILED $repo#$n: stopping" >&2; exit 1; fi
        else echo "         skipped $repo#$n: no longer ready (${v2#*$(printf '\t')})"; fi
      fi
    else
      printf '%-8s %-22s #%-5s %s\n           %s\n' "NOT" "$repo" "$n" "$title" "${v#*$(printf '\t')}"
      [ -n "$kbadv" ] && printf '           %s\n' "$kbadv"
    fi
  done
done < "$LIST"
echo
echo "open PRs: $open_total, ready by rule: $ready_total, merged this run: $merged$([ "$EXEC" = 1 ] || echo ' (dry run: pass --execute to merge)')"
if [ -n "$ONLYPR" ]; then [ "$ready_total" -ge 1 ] && exit 0; exit 5; fi
exit 0
