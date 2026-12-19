#!/bin/bash
# afx-vibecode-audit.sh: REPORT-ONLY static audit of a repo (at a git ref, no checkout) against the "30 signs your app was
# vibecoded" checklist (Threads, @skydrms_, 2026-10-30). Each sign has an id V01..V30; the table shows hits per sign.
#
#   afx-vibecode-audit.sh <repo-path> [--ref REF] [--summary] [--max N] [--strict] [--deps] [--json] [--ratchet FILE] [--key NAME]
#
# Heuristic grep leads, never verdicts; a clean row proves nothing about code the patterns do not spell the same way.
# Signs a static grep cannot judge print `manual` (V08 signup switch, V21 duplicate functions, V22 dead code, V30 can you explain it)
# with the tool that covers them. V06 rate limiting, V09 emails in responses, V10 headers are partly covered by afx-api-hygiene-lint.sh.
#   --summary  table only    --max N  hits listed per sign (default 6)    --strict  exit 1 when a critical sign has a hit
#   --json     print counts per sign id as one JSON object (no hit text), e.g. {"V14":3,"V15":0,...}
#   --ratchet FILE  compare V14 V15 V16 V17 V18 V19 V20 with FILE (JSON {"<repo basename>":{"V14":n,...}}): exit 1 if any count is
#                   higher than the baseline, prints "can be lowered" when any is lower; repo key = basename of <repo-path> (--key NAME overrides)
#   --deps     also look up every dependency name on the npm registry (V12, needs network, one HEAD per name)
# Critical signs (strict): V01 V03 V04 V05 V07 V11 V27 V29.  Exit 0 otherwise (advisory); 2 usage. bash 3.2 safe, reads git objects only.
set -u
export LC_ALL=C
REPO=""; REF="HEAD"; SUMMARY=0; MAX=6; STRICT=0; DEPS=0; JSON=0; RATCHET=""; KEY=""; RATCHET_SET=0
while [ $# -gt 0 ]; do case "$1" in
  --ref) shift; REF="${1:-HEAD}" ;; --summary) SUMMARY=1 ;; --max) shift; MAX="${1:-6}" ;; --strict) STRICT=1 ;; --deps) DEPS=1 ;; --json) JSON=1 ;; --ratchet) shift; RATCHET="${1:-}"; RATCHET_SET=1 ;; --key) shift; KEY="${1:-}" ;;
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
  -*) echo "afx-vibecode-audit: unknown option $1" >&2; exit 2 ;; *) REPO="$1" ;; esac; shift; done
[ -n "$REPO" ] || { echo "usage: afx-vibecode-audit.sh <repo-path> [--ref REF] [--summary] [--max N] [--strict] [--deps] [--json] [--ratchet FILE] [--key NAME]" >&2; exit 2; }
if [ "$RATCHET_SET" = 1 ]; then [ -f "$RATCHET" ] || { echo "afx-vibecode-audit: --ratchet needs a baseline file: $RATCHET" >&2; exit 2; }; fi
[ "$JSON" = 1 ] || [ "$RATCHET_SET" = 1 ] && SUMMARY=1
case "$MAX" in ''|*[!0-9]*) echo "afx-vibecode-audit: --max must be a number" >&2; exit 2 ;; esac
unset $(git rev-parse --local-env-vars 2>/dev/null) GIT_PREFIX 2>/dev/null || true
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || { echo "afx-vibecode-audit: not a git repo: $REPO" >&2; exit 2; }
git -C "$REPO" rev-parse --verify -q "$REF^{commit}" >/dev/null || { echo "afx-vibecode-audit: unknown ref $REF" >&2; exit 2; }
EX=( ':(exclude)**/node_modules/**' ':(exclude)node_modules' ':(exclude).claude' ':(exclude)**/.claude/**' ':(exclude)**/archive/**' ':(exclude)archive'
     ':(exclude)**/dist/**' ':(exclude)**/build/**' ':(exclude)**/.migration-backup/**' ':(exclude).migration-backup' ':(exclude)**/migration-backup/**'
     ':(exclude)**/triage/**' ':(exclude)triage' ':(exclude)docs' ':(exclude)**/docs/**' ':(exclude)**/*.md' ':(exclude)**/.local/**' ':(exclude)**/_lineage/**'
     ':(exclude).agents' ':(exclude)**/.agents/**' ':(exclude).github/skills' ':(exclude)**/*-MergeMe_*/**' ':(exclude)**/*-Main_20*/**' ':(exclude)**/unique-to-local/**' ':(exclude)**/scripts/**' )
