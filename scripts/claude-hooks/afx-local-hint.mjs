// afx-local-hint.mjs: two small token-saving hints, installed by afx-install-claude-hooks.sh. Advisory only:
// it never blocks (always exit 0), never rewrites or shrinks a tool result, and never calls a model.
// 2026-10-23 (owner): mechanical work goes to HAIKU subagents, NOT local Ollama/Aider models (their output is not good enough yet).
// The file keeps its old name so the installed hook entries do not change.
//
//   UserPromptSubmit  the prompt contains [local], [mech] or [haiku] (case-insensitive) -> a one-line context hint: route the mechanical
//                     parts to a haiku subagent (explicit model, file-based brief), with the never-haiku list.
//   PostToolUse Bash  the result is larger than ~20 KB and looks like tsc/test/build output -> a one-line reminder to run the gate through
//                     scripts/afx-guard/afx-gate-run.sh (digest on stdout). Shown once per 30 min per session (AFX_STATE_DIR/token-hooks.json).
//
// Hook JSON on stdin; additional context as JSON on stdout (same shape as afx-policy-guard.mjs).
import { readFileSync, writeFileSync, renameSync, mkdirSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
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

export const BIG_BYTES = 20 * 1024;

export const LOCAL_TAG = /\[(local|mech|haiku)\]/i;

export const PROMPT_HINT =
  "AFX mechanical work (renames, copy, docs, test pins, lint, summaries): give it to a haiku subagent (model: haiku, brief in a file, report <= 25 lines); " +
  "no local Ollama/Aider drafts. Never haiku for auth/payments/security, migrations, gate or release verdicts, or checking other agents' work. Verify its diff once.";

export const OUTPUT_HINT = "AFX: large gate output. Next time run it via scripts/afx-guard/afx-gate-run.sh <REPO> <label> -- <cmd> (digest only).";

const INTERVAL_S = Number(process.env.AFX_REMIND_INTERVAL_S) > 0 ? Number(process.env.AFX_REMIND_INTERVAL_S) : 1800;
const STATE = () => join(process.env.AFX_STATE_DIR || join(afxHome("state")), "token-hooks.json");
/** true when this hint was not shown in this session within the interval; records the show (fail open). */
function dueOnce(sid, key, nowS = Date.now() / 1000) {
  let st = {}; try { st = JSON.parse(readFileSync(STATE(), "utf8")) || {}; } catch {}
  const e = (st[sid] ||= { ts: nowS, shown: {} }); e.shown ||= {};
  if (e.shown[key] != null && nowS - e.shown[key] < INTERVAL_S) return false;
  e.shown[key] = nowS; e.ts = nowS;
  for (const k of Object.keys(st)) if (nowS - (st[k].ts || 0) > 7 * 86400) delete st[k];
  try { const f = STATE(); mkdirSync(join(f, ".."), { recursive: true }); const tmp = `${f}.${process.pid}.tmp`; writeFileSync(tmp, JSON.stringify(st) + "\n"); renameSync(tmp, f); } catch {}
  return true;
}

const LOOKS_LIKE_GATE_OUTPUT = [
  /error TS\d{4}/,
  /^\s*(#|ℹ) (tests|pass|fail) \d+/m,
  /^\s*(Test Files|Tests)\s+\d+/m,
  /ERR_PNPM_|npm ERR!|npm error /,
  /error during build|Build failed|✗ Build|vite v\d+\.\d+.* building/i,
  /^\s*not ok \d+ - /m,
  /Found \d+ errors?\./,
];

function responseText(tr) {
  if (tr == null) return "";
  if (typeof tr === "string") return tr;
  if (typeof tr === "object") {
    const parts = [tr.stdout, tr.stderr, tr.output, tr.content].filter((x) => typeof x === "string");
    if (parts.length) return parts.join("\n");
    try { return JSON.stringify(tr); } catch { return ""; }
  }
  return String(tr);
}

/** Returns the hook output object, or null when there is nothing to say. */
export function hintFor(input) {
  const ev = input?.hook_event_name || "";
  if (ev === "UserPromptSubmit") {
    const p = typeof input.prompt === "string" ? input.prompt : "";
    if (!LOCAL_TAG.test(p)) return null;
    return { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: PROMPT_HINT } };
  }
  if (ev === "PostToolUse" && input.tool_name === "Bash") {
    const cmd = String(input.tool_input?.command || "");
    // Already digested by the gate wrapper (and not forced verbose): nothing to remind.
    if (/afx-gate-run\.sh/.test(cmd) && !/AFX_GATE_VERBOSE=1/.test(cmd)) return null;
    const text = responseText(input.tool_response);
    if (Buffer.byteLength(text, "utf8") <= BIG_BYTES) return null;
    if (!LOOKS_LIKE_GATE_OUTPUT.some((re) => re.test(text))) return null;
    if (!dueOnce(String(input.session_id || "nosession"), "gate-output")) return null;
    return { hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: OUTPUT_HINT } };
  }
  return null;
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  try {
    const out = hintFor(JSON.parse(readFileSync(0, "utf8") || "{}"));
    if (out) process.stdout.write(JSON.stringify(out));
  } catch { /* advisory hook: never fail the session */ }
  process.exit(0);
}
