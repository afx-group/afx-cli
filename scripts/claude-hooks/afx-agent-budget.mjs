#!/usr/bin/env node
// afx-agent-budget.mjs: PreToolUse hook (matcher Agent|Task|Workflow). Token-budget guard for subagent launches.
// Reads ~/.claude/hooks/afx-guard/usage-latest.json (weeklyUsedPct, fiveHourUsedPct, capturedAt) and thresholds from
// machine.conf (budget_warn_pct=50, budget_haiku_only_pct=75, budget_deny_pct=90, budget_stale_s=7200; pool_ceiling_pct=70, pool_window_tokens, pool_default_budget_tokens).
//   >= warn      : allow, inject a ONE-LINE reminder (haiku for mechanical work, short reports) only on the first Agent call of a session or when the
//                  weekly figure enters a new 10% band (token-efficiency rollout 2026-10-23); silent otherwise
//   >= haiku-only: deny non-haiku Agent/Task and every Workflow unless the prompt contains [claude-ok]; a Sonnet Agent/Task whose prompt
//                  carries [security-review] is allowed (MAC-1124-012: security review needs judgement)
//   >= deny      : deny everything unless [claude-ok]
//   five-hour window: advisory nudge at >= 80% used (or >= 50% with <= 30 min to reset); see windowNote()
//   stale/missing usage file: warn only (never blocks). Reads, edits and bash are never matched by this hook.
// POOL GATE (overnight contract, lesson 1): every Agent/Task/Workflow launch declares a budget with the line
//   `budget: ~<N>k tokens, <M> min` (model-and-token-budget skill). The launch is DENIED when the sum of budgets already declared in
//   ~/.afx/agents/POOL.json plus this one would exceed pool_ceiling_pct (default 70) of the estimated remaining five-hour window
//   (pool.window_total_tokens, else pool_window_tokens, x (100 - fiveHourUsedPct)%). Owner use-by window (machine.conf budget_use_by_until = ISO
//   date-time or "reset" for weeklyResetsAt; budget_use_by_pool_ceiling_pct, default 90): inside it the ceiling is that higher value and the advice says
//   keep the pool full and land in-flight work near the limit. Outside it nothing changes. The weekly deny and [claude-ok] are untouched. An allowed launch writes a 10-minute reservation into POOL.json under a lock
//   (the agent's own first afx-agent-status.sh write replaces it, matched on label = the Agent `description`). No budget line: counted
//   as AFX_DEFAULT_BUDGET (500k) with a reminder. Override: [claude-ok] in the prompt (the owner-approval token this hook already honours).
//   Unlike the weekly levels this also applies at low weekly usage: it protects the shared 5-hour window. Stale usage: not enforced.
// MANUAL WEEKLY (2026-10-23): the owner reads the weekly limit in the Claude app and records it with `afx-agent-status.sh pool set-weekly <pct> <reset ISO>`
//   (~/.afx/agents/WEEKLY.json). While that week has not reset, the HIGHER of snapshot and manual figure drives the weekly levels above, and a stale
//   snapshot no longer switches enforcement off (the week only goes up, so an old manual figure is a lower bound). The five-hour pool gate is unaffected.
// OVERRIDE TOKEN: only the exact literal `[claude-ok]` (square brackets, lowercase) anywhere in the launch input counts; refusals now say so.
// Env overrides for tests: AFX_WEEKLY_FILE, AFX_USAGE_FILE, AFX_MACHINE_CONF, AFX_NOW_S, AFX_AGENTS_DIR (POOL.json lives there), AFX_DEFAULT_BUDGET.
import { readFileSync, writeFileSync, renameSync, mkdirSync, rmSync, statSync, realpathSync } from "node:fs";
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

// Emit-once state (token-efficiency rollout 2026-10-23): reminders are context the model re-reads every turn, so they are shown once per
// interval per session (AFX_REMIND_INTERVAL_S, default 1800 s). State: $AFX_STATE_DIR (default ~/.afx/state)/token-hooks.json, written only by hooks.
export const REMIND_INTERVAL_S = Number(process.env.AFX_REMIND_INTERVAL_S) > 0 ? Number(process.env.AFX_REMIND_INTERVAL_S) : 1800;
const STATE_FILE = () => join(process.env.AFX_STATE_DIR || join(afxHome("state")), "token-hooks.json");
export function loadState() { try { const s = JSON.parse(readFileSync(STATE_FILE(), "utf8")); return s && typeof s === "object" ? s : {}; } catch { return {}; } }
export function saveState(st, nowS) {
  const keep = {}; for (const [k, v] of Object.entries(st)) if (nowS - (v.ts || 0) < 7 * 86400) keep[k] = v;
  try { const f = STATE_FILE(); mkdirSync(join(f, ".."), { recursive: true }); const tmp = `${f}.${process.pid}.tmp`; writeFileSync(tmp, JSON.stringify(keep) + "\n"); renameSync(tmp, f); } catch { /* fail open */ }
}
/** true when `key` has not been shown in this session within the interval; records the show. */
export function dueOnce(st, sid, key, nowS, interval = REMIND_INTERVAL_S) {
  const e = (st[sid] ||= { ts: nowS, shown: {} }); e.ts = nowS; e.shown ||= {};
  if (e.shown[key] != null && nowS - e.shown[key] < interval) return false;
  e.shown[key] = nowS; return true;
}

