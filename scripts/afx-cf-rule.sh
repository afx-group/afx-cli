#!/bin/bash
# afx-cf-rule.sh: print the Cloudflare WAF bot-rule from the data file, so the dashboard step is copy/paste and the rule is reviewable.
#
#   afx-cf-rule.sh expression     the Cloudflare rule expression (paste into "Edit expression")
#   afx-cf-rule.sh name           the rule name (type it in the UI; setting it with JS does not register)
#   afx-cf-rule.sh ua             one blocked user-agent substring per line (the canary uses the first)
#   afx-cf-rule.sh exempt-path    a path that the rule exempts (the canary checks it is NOT blocked)
# Data: registry/cf-waf-bot-rule.json (AFX_CF_RULE_FILE overrides). Needs python3 or node.
set -u
_D="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
F="${AFX_CF_RULE_FILE:-$_D/registry/cf-waf-bot-rule.json}"; [ -f "$F" ] || F="$_D/cf-waf-bot-rule.json"   # installed copy is flat
[ -f "$F" ] || { echo "afx-cf-rule: $F missing" >&2; exit 2; }
PY=""; for c in python3 python; do command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1 && { PY="$c"; break; }; done
[ -n "$PY" ] || { echo "afx-cf-rule: python3 not found" >&2; exit 2; }
"$PY" - "$F" "${1:-expression}" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8")); what = sys.argv[2]
if what == "name": print(d["name"])
elif what == "ua": print("\n".join(d["userAgentContains"]))
elif what == "exempt-path": print((d["exempt"].get("pathStartsWith") or ["/robots.txt"])[0] + "x")
elif what == "expression":
    ua = " or ".join('lower(http.user_agent) contains "%s"' % u for u in d["userAgentContains"])
    e = d["exempt"]; ex = []
    ex += ['http.request.uri.path contains "%s"' % p for p in e.get("pathContains", [])]
    ex += ['starts_with(http.request.uri.path, "%s")' % p for p in e.get("pathStartsWith", [])]
    ex += ['any(http.request.headers.names[*] eq "%s")' % h for h in e.get("requestHeaderPresent", [])]
    eq = " and ".join('http.request.uri.path ne "%s"' % p for p in e.get("pathEquals", []))
    print("(%s)%s and not (%s)" % (ua, (" and " + eq) if eq else "", " or ".join(ex)))
else:
    sys.stderr.write("usage: afx-cf-rule.sh expression|name|ua|exempt-path\n"); sys.exit(2)
PYEOF
