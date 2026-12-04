<!-- afx-rule-section {"slug":"cost-posture","title":"Cost posture","ids":["U-17"],"status":"practice","enforcer":"afx-posture.sh (read-only)","applies":"all"} -->
### Cost posture (owner directive 2026-10-21; hub `ops/COST_WAKE_REGISTER_2026-10-21.md`, `artifacts/afx-website/docs/platform/AFX_POSTURE.md`)
Replit bills each production database per hour awake (about $290 a month, zero users): anything that costs money between projects is reduced or off; manual one-offs are fine.
- No default-on timers, pollers, boot syncs or cross-project calls: gate with the hub `posture.ts` (copy byte-for-byte; `AFX_POSTURE` unset = parked = off; `AFX_JOB_<NAME>=on|off|<ms>`). Legal commitments (purges, retention) stay on, daily.
- No monitors or probes aimed at production URLs (each wakes a paid app and often its DB). Core projects stay published (parked = quiet code). No client polling under 5 minutes. Replit's free-tier agent chat is fine for basic work; avoid paid Replit usage (long billed agent runs, "Fix with Agent" loops, paid checkpoints).
- `afx-posture.sh installed` lists a machine's AFX jobs (read-only); fleet scripts take `--force` for a one-off.
<!-- block-short -->
### Cost posture. No default-on timers, pollers or probes aimed at production (gate with `posture.ts`; unset = off); no client polling under 5 minutes; avoid paid Replit agent loops.