TESTX=( ':(exclude)**/*.test.*' ':(exclude)**/*.spec.*' ':(exclude)**/__tests__/**' ':(exclude)**/e2e/**' ':(exclude)**/test/**' ':(exclude)**/tests/**' ':(exclude)**/fixtures/**' )
CODE=( '*.ts' '*.tsx' '*.js' '*.jsx' '*.mjs' '*.cjs' )
G() { git -C "$REPO" grep -I -n -E -e "$1" "$REF" -- "${CODE[@]}" "${EX[@]}" "${TESTX[@]}" 2>/dev/null | sed "s#^$REF:##" | grep -v -E '^[^:]+:[0-9]+:[[:space:]]*(//|\*|/\*)'; }
GC() { git -C "$REPO" grep -I -n -E -e "$1" "$REF" -- "$2" "${EX[@]}" "${TESTX[@]}" 2>/dev/null | sed "s#^$REF:##"; }  # GC <re> <pathspec>
TMP="$(mktemp "${TMPDIR:-/tmp}/afx-vc.XXXXXX")"; trap 'rm -f "$TMP" "$TMP".*' EXIT
: > "$TMP"; CRIT=0
emit() { # emit <id> <crit|-> <label> <hits-file>
  local n; n="$(wc -l < "$4" | tr -d ' ')"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$n" "$3" >> "$TMP"
  [ "$2" = crit ] && [ "$n" -gt 0 ] && CRIT=$((CRIT+n))
  if [ "$SUMMARY" = 0 ] && [ "$n" -gt 0 ]; then head -n "$MAX" "$4" | cut -c1-170 | sed "s#^#$1 #"; [ "$n" -gt "$MAX" ] && echo "$1 ... $((n-MAX)) more"; fi
}
manual() { printf '%s\t-\tmanual\t%s\n' "$1" "$2" >> "$TMP"; }
F="$TMP.h"
# V01 API keys in the frontend: public-prefixed env var that names a secret, or a vendor secret format in a client path
G '(VITE|NEXT_PUBLIC|EXPO_PUBLIC|REACT_APP)_[A-Z0-9_]*(SECRET|PRIVATE|SERVICE_ROLE|ADMIN_KEY|API_KEY|TOKEN|PASSWORD)' | grep -v -i -E 'PUBLISHABLE|ANON|PUBLIC_KEY|_URL|CLIENT_ID|MAPBOX|SENTRY|POSTHOG|VAPID|TURNSTILE|RECAPTCHA|SITE_KEY' > "$F"
G "(sk_(live|test)_[A-Za-z0-9]{10}|rk_live_[A-Za-z0-9]{10}|AKIA[0-9A-Z]{16}|sk-ant-|ghp_[A-Za-z0-9]{20}|-----BEGIN [A-Z ]*PRIVATE KEY)" >> "$F"
emit V01 crit "secret in frontend/client code" "$F"
# V02 no row-level security: SQL tables in supabase-style schemas with no RLS statement anywhere in the repo
: > "$F"
if [ -n "$(git -C "$REPO" grep -I -l -i -E 'supabase|create policy' "$REF" -- '*.sql' 'package.json' '**/package.json' "${EX[@]}" 2>/dev/null | head -1)" ]; then
  [ -n "$(git -C "$REPO" grep -I -l -i 'enable row level security' "$REF" -- '*.sql' 2>/dev/null | head -1)" ] || echo "(repo) supabase in use, no ENABLE ROW LEVEL SECURITY in any .sql" > "$F"