const DIR = join(homedir(), ".claude/hooks/afx-guard");
const USAGE = process.env.AFX_USAGE_FILE || join(DIR, "usage-latest.json");
const CONF = process.env.AFX_MACHINE_CONF || join(DIR, "machine.conf");

export const OVERRIDE_HELP = "Owner override: [claude-ok] plus the owner's quoted words in the prompt.";

// Manual weekly figure, or null when absent/expired. { pct, resetsAtS }
export function readManualWeekly(nowS, file) {
  try {
    const w = JSON.parse(readFileSync(file, "utf8")); const r = Date.parse(w.resets_at) / 1000;
    if (typeof w.used_pct !== "number" || !(r > nowS)) return null;
    return { pct: w.used_pct, resetsAtS: r };
  } catch { return null; }
}
// The usage object decide() sees: snapshot, with the weekly figure raised to the manual one when that is higher (or the snapshot has none).
export function withManualWeekly(usage, manual) {
  if (!manual) return usage;
  if (usage && typeof usage.weeklyUsedPct === "number" && usage.weeklyUsedPct >= manual.pct) return usage;
  return { ...(usage || {}), weeklyUsedPct: manual.pct, weeklySource: "manual" };
}

export function readConf(text) {
  const num = (k, d) => { const m = text.match(new RegExp(`^${k}=(\\d+)`, "m")); return m ? Number(m[1]) : d; };
  const str = (k) => { const m = text.match(new RegExp(`^${k}=([^\r\n#]+)`, "m")); return m ? m[1].trim() : ""; };
  return { warn: num("budget_warn_pct", 50), haiku: num("budget_haiku_only_pct", 75), deny: num("budget_deny_pct", 90), staleS: num("budget_stale_s", 7200),
    // pool gate (registry CG-18): ceiling %, estimated 5-hour window size, token count assumed when a launch declares no budget line
    poolCeilingPct: num("pool_ceiling_pct", 70), poolWindowTokens: num("pool_window_tokens", 10000000), poolDefaultBudget: num("pool_default_budget_tokens", 500000),
    // owner "use-by" window (CG-18): until an ISO date-time, or "reset" = usage-latest.json weeklyResetsAt, the pool ceiling is budget_use_by_pool_ceiling_pct
    useByUntil: str("budget_use_by_until"), useByCeilingPct: num("budget_use_by_pool_ceiling_pct", 90),
    // last push before the weekly reset (owner 2026-11-24, R22): inside this many hours of weeklyResetsAt the haiku-only and deny bands are lifted.
    // 0 turns it off. The pool gate and the machine's heavy-job slots still apply.
    resetPushHours: num("budget_reset_push_hours", 2) };
}
const toS = (r) => (typeof r === "number" ? (r > 1e12 ? r / 1000 : r) : null);
// Owner use-by window: { active, untilS, pct }. Off when the key is absent, unparsable, "reset" without a known weeklyResetsAt, or already past.
export function useByWindow(conf, usage, nowS) {
  const v = conf.useByUntil || "";
  if (!v) return { active: false };
  const untilS = v.toLowerCase() === "reset" ? toS(usage && usage.weeklyResetsAt) : Date.parse(v) / 1000;
  if (!Number.isFinite(untilS) || !(untilS > nowS)) return { active: false };
  return { active: true, untilS, pct: conf.useByCeilingPct };
}

