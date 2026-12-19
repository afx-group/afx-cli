// afx-stop-checks.mjs: modular checks on an agent's FINAL message, run by the Stop hook (afx-policy-guard.mjs checkStop).
// Why: owners kept seeing asked work deferred, skipped, minimized or altered. Phrase lints (afx-report-lint.sh) are advisory and
// easy to dodge; these checks look at structure: every BLOCKED names a class and the one action that clears it, "pre-existing"
// comes with a baseline, an agent never hands the owner a command to type, and every numbered ask has a DONE or BLOCKED line.
//
// Design rules (owner 2026-11-11: harden, but modular and evolving with workflows):
//   * Each check is one entry in CHECKS (id, why, run). Adding a check = add an entry and a key in stop-checks.json.
//   * Each check has a mode: "off" | "warn" | "block". New checks start at "warn" (logged, never blocks). Promote to "block"
//     by a reviewed PR to stop-checks.json after a clean stretch in the log. Unknown ids and unknown modes mean "off".
//   * Fail open: any error, a missing transcript, a missing ledger or a missing config means NO block. The hook never traps a turn.
//   * Kill switch: AFX_STOP_CHECKS=off. Config: repo scripts/afx-guard/stop-checks.json, overridden by ~/.afx/stop-checks.json.
//   * Request ledger (optional): ~/.afx/ledger/<session_id>.json = [{"n":1,"ask":"..."}]. Written with `ledger-add` below.
//     A Stop with a ledger present needs a `<n>. ... DONE|BLOCKED` line per item; no ledger means that check is silent.
// Source cases (Lenovo Android session, 2026-11-11): typed command handed to the owner 3 times; parked work with no blocker class;
// tasks pending for days; BLOCKED with no unblock action; "pre-existing" with no baseline.
import { existsSync, readFileSync, writeFileSync, mkdirSync, appendFileSync, statSync, openSync, readSync, closeSync, realpathSync } from "node:fs";
import { join, dirname } from "node:path";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";

const CLASS = /\b(OWNER-ONLY|EXTERNAL|TOOL-GAP)\b/;
const ACTION = /(\baction\b|unblock|clears?\b|to clear|`[^`]+`)/i;

// Each run(text, ctx) returns an array of finding strings (empty = pass).
export const CHECKS = [
  {
    id: "blocked-needs-class-and-action",
    why: "A BLOCKED line must name one of OWNER-ONLY, EXTERNAL, TOOL-GAP and the one action that clears it.",
    run(text) {
      const out = [];
      const lines = text.split("\n");
      lines.forEach((l, i) => {
        if (!/\bBLOCKED\b/.test(l)) return;
        const span = `${l}\n${lines[i + 1] || ""}`;
        if (!CLASS.test(span)) out.push(`line ${i + 1}: BLOCKED without a class (OWNER-ONLY, EXTERNAL or TOOL-GAP): ${l.trim().slice(0, 120)}`);
        else if (!ACTION.test(span)) out.push(`line ${i + 1}: BLOCKED names no action that clears it: ${l.trim().slice(0, 120)}`);
      });
      return out;
    },
  },
  {
    id: "preexisting-needs-baseline",
    why: "Say 'pre-existing' only with the baseline run quoted (origin/main result or a literal EXIT).",
    run(text) {
      const out = [];
      text.split("\n").forEach((l, i) => {
        if (/pre-?existing/i.test(l) && !/(baseline|origin\/main|\bEXIT:?\s*\d)/i.test(l)) out.push(`line ${i + 1}: "pre-existing" without a baseline: ${l.trim().slice(0, 120)}`);
      });
      return out;
    },
  },
  {
    id: "no-typed-command-for-owner",
    why: "A command the owner must type is a TOOL-GAP: fix the tool this turn. Only credentials and the Publish click are OWNER-ONLY.",
    run(text) {
      const out = [];
      text.split("\n").forEach((l, i) => {
        if (/\bOWNER-ONLY\b/.test(l)) return;
        if (/\b(please|you (?:need to|must|should|can)|owner (?:must|needs? to|should))\b[^.\n]{0,50}\b(type|run|paste|enter)\b[^\n]{0,80}`[^`]+`/i.test(l)) out.push(`line ${i + 1}: asks the owner to run a command: ${l.trim().slice(0, 120)}`);
      });
      return out;
    },
  },
  {
    id: "ledger-coverage",
    why: "With a request ledger present, every numbered ask needs a '<n>. ... DONE' or '<n>. ... BLOCKED' line in the final report.",
    run(text, ctx) {
      const items = Array.isArray(ctx.ledger) ? ctx.ledger : [];
      const out = [];
      for (const it of items) {
        const n = Number(it && it.n);
        if (!Number.isInteger(n)) continue;
        const re = new RegExp(`(^|\\n)\\s*(?:#|\\*\\*)?${n}[.):]\\s[^\\n]{0,300}?\\b(DONE|BLOCKED)\\b`);
        if (!re.test(text)) out.push(`ask ${n} has no DONE/BLOCKED line: ${String(it.ask || "").slice(0, 100)}`);
      }
      return out;
    },
  },
];

