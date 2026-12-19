# afx-core-sync.py - sync the AFX template Android core into a venture Android module (TOOL-GAP LNV-007).
# Owner: Lenovo Android session (template-android-core sync). Last verified: 2026-11-11 (dry-run smoke only: afx-core-sync.test.sh).
# Vendored from the Lenovo scratch copy core-sync-v2.py. Only change: --template is REQUIRED (the scratch default was the repo
# the script lives in, which is the template there but the hub here). The older v1 scratch copy hard-coded a user path: not vendored.
"""Bring a venture's Android shared core up to the template's origin/main.

usage: python -I afx-core-sync.py <venture-module-root> --template <afx-template repo> [--dry] [--preserve-venture --base <template-ref>]
  <venture-module-root> = <worktree>/artifacts/<slug>-android (must be inside a git worktree)
  --template  the afx-template repo (required; the hub has no template checkout of its own)
  --ref       template ref to copy from (default origin/main)

Default mode copies every template file under .../core/ (all source sets) over the venture's, rewriting the template package
to the venture's package. It never touches VentureConfig.kt, AfxApp.kt, AppViewModel.kt, MainActivity.kt, nav_config.json,
res/, tests, or venture screens (port those by hand from the template diff).

--preserve-venture keeps what the venture added or changed inside core/ instead of overwriting it:
  * files under core/ that exist only in the venture are never touched and are listed as KEEP;
  * a core file the venture did not edit (identical to the template at --base) is replaced, as in default mode;
  * a core file the venture edited is merged three-way (git merge-file: venture + template@base + template@ref). A clean
    merge is written (MERGE); a conflict writes NOTHING for that file and is listed as HOLD with the reason, and the
    exit code is 2, so the author resolves it by hand. --base is the template ref the venture was last synced from
    (find it with `git -C <template> log --oneline -- artifacts/template-android/app/src/main/kotlin`); it is required.
Output lines: NEW, UPD, MERGE, HOLD, KEEP, then a summary. Exit: 0 ok, 1 usage or error, 2 at least one HOLD.
"""
import os
import re
import subprocess
import sys
import tempfile

TROOT = 'artifacts/template-android/app/src'
TPKG = 'com.allforxproject.template'


def git(repo, *a):
    r = subprocess.run(['git', '-C', repo] + list(a), capture_output=True)
    return r.returncode, r.stdout


def rewrite(body, pkg):
    """Template source text -> venture text: LF line ends, package renamed."""
    return body.replace('\r', '').replace(TPKG, pkg)


def merge3(venture, base, new):
    """Three-way text merge. Returns (merged_text, conflict_count); conflict_count < 0 means the merge tool failed."""
    with tempfile.TemporaryDirectory() as d:
        paths = []
        for name, text in (('venture', venture), ('base', base), ('new', new)):
            p = os.path.join(d, name)
            with open(p, 'w', encoding='utf-8', newline='\n') as f:
                f.write(text)
            paths.append(p)
        r = subprocess.run(['git', 'merge-file', '-p', '-L', 'venture', '-L', 'template-base', '-L', 'template-new'] + paths,
                           capture_output=True)
        if r.returncode < 0 or r.returncode > 127:
            return '', -1
        return r.stdout.decode('utf-8').replace('\r', ''), r.returncode


def venture_core_files(src, pdir):
    """Relative paths (under the package dir, e.g. core/x/Y.kt) of every .kt file in the venture's core/ dirs, per source set."""
    found = set()
    for sset in ('main', 'debug', 'release', 'preview'):
        base = '%s/%s/kotlin/%s/core' % (src, sset, pdir)
        for d, _, fs in os.walk(base):
            for f in fs:
                if f.endswith('.kt'):
                    rel = os.path.relpath(os.path.join(d, f), '%s/%s/kotlin/%s' % (src, sset, pdir)).replace('\\', '/')
                    found.add((sset, rel))
    return found


