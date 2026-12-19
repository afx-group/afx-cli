<!-- afx-rule-section {"slug":"self-merge","title":"Merging your own work","ids":["U-02","U-05","U-06","U-08"],"status":"guardrail","enforcer":"afx-land.sh, afx-pr-ready.sh, afx-archive-prune.sh","applies":"all"} -->
### Merging your own work (owner 2026-10-08)
Every machine and agent may merge its own code, under all of these conditions:
- The one way to self-merge is `scripts/afx-guard/afx-land.sh`. The lead's `lead-promote` path stays valid.
- The gate runs through `afx-gate-run.sh` (3-slot lock) and its literal `EXIT` is captured into the PR Evidence. No gate, no merge; the only exception is a change where every file is `.md` or under `docs/`.
- A conflict or a stale base stops the merge and goes back to the author; never auto-resolve it.
- Owner policy 2026-10-08 (hands-off git): "PRs should always be merged... I want to be hands off dealing with the git codebase monotony.. If it's good, complete code then it merges to main." The `owner-ok` label is no longer a routine gate. Rules files, `CLAUDE.md`, `AGENTS.md` blocks, `package.json`, lockfiles, the registry and non-destructive migrations merge when the PR is clean and its gate passes with a literal `EXIT 0` recorded in the PR body.
- Hard stops that still need the owner: a secret or `.env` value in the diff; destructive SQL against production data unless the PR body has a line `snapshot: <ref>` naming an existing origin `archive/` or `refs/afx/` ref; Replit Publish or deploy clicks; a failed or missing gate; a conflict; a stale base.
- **owner-ok label, standing approval (owner 2026-11-16: "You can add the owner-ok labels. I want the process automated so I can be hands off with git maintenance.").** On a machine with `owner_ok_auto=1` in `machine.conf`, `afx-land.sh` adds the `owner-ok` label itself after the gate passed, when that label is the ONLY thing missing, logs it to `OVERRIDES.log` ("owner standing approval 2026-11-16") and comments "owner-ok applied automatically: <stop reasons>" on the PR. Agents may also add the label by hand on such a machine. It never waives a secret or `.env` value in the diff or destructive SQL without a real `snapshot: <ref>` (exit 5: fix the diff), and never a conflict, stale base, draft, missing Evidence or hold label. Without `owner_ok_auto=1` the label is still the owner's.
- Dependabot: patch and minor bumps merge when the gate (install, typecheck, build, tests) passes. Major bumps are work items an agent ports and tests before merge. One grouped, gated PR per repo may supersede many dependabot PRs.
- Never leave a PR waiting for the owner on a routine item. If blocked on a gate, run the gate (`afx-remote-gate.sh`) instead of asking.
- Migrations still go only through `afx-remote-ops.sh`, dev first; prod only under the owner's standing approval. Replit Publish stays the owner's click.
- Branches are retired by R71 (owner 2026-11-14): content already in `main` -> delete; unique -> port through `afx-land.sh`, else an annotated `archive/<branch>@<date>` tag read back with `git ls-remote`, THEN delete. `rescue/ preserve/ backup/ salvage/ archive/` branches take that same path and never a plain delete; an agent otherwise deletes only the branch it pushed and landed. `scripts/afx-guard/afx-archive-prune.sh --apply` still bundles and removes `archive/*` branches whose content is in `main` (owner decision 2026-10-13).
- **Why:** the owner's hands-off git policy ("PRs should always be merged... If it's good, complete code then it merges to main.") lets every machine merge its own verified work without waiting for the owner.
- **How to apply:** merge only through `scripts/afx-guard/afx-land.sh` with the gate run through `afx-gate-run.sh` and its literal `EXIT` in the PR Evidence; a conflict or stale base goes back to the author.
- **Check:** `scripts/afx-guard/afx-land.sh` (gate and stale-base stops), `scripts/afx-guard/afx-pr-ready.sh`, tested by `scripts/afx-guard/afx-land.test.sh`.
<!-- block-short -->
### Merging your own work (owner 2026-10-08)
- Every agent with the landing tools merges its own work, only with `afx-land.sh`: gate through `afx-gate-run.sh`, literal `EXIT` in the PR Evidence; docs-only changes are the one gate exception. A conflict or stale base goes back to the author.
- Needs the owner: a secret in the diff, destructive prod SQL without a `snapshot: <ref>` line, Publish clicks, a failed or missing gate. Nothing else waits for the owner. `owner-ok` (2026-11-16): `owner_ok_auto=1` in machine.conf lets `afx-land.sh` add it, logged; never for secret/`.env`, destructive SQL, conflict, stale base, missing Evidence.
<!-- runtime:claude -->
- Gate where this machine's profile says (R66); Replit (`afx-remote-gate.sh`) is a gate host only by `AFX_LAND_ROW_REMOTE=1`.
<!-- runtime:replit -->
- You do not merge or gate: push your `replit/` branch and report it; the lead lands it with `afx-land.sh` (top section). The lead's blocked gate runs with `afx-remote-gate.sh`.
<!-- runtime:all -->
- Retire branches only by R71; by hand delete only your landed branch. Dependabot patch/minor merge on a green gate.
