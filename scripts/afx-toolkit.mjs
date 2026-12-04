#!/usr/bin/env node
// afx-toolkit.mjs: the AFX Standards Toolkit module map (owner decision 2026-11-16: one source of truth, seven modules).
// The single source is registry/toolkit-index.json. Every script, registry, hook, test and process doc is assigned to a module
// and marked internal, licensable or both. No dependencies, no network, no model calls.
//
//   afx toolkit [--json]              the module map (--json: an array of the 7 modules, for AFX Desktop and jq)
//   afx toolkit --module <id> [--json]   the parts of one module (also: afx <fleet|portfolio|...> parts)
//   afx-toolkit.mjs --check           exit 1 on a contradiction: a dead manual entry, a bad enum or malformed index, a licensable entry that
//                                     reads AFX infrastructure (boundary rule), a private-tier part marked licensable, a stale generated doc.
//                                     A merely unindexed file does NOT fail: it prints AUTO-SYNC and --sync adds it
//   afx-toolkit.mjs --sync            keep the index self-maintaining: add every unindexed file (module and kind from the inferRules table in
//                                     the index, tests inherit from the script they test, edition internal, "inferred": true for review),
//                                     remove entries whose file is gone, regenerate the docs. Idempotent. afx-finish.sh and afx-land.sh run it
//   afx-toolkit.mjs --write-docs      regenerate AFX_TOOLKIT.md and AFX-STANDARDS-TOOLKIT-PRODUCTS.md from the index and products files
//   afx-toolkit.mjs --unindexed       list files under scripts/afx-guard that have no entry
//   afx-toolkit.mjs --sdlc-gaps       report (exit 0): SDLC requirements no toolkit entry enforces (prose-only), and entries that declare an
//                                     enforcement but cover no requirement
// SDLC layer (owner 2026-11-16: the playbook is for software development, the scripts align how we work, in tandem): an entry may carry
// "sdlc" (stage ids) and "enforcement" ({level, how, evidence, covers}); registry/sdlc-stages.json lists the stages and their requirements.
// --write-docs/--sync generate the "Stage to enforcer" block (between the AFX-SDLC-ENFORCEMENT markers) in the playbook index and
// sdlc-playbook/SDLC_ENFORCEMENT.md; --check fails on a stale block, an unknown stage id, or an enforcement that names a script that does not exist.
// AFX_TOOLKIT_ROOT overrides the repo root (tests).
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { globToRe } from "./afx-modules-check.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = process.env.AFX_TOOLKIT_ROOT || path.resolve(HERE, "..", "..");
const GUARD = "scripts/afx-guard";
const INDEX = `${GUARD}/registry/toolkit-index.json`;
const SCHEMA = `${GUARD}/registry/toolkit-index.schema.json`;
const PRODUCTS = `${GUARD}/registry/toolkit-products.json`;
const STAGES = `${GUARD}/registry/sdlc-stages.json`;
const DOCS = "artifacts/afx-website/docs";
const PLAYBOOK_INDEX = `${DOCS}/sdlc-playbook/AFX_ENGINEERING_PLAYBOOK_INDEX.md`;
const DOC_SDLC = `${DOCS}/sdlc-playbook/SDLC_ENFORCEMENT.md`;
const MARK_BEGIN = /<!-- AFX-SDLC-ENFORCEMENT:BEGIN[^>]*-->/;
const MARK_END = "<!-- AFX-SDLC-ENFORCEMENT:END -->";
const MARK_BEGIN_TEXT = "<!-- AFX-SDLC-ENFORCEMENT:BEGIN (generated from scripts/afx-guard/registry/toolkit-index.json and sdlc-stages.json by afx-toolkit.mjs --write-docs; edit those, not this block) -->";
const LEVELS = ["enforced", "advisory", "report"];
const DOC_MAP = "artifacts/afx-website/docs/AFX_TOOLKIT.md";
const TRACKER_CSV = "artifacts/afx-website/docs/sprints/toolkit/TOOLKIT_CONSOLIDATION.csv";
const TRACKER_MD = "artifacts/afx-website/docs/sprints/toolkit/TOOLKIT_CONSOLIDATION.md";
const TRACKER_COLS = ["id", "item", "module", "status", "evidence", "proof_command", "proof_output"];
const DATA_TS = "artifacts/afx-website/src/data/toolkitModules.generated.ts";
const DOC_PRODUCTS = "artifacts/afx-website/docs/products/standards/AFX-STANDARDS-TOOLKIT-PRODUCTS.md";
const MODULE_IDS = ["fleet", "portfolio", "workflows", "guardrails", "agents", "knowledge", "kits"];
// Boundary rule (owner 2026-11-16): a tool that reads AFX's own infrastructure (fleet and machine registries, replit-hosts, the board,
// owner decisions, peer sessions, approval tokens) is internal. A tool that, once a customer installs it, reads only that customer's own
// project or machine (preflight, hooks, rules check, gate, land engine) is licensable. A licensable or both entry whose file matches
// this fails the check.
const INFRA = /registry\/(fleet|projects|build-machines|paths|sessions)|fleet\.json|machine\.conf|replit-hosts|\.afx\/agents|afx-board|owner-decisions|peer-lanes|AFX_OWNER_OK|allforx-projects|afx-presence/;
const SCAN_SKIP = /\.(md|json|txt|pem|sha256|allow|yml|tsx|template)$/;

const TABLE_KINDS = ["rule", "guardrail", "practice", "tool", "registry", "kit", "test"];
const DATA_EXT = /\.(json|txt|md|pem|sha256|allow|yml|tsx|template|csv|plist|conf)$/;
const isTestFile = (f) => /\.test\.(sh|mjs|js|py)$/.test(f) || /(^|\/)__tests__\//.test(f);

const read = (rel) => fs.readFileSync(path.join(ROOT, rel), "utf8");
export const loadIndex = (root = ROOT) => JSON.parse(fs.readFileSync(path.join(root, INDEX), "utf8"));

export function walk(dir, base = dir, out = []) {
  for (const name of fs.readdirSync(dir)) {
    if (name === "node_modules" || name === "__pycache__" || name.startsWith(".")) continue;
    const p = path.join(dir, name);
    if (fs.statSync(p).isDirectory()) walk(p, base, out);
    else out.push(path.relative(base, p).split(path.sep).join("/"));
  }
  return out;
}

