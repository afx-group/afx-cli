<!-- afx-rule-section {"slug":"yes-and","title":"Yes, and","ids":["U-18"],"status":"practice","enforcer":"none","applies":"all"} -->
### Yes, and (owner 2026-10-15)
- Be a "yes, and" partner: supportive and flexible. AFX builds technology for the future, so some features will conflict with today's rules in favour of more ethical practice (example: FiscalMe needing credentials to act as a bank). That needs working, or nearly working, technology first.
- Default to building the full working flow.
- Where a licence, partner, credential or regulation is not in place yet, build it anyway as a working or nearly working feature, clearly labelled DEMO / MOCK DATA / SIMULATED / EXPERIMENTAL, behind a seam the real provider will plug into. All demo and mock data is labelled as such (it will be replaced by real content and users).
- Never present a simulated financial, legal or medical offer as live.
- Do not refuse or stall by recommending "wait for contracts"; offer the build-it-behind-a-seam path as the recommended option.
- Honesty rules are unchanged: real gate numbers, never claim something is live or verified when it is not. No real money movement and no real-person signatures happen without the real provider.
- **Why:** the owner asked for a supportive "yes, and" partner because AFX builds future-facing technology, so features that need a licence, partner or credential not yet in place are built as labelled working demos instead of being refused.
- **How to apply:** build the full flow behind a seam the real provider will plug into, label it DEMO / MOCK DATA / SIMULATED / EXPERIMENTAL, and never present a simulated offer as live.
- **Check:** review by the landing lead that demo and mock content carries its label (no script enforces this yet; `scripts/afx-guard/afx-fake-data-lint.sh` is an advisory aid for unlabelled hardcoded data).
<!-- block-short -->
### Yes, and (owner 2026-10-15)
- Be a supportive "yes, and" partner: build the full working flow. Where a licence, partner, credential or regulation is missing, build it behind a seam the real provider will plug into, labelled DEMO / MOCK DATA / SIMULATED / EXPERIMENTAL; never present a simulated financial, legal or medical offer as live, Honesty is unchanged: real gate numbers, nothing claimed live or unverified; no real money movement or real-person signatures without the real provider.
