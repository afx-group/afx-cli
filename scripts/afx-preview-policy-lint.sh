#!/bin/bash
# afx-preview-policy-lint.sh [REPO_DIR]: read-only. Lists artifacts whose kind is NOT web/api (slides, mobile, design, design-system,
# unknown) but that declare a [services.development] run command, i.e. that Replit CAN start as a preview/dev workflow, plus .replit
# workflows that name such an artifact. Policy: Replit previews = the React PWA / vanilla-JS web app (kind web) and the api server (kind api).
# Doc: docs/REPLIT_PREVIEWS_POLICY.md. Whether Replit really autostarts them is UNVERIFIED there; this lint reports the capability.
#   AFX_PREVIEW_POLICY=report (default, exit 0) | enforce (exit 1 when any offender is listed)
#   AFX_PREVIEW_ALLOW=dir1,dir2   artifact folder names exempt from the lint (an explicit, reviewed exception)
# Output: PREVIEW_OFFENDER <artifact> kind=<k> dev_run=yes|no workflow=yes|no ; PREVIEW_POLICY_VERDICT OK|REPORT|FAIL offenders=<n> mode=<m>
set -u
REPO="${1:-.}"; MODE="${AFX_PREVIEW_POLICY:-report}"
case "$MODE" in report|enforce) ;; *) echo "afx-preview-policy-lint: AFX_PREVIEW_POLICY must be report|enforce" >&2; exit 2;; esac
[ -d "$REPO" ] || { echo "afx-preview-policy-lint: no such dir $REPO" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "afx-preview-policy-lint: python3 missing" >&2; exit 2; }
OUT="$(python3 -I - "$REPO" "${AFX_PREVIEW_ALLOW:-}" <<'PY'
import sys, os, glob
try:
    import tomllib
except ImportError:
    print("NOTOML"); sys.exit(0)
repo, allow = sys.argv[1], {a for a in sys.argv[2].split(",") if a}
ok_kinds = {"web", "api"}
wf_ids = set()
rp = os.path.join(repo, ".replit")
if os.path.exists(rp):
    try:
        r = tomllib.load(open(rp, "rb"))
        for w in r.get("workflows", {}).get("workflow", []):
            aid = w.get("metadata", {}).get("artifactId")
            if aid: wf_ids.add(aid)
    except Exception:
        pass
n = 0
for f in sorted(glob.glob(os.path.join(repo, "*", "*", ".replit-artifact", "artifact.toml")) + glob.glob(os.path.join(repo, "*", ".replit-artifact", "artifact.toml"))):
    d = os.path.basename(os.path.dirname(os.path.dirname(f)))
    if d in allow: continue
    try:
        t = tomllib.load(open(f, "rb"))
    except Exception:
        print(f"PREVIEW_OFFENDER {d} kind=UNPARSEABLE dev_run=unknown workflow=unknown"); n += 1; continue
    kind = t.get("kind", "unknown")
    if kind in ok_kinds: continue
    svc = t.get("services", [])
    svcs = svc if isinstance(svc, list) else [svc]
    dev = any(isinstance(s, dict) and s.get("development", {}).get("run") for s in svcs) or bool(svc.get("development", {}).get("run") if isinstance(svc, dict) else False)
    wf = t.get("id") in wf_ids
    if dev or wf:
        print(f"PREVIEW_OFFENDER {d} kind={kind} dev_run={'yes' if dev else 'no'} workflow={'yes' if wf else 'no'}"); n += 1
print(f"COUNT {n}")
PY
)"
if [ "$OUT" = "NOTOML" ]; then echo "PREVIEW_POLICY_VERDICT SKIP (python tomllib needs 3.11+)"; exit 0; fi
printf '%s\n' "$OUT" | grep -v '^COUNT '
N="$(printf '%s\n' "$OUT" | sed -n 's/^COUNT //p')"; N="${N:-0}"
if [ "$N" = 0 ]; then echo "PREVIEW_POLICY_VERDICT OK offenders=0 mode=$MODE"; exit 0; fi
if [ "$MODE" = enforce ]; then echo "PREVIEW_POLICY_VERDICT FAIL offenders=$N mode=enforce"; exit 1; fi
echo "PREVIEW_POLICY_VERDICT REPORT offenders=$N mode=report"; exit 0