fi
emit V02 - "RLS missing where a BaaS is used (n/a for server-side Drizzle/Neon)" "$F"
# V03 paywall hidden with CSS
G "(paywall|premium|subscriber|locked|upgrade|pro-only)[A-Za-z_-]{0,30}[^;]{0,80}(display:[[:space:]]*none|className=[\"'][^\"']*\\bhidden\\b|visibility:[[:space:]]*hidden)|(display:[[:space:]]*none|\\bhidden\\b)[^;]{0,60}(paywall|isPremium|isPro\\b|hasSubscription)" > "$F"
emit V03 crit "paywall/premium hidden by CSS only" "$F"
# V04 login/role checked in the browser: auth state read from localStorage/cookie and used as the gate
G "localStorage\.getItem\([\"'](is_?[Ll]ogged_?[Ii]n|logged_?in|is_?[Aa]dmin|role|user_?role|isPremium|authenticated|admin)[\"']\)|document\.cookie[^;]{0,40}(isAdmin|role=admin|loggedIn)" > "$F"
emit V04 crit "login/role decided from browser storage" "$F"
# V05 admin routes with no auth on the registration line
G "(app|router|r)\.(get|post|put|patch|delete|all|use)\([[:space:]]*[\"'\`]/(api/)?(v[0-9]+/)?admin" | grep -v -i -E 'requireAdmin|isAdmin|adminOnly|requireAuth|authenticate|authorize|verify|guard|gate|protect|requireRole|requireSuper|auth|Router[,)]|Routes[,)]|[A-Za-z]+Router\)' > "$F"
emit V05 crit "/admin route registered with no auth middleware on the line" "$F"
# V06 rate limiting: delegated count of auth endpoints without any limiter in the same file
: > "$F"
for f in $(git -C "$REPO" grep -I -l -E "\.(post)\([\"'\`]/(api/)?(auth/)?(login|signin|sign-in|register|signup|sign-up|forgot|reset|password|otp|verify)" "$REF" -- "${CODE[@]}" "${EX[@]}" "${TESTX[@]}" 2>/dev/null | sed "s#^$REF:##"); do
  git -C "$REPO" show "$REF:$f" 2>/dev/null | grep -q -i -E 'rate.?limit|limiter|throttle' || echo "$f: auth endpoint(s) with no limiter in the file (check app-level middleware)" >> "$F"
