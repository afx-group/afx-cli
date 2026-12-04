<!-- afx-rule-section {"slug":"scratch-files","title":"Scratch files","ids":["U-20"],"status":"guardrail","enforcer":"afx-policy-guard (scratchCopy)","applies":"Claude Code"} -->
### Scratch files (owner 2026-10-22; the guard rule is `scratchCopy` in `afx-policy-guard.mjs`)
- The shared `/tmp` (`C:\tmp` on Windows) takes logs, text output and screenshots only. A source file (code, config, markdown) written there is a copy of work that has a home in a repo: it goes stale and gets merged by hand, so the guard blocks it. Write the file in your worktree; your session scratchpad (`/tmp/claude-<uid>/…`) is for helper scripts and intermediate results.
- Before you end a session, every file you left outside a repo is triaged: deleted, or moved into the repo it belongs to through a pull request. `/tmp` is not a record.
<!-- block-short -->
### Scratch files. Shared `/tmp` is for logs and screenshots only (R83: code `_clones`, reports `_docs`, `~/.afx` state only, runs in `~/.afx/runs/`; `afx-home-audit.sh`); source files go in your working copy. Triage every file left outside a repo before you end.
<!-- runtime:claude -->
R79: non-repo docs live in synced `_docs` beside `_clones`; scratch is temporary (CORE.md).
<!-- runtime:all -->
