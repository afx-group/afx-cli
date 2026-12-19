#!/usr/bin/env node
// afx-rule-coverage.mjs: which hub rules (R-numbers and U-numbers) have a mechanism that exists, and which are prose only.
//   node scripts/afx-guard/afx-rule-coverage.mjs [--write] [--check] [--json]
//   --write  regenerate docs/ops/RULE_ENFORCEMENT_COVERAGE.md   --check  exit 1 if that file is stale   (default: print the summary)
// Source: agent-rules/rules-registry.json (generated from the sections; each section names its enforcers and a status).
// Method, in order, per rule id (a rule in two sections gets the union of their enforcers):
//   1. Every `afx-*.sh|mjs` named in the section's enforcer text is looked up in the hub (scripts/afx-guard, claude-hooks, scripts). Found = VERIFIED.
//      A bare `afx-policy-guard` etc. resolves to claude-hooks/<name>.mjs. Names that live in another repo or are not files (a "Stop hook",
//      a skill) are listed as UNVERIFIED and never count.
//   2. ENFORCED  = at least one VERIFIED mechanism with a test file next to it (<name>.test.sh|mjs), the section status is "guardrail",
//                  the enforcer text does not say advisory/warning/only, and the rule has no override below.
//      PARTIAL   = a VERIFIED mechanism exists but one of those conditions fails (no test, practice/mixed status, advisory), or an override says so.
//      PROSE-ONLY = no VERIFIED mechanism, or an override says so.
//   3. OVERRIDES are per-rule corrections where the section-level enforcer list does not actually check that rule. Each carries its reason.
// Limits, stated plainly: this verifies that the named file and its test EXIST. It does not prove the file's behaviour covers every sentence
// of the rule. A section-level mechanism is credited to every rule in the section unless an override says otherwise. Read-only except --write.
import { readFileSync, writeFileSync, existsSync, realpathSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..", "..");
const OUT = join(ROOT, "artifacts", "afx-website", "docs", "ops", "RULE_ENFORCEMENT_COVERAGE.md");

export const OVERRIDES = {
  R53: ["PROSE-ONLY", "its own Check says no script checks the request ledger; the reviewer does"],
  R54: ["PROSE-ONLY", "slice-done checklist; no script checks it (the section Check says so)"],
  R55: ["PROSE-ONLY", "seam register and flag-ON rule; no validator exists yet (the section Check says so)"],
  R57: ["PROSE-ONLY", "independent review before landing; no script checks it (the section Check says so)"],
  R58: ["PROSE-ONLY", "sprint CSV rule; no validator in the hub (the section Check says so)"],
  R60: ["PROSE-ONLY", "afx-capacity.sh limits GATE slots, not agents; afx-agents-check.sh only answers a count the caller passes; no hook counts or stops agent spawning; brief contents and literal-number reports are not machine checked"],
};

const GUARD = HERE;
function resolveMech(name) {
  const base = name.replace(/\.(sh|mjs)$/, "");
  const cands = [join(GUARD, `${base}.sh`), join(GUARD, `${base}.mjs`), join(GUARD, "claude-hooks", `${base}.mjs`), join(ROOT, "scripts", `${base}.sh`), join(ROOT, "scripts", `${base}.mjs`)];
  const f = cands.find((c) => existsSync(c));
  if (!f) return null;
  const stem = f.replace(/\.(sh|mjs)$/, "");
  const test = [`${stem}.test.sh`, `${stem}.test.mjs`].find((t) => existsSync(t));
  return { name, file: f.slice(ROOT.length + 1), test: test ? test.slice(ROOT.length + 1) : null };
}
export function mechanismsIn(enforcer) {
  const names = new Set();
  for (const m of String(enforcer || "").matchAll(/\bafx-[a-z0-9-]+(?:\.(?:sh|mjs))?/g)) {
    const n = m[0];
    if (/^afx-(template|standards)$/.test(n)) continue;
    names.add(n);
  }
  const verified = [], unverified = [];
  for (const n of names) { const r = resolveMech(n); if (r) verified.push(r); else unverified.push(n); }
  return { verified, unverified };
}

export function classify({ statuses, enforcers, override }) {
  const seen = new Map(), un = new Set();
  for (const e of enforcers) { const m = mechanismsIn(e); m.verified.forEach((v) => seen.set(v.file, v)); m.unverified.forEach((u) => un.add(u)); }
  const verified = [...seen.values()];
  if (override) return { tag: override[0], why: override[1], verified, unverified: [...un] };
  if (!verified.length) return { tag: "PROSE-ONLY", why: "no named mechanism exists in the hub", verified, unverified: [...un] };
  const advisory = enforcers.some((e) => /\b(advisory|warning|only)\b/i.test(e));
  const tested = verified.some((v) => v.test);
  const hard = statuses.includes("guardrail") && !statuses.some((s) => s === "mixed");
  if (tested && hard && !advisory) return { tag: "ENFORCED", why: "named mechanism and its test exist; section status guardrail", verified, unverified: [...un] };
  const reasons = [];
  if (!tested) reasons.push("no test file next to the mechanism");
  if (!hard) reasons.push(`section status ${[...new Set(statuses)].join("/")}`);
  if (advisory) reasons.push("enforcer text says advisory/warning/only");
  return { tag: "PARTIAL", why: reasons.join("; "), verified, unverified: [...un] };
}

export function inventory(reg) {
  const byId = new Map();
  for (const s of reg.sections) for (const id of s.ids || []) {
    if (!/^[RU]-?\d+$/.test(id)) continue;
    const e = byId.get(id) || { id, titles: [], statuses: [], enforcers: [] };
    e.titles.push(s.title); e.statuses.push(s.status); e.enforcers.push(s.enforcer || "none");
    byId.set(id, e);
  }
  const num = (id) => [id[0], Number(id.replace(/\D/g, ""))];
  return [...byId.values()].sort((a, b) => { const [pa, na] = num(a.id), [pb, nb] = num(b.id); return pa === pb ? na - nb : pa < pb ? 1 : -1; })
    .map((e) => ({ ...e, ...classify({ statuses: e.statuses, enforcers: e.enforcers, override: OVERRIDES[e.id] }) }));
}

export function render(rows) {
  const c = (t) => rows.filter((r) => r.tag === t).length;
  const n = rows.length;
  const pct = (k) => `${((100 * k) / n).toFixed(0)}%`;
  const L = [];
  L.push("# Rule enforcement coverage", "");
  L.push("Generated by `node scripts/afx-guard/afx-rule-coverage.mjs --write` from `scripts/afx-guard/agent-rules/rules-registry.json`. Do not edit by hand; `--check` fails when this file is stale.", "");
  L.push(`**Ratio: ${c("ENFORCED")} ENFORCED, ${c("PARTIAL")} PARTIAL, ${c("PROSE-ONLY")} PROSE-ONLY of ${n} rules (${pct(c("ENFORCED"))} / ${pct(c("PARTIAL"))} / ${pct(c("PROSE-ONLY"))}).**`, "");
  L.push("What the tags mean:", "", "- ENFORCED: a mechanism the section names exists in the hub, has a test file next to it, the section status is `guardrail`, and no override applies.", "- PARTIAL: a named mechanism exists but is untested, advisory, or the section is `practice` or `mixed`.", "- PROSE-ONLY: no named mechanism exists in the hub, or a per-rule override says the named mechanisms do not check this rule.", "");
  L.push("Limits: this verifies that each cited file and its test exist. It does not prove the file's behaviour covers every sentence of the rule, and a section-level mechanism is credited to every rule in that section unless a per-rule override says otherwise. R60 is PROSE-ONLY on purpose: nothing counts or stops agent spawning.", "");
  L.push("| Rule | Tag | Cited mechanism (verified to exist) | Test file | Note |", "|---|---|---|---|---|");
  for (const r of rows) {
    const mech = r.verified.length ? r.verified.map((v) => `\`${v.file}\``).join(", ") : "none";
    const tests = r.verified.filter((v) => v.test).map((v) => `\`${v.test}\``).join(", ") || "none";
    const note = r.why + (r.unverified.length ? `; named but not verifiable in the hub: ${r.unverified.join(", ")}` : "");
    L.push(`| ${r.id} | ${r.tag} | ${mech} | ${tests} | ${note.replace(/\|/g, "/")} |`);
  }
  L.push("", "## Per-rule overrides (where a section-level mechanism does not check the rule)", "");
  for (const [k, [t, why]] of Object.entries(OVERRIDES)) L.push(`- ${k}: ${t}. ${why}.`);
  L.push("");
  return L.join("\n");
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  const reg = JSON.parse(readFileSync(join(HERE, "agent-rules", "rules-registry.json"), "utf8"));
  const rows = inventory(reg);
  const md = render(rows);
  const arg = process.argv.slice(2);
  if (arg.includes("--json")) { console.log(JSON.stringify(rows.map((r) => ({ id: r.id, tag: r.tag, mechanisms: r.verified.map((v) => v.file) })))); }
  else if (arg.includes("--write")) { writeFileSync(OUT, md); console.log(`wrote ${OUT.slice(ROOT.length + 1)}`); }
  else if (arg.includes("--check")) { const cur = existsSync(OUT) ? readFileSync(OUT, "utf8") : ""; if (cur !== md) { console.error("STALE docs/ops/RULE_ENFORCEMENT_COVERAGE.md; run: node scripts/afx-guard/afx-rule-coverage.mjs --write"); process.exit(1); } console.log("rule coverage doc is current"); }
  const c = (t) => rows.filter((r) => r.tag === t).length;
  if (!arg.includes("--json")) console.log(`rules=${rows.length} enforced=${c("ENFORCED")} partial=${c("PARTIAL")} prose_only=${c("PROSE-ONLY")}`);
}
