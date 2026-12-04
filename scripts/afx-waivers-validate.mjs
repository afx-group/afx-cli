#!/usr/bin/env node
// afx-waivers-validate.mjs: read-only validator for registry/owner-waivers.json (human form: docs/ops/OWNER_WAIVERS.md).
//   node scripts/afx-guard/afx-waivers-validate.mjs [file]      prints one line per record; exit 1 when a record is malformed
// A waiver is HONOURABLE only when: status ACTIVE, verbatim_quote + recorded_by + recorded_at present, scope.max_concurrent_agents is a
// positive integer that the owner gave (scope.number_source "owner" and that number appears in the quote), scope.machines and
// scope.ventures named ("all" or a list), a review_at or expires_at date that has not passed, and not revoked.
// INCOMPLETE-PENDING-NUMBER records (no owner number yet) are valid RECORDS but never honourable. Importable: validateDoc(doc, now).
import { readFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const STATUSES = ["ACTIVE", "INCOMPLETE-PENDING-NUMBER", "REVOKED", "EXPIRED"];
const NUM_WORDS = { one: 1, two: 2, three: 3, four: 4, five: 5, six: 6, seven: 7, eight: 8, nine: 9, ten: 10, twelve: 12, fifteen: 15, twenty: 20, thirty: 30 };
const isDate = (s) => typeof s === "string" && /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(Date.parse(s + "T00:00:00Z"));
const day = (s) => Date.parse(s + "T00:00:00Z");
const scopeList = (v) => v === "all" || (Array.isArray(v) && v.length > 0 && v.every((x) => typeof x === "string" && x));

// does the quote contain this number (as digits or an English word)? "beyond the 2 limit" does not give 2 as a NEW cap, see below
export function quoteGivesNumber(quote, n) {
  const q = String(quote || "").toLowerCase();
  if (new RegExp(`(^|[^0-9])${n}([^0-9]|$)`).test(q)) return true;
  return Object.entries(NUM_WORDS).some(([w, v]) => v === n && new RegExp(`\\b${w}\\b`).test(q));
}

export function validateRecord(w, now = Date.now()) {
  const errors = [], notes = [];
  const need = (k) => { if (w[k] === undefined || w[k] === null || w[k] === "") errors.push(`missing ${k}`); };
  ["id", "kind", "status", "verbatim_quote", "recorded_by", "recorded_at"].forEach(need);
  if (w.status && !STATUSES.includes(w.status)) errors.push(`status must be one of ${STATUSES.join(", ")}`);
  if (w.recorded_at && !isDate(w.recorded_at)) errors.push("recorded_at must be YYYY-MM-DD");
  const sc = w.scope;
  if (!sc || typeof sc !== "object") errors.push("missing scope");
  else {
    if (!scopeList(sc.machines)) errors.push('scope.machines must be "all" or a non-empty list');
    if (!scopeList(sc.ventures)) errors.push('scope.ventures must be "all" or a non-empty list');
    if (sc.max_concurrent_agents !== null && sc.max_concurrent_agents !== undefined && !(Number.isInteger(sc.max_concurrent_agents) && sc.max_concurrent_agents >= 1)) errors.push("scope.max_concurrent_agents must be a positive integer or null");
  }
  const hasDate = isDate(w.review_at) || isDate(w.expires_at);
  if (!hasDate) errors.push("needs review_at or expires_at (YYYY-MM-DD; default 30 days after recorded_at)");
  else if (isDate(w.recorded_at)) {
    const limit = day(w.recorded_at) + 31 * 86400000;
    const when = isDate(w.expires_at) ? w.expires_at : w.review_at;
    if (day(when) < day(w.recorded_at)) errors.push("review_at/expires_at is before recorded_at");
    else if (isDate(w.review_at) && !isDate(w.expires_at) && day(w.review_at) > limit) notes.push("review_at is more than 30 days out (default is 30)");
  }
  const n = sc?.max_concurrent_agents;
  const hasNumber = Number.isInteger(n) && n >= 1;
  if (w.status === "ACTIVE") {
    if (!hasNumber) errors.push("ACTIVE needs scope.max_concurrent_agents (the owner's number)");
    else {
      if (sc.number_source !== "owner") errors.push('ACTIVE needs scope.number_source "owner": an agent never invents the number');
      if (!quoteGivesNumber(w.verbatim_quote, n)) errors.push(`the quote does not contain the number ${n}`);
    }
  }
  if (w.status === "INCOMPLETE-PENDING-NUMBER" && hasNumber) errors.push("INCOMPLETE-PENDING-NUMBER must not carry a number the owner has not given; set status ACTIVE with number_source owner once they do");
  // honourable?
  let state = "REJECTED";
  if (!errors.length) {
    const end = isDate(w.expires_at) ? w.expires_at : w.review_at;
    if (w.revoked || w.status === "REVOKED") state = "REVOKED";
    else if (w.status === "INCOMPLETE-PENDING-NUMBER") state = "INCOMPLETE";
    else if (w.status === "EXPIRED" || now > day(end) + 86399999) state = "EXPIRED";
    else state = "HONOURABLE";
  }
  return { id: w.id || "(no id)", errors, notes, state, honourable: state === "HONOURABLE" };
}

export function validateInterim(c, now = Date.now()) {
  if (!c) return { present: false, usable: false, errors: [] };
  const errors = [];
  if (!(Number.isInteger(c.max_concurrent_agents) && c.max_concurrent_agents >= 1)) errors.push("interim_ceiling.max_concurrent_agents must be a positive integer");
  if (!c.label || !/not owner-set/i.test(c.label)) errors.push('interim_ceiling.label must say "not owner-set"');
  if (!isDate(c.review_at)) errors.push("interim_ceiling.review_at must be YYYY-MM-DD");
  if (!c.recorded_by) errors.push("interim_ceiling.recorded_by missing");
  const expired = isDate(c.review_at) && now > day(c.review_at) + 86399999;
  return { present: true, usable: !errors.length && !expired, expired, errors, ceiling: c };
}

export function validateDoc(doc, now = Date.now()) {
  const recs = (doc.waivers || []).map((w) => validateRecord(w, now));
  const ids = recs.map((r) => r.id); ids.forEach((id, i) => { if (ids.indexOf(id) !== i) recs[i].errors.push("duplicate id"); });
  return { records: recs, interim: validateInterim(doc.interim_ceiling, now), ok: recs.every((r) => !r.errors.length) };
}

const here = dirname(fileURLToPath(import.meta.url));
if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  const file = process.argv[2] || join(here, "registry", "owner-waivers.json");
  let doc; try { doc = JSON.parse(readFileSync(file, "utf8")); } catch (e) { console.error(`afx-waivers-validate: cannot read ${file}: ${e.message}`); process.exit(2); }
  const now = process.env.AFX_NOW ? Date.parse(process.env.AFX_NOW) : Date.now();
  const r = validateDoc(doc, now);
  for (const x of r.records) console.log(`${x.id}: ${x.state}${x.errors.length ? " (" + x.errors.join("; ") + ")" : ""}${x.notes.length ? " [" + x.notes.join("; ") + "]" : ""}`);
  console.log(`interim ceiling: ${r.interim.present ? (r.interim.usable ? r.interim.ceiling.max_concurrent_agents + " (" + r.interim.ceiling.label + ", review " + r.interim.ceiling.review_at + ")" : "NOT USABLE" + (r.interim.expired ? " (expired)" : "") + " " + r.interim.errors.join("; ")) : "none"}`);
  process.exit(r.ok && (!r.interim.present || !r.interim.errors.length) ? 0 : 1);
}
