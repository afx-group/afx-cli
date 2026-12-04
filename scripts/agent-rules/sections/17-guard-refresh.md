<!-- afx-rule-section {"slug":"guard-refresh","title":"Guard refresh","ids":["U-21"],"status":"guardrail","enforcer":"afx-guard-autorefresh.sh, afx-guard-refresh.sh","applies":"Claude Code"} -->
### Guard refresh (owner decision 2026-10-23)
- The AFX guard keeps itself current on each machine from merged hub pull requests: `scripts/afx-guard/afx-guard-autorefresh.sh`, run hourly by a launch agent. It refreshes only when every commit that landed on `origin/main` came through a merged pull request, the change touches `scripts/afx-guard/`, and the hub checkout is clean. Anything else is logged and skipped.
- Nobody installs hooks by hand. If a guard change must take effect now, run `afx-guard-autorefresh.sh`; do not copy guard files around the guard.
<!-- block-short -->
### Guard refresh. The guard refreshes itself hourly from merged hub PRs (`afx-guard-autorefresh.sh`). Nobody installs or copies hooks by hand.
