<!-- afx-rule-profile {"name":"cursor","kind":"tool","registryKey":null,"summary":"Cursor and other editors: rules via .cursor/rules, no guard hooks, same landing path"} -->
- Cursor reads `.cursor/rules/afx-operating-standard.mdc` (alwaysApply), generated from the same block as `AGENTS.md`. No Claude guard hooks run: you carry the rules yourself.
- Branch `wip/<topic>` from a fresh `origin/main` (an editor-created branch in a clean clone is fine); land with `afx-land.sh`; one lockfile (pnpm); no build or test output in git.
- Local models (`afx-local-models` MCP, Ollama, Aider) may draft mechanical work; their output is an unverified draft, never evidence.
