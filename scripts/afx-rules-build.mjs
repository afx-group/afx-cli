#!/usr/bin/env node
// afx-rules-build.mjs: build every rules artifact from the modular section files (no dependencies, no network, no model calls).
//   node afx-rules-build.mjs --write    regenerate the outputs below
//   node afx-rules-build.mjs --check    exit 1 if any output is out of date or the lint finds a problem (read-only)
//   node afx-rules-build.mjs --lint     only the lint
//   node afx-rules-build.mjs --list     print the registry as a table
// Sources (edit these, never the outputs):
//   agent-rules/sections/NN-slug.md   one rule section: a JSON comment line, then the FULL text, then optionally
//                                     "<!-- block-short -->" and a SHORT text that the generated block uses instead of the full text
//   agent-rules/profiles/<name>.md    what differs on one machine or tool (a JSON comment line, then the text)
// Outputs:
//   agent-rules/afx-agent-rules.template.md   the block every repo renders into AGENTS.md, replit.md, CONVENTIONS.md, Cursor and Copilot files
//   agent-rules/rules-registry.json           machine-readable registry (sections, rule ids, status, enforcer, profiles); read by the MCP server
//   agent-rules/generated/CLAUDE.<profile>.md the per-machine ~/.claude/CLAUDE.md content (installed by afx-claude-md-install.sh)
//   <docs>/rules/CORE.md                      the human-readable full rules: registry table plus the full text of every section
// Design: docs/rules/README.md. Paths are resolved from this file's location, never from a user name or machine.
import { realpathSync } from "node:fs";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const AR = path.join(HERE, "agent-rules");
const ROOT = path.resolve(HERE, "..", "..");
const CORE_MD = path.join(ROOT, "artifacts", "afx-website", "docs", "rules", "CORE.md");

const META_RE = /^<!-- afx-(rule-section|rule-profile) (\{.*\}) -->\n/;
const SHORT_MARK = "<!-- block-short -->";

export function parseFile(file) {
  const raw = fs.readFileSync(file, "utf8");
  const m = META_RE.exec(raw);
  if (!m) return { file, meta: null, full: raw.replace(/\n+$/, ""), short: null };
  let body = raw.slice(m[0].length).replace(/\n+$/, "");
  let short = null;
  const i = body.indexOf("\n" + SHORT_MARK + "\n");
  if (i >= 0) { short = body.slice(i + SHORT_MARK.length + 2).replace(/\n+$/, ""); body = body.slice(0, i); }
  // A marker on the last line with nothing after it = CORE.md-only section (empty short; renderTemplate skips it).
  else if (body.endsWith("\n" + SHORT_MARK)) { short = ""; body = body.slice(0, -(SHORT_MARK.length + 1)); }
  return { file, meta: JSON.parse(m[2]), full: body, short };
}

export function loadAll(ar = AR) {
  const dir = (d) => (fs.existsSync(path.join(ar, d)) ? fs.readdirSync(path.join(ar, d)).filter((f) => f.endsWith(".md")).sort() : []);
  const header = parseFile(path.join(ar, "sections", "00-header.md"));
  const sections = dir("sections").filter((f) => f !== "00-header.md").map((f) => ({ name: f, ...parseFile(path.join(ar, "sections", f)) }));
  const profiles = dir("profiles").map((f) => ({ name: f, ...parseFile(path.join(ar, "profiles", f)) }));
  return { header, sections, profiles };
}

// Runtime sections (2026-11-04): marker lines <!-- runtime:claude|replit|all --> in the template choose what each rendered file gets
// (afx-agent-rules-sync.sh): shared text plus that runtime's sections. runtimeText(text, rt) is that rendering; rt "shared" keeps only shared text.
const RUNTIME_RE = /^<!-- runtime:(claude|replit|all) -->[ \t\r]*$/;
export function runtimeText(text, rt) {
  let cur = "all";
  return text.split("\n").filter((l) => { const m = RUNTIME_RE.exec(l); if (m) { cur = m[1]; return false; } return cur === "all" || cur === rt; }).join("\n");
}
export function renderTemplate({ header, sections }) {
  // A section with an empty <!-- block-short --> is CORE.md-only: it adds nothing (not even a blank line) to the generated block.
  return header.full + "\n\n" + sections.map((s) => s.short ?? s.full).filter((t) => t.trim() !== "").join("\n\n") + "\n";
}

