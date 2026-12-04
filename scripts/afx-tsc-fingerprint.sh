#!/bin/bash
# afx-tsc-fingerprint.sh: fingerprint of a checkout + writer of the typecheck summary used by afx-ratchet.sh reuse (2026-11-14).
#   afx-tsc-fingerprint.sh fp                                   print {"toplevel","lock_sha256","ign_digest"} for the current directory's repo
#   afx-tsc-fingerprint.sh write <dir> <sha> <tree> <rc> <log> <cmd>   write <dir>/tsc-summary-<sha>.json (atomic, unique temp name), sealed with summary_sha256
# THREAT MODEL (honest): this gives integrity against STALE or MISMATCHED files (another commit, another worktree, a changed lockfile, regenerated
# ignored outputs, a half-written or edited log). It is integrity against stale or mismatched files, NOT against code running in the same row: the PR's own code can write a clean log,
# hash it and write a matching summary. Real fix (follow-up): the ratchet runs from the trusted base copy in the process that ran the row.
# ign_digest covers gitignored files other than node_modules (generated api clients, dist) as path+size+mtime(s); toplevel is the real path.
set -u
PY=""; for c in python3 python; do if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi; done
[ -n "$PY" ] || exit 2
exec "$PY" - "$@" <<'PYEOF'
import hashlib, json, os, subprocess, sys, tempfile, time

def git(*a):
    p = subprocess.run(["git"] + list(a), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if p.returncode != 0: raise SystemExit(3)
    return p.stdout

def fp():
    top = os.path.realpath(git("rev-parse", "--show-toplevel").decode().strip())
    lock = os.path.join(top, "pnpm-lock.yaml")
    lh = hashlib.sha256(open(lock, "rb").read()).hexdigest() if os.path.exists(lock) else "none"
    os.chdir(top)
    names = [n for n in git("ls-files", "-o", "-i", "--exclude-standard", "-z").split(b"\0") if n]
    h = hashlib.sha256()
    for n in sorted(names):
        s = n.decode("utf-8", "replace")
        if "node_modules/" in s or s.startswith((".gate-logs/", ".afx-gate-tools/")): continue
        try: st = os.lstat(s)
        except OSError: continue
        h.update(("%s\0%d\0%d\n" % (s, st.st_size, int(st.st_mtime))).encode("utf-8", "replace"))
    return {"toplevel": top, "lock_sha256": lh, "ign_digest": h.hexdigest()}

def seal_hash(d):
    d = {k: v for k, v in d.items() if k != "summary_sha256"}
    return hashlib.sha256(json.dumps(d, sort_keys=True, separators=(",", ":")).encode()).hexdigest()

def main():
    c = sys.argv[1] if len(sys.argv) > 1 else ""
    if c == "fp": print(json.dumps(fp())); return 0
    if c == "write" and len(sys.argv) == 8:
        _, _, d, sha, tree, rc, log, cmd = sys.argv
        data = open(log, "rb").read()
        s = {"sha": sha, "head_start": sha, "head_end": sha, "tree": tree, "rc": int(rc), "log": log,
             "log_sha256": hashlib.sha256(data).hexdigest(), "ts": int(time.time()), "step": "typecheck", "cmd": cmd}
        s.update(fp()); s["summary_sha256"] = seal_hash(s)
        fd, tmp = tempfile.mkstemp(prefix="tsc-summary-tmp.", dir=d)
        with os.fdopen(fd, "w") as fh: json.dump(s, fh)
        os.replace(tmp, os.path.join(d, "tsc-summary-%s.json" % sha)); return 0
    sys.stderr.write("usage: fp | write <dir> <sha> <tree> <rc> <log> <cmd>\n"); return 2
sys.exit(main())
PYEOF
