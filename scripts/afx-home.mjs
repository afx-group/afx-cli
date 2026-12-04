// afx-home.mjs: node resolver for the standard ~/.afx layout (rule R83, registry/afx-home-layout.json). Same contract as bash afx_home and
// PowerShell Get-AfxHome: a home without state/layout.json is the old scattered layout (legacy path); with it, the new path, except an entry not
// moved yet (new absent, legacy present) which keeps answering legacy. Unknown key throws (code AFX_HOME_UNKNOWN_KEY, exitCode 2): never a guess.
//   import { afxHome } from "./afx-home.mjs";  afxHome("land-status"); afxHome("board", "sessions.json")
// Env: AFX_HOME_ROOT (default <home>/.afx), AFX_HOME_REGISTRY (default registry/afx-home-layout.json beside this file).
import { existsSync, lstatSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const cache = new Map();
// Installed copies (hooks dir) are flat: the registry sits beside this file instead of in registry/.
const DEFAULT_REG = () => [join(HERE, "registry", "afx-home-layout.json"), join(HERE, "afx-home-layout.json")].find((f) => existsSync(f)) || join(HERE, "registry", "afx-home-layout.json");

function exists(p) { try { lstatSync(p); return true; } catch { return false; } }

export function afxHomeRoot(env = process.env, home = env.HOME || env.USERPROFILE || homedir()) {
  return env.AFX_HOME_ROOT || join(home, ".afx");
}

export function loadRegistry(file = process.env.AFX_HOME_REGISTRY || DEFAULT_REG()) {
  let reg = cache.get(file);
  if (!reg) {
    reg = JSON.parse(readFileSync(file, "utf8"));
    reg._byKey = new Map(reg.entries.map((e) => [e.key, e]));
    cache.set(file, reg);
  }
  return reg;
}

export function afxHome(key, sub = "", opts = {}) {
  const env = opts.env || process.env;
  const root = opts.root || afxHomeRoot(env, opts.home);
  if (key === "root") return sub ? join(root, sub) : root;
  const reg = loadRegistry(opts.registry || env.AFX_HOME_REGISTRY || DEFAULT_REG());
  const e = reg._byKey.get(key);
  if (!e) {
    const err = new Error(`afxHome: unknown key '${key}' (add it to registry/afx-home-layout.json)`);
    err.code = "AFX_HOME_UNKNOWN_KEY"; err.exitCode = 2;
    throw err;
  }
  const legacy = e.legacy.replace(/\*.*$/, "");
  let rel = e.path;
  if (existsSync(join(root, "state", "layout.json"))) {
    if (!exists(join(root, rel)) && exists(join(root, legacy))) rel = legacy;
  } else rel = legacy;
  return sub ? join(root, rel, sub) : join(root, rel);
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  // CLI: node afx-home.mjs <key> [sub]   (exit 2 on an unknown key)
  try { process.stdout.write(afxHome(process.argv[2] || "", process.argv[3] || "")); } catch (e) { process.stderr.write(String(e.message) + "\n"); process.exit(e.exitCode || 1); }
}
