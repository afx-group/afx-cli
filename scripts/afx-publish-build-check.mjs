#!/usr/bin/env node
// afx-publish-build-check.mjs: reproduce what Replit's PUBLISH does, in an already checked-out DISPOSABLE directory.
// Normally not run by hand: `afx-remote-ops.sh <venture> publish-build-check [--apply]` ships it to the repl, checks origin/main out into
// ~/gate-publish-<venture>-<ts> and runs it there. It refuses to run inside ~/workspace.
//
//   node afx-publish-build-check.mjs --dir <checkout> [--logs <dir>] [--store-dir <dir>]
//
// Steps (one `PBC_VERDICT <step> PASS|FAIL rc=<n> [detail]` line each, then `PBC_VERDICT overall PASS|FAIL`):
//   install      NO-TTY frozen-lockfile install with the pinned pnpm (CI unset, stdin /dev/null, stdout a file). Fails on rc!=0,
//                ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY or any ELIFECYCLE (Health, 2026-10-29).
//   reinstall    the same install again over the existing node_modules (the automatic package-install phase meets a populated tree).
//   build:<id>   (env = [services.env] + [services.production.build.env]; ASSUMPTION: Publish passes [services.env] to the build)
//                every production build declared in `.replit` [deployment] build and in each `.replit-artifact/artifact.toml`
//                [services.production] build (string, argv array or [services.production.build] args + env). Fails on rc!=0 or on any
//                "Cannot find module" in the output even at rc 0 (HTR expo export / metro-runtime, 2026-10-29).
//   outputs:<id> publicDir exists and holds a non-empty file.
//   entry:<id>   the first file the production run command hands to node (and its --import/--require preloads) exists and is non-empty.
// postBuild runs in the throwaway dir with the .replit env Replit would give it (see deploymentEnv); a pnpm store prune is SKIPPED (shared stores). Absolute /home/runner/workspace and ~/workspace paths in build commands are
// rewritten to --dir so a declared `rm -rf /home/runner/workspace/...` can only hit the disposable checkout.
// Prints the first 20 lines of the failure (from the first error match) with secret-looking values masked; never prints env values.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

// ---------------------------------------------------------------- minimal TOML reader (what .replit / artifact.toml use)
export function parseToml(text) {
  const out = {}; const counters = {};
  let i = 0; let sec = '';
  const n = text.length;
  const ws = () => { while (i < n) { const c = text[i]; if (c === ' ' || c === '\t' || c === '\r' || c === '\n') i++; else if (c === '#') { while (i < n && text[i] !== '\n') i++; } else break; } };
  const str = () => {
    const q = text[i++];
    if (q === "'") { const s = i; while (i < n && text[i] !== "'") i++; return text.slice(s, i++); }
    if (text.startsWith('""', i)) { i += 2; const s = i; const e = text.indexOf('"""', s); const r = text.slice(s, e < 0 ? n : e); i = e < 0 ? n : e + 3; return r.replace(/^\n/, ''); }
    let r = '';
    while (i < n && text[i] !== '"') {
      if (text[i] === '\\') { i++; const c = text[i++]; r += ({ n: '\n', t: '\t', r: '\r', '"': '"', '\\': '\\' })[c] ?? c; } else r += text[i++];
    }
    i++; return r;
  };
  const key = () => { if (text[i] === '"' || text[i] === "'") return str(); const s = i; while (i < n && /[A-Za-z0-9_.-]/.test(text[i])) i++; return text.slice(s, i); };
  const val = () => {
    ws(); const c = text[i];
    if (c === '"' || c === "'") return str();
    if (c === '[') { i++; const a = []; for (;;) { ws(); if (i >= n) break; if (text[i] === ']') { i++; break; } a.push(val()); ws(); if (text[i] === ',') i++; } return a; }
    if (c === '{') { i++; const o = {}; for (;;) { ws(); if (i >= n) break; if (text[i] === '}') { i++; break; } const k = key(); ws(); if (text[i] === '=') i++; o[k] = val(); ws(); if (text[i] === ',') i++; } return o; }
    const s = i; while (i < n && !/[,\]}\n#]/.test(text[i])) i++; return text.slice(s, i).trim();
  };
  while (i < n) {
    ws(); if (i >= n) break;
    if (text[i] === '[') {
      const dbl = text[i + 1] === '['; i += dbl ? 2 : 1;
      const s = i; while (i < n && text[i] !== ']') i++;
      const name = text.slice(s, i).trim().replace(/\s+/g, ''); i += dbl ? 2 : 1;
      const base = name.split('.')[0];
      if (dbl && !name.includes('.')) counters[name] = (counters[name] || 0) + 1;
      sec = counters[base] ? name.replace(base, `${base}#${counters[base]}`) : name;
      out[sec] ??= {};
    } else {
      const k = key(); ws(); if (text[i] !== '=') { while (i < n && text[i] !== '\n') i++; continue; }
      i++; const v = val(); (out[sec] ??= {})[k] = v;
      while (i < n && text[i] !== '\n') { if (text[i] === '#') { while (i < n && text[i] !== '\n') i++; } else i++; }
    }
  }
  return out;
}

