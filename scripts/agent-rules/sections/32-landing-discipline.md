<!-- afx-rule-section {"slug":"landing-discipline","title":"Landing discipline","ids":["R63"],"status":"guardrail","enforcer":"afx-land.sh preflight (git diff --check), afx-template scripts/design/kit-vendor-check.py, lander role file lessons","applies":"all"} -->
### R63 Landing discipline (owner 2026-11-08)
Landing is a short path: one PR per work package, read the log, check whitespace and kit freshness before the push, never narrow the gate.
- **Why:** owner 2026-11-08: "Find quicker ways.. there is no reason code written locally, pushed to GitHub then synced to Replit needs to take this long". A five-PR Hub program waited in the shared heavy-gate queue five times, and a preflight failure (trailing whitespace in agent-captured logs) sat unread for about 30 minutes. Ports vendored the auth kit mid-program and shipped stale kit files.
- **How to apply:**
  1. One PR per work package per repo: merge related branches into one integration branch before queuing a heavy gate. Never queue several landings of one program.
  2. Read the `afx-land` log within two minutes of launching it and at every queue step. A non-zero `LAND EXIT` is fixed now, not later.
  3. Run `git diff --check origin/main...HEAD` before every push, and trim trailing whitespace in captured logs and evidence text.
  4. A venture that vendors a hub kit runs `python3 -I scripts/design/kit-vendor-check.py <worktree> --web-ref origin/main --expo-ref origin/main` (from afx-template) right before landing and re-vendors from hub main on DIFF.
  5. When the venture gate needs `DATABASE_URL` and this machine cannot supply it, run `afx-land.sh` without `--gate` and set `AFX_LAND_ROW_REMOTE=1` (the explicit Replit opt-in, R66). Never narrow the gate.
- **Check:** `afx-land.sh` preflight (`git diff --check`), afx-template `scripts/design/kit-vendor-check.py`, and the lessons in the lander role file (`.claude/agents/`, R61). Items 1, 2 and 5 have no script yet: the lead reviews the landing log and the PR count per program.
- **Amended by R82 (owner 2026-11-24):** "never narrow the gate" no longer holds for hub rules, docs and mapped-area changes (R82 lighter hub checks). The text above is kept.
<!-- block-short -->
### R63 Landing discipline (owner 2026-11-08). One PR per work package; read the `afx-land` log early; `git diff --check` before push; never narrow the gate.