// Five-hour window nudge (advisory, never denies). Uses fiveHourUsedPct and the optional fiveHourResetsAt (epoch s or ms).
// Elapsed = 5 h - time left; nudges when the window is >= 80% used, or >= 50% used with <= 30 min left.
export function windowNote(usage, nowS) {
  const used = usage.fiveHourUsedPct;
  if (typeof used !== "number") return "";
  const r = usage.fiveHourResetsAt;
  const resetS = typeof r === "number" ? (r > 1e12 ? r / 1000 : r) : null;
  const leftMin = resetS == null ? null : Math.round((resetS - nowS) / 60);
  const hasLeft = leftMin != null && leftMin > 0 && leftMin <= 300;
  const when = hasLeft ? `, resets in ${leftMin} min (${Math.round((300 - leftMin) / 6) / 10} h elapsed)` : "";
  if (used >= 80) return `AFX 5-hour window: ${used}% used${when}. Finish cheap items and hand off; no heavy run now.`;
  if (used >= 50 && hasLeft && leftMin <= 30) return `AFX 5-hour window: ${used}% used and resets in ${leftMin} min. Start heavy work after the reset.`;
  return "";
}

export function decide(input, usage, conf, nowS, opts = {}) {
  const tool = input.tool_name || "";
  if (!/^(Agent|Task|Workflow)$/.test(tool)) return null;
  if (!usage || typeof usage.weeklyUsedPct !== "number") return null;
  const cap = usage.capturedAt > 1e12 ? usage.capturedAt / 1000 : usage.capturedAt;
  const age = nowS - cap;
  const pct = usage.weeklyUsedPct;
  const ti = input.tool_input || {};
  const blob = JSON.stringify(ti);
  const ok = blob.includes("[claude-ok]");
  const model = String(ti.model || "").toLowerCase();
  const isHaiku = tool !== "Workflow" && model.includes("haiku");
  // MAC-1124-012 (owner 2026-11-24): security review needs judgement, so in the haiku-only band a Sonnet Agent/Task whose prompt carries
  // the literal [security-review] is allowed. Never a Workflow, never above Sonnet, and the deny band (>= budget_deny_pct) still blocks it.
  const isSecurityReview = tool !== "Workflow" && model.includes("sonnet") && blob.includes("[security-review]");
  const head = `AFX budget: weekly ${pct}%${usage.weeklySource === "manual" ? " (owner-entered)" : ""}, 5h ${usage.fiveHourUsedPct ?? "?"}%`;
  const tips = "Mechanical work: model haiku. Reports <= 25 lines.";
  if (Number.isFinite(age) && age > conf.staleS && usage.weeklySource !== "manual") {
    return { ctx: `${head}, but the usage snapshot is ${Math.round(age / 60)} min old (stale): not enforcing.` };
  }
  // Last push (owner 2026-11-24: "update our rules so we can integrate the last push of using tokens rather than being too conservative"):
  // unused weekly budget is lost at the reset, so in the final resetPushHours the percentage bands stop blocking launches.
  const rr = usage.weeklyResetsAt;
  const resetS = typeof rr === "number" ? (rr > 1e12 ? rr / 1000 : rr) : typeof rr === "string" && rr ? Date.parse(rr) / 1000 : NaN;
  const pushH = conf.resetPushHours ?? 2;
  if (pushH > 0 && Number.isFinite(resetS) && resetS > nowS && resetS - nowS <= pushH * 3600 && pct >= conf.haiku) {
    return { ctx: `${head}: last push, the weekly reset is ${Math.round((resetS - nowS) / 60)} min away, so the haiku-only and deny bands are lifted (R22). Use the remaining budget on verified work; Sonnet for judgement, Haiku for mechanical; heavy-job slots still apply.` };
  }
  if (pct >= conf.deny && !ok) {
    return { deny: `${head} >= ${conf.deny}%: all agent launches blocked: do it inline or ask the owner. ${OVERRIDE_HELP}` };
  }
  if (pct >= conf.haiku && !ok && !isHaiku && !isSecurityReview) {
    return { deny: `${head} >= ${conf.haiku}%: only haiku agents allowed: relaunch with model: haiku. ${OVERRIDE_HELP}` };
  }
  const win = windowNote(usage, nowS);
  // Emit-once: the weekly line only on the first Agent call of a session or on entering a new 10% band; the window note once per interval.
  const st = opts.state, sid = opts.sid || "nosession";
  const band = Math.floor(pct / 10);
  let weekly = pct >= conf.warn;
  if (weekly && st) { const e = (st[sid] ||= { ts: nowS, shown: {} }); e.ts = nowS; e.shown ||= {}; const first = e.band == null; weekly = first || band > e.band; e.band = Math.max(e.band ?? 0, band); }
  const winShow = win && (!st || dueOnce(st, sid, "window", nowS));
  if (weekly) return { ctx: `${head}. ${tips}${winShow ? " " + win : ""}` };
  if (winShow) return { ctx: win };
  return null;
}