done
emit V06 - "auth endpoints without a limiter in the file" "$F"
# V07 anyone can delete data: delete routes with no auth word on the line (and no router-level auth, which is why this is a lead)
G "(app|router|r)\.delete\([[:space:]]*[\"'\`]/" | grep -v -i -E 'auth|require|guard|gate|protect|verify|owner|admin|session|middleware|\bmw\b|can[A-Z(]|wrap\(' > "$F"
emit V07 crit "DELETE route with no auth/owner check on the line" "$F"
# V08 signup you forgot to turn off: manual (config)
manual V08 "owner-only: confirm open signup is intended per app; grep ALLOW_SIGNUP/REGISTRATION_OPEN in settings"
# V09 emails in every API response
G "res\.(json|send)\((await[[:space:]]+)?(all)?[uU]sers?\)|res\.(json|send)\(\{[^}]{0,40}(users|members|attendees)[^}]{0,20}\}\)|\.select\(\)\.from\((schema\.)?users\)" > "$F"
emit V09 - "whole user rows returned (emails, hashes) instead of a safe projection" "$F"
# V10 security headers (see afx-api-hygiene-lint NO-SEC-HEADERS)
: > "$F"
if [ -n "$(git -C "$REPO" grep -I -l -E '"express"[[:space:]]*:' "$REF" -- package.json '**/package.json' "${EX[@]}" 2>/dev/null | head -1)" ]; then
  [ -n "$(G "helmet|setHeader\([\"'](X-Content-Type-Options|Content-Security-Policy|Strict-Transport-Security)|[\"'](X-Content-Type-Options|Content-Security-Policy|Strict-Transport-Security)[\"'][[:space:]]*:" | head -1)" ] || echo "(repo) express server with no helmet or security-header setHeader" > "$F"
fi
emit V10 - "no security headers on an express server" "$F"
# V11 email confirmation off
G "(email_?[Vv]erified|emailConfirmed|email_confirm|confirmed_at)[\"']?[[:space:]]*[:=][[:space:]]*(true|new Date|now\(\))[,;]?[[:space:]]*(//.*)?$|autoConfirm|enable_confirmations[[:space:]]*=[[:space:]]*false|skipEmailVerification|requireEmailVerification:[[:space:]]*false" > "$F"
emit V11 crit "email confirmation bypassed or disabled" "$F"
# V12 packages that do not exist (needs --deps) plus look-alike scan is not attempted
: > "$F"
if [ "$DEPS" = 1 ]; then
  git -C "$REPO" ls-tree -r --name-only "$REF" 2>/dev/null | grep -E '(^|/)package\.json$' | grep -v -E 'node_modules|\.claude|archive|triage' | while IFS= read -r pj; do
    git -C "$REPO" show "$REF:$pj" 2>/dev/null | python3 -c 'import sys,json
try: d=json.load(sys.stdin)
except Exception: sys.exit()
for k in ("dependencies","devDependencies","optionalDependencies"):
  for n,v in (d.get(k) or {}).items():
    if not str(v).startswith(("workspace:","file:","link:","npm:","git","http","catalog:")): print(n)'
  done | sort -u | while IFS= read -r n; do
    code="$(curl -s -o /dev/null -m 8 -w '%{http_code}' -I "https://registry.npmjs.org/$(printf '%s' "$n" | sed 's#/#%2F#')")"
    [ "$code" = 404 ] && echo "dependency '$n' is not on the npm registry (404): hallucinated or private?" >> "$F"
  done
  emit V12 - "dependencies missing from the npm registry" "$F"
else manual V12 "run with --deps (network): every dependency name looked up on npm"; fi
# V13 outdated frameworks: next < 15.2.3 (middleware auth bypass, CVE-2025-29927), express 4 reported separately by hygiene lint
: > "$F"
git -C "$REPO" grep -I -h -n -E '"next"[[:space:]]*:[[:space:]]*"[^"]+"' "$REF" -- package.json '**/package.json' "${EX[@]}" 2>/dev/null | sed "s#^$REF:##" | while IFS= read -r l; do
  v="$(printf '%s' "$l" | sed -E 's/.*"next"[^"]*"[~^>=< ]*([0-9]+)\.?([0-9]*)\.?([0-9]*).*/\1 \2 \3/')"; set -- $v
  [ "${1:-99}" -lt 15 ] 2>/dev/null && echo "next $1.${2:-0}.${3:-0} (major < 15): $l" >> "$F"
  [ "${1:-0}" = 15 ] && [ "${2:-0}" -lt 2 ] 2>/dev/null && echo "next 15.${2:-0} (< 15.2.3 middleware bypass CVE-2025-29927): $l" >> "$F"
done
emit V13 - "outdated Next.js" "$F"
# V14 empty catch blocks
G "catch[[:space:]]*(\([^)]*\))?[[:space:]]*\{[[:space:]]*(//[^}]*)?\}|\.catch\([[:space:]]*(\([^)]*\)|[A-Za-z_]+)?[[:space:]]*=>[[:space:]]*(\{[[:space:]]*\}|undefined|null|void 0)[[:space:]]*\)" > "$F"
emit V14 - "empty catch block / swallowed promise rejection" "$F"
# V15 "Something went wrong" generic errors
G "[\"'\`]Something went wrong|[\"'\`]An error occurred[\"'\`.]|[\"'\`]Failed to (load|fetch|save)[\"'\`.]|[\"'\`]Internal [Ss]erver [Ee]rror[\"'\`]" > "$F"
emit V15 - "generic error text with no cause or next step" "$F"
# V16 rocket/emoji in console.log
G "console\.(log|info|error|warn)\([^)]*(🚀|✅|❌|🎉|🔥|✨|⚡|🔍|📦|💥|🛠)" > "$F"
emit V16 - "emoji in console output" "$F"
# V17 comment on every line: files with >=40 lines and >40% comment lines
: > "$F"
git -C "$REPO" ls-tree -r --name-only "$REF" 2>/dev/null | grep -E '\.(ts|tsx|js|jsx|mjs)$' | grep -v -E 'node_modules|\.claude|archive|triage|dist/|docs/|\.test\.|\.spec\.|\.d\.ts|migration|\.local/|_lineage' | while IFS= read -r f; do
  git -C "$REPO" show "$REF:$f" 2>/dev/null | awk -v f="$f" 'NF{n++} /^[[:space:]]*(\/\/|\/\*|\*)/{c++} END{if(n>=40 && c/n>0.4) printf "%s: %d%% comment lines (%d of %d)\n", f, 100*c/n, c, n}'
done > "$F"
emit V17 - "files where over 40% of lines are comments" "$F"
# V18 giant components/files (>= 2000 lines)
: > "$F"
git -C "$REPO" grep -I -c '' "$REF" -- '*.tsx' '*.jsx' '*.ts' '*.js' "${EX[@]}" ':(exclude)**/*.d.ts' ':(exclude)**/generated/**' ':(exclude)**/*.generated.*' ':(exclude)**/*-lock.*' ':(exclude)**/data/**' ':(exclude)**/seed*' ':(exclude)**/locales/**' ':(exclude)**/i18n/**' 2>/dev/null | sed "s#^$REF:##" | awk -F: '$NF>=2000{print $1": "$NF" lines"}' | sort -t: -k2 -nr > "$F"
emit V18 - "source files of 2000+ lines" "$F"
# V19 useEffect for everything: files with 10+ useEffect calls
: > "$F"
git -C "$REPO" grep -I -c 'useEffect(' "$REF" -- '*.tsx' '*.jsx' "${EX[@]}" 2>/dev/null | sed "s#^$REF:##" | awk -F: '$NF>=10{print $1": "$NF" useEffect calls"}' > "$F"
emit V19 - "files with 10+ useEffect calls" "$F"
# V20 key = index
G "key=\{(i|idx|index|ind|n)\}|key=\{\`[^\`]*\\\$\{(i|idx|index)\}" > "$F"
emit V20 - "React key = array index" "$F"
manual V21 "duplicate functions: run jscpd/pnpm dlx jscpd --min-lines 15 in the repo"
manual V22 "dead code: run pnpm dlx knip in the repo (unused files, exports, deps)"
# V23 zero tests: test-file ratio
: > "$F"
nt="$(git -C "$REPO" ls-tree -r --name-only "$REF" 2>/dev/null | grep -E '\.(test|spec)\.(ts|tsx|js|jsx|mjs)$|(^|/)(tests?|__tests__|e2e)/' | grep -v -E 'node_modules|\.claude|archive|triage' | wc -l | tr -d ' ')"
ns="$(git -C "$REPO" ls-tree -r --name-only "$REF" 2>/dev/null | grep -E '\.(ts|tsx|js|jsx)$' | grep -v -E 'node_modules|\.claude|archive|triage|\.d\.ts|dist/|\.test\.|\.spec\.|/tests?/|__tests__|e2e/|\.local/' | wc -l | tr -d ' ')"
[ "$nt" -eq 0 ] && echo "(repo) no test files for $ns source files" > "$F"
[ "$nt" -gt 0 ] && [ "$ns" -gt 0 ] && [ $((nt*100/ns)) -lt 5 ] && echo "(repo) $nt test files for $ns source files (under 5%)" > "$F"
emit V23 - "few or no tests" "$F"
# V24 commit messages that say nothing (last 400 on the ref)
: > "$F"
tot="$(git -C "$REPO" log -n 400 --format=%s "$REF" 2>/dev/null | wc -l | tr -d ' ')"
bad="$(git -C "$REPO" log -n 400 --format=%s "$REF" 2>/dev/null | grep -c -i -E '^(fix|fixes|fixed|update|updates|wip|changes?|stuff|test|\.|asdf|misc|commit|save|checkpoint|saved progress|transitioned from plan to build mode)\.?$|^(Published your App|Saved progress at the end of the loop)')"
[ "$bad" -gt 0 ] && echo "(repo) $bad of the last $tot commit subjects are one-word or auto-checkpoint messages" > "$F"
emit V24 - "commit subject says nothing" "$F"
# V25 README full of emojis (>= 15) / V26 folder tree in README
: > "$F"; : > "$F.b"
for rd in README.md readme.md; do
  txt="$(git -C "$REPO" show "$REF:$rd" 2>/dev/null)" || continue
  ne="$(printf '%s' "$txt" | python3 -c 'import sys,re;t=sys.stdin.read();print(len(re.findall("[\U0001F300-\U0001FAFF☀-➿]",t)))' 2>/dev/null)"
  [ "${ne:-0}" -ge 15 ] && echo "$rd: $ne emoji" >> "$F"
  nt2="$(printf '%s' "$txt" | grep -c -E '├──|└──|│   ')"; [ "$nt2" -ge 5 ] && echo "$rd: folder tree ($nt2 tree lines), goes stale" >> "$F.b"
done
emit V25 - "README emoji spam" "$F"; emit V26 - "folder tree in README" "$F.b"
# V27 .env committed (now or anywhere in history)
: > "$F"
git -C "$REPO" ls-tree -r --name-only "$REF" 2>/dev/null | grep -E '(^|/)\.env($|\.[A-Za-z]+$)|(^|/)(secrets?|credentials?)\.(json|ya?ml)$|\.pem$|\.p12$|id_rsa$' | grep -v -E '\.example$|\.sample$|\.template$|\.md$|node_modules|\.claude|archive|triage|public-key|jwks|\.pub\.pem$|\.pem\.example' | sed 's#$# (tracked at ref)#' > "$F"
git -C "$REPO" log --format= --name-only --diff-filter=A "$REF" -- '.env' '**/.env' '.env.production' '**/.env.production' '*.pem' 2>/dev/null | sort -u | grep -v -E '\.example$|\.sample$|node_modules|public|jwks' | sed 's#$# (added in history)#' >> "$F"
emit V27 crit ".env / key file committed" "$F"
manual V28 "fix one bug, break three: covered by gates (afx-land) and the ratchet; revert rate below"
# V28 proxy: revert commits in last 400
: > "$F"; rv="$(git -C "$REPO" log -n 400 --format=%s "$REF" 2>/dev/null | grep -c -i -E '^revert')"; [ "$rv" -ge 8 ] && echo "(repo) $rv reverts in the last 400 commits" > "$F"
emit V28b - "frequent reverts (regression proxy)" "$F"
# V29 AI agent with production database access: connection strings or prod verbs in agent/MCP config
: > "$F"
for p in .mcp.json .cursor/mcp.json .vscode/mcp.json .claude/settings.json .claude/settings.local.json .replit .codex/config.toml; do
  git -C "$REPO" show "$REF:$p" 2>/dev/null | grep -n -i -E 'postgres(ql)?://[^ "]*@|mysql://[^ "]*@|mongodb(\+srv)?://[^ "]*@|DATABASE_URL[^$]*=[^$ ]*://' | sed "s#^#$p:#" | sed -E 's#(://)[^" ,]*#\1<redacted>#g' >> "$F"
done
emit V29 crit "agent/MCP config holds a database connection string" "$F"
manual V30 "can you explain it: owner-only; the AFX doc rule (every PR has Evidence) is the control"
# V31 (added after the 2026-10-31 sweep): Math.random on a line that names a secret-like value (nonce, token, invite code, password, salt, otp)
G "Math\\.random\\(.*([Nn]once|[Tt]oken|[Ss]ecret|[Pp]assword|[Ii]nvite|[Ss]alt|[Oo]tp|[Ss]ession|[Aa]pi_?[Kk]ey)|([Nn]once|[Tt]oken|[Ss]ecret|[Pp]assword|[Ii]nvite|[Ss]alt|[Oo]tp|[Ss]ession|[Aa]pi_?[Kk]ey).*Math\\.random\\(" > "$F"
emit V31 - "Math.random used for a security value (use crypto.randomBytes / randomInt)" "$F"
# extra: CORS wide open with credentials, eval, dangerouslySetInnerHTML with a variable, SQL by string concat
G "origin:[[:space:]]*(true|[\"']\*[\"'])[^}]{0,80}credentials:[[:space:]]*true|credentials:[[:space:]]*true[^}]{0,80}origin:[[:space:]]*(true|[\"']\*[\"'])|\beval\(|new Function\(" > "$F"
emit X01 - "wide-open CORS with credentials / eval" "$F"
G "(query|execute|raw)\([[:space:]]*\`[^\`]*\\\$\{[^}]*(req\.|params|body|input|query)" > "$F"
emit X02 - "SQL built from request values by interpolation" "$F"
G "replayIntegration|replaysSessionSampleRate|replaysOnErrorSampleRate|mobileReplayIntegration" > "$F"
emit X03 - "Sentry session replay enabled (quota and privacy: replayIntegration / replaysSessionSampleRate / replaysOnErrorSampleRate / mobileReplayIntegration in non-test source)" "$F"

RS="V14 V15 V16 V17 V18 V19 V20 X03"
if [ "$JSON" = 1 ] || [ "$RATCHET_SET" = 1 ]; then
  CJ="$(awk -F'\t' '$3 ~ /^[0-9]+$/{printf "%s%s=%s",(n++?",":""),$1,$3}' "$TMP")"
fi
if [ "$JSON" = 1 ]; then printf '%s\n' "$CJ" | python3 -c 'import sys,json;print(json.dumps({k:int(v) for k,v in (x.split("=") for x in sys.stdin.read().strip().split(",") if x)},separators=(",",":")))'; fi
if [ "$RATCHET_SET" = 1 ]; then
  [ -n "$KEY" ] || KEY="$(basename "$(cd "$REPO" && pwd)")"
  python3 -I - "$RATCHET" "$KEY" "$CJ" "$RS" <<'PY'
import sys,json
f,key,cur,signs=sys.argv[1:5]
try: base=json.load(open(f)).get(key)
except Exception as e: print("ratchet: cannot read baseline: %s"%e,file=sys.stderr); sys.exit(2)
c={k:int(v) for k,v in (x.split("=") for x in cur.split(",") if x)}
if base is None: print("ratchet: no baseline for %s (not enforced)"%key); sys.exit(0)
grow=[];low=[]
for s in signs.split():
    a,b=c.get(s,0),int(base.get(s,0))
    if a>b: grow.append("%s %d>%d"%(s,a,b))
    elif a<b: low.append("%s %d<%d"%(s,a,b))
if low: print("ratchet: %s can be lowered (%s)"%(key,", ".join(low)))
if grow: print("ratchet: %s GREW (%s)"%(key,", ".join(grow))); sys.exit(1)
print("ratchet: %s ok"%key)
PY
  exit $?
fi
[ "$JSON" = 1 ] && exit 0
echo "== vibecode-audit $(basename "$(cd "$REPO" && pwd)") @ $(git -C "$REPO" rev-parse --short "$REF")  (heuristic leads, not verdicts)"
awk -F'\t' '{printf "  %-5s %-5s %-7s %s\n",$1,($2=="crit"?"CRIT":"-"),$3,$4}' "$TMP"
[ "$STRICT" = 1 ] && [ "$CRIT" -gt 0 ] && exit 1
exit 0