// ---------------------------------------------------------------- plan
const asArgv = (v) => (Array.isArray(v) ? v.map(String) : typeof v === 'string' && v.trim() ? ['sh', '-c', v] : null);
const shown = (argv) => (argv[0] === 'sh' && argv[1] === '-c' ? argv[2] : argv.join(' ')).replace(/\s+/g, ' ').trim();
export function entryFiles(argv) {
  // /bin/sh scripts/run-production-node.sh <node args>: the wrapper script must exist and the node args are checked like a direct node run
  if (['sh', '/bin/sh', 'bash'].includes(argv[0]) && /(^|\/)run-production-node\.sh$/.test(argv[1] || '')) {
    const r = entryFiles(['node', ...argv.slice(2)]);
    return r && { entry: r.entry, pre: [argv[1], ...r.pre] };
  }
  const t = argv[0] === 'sh' || argv[0] === 'bash' ? (argv[2] || '').split(/\s+/).filter(Boolean) : argv;
  const k = t.findIndex((x) => path.basename(x) === 'node');
  if (k < 0) return null;
  const pre = []; let entry = null;
  for (let j = k + 1; j < t.length; j++) {
    const x = t[j];
    if (['--import', '-r', '--require', '--loader', '--experimental-loader', '--env-file'].includes(x)) { if (x !== '--env-file') pre.push(t[j + 1]); j++; continue; }
    if (x === '-e' || x === '--eval' || x === '-p') return null;
    if (x.startsWith('-')) continue;
    entry = x; break;
  }
  return { entry, pre: pre.filter(Boolean) };
}
// .replit env as Replit's deployment would hand it to a step. Lowest to highest precedence: [env], [userenv.shared], [deployment] env
// (inline `env = {..}` or a [deployment.env] table), then the step's own [deployment.<step>] env (inline or [deployment.<step>.env]).
// Non-secret literals only: secret-looking keys and values that reference Replit Secrets are skipped. Returns key names, never values, in `skipped`.
const SECRET_KEY = /secret|token|passw(?:or)?d|api[_-]?key|private[_-]?key|credential/i;
const SECRET_REF = /\$\{?\{?\s*secrets?\b|^\s*secrets?[:.]|\bREPLIT_SECRETS?\b/i;
const tbl = (v) => (v && typeof v === 'object' && !Array.isArray(v) ? v : {});
export function deploymentEnv(t, step, { scopes = ['env', 'userenv', 'deployment', 'step'] } = {}) {
  const layers = [];
  if (scopes.includes('env')) layers.push(['[env]', tbl(t.env)]);
  if (scopes.includes('userenv')) layers.push(['[userenv.shared]', tbl(t['userenv.shared'])]);
  if (scopes.includes('deployment')) layers.push(['[deployment] env', { ...tbl(t.deployment?.env), ...tbl(t['deployment.env']) }]);
  if (scopes.includes('step') && step) layers.push([`[deployment.${step}] env`, { ...tbl(t[`deployment.${step}`]?.env), ...tbl(t[`deployment.${step}.env`]) }]);
  const env = {}; const skipped = [];
  for (const [, l] of layers) for (const [k, v] of Object.entries(l)) {
    if (typeof v === 'object') continue;
    if (SECRET_KEY.test(k) || SECRET_REF.test(String(v))) { if (!skipped.includes(k)) skipped.push(k); delete env[k]; continue; }
    env[k] = String(v);
  }
  return { env, skipped };
}
const describeEnv = ({ env, skipped }) => `env_names=${Object.keys(env).sort().join(',') || 'none'}${skipped.length ? ` skipped_names=${skipped.sort().join(',')}` : ''}`;

export function buildPlan(dir) {
  const plan = []; const notes = []; let postBuild = null; let postBuildEnv = { env: {}, skipped: [] };
  const rp = path.join(dir, '.replit');
  if (fs.existsSync(rp)) {
    const t = parseToml(fs.readFileSync(rp, 'utf8'));
    const d = t.deployment || {};
    const b = asArgv(d.build);
    // the deployment build gets only deployment-scoped env ([deployment] / [deployment.build]); [env] and [userenv.shared] are workspace env, and
    // CI from them would hide the no-TTY install failures this check exists to catch
    const benv = deploymentEnv(t, 'build', { scopes: ['deployment', 'step'] });
    if (b) plan.push({ id: 'replit-deployment', argv: b, env: benv.env, envNote: benv, run: asArgv(d.run) });
    else if (d.run) plan.push({ id: 'replit-deployment', argv: null, env: {}, run: asArgv(d.run) });
    const pb = t['deployment.postBuild'];
    if (pb?.args) {
      postBuild = asArgv(pb.args);
      postBuildEnv = deploymentEnv(t, 'postBuild');
      // a pnpm store prune would act on the SHARED store, so it stays skipped; any other postBuild runs in the throwaway dir only (2b, 2026-11-19)
      if (postBuild && /pnpm.*store/.test(shown(postBuild))) { notes.push(`postBuild skipped (prunes shared stores): ${shown(postBuild)}`); postBuild = null; }
    }
  } else notes.push('no .replit file');
  const found = [];
  const walk = (p, depth) => {
    if (depth > 4) return;
    let ents = []; try { ents = fs.readdirSync(p, { withFileTypes: true }); } catch { return; }
    for (const e of ents) {
      if (!e.isDirectory() || e.name === 'node_modules' || e.name === '.git' || e.name.startsWith('.pbc')) continue;
      const q = path.join(p, e.name);
      if (e.name === '.replit-artifact' && fs.existsSync(path.join(q, 'artifact.toml'))) found.push(path.join(q, 'artifact.toml'));
      else walk(q, depth + 1);
    }
  };
  walk(dir, 0);
  for (const f of found.sort()) {
    const id = path.relative(dir, path.dirname(path.dirname(f))) || '.';
    const t = parseToml(fs.readFileSync(f, 'utf8'));
    const prods = Object.keys(t).filter((k) => /^services(#\d+)?\.production$/.test(k));
    if (!prods.length) { notes.push(`${id}: no [services.production]`); continue; }
    for (const pk of prods) {
      const p = t[pk] || {}; const pbld = t[`${pk}.build`] || {};
      const argv = asArgv(p.build) || asArgv(pbld.args);
      // [services.env] (PORT, BASE_PATH ...) is what the artifact's vite config reads at build time; [services.production.build.env] wins
      const env = { ...(t[`${pk.replace(/\.production$/, '')}.env`] || {}), ...(t[`${pk}.build.env`] || {}) };
      const run = asArgv(t[`${pk}.run`]?.args) || asArgv(p.run);
      plan.push({ id: prods.length > 1 ? `${id}${pk.replace('services', '').replace('.production', '')}` : id, argv, env, run, publicDir: typeof p.publicDir === 'string' ? p.publicDir : null });
    }
  }
  return { plan, notes, postBuild, postBuildEnv };
}

// ---------------------------------------------------------------- run
const SECRET = /((?:secret|token|passw(?:or)?d|api[_-]?key|authorization|private[_-]?key)[A-Za-z0-9_]*\s*[=:]\s*)\S+/gi;
const mask = (s) => s.replace(SECRET, '$1***');
const ERRS = /ERR_PNPM_[A-Z_]+|Cannot find module|ELIFECYCLE|\berror\b|\bERR!|Error:/;
function firstLines(log) {
  let lines = []; try { lines = fs.readFileSync(log, 'utf8').split('\n'); } catch { return ['(no log)']; }
  const at = lines.findIndex((l) => ERRS.test(l));
  const from = Math.max(0, at < 0 ? 0 : at - 2);
  return lines.slice(from, from + 20).map((l) => mask(l).slice(0, 300));
}
function lastLines(log, n) {
  let lines = []; try { lines = fs.readFileSync(log, 'utf8').split('\n'); } catch { return []; }
  while (lines.length && !lines[lines.length - 1].trim()) lines.pop();
  return lines.slice(-n).map((l) => mask(l).slice(0, 300));
}
function grepLog(log, re) { try { return re.test(fs.readFileSync(log, 'utf8')); } catch { return false; } }

export function main(argv) {
  const a = { dir: '', logs: '', store: process.env.PBC_STORE_DIR || '' };
  for (let i = 0; i < argv.length; i++) { if (argv[i] === '--dir') a.dir = argv[++i]; else if (argv[i] === '--logs') a.logs = argv[++i]; else if (argv[i] === '--store-dir') a.store = argv[++i]; else { console.error(`PBC_USAGE unknown argument ${argv[i]}`); return 2; } }
  if (!a.dir || !fs.existsSync(a.dir)) { console.error('PBC_USAGE --dir <existing checkout> is required'); return 2; }
  const dir = fs.realpathSync(a.dir);
  const ws = path.join(os.homedir(), 'workspace');
  let wsReal = ws; try { wsReal = fs.realpathSync(ws); } catch { /* none */ }
  if (dir === wsReal || dir === ws || dir.startsWith(`${wsReal}${path.sep}`)) { console.log('PBC_REFUSED --dir is inside ~/workspace: this check only runs in a disposable directory'); return 2; }
  const logs = a.logs || fs.mkdtempSync(path.join(os.tmpdir(), 'pbc-logs-'));
  fs.mkdirSync(logs, { recursive: true });
  const T = { install: Number(process.env.PBC_INSTALL_TIMEOUT_S || 1200) * 1000, build: Number(process.env.PBC_BUILD_TIMEOUT_S || 1500) * 1000 };
  let failed = 0;
  const verdict = (step, ok, rc, detail = '') => { if (!ok) failed++; console.log(`PBC_VERDICT ${step} ${ok ? 'PASS' : 'FAIL'} rc=${rc}${detail ? ` ${detail}` : ''}`); };
  // 2026-11-14: the first 'error' line is often a harmless warning (vite 'Error when using sourcemap'), so a later real failure
  // (prerender, claims validator) never showed. Print the log's last 25 lines too.
  const show = (log) => { for (const l of firstLines(log)) console.log(`  | ${l}`); for (const l of lastLines(log, 25)) console.log(`  |tail| ${l}`); };

  // pinned pnpm
  let pkg = {}; try { pkg = JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8')); } catch { /* none */ }
  const pin = /^pnpm@([0-9][^+]*)/.exec(pkg.packageManager || '')?.[1] || '';
  const env0 = { ...process.env }; delete env0.CI; delete env0.npm_config_yes;
  env0.XDG_CACHE_HOME = path.join(dir, '.pbc-cache'); fs.mkdirSync(env0.XDG_CACHE_HOME, { recursive: true });
  if (process.env.PBC_NODE_OPTIONS && !env0.NODE_OPTIONS) env0.NODE_OPTIONS = process.env.PBC_NODE_OPTIONS;
  const have = spawnSync('pnpm', ['--version'], { env: env0, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  const haveV = have.status === 0 ? have.stdout.trim() : '';
  if (pin && haveV !== pin) {
    const bin = path.join(dir, '.pbc-bin'); fs.mkdirSync(bin, { recursive: true });
    fs.writeFileSync(path.join(bin, 'pnpm'), `#!/bin/sh\nexec npx -y pnpm@${pin} "$@"\n`, { mode: 0o755 });
    env0.PATH = `${bin}${path.delimiter}${env0.PATH}`;
  }
  console.log(`PBC_PLAN dir=${path.basename(dir)} pnpm_pin=${pin || 'none'} pnpm_on_path=${haveV || 'none'} frozen_lockfile=required`);

  const { plan, notes, postBuild, postBuildEnv } = buildPlan(dir);
  for (const n of notes) console.log(`PBC_NOTE ${n}`);
  for (const p of plan) console.log(`PBC_PLAN build ${p.id}: ${p.argv ? shown(p.argv).slice(0, 160) : '(none)'}${p.publicDir ? ` publicDir=${p.publicDir}` : ''}`);

  const sh = (cmd, env, log, ms) => {
    const fd = fs.openSync(log, 'w');
    if (a.store) env = { ...env, npm_config_store_dir: a.store };   // a build command's own `pnpm install` must share the one store, not write a second copy into the workspace (Legal 2026-10-29: ENOSPC)
    const r = spawnSync('sh', ['-c', cmd], { cwd: dir, env, stdio: ['ignore', fd, fd], timeout: ms, killSignal: 'SIGKILL' });
    fs.closeSync(fd);
    return r.status ?? (r.signal ? 124 : 1);
  };

  // 1. install (declared flags, else default), always frozen
  const declared = plan.map((p) => (p.argv ? shown(p.argv) : '')).join(' ; ');
  let inst = /\bpnpm\b(?:\s+-{1,2}\S+(?:\s+\S+)?)*?\s+(?:i|install)\b[^;&|\n"']*/.exec(declared)?.[0] || 'pnpm install';
  inst = inst.replace(/--no-frozen-lockfile/g, '').replace(/\s+/g, ' ').trim();
  if (!/--frozen-lockfile/.test(inst)) inst += ' --frozen-lockfile';
  if (a.store && !/--store-dir/.test(inst)) inst += ` --store-dir ${a.store}`;
  console.log(`PBC_INSTALL_CMD ${inst}`);
  if (!fs.existsSync(path.join(dir, 'pnpm-lock.yaml'))) {
    verdict('install', false, 'n/a', 'no pnpm-lock.yaml: a frozen install is impossible');
  } else {
    for (const step of ['install', 'reinstall']) {
      const log = path.join(logs, `${step}.log`);
      const rc = sh(inst, env0, log, T.install);
      const notty = grepLog(log, /ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY/); const elife = grepLog(log, /ELIFECYCLE/);
      const ok = rc === 0 && !notty && !elife;
      verdict(step, ok, rc, ok ? '' : `class=${notty ? 'ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY' : elife ? 'ELIFECYCLE' : 'nonzero-exit'}`);
      if (!ok) { show(log); break; }
    }
  }
  const installOk = failed === 0;

  // 2-4. builds, outputs, entrypoints (destructive builds, which strip the tree, run last)
  const order = [...plan].sort((x, y) => Number(/\brm\s/.test(shown(x.argv || []))) - Number(/\brm\s/.test(shown(y.argv || []))));
  const rewrite = (s) => s.replaceAll('/home/runner/workspace', dir).replaceAll('$HOME/workspace', dir).replaceAll('~/workspace', dir);
  const built = new Set();
  for (const p of order) {
    const step = `build:${p.id}`;
    if (!p.argv) { verdict(step, true, 'n/a', 'SKIP no build declared'); continue; }
    if (!installOk) { verdict(step, false, 'n/a', 'SKIP-BLOCKED install failed'); continue; }
    const rew = p.argv.map(rewrite);
    if (/(\/home\/runner|\$HOME|~)\/workspace/.test(rew.join(' '))) { verdict(step, false, 'n/a', 'REFUSED command still names the real workspace'); continue; }
    const cmd = rew.map((x) => `'${x.replace(/'/g, `'\\''`)}'`).join(' ');
    const env = { ...env0 }; for (const [k, v] of Object.entries(p.env)) env[k] = String(v);
    if (p.envNote && Object.keys(p.envNote.env).length) console.log(`PBC_NOTE build:${p.id} ${describeEnv(p.envNote)}`);
    const log = path.join(logs, `build-${p.id.replace(/[^A-Za-z0-9_.-]/g, '_')}.log`);
    const rc = sh(cmd, env, log, T.build);
    const cnf = grepLog(log, /Cannot find module/);
    const ok = rc === 0 && !cnf;
    verdict(step, ok, rc, ok ? '' : `class=${cnf ? 'Cannot-find-module' : rc === 124 ? 'timeout' : 'nonzero-exit'}`);
    if (!ok) show(log); else built.add(p.id);
  }
  // 3b. [deployment.postBuild] (not a shared-store prune): runs AFTER the builds and BEFORE the output checks, in the throwaway dir only, so a hook that
  // deletes build output or source shows up as a failed output/entry check instead of at Publish time.
  if (postBuild) {
    const rew = postBuild.map(rewrite);
    if (!installOk) verdict('postBuild', false, 'n/a', 'SKIP-BLOCKED install failed');
    else if (/(\/home\/runner|\$HOME|~)\/workspace/.test(rew.join(' '))) verdict('postBuild', false, 'n/a', 'REFUSED command still names the real workspace');
    else {
      const cmd = rew.map((x) => `'${x.replace(/'/g, `'\\''`)}'`).join(' ');
      const log = path.join(logs, 'postbuild.log');
      // Replit hands postBuild the [deployment.postBuild] env (e.g. CI="true", which prune scripts require), so do the same (keys only are printed)
      console.log(`PBC_NOTE postBuild ${describeEnv(postBuildEnv)}`);
      const rc = sh(cmd, { ...env0, ...postBuildEnv.env }, log, T.build);
      verdict('postBuild', rc === 0, rc, rc === 0 ? `ran in throwaway dir: ${shown(postBuild).slice(0, 100)}` : `class=${rc === 124 ? 'timeout' : 'nonzero-exit'}`);
      if (rc !== 0) show(log);
    }
  }
  for (const p of plan) {
    if (p.publicDir) {
      const d = path.join(dir, p.publicDir); let n = 0;
      const cnt = (q) => { try { for (const e of fs.readdirSync(q, { withFileTypes: true })) { const f = path.join(q, e.name); if (e.isDirectory()) cnt(f); else if (fs.statSync(f).size > 0) n++; } } catch { /* missing */ } };
      cnt(d);
      verdict(`outputs:${p.id}`, n > 0, n > 0 ? 0 : 1, `publicDir=${p.publicDir} files=${n}`);
    }
    if (p.run) {
      const e = entryFiles(p.run);
      if (!e || !e.entry) { console.log(`PBC_VERDICT entry:${p.id} PASS rc=n/a SKIP run command is not a node file (${shown(p.run).slice(0, 80)})`); continue; }
      const miss = [e.entry, ...e.pre].filter((f) => { const q = path.resolve(dir, rewrite(f)); try { return !(fs.statSync(q).size > 0); } catch { return true; } });
      verdict(`entry:${p.id}`, miss.length === 0, miss.length ? 1 : 0, miss.length ? `missing-or-empty=${miss.join(',')}` : `entry=${e.entry}`);
    }
  }
  console.log(`PBC_VERDICT overall ${failed ? 'FAIL' : 'PASS'} rc=${failed ? 1 : 0} failed_steps=${failed}`);
  return failed ? 1 : 0;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(new URL(import.meta.url).pathname)) process.exit(main(process.argv.slice(2)));
