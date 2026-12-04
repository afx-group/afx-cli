<!-- afx-rule-section {"slug":"known-issues-kb","title":"Known-issues knowledge base","ids":["R67"],"status":"practice","enforcer":"afx-kb.sh (lookup, hint, sync --check), afx-standards docs/process/kb/kb.mjs (lookup, render, check, add), afx-pr-ready.sh (advisory: a fix PR body without a KB: line)","applies":"all"} -->
### R67 Known-issues knowledge base: look up before debugging, a long fix ships its entry (owner approved 2026-11-08)
Paste the error into the knowledge base before you debug it. A fix that took you over 15 minutes ships its entry in the same PR, so the next agent loses no time on it.
- **Why:** the same traps cost every session hours: tests that pass on the Mac and fail on Replit because `CLAUDE_CODE_SESSION_ID` is set, a landing that waits on a GitHub gate it never relaunches, a lockfile that churns, zsh word-splitting in a script. Each had been solved once and was not written down where the next agent would find it.
- **How to apply:**
  1. Before debugging an error, run `afx-kb.sh lookup "<the error text>"` (offline, from the hub mirror in `kb/`). It prints the cause, the fix and the check. `afx-kb.sh hint <logfile>` does the same for a failed log; it is advisory and fails open, so a missing KB never blocks work.
  2. If a fix took over 15 minutes, add the entry in the same PR: `node docs/process/kb/kb.mjs add` in afx-standards (the source of truth, `docs/process/kb/`), then `kb.mjs render` and the hub mirror (`afx-kb.sh sync`). One entry per cause: the symptom text as pasted, the cause, the fix, and the check that proves it.
  3. Put a `KB:` line in the PR body of a fix: the entry id, or `KB: none (under 15 minutes)`. `afx-pr-ready.sh` warns when a fix PR body has no `KB:` line; it never blocks.
  4. A mirror that is out of date is a defect: `afx-kb.sh sync --check` reports it, and the entry in afx-standards wins.
- **Check:** `afx-kb.test.sh` (lookup, hint, fail-open, mirror check), `afx-standards:docs/process/kb/kb.mjs` (`check`: entry format, unique ids), `afx-pr-ready.test.sh` (the `KB:` advisory).
<!-- block-short -->
### R67 Known-issues KB `afx-kb.sh lookup "<error>"` first; a fix over 15 min ships its entry.