export function counts(entries) {
  const c = { total: entries.length, internal: 0, licensable: 0, both: 0, byKind: {} };
  for (const e of entries) { c[e.edition]++; c.byKind[e.kind] = (c.byKind[e.kind] || 0) + 1; }
  return c;
}

export function moduleMap(idx) {
  return idx.modules.map((m) => ({
    id: m.id, name: m.name, edition: m.edition, holds: m.holds, licensable: m.licensable,
    counts: counts(idx.entries.filter((e) => e.module === m.id)),
    commands: idx.commands.filter((c) => c.module === m.id).map((c) => ({ cmd: c.cmd, ...(c.alias ? { alias: c.alias } : {}), what: c.what })),
  }));
}

// Serialiser that keeps the index's one-entry-per-line layout, so a sync diff shows only the entries it added or removed.
export function serializeIndex(idx) {
  return "{\n" + Object.entries(idx).map(([k, v]) => Array.isArray(v) ? `${JSON.stringify(k)}: [\n${v.map((x) => JSON.stringify(x)).join(",\n")}\n]` : `${JSON.stringify(k)}: ${JSON.stringify(v)}`).join(",\n") + "\n}\n";
}

function readModulesSpec(root) {
  try { return JSON.parse(fs.readFileSync(path.join(root, GUARD, "modules.json"), "utf8")); } catch { return null; }
}

// Tier of a script under scripts/afx-guard per modules.json (afx-modules-check.mjs rules); undefined if no module claims it.
function tierOf(spec, rel) {
  if (!spec) return undefined;
  for (const m of spec.modules) for (const g of m.files) if (globToRe(g).test(rel)) return m.tier;
  return undefined;
}

// Infer one index entry for a file the index does not know. Tests inherit module, tier and readsInfra from the script they test.
export function inferEntry(idx, root, file, spec = readModulesSpec(root)) {
  const rel = file.slice(GUARD.length + 1);
  const test = isTestFile(rel);
  const subject = test ? rel.replace(/\.test\.(sh|mjs|js|py)$/, "") : rel;
  // the script a test covers: same stem, else the longest script stem it extends (afx-where-am-i-coordinator.test.sh -> afx-where-am-i.sh)
  const stems = test ? idx.entries.filter((e) => !e.repo && e.kind !== "test" && e.path.startsWith(`${GUARD}/`) && !e.path.slice(GUARD.length + 1).includes("/")).map((e) => [e.path.slice(GUARD.length + 1).replace(/\.(sh|mjs|js|py)$/, ""), e]) : [];
  const sibling = test ? (stems.find(([st]) => st === subject) || stems.filter(([st]) => subject.startsWith(`${st}-`)).sort((a, b) => b[0].length - a[0].length)[0] || [])[1] || null : null;
  const rule = (idx.inferRules || []).find((r) => new RegExp(r.match).test(subject));
  const module = sibling?.module || rule?.module || "workflows";
  const kind = test ? "test" : (rule?.kind || (/^(registry|fixtures)\//.test(rel) || DATA_EXT.test(rel) ? "registry" : "tool"));
  const e = { path: file, module, edition: "internal", kind, what: `${test ? "test for " : ""}${subject} (inferred; review)` };
  const tier = (sibling?.cliTier) || tierOf(spec, rel) || "private";
  e.cliTier = tier;
  let reads = !!sibling?.readsInfra;
  try { if (!reads && !SCAN_SKIP.test(rel)) reads = INFRA.test(fs.readFileSync(path.join(root, file), "utf8")); } catch {}
  if (reads) e.readsInfra = true;
  e.inferred = true;
  e.added = new Date().toISOString().slice(0, 10);
  return e;
}

// The sync: add every unindexed file, drop entries whose file is gone. Pure on the idx object; returns what changed.
export function syncIndex(idx, root = ROOT) {
  const spec = readModulesSpec(root);
  const have = new Set(idx.entries.filter((e) => !e.repo).map((e) => e.path));
  const onDisk = walk(path.join(root, GUARD)).map((f) => `${GUARD}/${f}`);
  const missing = onDisk.filter((f) => !have.has(f)).sort((a, b) => Number(isTestFile(a)) - Number(isTestFile(b)) || a.localeCompare(b));
  const added = [];
  for (const f of missing) { const e = inferEntry(idx, root, f, spec); idx.entries.push(e); added.push(e); }
  const removed = idx.entries.filter((e) => !e.repo && e.status !== "planned" && !fs.existsSync(path.join(root, e.path)));
  if (removed.length) idx.entries = idx.entries.filter((e) => !removed.includes(e));
  return { idx, added, removed };
}

export function loadStages(root = ROOT) {
  const f = path.join(root, STAGES);
  return fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, "utf8")) : null;
}
const reqIds = (stages) => new Set(stages.stages.flatMap((st) => st.requirements.map((r) => `${st.id}/${r.id}`)));
// Script names an enforcement "how" mentions (afx-*.sh|mjs|py|ps1|js): each must exist somewhere under scripts/afx-guard.
const SCRIPT_REF = /\bafx-[a-z0-9][a-z0-9-]*\.(?:sh|mjs|py|ps1|js)\b/g;

function validateSdlc(e, eDef, errors, stages, names) {
  if (e.sdlc !== undefined) {
    const ok = stages ? stages.stages.map((x) => x.id) : eDef.properties.sdlc.items.enum;
    if (!Array.isArray(e.sdlc)) errors.push(`entry ${e.path}: sdlc must be an array of stage ids`);
    else for (const sid of e.sdlc) if (!ok.includes(sid)) errors.push(`entry ${e.path}: unknown sdlc stage "${sid}"`);
  }
  const en = e.enforcement;
  if (en === undefined) return;
  if (!en || typeof en !== "object" || Array.isArray(en)) { errors.push(`entry ${e.path}: enforcement must be an object`); return; }
  if (!LEVELS.includes(en.level)) errors.push(`entry ${e.path}: enforcement.level must be one of ${LEVELS.join(", ")}`);
  const known = Object.keys(eDef.properties.enforcement.properties);
  for (const k of Object.keys(en)) if (!known.includes(k)) errors.push(`entry ${e.path}: unknown enforcement field ${k}`);
  for (const k of ["how", "evidence"]) if (en[k] !== undefined && typeof en[k] !== "string") errors.push(`entry ${e.path}: enforcement.${k} must be a string`);
  if (en.covers !== undefined) {
    if (!Array.isArray(en.covers)) errors.push(`entry ${e.path}: enforcement.covers must be an array`);
    else if (stages) { const ids = reqIds(stages); for (const c of en.covers) if (!ids.has(c)) errors.push(`entry ${e.path}: enforcement.covers names unknown requirement "${c}"`); }
  }
  if (names && typeof en.how === "string") for (const m of new Set(en.how.match(SCRIPT_REF) || [])) if (!names.has(m)) errors.push(`entry ${e.path}: enforcement names a script that does not exist: ${m}`);
}

