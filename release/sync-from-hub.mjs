#!/usr/bin/env node
// sync-from-hub.mjs: regenerate this repo's bundled tree (scripts/, bin/, GUARD_VERSION.json, CHECKSUMS, VERSION, package.json,
// homebrew/, winget/, README, LICENSE, NOTICE, install.sh) from a LANDED ref of the hub. It does not duplicate the hub's build:
// it extracts packages/afx-guard and scripts/afx-guard from `git archive <ref>` into a temp folder and runs the hub's own
// export-public.mjs (which runs build.mjs --tier core and the public-export gates) there.
//
//   node release/sync-from-hub.mjs --hub <hub clone> [--ref origin/main] --version X.Y.Z [--release-out <dir>] [--dry-run]
//
// --hub        hub clone (default: $AFX_HUB, else ../afx-hub, else ../afx-holding-group)
// --ref        hub ref to build from (default origin/main). Refused unless it is an ancestor of the hub's origin/main (landed).
// --version    release version to stamp (default: the current VERSION file)
// --release-out  also keep the deterministic release tarball + .sha256 in this folder (for the GitHub release asset)
// --dry-run    build and report what would change; write nothing into this repo
// Never publishes, tags or pushes. Files here that the export does not produce (.github/, release/, CHANGELOG.md) are left alone.
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const arg = (n) => { const i = process.argv.indexOf(n); return i === -1 ? undefined : process.argv[i + 1]; };
const flag = (n) => process.argv.includes(n);
const die = (m, c = 2) => { console.error(`sync-from-hub: ${m}`); process.exit(c); };
const git = (hub, ...a) => execFileSync("git", ["-C", hub, ...a], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();

const hub = resolve(arg("--hub") || process.env.AFX_HUB || [join(repo, "../afx-hub"), join(repo, "../afx-holding-group")].find(existsSync) || die("no hub clone found (use --hub)"));
const ref = arg("--ref") || "origin/main";
const version = arg("--version") || readFileSync(join(repo, "VERSION"), "utf8").trim();
if (!/^\d+\.\d+\.\d+$/.test(version)) die(`bad version ${version}`);

let sha, date;
try { sha = git(hub, "rev-parse", "--verify", `${ref}^{commit}`); } catch { die(`hub ref not found: ${ref}`); }
// Landed = reachable from the hub's origin/main. A branch tip or unmerged PR commit is refused.
try { git(hub, "merge-base", "--is-ancestor", sha, "origin/main"); } catch { die(`${ref} (${sha.slice(0, 12)}) is not on hub origin/main: refusing an unlanded ref`, 3); }
date = git(hub, "show", "-s", "--format=%cI", sha);

const tmp = mkdtempSync(join(tmpdir(), "afx-cli-sync-"));
const done = () => rmSync(tmp, { recursive: true, force: true });
try {
  // 1. extract only what the hub's exporter needs
  const archive = execFileSync("git", ["-C", hub, "archive", "--format=tar", sha, "packages/afx-guard", "scripts/afx-guard"], { maxBuffer: 512 * 1024 * 1024 });
  const src = join(tmp, "hub");
  mkdirSync(src);
  execFileSync("tar", ["-x", "-C", src], { input: archive });
  // 2. run the hub's own exporter (core tier + gates a-d)
  const out = join(tmp, "out");
  execFileSync(process.execPath, [join(src, "packages/afx-guard/scripts/export-public.mjs"), "--out", out, "--version", version], {
    env: { ...process.env, AFX_GUARD_SRC: join(src, "scripts/afx-guard"), HUB_SHA: sha.slice(0, 12) },
    stdio: "inherit",
  });
  // 3. compare with this repo
  const walk = (d, base = d, o = []) => { for (const n of readdirSync(d).sort()) { const p = join(d, n); statSync(p).isDirectory() ? walk(p, base, o) : o.push(p.slice(base.length + 1).split("\\").join("/")); } return o; };
  const fresh = new Set(walk(out));
  const tracked = execFileSync("git", ["-C", repo, "ls-files"], { encoding: "utf8" }).split("\n").filter(Boolean);
  const managed = tracked.filter((f) => !f.startsWith(".github/") && !f.startsWith("release/") && f !== "CHANGELOG.md");
  const same = (f) => existsSync(join(repo, f)) && readFileSync(join(repo, f)).equals(readFileSync(join(out, f)));
  const added = [...fresh].filter((f) => !managed.includes(f));
  const removed = managed.filter((f) => !fresh.has(f));
  const changed = [...fresh].filter((f) => managed.includes(f) && !same(f));
  console.log(`sync-from-hub: hub ${sha.slice(0, 12)} (${date}) version ${version}: ${added.length} added, ${changed.length} changed, ${removed.length} removed, ${fresh.size - added.length - changed.length} unchanged`);
  for (const [k, l] of [["A", added], ["M", changed], ["D", removed]]) for (const f of l) console.log(`  ${k} ${f}`);
  if (flag("--dry-run")) { console.log("sync-from-hub: dry run, nothing written"); }
  else {
    for (const f of removed) rmSync(join(repo, f), { force: true });
    for (const f of [...added, ...changed]) { mkdirSync(dirname(join(repo, f)), { recursive: true }); cpSync(join(out, f), join(repo, f)); }
    console.log(`sync-from-hub: wrote ${added.length + changed.length} files, removed ${removed.length}`);
  }
  const rel = arg("--release-out");
  if (rel) {
    mkdirSync(resolve(rel), { recursive: true });
    for (const f of readdirSync(`${out}-release`)) cpSync(join(`${out}-release`, f), join(resolve(rel), f));
    console.log(`sync-from-hub: release tarball + sha256 copied to ${resolve(rel)}`);
  }
  writeFileSync(join(tmp, "ok"), "");
} finally { done(); }
