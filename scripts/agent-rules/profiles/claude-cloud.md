<!-- afx-rule-profile {"name":"claude-cloud","kind":"tool","registryKey":null,"summary":"Claude cloud and Remote Control sessions: no local clone, shorter lived, same rules"} -->
- A cloud session starts in a fresh checkout of the repo: `git fetch origin && git status` first, branch from `origin/main`, push before the session ends (nothing local survives it).
- No machine registry here: `afx brief` may be unavailable; read `AGENTS.md` and the hub's `artifacts/afx-website/docs/rules/CORE.md`. Secrets are not present; never ask for them to be pasted.
- Heavy gates go to Replit through the owner's machines; say so in the PR instead of skipping a gate.