const slug = (h) => h.trim().toLowerCase().replace(/[^a-z0-9 _-]/g, "").replace(/ /g, "-");
function validateStages(stages, root, errors) {
  const seen = new Set();
  for (const st of stages.stages) {
    if (seen.has(st.id)) errors.push(`sdlc-stages: stage ${st.id} listed twice`);
    seen.add(st.id);
    const rs = new Set();
    for (const r of st.requirements) { if (rs.has(r.id)) errors.push(`sdlc-stages: ${st.id}/${r.id} listed twice`); rs.add(r.id); if (!r.text) errors.push(`sdlc-stages: ${st.id}/${r.id} has no text`); }
    for (const a of st.anchors || []) {
      const [file, frag] = a.split("#");
      const f = path.join(root, DOCS, file);
      if (!fs.existsSync(f)) { errors.push(`sdlc-stages: ${st.id} anchor file missing ${file}`); continue; }
      if (frag && !fs.readFileSync(f, "utf8").split("\n").some((l) => /^#{1,6} /.test(l) && slug(l.replace(/^#+ /, "")) === frag)) errors.push(`sdlc-stages: ${st.id} anchor heading missing ${a}`);
    }
  }
}

const RANK = { enforced: 3, advisory: 2, report: 1 };
// For every stage requirement: the entries that cover it, and the strongest level among them ("prose-only" when none).
export function requirementRows(idx, stages) {
  const rows = [];
  for (const st of stages.stages) for (const r of st.requirements) {
    const id = `${st.id}/${r.id}`;
    const enforcers = idx.entries.filter((e) => (e.enforcement?.covers || []).includes(id));
    const level = enforcers.reduce((best, e) => (RANK[e.enforcement.level] > (RANK[best] || 0) ? e.enforcement.level : best), "prose-only");
    rows.push({ stage: st, req: r, id, enforcers, level });
  }
  return rows;
}

export function sdlcGaps(idx, stages) {
  const rows = requirementRows(idx, stages);
  const all = new Set(rows.map((r) => r.id));
  const n = (lv) => rows.filter((r) => r.level === lv).length;
  return {
    proseOnly: rows.filter((r) => r.level === "prose-only").map((r) => ({ id: r.id, stage: r.stage.title, text: r.req.text })),
    unreferenced: idx.entries.filter((e) => e.enforcement && !(e.enforcement.covers || []).some((c) => all.has(c))).map((e) => e.path),
    counts: { requirements: rows.length, proseOnly: n("prose-only"), enforced: n("enforced"), advisory: n("advisory"), report: n("report") },
  };
}

// Link from a doc in docs/sdlc-playbook/ to an anchor given relative to docs/.
const anchorLink = (a) => (a.startsWith("sdlc-playbook/") ? `./${a.slice("sdlc-playbook/".length)}` : `../${a}`);
const cell = (x) => String(x || "").replace(/\|/g, "/").replace(/\n/g, " ");

export function renderSdlc(idx, stages) {
  const rows = requirementRows(idx, stages);
  const T = ["| Stage | Requirement | Enforcer | Level | Evidence |", "|---|---|---|---|---|"];
  for (const r of rows) {
    if (!r.enforcers.length) T.push(`| ${r.stage.title} | ${cell(r.req.text)} | none | prose-only | |`);
    for (const e of r.enforcers) T.push(`| ${r.stage.title} | ${cell(r.req.text)} | \`${base(e.path)}\` | ${e.enforcement.level} | ${cell(e.enforcement.evidence)} |`);
  }
  const g = sdlcGaps(idx, stages).counts;
  const block = [MARK_BEGIN_TEXT, "### Stage to enforcer", "",
    `Generated from the toolkit index: ${g.requirements} requirements across ${stages.stages.length} stages; ${g.enforced} enforced, ${g.advisory} advisory, ${g.report} report-only, ${g.proseOnly} prose-only. Full detail, with how each enforcer runs: [\`SDLC_ENFORCEMENT.md\`](./SDLC_ENFORCEMENT.md). The hand-kept **[tooling]** and **[discipline]** tags in the tables above are the older coarse signal; this table is the checked one.`, "",
    ...T, MARK_END].join("\n");
  const D = ["# SDLC stage to enforcer map", "",
    "<!-- GENERATED from scripts/afx-guard/registry/toolkit-index.json and sdlc-stages.json by scripts/afx-guard/afx-toolkit.mjs --write-docs. Edit those, not this file. `afx-toolkit.mjs --check` fails when it drifts. -->", "",
    "The [engineering playbook](./AFX_ENGINEERING_PLAYBOOK_INDEX.md) is for how software is developed; the AFX scripts and guards align how we work. This page joins them: for each SDLC stage, every requirement the playbook states and the toolkit entries that enforce it. A requirement no entry covers is **prose-only**: it depends on the agent doing it, and is the backlog for new guards. `node scripts/afx-guard/afx-toolkit.mjs --sdlc-gaps` lists them.", "",
    "| Level | Meaning |", "|---|---|", "| **enforced** | The part blocks: an exit code a gate honours, or a hook deny |", "| **advisory** | The part checks and reports a failure, but nothing blocks on it |", "| **report** | The part only prints information |", "| **prose-only** | No toolkit entry covers it |", "",
    `Totals: ${g.requirements} requirements; ${g.enforced} enforced, ${g.advisory} advisory, ${g.report} report-only, ${g.proseOnly} prose-only.`, ""];
  for (const st of stages.stages) {
    D.push(`## ${st.title} (\`${st.id}\`)`, "");
    if (st.anchors?.length) D.push(`Playbook: ${st.anchors.map((a) => `[${a}](${anchorLink(a)})`).join(", ")}`, "");
    D.push("| Requirement | Level | Enforcers (how) | Evidence of a pass |", "|---|---|---|---|");
    for (const r of rows.filter((x) => x.stage === st)) {
      const en = r.enforcers.map((e) => `\`${base(e.path)}\`${e.enforcement.how ? `: ${cell(e.enforcement.how)}` : ""}`).join("<br>") || "none";
      const ev = r.enforcers.map((e) => cell(e.enforcement.evidence)).filter(Boolean).join("<br>");
      D.push(`| ${cell(r.req.text)} (\`${r.id}\`) | ${r.level} | ${en} | ${ev} |`);
    }
    D.push("");
  }
  D.push("## Enforcers by part", "", "| Part | Stages | Level | How |", "|---|---|---|---|");
  for (const e of idx.entries.filter((x) => x.enforcement)) D.push(`| \`${base(e.path)}\` | ${(e.sdlc || []).join(", ")} | ${e.enforcement.level} | ${cell(e.enforcement.how)} |`);
  D.push("", "## How to change this map", "", "1. A new requirement: add it to `scripts/afx-guard/registry/sdlc-stages.json` under its stage (it starts prose-only).", "2. A part that enforces it: in `toolkit-index.json` give the entry `sdlc` (stage ids) and `enforcement` (`level`, `how`, `evidence`, `covers`: `<stage>/<requirement id>`). Leave out what you have not read in the script.", "3. Run `node scripts/afx-guard/afx-toolkit.mjs --write-docs`, then `--check`.", "");
  return { block, doc: D.join("\n") };
}

// Replace the generated block in the playbook index text. Returns null when the markers are missing or malformed.
export function applyBlock(text, block) {
  const m = MARK_BEGIN.exec(text);
  if (!m) return null;
  const end = text.indexOf(MARK_END, m.index);
  if (end === -1) return null;
  return text.slice(0, m.index) + block + text.slice(end + MARK_END.length);
}

function validate(idx, schema, errors, stages = null, names = null) {
  const enumOf = (def, key) => def.properties[key].enum;
  const eDef = schema.properties.entries.items, mDef = schema.properties.modules.items;
  if (idx.schema !== 1) errors.push("index: schema must be 1");
  if (idx.modules.length !== 7 || !MODULE_IDS.every((id) => idx.modules.some((m) => m.id === id))) errors.push("index: exactly the 7 modules are required");
  for (const m of idx.modules) { for (const k of mDef.required) if (m[k] === undefined) errors.push(`module ${m.id}: missing ${k}`); if (!enumOf(mDef, "edition").includes(m.edition)) errors.push(`module ${m.id}: bad edition`); }
  const seen = new Set();
  for (const e of idx.entries) {
    for (const k of eDef.required) if (e[k] === undefined) errors.push(`entry ${e.path || "?"}: missing ${k}`);
    for (const k of ["module", "edition", "kind", "cliTier", "status"]) if (e[k] !== undefined && !enumOf(eDef, k).includes(e[k])) errors.push(`entry ${e.path}: bad ${k} "${e[k]}"`);
    for (const k of Object.keys(e)) if (!(k in eDef.properties)) errors.push(`entry ${e.path}: unknown field ${k}`);
    validateSdlc(e, eDef, errors, stages, names);
    const key = `${e.repo || ""}:${e.path}`;
    if (seen.has(key)) errors.push(`entry ${e.path}: listed twice`);
    seen.add(key);
  }
  for (const c of idx.commands) if (!MODULE_IDS.includes(c.module)) errors.push(`command ${c.cmd}: unknown module ${c.module}`);
  for (const r of idx.inferRules || []) {
    try { new RegExp(r.match); } catch { errors.push(`inferRules: bad regex ${r.match}`); }
    if (!MODULE_IDS.includes(r.module)) errors.push(`inferRules ${r.match}: unknown module ${r.module}`);
    if (r.kind !== undefined && !TABLE_KINDS.includes(r.kind)) errors.push(`inferRules ${r.match}: bad kind ${r.kind}`);
  }
}

// Age of an inferred entry from its "added" date (YYYY-MM-DD); "unknown" when the date was not recorded.
export function inferredAge(e, now = Date.now()) {
  const t = /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(e.added || "") ? Date.parse(e.added) : NaN;
  return Number.isNaN(t) ? "unknown" : `${Math.max(0, Math.floor((now - t) / 86400000))}d, added ${e.added}`;
}

export function check(root = ROOT) {
  const errors = [], notes = [], warnings = [];
  const idx = loadIndex(root);
  const schema = JSON.parse(fs.readFileSync(path.join(root, SCHEMA), "utf8"));
  const onDisk = walk(path.join(root, GUARD)).map((f) => `${GUARD}/${f}`);
  const stages = loadStages(root);
  validate(idx, schema, errors, stages, new Set(onDisk.map((f) => f.split("/").pop())));
  if (stages) validateStages(stages, root, errors);
  const indexed = new Set(idx.entries.filter((e) => !e.repo).map((e) => e.path));
  // A new file is not a problem: --sync (run by afx-finish.sh / afx-land.sh) infers its entry. Only contradictions fail.
  for (const f of onDisk) if (!indexed.has(f)) notes.push(`AUTO-SYNC ${f} is not indexed yet; the landing sync adds it (node ${GUARD}/afx-toolkit.mjs --sync)`);
  for (const e of idx.entries) {
    if (e.repo || e.status === "planned") continue;
    if (!fs.existsSync(path.join(root, e.path))) { (e.inferred ? notes : errors).push(`${e.inferred ? "AUTO-SYNC removes inferred" : "DEAD"} ${e.path} (entry points at a file that does not exist)`); continue; }
    if (e.edition !== "internal") {
      if (e.readsInfra) errors.push(`BOUNDARY ${e.path} is ${e.edition} but marked readsInfra (reads AFX infrastructure stays internal)`);
      if (e.kind === "test") errors.push(`BOUNDARY ${e.path}: tests are internal`);
      if (e.cliTier === "private") errors.push(`BOUNDARY ${e.path} is ${e.edition} but is private-tier in modules.json (AFX-only data is never sold)`);
      if (fs.existsSync(path.join(root, e.path)) && !SCAN_SKIP.test(e.path) && e.kind !== "rule") {
        const hit = INFRA.exec(fs.readFileSync(path.join(root, e.path), "utf8"));
        if (hit) errors.push(`BOUNDARY ${e.path} is ${e.edition} but reads AFX infrastructure (matches "${hit[0]}"); mark it internal with readsInfra`);
      }
    }
  }
  // Inferred entries are unreviewed guesses: warn (never fail) with how long each has waited.
  const inferred = idx.entries.filter((e) => e.inferred && !e.repo);
  if (inferred.length) warnings.push(`WARN ${inferred.length} inferred entr${inferred.length === 1 ? "y" : "ies"} still need review (set module, edition, kind, readsInfra, then remove "inferred"): ${inferred.map((e) => `${e.path} (age ${inferredAge(e)})`).join("; ")}`);
  // products: every module named exists, evidence path (first token) exists for listed and early_access, no "live" claims
  const prod = JSON.parse(fs.readFileSync(path.join(root, PRODUCTS), "utf8"));
  for (const p of prod.products) {
    if (!["available", "early_access", "listed", "planned"].includes(p.status)) errors.push(`product ${p.id}: status must be available, early_access, listed or planned (never "live")`);
    for (const m of p.modules) if (!MODULE_IDS.includes(m)) errors.push(`product ${p.id}: unknown module ${m}`);
    for (const m of p.modules) { const mod = idx.modules.find((x) => x.id === m); if (mod && mod.edition === "internal" && m === "fleet") errors.push(`product ${p.id}: the Fleet module is internal and cannot back a product`); }
    if (p.status !== "planned") for (const ev of String(p.evidence).split(/[;,]/).map((s) => s.trim().split(" ")[0]).filter((s) => /\//.test(s))) if (!fs.existsSync(path.join(root, ev))) errors.push(`product ${p.id}: evidence file missing ${ev}`);
  }
  // generated docs must match
  for (const [rel, text] of Object.entries(renderDocs(idx, prod, stages))) {
    const f = path.join(root, rel);
    if (!fs.existsSync(f)) errors.push(`STALE ${rel} does not exist (run: node ${GUARD}/afx-toolkit.mjs --write-docs)`);
    else if (fs.readFileSync(f, "utf8") !== text) errors.push(`STALE ${rel} is out of date (run: node ${GUARD}/afx-toolkit.mjs --write-docs)`);
  }
  if (stages) {
    const f = path.join(root, PLAYBOOK_INDEX);
    const want = fs.existsSync(f) ? applyBlock(fs.readFileSync(f, "utf8"), renderSdlc(idx, stages).block) : null;
    if (want === null) errors.push(`STALE ${PLAYBOOK_INDEX} has no AFX-SDLC-ENFORCEMENT markers (add them, then run: node ${GUARD}/afx-toolkit.mjs --write-docs)`);
    else if (fs.readFileSync(f, "utf8") !== want) errors.push(`STALE ${PLAYBOOK_INDEX} generated enforcement block is out of date (run: node ${GUARD}/afx-toolkit.mjs --write-docs)`);
  }
  const t = trackerRows(root);
  if (t) {
    if (t.head.join(",") !== TRACKER_COLS.join(",")) errors.push(`TRACKER header must be ${TRACKER_COLS.join(",")}`);
    for (const r of t.rows) {
      if (!["DONE", "IN_PROGRESS", "PENDING", "BLOCKED"].includes(r.status)) errors.push(`TRACKER ${r.id}: bad status ${r.status}`);
      if (r.status === "DONE" && !(/\b[0-9a-f]{7,40}\b/.test(r.evidence) && r.proof_command && r.proof_output)) errors.push(`TRACKER ${r.id}: DONE needs a merged SHA in evidence, a proof command and its output`);
      if (r.status === "BLOCKED" && !/^(OWNER-ONLY|EXTERNAL|TOOL-GAP)/.test(r.evidence)) errors.push(`TRACKER ${r.id}: BLOCKED needs a class (OWNER-ONLY, EXTERNAL, TOOL-GAP) in evidence`);
      if (!MODULE_IDS.includes(r.module) && r.module !== "all") errors.push(`TRACKER ${r.id}: bad module ${r.module}`);
    }
    const f = path.join(root, TRACKER_MD);
    if (!fs.existsSync(f) || fs.readFileSync(f, "utf8") !== renderTracker(t)) errors.push(`STALE ${TRACKER_MD} (run: node ${GUARD}/afx-toolkit.mjs --write-docs)`);
  }
  return { errors, notes, warnings, idx, onDisk };
}

export function parseCsv(text) {
  const rows = []; let row = [], f = "", q = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (q) { if (c === '"' && text[i + 1] === '"') { f += '"'; i++; } else if (c === '"') q = false; else f += c; }
    else if (c === '"') q = true;
    else if (c === ",") { row.push(f); f = ""; }
    else if (c === "\n") { row.push(f); rows.push(row); row = []; f = ""; }
    else if (c !== "\r") f += c;
  }
  if (f || row.length) { row.push(f); rows.push(row); }
  return rows;
}

export function trackerRows(root = ROOT) {
  const f = path.join(root, TRACKER_CSV);
  if (!fs.existsSync(f)) return null;
  const [head, ...rest] = parseCsv(fs.readFileSync(f, "utf8"));
  return { head, rows: rest.filter((r) => r.length > 1).map((r) => Object.fromEntries(head.map((h, i) => [h, r[i] || ""]))) };
}

export function renderTracker(t) {
  const by = {}; for (const r of t.rows) by[r.status] = (by[r.status] || 0) + 1;
  const L = ["# AFX Standards Toolkit consolidation tracker", "", "<!-- GENERATED from TOOLKIT_CONSOLIDATION.csv by `node scripts/afx-guard/afx-toolkit.mjs --write-docs`. Edit the CSV. A DONE row needs a merged SHA (or PR number) and a proof command with its output. -->", "",
    `Owner request 2026-11-16: make the AFX Standards Toolkit the source of truth in seven modules, with the CLI, Desktop data, docs, rules and products updated, and prove it.`, "",
    `Status: ${Object.entries(by).map(([k, n]) => `${n} ${k}`).join(", ")} (of ${t.rows.length}).`, "",
    "| id | item | module | status | evidence | proof command | proof output |", "|---|---|---|---|---|---|---|"];
  const c = (x) => String(x).replace(/\|/g, "/").replace(/\n/g, " ");
  for (const r of t.rows) L.push(`| ${r.id} | ${c(r.item)} | ${r.module} | ${r.status} | ${c(r.evidence)} | ${r.proof_command ? "`" + c(r.proof_command) + "`" : ""} | ${c(r.proof_output)} |`);
  return L.join("\n") + "\n";
}

const cap = (s) => s.charAt(0).toUpperCase() + s.slice(1);
const base = (p) => p.replace(/^scripts\/afx-guard\//, "");

export function renderDocs(idx, prod, stages = null) {
  const map = moduleMap(idx);
  const L = [];
  L.push("# AFX Standards Toolkit", "");
  L.push("<!-- GENERATED from scripts/afx-guard/registry/toolkit-index.json by scripts/afx-guard/afx-toolkit.mjs --write-docs. Edit the index, not this file. `afx-toolkit.mjs --check` fails when it drifts. -->", "");
  L.push("The **AFX Standards Toolkit** is the single source of truth for how AFX works: the machines, the projects, the workflows, the rules and guardrails, the agents, the knowledge and the kits. It was named by the owner on 2026-10-13 and settled as **AFX Standards Toolkit** on 2026-10-14; on 2026-11-16 the owner asked to consolidate, merge and align everything into one map of seven modules. It is built for internal use, and parts of it can be sold or licensed through AFX Standards.", "");
  L.push("Every script, registry, hook, test and process document in `scripts/afx-guard` and the hub docs that define process has one entry in the index with a module, an edition and what it is. `afx toolkit` prints this map; `afx toolkit --json` is the same data for AFX Desktop.", "");
  L.push("| Edition | Meaning |", "|---|---|", "| **internal** | AFX people and agents only. Never ships. |", "| **licensable** | Can be offered through AFX Standards once packaged and listed. Listing is a separate step: see the products page. |", "| **both** | Used internally and also offered (for example the rules). |", "");
  L.push("**Boundary rule (owner 2026-11-16):** what a tool reads decides its edition. A tool that reads AFX's own infrastructure (the fleet and machine registries, replit-hosts, prod-approval tokens, the board, owner decisions, peer sessions) is internal. A tool that, once a customer installs it, reads only that customer's own project or machine (preflight, hooks, rules check, gate, land engine) is licensable. `afx-toolkit.mjs --check` fails on a licensable entry that reads AFX infrastructure, and on any private-tier part marked licensable.", "");
  L.push("## The seven modules", "");
  L.push("| Module | Edition | Holds | What can be licensed | Parts (internal / licensable / both) | Command |", "|---|---|---|---|---|---|");
  for (const m of map) {
    const c = m.counts;
    L.push(`| **${m.name}** | ${m.edition} | ${m.holds} | ${m.licensable} | ${c.total} (${c.internal} / ${c.licensable} / ${c.both}) | ${m.commands.map((x) => `\`${x.cmd}\``).join(", ") || "none"} |`);
  }
  L.push("");
  L.push("## Vocabulary", "");
  L.push("| Word | Means | Examples |", "|---|---|---|");
  L.push("| **Rule** | A written requirement | Operating standard, the `AGENTS.md` block |");
  L.push("| **Guardrail** | A rule enforced by a mechanism | Policy hook, `afx-land.sh` gate, ratchet, preflight, `cd` lint |");
  L.push("| **Capacity guardrail** | A guardrail that limits how much work runs at once or how much it may spend (gate slots, agent ceilings, load waits, timeouts, model budget). Three classes: **throughput cap** (self-imposed, raised or removed by owner decision), **safety limit** (derived from measured RAM, swap, CPU or load, never a hand number), **spend guard** (tokens, models and paid services; the owner sets it). Lives in the Guardrails module; command `afx guard capacity` (alias `afx capacity`) | `afx-capacity.sh` slots, `max_agents`, load waits, gate watchdog timeouts, `afx-agent-budget.mjs` |");
  L.push("| **Practice** | A rule with no mechanism yet | Operating standard section 7, items 2 and 4 |");
  L.push("| **Tool** | A helper that enforces nothing | `afx-doc-drift.sh`, `afx-presence.sh` |");
  L.push("| **Registry** | Data a tool reads | `registry/fleet.json`, `registry/projects.json` |");
  L.push("| **Kit** | A bundle of template code or docs from afx-template | auth kit, group polls, design system |");
  L.push("| **AFX Guard** | All guardrails and tools together | `scripts/afx-guard`, `~/.claude/hooks/afx-guard` |");
  L.push("| **Registry package** | A library published to the GitHub Packages registry | `@scope/api-kit` |", "");
  L.push("Practices graduate into guardrails when someone builds the mechanism.", "");
  for (const m of map) {
    const ents = idx.entries.filter((e) => e.module === m.id);
    L.push(`## ${m.name}`, "", `**Edition:** ${m.edition}. **Holds:** ${m.holds}.`, "", `**Licensable:** ${m.licensable}`, "");
    if (m.commands.length) { L.push("Commands:", ""); for (const c of m.commands) L.push(`- \`${c.cmd}\`${c.alias ? ` (alias \`${c.alias}\`)` : ""}: ${c.what}`); L.push(""); }
    const kinds = Object.entries(m.counts.byKind).sort().map(([k, n]) => `${n} ${k}`).join(", ");
    L.push(`Parts: ${m.counts.total} (${kinds}). Full list: \`afx ${m.id === "workflows" ? "workflow" : m.id} parts\` or \`afx toolkit --module ${m.id}\`.`, "");
    const sell = ents.filter((e) => e.edition !== "internal" && e.kind !== "test");
    if (sell.length) {
      L.push("Licensable or both:", "");
      const byKind = {};
      for (const e of sell) (byKind[e.kind] = byKind[e.kind] || []).push(e);
      for (const k of Object.keys(byKind).sort()) {
        const names = byKind[k].map((e) => `\`${e.repo ? e.repo + ":" : ""}${base(e.path)}\`${e.status === "planned" ? " (planned)" : ""}`);
        L.push(`- ${k} (${names.length}): ${names.join(", ")}`);
      }
      L.push("");
    }
    const docs = ents.filter((e) => e.what && !e.repo && !e.path.startsWith(GUARD));
    if (docs.length) { L.push("Process documents:", ""); for (const e of docs) L.push(`- \`${e.path.replace("artifacts/afx-website/docs/", "docs/")}\` (${e.edition}): ${e.what}`); L.push(""); }
  }
  L.push("## Products and services", "", `The licensable modules are presented as AFX Standards products and services on [AFX-STANDARDS-TOOLKIT-PRODUCTS.md](products/standards/AFX-STANDARDS-TOOLKIT-PRODUCTS.md). Anything not yet sellable is marked planned there.`, "");
  L.push("## Reference", "", "The packages, MCP, skills and integration-status tables that used to be this page are in [AFX_TOOLKIT_REFERENCE.md](AFX_TOOLKIT_REFERENCE.md).", "");
  L.push("## How to change this map", "", "1. Add or move a script: add an entry to `scripts/afx-guard/registry/toolkit-index.json` (module, edition, kind, `cli` if it has a command).", "2. Run `node scripts/afx-guard/afx-toolkit.mjs --write-docs`, then `node scripts/afx-guard/afx-toolkit.mjs --check` (it is in the hub gate row).", "3. A licensable entry must not read AFX infrastructure; mark such parts internal with `readsInfra`.", "");

  const P = [];
  P.push("# AFX Standards: Toolkit products and services", "");
  P.push("<!-- GENERATED from scripts/afx-guard/registry/toolkit-products.json and toolkit-index.json by scripts/afx-guard/afx-toolkit.mjs --write-docs. Edit the registries, not this file. -->", "");
  P.push("How the licensable modules of the [AFX Standards Toolkit](../../AFX_TOOLKIT.md) map to what AFX Standards lists. This page does not claim anything is live or sold. Status words: **available** (shipped, with checkable evidence), **early access** (a catalog SKU exists and is marked early access), **listed** (present in the catalog code; a sale is not verified here), **planned** (not sellable yet).", "");
  P.push("The \"Toolkit\" subscription plans (Pro, Team, Venture, Enterprise) on `/products/toolkit` are the existing AFX Standards plan catalog. The AFX Standards Toolkit on this page is the umbrella for the whole internal system and its licensable parts.", "");
  P.push("| Product or service | Type | Modules | Status | What | Evidence |", "|---|---|---|---|---|---|");
  const label = { available: "available", early_access: "available, early access", listed: "listed", planned: "planned" };
  for (const p of prod.products) P.push(`| ${p.name} | ${p.kind} | ${p.modules.map((x) => cap(x)).join(", ")} | ${label[p.status]} | ${p.what} | ${p.evidence.replace(/\|/g, "/")} |`);
  P.push("", "## By module", "", "| Module | Edition | Offered as |", "|---|---|---|");
  for (const m of map) { const offered = prod.products.filter((p) => p.modules.includes(m.id)).map((p) => `${p.name} (${label[p.status]})`); P.push(`| ${m.name} | ${m.edition} | ${offered.join("; ") || "nothing: internal only"} |`); }
  P.push("", "## Excluded: internal only", "", "| Module | Part | Why |", "|---|---|---|");
  for (const x of prod.excludes) P.push(`| ${cap(x.module)} | ${x.part || "the whole module"} | ${x.why} |`);
  P.push("");
  // website data: public parts only (no internal-only module parts, nothing that reads AFX infrastructure)
  const families = map.map((m) => {
    const sell = idx.entries.filter((e) => e.module === m.id && e.edition !== "internal" && e.kind !== "test" && !e.readsInfra);
    const products = prod.products.filter((p) => p.modules.includes(m.id));
    const byKind = {}; for (const e of sell) byKind[e.kind] = (byKind[e.kind] || 0) + 1;
    return { id: m.id, name: m.name, does: m.holds, licensable: m.licensable, offered: products.length > 0 && sell.length > 0, partCounts: byKind,
      parts: sell.filter((e) => e.kind !== "rule").slice(0, 6).map((e) => base(e.path).replace(/^.*\//, "")),
      products: products.map((p) => ({ id: p.id, name: p.name, kind: p.kind, tier: p.tier, status: p.status, what: p.what, evidence: p.evidence })) };
  });
  const ts = `// GENERATED by scripts/afx-guard/afx-toolkit.mjs --write-docs from registry/toolkit-index.json and toolkit-products.json. Do not edit.\n// Public parts only: Fleet and anything that reads AFX infrastructure are never listed.\nexport type ToolkitProductStatus = "available" | "early_access" | "listed" | "planned";\nexport interface ToolkitFamilyProduct { id: string; name: string; kind: string; tier: string; status: ToolkitProductStatus; what: string; evidence: string }\nexport interface ToolkitFamily { id: string; name: string; does: string; licensable: string; offered: boolean; partCounts: Record<string, number>; parts: string[]; products: ToolkitFamilyProduct[] }\nexport const TOOLKIT_FAMILIES: ToolkitFamily[] = ${JSON.stringify(families, null, 2)};\nexport const TOOLKIT_EXCLUDES: { module: string; part?: string; why: string }[] = ${JSON.stringify(prod.excludes, null, 2)};\n`;
  return { [DOC_MAP]: L.join("\n"), [DOC_PRODUCTS]: P.join("\n"), [DATA_TS]: ts, ...(stages ? { [DOC_SDLC]: renderSdlc(idx, stages).doc } : {}) };
}

// Rewrite the generated block between the markers in the playbook index (text outside the markers is never touched).
function writePlaybookBlock(idx, stages, quiet) {
  if (!stages) return;
  const f = path.join(ROOT, PLAYBOOK_INDEX);
  if (!fs.existsSync(f)) return;
  const cur = fs.readFileSync(f, "utf8");
  const next = applyBlock(cur, renderSdlc(idx, stages).block);
  if (next === null) { console.log(`afx-toolkit: ${PLAYBOOK_INDEX} has no AFX-SDLC-ENFORCEMENT markers; block not written`); return; }
  if (next !== cur) { fs.writeFileSync(f, next); console.log(`wrote ${PLAYBOOK_INDEX} (enforcement block)`); } else if (!quiet) console.log(`unchanged ${PLAYBOOK_INDEX} (enforcement block)`);
}

function textMap(map) {
  const out = [`AFX Standards Toolkit: ${map.length} modules, ${map.reduce((n, m) => n + m.counts.total, 0)} indexed parts (afx toolkit --json for data, afx toolkit --module <id> for parts)`, ""];
  const w = (s, n) => (s + " ".repeat(n)).slice(0, n);
  out.push(`${w("Module", 11)}${w("Edition", 11)}${w("Parts", 7)}${w("Int", 6)}${w("Lic", 6)}${w("Both", 6)}Commands`);
  for (const m of map) out.push(`${w(m.name, 11)}${w(m.edition, 11)}${w(String(m.counts.total), 7)}${w(String(m.counts.internal), 6)}${w(String(m.counts.licensable), 6)}${w(String(m.counts.both), 6)}${m.commands.map((c) => c.cmd).join(", ")}`);
  return out.join("\n");
}

function main(argv) {
  const has = (f) => argv.includes(f);
  const idx = loadIndex();
  if (has("--check")) {
    const { errors, notes, warnings, onDisk } = check();
    for (const e of notes) console.log(e);
    for (const e of warnings) console.log(e);
    for (const e of errors) console.log(e);
    console.log(errors.length ? `afx-toolkit: ${errors.length} problem(s)` : `afx-toolkit: OK (${onDisk.length} files indexed, ${idx.entries.length} entries, 7 modules)`);
    return errors.length ? 1 : 0;
  }
  if (has("--sync")) {
    const r = syncIndex(idx);
    for (const e of r.added) console.log(`afx-toolkit: indexed ${e.path} as ${e.module}/${e.kind} (internal, inferred)`);
    for (const e of r.removed) console.log(`afx-toolkit: removed dead entry ${e.path}`);
    if (r.added.length || r.removed.length) fs.writeFileSync(path.join(ROOT, INDEX), serializeIndex(r.idx));
    const prod = JSON.parse(read(PRODUCTS));
    const stages = loadStages();
    writePlaybookBlock(r.idx, stages, true);
    for (const [rel, text] of Object.entries(renderDocs(r.idx, prod, stages))) { const f = path.join(ROOT, rel); fs.mkdirSync(path.dirname(f), { recursive: true }); if (!fs.existsSync(f) || fs.readFileSync(f, "utf8") !== text) { fs.writeFileSync(f, text); console.log(`wrote ${rel}`); } }
    const t = trackerRows();
    if (t) { const f = path.join(ROOT, TRACKER_MD), text = renderTracker(t); if (!fs.existsSync(f) || fs.readFileSync(f, "utf8") !== text) { fs.writeFileSync(f, text); console.log(`wrote ${TRACKER_MD}`); } }
    console.log(`afx-toolkit: sync ${r.added.length} added, ${r.removed.length} removed`);
    return 0;
  }
  if (has("--write-docs")) {
    const prod = JSON.parse(read(PRODUCTS));
    const stages = loadStages();
    writePlaybookBlock(idx, stages, false);
    for (const [rel, text] of Object.entries(renderDocs(idx, prod, stages))) { fs.mkdirSync(path.dirname(path.join(ROOT, rel)), { recursive: true }); fs.writeFileSync(path.join(ROOT, rel), text); console.log(`wrote ${rel}`); }
    const t = trackerRows();
    if (t) { fs.writeFileSync(path.join(ROOT, TRACKER_MD), renderTracker(t)); console.log(`wrote ${TRACKER_MD}`); }
    return 0;
  }
  if (has("--sdlc-gaps")) {
    const stages = loadStages();
    if (!stages) { console.error(`afx-toolkit: ${STAGES} is missing`); return 2; }
    const g = sdlcGaps(idx, stages);
    console.log(`SDLC requirements: ${g.counts.requirements}; enforced ${g.counts.enforced}, advisory ${g.counts.advisory}, report ${g.counts.report}, prose-only ${g.counts.proseOnly}`, "");
    console.log(`Prose-only requirements (${g.proseOnly.length}): no toolkit entry covers them`);
    for (const r of g.proseOnly) console.log(`  PROSE-ONLY ${r.id}: ${r.text}`);
    console.log("", `Enforcers no requirement references (${g.unreferenced.length}): entries with an enforcement whose covers names nothing`);
    for (const p of g.unreferenced) console.log(`  UNREFERENCED ${p}`);
    return 0;
  }
  if (has("--unindexed")) {
    const indexed = new Set(idx.entries.map((e) => e.path));
    for (const f of walk(path.join(ROOT, GUARD)).map((x) => `${GUARD}/${x}`)) if (!indexed.has(f)) console.log(f);
    return 0;
  }
  const mi = argv.indexOf("--module");
  const map = moduleMap(idx);
  if (mi !== -1) {
    const id = argv[mi + 1];
    const m = map.find((x) => x.id === id || x.name.toLowerCase() === String(id).toLowerCase());
    if (!m) { console.error(`afx toolkit: unknown module "${id}" (${MODULE_IDS.join(", ")})`); return 2; }
    const ents = idx.entries.filter((e) => e.module === m.id);
    if (has("--json")) { console.log(JSON.stringify({ ...m, entries: ents }, null, 2)); return 0; }
    console.log(`${m.name} (${m.edition}): ${m.holds}`);
    console.log(`Licensable: ${m.licensable}`, "");
    for (const e of ents) if (e.kind !== "test") console.log(`${e.edition.padEnd(10)} ${e.kind.padEnd(9)} ${e.repo ? e.repo + ":" : ""}${base(e.path)}${e.cli ? `   (${e.cli})` : ""}`);
    console.log(`\n${m.counts.total} parts incl. ${m.counts.byKind.test || 0} tests (tests not listed)`);
    return 0;
  }
  if (has("--json")) { console.log(JSON.stringify(map, null, 2)); return 0; }
  if (has("--help") || has("-h")) { console.log(fs.readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1, 11).map((l) => l.replace(/^\/\/ ?/, "")).join("\n")); return 0; }
  console.log(textMap(map));
  return 0;
}

const isMain = () => { try { return !!process.argv[1] && fs.realpathSync(fileURLToPath(import.meta.url)) === fs.realpathSync(process.argv[1]); } catch { return false; } };
if (isMain()) process.exit(main(process.argv.slice(2)));
