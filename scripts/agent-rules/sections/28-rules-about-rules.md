<!-- afx-rule-section {"slug":"rules-about-rules","title":"The rule about rules (R-meta)","ids":["R52"],"status":"guardrail","enforcer":"afx-rules-lint.sh, afx-rules-build.mjs --check, afx-agent-rules-sync.sh --check (via afx-land.sh)","applies":"all"} -->
### R52 The rule about rules, R-meta (owner 2026-11-06)
A rule exists only when it is in the hub rules source and CORE.md and has a named Check. Anything given in chat, memory, a scratch brief or a board post is provisional until it is a hub pull request.
- **Why:** this session the owner's rules lived in chat, a scratch file, a memory note and a board post; other sessions and subagents never saw them and the owner repeated them. A rule that is not in the synced block does not reach agents.
- **How to apply:**
  1. Every rule has an id, a date, an owner source, a Why, a How to apply and a Check (an existing script or file; a rule with no mechanism yet says so and names the reviewer).
  2. Provisional rules (chat, memory, scratch brief, board post) are written into `scripts/afx-guard/agent-rules/sections/` and PR'd to the hub in the same work session; writing only to memory is not capturing a rule.
  3. Change a rule only by a hub PR; rebuild with `afx-rules-build.mjs --write`; propagate with `afx-agent-rules-sync.sh` and `afx-agent-rules-rollout.sh`; never hand-edit the generated block in a repo. Each repo's `afx-land.sh` drift check then enforces it.
  4. A superseded rule is marked (`status: retired`, with the superseding id), never deleted; its id is never reused.
  5. Run the rules lint on every change and a periodic audit that every rule has a Check and every Check exists.
  6. Agent briefs point at repo paths in the hub (`docs/`), never at `/tmp` or scratchpad files; subagents inherit the rules by reading the synced block in the repo they work in.
  Lifecycle and ownership: `docs/RULES_GOVERNANCE.md`.
- **Check:** `scripts/afx-guard/afx-rules-lint.sh` (Why/How/Check present, ids unique and gap-free, the template names only declared ids, every named Check exists), `node scripts/afx-guard/afx-rules-build.mjs --check`, and `scripts/afx-guard/afx-agent-rules-sync.sh --check` through `scripts/afx-guard/afx-land.sh`; all in the hub `main-gates.txt` row.
<!-- block-short -->
### R52 The rule about rules, R-meta (owner 2026-11-06). A rule exists only if it is in the hub sections and CORE.md with id, date, owner source, Why, How and a named Check. Chat, memory, scratch briefs and board posts are provisional: PR them to the hub in the same session. Change by hub PR only, propagate with sync/rollout, never hand-edit a repo's block; mark superseded rules, never delete; briefs cite hub paths, never /tmp. See `docs/RULES_GOVERNANCE.md`; Check: `afx-rules-lint.sh`.