def plan(template_files, read_new, read_base, src, pkg, preserve):
    """Pure planner. template_files: list of (source_set, sub) with sub under the package dir (core/...).
    read_new/read_base(sset, sub) -> template text (rewritten). Returns list of (action, sset, sub, text_or_reason)."""
    pdir = pkg.replace('.', '/')
    out = []
    for sset, sub in template_files:
        dest = '%s/%s/kotlin/%s/%s' % (src, sset, pdir, sub)
        new = read_new(sset, sub)
        old = open(dest, encoding='utf-8').read().replace('\r', '') if os.path.exists(dest) else None
        if old is None:
            out.append(('NEW', sset, sub, new))
        elif old == new:
            continue
        elif not preserve:
            out.append(('UPD', sset, sub, new))
        else:
            base = read_base(sset, sub)
            if base is None:  # file did not exist at --base: the venture's copy is its own addition of the same name
                out.append(('HOLD', sset, sub, 'exists in the venture but not in the template at --base; resolve by hand'))
            elif old == base:
                out.append(('UPD', sset, sub, new))
            else:
                merged, conflicts = merge3(old, base, new)
                if conflicts == 0:
                    out.append(('MERGE', sset, sub, merged))
                else:
                    out.append(('HOLD', sset, sub, 'venture edits conflict with the template change (%s)' % ('merge failed' if conflicts < 0 else '%d conflict(s)' % conflicts)))
    if preserve:
        have = {(s, sub) for s, sub in template_files}
        for sset, sub in sorted(venture_core_files(src, pkg.replace('.', '/')) - have):
            out.append(('KEEP', sset, sub, 'venture-only file'))
    return out


def apply(actions, src, pkg, dry):
    pdir = pkg.replace('.', '/')
    for action, sset, sub, payload in actions:
        if action in ('NEW', 'UPD', 'MERGE') and not dry:
            dest = '%s/%s/kotlin/%s/%s' % (src, sset, pdir, sub)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, 'w', encoding='utf-8', newline='\n') as f:
                f.write(payload)


def main(argv):
    if not argv or argv[0].startswith('-'):
        print(__doc__)
        return 1

    def opt(name, default=None):
        return argv[argv.index(name) + 1] if name in argv and argv.index(name) + 1 < len(argv) else default

    root = argv[0].replace('\\', '/').rstrip('/')
    dry = '--dry' in argv
    preserve = '--preserve-venture' in argv
    tpl = (opt('--template') or '').replace('\\', '/')
    if not tpl:
        print('core-sync: --template <afx-template repo path> is required')
        return 1
    ref = opt('--ref', 'origin/main')
    base_ref = opt('--base')
    if preserve and not base_ref:
        print('core-sync: --preserve-venture needs --base <template ref the venture was last synced from>')
        return 1
    src = root + '/app/src'
    ma = [os.path.join(d, f) for d, _, fs in os.walk(src + '/main/kotlin') for f in fs if f == 'MainActivity.kt']
    if not ma:
        print('core-sync: no MainActivity.kt under ' + src + '/main/kotlin (is %s a venture module root?)' % root)
        return 1
    pkg = re.search(r'^package\s+([\w.]+)', open(ma[0], encoding='utf-8').read(), re.M).group(1)
    tpath = TPKG.replace('.', '/') + '/'
    rc, listing = git(tpl, 'ls-tree', '-r', '--name-only', ref, TROOT)
    if rc != 0:
        print('core-sync: cannot list %s in %s' % (ref, tpl))
        return 1
    files = []
    for f in listing.decode().split('\n'):
        if not f.endswith('.kt'):
            continue
        sset, _, rest = f[len(TROOT) + 1:].partition('/kotlin/')
        if sset != 'test' and rest.startswith(tpath) and rest[len(tpath):].startswith('core/'):
            files.append((sset, rest[len(tpath):]))

    def show(r, sset, sub):
        rc, out = git(tpl, 'show', '%s:%s/%s/kotlin/%s%s' % (r, TROOT, sset, tpath, sub))
        return rewrite(out.decode('utf-8'), pkg) if rc == 0 else None

    actions = plan(files, lambda s, p: show(ref, s, p), lambda s, p: show(base_ref, s, p), src, pkg, preserve)
    apply(actions, src, pkg, dry)
    holds = 0
    for action, sset, sub, payload in actions:
        note = '' if action in ('NEW', 'UPD', 'MERGE') else '  (%s)' % payload
        holds += action == 'HOLD'
        print('%-5s %s%s' % (action, sub, note))
    print('package %s | template %s | checked %d | actions %d | %s%s' % (pkg, ref, len(files), len(actions), 'dry' if dry else 'written',
                                                                         ' | %d HOLD' % holds if holds else ''))
    return 2 if holds else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
