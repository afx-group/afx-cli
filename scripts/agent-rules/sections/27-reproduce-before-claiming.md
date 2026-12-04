<!-- afx-rule-section {"slug":"reproduce-before-claiming","title":"Reproduce before claiming","ids":["R51"],"status":"guardrail","enforcer":"afx-report-lint.sh, afx-gate-run.sh, afx-land.sh","applies":"all"} -->
### R51 Reproduce before claiming (owner 2026-11-06)
Re-run any agent's or peer's claimed result before you relay or rely on it; a result you did not reproduce is not a result.
- **Why:** subagent reports of "fixed" and "all green" were relayed unverified, and numbers differed when the lead re-ran them; pipes (`| tail`, `| grep`) hid failing exit codes (PR #73 merged red).
- **How to apply:** run the claimed command yourself against the same data state and quote the literal exit (`cmd > log 2>&1; echo "EXIT: $?"`). Never put a gate or test behind a pipe, `&& echo PASSED` or `|| true`. A claim you could not reproduce is reported as unreproduced, with the difference.
- **Check:** `scripts/afx-guard/afx-report-lint.sh` (bans `&& echo PASSED`, "should work", "looks good" without proof), `scripts/afx-guard/afx-gate-run.sh` (literal exit in the PR Evidence) and `scripts/afx-guard/afx-land.sh` (re-runs the gate before landing).
<!-- block-short -->
### R51 Reproduce before claiming (owner 2026-11-06). Re-run any agent's or peer's claimed result before relaying it; quote literal exits never swallowed by a pipe. Check: `afx-report-lint.sh`, `afx-gate-run.sh`, `afx-land.sh`.