// ── pool gate ────────────────────────────────────────────────────────────────
export const CEILING_PCT = 70; // default only: the live value is conf.poolCeilingPct (machine.conf pool_ceiling_pct)
export const DEFAULT_WINDOW_TOKENS = 10_000_000; // default only: conf.poolWindowTokens
const POOL = () => join(process.env.AFX_AGENTS_DIR || join(afxHome("agents")), "POOL.json");
const isoS = (s) => new Date(Math.floor(s) * 1000).toISOString().replace(/\.\d+Z$/, "Z");

// `budget: ~500k tokens, 90 min` (also `budget: 2m tokens`, `budget: 500000 tokens`). Returns { tokens, minutes } or null.
export function parseBudget(text) {
  const m = String(text || "").match(/budget:\s*~?\s*(\d+(?:\.\d+)?)\s*([kKmM])?\s*tokens?(?:\s*,\s*~?(\d+)\s*min)?/i);
  if (!m) return null;
  const mult = /m/i.test(m[2] || "") ? 1_000_000 : /k/i.test(m[2] || "") ? 1000 : 1;
  return { tokens: Math.round(Number(m[1]) * mult), minutes: m[3] ? Number(m[3]) : null };
}
export function declaredSum(pool, nowS) {
  const exp = (a) => (a.source === "reservation" ? Date.parse(a.expires_at) / 1000 > nowS : true);
  return Object.values(pool.agents || {}).filter((a) => a.active && exp(a)).reduce((s, a) => s + (a.declared || 0), 0);
}
// Pure: returns null (not applicable / not enforcing), { deny } or { ctx?, reserve: { label, tokens } }.
export function poolDecision(input, usage, pool, nowS, conf) {
  const tool = input.tool_name || "";
  if (!/^(Agent|Task|Workflow)$/.test(tool)) return null;
  const ti = input.tool_input || {};
  const blob = typeof ti.prompt === "string" ? ti.prompt : JSON.stringify(ti);
  const ok = JSON.stringify(ti).includes("[claude-ok]");
  const parsed = parseBudget(blob) || parseBudget(JSON.stringify(ti));
  const dflt = Number(process.env.AFX_DEFAULT_BUDGET || conf.poolDefaultBudget || 500_000);
  const tokens = parsed ? parsed.tokens : dflt;
  const label = String(ti.description || ti.name || tool).slice(0, 80);
  const note = parsed ? "" : `No \`budget: ~<N>k tokens, <M> min\` line: counted as ${dflt}.`;
  const out = { reserve: { label, tokens }, ctx: note };
  if (!usage || typeof usage.fiveHourUsedPct !== "number") return null; // no usage data: nothing to pack against
  const cap = usage.capturedAt > 1e12 ? usage.capturedAt / 1000 : usage.capturedAt;
  if (Number.isFinite(nowS - cap) && nowS - cap > conf.staleS) return out; // stale snapshot: not enforcing (same rule as the weekly levels)
  const total = Number(pool.window_total_tokens) > 0 ? Number(pool.window_total_tokens) : (conf.poolWindowTokens || DEFAULT_WINDOW_TOKENS);
  const remaining = Math.floor(total * Math.max(0, 100 - usage.fiveHourUsedPct) / 100);
  const useBy = useByWindow(conf, usage, nowS);
  const ceilingPct = useBy.active ? Math.max(conf.poolCeilingPct, useBy.pct) : conf.poolCeilingPct;
  const ceiling = Math.floor(remaining * ceilingPct / 100);
  const declared = declaredSum(pool, nowS);
  const line = `declared in pool ${declared} + this launch ${tokens} = ${declared + tokens} tokens vs ceiling ${ceiling} (${ceilingPct}%${useBy.active ? ` owner use-by window until ${isoS(useBy.untilS)}` : ""} of ~${remaining} estimated tokens left in the 5-hour window, ${usage.fiveHourUsedPct}% used)`;
  if (declared + tokens > ceiling && !ok) {
    const r = usage.fiveHourResetsAt; const rs = typeof r === "number" ? (r > 1e12 ? r / 1000 : r) : null;
    const when = rs && rs > nowS ? ` The window resets ${isoS(rs)} (in ${Math.round((rs - nowS) / 60)} min): schedule the launch just after it.` : "";
    return { deny: `AFX pool gate: ${line}. ${when ? when.trim() + " " : ""}This launch does not fit the declared pool: shrink its budget, or start it when a running agent reports done (running agents are not to be cut short).${useBy.active ? "" : " The ceiling is machine.conf pool_ceiling_pct."} ${OVERRIDE_HELP}` };
  }
  const nearly = declared + tokens > ceiling * 0.8;
  out.ctx = [note, ok && declared + tokens > ceiling ? `AFX pool gate overridden by [claude-ok] (${declared + tokens}/${ceiling}).` : nearly ? (useBy.active ? `AFX pool near ceiling (${declared + tokens}/${ceiling}) inside the owner's use-by window (until ${isoS(useBy.untilS)}). Keep 5+ agents busy with verified work and land in-flight work as the limit nears; nothing here asks you to stop running agents.` : `AFX pool near ceiling (${declared + tokens}/${ceiling}): size new launches to the room left.`) : useBy.active && out.reserve ? `AFX owner use-by window until ${isoS(useBy.untilS)}: the pool ceiling is ${ceilingPct}%. Keep 5+ agents busy on verified work and land in-flight work near the limit.` : ""].filter(Boolean).join(" ");
  return out;
}
// Read-decide-reserve under a mkdir lock, so 15 simultaneous launches cannot all see the same free budget.
function withPoolLock(fn) {
  const lock = POOL() + ".lock"; let held = false;
  try { mkdirSync(join(lock, ".."), { recursive: true }); } catch {}
  for (let i = 0; i < 80 && !held; i++) {
    try { mkdirSync(lock); held = true; }
    catch { try { if (Date.now() - statSync(lock).mtimeMs > 5000) rmSync(lock, { recursive: true, force: true }); } catch {} Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25); }
  }
  try { return fn(); } finally { if (held) { try { rmSync(lock, { recursive: true, force: true }); } catch {} } }
}
function reservePool(pool, r, nowS) {
  const agents = {};
  for (const [id, a] of Object.entries(pool.agents || {})) if (a.source !== "reservation" || Date.parse(a.expires_at) / 1000 > nowS) agents[id] = a;
  agents[`reserve-${Math.floor(nowS)}-${Math.random().toString(36).slice(2, 6)}`] = { declared: r.tokens, label: r.label, state: "reserved", source: "reservation", active: true, expires_at: isoS(nowS + 600) };
  const next = { schema_version: 1, window_total_tokens: pool.window_total_tokens || DEFAULT_WINDOW_TOKENS, updated_at: isoS(nowS), agents };
  next.declared_sum = declaredSum(next, nowS);
  const f = POOL(); mkdirSync(join(f, ".."), { recursive: true });
  const tmp = `${f}.${process.pid}.tmp`; writeFileSync(tmp, JSON.stringify(next, null, 2) + "\n"); renameSync(tmp, f);
}

