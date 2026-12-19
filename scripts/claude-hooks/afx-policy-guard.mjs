#!/usr/bin/env node
// afx-policy-guard.mjs — AFX process rules enforced by the Claude Code harness (R21).
// One dispatcher for every hook event; installed by afx-install-claude-hooks.sh into
// ~/.claude/hooks/afx-guard/ and wired in ~/.claude/settings.json. Hooks fire for the main
// session AND every subagent, so these rules don't depend on an agent remembering them.
//
//   PreToolUse  Bash|PowerShell  forbidden git ops, rm -rf on clones, npm/yarn, fake gate results,
//                            .env staging, heavy work without preflight / during a freeze
//   PreToolUse  Agent|Task   R18: explicit model, haiku|sonnet only (higher needs owner approval)
//   PreToolUse  Bash|PowerShell  R19: model calls (claude -p, codex exec) are recorded in SPEND.log; blocking is opt-in (spend_guard=block)
//   PreToolUse  Write|Edit   live secrets in file content
//   PreToolUse  Write|Edit   shared contract files (registry/contract-paths.txt): auto-claim, refuse when another live session holds it
//   PostToolUse Write|Edit   release-claims files → remind the afx-release-claims process
//   Stop                     worktree dirty or unpushed → ask to push before ending (once)
//   SubagentStop             token-ledger line (tokens summed from the agent transcript)
//
// Exit 2 + stderr = block (Claude sees the reason). Owner-approved exception for one Bash
// command: prefix it with AFX_OWNER_OK="<owner's words>" — allowed and logged to
// _readiness/OVERRIDES.log for review. Policy: docs/AFX_WORKING_LOCATIONS.md §6.
import { readFileSync, appendFileSync, existsSync, mkdirSync, readdirSync, unlinkSync, writeFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { join, dirname, resolve, basename, sep } from "node:path";
import { join as __afxJoin } from "node:path";
import { existsSync as __afxExists } from "node:fs";
import { homedir as __afxHomedir } from "node:os";
// afx_home resolver, inlined on purpose: hooks are installed alone (~/.claude/hooks/afx-guard/), so no sibling import.
// Same rule as afx-home.sh's fallback: an existing <root>/<group>/<key> wins, else the legacy <root>/<key>.
function afxHome(key, sub = "", opts = {}) {
  const env = opts.env || process.env;
  const root = env.AFX_HOME_ROOT || __afxJoin(opts.home || env.HOME || env.USERPROFILE || __afxHomedir(), ".afx");
  if (key === "root") return sub ? __afxJoin(root, sub) : root;
  for (const g of ["state", "logs", "secrets", "guard", "cache", "set-aside"]) {
    const p = __afxJoin(root, g, key);
    if (__afxExists(p)) return sub ? __afxJoin(p, sub) : p;
  }
  return sub ? __afxJoin(root, key, sub) : __afxJoin(root, key);
}
// Optional module: if it is not installed next to this file the guard must still work (static import would crash the whole hook).
let stopReportChecks = () => ({});
try { ({ stopReportChecks } = await import("./afx-stop-checks.mjs")); } catch { /* fail open */ }

const HOME = homedir();
const GUARD_DIR = dirname(fileURLToPath(import.meta.url));
// One destination per machine. Precedence: env override, then machine.conf `root=`, then the
// historical default. machine.conf is the single place a machine's canonical root is set, so a
// move (e.g. out of ~/Downloads) changes one line and every hook follows.
function confKey(k) { try { return readFileSync(join(GUARD_DIR, "machine.conf"), "utf8").match(new RegExp(`^${k}=(.+)$`, "m"))?.[1]?.trim().replace(/^~/, HOME) || ""; } catch { return ""; } }
// Per-OS default when machine.conf has no root=: the Mac keeps git-only clones flat in _clones; the Lenovo is the
// all-files master and keeps each repo inside its venture's 05_TE folder under the projects root (same as afx-where-am-i.sh).
// The per-OS default comes from the config (clonesRootWindows / clonesRootMac): $AFX_CONFIG, ~/.afx/afx.config.json, then the private
// AFX preset next to this file if present, then the neutral built-in. Read inline (no import) so a missing file can never break the hook.
function cfgGet(k, neutral) {
  const files = [process.env.AFX_CONFIG || join(process.env.HOME || process.env.USERPROFILE || HOME, ".afx", "afx.config.json")];
  if (!process.env.AFX_NO_PRESET) files.push(join(GUARD_DIR, "afx-config.afx.json"), join(GUARD_DIR, "..", "afx-config.afx.json")); // installed flat, or in the hub tree one folder up
  for (const f of files) { try { const v = f && JSON.parse(readFileSync(f, "utf8"))[k]; if (typeof v === "string" && v.trim()) return v; } catch {} }
  return neutral;
}
export const DEFAULT_ROOT = join(HOME, cfgGet(process.platform === "win32" ? "clonesRootWindows" : "clonesRootMac", "~/afx/clones").replace(/^~[\\/]?/, ""));
const CLONES = process.env.AFX_CLONES_ROOT || confKey("clones") || confKey("root") || DEFAULT_ROOT;   // machine.conf clones= (2026-11-19, one clones root per machine) wins over the older root=
// The folder that holds the clones folder (the "projects root") is protected from rm -rf by name, whatever the install calls it.
export function projectsRootRe(name) {
  if (!/^[\w .-]{2,}$/.test(name || "")) return null;
  return new RegExp("\\brm\\s+(-\\w*r\\w*f|-\\w*f\\w*r|-r\\s+-f|-f\\s+-r)\\b[^|;&]*[/\\s\"']" + name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(/|\\s|$|[\"'])");
}
const PROJECTS_ROOT_RE = projectsRootRe(basename(dirname(CLONES)));
// This machine's hub clone. GitHub renamed afx-holding-group to afx-hub (2026-10-14) but clone folders still differ by machine, so look for
// either name (afx-hub first). machine.conf hub= wins when that folder exists (nested layouts such as the Lenovo set it). Same order as
// scripts/afx-guard/afx-hub-path.sh; keep the two in step (afx-hub-path.test.sh and the resolveHub tests pin it).
export const HUB_LEGACY_NAMES = ["afx-holding-group"];   // name-lint: ok
export function resolveHub(clones, { env = process.env.AFX_HUB, conf = confKey("hub"), exists = existsSync } = {}) {
  if (env) return env;
  if (conf && exists(conf)) return conf;
  for (const n of ["afx-hub", ...HUB_LEGACY_NAMES]) { const p = join(clones, n); if (exists(p)) return p; }
  return conf || join(clones, "afx-hub");
}
const HUB = resolveHub(CLONES);
const AFX = process.env.AFX_ROOT || dirname(CLONES);
const READINESS = join(AFX, "_readiness");
const FREEZE_FILE = join(CLONES, ".caches", "afx-freeze");
const APPROVALS = join(GUARD_DIR, "model-approvals.txt");
// Owner prompts, local only (0600, never in git): lets AFX_OWNER_OK be checked against what the
// owner actually typed. Written ONLY by the UserPromptSubmit hook; tool calls can't touch it.
const OWNER_LOG = join(GUARD_DIR, "owner-prompts.log");

// realpath on argv[1]: through a symlinked path (macOS /var -> /private/var) the old string compare was false and every hook silently allowed everything
// fileURLToPath, not a `file://` string compare: on Windows import.meta.url is file:///C:/... so the old compare was always false
// and the hook silently allowed everything. Compared case-insensitively on win32 (drive letter / folder case).
const IS_MAIN = (() => { try { if (!process.argv[1]) return false; const a = fileURLToPath(import.meta.url); const b = (() => { try { return realpathSync(process.argv[1]); } catch { return process.argv[1]; } })(); return process.platform === "win32" ? a.toLowerCase() === b.toLowerCase() : a === b; } catch { return false; } })();
let input = {};
// Fail closed: a guard that cannot read its input must not wave the call through. Empty input is
// still treated as "{}" (some events send none); only input that is present and not JSON blocks.
if (IS_MAIN) { try { input = JSON.parse(readFileSync(0, "utf8") || "{}"); } catch { process.stderr.write("AFX policy: hook input was not valid JSON, so this call is blocked (fail closed). If this repeats, the owner should check the hook wiring in ~/.claude/settings.json.\n"); process.exit(2); } }
const event = input.hook_event_name || "";
const tool = input.tool_name || "";
const ti = input.tool_input || {};
// Windows hands back C:\\ style paths; every path test in this guard uses forward slashes (normPath is defined further down,
// so this is inline: a const arrow function is not usable before its definition at module load).
const cwd = String(input.cwd || process.cwd()).replace(/\\/g, "/");

const block = (msg) => { process.stderr.write(`AFX policy: ${String(msg).replace(/\s*\n\s*/g, " ").trim()}\n`); process.exit(2); }; // one line: a long block message is re-read every turn (token-efficiency rule)
const log = (file, line) => { try { mkdirSync(dirname(file), { recursive: true }); appendFileSync(file, line + "\n"); } catch {} };
const stamp = () => new Date().toISOString().replace("T", " ").slice(0, 16);
const git = (dir, ...args) => { try { return execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 8000 }).trim(); } catch { return null; } };

// ── Guard self-protection ───────────────────────────────────────────────────
const GUARD_PATH = "(?:\\.claude/hooks/afx-guard(?:/|\\b)|\\.claude/afx-peer-pause\\b|\\.claude/afx-peer-state\\.json\\b)";
const SETTINGS_PATH = "\\.claude/settings(?:\\.local)?\\.json\\b";
const WRITE_VERB = "(?:sed\\s+-i\\S*|perl\\s+-\\S*i\\S*|rm|mv|cp|truncate|ln|install|rsync|ditto|chmod|chown|touch|tee|dd|unlink|rmdir|mkdir)";
// Returns a block message when a shell command would write to the guard directory, the peer
// control files or ~/.claude/settings.json, or would run the hook installer. Reading stays allowed.
export function guardWrite(c) {
  // The read-only report is allowed: exactly `afx-install-claude-hooks.sh --check` with no other argument.
  const withoutCheck = c.replace(/(?:\b(?:bash|sh)\s+)?[^\s;|&]*afx-install-claude-hooks\.sh\s+--check(?=\s*(?:$|[;|&]|2>&1))/g, "INSTALLER_CHECK");
  // Reading the installer is not running it. Allowed only as ONE simple read-only command with no pipe, redirect, subshell or
  // second command, so nothing can feed the file to a shell (2026-10-13: grep/wc on the installer were being blocked).
  const READ_ONLY_HEAD = /^\s*(?:cat|head|tail|wc|grep|ls|cmp|diff|stat|file|sed\s+-n|git\s+(?:-C\s+\S+\s+)?(?:diff|log|show|blame|add))\s[^|;&$`<>()]*$/;
  const READ_ONLY_FILTER = /^\s*(?:head|tail|wc|cut|sort|uniq|grep|nl)\b[^|;&$`<>()]*$/;
  const segs = c.split("|");
  const readOnly = segs.length <= 4 && READ_ONLY_HEAD.test(segs[0]) && segs.slice(1).every((x) => READ_ONLY_FILTER.test(x)) && !/--output\b/.test(c);
  // Process improvement (owner, 2026-10-23): agents may run the installer to refresh the guard after a change has LANDED on main.
  // Only the bare form, alone (optionally after one `cd`, optionally piped to head/tail). The installer itself refuses a source tree
  // that is dirty or not contained in origin/main, so an agent cannot install an unreviewed guard. --remove, env prefixes, chaining
  // and any other argument stay blocked.
  const soleInstall = /^\s*(?:cd\s+[^\s;|&]+\s*&&\s*)?(?:(?:bash|sh)\s+)?[^\s;|&]*afx-install-claude-hooks\.sh\s*(?:2>&1)?\s*(?:\|\s*(?:tail|head)\s+-\d+\s*)?$/.test(c);
  if (!readOnly && !soleInstall && /afx-install-claude-hooks|afx-hooks-install/.test(withoutCheck)) return "the hook installer runs only bare and alone (`bash scripts/afx-guard/afx-install-claude-hooks.sh`, from a checkout whose change has landed on origin/main); --remove, env prefixes and chaining are the owner's, typed with the ! prefix";
  for (const [path, what] of [[GUARD_PATH, "the installed guard directory (~/.claude/hooks/afx-guard) and the peer control files"], [SETTINGS_PATH, "~/.claude/settings.json"]]) {
    const redirect = new RegExp(`>>?\\s*["']?[^\\s"';|&]*${path}`);
    const verb = new RegExp(`(?:^|[;&|(]\\s*|\\bsudo\\s+|\\bxargs\\s+)${WRITE_VERB}\\b[^|;&]*${path}`);
    if (redirect.test(c) || verb.test(c)) return `${what} are written only by the owner (afx-install-claude-hooks.sh, run by the owner with the ! prefix). Agents may read them, not change them` + (path === SETTINGS_PATH ? ". Use the Edit tool for non-hook settings" : "");
  }
  return null;
}
// Write/Edit tools: anything under the guard directory or the peer control files is blocked;
// ~/.claude/settings.json may be edited, but not its "hooks" block (compared before and after).
export function guardEdit(path, ti = {}, readFile = (f) => readFileSync(f, "utf8")) {
  const p = String(path || "");
  if (new RegExp(GUARD_PATH).test(p + (p.endsWith("/") ? "" : " "))) return "the installed guard directory and the peer control files are written only by the owner (afx-install-claude-hooks.sh with the ! prefix), never by Write/Edit";
  if (!new RegExp(SETTINGS_PATH).test(p)) return null;
  let before = "";
  try { before = readFile(p); } catch { before = ""; }
  let after;
  if (typeof ti.content === "string") after = ti.content;
  else {
    const edits = Array.isArray(ti.edits) ? ti.edits : [{ old_string: ti.old_string, new_string: ti.new_string, replace_all: ti.replace_all }];
    after = before;
    for (const e of edits) {
      if (typeof e.old_string !== "string" || typeof e.new_string !== "string") return "could not tell what this edit to ~/.claude/settings.json changes, so it is blocked (the hooks block is the owner's)";
      after = e.replace_all ? after.split(e.old_string).join(e.new_string) : after.replace(e.old_string, () => e.new_string);
    }
  }
  const hooksOf = (t) => { if (!t.trim()) return "null"; return JSON.stringify(JSON.parse(t).hooks ?? null); };
  try { if (hooksOf(before) !== hooksOf(after)) return "the hooks block of ~/.claude/settings.json is changed only by the owner (afx-install-claude-hooks.sh with the ! prefix). Other settings may be edited"; }
  catch { return "this edit would leave ~/.claude/settings.json unparsable, or it is unparsable now, so a change to it is blocked (the hooks block is the owner's)"; }
  return null;
}

// ── Scratch (owner 2026-10-22): repo code is not copied into the shared /tmp ───────────────
// The shared /tmp is for logs, text output and screenshots. A source file written there is a copy of code that has a home in a repo:
// it goes stale, nobody finds it again, and it gets re-merged by hand (2026-10-21: /private/tmp held copies of repo files, merge
// scratch and test copies). Write the file in the worktree instead. The session scratchpad (/tmp/claude-<uid>/...) is not covered:
// it holds the session's own helper scripts.
const SHARED_TMP = /^(?:\/private)?\/tmp\/(?!claude-\d+\/)|^[a-z]:\/tmp\//i;
const SOURCE_FILE = /\.(?:ts|tsx|js|jsx|mjs|cjs|sh|bash|py|swift|kt|dart|json|ya?ml|md|html?|css|sql)$/i;
export const SCRATCH_MSG = "scratch: repo code is not copied into the shared /tmp (it goes stale and is lost). Write the file in your worktree (<repo>/.claude/worktrees/<name>). /tmp takes logs, text output and screenshots only";
// Write/Edit: a source file whose path is under the shared /tmp.
export function scratchCopy(path) {
  const p = String(path || "").replace(/\\/g, "/");
  return SHARED_TMP.test(p) && SOURCE_FILE.test(p) ? SCRATCH_MSG : null;
}
// Shell: a source file under the shared /tmp as the DESTINATION of cp/mv/install/ditto, a tee, or a > / >> redirect. Copying a file
// out of /tmp into a repo is not blocked.
export function scratchCopyBash(c) {
  const cmd = String(c || "");
  const dests = [];
  for (const m of cmd.matchAll(/(?:>>?|\btee\s+(?:-a\s+)?)\s*["']?([^\s"';|&<>]+)/g)) dests.push(m[1]);
  for (const seg of cmd.split(/[;&|]/)) {
    if (/^\s*(?:cp|mv|install|ditto)\b/.test(seg)) { const parts = seg.trim().split(/\s+/).filter((t) => !t.startsWith("-")); if (parts.length > 2) dests.push(parts[parts.length - 1].replace(/["']/g, "")); }
  }
  return dests.some((d) => SHARED_TMP.test(d) && SOURCE_FILE.test(d)) ? SCRATCH_MSG : null;
}

// ── R19: model-call spend ───────────────────────────────────────────────────
// Real model calls (claude -p / --print, codex exec) spend the owner's usage, and nothing saw them: R18 only covers the Agent tool and
// the budget hook only Agent|Task|Workflow, so a shell loop of `claude -p` ran past every guard (2026-10-19: 48 runs across three models
// were started to turn n=1 into a rate; the owner stopped it after 4). The real question is whether the work is worth doing, which a
// pattern cannot judge, and the owner must never have to type a command to keep work going. So by default R19 only RECORDS: every
// command that starts model calls (a direct call, a loop, or a script that makes them) is logged to _readiness/SPEND.log with its
// shape (bounded call, loop, script), and nothing is blocked. The owner can opt into blocking with `spend_guard=block` in machine.conf
// (or AFX_SPEND_GUARD=block): then an unbounded call needs a spend approval, as described below.
const SPEND_APPROVALS = join(GUARD_DIR, "spend-approvals.txt");
// "log" (default: record, never block) or "block" (opt-in). machine.conf `spend_guard=block`, or the AFX_SPEND_GUARD env for tests.
export function spendMode() {
  const env = (process.env.AFX_SPEND_GUARD || "").toLowerCase();
  if (env === "block" || env === "log") return env;
  try { return readFileSync(join(GUARD_DIR, "machine.conf"), "utf8").match(/^spend_guard=(\w+)/m)?.[1]?.toLowerCase() === "block" ? "block" : "log"; } catch { return "log"; }
}
const CALL_AT = "(?:^[ \\t]*|[;&|(={]\\s*)";
const SPEND_CLAUDE = new RegExp(`${CALL_AT}(?:call\\s+)?["']?(?:[^\\s"';|&]*[\\\\/])?claude(?:\\.exe|\\.cmd)?["']?\\s+(?:[^\\n;&|]*?\\s)?(?:-p|--print)(?=\\s|$)`, "im");
const SPEND_CODEX = new RegExp(`${CALL_AT}["']?(?:[^\\s"';|&]*[\\\\/])?codex(?:\\.exe|\\.cmd)?["']?\\s+exec\\b`, "im");
// Wrappers put the call after other words (`xargs -I{} claude -p`, `timeout 60 claude -p`, `nohup claude -p`), so the boundary above misses them.
const SPEND_VIA = /\b(?:xargs|parallel|timeout|nohup|env|sudo|time|start|do|then|else)\b[^\n;&|]*?\s["']?(?:[^\s"';|&]*[\\/])?claude(?:\.exe|\.cmd)?["']?\s+(?:[^\n;&|]*?\s)?(?:-p|--print)(?=\s|$)/im;
export function spendCall(t) { return SPEND_CLAUDE.test(t) || SPEND_CODEX.test(t) || SPEND_VIA.test(t); }
const LOOPY = /\b(?:for|foreach|while|until)\b|ForEach-Object|\b\d+\.\.\$?\w+|\bseq\s|\bxargs\b|\bparallel\b/i;
// A test file may quote model calls in its fixtures (this guard's own test does); running it makes none (false positive 2026-10-26).
const isTestFileRef = (r) => /\.test\.[A-Za-z]+$|(?:^|[\\/])tests?[\\/]/.test(r);
const SCRIPT_REF = /[^\s"'&;|()<>`]+\.(?:ps1|sh|bash|py|mjs|cjs|js|cmd|bat)\b/gi;
const stripComments = (t) => t.split("\n").filter((l) => !/^\s*(#|\/\/)/.test(l)).join("\n");
function expandPath(p, dir) {
  let s = p.replace(/\$env:USERPROFILE|\$\{?HOME\}?|%USERPROFILE%|\$USERPROFILE/gi, HOME.replace(/\\/g, "/")).replace(/^~(?=[\\/])/, HOME.replace(/\\/g, "/"));
  if (process.platform === "win32") s = s.replace(/^\/([a-zA-Z])\//, "$1:/");
  return /^([a-zA-Z]:)?[\\/]/.test(s) ? s : resolve(dir, s);
}
const defaultSpendIo = {
  read: (f) => { const t = readFileSync(f, "utf8"); return t.length > 262144 ? t.slice(0, 262144) : t; },
  exists: (f) => existsSync(f),
};
export const SPEND_BLOCK = "R19 (strict mode, opted in by the owner in machine.conf): this command starts real model calls without a bounded shape. Either bound it (`--model haiku|sonnet` and a `--max-turns` cap, no loop, not inside a script) or ask the owner, who can approve by typing `approve-spend <N>d <reason>`. Whether it is worth doing is the real question: is there a cheaper way (a deterministic test, one run, data from real sessions) to answer the same thing?";
// Returns null (not a spend command), { note } (allowed; logged) or { block }.
export function spendCheck(c, dir = cwd, io = defaultSpendIo, approvedNow = () => { try { return approvalState(readFileSync(SPEND_APPROVALS, "utf8"), "spend"); } catch { return false; } }) {
  const direct = spendCall(c);
  let script = null;
  for (const ref of (c.match(SCRIPT_REF) || []).filter((r) => !isTestFileRef(r) && executesRef(c, r)).slice(0, 6)) {
    try {
      const f = expandPath(ref, dir);
      if (io.exists(f) && spendCall(stripComments(io.read(f)))) { script = ref; break; }
    } catch { /* unreadable: judged by the command text alone */ }
  }
  if (!direct && !script) return null;
  const loop = direct && LOOPY.test(c);
  const model = (c.match(/--model(?:=|\s+)["']?([A-Za-z0-9.\-]+)/) || [])[1] || "";
  const turns = Number((c.match(/--max-turns(?:=|\s+)(\d+)/) || [])[1] || 0);
  const bounded = direct && !script && !loop && /^(haiku|sonnet)$/i.test(model) && turns >= 1 && turns <= 30;
  if (bounded) return { note: `one bounded call (${model}, max-turns ${turns})` };
  if (approvedNow()) return { note: `approved spend: ${script ? "script " + script : loop ? "loop" : "call"}` };
  return { block: SPEND_BLOCK + (script ? ` (the script ${script} makes model calls.)` : loop ? " (this looks like a loop of model calls.)" : " (add --model and --max-turns.)") };
}
// Usage thresholds and the loop ceiling (owner review 2026-10-19). The owner already set the weekly lines for subagents in machine.conf
// (budget_warn_pct 50, budget_deny_pct 90) and afx-agent-budget.mjs reads usage-latest.json; model calls started from the shell follow the
// same lines: free below the warn line, "prefer haiku" (recorded, never blocked) between, paused above the deny line unless the command
// carries [claude-ok]. Separately, a LOOP of model calls whose size is unknown or above spend_loop_max (default 10) must state its size
// with [loop-ok:<N>] (or AFX_LOOP_OK=<N>): nobody approves anything, the agent writes down the real size, and it is recorded.
const usageFile = () => process.env.AFX_USAGE_FILE || join(GUARD_DIR, "usage-latest.json");
export function spendConf(text = "") {
  const num = (k, d) => { const m = text.match(new RegExp(`^${k}=(\\d+)`, "m")); return m ? Number(m[1]) : d; };
  return { warn: num("budget_warn_pct", 50), deny: num("budget_deny_pct", 90), staleS: num("budget_stale_s", 7200), loopMax: num("spend_loop_max", 10) };
}
function readSpendConf() { try { return spendConf(readFileSync(join(GUARD_DIR, "machine.conf"), "utf8")); } catch { return spendConf(""); } }
export function usageLevel(usage, conf, nowS) {
  if (!usage || typeof usage.weeklyUsedPct !== "number") return { level: "free", pct: null };
  const pct = usage.weeklyUsedPct;
  const cap = usage.capturedAt > 1e12 ? usage.capturedAt / 1000 : usage.capturedAt;
  if (Number.isFinite(cap) && nowS - cap > conf.staleS) return { level: "free", pct, stale: true };
  return { level: pct >= conf.deny ? "pause" : pct >= conf.warn ? "prefer-haiku" : "free", pct };
}
function readUsage() { try { return JSON.parse(readFileSync(usageFile(), "utf8")); } catch { return null; } }
const nowSeconds = () => Number(process.env.AFX_NOW_S) || Date.now() / 1000;
// Size of a loop of calls found in text: 0 = no loop, a number = counted from literals, null = a loop whose size cannot be told
// (a variable-bound range, an unknown list, or a parameter the text does not give).
export function loopSize(t) {
  if (!LOOPY.test(t)) return 0;
  if (/\.\.\s*\$|\bin\s+\$|\bin\s+@\(|\$\{?\w+\}?\s*\)\s*\{?\s*$/m.test(t) && !/\b\d+\.\.\d+\b/.test(t)) return null;
  const sizes = [];
  for (const m of t.matchAll(/\b(\d+)\.\.(\d+)\b/g)) sizes.push(Math.abs(Number(m[2]) - Number(m[1])) + 1);
  for (const m of t.matchAll(/\bseq\s+(?:\d+\s+)?(\d+)\b/g)) sizes.push(Number(m[1]));
  for (const m of t.matchAll(/\bfor\s+\w+\s+in\s+([^;\n$*(]*?)\s*(?:;|\n)\s*do\b/g)) sizes.push(m[1].trim().split(/\s+/).filter(Boolean).length);
  for (const m of t.matchAll(/(?:-Reps|--reps|--count|--runs|-n)\s+(\d+)/gi)) sizes.push(Number(m[1]));
  if (!sizes.length || /\.\.\s*\$|\bin\s+\$/.test(t)) return null;
  return sizes.reduce((a, b) => a * b, 1);
}
// In a script file, a loop counts only when the model call is INSIDE it: walk up from each call line through the lines with less
// indentation (its enclosing blocks) and look for loop headers. 0 = no call sits in a loop (for example a loop that only parses the
// output), a number = counted from the headers' literals, null = the enclosing loops' size cannot be told.
export function scriptLoopSize(text) {
  const lines = text.split("\n");
  const indent = (l) => l.match(/^[ \t]*/)[0].replace(/\t/g, "    ").length;
  const headers = [];
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i].trim() || !spendCall(lines[i])) continue;
    let ind = indent(lines[i]);
    for (let j = i - 1; j >= 0 && ind > 0; j--) {
      if (!lines[j].trim() || indent(lines[j]) >= ind) continue;
      ind = indent(lines[j]);
      if (LOOPY.test(lines[j])) headers.push(lines[j]);
    }
    if (!headers.length && LOOPY.test(lines[i])) headers.push(lines[i]); // a one-line loop: `for ...; do claude -p ...; done`
  }
  if (!headers.length) return 0;
  return loopSize(headers.join("\n"));
}
export const declaredLoop = (c) => { const m = c.match(/\[loop-ok:(\d+)\]|AFX_LOOP_OK=(\d+)|--loop-ok[= ](\d+)/); return m ? Number(m[1] || m[2] || m[3]) : 0; };
// A command whose only real statement is the remote gate (or ssh): any `cd X`, `VAR=value`, `exit N`, comment lines and a trailing
// `echo ...` around it are harmless, and the heavy words (pnpm, typecheck) are then only the QUOTED text it sends to Replit.
// Splits on newline, `;`, `&&`, `||` outside quotes. Before 2026-10-26 only `cd X && VAR=v gate ...` was recognised, so
// `cd X || exit 2`, a comment line, `bash scripts/afx-guard/afx-remote-gate.sh` or a trailing `echo EXIT` made a sanctioned remote gate look local.
export function shellStatements(c) {
  const stmts = []; let cur = "", q = "";
  for (let i = 0; i < c.length; i++) {
    const ch = c[i];
    if (q) { cur += ch; if (ch === q) q = ""; else if (ch === "\\" && q === '"') { cur += c[++i] ?? ""; } continue; }
    if (ch === "'" || ch === '"') { q = ch; cur += ch; continue; }
    if (ch === "\n" || ch === ";" || (ch === "&" && c[i + 1] === "&") || (ch === "|" && c[i + 1] === "|")) { if (ch === "&" || ch === "|") i++; stmts.push(cur); cur = ""; continue; }
    cur += ch;
  }
  stmts.push(cur);
  return stmts.map((x) => x.trim()).filter((x) => x && !x.startsWith("#"));
}
// ---- remote gate recognition (2026-11-07: pinned, not guessed from a filename) ----
// A statement is a remote gate when its command word is `ssh`, the dispatcher afx-remote-gate.sh, or a WRAPPER that the hub lists by exact
// path in registry/remote-gate-wrappers.txt AND whose file really calls afx-remote-gate.sh. A filename pattern or a word in the command
// text proves nothing (anyone can name a script gate-locked-x.sh), so a wrapper that is not listed, missing, or whose content has no
// call to the dispatcher is local work and stays blocked under heavy_local=none. The hub copy of this file is the source; the installed
// copy is synced from it (afx-guard-drift-check.sh fails when they differ).
export function wrapperListFile(env = process.env) {
  if (env.AFX_REMOTE_GATE_WRAPPERS) return env.AFX_REMOTE_GATE_WRAPPERS;
  return [join(GUARD_DIR, "remote-gate-wrappers.txt"), join(HUB, "scripts", "afx-guard", "registry", "remote-gate-wrappers.txt"), join(GUARD_DIR, "..", "registry", "remote-gate-wrappers.txt")].find((f) => existsSync(f)) || "";
}
export function loadWrapperPaths(file = wrapperListFile(), hub = HUB) {
  const out = []; out.hubRel = [];
  if (!file) return out;
  let txt = ""; try { txt = readFileSync(file, "utf8"); } catch { return out; }
  for (const raw of txt.split("\n")) {
    const l = raw.replace(/\r$/, "").trim();
    if (!l || l.startsWith("#")) continue;
    const isAbs = /^([A-Za-z]:[\\/]|\/)/.test(l);
    if (!isAbs) out.hubRel.push(l.replace(/^\.\//, ""));
    try { out.push(realpathSync(isAbs ? l : join(hub, l))); } catch { /* listed but absent: it can never match */ }
  }
  return out;
}
// A hub-relative entry also matches the same file inside a worktree of the hub (<hub>/.claude/worktrees/<name>/<entry>): agents run from
// worktrees. The same relative path in any OTHER folder (a venture clone, /tmp) does not match.
function inHubWorktree(real, rels, hub = HUB) {
  let h = ""; try { h = realpathSync(hub); } catch { return false; }
  const pre = join(h, ".claude", "worktrees") + sep;
  if (!real.startsWith(pre)) return false;
  const rest = real.slice(pre.length).split(/[\\/]/);
  return rest.length > 1 && rels.includes(rest.slice(1).join("/"));
}
// the file really invokes the dispatcher: a non-comment line that names afx-remote-gate.sh
export function wrapperCallsGate(file) {
  try { return /^[ \t]*[^#\s][^\n]*afx-remote-gate\.sh/m.test(readFileSync(file, "utf8")); } catch { return false; }
}
export function isPinnedWrapper(tok, dir, { list = loadWrapperPaths(), hub = HUB } = {}) {
  if (!tok || !list.length) return false;
  let real = ""; try { real = realpathSync(resolve(dir || cwd, tok.replace(/^["']|["']$/g, ""))); } catch { return false; }
  return (list.includes(real) || inHubWorktree(real, list.hubRel || [], hub)) && wrapperCallsGate(real);
}
const ENV_ASSIGN = /^[A-Za-z_]\w*=(?:"[^"]*"|'[^']*'|\S*)\s+/;
// is this single statement a remote gate? `dir` is where it runs (relative wrapper paths resolve against it)
export function isGateStmt(x, dir = cwd, opts = {}) {
  let t = x; while (ENV_ASSIGN.test(t)) t = t.replace(ENV_ASSIGN, "");
  t = t.replace(/^(?:bash|sh)\s+/, "");
  const word = t.match(/^(?:"[^"]*"|'[^']*'|\S+)/)?.[0] || "";
  if (/^ssh$/.test(word) || /(^|[\\/])afx-remote-gate\.sh$/.test(word.replace(/^["']|["']$/g, ""))) return true;
  return isPinnedWrapper(word, dir, opts);
}
// index of the first gate statement, tracking `cd <dir>` statements so a relative wrapper path resolves where it will run
function gateIndex(list, dir, opts) {
  let cur = dir;
  for (let i = 0; i < list.length; i++) {
    const m = list[i].match(/^cd\s+(?:"([^"]*)"|'([^']*)'|(\S+))$/);
    if (m) { cur = resolve(cur, m[1] ?? m[2] ?? m[3]); continue; }
    if (isGateStmt(list[i], cur, opts)) return i;
  }
  return -1;
}
export function isRemoteGateOnly(c, dir = cwd, opts = {}) {
  const list = shellStatements(c);
  const PREFIX = /^(?:cd\s+\S+|[A-Za-z_]\w*=\S*|export\s+[A-Za-z_]\w*=\S*|exit\s+\d+|mkdir\s+-p\s+\S+|(?:\.|source)\s+\S+)$/;
  const TAIL = /^echo\b[^|&]*$/;
  const g = gateIndex(list, dir, opts);
  if (g < 0) return false;
  return list.slice(0, g).every((x) => PREFIX.test(x)) && list.slice(g + 1).every((x) => TAIL.test(x));
}
// True when a live gate-activity marker in state "holding" (written by afx-gate-slots.sh) has its cwd in this working directory or the reverse.
export function slotHeldHere(dir, gateDir = process.env.AFX_GATE_DIR || join(CLONES, ".caches", "lead-agent")) {
  try {
    const here = resolve(dir || ".");
    for (const f of readdirSync(join(gateDir, "gate-activity"))) {
      if (!f.endsWith(".json")) continue;
      let j; try { j = JSON.parse(readFileSync(join(gateDir, "gate-activity", f), "utf8")); } catch { continue; }
      if (j.state !== "holding" || !j.pid) continue;
      try { process.kill(Number(j.pid), 0); } catch { continue; }
      const cwd = resolve(String(j.cwd || ""));
      if (cwd === here || cwd.startsWith(here + "/") || here.startsWith(cwd + "/")) return true;
    }
  } catch {}
  return false;
}
// 2026-11-08: read-only commands never count as heavy work. A grep, git, gh, ls, cat, cp ... segment that merely MENTIONS "pnpm run typecheck" or "tsc"
// (a search pattern, a commit message) was blocked by the machine-busy preflight, so at load 40 an agent could not run any command. Segments are split on
// ; && || | and newlines; a segment whose first word is a read-only tool is dropped before the heavy-work test. `cp -cR` (APFS clone of node_modules) is allowed.
const READ_ONLY_LEAD = /^\s*(?:env\s+\S+=\S+\s+)*(?:grep|egrep|fgrep|rg|git|gh|ls|cat|head|tail|sed|awk|wc|cp|mkdir|stat|diff|jq|sort|uniq|cut|tr|date|pwd|which|file|readlink|basename|dirname|test|\[)\b/;
export function stripReadOnlySegments(c) {
  return splitSegments(c).filter((seg) => !READ_ONLY_LEAD.test(seg)).join(" ; ");
}
function splitSegments(c) {
  const segs = []; let cur = "", q = "";
  const s = String(c);
  for (let i = 0; i < s.length; i++) {   // split on ; && || | newline, but never inside quotes
    const ch = s[i];
    if (q) { cur += ch; if (ch === q) q = ""; continue; }
    if (ch === "'" || ch === '"') { q = ch; cur += ch; continue; }
    if (ch === ";" || ch === "\n" || ch === "|" || (ch === "&" && s[i + 1] === "&")) { segs.push(cur); cur = ""; if (ch === "&") i++; continue; }
    cur += ch;
  }
  segs.push(cur);
  return segs;
}
// Heavy local work chained AFTER a remote gate (`gate; pnpm install`) is not exempted by the gate in front of it.
export function heavyAfterGate(c, heavyRe, dir = cwd, opts = {}) {
  const list = shellStatements(c);
  const g = gateIndex(list, dir, opts);
  return g >= 0 && list.slice(g + 1).some((x) => heavyRe.test(x));
}
// A script named in the command only matters for R19 when the command RUNS it. Reading it (grep, sed -n, cat, diff, git add) does not
// start model calls even if the file's text mentions a model call (false positive 2026-10-23: grepping the guard's own source).
const RUNS = "(?:bash|sh|zsh|node|python3?|tsx|pwsh|powershell|source|exec|nohup|xargs|time|env|sudo|timeout\\s+\\d+)";
// 2026-11-13 (guard evolution): a path that is only an ARGUMENT to git (add, commit, diff, show, log, restore --staged, rm --cached, mv) or to a read-only
// or file tool (cat, sed, grep, rg, ls, cp, mv, chmod ...) is never run by that command, and text inside quotes or a heredoc body of a git commit
// -m / -F is a message. Such statements are dropped before the match; `bash <script>` and the wrappers in RUNS still count.
const NOT_EXEC_LEAD = /^\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:env\s+(?:[A-Za-z_]\w*=\S*\s+)*)?(?:git|gh|grep|egrep|fgrep|rg|ls|cat|head|tail|less|more|sed|wc|stat|file|diff|cmp|jq|echo|printf|cp|mv|chmod|basename|dirname|readlink|realpath|shasum|test|\[)(?:\s|$)/;
const RUN_LEAD = /^\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:bash|sh|zsh|dash|ksh|node|python3?|source|exec)\b/;
function dropHeredocBodies(c) {   // the body of `git commit -F - <<EOF` (or cat <<EOF) is text; a body fed to a shell is code and stays
  return String(c).replace(/^([^\n]*?)<<-?[ \t]*(['"]?)(\w+)\2([^\n]*)\n[\s\S]*?\n[ \t]*\3[ \t]*(?=\n|$)/gm, (m, pre, _q, tag, post) => (RUN_LEAD.test(pre) ? m : `${pre}<<${tag}${post}`));
}
export function executesRef(c, ref) {
  const esc = ref.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  c = c.replace(/\b(?:node\s+--check|node\s+-c|(?:ba)?sh\s+-n)\s+\S+/g, " "); // a syntax check parses the file, it does not run it
  c = splitSegments(dropHeredocBodies(c)).filter((seg) => !(NOT_EXEC_LEAD.test(seg) && !/\balias\./.test(seg))).join("\n");
  return new RegExp(`(?:^[ \\t]*|[;&|(]\\s*|\\b${RUNS}\\s+(?:-\\S+\\s+)*)["']?${esc}(?![\\w.-])`, "im").test(c);
}
// null (no model calls in a loop), { loop } (fine: small, or declared) or { loopBlock }.
export function loopCheck(c, dir = cwd, io = defaultSpendIo, max = 10) {
  const direct = spendCall(c);
  let scriptText = null;
  for (const ref of (c.match(SCRIPT_REF) || []).filter((r) => !isTestFileRef(r) && executesRef(c, r)).slice(0, 6)) {
    try { const f = expandPath(ref, dir); if (io.exists(f)) { const t = stripComments(io.read(f)); if (spendCall(t)) { scriptText = t; break; } } } catch { /* unreadable */ }
  }
  if (!direct && scriptText === null) return null;
  const sizes = [];
  if (direct) sizes.push(loopSize(c));
  if (scriptText !== null) sizes.push(scriptLoopSize(scriptText));
  const n = sizes.some((x) => x === null) ? null : Math.max(0, ...sizes);
  if (n === 0) return null;
  if (n !== null && n <= max) return { loop: n };
  const decl = declaredLoop(c);
  if (decl && (n === null || decl >= n)) return { loop: decl, declared: true };
  return { loopBlock: `R19: this runs a loop of model calls whose size is ${n === null ? "not known" : `${n}, over the ceiling of ${max}`}. If a loop really is the best way to answer the question, state the size you intend by adding [loop-ok:<N>] to the command: nobody has to approve it, it just makes the size visible and recorded. First check that something cheaper (a deterministic test, one run, data from real sessions) would not answer the same thing.` };
}
// Parses the owner's prompt: `approve-spend [<N>d|standing] [reason…]` or `revoke-spend [reason…]`, only at the very start.
export function parseSpendPrompt(prompt, day = today()) {
  const m = String(prompt || "").match(/^\/?(approve-spend|revoke-spend)(?:\s+(\d{1,3}d|standing))?\s*([\s\S]*)$/i);
  if (!m) return null;
  const [, verb, span, reason] = m;
  const why = (reason || "").trim().split("\n")[0].slice(0, 200) || "(no reason given)";
  if (verb.toLowerCase() === "revoke-spend") return { line: `revoke spend ${day} owner: ${why}`, msg: "revoked spend approval" };
  let until = "";
  if (span && span.toLowerCase() === "standing") until = " until=standing";
  else if (span) {
    const d = new Date(`${day}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + Math.max(1, parseInt(span, 10)) - 1);
    until = ` until=${d.toISOString().slice(0, 10)}`;
  }
  return { line: `spend ${day}${until} owner: ${why}`, msg: `approved spend${until ? ` (${until.trim()})` : " (today only)"}` };
}
const BASH_LIKE = /^(Bash|PowerShell)$/;
export const isShellTool = (t) => BASH_LIKE.test(t || "");

// ── Bash ────────────────────────────────────────────────────────────────────
// Package manager of the project at `dir`. Order:
//   1. the nearest afx.config.json up the tree (`packageManager`) wins when present;
//   2. else the lockfile in the nearest directory up the tree (stopping at the git root), so npm-only repos are not blocked (2026-11-16);
//   3. else pnpm (the AFX default).
// Read inline, never throws: a missing or broken file can not break the hook.
const PMS = ["npm", "pnpm", "yarn", "bun"];
const LOCKFILE_PM = [["package-lock.json", "npm"], ["npm-shrinkwrap.json", "npm"], ["pnpm-lock.yaml", "pnpm"], ["yarn.lock", "yarn"], ["bun.lockb", "bun"]];
export function projectPm(dir) {
  const start = resolve(dir || ".");
  let d = start;
  for (let i = 0; i < 12; i++) {
    const f = join(d, "afx.config.json");
    if (existsSync(f)) { try { const v = JSON.parse(readFileSync(f, "utf8")).packageManager; if (PMS.includes(v)) return v; } catch {} return "pnpm"; }
    const up = dirname(d);
    if (up === d) break;
    d = up;
  }
  d = start;
  for (let i = 0; i < 12; i++) {
    for (const [file, pm] of LOCKFILE_PM) if (existsSync(join(d, file))) return pm;
    if (existsSync(join(d, ".git"))) break;
    const up = dirname(d);
    if (up === d) break;
    d = up;
  }
  return "pnpm";
}
// The folder a command really runs in: a leading `cd <path> &&` (or `;`) wins over the session folder.
// Sessions start in the home or a coordinator folder (C:\Windows\System32 held a stray empty
// package-lock.json, 2026-11-24), so judging `cd <pnpm repo> && pnpm install` by the session folder
// blocked it as "npm only". A relative or variable path is resolved against the session folder or ignored.
export function commandDir(c, dir) {
  const m = String(c || "").match(/^\s*cd\s+("[^"]+"|'[^']+'|[^\s;&|]+)\s*(?:&&|;)/);
  if (!m) return dir;
  let p = m[1].replace(/^["']|["']$/g, "");
  if (/\$/.test(p)) return dir;
  const win = p.match(/^\/([a-zA-Z])\/(.*)$/); // Git Bash /c/Users/... -> C:/Users/...
  if (win && process.platform === "win32") p = `${win[1].toUpperCase()}:/${win[2]}`;
  if (p.startsWith("~")) p = join(homedir(), p.slice(1));
  return resolve(dir || ".", p);
}
const PM_INSTALL = {
  npm: /(^|[;&|]\s*)npm\s+(install|i|ci|add)\b/,
  yarn: /(^|[;&|]\s*)yarn(\s+(install|add)\b|\s*$)/,
  pnpm: /(^|[;&|]\s*)pnpm\s+(install|i|add)\b/,
};

// ── Remote branch deletion (owner rule 2026-11-14: port, else tag, then delete) ──────────────────────────────────
// A typed `git push --delete`, `git push :ref`, or `gh api -X DELETE .../git/refs/heads/<b>` is allowed only for ONE literal
// branch whose live remote tip is in the remote default branch OR has an annotated archive/* tag on the REMOTE peeling to
// exactly that sha (both checked with ls-remote/fetch now, never from a local ref). Loops, xargs, find -exec, while-read,
// several refs in one command, globs and variables cannot be verified, so they are blocked. This only ever tightens.
const BR_MSG = "use scripts/afx-guard/afx-branch-retire.sh (owner rule: port, else tag, then delete)";
const gitRun = (dir, args, timeout = 20000) => { try { return execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout }).trim(); } catch { return null; } };
function remoteTipVerdict(dir, remote, br) { // null = safe to delete; string = reason it is not
  const ls = gitRun(dir, ["ls-remote", remote, `refs/heads/${br}`]);
  if (ls === null) return `cannot reach remote '${remote}' to verify '${br}'`;
  const tip = ls.split(/\s+/)[0];
  if (!tip) return null; // already gone on the remote: nothing to lose
  const tags = gitRun(dir, ["ls-remote", "--tags", remote, "refs/tags/archive/*"]);
  if (tags === null) return `cannot list archive tags on '${remote}'`;
  for (const l of tags.split("\n")) { const [s, r] = l.split(/\s+/); if (s === tip && /^refs\/tags\/archive\/.+\^\{\}$/.test(r || "")) return null; }
  const sym = gitRun(dir, ["ls-remote", "--symref", remote, "HEAD"]) || "";
  const def = (sym.match(/^ref: refs\/heads\/(\S+)\s+HEAD/m) || [])[1] || "main";
  const tmp = `refs/afx/guard-del-${process.pid}`;
  let ok = false;
  try {
    if (gitRun(dir, ["fetch", "-q", remote, `+refs/heads/${def}:${tmp}-m`, `+refs/heads/${br}:${tmp}-b`], 60000) !== null) {
      ok = gitRun(dir, ["merge-base", "--is-ancestor", `${tmp}-b`, `${tmp}-m`]) !== null;
    }
  } finally { gitRun(dir, ["update-ref", "-d", `${tmp}-m`]); gitRun(dir, ["update-ref", "-d", `${tmp}-b`]); }
  return ok ? null : `'${br}' tip ${tip.slice(0, 9)} is not in ${remote}/${def} and has no annotated archive/* tag on the remote`;
}
// ── GitHub rulesets (owner rule 2026-11-14): only afx-branch-retire.sh, under the owner's toggle approval, changes a ruleset ──────
// Blocked when typed: `gh api` with PUT/PATCH/POST/DELETE (any flag form, or an implied POST from -f/-F/--field/--input) on a path with /rulesets;
// `curl` with such a method (or a body flag) to api.github.com .../rulesets; a GraphQL mutation naming RepositoryRuleset (gh api graphql or curl).
// GET, list and view are allowed. A single read-only grep/rg/echo/printf that merely mentions these words is not a command run against GitHub.
const RS_MSG = "rulesets are changed only by afx-branch-retire.sh under owner approval";
export function rulesetEditBlock(c) {
  const cmd = String(c || "");
  const readOnlyMention = /^\s*(?:grep|egrep|fgrep|rg|echo|printf)\b/.test(cmd) && !/[;&|`\n<>]|\$\(/.test(cmd.replace(/^\s*\S+/, ""));
  // a GraphQL body read from a file (--input, -F/--field name=@file, curl -d @file) cannot be inspected for a RepositoryRuleset mutation: blocked
  if (!readOnlyMention && /\bgh\s+api\b/.test(cmd) && /\bgraphql\b/i.test(cmd) && (/(?:^|\s)--input(?:\s|=|$)/.test(cmd) || /(?:^|\s)(?:-F|--field)(?:\s+|=)?[^\s=]*=@/.test(cmd))) return RS_MSG;
  if (!readOnlyMention && /\bcurl\b/.test(cmd) && /api\.github\.com\/graphql/i.test(cmd) && /(?:^|\s)(?:-d|--data(?:-[a-z]+)*|--json)(?:\s+|=)?["']?@/.test(cmd)) return RS_MSG;
  // curl reading its request or its options from a file (-T/--upload-file, -K/--config) toward the GitHub graphql or rulesets API cannot be inspected: blocked
  if (!readOnlyMention && /\bcurl\b/.test(cmd) && /api\.github\.com/i.test(cmd) && (/\/graphql\b/i.test(cmd) || /\/rulesets?\b/i.test(cmd)) && /(?:^|\s)(?:-[sSfLkvi]*[TK]|--upload-file|--config)(?=\s|=|["'@\w.\/~-]|$)/.test(cmd)) return RS_MSG;
  if (!/rulesets?\b/i.test(cmd) && !/RepositoryRuleset/i.test(cmd)) return null;
  if (readOnlyMention) return null;
  const write = /(?:^|\s)-[A-Za-z]*X\s*=?\s*["']?(?:PUT|PATCH|POST|DELETE)\b|--(?:method|request)(?:\s+|=)["']?(?:PUT|PATCH|POST|DELETE)\b/i.test(cmd);
  const explicitGet = /(?:^|\s)-[A-Za-z]*X\s*=?\s*["']?GET\b|--(?:method|request)(?:\s+|=)["']?GET\b/i.test(cmd);
  if (/\bgh\s+api\b/.test(cmd)) {
    if (/\bgraphql\b/i.test(cmd) && /\bmutation\b/i.test(cmd) && /RepositoryRuleset/i.test(cmd)) return RS_MSG;
    if (/\/rulesets?\b/i.test(cmd) || /[$`]/.test(cmd) && /rulesets/i.test(cmd)) {
      const body = /(?:^|\s)(?:-f|-F|--field|--raw-field|--input)(?:\s|=|$)/.test(cmd) || /(?:^|\s)-[fF][A-Za-z_]+=/.test(cmd);
      if (write || (body && !explicitGet)) return RS_MSG;
    }
  }
  if (/\bcurl\b/.test(cmd) && /api\.github\.com/i.test(cmd)) {
    if (/\bgraphql\b/i.test(cmd) && /\bmutation\b/i.test(cmd) && /RepositoryRuleset/i.test(cmd)) return RS_MSG;
    if (/\/rulesets?\b/i.test(cmd)) {
      const body = /(?:^|\s)-[A-Za-z]*[dFT]/.test(cmd) || /(?:^|\s)(?:--data(?:-[a-z]+)*|--form(?:-string)?|--upload-file|--json)(?:\s|=|["'@]|$)/.test(cmd);   // glued short flags too: -d@f, -d'{}', -sd@f
      if (write || (body && !explicitGet)) return RS_MSG;
    }
  }
  return null;
}
export function branchDeleteBlock(c, dir) {
  const why = (r) => `${r}: ${BR_MSG}`;
  // shapes that can never be verified per branch: always blocked
  // Round 4 (2026-11-14): any NAME= occurrence anywhere fails closed (env/sudo/declare/nice/timeout/xargs/... prefixes all covered);
  // the only exception is a single read-only grep/rg/echo/printf with no chaining. Split names ($A"_SKIP"=1, $'..'=1) are a known
  // limit of a regex guard (documented in GIT_MAINTENANCE.md), not chased here.
  if (/\b(AFX_HOOKS_SKIP|TRUNK_SYNC_SKIP_GUARD|AFX_HOOKS_PROTECTED_BRANCHES)=/.test(c) && !(/^\s*(?:grep|egrep|fgrep|rg|echo|printf)\b/.test(c) && !/[;&|`\n<>]|\$\(|(?:^|\s)(?:env|sudo|export|declare|typeset|local|readonly|xargs|eval|bash|sh|zsh)(?=\s|$)/.test(c.replace(/^\s*\S+/, "")))) return why("the hook-disabling env names (AFX_HOOKS_SKIP, TRUNK_SYNC_SKIP_GUARD, AFX_HOOKS_PROTECTED_BRANCHES) may not be set in a typed command (like --no-verify)");
  if (/\bgh\s+release\s+delete\b[^\n|;&]*--cleanup-tag/.test(c)) return why("gh release delete --cleanup-tag deletes the tag");
  if (/\bgh\s+api\b/.test(c) && /(?:-X\s*|-X=|--method[\s=]+)["']?DELETE\b/i.test(c) && /[$`]/.test(c)) return why("a gh api DELETE whose path is not a verifiable literal (variable, backtick or $( ))");
  if (/\bgit\b[^\n|;&]*\bpush\b[^\n|;&]*\s--(mi(r(r(o(r)?)?)?)?|pru(n(e)?)?)\b/.test(c)) return why("git push --mirror/--prune deletes remote refs in bulk");
  if (/\bgh\s+pr\s+merge\b[^\n|;&]*(--delete-branch(?!=(false|0))|\s-[a-zA-Z]*d\b)/.test(c)) return why("gh pr merge --delete-branch deletes the branch unverified (afx-land.sh does its own checked cleanup)");
  if (/\bgh\s+api\b[\s\S]*\bgraphql\b[\s\S]*\bdeleteRef\b/i.test(c)) return why("a GraphQL deleteRef mutation");
  if (/\bcurl\b/.test(c) && /(?:-X\s*|--request[\s=]+)["']?DELETE\b/i.test(c) && /github|refs/i.test(c)) return why("a raw REST DELETE with curl (any DELETE to github, or on refs)");
  const isGhDel = (t) => /\bgh\s+api\b/.test(t) && /git\/refs\/(heads|tags)\//i.test(t) && /(?:-X\s*|-X=|--method[\s=]+)["']?DELETE\b/i.test(t);
  const pushDel = /\bgit\b[^\n|;&]*\bpush\b[^\n|;&]*(\s--del(e(t(e)?)?)?\b|\s-[a-zA-Z]*d\b|\s["']?\+?:[^\s:"'])/;
  if (!pushDel.test(c) && !c.split(/\n|;|&&|\|\|?/).some(isGhDel)) return null;
  if (/\b(for|while|until)\b[\s\S]*\bdo\b|\bxargs\b|\bparallel\b|-exec(dir)?\b|\|\s*while\b|\bread\s+-r?\s*\w+/.test(c)) return why("raw deletion inside a loop/xargs/find -exec/while-read cannot be verified per branch");
  const segs = c.split(/\n|;|&&|\|\|?/).filter((s) => pushDel.test(s) || isGhDel(s));
  if (segs.length > 1) return why("several remote deletions in one command");
  const s = segs[0];
  let d = dir; const cm = s.match(/\bgit\s+-C\s+("[^"]+"|'[^']+'|\S+)/); if (cm) d = cm[1].replace(/^["']|["']$/g, "");
  const refs = []; let remote = "origin";
  if (isGhDel(s)) {
    const m = s.match(/repos\/([^/\s]+\/[^/\s]+)\/git\/refs\/heads\/(\S+)/);
    if (!m) return why("gh api ref deletion with an unreadable path");
    const url = gitRun(d, ["remote", "get-url", "origin"]) || "";
    const have = url.replace(/\.git\/?$/, "").replace(/^.*[:/]([^/:]+\/[^/]+)$/, "$1").toLowerCase();
    if (have !== m[1].toLowerCase().replace(/\.git$/, "")) return why(`gh api targets ${m[1]}, which is not this clone's origin, so the tip cannot be verified`);
    refs.push(m[2].replace(/^["']|["']$/g, ""));
  } else {
    // a redirection ends the push arguments: `2>&1`, `>/dev/null` are not refs (2026-11-30: one claim ref with 2>&1 read as "several refs")
    const toks = s.slice(s.search(/\bpush\b/) + 4).trim().split(/\s+/).filter(Boolean);
    const stop = toks.findIndex((t) => /^(\d*[<>]|&>)/.test(t));
    const after = stop < 0 ? toks : toks.slice(0, stop);
    const del = after.some((t) => /^--del(e(t(e)?)?)?$/.test(t) || /^-[a-zA-Z]*d$/.test(t));
    const nonflag = after.filter((t) => !/^-/.test(t));
    remote = (nonflag[0] || "origin").replace(/^["']|["']$/g, "");
    for (const t of nonflag.slice(1)) {
      const r = t.replace(/^["']|["']$/g, "");
      if (del) refs.push(r.replace(/^refs\/heads\//, ""));
      else if (/^\+?:/.test(r)) refs.push(r.replace(/^\+?:/, "").replace(/^refs\/heads\//, ""));
    }
  }
  if (refs.length === 0) return why("a remote deletion with no readable ref");
  if (refs.length > 1) return why("several refs deleted in one command");
  const br = refs[0];
  if (/[$`*?{}\[\]]/.test(br) || /[$`]/.test(remote)) return why("the ref or remote is a variable/glob, so it cannot be verified");
  if (/^refs\/tags\/|^tags\/|^archive\//.test(br)) return why("tags (archive/* tags are the only copy of retired work) are never deleted by hand");
  // coordination refs hold no work: a claim (afx-claim.sh) or a landing-queue ticket may be deleted by hand, one at a time
  if (/^refs\/afx\/(claims|land-queue)\/[^\s]+$/.test(br)) return null;
  // every other full ref that is not a branch (refs/afx/snapshot/*, the crash and recovery copies) was checked as a branch name and read as "already gone"
  if (/^refs\//.test(br) && !/^refs\/heads\//.test(br)) return why(`${br} is not a branch: recovery refs (refs/afx/snapshot/*, refs/afx/*) are never deleted by hand`);
  const r = remoteTipVerdict(d, remote, br);
  return r ? why(`refusing to delete ${r}`) : null;
}

// True when a (message-stripped) shell command would write model-approvals.txt or run afx-approve-model. Reading either is not a write.
const APPROVALS_FILE = "model-approvals\\.txt";
const APPROVALS_WRITE_RE = new RegExp(`>>?\\s*["']?\\S*${APPROVALS_FILE}|\\btee\\s+(?:-a\\s+)?["']?\\S*${APPROVALS_FILE}|\\b(?:sed\\s+-i\\S*|rm|mv|cp|truncate|ln|install|chmod|chown|chflags|touch|sponge|rsync|ditto|ex|ed|vi|vim|nano|unlink)\\b[^|;&]*${APPROVALS_FILE}|\\bdd\\b[^|;&]*\\bof=\\S*${APPROVALS_FILE}|\\b(?:python3?|node|perl|ruby|php|osascript|awk|gawk)\\b[\\s\\S]*${APPROVALS_FILE}`);
const APPROVE_RUN_RE = /(?:^|[;&|(]\s*|\bsudo\s+|\b(?:bash|sh|zsh|source|exec|env|xargs|nohup|command)\s+(?:-\S+\s+)*|(?:^|\s)\.\s+)(?:[A-Za-z_]\w*=(?:"[^"]*"|'[^']*'|\S*)\s+)*["']?\S*afx-approve-model/;
export function approvalsWrite(c) { return APPROVALS_WRITE_RE.test(c) || APPROVE_RUN_RE.test(c); }


// R88 (2026-11-29): a commit on a wip/* branch carries `Sprint: <ROW-ID>`. Mode: AFX_SPRINT_TRAILER=warn|block|off, else the flag file ~/.afx/sprint-trailer-mode, else
// warn until AFX_SPRINT_GRACE_UNTIL (default 2026-12-06, the short grace period) and block after. Exempt: merge commits, revert/fixup, the agent-rules sync, lockfile
// regeneration, afx-land's own merge-main and the sprint stamp itself. The same rule is the commit-msg git hook (githooks/commit-msg) and afx-commit.sh adds the trailer.
let sprintWarn = "";
export function sprintTrailerMode(env = process.env, now = new Date(), readFlag = () => { try { return readFileSync(afxHome("sprint-trailer-mode", "", { home: HOME }), "utf8").trim(); } catch { return ""; } }) {
  const v = (env.AFX_SPRINT_TRAILER || readFlag() || "").toLowerCase();
  if (["warn", "block", "off"].includes(v)) return v;
  return now.toISOString().slice(0, 10) < (env.AFX_SPRINT_GRACE_UNTIL || "2026-12-06") ? "warn" : "block";
}
export const SPRINT_EXEMPT_SUBJECT = /^(Merge\b|Revert\b|fixup!|squash!|sprint: stamp|afx-land: merge|chore\(lockfile\)|chore: (regenerate|update|refresh) (the )?lockfile|.*\bagent[- ]rules\b)/i;
export function sprintTrailerCheck(cmd, dir, { branch = (d) => git(d, "symbolic-ref", "-q", "--short", "HEAD"), mode = sprintTrailerMode() } = {}) {
  const c = String(cmd);
  if (mode === "off" || !/\bgit\b[^|;&\n]*\bcommit\b/.test(c) || !/(\s-[a-zA-Z]*m\b|\s--message\b)/.test(c)) return null;
  const br = branch(commandDir(c, dir)) || ""; if (!/^wip\//.test(br)) return null;
  if (/^\s*Sprint:\s*[A-Za-z][A-Za-z0-9]*(-[A-Za-z0-9]+)+/im.test(c)) return null;
  const subj = (/(?:-m|--message)[ =]+(?:"([^"\n]*)|'([^'\n]*)|(\S+))/.exec(c) || []).slice(1).find(Boolean) || "";
  if (SPRINT_EXEMPT_SUBJECT.test(subj) || /\s--amend\b/.test(c) && /--no-edit/.test(c)) return null;
  const msg = `R88: this commit on ${br} has no "Sprint: <ROW-ID>" trailer. Add the line (the row from afx-start.sh --row, or afx-sprint.sh start <ROW-ID> --branch ${br}); afx-commit.sh adds it for you.`;
  return mode === "block" ? { block: msg } : { warn: `${msg} Warn mode now; it blocks after ${process.env.AFX_SPRINT_GRACE_UNTIL || "2026-12-06"} (flag: ~/.afx/sprint-trailer-mode, AFX_SPRINT_TRAILER=off|warn|block).` };
}
// Stop hook (R88): list the session repo's stale sprint rows (In progress, no commit on the branch for 2 h), at most every 10 minutes. Never blocks, fails open.
function sprintStaleNote(root) {
  try {
    const stamp = afxHome("sprint-stop.ts", "", { home: HOME });
    try { if (Date.now() - Number(readFileSync(stamp, "utf8")) < 600000) return ""; } catch { /* first run */ }
    mkdirSync(dirname(stamp), { recursive: true }); writeFileSync(stamp, String(Date.now()));
    const tool = join(HUB || root, "scripts", "afx-guard", "afx-sprint.mjs");
    if (!existsSync(tool) || !root) return "";
    return execFileSync(process.execPath, [tool, "status", "--stale", "2h", "--brief", "--repos", basename(root)], { encoding: "utf8", timeout: 12000, stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch { return ""; }
}

// Prod freeze (lifecycle control G4, R84 g). Inline copy of the engine's read (afx-freeze-state.mjs): this hook is installed alone, with no sibling imports.
// Returns the freeze record when prod-db is frozen (an unreadable file fails closed), else null.
export function prodFreeze(env = process.env, now = Date.now()) {
  const file = env.AFX_FREEZE_FILE || join(env.AFX_STATE_DIR || afxHome("state", "", { home: HOME }), "freeze.json");
  if (!existsSync(file)) return null;
  let j; try { j = JSON.parse(readFileSync(file, "utf8")); } catch { return { file, until: "unknown", reason: "freeze file unreadable" }; }
  const t = Date.parse(j.until);
  if (!Number.isFinite(t)) return { file, until: String(j.until), reason: "freeze file has no valid until" };
  if (t <= now) return null;
  if (Array.isArray(j.scope) && !j.scope.includes("prod-db")) return null;
  return { file, until: j.until, reason: j.reason || "" };
}

export function checkBash(cmd, dir = cwd) {
  { const stc = sprintTrailerCheck(cmd, dir); sprintWarn = stc?.warn || ""; if (stc?.block) return { block: stc.block }; }
  const c = stripMessageArgs(stripDataHeredocs(cmd)).replace(/\\\n/g, " ");
  // R18: only the owner grants model approvals (their typed prompt or a `!` command, neither of
  // which is a tool call). No AFX_OWNER_OK escape: an agent must never approve its own model.
  // 2026-11-16: only WRITES are blocked (redirect, tee, sed -i, cp, mv, rm, ... targeting the file, or running afx-approve-model); read-only
  // `cat`/`grep`/`ls` on either name is allowed so agents can see which models are approved. No escape for writes.
  if (approvalsWrite(c)) return { block:"R18: model approvals are the owner's to grant: ask them to type `approve-model <model> <N>d|standing <reason>` in the prompt" };
  // The guards protect themselves (2026-10-08): the installed hook scripts, the approval ledgers and
  // the peer controls are written only by the owner (afx-install-claude-hooks.sh or a `!` command,
  // neither of which is a tool call). An agent overwrote the installed guard with a plain `cp`
  // twice that day and nothing stopped it. No AFX_OWNER_OK escape, same as model approvals.
  const g = guardWrite(c);
  if (g) return { block: g };
  // R19: spend approvals are the owner's, like model approvals; then the spend check itself (no AFX_OWNER_OK escape either).
  if (/spend-approvals\.txt|afx-approve-spend/.test(c)) return { block: "R19: the spend approval file is the owner's (used only in the opt-in strict mode); it is not written by tool calls" };
  const sp = spendCheck(c, dir);
  if (sp) {
    const conf = readSpendConf();
    const lvl = usageLevel(readUsage(), conf, nowSeconds());
    if (lvl.level === "pause" && !c.includes("[claude-ok]")) return { block: `R19: weekly usage is ${lvl.pct}%, past the owner's pause line (${conf.deny}%), so model calls from the shell wait until the window resets or the owner asks for this run (then add [claude-ok] to the command). Nothing needs typing to keep other work going.` };
    const lp = loopCheck(c, dir, defaultSpendIo, conf.loopMax);
    if (lp?.loopBlock) return { block: lp.loopBlock };
    if (sp.block && spendMode() === "block") return { block: sp.block };
    const what = sp.block ? "UNBOUNDED (recorded, not blocked)" : sp.note;
    const extra = `${lp?.loop ? ` loop=${lp.loop}${lp.declared ? " (declared)" : ""}` : ""} usage=${lvl.pct ?? "?"}%${lvl.level === "prefer-haiku" ? " prefer-haiku" : ""}`;
    log(join(READINESS, "SPEND.log"), `${stamp()} ${what}${extra} :: ${cwd} :: ${String(c).slice(0, 160).replace(/\s+/g, " ")}`);
  }
  const ov = c.match(/^\s*AFX_OWNER_OK=("[^"]+"|'[^']+')/);
  if (ov) {
    const words = ov[1].slice(1, -1);
    return ownerSaid(words) ? { override: true }
      : { block: `AFX_OWNER_OK must quote words the owner actually typed in the last 24h ("${words.slice(0, 60)}" isn't in the owner prompt log). Ask the owner in chat` };
  }
  if (/afx-remote-ops(\.sh)?\b/.test(c) && /(^|\s)--prod\b/.test(c)) {
    const fz = prodFreeze();
    if (fz) return { block: `prod freeze: the prod database is frozen until ${fz.until} (${fz.reason}). Flag file: ${fz.file}. afx-remote-ops --prod is refused while it is on; lift it with afx-freeze.sh clear (owner or the session that set it)` };
  }
  const PROT = "(owner-prompts\\.log|model-approvals\\.txt|spend-approvals\\.txt|replit-ops-ledger\\.jsonl|prod-approvals)";
  if (new RegExp(`>>?\\s*["']?\\S*${PROT}|\\btee\\s+(-a\\s+)?["']?\\S*${PROT}|\\b(sed\\s+-i\\S*|rm|mv|cp|truncate|ln|install|chmod|chown|chflags|touch|sponge|rsync|ex|ed|vi|vim|nano)\\b[^|;&]*${PROT}|\\bdd\\b[^|;&]*\\bof=\\S*${PROT}|\\b(python3?|node|perl|ruby|php|osascript|awk|gawk)\\b[\\s\\S]*${PROT}`).test(c)) {
    return { block: "the owner prompt log and model approvals are written only by the owner's own prompts" };
  }
  // Commands that only run on a remote host are judged there, not here.
  // Remote-dispatched commands are judged on the remote host, so the heavy-work block must not
  // fire on them. Allow benign prefixes before the dispatcher — a `cd <dir> &&` or leading env
  // assignments — so a gate run from a subdirectory (e.g. `cd artifacts/x &&
  // ../../scripts/afx-guard/afx-remote-gate.sh HUB b 'tsc'`) is still recognised. A real local
  // command before it (e.g. `pnpm install && afx-remote-gate.sh …`) is NOT a benign prefix and
  // still blocks, because `pnpm install` is local heavy work.
  const remoteOnly = /^\s*((?:cd\s+(?:"[^"]*"|'[^']*'|\S+)\s*&&\s*|[A-Za-z_]\w*=(?:"[^"]*"|'[^']*'|\S*)\s+)*)(ssh|\S*afx-remote-gate\.sh)\b/.test(c) || isRemoteGateOnly(c, dir);
  // Ad-hoc ssh to a Replit workspace: read-only probes are fine; anything that writes, runs code or touches
  // git state must go through afx-remote-ops.sh / afx-remote-gate.sh (ledger, locks, dry-run, masking).
  const adhocSsh = /(^|[;&|]\s*|&&\s*)(\S*\/)?ssh\b[^\n]*?(replit\.dev|\.ssh\/replit)/m.test(c);
  if (adhocSsh && !allowlistedProbe(c)) {
    const w = adhocSshWrite(c);
    if (w) return { block: `ad-hoc ssh to a Replit workspace may not ${w}. Use scripts/afx-guard/afx-remote-ops.sh <venture> <verb> (status|sync|install|migrate-plan|migrate-apply|test|restart|health|logs|align-main; mutating verbs are dry-run until --apply) afx-remote-ops.sh <venture> probe <name> for a named read-only probe (list: registry/remote-probes.txt), or afx-remote-gate.sh for gates. See docs/REPLIT_SSH_OPS.md` };
  }
  const rules = [
    [/\bgit\b[^|;&]*\bpush\b[^|;&]*(\s--force(-with-lease)?\b|\s-f\b|\s\+\S+)/, "force-push needs the owner's explicit OK (push a new branch instead)"],
    [/\bgit\b[^|;&]*\breset\b[^|;&]*--hard\b/, "git reset --hard needs the owner's explicit OK (it discards work)"],
    [/\bgit\b[^|;&]*\bclean\b[^|;&]*\s-\w*f/, "git clean -f needs the owner's explicit OK (it deletes untracked work)"],
    [/\bgit\b[^|;&]*\b(checkout|restore)\b[^|;&]*\s(--\s+)?\.(\s|$)/, "git checkout/restore of '.' needs the owner's explicit OK (it discards all local changes). To clear generated churn from a leftover worktree whose commits are on GitHub, run `scripts/afx-guard/afx-land.sh --cleanup --discard-churn`: it saves a patch first and refuses real work"],
    [/(^|[;&|(]\s*)(sudo\s+)?(pkill|killall)\b[^|;&]*\bafx-/, "pkill/killall by an afx-* name matches EVERY session's land, gate and ops processes on this machine (2026-11-03: it killed other sessions' lands, board #166/#170). Stop only your own process: `pgrep -f '<your worktree path>'`, then `kill <that pid>`; better, let your land finish or fix forward on the branch"],
    [/\bafx-land\.sh\b[^|;&]*\s--no-ratchet\b/, "afx-land.sh --no-ratchet skips the ratchet that keeps main green (CORE 'Keep main green': never --no-ratchet). Drop the flag; on this Mac use AFX_LAND_ROW_REMOTE=1 bash <hub>/scripts/afx-guard/afx-land.sh. A command copied from a handoff is still checked (2026-11-13: a handoff carried this flag)"],
    [/\bgit\b[^|;&]*\bstash\s+(drop|clear)\b/, "git stash drop/clear needs the owner's explicit OK (other sessions share the stash stack)"],
    [/\bgit\s+(-C\s+("[^"]+"|\S+)\s+)?(gc|prune)\b/, "git gc/prune needs the owner's explicit OK"],
    // 2026-11-17 (owner: "the guards are our own doing and are failing us by slowing down the process"): cloning a repo of the owner's own GitHub org is routine
    // (afx-sync-clones does it, the registry lists the repos), so it needs no OK. Any other clone source, and every `git init`, still does.
    [/\bgit\s+init\b|\bgit\s+clone\b(?!(\s+-\S+)*\s+["']?https:\/\/github\.com\/afx-group\/[\w.-]+)/, "git clone of a repo outside the afx-group org, and git init, need the owner's explicit OK (one clone per repo, in _clones)"],
    // Ported 2026-10-20 from the Lenovo's legacy per-machine guard hook (retired into this guard, which has
    // the AFX_OWNER_OK path that one lacked). Its `git worktree prune` block is not ported: hub cleanup prints and runs it.
    [/\bgit\b[^|;&]*\bpush\b[^|;&]*\s(\S*:(refs\/heads\/)?(main|master)|(main|master))(\s|$)/, "main changes only through a PR landed with afx-land.sh, never a direct push"],
    [/\bgit\b[^|;&]*\badd\s+(-A|--all|\.)(\s|$)/, "stage explicit paths, never `git add -A` / `git add .` (sibling worktrees and archives get committed)"],
    [/--no-verify\b/, "never skip hooks (--no-verify)"],
    [/\bgit\b[^|;&]*\badd\b[^|;&]*(^|\s|\/)\.env(?:\.(?!(?:example|sample|template)(?:\s|$))\w+)?(\s|$)/, "never stage a .env file (template files .env.example, .env.sample and .env.template are allowed)"],
    [/\brm\s+(-\w*r\w*f|-\w*f\w*r|-r\s+-f|-f\s+-r)\b[^|;&]*(_clones|\.claude\/worktrees|\s~\/?(\s|$)|\s\$HOME\/?(\s|$))/, "never rm -rf a clone/worktree/projects-root path: prove it's on GitHub, then move it to the Trash"],
    ...(PROJECTS_ROOT_RE ? [[PROJECTS_ROOT_RE, "never rm -rf a clone/worktree/projects-root path: prove it's on GitHub, then move it to the Trash"]] : []),
    // Only match the keyword at a COMMAND position — statement start, after ;&|, after a path
    // separator (scripts/gate.sh, ./verify.sh), or after a runner (pnpm/npm/yarn/npx/make/bash/sh/
    // node [run]) — so an incidental keyword in a branch name or flag (e.g. `-b remote-gate-x`, a
    // path like `foo-test-bar`) followed by an unrelated `&& echo OK` is NOT a false positive.
    [/(?:^|[;&|/]\s*|\b(?:pnpm|npm|yarn|npx|make|bash|sh|node)(?:\s+run)?\s+)(test|tests|typecheck|tsc|build|verify|gate|lint|jest|vitest)\b[^|;]*&&\s*echo\s+["']?(OK|PASS(ED)?|SUCCESS|GREEN)/i, "don't mask exit codes with `&& echo PASSED`; print the real exit code (echo \"exit=$?\")"],
    // Push-output masking (sync-guard a): block only patterns that truly SWALLOW a push failure
    // — `|| true` / `|| :` (force exit 0), and a bare `2>/dev/null` / `&>/dev/null` /
    // `>/dev/null 2>&1` NOT followed by an outcome check. A redirection followed by `&&`/`||`
    // (e.g. `2>/dev/null && echo PUSHED || echo FAILED`, afx-preserve-all's pattern) surfaces the
    // outcome and is allowed, as are `|| echo "push=$?"` (our recommended pattern) and `| tail`.
    // The Stop hook backstops any push failure regardless (unpushed commits are flagged).
    [/\bgit\s+push\b[^;&\n]*(\|\|\s*(true(?![a-z])|:)|(2>\s*\/dev\/null|&>\s*\/dev\/null|>\s*\/dev\/null\s+2>&1)(?!\s*(&&|\|\|)))/, "don't silently swallow a git push failure (|| true, || :, or a bare 2>/dev/null / &>/dev/null / >/dev/null 2>&1 with no outcome check): the branch is lost. Surface it — `git push … || echo \"push=$?\"` or `… && echo PUSHED || echo FAILED` are both fine."],
  ];
  { const rse = rulesetEditBlock(c); if (rse) return { block: rse }; }
  if (!remoteOnly || adhocSsh) {
    const brd = branchDeleteBlock(c, dir); if (brd) return { block: brd };
    for (const [re, why] of rules) if (re.test(c)) { if (/rm -rf a clone\/worktree/.test(why) && rmBuildOnly(c)) continue; return { block: why }; }
    { const rr = riskyRecursiveRm(c); if (rr) return { block: rr }; }
    const pm = projectPm(commandDir(c, dir));
    for (const m of Object.keys(PM_INSTALL)) {
      if (m !== pm && PM_INSTALL[m].test(c)) return { block: `this project uses ${pm} only (${m} creates duplicate caches and lockfiles)${pm === "pnpm" ? "; AFX is pnpm-only" : ""}` };
    }
    const del = projectsRecursiveDelete(c);
    if (del) return { block: del };
    const wt = c.match(/\bgit\b[^|;&]*\bworktree\s+add\s+(?:-[bB]\s+\S+\s+|--?[a-zA-Z-]+\s+)*("[^"]+"|\S+)/);
    if (wt) {
      // Resolve "$VAR"/${VAR} from an assignment earlier in the same command (reported by
      // reported by a peer session: `WT=…/.claude/worktrees/x; git worktree add "$WT"` was wrongly blocked).
      // A variable we can't see is allowed: the sweep's fragment audit catches stray worktrees.
      let path = wt[1].replace(/^["']|["']$/g, "");
      const v = path.match(/^\$\{?(\w+)\}?(.*)$/);
      if (v) {
        const assign = c.match(new RegExp(`(?:^|[\\s;&])${v[1]}=("[^"]*"|'[^']*'|[^\\s;&|]+)`));
        path = assign ? assign[1].replace(/^["']|["']$/g, "") + v[2] : null;
      }
      if (path !== null && !/\.claude\/worktrees\//.test(path) && !/[\\/]_wt[\\/][^\\/]+$/.test(path)) return { block: "extra checkouts are made only by `scripts/afx-guard/afx-start.sh <topic>` (the single clone is the default place to work; one extra checkout under <clones root>/_wt/<repo>-<topic> only for destructive work or a clone another agent holds). Do not create one by hand" };
    }
  }
  // Heavy local work: preflight + freeze (R17). Remote gates are exempt.
  const heavy = /(^|[;&|]\s*|\s)(pnpm\s+(install|i|add|(run\s+)?(typecheck|build|test))\b|tsc\b(?!\s+--version)|xcodebuild\b|pod\s+install\b|(npx\s+)?expo\s+(export|prebuild|run:ios|run:android)\b|eas\s+build\b)/;
  const pmName = projectPm(commandDir(c, dir));
  const heavyRe = pmName === "pnpm" ? heavy : new RegExp(heavy.source.replace("pnpm\\s+", `(?:pnpm|${pmName})\\s+`));
  if ((!remoteOnly || heavyAfterGate(c, heavyRe, dir)) && heavyRe.test(stripReadOnlySegments(c))) {
    // Per-machine policy (~/.claude/hooks/afx-guard/machine.conf, written by afx-new-mac-setup.sh):
    //   heavy_local=ship-only  (default on macOS: the 8 GB Mac is reserved for Xcode ships)
    //   heavy_local=preflight  (e.g. the 64 GB MacBook Pro: allowed when afx-preflight.sh passes)
    //   heavy_local=none       (retired from builds: always blocked; remote gates still allowed)
    const isMac = (process.env.AFX_OS || process.platform) === "darwin";
    let heavyPolicy = process.env.AFX_HEAVY_LOCAL || "";
    if (!heavyPolicy) { try { heavyPolicy = readFileSync(join(GUARD_DIR, "machine.conf"), "utf8").match(/^heavy_local=(\S+)/m)?.[1] || ""; } catch {} }
    if (!heavyPolicy) heavyPolicy = isMac ? "ship-only" : "preflight";
    // Slot-wrapped = the SAME command acquires a gate slot (afx_gate_acquire, or afx-gate-run.sh). Slots bound the
    // concurrency (afx-capacity.sh slots: RAM/CPU derived, 10 on the 64 GB Mac), so a wrapped job may pass preflight at a higher load average.
    // 2026-11-08 landing policy: afx-land.sh runs its own local gate and main-gates row inside the gate-slot lock (afx-gate-run.sh), so a command that
    // launches it is slot-wrapped; and a typecheck/test typed inside a worktree whose agent HOLDS a gate slot right now is bounded by that slot too.
    // Neither is told to wait on a remote queue when only the load average is high (disk and swap failures still block).
    const slotWrapped = /afx_gate_acquire|afx-gate-run\.sh|afx-land\.sh/.test(c) || slotHeldHere(dir);
    //   heavy_local=none        retired from builds: always blocked (remote gates still allowed)
    //   heavy_local=ship-only   (default on a Mac with no machine.conf: the 8 GB Mac is for Xcode ships)
    //   heavy_local=preflight   allowed when afx-preflight.sh passes; slot-wrapped jobs get the raised load ceiling
    //   heavy_local=slots       as preflight, but heavy work MUST be slot-wrapped (the M1 Max / 64 GB MacBook Pro)
    if (heavyPolicy === "none") {
      return { block: "this machine is retired from builds (machine.conf heavy_local=none): run installs/typecheck/builds on the primary Mac or on Replit via afx-remote-gate.sh" };
    }
    if (heavyPolicy === "slots" && !slotWrapped) {
      return { block: "heavy local work must hold a gate slot (max 3 at once): run it as `scripts/afx-guard/afx-gate-run.sh <REPO> <label> -- <command>` or `source scripts/afx-guard/afx-gate-slots.sh; afx_gate_acquire <REPO> <label> || exit 97; <ONE install or tsc/test>; afx_gate_release` in ONE bash invocation" };
    }
    if (heavyPolicy === "ship-only" && !existsSync(FREEZE_FILE)) {
      // AGENT_RULES "Where to work": the 8 GB Mac is reserved for Xcode ships. Ship owners
      // declare `afx-freeze.sh on "<ship>" <repo>`, which allows heavy work in that repo only.
      return { block: "the Mac is reserved for iOS ships: run installs/typecheck/builds on Replit via afx-remote-gate.sh. A ship owner declares `afx-freeze.sh on \"<ship>\" <repo>` to build locally; a Mac with 64 GB can set heavy_local=slots in machine.conf" };
    }
    if (existsSync(FREEZE_FILE)) {
      const f = readFileSync(FREEZE_FILE, "utf8");
      const allowed = (f.match(/^allow:\s*(.+)$/m)?.[1] || "").split(/[,\s]+/).filter(Boolean);
      const here = resolve(dir);
      if (!allowed.some((a) => here.includes(`/_clones/${a}`))) {
        return { block: `heavy local work is frozen (${FREEZE_FILE}): ${(f.match(/^reason:\s*(.+)$/m)?.[1] || "see file")}. Run it on Replit via afx-remote-gate.sh, or wait for the freeze owner to lift it` };
      }
    }
    const pre = join(GUARD_DIR, "afx-preflight.sh");
    if (existsSync(pre)) {
      // Slot-wrapped work gets at least 40 (a floor): the owner's machine.conf `max_load=` still applies when it is higher.
      const preArgs = slotWrapped ? (process.env.AFX_GATE_MAX_LOAD ? ["--max-load", process.env.AFX_GATE_MAX_LOAD] : ["--min-max-load", "40"]) : [];
      try { execFileSync("bash", [pre, ...preArgs], { stdio: "ignore", timeout: 20000 }); }
      catch { return { block: "afx-preflight.sh says the machine is busy or short on disk. Do not retry in a loop. Either wrap the command in a gate slot, which queues heavy jobs one at a time and allows a higher load: `scripts/afx-guard/afx-gate-run.sh <repo> <label> -- <command>` (afx-land.sh already does this for its gate), or run it on Replit with afx-remote-gate.sh, or wait" }; }
    }
  }
  return {};
}


// Named read-only probes (registry/remote-probes.txt; installed as remote-probes.txt next to this hook). `name | command`, exact match.
export function parseProbes(text) {
  const out = new Map();
  for (const line of String(text || "").split("\n")) {
    const t = line.trim(); if (!t || t.startsWith("#")) continue;
    const i = t.indexOf("|"); if (i < 1) continue;
    const name = t.slice(0, i).trim(), cmd = t.slice(i + 1).trim().replace(/\s+/g, " ");
    // {PATH} lines are filled only by afx-remote-ops.sh `probe <name> --path P` (validated there); a literal ad-hoc ssh of them is never allowlisted.
    // Database probes (psql, e.g. pg-columns) are verb-only too: they run through `afx-remote-ops.sh <venture> probe <name>` under the
    // per-host lock, the ledger and masked output, never as an ad-hoc ssh.
    // Lines with a $ (dev-domain, http-get, the DB probes: the repl expands it) and any {TOKEN} line are verb-only too.
    if (/^[a-z0-9-]+$/.test(name) && cmd && !/\{[A-Z]+\}/.test(cmd) && !cmd.includes("$") && !/\bpsql\b/.test(cmd)) out.set(name, cmd);
  }
  return out;
}
function readProbesFile() {
  for (const f of [join(GUARD_DIR, "remote-probes.txt"), join(GUARD_DIR, "..", "registry", "remote-probes.txt")]) { try { return readFileSync(f, "utf8"); } catch {} }
  return "";
}
// True only when the WHOLE command is `ssh [-i key] [-o opt] <host> '<one allowlisted probe command>'`: nothing before, nothing chained after.
// A double-quoted command containing $ or a backtick is refused (the local shell would expand it before the repl sees it).
export function allowlistedProbe(c, probesText) {
  const probes = new Set(parseProbes(probesText ?? readProbesFile()).values());
  if (!probes.size) return false;
  const m = String(c).trim().match(/^(?:\S*\/)?ssh((?:\s+(?:-[io]\s+\S+|-[A-Za-z]))*)\s+([^\s'"-]\S*)\s+(?:'([^'\n]*)'|"([^"\n$`\\]*)")\s*(?:2>&1)?$/);
  if (!m) return false;
  if (!/replit\.dev|\.ssh\/replit/.test(m[1] + " " + m[2])) return false;
  return probes.has((m[3] ?? m[4]).trim().replace(/\s+/g, " "));
}

// What an ad-hoc `ssh <replit>` command is trying to do that only the sanctioned tools may do. Returns a short
// description or null for a read-only probe. Deliberately blunt: a false positive costs one switch to afx-remote-ops.
export function adhocSshWrite(c) {
  const after = c.replace(/^[\s\S]*?\bssh\b/, "");
  const tests = [
    [/(^|[^&0-9])>>?\s*(?!\/dev\/null|&)[~$\w\/."'-]/, "redirect output into a file"],
    [/\b(rm|mv|cp|tee|touch|mkdir|rmdir|chmod|chown|truncate|ln|dd|kill|pkill|killall|install)\s/, "run a file-changing or process command"],
    [/\bsed\s+-i/, "edit files in place"],
    [/\bgit\s+(-C\s+\S+\s+)?(pull|merge|reset|checkout|switch|commit|push|clean|stash|rebase|add|apply|am|cherry-pick|restore|rm|mv|worktree|branch\s+-[dDmM]|config)\b/, "change git state"],
    [/\b(pnpm|npm|npx|yarn|drizzle-kit|psql|pg_dump|wget)\s|\bcurl\s+[^|;]*-X|\b(bash|sh)\s+-c\b/, "run code, a package manager or a database client"],
    [/(^|[;&|'"(]\s*)(node|tsx|python3?)\s/, "run code"],
    [/\b(DROP|TRUNCATE|DELETE\s+FROM|INSERT\s+INTO|UPDATE\s+\w+\s+SET|ALTER\s+TABLE|CREATE\s+TABLE)\b/i, "run SQL"],
  ];
  for (const [re, what] of tests) if (re.test(after)) return what;
  return null;
}

// Heredoc bodies fed to data consumers (python/node/cat/tee/…) are file content or code for
// another interpreter, not shell commands: don't pattern-match docs that *mention* a rule.
// Heredocs fed to a shell (bash/sh/zsh/ssh) are kept and checked.
export function stripDataHeredocs(cmd) {
  return cmd.replace(/(\b(\S+)[^\n]*?<<-?\s*(['"]?)(\w+)\3[^\n]*\n)([\s\S]*?\n)\4(?=\s|$)/g, (m, head, prog, _q, tag) =>
    /^(bash|sh|zsh|ssh|eval|source)$/.test(prog.split("/").pop()) ? m : `${head}${tag}`);
}

// Message/body arguments are prose, not commands: a commit message saying "fix tsc errors"
// must not trip the heavy-work rule (reported by a coordinator session, 2026-09-28).
export function stripMessageArgs(cmd) {
  return cmd.replace(/(\s(?:-m|--message|--body|--title|--notes|--description|--subject)(?:\s+|=))("(?:[^"\\]|\\.)*"|'[^']*'|\$\(cat <<[\s\S]*?\)\s*"?)/g, '$1""');
}

// ── Owner prompt log (verified overrides) ───────────────────────────────────
const norm = (t) => String(t || "").toLowerCase().replace(/\s+/g, " ").trim();
export function ownerSaidIn(logText, words, now = Date.now()) {
  const w = norm(words);
  if (w.length < 3) return false;
  return String(logText || "").split("\n").some((l) => {
    const m = l.match(/^(\d{4}-\d{2}-\d{2}T[\d:.]+Z)\t(.*)$/);
    return m && now - Date.parse(m[1]) < 24 * 3600e3 && norm(m[2].replace(/\\n/g, " ")).includes(w);
  });
}
function ownerSaid(words) { try { return ownerSaidIn(readFileSync(OWNER_LOG, "utf8"), words); } catch { return false; } }
// Only the owner's typed prompts: cross-session messages, task notifications and system
// reminders arrive wrapped in <tags> and must never count as owner approval. This is owner decision D5 (2026-11-19) at the hook: a message from
// another Claude session is never the owner's approval by itself; a relayed decision counts only through the peer-envelope path
// (afx-peer-limit.mjs validate-incoming: verbatim quote + session + time + owner-decisions ledger entry), and never for the D5 never-list.
// Pasted text (2026-11-13): Claude Code wraps whatever the owner pastes in <pasted_content id=..>..</pasted_content id=..>.
// A prompt that was ONLY a paste started with "<" and was dropped, so AFX_OWNER_OK could never quote the owner's own brief.
// Rule, matching the harness: typed words outside the paste blocks are the owner's words; when nothing was typed, the paste
// itself is the owner's request. A paste never stands in for typed words in a mixed prompt (it may quote other people).
const PASTE_RE = /<pasted_content\b[^>]*>([\s\S]*?)<\/pasted_content\b[^>]*>/g;
export function ownerPromptText(p) {
  if (!p) return "";
  const s = String(p);
  if (!/^\s*<pasted_content\b/.test(s)) return /^\s*</.test(s) ? "" : s.replace(PASTE_RE, " ").trim();
  const typed = s.replace(PASTE_RE, " ").trim();
  if (typed) return /^\s*</.test(typed) ? "" : typed;
  return [...s.matchAll(PASTE_RE)].map((m) => m[1].trim()).join("\n").trim();
}
export function isOwnerPrompt(p) { return !!ownerPromptText(p); }
// Conversational owner approval (docs/OWNER_APPROVAL.md): next to each logged line the hook writes a sidecar entry
// `<line number>\t<session id>\t<typed|paste>\t<sha256 of the line>` into owner-prompts.log.idx. A paste-only prompt (the owner's
// request, but pasted text) is kind=paste and can never be quoted in an owner stamp. Revocation: typing exactly "revoke approvals"
// appends a timestamp to owner-prompts.log.revoked; receivers reject any stamp whose owner words are not newer than it.
export function promptKind(p) { return /^\s*<pasted_content\b/.test(String(p || "")) && !String(p).replace(PASTE_RE, " ").trim() ? "paste" : "typed"; }
export function isRevokePrompt(p) { return /^\s*revoke approvals\s*[.!]?\s*$/i.test(ownerPromptText(p)) && promptKind(p) === "typed"; }
function logOwnerPrompt(p, sid) {
  const t = ownerPromptText(p);
  if (!t) return 0;
  try {
    let n = 1; try { n = readFileSync(OWNER_LOG, "utf8").split("\n").length; } catch {}
    const line = `${new Date().toISOString()}\t${t.slice(0, 4000).replace(/\n/g, "\\n")}`;
    appendFileSync(OWNER_LOG, line + "\n", { mode: 0o600 });
    appendFileSync(OWNER_LOG + ".idx", `${n}\t${String(sid || "-").replace(/\s/g, "")}\t${promptKind(p)}\t${createHash("sha256").update(line).digest("hex")}\n`, { mode: 0o600 });
    if (isRevokePrompt(p)) appendFileSync(OWNER_LOG + ".revoked", `${new Date().toISOString()}\trevoke approvals\n`, { mode: 0o600 });
    return n;
  } catch { return 0; }
}
// Answering owner questions in chat (docs/OWNER_APPROVAL.md): a line `q-<N> yes|no|approve|approved|reject` or `answer q-<N> yes|no|"text"` in what the owner
// TYPED is recorded in the owner-decisions ledger by this hook (shared writer afx-owner-record.mjs), exactly as a terminal answer would be. Only the
// UserPromptSubmit event reaches here, so the model's text, tool results and peer messages can never trigger it. Optional module: if it is not installed
// next to this file nothing is recorded (fail closed for approvals).
async function recordChatAnswers(prompt, sid, logLine) {
  try {
    if (!/\bq-\d/i.test(String(prompt || ""))) return "";
    const { answerFromPrompt } = await import("./afx-owner-record.mjs");
    const r = answerFromPrompt({ prompt, kind: promptKind(prompt), session: sid, logLine });
    const extra = [];
    if (r.recorded.length) {   // share each recorded answer with the owner's other machines (signed with this machine's key); optional
      try { const xm = await import("./afx-owner-xmachine.mjs"); for (const x of r.recorded) { const p = xm.publishAnswer(x); if (p && p.ok) extra.push(`${x.qid} shared as ${p.machine}:${p.seq}`); else if (p && p.error) extra.push(`${x.qid} not shared: ${p.error}`); } } catch { /* not installed */ }
    }
    return r.messages.length ? `AFX owner answer: ${r.messages.concat(extra).join("; ")}` : "";
  } catch { return ""; }
}

// ── One destination per machine (owner's top concern) ───────────────────────
// afx-where-am-i.sh already BLOCKS writes outside the destination on every session/subagent.
// This is the detective half: a second AFX tree can already exist (created before the hooks, by
// the Replit Agent, or mid-move) and where-am-i never sees it. The background sweep is TCC-blind
// from ~/Downloads, but a session hook runs with the user's own disk access, so this catches it on
// EVERY session start, every machine. Cheap: shallow find over known spots, short timeout.
export function findStrayDestinations(clones = CLONES) {
  const canon = resolve(dirname(clones)); // the one projects root
  const spots = ["Downloads", "Desktop", "Documents", "Development", "Developer", "code", "Code", "Projects", "projects", "src", "dev", "work", "repos"]
    .map((d) => join(HOME, d)).concat(["/tmp", "/private/tmp"]);
  const found = new Set();
  for (const spot of spots) {
    if (!existsSync(spot)) continue;
    let out = "";
    try { out = execFileSync("find", [spot, "-maxdepth", "4", "-type", "d", "-name", "_clones", "-not", "-path", "*/node_modules/*"], { encoding: "utf8", timeout: 4000, stdio: ["ignore", "pipe", "ignore"] }); } catch {}
    for (const line of out.split("\n")) {
      const d = line.trim(); if (!d) continue;
      if (resolve(dirname(d)) !== canon) found.add(d);
    }
  }
  return [...found];
}

// Recursive delete under ~/Projects (rm -r, Remove-Item -Recurse, rd/rmdir /s), ported from the legacy per-machine guardrd.js. Build
// output (node_modules, dist, ...) stays deletable: the owner OK'd removing regenerable folders (2026-10-20).
const SAFE_DELETE = new Set(["node_modules", "dist", "build", ".next", ".expo", ".turbo", ".cache", "coverage", "out", ".vite", ".parcel-cache", "__pycache__", ".pytest_cache", "tmp", "temp", ".tsbuildinfo"]);
// 2026-11-19: the check looks at the WHOLE command, not only the text after the delete word. `$paths = @('C:\Users\x\Projects\a', ...); foreach ($p in $paths) { Remove-Item
// -LiteralPath ('\\?\' + $p) -Recurse -Force }` named the path before the delete word and slipped through. Now: any delete word (rm -r, rmdir/rd /s, del/erase /s /f,
// Remove-Item/ri -Recurse or -Force) with ANY protected Projects path anywhere in the command text is blocked, unless every protected path names a build folder
// (node_modules, dist, ...) at or below it. The `\\?\` long-path prefix, string concatenation ('a' + 'b'), slash direction and case do not matter.
const PROTECTED_PATH_RE = /(?:[a-z]:)?[\\/]+users[\\/]+[^\\/\s"']+[\\/]+projects\b[^\s"'),;|&]*|\/c\/users\/[^/\s"']+\/projects\b[^\s"'),;|&]*|(?:~|\$HOME|\$env:USERPROFILE|%USERPROFILE%)[\\/]+projects\b[^\s"'),;|&]*|\bprojects[\\/]+(?:allforx|_clones|archive)\b[^\s"'),;|&]*/gi;
function deleteFlagged(tool, seg) {
  switch (tool) {
    case "rm": return /\s-\w*r/i.test(seg) || /--recursive/i.test(seg);
    case "remove-item": case "ri": return /\s-(?:r|re|rec|recu|recur|recurs|recurse|fo|for|forc|force)\b/i.test(seg);
    case "del": case "erase": return /\s\/[sf]\b/i.test(seg) || /\s-(?:r\w*|fo\w*)\b/i.test(seg);
    default: return /\s\/s\b/i.test(seg); // rmdir, rd
  }
}
// 2026-12-02 (HUB-1202-GUARD-BUILD-DELETE): the generic `rm -rf ... _clones` rules contradicted the build-folder allowance above; rmBuildOnly() reconciles them.
// find/xargs rm stay blocked on purpose (the target list is not literal).
// FAIL CLOSED (reviewer REQUEST-CHANGES 2026-12-02): every statement must be exactly `cd <validated target>` (at most one) or a plain `rm` (no path prefix, no quotes, no
// env/sudo/command prefix) with only -r/-R/-f flags. ANY other statement (another program, /bin/rm, \rm, "rm", bash -c, find, mv, trash ...) returns false and the
// old rules apply unchanged. Each rm target must END in a SAFE_DELETE segment (trailing slash removed) with at least <clone>/<build> below the clones root, or be exactly
// <clones root>/.caches/node-modules/<name> or <clones root>/.caches/pnpm-store. Paths: absolute, ~/ or $HOME/ only, [A-Za-z0-9._@+/-] only, no . or .. segments.
// A relative target is accepted only after the single validated cd (under the clones root, not itself a build folder).
const PATH_CHARS = /^[A-Za-z0-9._@+\/-]+$/;
function cleanSegs(a) {
  if (/^\$HOME(?=\/)/.test(a)) a = HOME + a.slice(5); else if (/^~(?=\/)/.test(a)) a = HOME + a.slice(1);
  a = a.replace(/\\/g, "/");
  if (!PATH_CHARS.test(a)) return null;
  const segs = a.split("/").filter(Boolean);
  if (!segs.length || segs.some((s) => s === "." || s === "..")) return null;
  return { abs: a.startsWith("/"), segs };
}
function clonesRel(segs) {   // segments below the clones root, or null when outside it
  const q = "/" + segs.join("/");
  const root = CLONES.replace(/\\/g, "/").replace(/\/+$/, "");
  if (q === root) return [];
  if (q.startsWith(root + "/")) return q.slice(root.length + 1).split("/");
  const i = q.indexOf("/_clones");
  if (i >= 0 && (q.length === i + 8 || q[i + 8] === "/")) return q.slice(i + 9).split("/").filter(Boolean);
  return null;
}
const isBuildSeg = (s) => SAFE_DELETE.has(String(s).toLowerCase());
function validCdTarget(t) {
  const c = cleanSegs(t); if (!c || !c.abs) return null;
  const rel = clonesRel(c.segs); if (!rel) return null;
  if (rel.length && isBuildSeg(rel[rel.length - 1])) return null;
  return rel;
}
function validRmTarget(arg, cdRel) {
  arg = arg.replace(/^(["'])(.*)\1$/, "$2");   // one matching pair around the whole path
  const c = cleanSegs(arg); if (!c) return false;
  if (c.abs) {
    const rel = clonesRel(c.segs); if (!rel) return false;
    if (rel.length === 2 && rel[0] === ".caches" && rel[1] === "pnpm-store") return true;
    if (rel.length === 3 && rel[0] === ".caches" && rel[1] === "node-modules" && /^[A-Za-z0-9._-]+$/.test(rel[2])) return true;
    return rel.length >= 2 && isBuildSeg(rel[rel.length - 1]);
  }
  if (!cdRel) return false;
  const all = cdRel.concat(c.segs);
  return all.length >= 2 && isBuildSeg(all[all.length - 1]);
}
const STRIP_REDIR = /\d*>&\d+|\d*>>?\s*\/dev\/null|&>\s*\/dev\/null/g;
export function rmBuildOnly(c) {
  const n = String(c).replace(STRIP_REDIR, " ");
  let sawRm = false, cdRel = null, cds = 0;
  for (const raw of n.split(/[;&|\n]+/)) {
    const st = raw.trim(); if (!st) continue;
    const toks = st.split(/\s+/);
    if (toks[0] === "cd") {
      if (toks.length !== 2 || ++cds > 1) return false;
      cdRel = validCdTarget(toks[1]); if (!cdRel) return false;
      continue;
    }
    if (toks[0] !== "rm") return false;
    sawRm = true;
    const args = [];
    for (const t of toks.slice(1)) { if (t === "--") continue; if (/^-[rRf]+$/.test(t)) continue; if (t[0] === "-") return false; args.push(t); }
    if (!args.length || !args.every((a) => validRmTarget(a, cdRel))) return false;
  }
  return sawRm;
}
// Shapes the older rules never looked at (closed 2026-12-02): recursive rm with a .. segment, command substitution or ~user in a target, or a relative target after a cd
// whose directory is not a validated clones-root path (cd / && rm -rf tmp, cd ~ && rm -rf build).
export function riskyRecursiveRm(c) {
  const n = String(c).replace(STRIP_REDIR, " ");
  let cdOk = null;
  for (const raw of n.split(/[;&|\n]+/)) {
    const toks = raw.trim().split(/\s+/);
    if (toks[0] === "cd") { cdOk = toks.length === 2 && !!validCdTarget(toks[1]); continue; }
    if (toks[0] !== "rm" || !toks.slice(1).some((t) => /^-\w*[rR]/.test(t) || t === "--recursive")) continue;
    for (const t of toks.slice(1)) {
      if (t[0] === "-") continue;
      const a = t.replace(/["']/g, "");
      if (/`|\$\(/.test(a) || /(^|\/)\.\.(\/|$)/.test(a) || /^~[^/]/.test(a)) return "recursive rm with a .. segment, command substitution or ~user path is blocked: name the exact build folder by absolute path";
      if (cdOk === false && !/^([\/~$]|[A-Za-z]:)/.test(a)) return "recursive rm of a relative path after a cd that is not a clones-root directory is blocked: cd into the clone, or use an absolute path to the build folder";
    }
  }
  return null;
}

export function projectsRecursiveDelete(c) {
  const n = String(c).replace(/\\\\\?\\/g, "").replace(/\/\/\?\//g, "").replace(/(["'])\s*\+\s*(["'])/g, ""); // drop the \\?\ prefix, join 'a' + 'b'
  let flagged = false;
  for (const m of n.matchAll(/(?:^|[\s;&|(){}])(rm|rmdir|rd|del|erase|Remove-Item|ri)(?=\s)([^;&|\n}]*)/gi)) {
    if (deleteFlagged(m[1].toLowerCase(), " " + m[2])) { flagged = true; break; }
  }
  if (!flagged) return null;
  const paths = n.match(PROTECTED_PATH_RE);
  if (!paths) return null;
  const buildPath = (pth) => { const after = pth.replace(/^.*?projects/i, "").split(/[\\/]+/).filter(Boolean); const last = after[after.length - 1], parent = (after[after.length - 2] || "").toLowerCase(); return after.length >= 2 && !after.includes("..") && SAFE_DELETE.has((last || "").toLowerCase()) && !["allforx", "_clones", "_docs", "archive"].includes(parent); };
  if (paths.every(buildPath) || rmBuildOnly(n)) return null;
  return "nothing under ~/Projects is deleted by an agent: first prove it is on GitHub (every branch pushed, nothing unique) or rebuildable, then move it to the OS Trash / Recycle Bin and add a DELETED row to ~/.afx/set-aside/MANIFEST.tsv (never a Projects/Archive folder; unique work goes to a wip/ branch first); build folders such as node_modules and dist are allowed";
}

// ── SessionStart briefing (stdout becomes session context) ───────────────────
// Token-efficiency rollout 2026-10-23: capped at BRIEFING_MAX chars. Only actionable alerts are listed; everything else (fleet roster, branch
// debt, sweep counts, tips) is a pointer, because this text is re-read on every turn of the session. Full detail: `afx brief`.
export const BRIEFING_MAX = 600;
function briefing() {
  const alerts = [];
  const rd = (f) => { try { return readFileSync(f, "utf8"); } catch { return ""; } };
  const conf = rd(join(GUARD_DIR, "machine.conf"));
  const fz = rd(FREEZE_FILE);
  if (fz) alerts.push(`FREEZE ON: ${fz.match(/^reason:\s*(.+)$/m)?.[1]} (allow: ${fz.match(/^allow:\s*(.+)$/m)?.[1]}).`);
  const gi = rd(join(GUARD_DIR, "git-integrity")).trim();
  if (/^BAD/.test(gi)) alerts.push(`GIT INTEGRITY BAD (${gi.slice(4, 80)}): no gc/prune/repack.`);
  const st = rd(join(GUARD_DIR, "sweep-status")).trim();
  if (/^BLIND/.test(st)) alerts.push(`SWEEP ${st.slice(0, 60)}.`);
  else if (!st) alerts.push("Sweep status unknown.");
  try {
    const mh = rd(join(READINESS, "MAIN_HEALTH.tsv")).split("\n").filter(Boolean).map((l) => l.split("\t"));
    const red = mh.filter(([, repo, sha, rc]) => rc !== "0" && (git(join(CLONES, repo), "rev-parse", "origin/main") || "").startsWith(sha));
    if (red.length) alerts.push(`MAIN RED in ${red.map(([, repo]) => repo).join(", ")}: only --fixes-main lands.`);
  } catch {}
  try { const stray = findStrayDestinations(); if (stray.length) alerts.push(`FRAGMENTATION: stray AFX tree ${stray.slice(0, 2).join(", ")}; do not work in it.`); } catch {}
  const appr = rd(APPROVALS).split("\n").filter(Boolean);
  const active = [...new Set(appr.map((l) => l.split(/\s+/)[0]).filter((m) => m && m !== "revoke"))].filter((m) => approvalState(appr.join("\n"), m));
  if (active.length) alerts.push(`Owner-approved models beyond haiku/sonnet: ${active.join(", ")}.`);
  const head = `AFX ${conf.match(/^machine=(.+)$/m)?.[1] || "unknown"}: ${alerts.length ? alerts.join(" ") : "no alerts."}`;
  const tail = "Haiku for mechanical work, sonnet for judgement. Done = merged, branch deleted, worktree removed. A hook block is the rule working: ask the owner. Detail: `afx brief`, hub docs/AFX_SESSION_QUICKSTART.md.";
  const out = `${head}\n${tail}`;
  return out.length <= BRIEFING_MAX ? out : `${head.slice(0, BRIEFING_MAX - tail.length - 5)}...\n${tail}`;
}

// ── Agent (R18) ─────────────────────────────────────────────────────────────
export function checkAgent(t) {
  if (t.subagent_type === "fork") {
    return approved("fork") ? {} : { block: "R18: a fork inherits the parent's model (above Sonnet). Use a haiku/sonnet agent, or get the owner's approval (model-approvals.txt)" };
  }
  const m = (t.model || "").toLowerCase();
  if (!m) return { block: "R18: this Agent call has no `model`. Set `model: \"haiku\"` (the default; use `sonnet` only when haiku is not enough) and call again." };
  if (m === "haiku" || m === "sonnet") return {};
  return approved(m) ? { use: m } : { block: `R18: model '${m}' needs the owner's explicit approval first. The owner types \`approve-model ${m} 3d <reason>\` (or \`standing\`) in the prompt, or runs \`! ~/.claude/hooks/afx-guard/afx-approve-model.sh ${m} 3d "<reason>"\`` };
}

// ── Model approvals (R18) ───────────────────────────────────────────────────
// model-approvals.txt, one line each, read in order (a later line overrides an earlier one):
//   <model> <YYYY-MM-DD> [until=<YYYY-MM-DD>|until=standing] owner: <reason>   approve
//   revoke <model> <YYYY-MM-DD> owner: <reason>                                revoke
// A line with no until= is valid on its date only (the original format).
// Only the owner writes this file: via the UserPromptSubmit hook (their own typed prompt)
// or afx-approve-model.sh run with `!`. Tool calls that touch it are blocked below.
const today = () => new Date().toISOString().slice(0, 10);
export function approvalState(text, what, day = today()) {
  let ok = false;
  for (const raw of (text || "").split("\n")) {
    const l = raw.trim();
    if (l.startsWith(`revoke ${what} `)) { ok = false; continue; }
    if (!l.startsWith(what + " ")) continue;
    const date = l.split(/\s+/)[1] || "";
    const until = (l.match(/\buntil=(\S+)/) || [])[1];
    if (until === "standing") ok = true;
    else if (until && /^\d{4}-\d{2}-\d{2}$/.test(until)) ok = date <= day && day <= until;
    else ok = date === day;
  }
  return ok;
}
function approved(what) {
  try { return approvalState(readFileSync(APPROVALS, "utf8"), what); } catch { return false; }
}
// Parses the owner's prompt: `approve-model <model> [<N>d|standing] [reason…]` or
// `revoke-model <model> [reason…]`, only at the very start of the prompt (a leading `/` is
// allowed). Cross-session messages and task notifications start with `<`, so they never match.
export function parseApprovalPrompt(prompt, day = today()) {
  const m = String(prompt || "").match(/^\/?(approve-model|revoke-model)\s+([a-z0-9.-]+)(?:\s+(\d{1,3}d|standing))?\s*([\s\S]*)$/i);
  if (!m) return null;
  const [, verb, model, span, reason] = m;
  const why = (reason || "").trim().split("\n")[0].slice(0, 200) || "(no reason given)";
  const mod = model.toLowerCase();
  if (verb.toLowerCase() === "revoke-model") return { line: `revoke ${mod} ${day} owner: ${why}`, msg: `revoked ${mod}` };
  let until = "";
  if (span && span.toLowerCase() === "standing") until = " until=standing";
  else if (span) {
    const d = new Date(`${day}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + Math.max(1, parseInt(span, 10)) - 1);
    until = ` until=${d.toISOString().slice(0, 10)}`;
  }
  return { line: `${mod} ${day}${until} owner: ${why}`, msg: `approved ${mod}${until ? ` (${until.trim()})` : " (today only)"}` };
}


// ── Prod migration approvals (afx-remote-ops.sh migrate-apply --prod) ───────────────────────────────────────
// The owner types `approve-prod <venture|all> [<N>h|standing] <reason>` at the very start of a prompt; the
// UserPromptSubmit hook (owner prompts only, never a tool call) writes a 0600 token file that
// afx-remote-ops.sh validates (venture, expiry, directory). Time-boxed tokens are consumed on use; `standing`
// tokens persist until the owner types `revoke-prod <venture>`. Tool calls that touch the directory are blocked.
// Plain words (owner 2026-11-11: "I should never have to type such a technical thing ... I am vibe coding and conversational"):
// a short owner prompt that clearly approves a production migration for exactly ONE named venture mints the same 2h single-use token.
// Needs all of: an approval phrase, "prod"/"production", a migration word, one venture; never a question, a negation, a pasted block,
// or peer/tool text. `all` and `standing` stay typed-only (they are the broad forms).
// Venture name patterns come from afx-prod-ventures.json (tenant data, private tier), looked up next to this file first (an installed copy),
// then in the hub checkout (scripts/afx-guard/claude-hooks/). A public (core-only) copy has no file and no AFX tenant preset beside it: plain-words
// approval is then off by design and only the typed forms work, silently. A PRIVATE copy (afx-config.afx.json present, or AFX_PRIVATE_TIER=1) that
// lacks the file prints one warning line instead of failing silently. AFX_PUBLIC_TIER=1 forces the quiet public behaviour.
export function loadProdVentures({ dir = dirname(fileURLToPath(import.meta.url)), hub = HUB, exists = existsSync, read = (f) => readFileSync(f, "utf8"), env = process.env } = {}) {
  const cands = [join(dir, "afx-prod-ventures.json"), join(hub, "scripts", "afx-guard", "claude-hooks", "afx-prod-ventures.json")];
  const isPrivate = env.AFX_PUBLIC_TIER !== "1" && (env.AFX_PRIVATE_TIER === "1" || exists(join(dir, "afx-config.afx.json")) || exists(join(hub, "scripts", "afx-guard", "afx-config.afx.json")));
  for (const f of cands) {
    if (!exists(f)) continue;
    try {
      const d = JSON.parse(read(f));
      return { ventures: Object.fromEntries(Object.entries(d.ventures || {}).map(([k, v]) => [k, new RegExp(v, "i")])), source: f, warn: null };
    } catch (e) { return { ventures: {}, source: f, warn: `afx-prod-ventures.json unreadable (${f}): plain-words prod approval disabled` }; }
  }
  return { ventures: {}, source: null, warn: isPrivate ? "afx-prod-ventures.json missing: plain-words prod approval disabled" : null };
}
let PROD_VENTURES = null, PROD_WARNED = false;
export function parsePlainProdApproval(prompt, now = Date.now()) {
  const t = String(prompt || "").trim();
  if (!t || t.length > 400 || /<cross-session-message|<system-reminder|<pasted_content/i.test(t)) return null;
  if (/\?/.test(t) || /\b(don'?t|do not|not yet|never|wait|hold off|hold on|stop|cancel|revoke|no)\b/i.test(t)) return null;
  if (!/\b(approve[ds]?|go ahead|go for it|do it|ship it|run it|yes|yep|green light|you may|proceed)\b/i.test(t)) return null;
  if (!/\bprod(uction)?\b/i.test(t) || !/\b(migrat\w*|schema|database|db|neon)\b/i.test(t)) return null;
  PROD_VENTURES ??= loadProdVentures();
  if (PROD_VENTURES.warn && !PROD_WARNED) { PROD_WARNED = true; process.stderr.write(PROD_VENTURES.warn + "\n"); }
  const PLAIN_PROD_VENTURES = PROD_VENTURES.ventures;
  const hits = Object.keys(PLAIN_PROD_VENTURES).filter((k) => PLAIN_PROD_VENTURES[k].test(t));
  if (hits.length !== 1) return null;
  const venture = hits[0];
  return { venture, expires: String(Math.floor(now / 1000) + 2 * 3600), why: `plain words: ${t.slice(0, 160)}`, msg: `approved prod migrations for ${venture} (2h, single use, in plain words)` };
}
export function parseProdApprovalPrompt(prompt, now = Date.now()) {
  const m = String(prompt || "").match(/^\/?(approve-prod|revoke-prod)\s+([A-Za-z0-9._-]+)(?:\s+(\d{1,3}h|standing))?\s*([\s\S]*)$/i);
  if (!m) return parsePlainProdApproval(prompt, now);
  const [, verb, venture, span, reason] = m;
  const why = (reason || "").trim().split("\n")[0].slice(0, 200) || "(no reason given)";
  if (verb.toLowerCase() === "revoke-prod") return { revoke: venture, msg: `revoked prod approvals for ${venture}` };
  const hours = span && /h$/i.test(span) ? parseInt(span, 10) : 2;
  const expires = span && /standing/i.test(span) ? "standing" : String(Math.floor(now / 1000) + hours * 3600);
  return { venture, expires, why, msg: `approved prod migrations for ${venture} (${expires === "standing" ? "standing" : hours + "h, single use"})` };
}

// ── Shared contract lanes (RM-010) ─────────────────────────────────────────
// Files listed in registry/contract-paths.txt (e.g. contracts/health-housing-signals.v1.schema.json) are agreed between repos, so two
// sessions must not edit one at once. First edit auto-claims it (afx-claim.sh path, 4 h); a second live session is refused with the holder named.
// Fail open on anything unexpected (no manifest, no claim script, claim error): a claim is coordination, never a blocker of last resort.
export function globToRe(g) {
  let r = "";
  for (let i = 0; i < g.length; i++) {
    const ch = g[i];
    if (ch === "*" && g[i + 1] === "*") { i++; if (g[i + 1] === "/") { i++; r += "(?:.*/)?"; } else r += ".*"; }
    else if (ch === "*") r += "[^/]*";
    else if (ch === "?") r += "[^/]";
    else if (ch === "[") { const j = g.indexOf("]", i); if (j > i) { r += g.slice(i, j + 1); i = j; } else r += "\\["; }
    else r += ch.replace(/[.+^${}()|\\]/g, "\\$&");
  }
  return new RegExp(`^${r}$`);
}
export function loadContractGlobs(file = process.env.AFX_CONTRACT_PATHS || join(HUB, "scripts", "afx-guard", "registry", "contract-paths.txt")) {
  try { return readFileSync(file, "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#")); } catch { return []; }
}
export function isContractPath(rel, globs = loadContractGlobs()) { return globs.some((g) => globToRe(g).test(rel)); }
// Path of `file` inside the repo `top` (both as git prints them: forward slashes), or "". On Windows the drive letter and folder case may differ
// between realpath and git, and either side may carry backslashes, so compare slash-normalised and case-insensitively there.
export function relUnder(file, top, platform = process.platform) {
  const n = (x) => String(x || "").replace(/\\/g, "/").replace(/\/+$/, "");
  const f = n(file), t = n(top); if (!f || !t) return "";
  const win = platform === "win32"; const pre = t + "/";
  return (win ? f.toLowerCase().startsWith(pre.toLowerCase()) : f.startsWith(pre)) ? f.slice(pre.length) : "";
}
export function contractClaimCheck(file, { sessionId = "", globs = loadContractGlobs(), claimScript = process.env.AFX_CLAIM_SCRIPT || join(HUB, "scripts", "afx-guard", "afx-claim.sh"), run = null, platform = process.platform } = {}) {
  let f = String(file || "").replace(/\\/g, "/");
  if (!f || !globs.length) return null;
  try { f = join(realpathSync.native(dirname(f)), basename(f)).replace(/\\/g, "/"); } catch { /* new folder: keep the given path */ }   // /var vs /private/var on macOS; .native also expands Windows 8.3 short names like git does; join gives backslashes there
  const dir = dirname(f);
  const top = git(dir, "rev-parse", "--show-toplevel");
  if (!top) return null;
  const rel = relUnder(f, top, platform);
  if (!rel || !isContractPath(rel, globs)) return null;
  const common = git(dir, "rev-parse", "--path-format=absolute", "--git-common-dir");
  const repo = basename(common ? dirname(common) : top);
  if (!run && !existsSync(claimScript)) return null;
  const doRun = run || ((args) => {
    try { execFileSync("bash", [claimScript, ...args], { cwd: dir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 20000, env: { ...process.env, ...(sessionId ? { CLAUDE_CODE_SESSION_ID: sessionId } : {}) } }); return { status: 0, out: "" }; }
    catch (e) { return { status: typeof e.status === "number" ? e.status : -1, out: String(e.stderr || "") }; }
  });
  const r = doRun(["path", repo, rel, "--ttl-h", "4"]);
  if (r.status !== 1) return null;
  const holder = (String(r.out).match(/claimed by [^\n]*/) || ["claimed by another live session"])[0];
  return `${rel} is a shared cross-repo contract (${repo}) and is ${holder}. Do not edit it in parallel: ask the holder on the board (bash scripts/afx-guard/afx-board.sh post all "contract ${rel}" "need to edit ${rel}, please release or hand over"), or wait for their release (afx-claim.sh release ${repo} path:${rel}). Claims expire after 4 h. Once free, your next edit claims it automatically; to claim now: bash scripts/afx-guard/afx-claim.sh path ${repo} ${rel}`;
}

// ── Write/Edit content ──────────────────────────────────────────────────────
export function checkContent(path, text) {
  if (/owner-prompts\.log(\.[\w-]+)?$/.test(path || "")) return { block: "the owner prompt log is written only by the owner's own prompts" };
  if (/(replit-ops-ledger\.jsonl|\/prod-approvals\/)/.test(path || "")) return { block: "the Replit ops ledger and prod approvals are written only by afx-remote-ops.sh and the owner's own prompts" };
  if (/model-approvals\.txt$/.test(path || "")) return { block: "R18: model approvals are the owner's to grant (approve-model in the prompt), never written by a tool call" };
  if (/spend-approvals\.txt$/.test(path || "")) return { block: "R19: spend approvals are the owner's to grant (approve-spend in the prompt), never written by a tool call" };
  if (!text || /(^|\/)\.env(\.\w+)?$/.test(path || "")) return {};
  const secrets = [
    [/\bsk_live_[0-9A-Za-z]{16,}/, "Stripe live secret key"],
    [/\brk_live_[0-9A-Za-z]{16,}/, "Stripe restricted live key"],
    [/\bwhsec_[0-9A-Za-z]{20,}/, "Stripe webhook secret"],
    [/\bre_[0-9A-Za-z]{8}_[0-9A-Za-z]{16,}/, "Resend API key"],
    [/\bgh[pousr]_[0-9A-Za-z]{30,}/, "GitHub token"],
    [/\bAKIA[0-9A-Z]{16}\b/, "AWS access key"],
    [/\bsk-ant-[0-9A-Za-z_-]{20,}/, "Anthropic API key"],
    [/-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----/, "private key"],
    [/postgres(ql)?:\/\/[^:\s]+:[^@\s]{8,}@[^\s]+neon\.tech/, "Neon database URL with password"],
  ];
  for (const [re, what] of secrets) if (re.test(text)) return { block: `${what} in file content: secrets go in Replit Secrets / .env (gitignored), never in tracked files` };
  return {};
}

// ── Stop: push before ending ────────────────────────────────────────────────
// (sync-guard a) Covers BOTH a worktree and the main checkout. A worktree is flagged on any
// uncommitted or unpushed work. The main checkout (_clones/<repo>, not a worktree) is read/
// fetch-only and legitimately carries untracked worktree dirs, so it is flagged only on
// unpushed COMMITS — those are real work that gets lost, and a commit on the main checkout is
// itself off-policy (work belongs in a worktree).
// Done means merged (owner directive 2026-10-08, Operating Standard section 2). A worktree whose
// work is committed and pushed is still not finished: "merged" = its content is in origin/main
// (ancestor, or a merge would change nothing, which also covers squash and cherry-pick merges).
//   "none"     no commits beyond origin/main: nothing to merge
//   "unmerged" pushed work whose content is not in origin/main yet
//   "leftover" content is in origin/main but the branch/worktree is still here
export function doneKind(aheadOfMain, contained, remoteBranchExists = false, prMerged = false) {
  // The pull request for exactly this branch tip is merged on GitHub (a squash merge whose content main has since changed again defeats the
  // content test): the work is landed, only the cleanup is left.
  if (prMerged) return "leftover";
  // Nothing beyond main and never pushed: a fresh worktree. Nothing beyond main but the branch is
  // still on the remote: it was merged with a merge commit and never cleaned up.
  if (!aheadOfMain && contained) return remoteBranchExists ? "leftover" : "none";
  return contained ? "leftover" : "unmerged";
}
// Git on Windows (Git Bash / PowerShell) can hand back C:\\ style paths: compare and print forward slashes only.
export const normPath = (p) => String(p || "").replace(/\\/g, "/");
// The exact command that lands a pushed-but-unmerged branch. `bash` first so it runs the same in Git Bash and PowerShell. A change whose
// files are all docs may use --gate-docs-only (the same rule afx-land.sh applies); anything else needs the repo's real gate command, which
// this hook cannot know and will not invent.
export function landCommand(top, scriptPath, docsOnly) {
  const gate = docsOnly ? "--gate-docs-only" : '--gate "<the repo gate command, e.g. pnpm run typecheck:libs && pnpm run test>"';
  return `cd "${normPath(top)}" && bash "${normPath(scriptPath)}" ${gate} && bash "${normPath(scriptPath)}" --cleanup`;
}
export const isDocsOnly = (files) => files.length > 0 && files.every((f) => /(\.md$|^docs\/|\/docs\/)/.test(f));
// True when GitHub says the PR whose head is exactly `tip` is merged. Any failure (no gh, offline, not logged in) means "unknown": false.
function prMergedForTip(top, branch, tip) {
  try {
    const out = execFileSync("gh", ["pr", "list", "--head", branch, "--state", "merged", "--limit", "10", "--json", "headRefOid"], { cwd: top, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 8000 });
    return JSON.parse(out || "[]").some((p) => p.headRefOid === tip);
  } catch { return false; }
}
export function stopKind(isWorktree, isMainCheckout, ahead, dirty) {
  if (isWorktree) return (dirty || ahead) ? "worktree" : "ok";
  if (isMainCheckout) return ahead ? "main" : "ok";
  return "ok";
}
// A landing in progress (afx-land.sh writes ~/.afx/land-status/<repo>-<branch>.json, state running, with its pid) is not "pushed but NOT landed":
// the lander is on it. A record whose pid is dead (a crashed landing) does not count. Owner-approved 2026-11-12. Key = <repo>-<branch> with
// every character outside A-Za-z0-9._- turned into "_" (the same rule as afx-land.sh); repo = the clone folder name or the origin repo name.
export function landInProgress(top, branch, originUrl = "", statusDir = process.env.AFX_LAND_STATUS_DIR || join(afxHome("land-status", "", { home: HOME }))) {
  const slashTop = String(top).replace(/\\/g, "/");   // Windows: a native C:\...\repo\.claude\worktrees\x path (the hook's own paths are already posix)
  const repos = new Set([slashTop.replace(/\/\.claude\/worktrees\/.*$/, "").replace(/\/+$/, "").split("/").pop(), String(originUrl).replace(/\/+$/, "").split(/[/:]/).pop().replace(/\.git$/, "")].filter(Boolean));
  for (const repo of repos) {
    try {
      const rec = JSON.parse(readFileSync(join(statusDir, `${repo}-${branch}`.replace(/[^A-Za-z0-9._-]/g, "_") + ".json"), "utf8"));
      if (rec.state !== "running") continue;
      if (Number.isInteger(rec.pid)) { try { process.kill(rec.pid, 0); } catch (e) { if (e.code !== "EPERM") continue; } }
      return rec;
    } catch {}
  }
  return null;
}
// R84 G8 (owner 2026-11-29): pushed work enters the PR queue. When the clone sits on a PUSHED wip/ branch with commits beyond origin/main whose first
// unique commit is older than 2 h and no open PR has that head, open ONE draft PR, at most once per branch (stamp under the afx home state folder,
// resolved inline: this hook is installed alone, so no sibling import). Silent and fail-open: offline, no gh, any gh error, or a wrong branch means
// do nothing; it never blocks the stop. Never on main/master/staging. Test seam: AFX_DRAFT_PR_MIN_AGE_S (default 7200).
export function draftPrStampPath(top, branch, home = process.env.AFX_HOME_ROOT || join(HOME, ".afx")) {
  const key = `${basename(String(top).replace(/\\/g, "/"))}-${branch}`.replace(/[^A-Za-z0-9._-]/g, "_");
  return join(home, "state", "draft-pr", `${key}.stamp`);
}
export function maybeDraftPr(top, branch, ghBin = "gh") {
  try {
    if (!/^wip\//.test(branch || "") || /^(main|master|staging)$/.test(branch)) return "skip-branch";
    const stamp = draftPrStampPath(top, branch);
    if (existsSync(stamp)) return "skip-stamped";
    if (!(git(top, "ls-remote", "origin", `refs/heads/${branch}`) || "").trim()) return "skip-not-pushed";
    if (!Number(git(top, "rev-list", "--count", "origin/main..HEAD") || 0)) return "skip-no-commits";
    const first = Number((git(top, "log", "origin/main..HEAD", "--reverse", "--format=%ct") || "").split("\n")[0]);
    const minAge = Number(process.env.AFX_DRAFT_PR_MIN_AGE_S || 7200);
    if (!first || Date.now() / 1000 - first < minAge) return "skip-young";
    const run = (args) => execFileSync(ghBin, args, { cwd: top, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 8000 });
    const open = JSON.parse(run(["pr", "list", "--head", branch, "--state", "open", "--json", "number"]) || "[]");
    const mark = () => { mkdirSync(dirname(stamp), { recursive: true }); writeFileSync(stamp, new Date().toISOString() + "\n"); };
    if (open.length) { mark(); return "skip-has-pr"; }
    run(["pr", "create", "--draft", "--head", branch, "--title", `wip: ${branch}`, "--body", "auto-opened, R84 G8: pushed work enters the PR queue. Land it with afx-finish.sh or retire the branch (R71)."]);
    mark(); return "created";
  } catch { return "skip-error"; }
}
function checkStop() {
  if (input.stop_hook_active) return {};
  const gitStop = checkStopGit();
  if (gitStop.block) return gitStop;
  // Report-structure checks (afx-stop-checks.mjs): modular, warn-first, fail-open.
  const root = normPath(git(cwd, "rev-parse", "--show-toplevel")) || "";
  const stale = sprintStaleNote(root); if (stale) process.stdout.write(JSON.stringify({ systemMessage: `AFX R88: stale sprint rows for this repo (close or restamp them: afx-sprint.sh status)\n${stale}` }) + "\n");
  return stopReportChecks(input, root);
}
function checkStopGit() {
  const top = normPath(git(cwd, "rev-parse", "--show-toplevel"));
  if (!top) return {};
  const isWorktree = top.includes("/.claude/worktrees/");
  const isMainCheckout = !isWorktree && /\/_clones\/[^/]+$/.test(top);
  if (!isWorktree && !isMainCheckout) return {};
  let ahead = Number(git(top, "rev-list", "--count", "HEAD", "--not", "--remotes") || 0);
  if (ahead) {
    // A clone that only tracks main (remote.origin.fetch = +refs/heads/main:...) never updates
    // refs/remotes/origin/<branch>, so a pushed branch looks unpushed. Ask the remote itself.
    const cur = git(top, "rev-parse", "--abbrev-ref", "HEAD");
    const remoteSha = cur && cur !== "HEAD" ? (git(top, "ls-remote", "origin", `refs/heads/${cur}`) || "").split(/\s+/)[0] : "";
    if (remoteSha && remoteSha === git(top, "rev-parse", "HEAD")) ahead = 0;
  }
  if (!ahead) { const cb = git(top, "rev-parse", "--abbrev-ref", "HEAD"); if (cb && cb !== "HEAD") maybeDraftPr(top, cb); }   // R84 G8: silent, fail-open
  // Only scan the working tree for a worktree; the main checkout legitimately holds untracked
  // worktree dirs, so dirty there is noise — it is flagged on unpushed commits alone.
  const dirty = isWorktree ? (git(top, "status", "--porcelain") || "").split("\n").filter(Boolean).length : 0;
  const kind = stopKind(isWorktree, isMainCheckout, ahead, dirty);
  if (kind === "main") {
    const branch = git(top, "rev-parse", "--abbrev-ref", "HEAD") || "?";
    return { block: `main checkout has ${ahead} unpushed commit(s) on ${branch}: push them to a branch (push it, then land it with afx-finish.sh; the clone is the place to work in the single-clone model), then end.` };
  }
  if (kind === "worktree") return { block: `worktree has ${dirty} uncommitted file(s), ${ahead} unpushed commit(s): commit and push the branch (or say why not), then end.` };
  if (isWorktree) {
    // Fresh view of main; if the network or the merge test fails, stay silent rather than guess.
    git(top, "fetch", "-q", "origin", "main");
    const mainSha = git(top, "rev-parse", "--verify", "-q", "FETCH_HEAD") || git(top, "rev-parse", "--verify", "-q", "origin/main");
    const mainTree = mainSha && git(top, "rev-parse", `${mainSha}^{tree}`);
    const merged = mainSha && (git(top, "merge-tree", "--write-tree", mainSha, "HEAD") || "").split("\n")[0];
    const aheadOfMain = mainSha ? Number(git(top, "rev-list", "--count", `${mainSha}..HEAD`) || 0) : 0;
    if (mainTree && merged && /^[0-9a-f]{40,64}$/.test(merged)) {
      const branch = git(top, "rev-parse", "--abbrev-ref", "HEAD") || "?";
      const onRemote = branch !== "HEAD" && !!(git(top, "ls-remote", "origin", `refs/heads/${branch}`) || "").trim();
      let done = doneKind(aheadOfMain, merged === mainTree, onRemote);
      if (done === "unmerged") { const tip = git(top, "rev-parse", "HEAD"); if (tip && prMergedForTip(top, branch, tip)) done = doneKind(aheadOfMain, merged === mainTree, onRemote, true); }
      if (done === "unmerged") {
        const lip = landInProgress(top, branch, git(top, "remote", "get-url", "origin") || "");
        if (lip) return {};   // a landing is running for this branch (land-status record, live pid): not "pushed but NOT landed"
        const files = (git(top, "diff", "--name-only", `${mainSha}...HEAD`) || "").split("\n").filter(Boolean).map(normPath);
        const own = join(top, "scripts/afx-guard/afx-land.sh");
        const script = existsSync(own) ? own : join(HUB, "scripts/afx-guard/afx-land.sh");
        return { block: `branch ${branch} is pushed but NOT landed (${aheadOfMain} commit(s) not in origin/main, no merged PR). Land it: \`${landCommand(top, script, isDocsOnly(files))}\` or name who merges and by when.` };
      }
      if (done === "leftover") return { block: `branch ${branch} is already landed: remove it with \`cd \"${top}\" && bash scripts/afx-guard/afx-land.sh --cleanup\` (on Windows \"Permission denied\" = a program holds the folder: close it, retry; never rm -rf).` };
    }
  }
  return {};
}

// ── SubagentStop: token ledger ──────────────────────────────────────────────
// Row shape (the reader afx-token-kpis.sh depends on it; do not change field order):
//   | YYYY-MM-DD HH:MM | repo | auto:<agentId> | <model|?> | <tokens|unknown> | <note> |
// Two writer bugs made ~94% of rows "? | unknown" (1257 of 1334 on 2026-10-02) or undercounted:
//  1. The transcript was read from agent_transcript_path only, once, with the error swallowed;
//     when that path was missing/not yet flushed the row carried no number at all. Now: try the
//     given path, then the path derived from transcript_path + agent_id, then a bounded retry.
//  2. The harness streams each API message as several transcript lines that share one message id
//     (the first has no output_tokens yet). The old dedupe kept the FIRST line, so output tokens
//     were dropped. Now the LAST line per message id wins.
// A row that still cannot be measured says WHY in its note (reason=...), so "unknown" is never silent.
export function sumTranscript(text) {
  const byId = new Map();
  let n = 0;
  for (const line of String(text).split("\n")) {
    if (!line) continue;
    let j; try { j = JSON.parse(line); } catch { continue; }
    const m = j?.message; if (!m?.usage) continue;
    byId.set(m.id || j.uuid || `line${n++}`, { model: m.model, u: m.usage });
  }
  let tokens = 0, cacheRead = 0, model = "?";
  for (const { model: mo, u } of byId.values()) {
    if (mo && mo !== "<synthetic>") model = mo;
    // Matches the harness's subagent_tokens: input + output + cache writes. Cache reads listed apart.
    tokens += (u.input_tokens || 0) + (u.output_tokens || 0) + (u.cache_creation_input_tokens || 0);
    cacheRead += u.cache_read_input_tokens || 0;
  }
  return { tokens, cacheRead, model, messages: byId.size };
}
export function transcriptCandidates(inp) {
  const c = [];
  if (inp.agent_transcript_path) c.push(inp.agent_transcript_path);
  const id = inp.agent_id;
  const tp = inp.transcript_path;
  if (id && tp) c.push(join(String(tp).replace(/\.jsonl$/, ""), "subagents", `agent-${id}.jsonl`));
  if (!id && tp) c.push(tp);
  return c;
}
function sleepMs(ms) { try { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms); } catch {} }
function ledger() {
  let r = null, reason = "no-transcript-path";
  const cands = transcriptCandidates(input);
  for (let attempt = 0; attempt < 3 && !(r && r.tokens); attempt++) {
    if (attempt) sleepMs(300);
    for (const p of cands) {
      reason = "transcript-missing";
      try {
        const x = sumTranscript(readFileSync(p, "utf8"));
        if (x.messages) { r = x; break; }
        reason = "no-usage-lines";
      } catch { /* try the next candidate */ }
    }
  }
  const { tokens, cacheRead, model } = r || { tokens: 0, cacheRead: 0, model: "?" };
  const repo = (git(cwd, "rev-parse", "--show-toplevel") || cwd).split("/_clones/")[1]?.split("/")[0] || "-";
  const note = tokens ? `SubagentStop hook (cache reads ${cacheRead})` : `SubagentStop hook (cache reads 0; reason=${reason})`;
  log(join(READINESS, "TOKEN_LEDGER.md"), `| ${stamp()} | ${repo} | auto:${input.agent_id || input.agent_type || "subagent"} | ${model} | ${tokens || "unknown"} | ${note} |`);
  if (tokens > 750000) process.stderr.write(`⚠️ TOKEN FLAG: subagent used ${(tokens / 1e6).toFixed(2)}M tokens\n`);
}

// ── dispatch ────────────────────────────────────────────────────────────────
if (IS_MAIN) {
  let r = {};
  if (event === "PreToolUse" && isShellTool(tool)) {
    r = checkBash(ti.command || "");
    if (!r.block) { const sb = scratchCopyBash(ti.command || ""); if (sb) r = { block: sb }; }
    if (r.override) { log(join(READINESS, "OVERRIDES.log"), `${stamp()} ${cwd} :: ${String(ti.command).slice(0, 300)}`); r = {}; }
  } else if (event === "PreToolUse" && (tool === "Agent" || tool === "Task")) {
    r = checkAgent(ti);
    if (r.use) log(join(READINESS, "MODEL_USE.log"), `${stamp()} ${r.use} :: ${String(ti.description || "").slice(0, 120)} :: ${cwd}`);
  } else if (event === "SessionStart") {
    process.stdout.write(briefing() + "\n");
  } else if (event === "UserPromptSubmit") {
    const logLine = logOwnerPrompt(input.prompt, input.session_id);
    const chatAns = await recordChatAnswers(input.prompt, input.session_id, logLine);
    if (logLine && isRevokePrompt(input.prompt)) { try { const xm = await import("./afx-owner-xmachine.mjs"); xm.publishRevoke({ session: input.session_id, line: logLine }); } catch { /* optional */ } }
    if (chatAns) process.stdout.write(JSON.stringify({ systemMessage: chatAns, hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: chatAns } }) + "\n");
    const pa = parseProdApprovalPrompt(input.prompt);
    if (pa) {
      const dir = join(GUARD_DIR, "prod-approvals");
      try {
        mkdirSync(dir, { recursive: true, mode: 0o700 });
        if (pa.revoke) { for (const f of readdirSync(dir)) if (f.startsWith(pa.revoke + "-") && f.endsWith(".token")) unlinkSync(join(dir, f)); }
        else writeFileSync(join(dir, `${pa.venture}-${Date.now()}.token`), `venture=${pa.venture}\nexpires=${pa.expires}\nreason=${pa.why}\ncreated=${new Date().toISOString()}\nsource=owner-prompt\n`, { mode: 0o600 });
        log(join(READINESS, "MODEL_USE.log"), `${stamp()} owner ${pa.msg}`);
        process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: `AFX: the owner just ${pa.msg}. Pass the token with afx-remote-ops.sh <venture> migrate-apply --prod --apply --approval-token ${dir}/<file>.token (dev-first and every other safety still apply).` } }));
      } catch {}
    }
    const sa = parseSpendPrompt(input.prompt);
    if (sa) {
      log(SPEND_APPROVALS, sa.line);
      log(join(READINESS, "MODEL_USE.log"), `${stamp()} owner ${sa.msg}`);
      process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: `AFX R19: the owner just ${sa.msg}. Loops and scripts of model calls are allowed while it is valid. Still keep it small: say the run count and models up front, record each run's cost, and stop when the question is answered.` } }));
    }
    const a = parseApprovalPrompt(input.prompt);
    if (a) {
      log(APPROVALS, a.line);
      log(join(READINESS, "MODEL_USE.log"), `${stamp()} owner ${a.msg}`);
      process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: `AFX R18: the owner just ${a.msg} (model-approvals.txt line: "${a.line}"). Agents on that model are allowed while it's valid; log their token use.` } }));
    }
  } else if (event === "PreToolUse" && /^(Write|Edit|MultiEdit)$/.test(tool)) {
    const text = ti.content ?? ti.new_string ?? (Array.isArray(ti.edits) ? ti.edits.map((e) => e.new_string).join("\n") : "");
    const ge = guardEdit(ti.file_path, ti);
    const sc = scratchCopy(ti.file_path);
    const cc = ge || sc ? null : contractClaimCheck(ti.file_path, { sessionId: input.session_id || "" });
    r = ge ? { block: ge } : sc ? { block: sc } : cc ? { block: cc } : checkContent(ti.file_path, text);
  } else if (event === "PostToolUse" && /^(Write|Edit|MultiEdit)$/.test(tool)) {
    if (/(CHANGELOG|RELEASE_CLAIMS_LEDGER|release[-_]notes|WHAT_TO_TEST|testflight[-_]notes)/i.test(ti.file_path || "")) {
      process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: "AFX release-claims rule: load the afx-release-claims skill. Every changelog / What-to-Test line needs a matching RELEASE_CLAIMS_LEDGER row with E2E evidence from this session; no 'New' without a live server." } }));
    }
  } else if (event === "SubagentStop") {
    // Ledger only. Subagents share the parent's worktree: a push check here made a test
    // subagent commit the parent's files (2026-09-27). The parent's Stop check covers it.
    ledger();
  } else if (event === "Stop") {
    r = checkStop();
  }
  if (!r.block && sprintWarn) process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", additionalContext: sprintWarn } }) + "\n");
  if (r.block) block(r.block);
  process.exit(0);
}
