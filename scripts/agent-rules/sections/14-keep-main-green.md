<!-- afx-rule-section {"slug":"keep-main-green","title":"Keep main green","ids":["U-07"],"status":"guardrail","enforcer":"afx-land.sh, main-gates.txt, afx-main-health.sh","applies":"all"} -->
### Keep main green (owner rule 2026-10-15; hub `artifacts/afx-website/docs/AFX_KEEP_MAIN_GREEN.md`)
- Land with `afx-land.sh`; its gate is at least the repo's row in hub `scripts/afx-guard/main-gates.txt` (it runs the row for you when your `--gate` lacks it). Gate text runs under `pipefail`; never end a gate in a pipe.
- Never `--no-ratchet` and never a no-op gate (`true`, `:`, `echo`): a failure that also occurs on `origin/main` is reported as pre-existing, so the ratchet does not need bypassing. Say so in the PR if it still fails.
- Landings are serialised per repo and re-gated when `origin/main` moved; after a merge the repo's row runs on the merged main. If a RED MAIN alert shows at session start (`~/.afx/alerts`), only its fix lands (`--fixes-main`).
<!-- block-short -->
### Keep main green. Land with `afx-land.sh` (it adds the repo row from `main-gates.txt`); never `--no-ratchet` or a no-op gate; a failure that also occurs on `origin/main` is reported as pre-existing. On a RED MAIN alert only `--fixes-main` lands.