function emit(o) { process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", ...o } })); }
function main() {
  let input = {};
  try { input = JSON.parse(readFileSync(0, "utf8") || "{}"); } catch { process.exit(0); }
  let usage = null, conf;
  try { usage = JSON.parse(readFileSync(USAGE, "utf8")); } catch {}
  try { conf = readConf(readFileSync(CONF, "utf8")); } catch { conf = readConf(""); }
  const nowS = process.env.AFX_NOW_S ? Number(process.env.AFX_NOW_S) : Date.now() / 1000;
  const manual = readManualWeekly(nowS, process.env.AFX_WEEKLY_FILE || join(process.env.AFX_AGENTS_DIR || join(afxHome("agents")), "WEEKLY.json"));
  const sid = String(input.session_id || "nosession");
  const st = loadState();
  const r = decide(input, withManualWeekly(usage, manual), conf, nowS, { state: st, sid });
  if (r && r.deny) { emit({ permissionDecision: "deny", permissionDecisionReason: r.deny }); return; }
  let p = null;
  try {
    p = withPoolLock(() => {
      let pool = {}; try { pool = JSON.parse(readFileSync(POOL(), "utf8")); } catch {}
      const d = poolDecision(input, usage && { ...usage, weeklyResetsAt: usage.weeklyResetsAt ?? (manual ? manual.resetsAtS : undefined) }, pool, nowS, conf);
      if (d && !d.deny && d.reserve) reservePool(pool, d.reserve, nowS);
      return d;
    });
  } catch { p = null; } // fail open: a ledger problem must never stop the owner's work
  if (p && p.deny) { emit({ permissionDecision: "deny", permissionDecisionReason: p.deny }); return; }
  // pool notes (no budget line / near ceiling) are also emit-once per interval; denies above are never throttled.
  let pctx = p && p.ctx; if (pctx && !dueOnce(st, sid, "pool:" + pctx.slice(0, 24), nowS)) pctx = "";
  const ctx = [r && r.ctx, pctx].filter(Boolean).join(" ");
  saveState(st, nowS);
  if (ctx) emit({ additionalContext: ctx });
}
if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) main();