export function buildRegistry({ sections, profiles }) {
  const bytes = (t) => Buffer.byteLength(t, "utf8");
  return {
    schema: 1,
    generatedBy: "scripts/afx-guard/afx-rules-build.mjs",
    note: "Generated. Edit scripts/afx-guard/agent-rules/sections/*.md and profiles/*.md, then run afx-rules-build.mjs --write.",
    sections: sections.map((s) => ({
      slug: s.meta.slug, title: s.meta.title, ids: s.meta.ids, status: s.meta.status, enforcer: s.meta.enforcer, applies: s.meta.applies,
      file: `scripts/afx-guard/agent-rules/sections/${s.name}`, blockMode: s.short ? "short" : "full",
      bytesFull: bytes(s.full), bytesBlock: bytes(s.short ?? s.full),
    })),
    profiles: profiles.map((p) => ({ name: p.meta.name, kind: p.meta.kind, registryKey: p.meta.registryKey ?? null, summary: p.meta.summary, file: `scripts/afx-guard/agent-rules/profiles/${p.name}` })),
  };
}

export function renderProfileClaude(p, all) {
  const rows = all.sections.map((s) => `- ${s.meta.ids.join(", ")}: ${s.meta.title}`).join("\n");
  return [
    `<!-- AFX-CLAUDE-MD:BEGIN profile=${p.meta.name} generated by afx-rules-build.mjs; do not edit this block -->`,
    `# AFX rules for this ${p.meta.kind} (profile: ${p.meta.name})`,
    ``,
    `One rule set for every machine and tool. Order when sources disagree: the owner's typed words this session, then CORE, then the repo's own`,
    `\`CLAUDE.md\` / \`AGENTS.md\` for repo specifics, then a skill, then memory. A dated rules file never overrides CORE; memory is context, not a rule source.`,
    ``,
    `Start every session with \`afx brief\` (it names the machine, whether the folder is an approved place to work, and the next command).`,
    `CORE (full text, rule ids, enforcers): hub \`artifacts/afx-website/docs/rules/CORE.md\`. Each repo also carries the generated block in \`AGENTS.md\`.`,
    `Rule sections: `,
    rows,
    ``,
    `## This machine`,
    p.full,
    `<!-- AFX-CLAUDE-MD:END -->`,
    ``,
  ].join("\n");
}