export function normalizeMode(m) { return m === "warn" || m === "block" ? m : "off"; }

export function loadModes(repoRoot, home = homedir()) {
  const modes = {};
  for (const p of [join(repoRoot || "", "scripts/afx-guard/stop-checks.json"), join(home, ".afx/stop-checks.json")]) {
    try { if (existsSync(p)) Object.assign(modes, JSON.parse(readFileSync(p, "utf8")).modes || {}); } catch { /* fail open */ }
  }
  return modes;
}

// Last assistant text from a Claude Code transcript (JSONL). Reads only the tail; returns "" when nothing usable.
export function lastAssistantText(jsonl) {
  const lines = String(jsonl).split("\n");
  for (let i = lines.length - 1; i >= 0; i--) {
    const ln = lines[i]; if (!ln) continue;
    let j; try { j = JSON.parse(ln); } catch { continue; }
    const m = j && j.message;
    if (!m || m.role !== "assistant" || !Array.isArray(m.content)) continue;
    const t = m.content.filter((b) => b && b.type === "text" && typeof b.text === "string").map((b) => b.text).join("\n");
    if (t.trim()) return t;
  }
  return "";
}

function readTail(path, max = 512 * 1024) {
  const size = statSync(path).size; const start = Math.max(0, size - max);
  const fd = openSync(path, "r"); try { const buf = Buffer.alloc(size - start); readSync(fd, buf, 0, buf.length, start); return buf.toString("utf8"); } finally { closeSync(fd); }
}

export function ledgerPath(sessionId, home = homedir()) { return join(process.env.AFX_LEDGER_DIR || join(home, ".afx/ledger"), `${String(sessionId).replace(/[^\w.-]/g, "_")}.json`); }

export function runStopChecks(text, modes, ctx = {}) {
  const warns = [], blocks = [];
  for (const c of CHECKS) {
    const mode = normalizeMode(modes[c.id]);
    if (mode === "off") continue;
    let found = [];
    try { found = c.run(text, ctx) || []; } catch { found = []; } // a broken check must never block
    for (const f of found) (mode === "block" ? blocks : warns).push({ id: c.id, why: c.why, finding: f });
  }
  return { warns, blocks };
}

// Entry for the Stop hook. Returns { block?: string }. Never throws.
export function stopReportChecks(input, repoRoot, opts = {}) {
  try {
    if (process.env.AFX_STOP_CHECKS === "off") return {};
    const tp = input && input.transcript_path; if (!tp || !existsSync(tp)) return {};
    const text = lastAssistantText(readTail(tp)); if (!text) return {};
    let ledger = null;
    try { const lp = ledgerPath(input.session_id || "", opts.home); if (input.session_id && existsSync(lp)) ledger = JSON.parse(readFileSync(lp, "utf8")); } catch { ledger = null; }
    const modes = opts.modes || loadModes(repoRoot, opts.home);
    const { warns, blocks } = runStopChecks(text, modes, { ledger });
    const log = opts.log || process.env.AFX_STOP_CHECKS_LOG || join(opts.home || homedir(), ".afx/stop-checks.log");
    if (warns.length || blocks.length) {
      try { mkdirSync(dirname(log), { recursive: true }); appendFileSync(log, [...warns.map((w) => ({ ...w, mode: "warn" })), ...blocks.map((w) => ({ ...w, mode: "block" }))].map((w) => `${new Date().toISOString()} ${w.mode} ${w.id} ${w.finding}`).join("\n") + "\n"); } catch { /* logging is best effort */ }
    }
    if (blocks.length) return { block: `AFX stop-checks: fix the final report before ending: ${blocks.slice(0, 5).map((b) => `[${b.id}] ${b.finding}`).join(" | ")}. (Why: ${blocks[0].why} Disable once with AFX_STOP_CHECKS=off only if the owner says so.)` };
  } catch { /* fail open */ }
  return {};
}

// CLI: node afx-stop-checks.mjs ledger-add <session_id> "<ask text>"   |   ledger-show <session_id>
if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  const [cmd, sid, ...rest] = process.argv.slice(2);
  if (cmd === "ledger-add" && sid && rest.length) {
    const p = ledgerPath(sid); mkdirSync(dirname(p), { recursive: true });
    let items = []; try { items = JSON.parse(readFileSync(p, "utf8")); } catch { items = []; }
    const n = items.reduce((m, i) => Math.max(m, Number(i.n) || 0), 0) + 1;
    items.push({ n, ask: rest.join(" ") }); writeFileSync(p, JSON.stringify(items, null, 2)); console.log(`ledger ${sid}: ask ${n} recorded`);
  } else if (cmd === "ledger-show" && sid) {
    try { console.log(readFileSync(ledgerPath(sid), "utf8")); } catch { console.log("[]"); }
  } else { console.error("usage: afx-stop-checks.mjs ledger-add <session_id> <ask text> | ledger-show <session_id>"); process.exit(2); }
}