export function renderCore(all, reg) {
  const out = [];
  out.push("# AFX CORE rules", "",
    "Generated by `scripts/afx-guard/afx-rules-build.mjs` from `scripts/afx-guard/agent-rules/sections/`. Do not edit this file; edit a section and rebuild.", "",
    "Machine-agnostic and tool-agnostic: no user names, no absolute paths, no machine names. What differs per machine lives in a profile",
    "(`scripts/afx-guard/agent-rules/profiles/`) and in the registry (`scripts/afx-guard/registry/`, `machine.conf`). The reasoning behind each rule stays in the dated",
    "files under `ops/readiness/_readiness/`, which are history, not current rules.", "",
    "**Conflict order:** the owner's typed words this session, then CORE, then the repo's own `CLAUDE.md` / `AGENTS.md` for repo specifics, then a skill, then memory.", "",
    "**Status:** `guardrail` = a mechanism enforces it; `practice` = a rule with no mechanism yet; `mixed` = part of it is enforced. IDs R18 to R45 are the owner-numbered rules;",
    "`U-nn` ids are provisional for rules that had no number.", "",
    "## Registry", "", "| Section | Rule ids | Status | Enforcer | Applies |", "|---|---|---|---|---|");
  for (const s of reg.sections) out.push(`| ${s.title} | ${s.ids.join(", ")} | ${s.status} | ${s.enforcer} | ${s.applies} |`);
  out.push("", "## Profiles", "", "| Profile | Kind | Summary |", "|---|---|---|");
  for (const p of reg.profiles) out.push(`| \`${p.name}\` | ${p.kind} | ${p.summary} |`);
  out.push("", "## Rules (full text)", "");
  for (const s of all.sections) out.push(s.full.replace(/^### /, "### "), "");
  out.push("## Profile text", "");
  for (const p of all.profiles) out.push(`### ${p.meta.name}`, "", p.full, "");
  return out.join("\n").replace(/\n+$/, "\n");
}

// ---- lint -----------------------------------------------------------------------------------------------------------
const ABS_HOME = /(\/Users\/[A-Za-z0-9_.-]+|C:\\Users\\[A-Za-z0-9_.-]+|\/home\/[a-z][A-Za-z0-9_.-]*\/)/;
const ID_RE = /^(R\d{2}|U-\d{2})$/;
const PATH_RE = /`((?:scripts|ops|artifacts|docs|\.claude)\/[A-Za-z0-9_./-]+\.(?:sh|mjs|json|md|txt|ts))`/g;

export function lint(all, root = ROOT) {
  const errs = [];
  const declared = new Set(); const seenSlug = new Set();
  for (const s of all.sections) {
    const where = `sections/${s.name}`;
    if (!s.meta) { errs.push(`${where}: missing the afx-rule-section JSON comment`); continue; }
    for (const k of ["slug", "title", "ids", "status", "enforcer", "applies"]) if (s.meta[k] == null) errs.push(`${where}: meta.${k} missing`);
    if (seenSlug.has(s.meta.slug)) errs.push(`${where}: duplicate slug ${s.meta.slug}`); seenSlug.add(s.meta.slug);
    if (!["guardrail", "practice", "mixed", "retired"].includes(s.meta.status)) errs.push(`${where}: bad status ${s.meta.status}`);
    for (const id of s.meta.ids || []) { if (!ID_RE.test(id)) errs.push(`${where}: bad id ${id}`); declared.add(id); }
    if (!/^### /.test(s.full)) errs.push(`${where}: text must start with a ### heading`);
    if (s.short && !/^### /.test(runtimeText(s.short, "claude").replace(/^\n+/, "")) && !/^### /.test(runtimeText(s.short, "replit").replace(/^\n+/, ""))) errs.push(`${where}: short text must start with a ### heading`);
  }
  const texts = [["sections/00-header.md", all.header.full], ...all.sections.map((s) => [`sections/${s.name}`, s.full + "\n" + (s.short ?? "")]), ...all.profiles.map((p) => [`profiles/${p.name}`, p.full])];
  for (const [where, t] of texts) {
    t.split("\n").forEach((line, i) => {
      if (ABS_HOME.test(line) && !/name-lint: ok|e\.g\.|example/i.test(line)) errs.push(`${where}:${i + 1}: absolute home path (use the registry, \`afx-where-am-i.sh\` or a placeholder): ${line.trim().slice(0, 90)}`);
    });
    for (const m of t.matchAll(/\bR(\d{2})\b/g)) if (!declared.has("R" + m[1]) && where.startsWith("sections/")) errs.push(`${where}: mentions R${m[1]}, which no section declares in ids`);
    for (const m of t.matchAll(PATH_RE)) {
      const p = m[1]; if (/[<*>]/.test(p) || p.startsWith("docs/design/") || p.endsWith("docs/rules/CORE.md")) continue; // per-app design docs; CORE.md is an output of this build
      if (!fs.existsSync(path.join(root, p)) && !fs.existsSync(path.join(root, "artifacts", "afx-website", p))) errs.push(`${where}: path does not exist in the hub: ${p}`);
    }
  }
  // Dead ends (owner 2026-11-04: Replit agents lost time to rules that named a command not installed where they run). A bare
  // `afx-*.sh` command named in any rule text must be a hub script, and `afx-ai` (a Mac-only entry point) may appear only on a
  // line that says it is Mac advice, so no Replit-facing rule tells an agent to run something it cannot.
  const guardDir = path.join(root, "scripts", "afx-guard");
  for (const [where, t] of texts) {
    t.split("\n").forEach((line, i) => {
      for (const m of line.matchAll(/`(afx-[a-z0-9-]+\.(?:sh|mjs))[ `]/g)) {
        if (!fs.existsSync(path.join(guardDir, m[1])) && !fs.existsSync(path.join(guardDir, "claude-hooks", m[1])) && !fs.existsSync(path.join(root, "scripts", m[1]))) errs.push(`${where}:${i + 1}: command does not exist in the hub: ${m[1]}`);
      }
      if (/`afx-ai\b/.test(line) && !/Mac (advice|only)/i.test(line) && (where.startsWith("profiles/replit") || /replit/i.test(line))) errs.push(`${where}:${i + 1}: names \`afx-ai\` (Mac only) in Replit guidance without saying it is Mac advice: ${line.trim().slice(0, 90)}`);
    });
  }
  // Context budget (owner 2026-10-29: agents burn turns re-reading rules). The block every repo loads must stay short; long text
  // belongs in a section's full form (CORE.md), reached by a pointer. AFX_BLOCK_BUDGET overrides for a deliberate, reviewed raise.
  const budget = Number(process.env.AFX_BLOCK_BUDGET || 17408); // 15616 + 512 (2026-11-16: R73 capacity guardrails and R74 toolkit modules each add a short line) + 512 (2026-11-24: R81 Neon dev phase and R82 fast landings each add a short line) + 256 (2026-11-29: R87 speed extends the U-22 short line) + 256 (2026-11-29: R88 sprint stamped by the tools adds a short line) + 256 (2026-12-02: R92 summary table adds a short line)
  // each runtime renders its own file, so the budget applies to the largest rendering (markers and the other runtime's text are not loaded)
  // The Replit Agent rendering has its own budget: that agent runs with no hooks, so its rules block is its only guard. 2026-11-30: +2560 for the
  // six-step Replit top section and lifecycle lines of the Replit Agent rules v2 (hub Replit Agent review 2026-11-29). AFX_BLOCK_BUDGET_REPLIT overrides.
  const budgetReplit = Number(process.env.AFX_BLOCK_BUDGET_REPLIT || budget + 2560);
  for (const rt of ["shared", "claude", "replit"]) {
    const bytes = Buffer.byteLength(runtimeText(renderTemplate(all), rt), "utf8"), cap = rt === "replit" ? budgetReplit : budget;
    if (bytes > cap) errs.push(`block: ${bytes} bytes (${rt} rendering) is over the ${cap}-byte context budget; give the longest sections a <!-- block-short --> form`);
  }
  for (const p of all.profiles) { if (!p.meta) errs.push(`profiles/${p.name}: missing the afx-rule-profile JSON comment`); else for (const k of ["name", "kind", "summary"]) if (!p.meta[k]) errs.push(`profiles/${p.name}: meta.${k} missing`); }
  return errs;
}

// ---- main -----------------------------------------------------------------------------------------------------------
function outputs(all) {
  const reg = buildRegistry(all);
  const outs = new Map();
  outs.set(path.join(AR, "afx-agent-rules.template.md"), renderTemplate(all));
  outs.set(path.join(AR, "rules-registry.json"), JSON.stringify(reg, null, 2) + "\n");
  for (const p of all.profiles) outs.set(path.join(AR, "generated", `CLAUDE.${p.meta.name}.md`), renderProfileClaude(p, all));
  outs.set(CORE_MD, renderCore(all, reg));
  return outs;
}

function main(argv) {
  const mode = argv.includes("--write") ? "write" : argv.includes("--check") ? "check" : argv.includes("--lint") ? "lint" : argv.includes("--list") ? "list" : "";
  if (!mode) { console.error("usage: afx-rules-build.mjs --write | --check | --lint | --list"); return 2; }
  const all = loadAll();
  if (mode === "list") { for (const s of buildRegistry(all).sections) console.log(`${s.ids.join(",").padEnd(34)} ${s.status.padEnd(9)} ${String(s.bytesBlock).padStart(5)}B  ${s.title}`); return 0; }
  const errs = lint(all);
  if (mode === "lint") { errs.forEach((e) => console.log("LINT " + e)); console.log(`afx-rules-build lint: ${errs.length} problem(s)`); return errs.length ? 1 : 0; }
  const outs = outputs(all);
  if (mode === "write") {
    if (errs.length) { errs.forEach((e) => console.log("LINT " + e)); console.error("afx-rules-build: fix the lint problems first"); return 1; }
    for (const [f, t] of outs) { fs.mkdirSync(path.dirname(f), { recursive: true }); if (!fs.existsSync(f) || fs.readFileSync(f, "utf8") !== t) { fs.writeFileSync(f, t); console.log("wrote " + path.relative(ROOT, f)); } }
    return 0;
  }
  let bad = errs.length; errs.forEach((e) => console.log("LINT " + e));
  for (const [f, t] of outs) if (!fs.existsSync(f) || fs.readFileSync(f, "utf8") !== t) { console.log("STALE " + path.relative(ROOT, f)); bad++; }
  console.log(bad ? `afx-rules-build: ${bad} problem(s); run: node scripts/afx-guard/afx-rules-build.mjs --write` : "afx-rules-build: outputs current, lint clean");
  return bad ? 1 : 0;
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) process.exit(main(process.argv.slice(2)));
