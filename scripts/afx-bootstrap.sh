#!/bin/bash
# afx-bootstrap.sh: give a fresh machine (Linux VM, cloud shell, Mac, Windows Git Bash) the AFX terminal-agent
# tooling, so it can replicate the same process as the owner's machines.
#
# PRIVATE BY CONSTRUCTION. Nothing is published anywhere. Everything is fetched from your private hub
# GitHub repo with the CALLER'S OWN GitHub credentials (gh). No token, key, customer data or internal URL is
# embedded here. If the caller cannot read the hub repo this script stops: that is the access
# control. (Paid-customer distribution is a separate, later channel: ops/AFX_MACHINE_BOOTSTRAP.md.)
#
#   afx-bootstrap.sh --check                 read-only: report prerequisites and access, change nothing
#   afx-bootstrap.sh [--dest DIR] [--ref REF] [--no-registry]
#       --dest DIR      tooling home (default ~/.afx)
#       --ref REF       branch/tag/commit of the hub to export (default main); pin a SHA for reproducibility
#       --no-registry   do not create a registry stub
#
# What it does (idempotent, never overwrites a file you already have):
#   1. checks git, gh, python3, and that gh is signed in with read access to the hub repo
#   2. sparse-fetches ONLY scripts/afx-guard from the hub into DEST/src (a tooling cache, not a project clone)
#   3. exports it to DEST/afx-guard and records the commit in DEST/afx-guard/.exported-from-sha
#   4. installs the launcher and the short `afx` command to DEST/bin and prints the PATH line
#   5. creates DEST/afx-projects.json from the example if you have no registry (fill in real paths)
# It does NOT clone any project, install hooks, write secrets, or change shell profiles.
set -u
# R83: standard ~/.afx paths come from the registry (afx_home). Single-file installs (no afx-home.sh / registry beside this script) get the flat v0 fallback.
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }
DEST="${AFX_HOME:-$(afx_home root)}"; REF="main"; CHECK=0; REGISTRY=1
# The hub repo was renamed afx-holding-group -> afx-hub (2026-10-14); GitHub redirects the old name, so either works.
# Order: $AFX_HUB_SLUG, then hubRepo in $AFX_CONFIG / ~/.afx/afx.config.json (read with sed: nothing is fetched yet, so no
# helper script exists), then the AFX preset (afx-config.afx.json next to this script, private tier; present when you run this
# from the hub itself), else no hub is known and the script stops with a message.
_cfg="${AFX_CONFIG:-$(afx_home afx.config.json)}"
_cfg_hub=$(sed -n 's/^[[:space:]]*"hubRepo"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_cfg" 2>/dev/null | head -1)
_preset="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/afx-config.afx.json"
_preset_hub=$(sed -n 's/^[[:space:]]*"hubRepo"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_preset" 2>/dev/null | head -1)
HUB_SLUG="${AFX_HUB_SLUG:-${_cfg_hub:-$_preset_hub}}"
if [ -z "$HUB_SLUG" ]; then echo "afx-bootstrap: no hub repo known. Set AFX_HUB_SLUG=owner/repo, or hubRepo in $(afx_home afx.config.json) (afx init --hub-repo owner/repo)." >&2; exit 64; fi
while [ $# -gt 0 ]; do case "$1" in
  --check) CHECK=1; shift ;;
  --dest) DEST="$2"; shift 2 ;;
  --ref) REF="$2"; shift 2 ;;
  --no-registry) REGISTRY=0; shift ;;
  -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "afx-bootstrap: unknown argument $1" >&2; exit 64 ;;
esac; done
# 2026-11-30 (Lenovo): AFX_GUARD_DIR/AFX_HOME can hold a Windows path (C:\Users\...\.afx), which afx-guard-refresh.sh passes as --dest.
# tar -C cannot open it and tar -f reads "C:" as a remote host, so the export failed silently. Use the POSIX form (/c/Users/...).
case "$DEST" in [A-Za-z]:[\\/]*)
  if command -v cygpath >/dev/null 2>&1; then DEST="$(cygpath -u "$DEST")"
  else DEST="/$(printf '%s' "${DEST%%:*}" | tr 'A-Z' 'a-z')$(printf '%s' "${DEST#?:}" | tr '\\' '/')"; fi ;;
esac

ok()   { echo "  ok    $*"; }
need() { echo "  NEED  $*"; MISSING=$((MISSING+1)); }
did()  { echo "  DID   $*"; }
MISSING=0

echo "1. prerequisites"
for t in git gh python3; do command -v "$t" >/dev/null 2>&1 && ok "$t" || need "$t (install it, then re-run)"; done
if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then ok "gh signed in"; else need "gh auth login (use an account that can read $HUB_SLUG)"; fi
  if gh api "repos/$HUB_SLUG" --jq .full_name >/dev/null 2>&1; then ok "read access to $HUB_SLUG"
  else need "read access to $HUB_SLUG: this tooling is internal-only; ask the owner for org access"; fi
fi
if [ "$MISSING" -gt 0 ]; then echo; echo "afx-bootstrap: $MISSING prerequisite(s) missing; nothing was changed."; exit 1; fi
[ "$CHECK" = 1 ] && { echo; echo "afx-bootstrap --check: ready. Run without --check to install into $DEST"; exit 0; }

echo "2. fetch scripts/afx-guard from $HUB_SLUG@$REF"
SRC="$DEST/src/hub"
mkdir -p "$DEST/src" "$DEST/bin" || exit 1
# Network steps are capped at 120 s where GNU timeout exists (a Mac without coreutils runs them uncapped).
_T() { if timeout --version >/dev/null 2>&1; then timeout 120 "$@"; else "$@"; fi; }
# R83 layout: on a migrated home (state/layout.json) the live export is guard/current (afx-guard stays a compat link until AFX Desktop reads layout.json) and the
# displaced export goes to guard/prev; on an old home both stay at the top level. GD is always the REAL folder, so the swap never replaces the compat link.
GD="$DEST/afx-guard"; PD="$DEST"
if [ -f "$DEST/state/layout.json" ]; then
  [ -L "$GD" ] || [ ! -e "$GD" ] && { mkdir -p "$DEST/guard/current" "$DEST/guard/prev" 2>/dev/null; GD="$DEST/guard/current"; PD="$DEST/guard/prev"; }
fi
# No-op check before queueing: when the export already records the commit the hub has for REF, there is nothing to swap, so do not wait.
SWAP_WAIT_MAX="${AFX_SWAP_WAIT_MAX:-300}"   # the wait for a live lock; AFX_SWAP_WAIT_MAX is a test knob
WANT_SHA="$(_T gh api "repos/$HUB_SLUG/commits/$REF" --jq .sha 2>/dev/null | tr -d '[:space:]')"
if printf '%s' "$WANT_SHA" | grep -Eq '^[0-9a-f]{40}$' && [ -d "$GD" ] && [ "$(cat "$GD/.exported-from-sha" 2>/dev/null)" = "$WANT_SHA" ]; then
  echo "EXPORT_REFRESH not-needed (already at $WANT_SHA)"; exit 0
fi
# One refresh at a time per DEST. Steps 2 and 3 share $SRC (fetch, checkout) and the export folder, so runs at the same moment (about 30 afx-land
# runs on 2026-11-16) could check out under each other and swap the export under each other. A mkdir lock serialises them.
# Reclaim: only a DEAD holder (kill -0 fails), and atomically: the lock dir is renamed to a per-run name, and the pid inside is re-read there.
# A lock dir with no pid yet is reclaimed only once it is over 60 s old (its holder died before writing the pid). A run that waits SWAP_WAIT_MAX
# seconds gives up and exits 0: the export is then another run's job.
SWAP_LOCK="$DEST/afx-guard.swap.lock"
_lock_stamp() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || date +%s; }
release_swap_lock() {   # owner-checked: removes the lock only while its pid file names this process
  if [ "$(cat "$SWAP_LOCK/pid" 2>/dev/null)" = "$$" ]; then rm -f "$SWAP_LOCK/pid"; rmdir "$SWAP_LOCK" 2>/dev/null; fi
  trap - EXIT
}
take_swap_lock() {
  local _waited=0 _iter=0 _holder _stale _dead
  while ! mkdir "$SWAP_LOCK" 2>/dev/null; do
    _iter=$((_iter+1)); [ "$_iter" -le 900 ] || { echo "  FAIL  gave up on $SWAP_LOCK after 900 tries" >&2; exit 2; }
    if [ ! -d "$SWAP_LOCK" ]; then [ -w "$DEST" ] || { echo "  FAIL  cannot create $SWAP_LOCK" >&2; exit 2; }; sleep 1; continue; fi
    _holder="$(cat "$SWAP_LOCK/pid" 2>/dev/null)"; _dead=0
    if [ -n "$_holder" ]; then kill -0 "$_holder" 2>/dev/null || _dead=1
    elif [ $(( $(date +%s) - $(_lock_stamp "$SWAP_LOCK") )) -gt 60 ]; then _dead=1; fi
    if [ "$_dead" = 1 ]; then
      _stale="$SWAP_LOCK.stale.$$"
      if mv "$SWAP_LOCK" "$_stale" 2>/dev/null; then
        if [ "$(cat "$_stale/pid" 2>/dev/null)" = "$_holder" ]; then rm -f "$_stale/pid"; rmdir "$_stale" 2>/dev/null
        else   # the folder we moved is not the dead lock we read (a live run took over meanwhile): give it back if the path is free
          if [ ! -e "$SWAP_LOCK" ] && mv "$_stale" "$SWAP_LOCK" 2>/dev/null; then :
          else echo "  WARN  a live lock was moved aside to $_stale and could not be restored" >&2; fi
        fi
      fi
      sleep 1; continue
    fi
    if [ "$_waited" -ge "$SWAP_WAIT_MAX" ]; then echo "EXPORT_REFRESH skipped (another refresh is swapping)"; exit 0; fi
    sleep 1; _waited=$((_waited+1))
  done
  echo $$ > "$SWAP_LOCK/pid"
  trap 'release_swap_lock' EXIT
}
take_swap_lock
# 2026-11-26 (owner): no second copy of the hub beside the clones. When this machine has the hub clone (machine.conf hub=), the export is taken
# from THAT clone with `git archive` (fetch only; its working tree is never touched). The sparse mirror under ~/.afx/src/hub stays only for a
# machine that has no hub clone yet (first bootstrap).
_HUB_CLONE="$(sed -n 's/^hub=//p' "${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}" 2>/dev/null | head -1)"
if [ -n "$_HUB_CLONE" ] && [ -e "$_HUB_CLONE/.git" ]; then
  SRC="$DEST/src/hub-export"
  [ ! -d "$SRC" ] || rm -rf "$SRC"
  mkdir -p "$SRC" || exit 1
  _T git -C "$_HUB_CLONE" fetch --quiet origin "$REF" >/dev/null 2>&1 || { echo "  FAIL  ref $REF not found (or the fetch timed out)" >&2; exit 2; }
  SHA=$(git -C "$_HUB_CLONE" rev-parse FETCH_HEAD)
  git -C "$_HUB_CLONE" archive FETCH_HEAD scripts/afx-guard 2>/dev/null | tar -x -C "$SRC" || { echo "  FAIL  could not export from $_HUB_CLONE" >&2; exit 2; }
  # The old mirror is retired only when everything in it is already in the clone (never a copy that holds anything else).
  if [ -d "$DEST/src/hub/.git" ] && git -C "$_HUB_CLONE" merge-base --is-ancestor "$(git -C "$DEST/src/hub" rev-parse HEAD 2>/dev/null)" FETCH_HEAD 2>/dev/null; then
    rm -rf "$DEST/src/hub" && echo "  retired the old mirror $DEST/src/hub (its commit is in $_HUB_CLONE)"
  fi
else
if [ ! -d "$SRC/.git" ]; then
  _T gh repo clone "$HUB_SLUG" "$SRC" -- --depth 1 --filter=blob:none --no-checkout --quiet >/dev/null 2>&1 \
    || { echo "  FAIL  could not fetch $HUB_SLUG" >&2; exit 2; }
fi
git -C "$SRC" sparse-checkout init --cone >/dev/null 2>&1
git -C "$SRC" sparse-checkout set scripts/afx-guard >/dev/null 2>&1
_T git -C "$SRC" fetch --depth 1 origin "$REF" --quiet >/dev/null 2>&1 || { echo "  FAIL  ref $REF not found (or the fetch timed out)" >&2; exit 2; }
git -C "$SRC" checkout --quiet FETCH_HEAD >/dev/null 2>&1 || { echo "  FAIL  checkout failed" >&2; exit 2; }
SHA=$(git -C "$SRC" rev-parse HEAD)
fi
[ -d "$SRC/scripts/afx-guard" ] || { echo "  FAIL  scripts/afx-guard missing in $REF" >&2; exit 2; }
ok "fetched $SHA"

echo "3. export to $GD"
if [ -d "$GD" ] && [ -f "$GD/.exported-from-sha" ] && [ "$(cat "$GD/.exported-from-sha")" = "$SHA" ]; then
  ok "already at $SHA"
else
  # Build the new export beside the old one and swap with two renames: a script running while the export refreshes (the hooks and every
  # afx-land read it) never finds the folder missing or half copied. (Before 2026-10-26 the old folder was moved away first and the new one
  # copied in, which left "No such file afx-platform.sh" for the seconds the copy took.)
  # Per-run names: this run only touches afx-guard.new.$$ (its own staging copy) and afx-guard.prev.<timestamp>.$$ (the export it displaces, unique, never removed by rm).
  NEW="$(dirname "$GD")/afx-guard.new.$$"; PREV="$PD/afx-guard.prev.$(date +%Y%m%d%H%M%S).$$"
  OLD_SHA="$(cat "$GD/.exported-from-sha" 2>/dev/null)"
  rm -rf "$NEW"
  # The owner's decision ledger and question list live INSIDE this folder when AFX_GUARD_DIR points here, and the swap below replaces the whole
  # folder. A refresh on 2026-11-14 deleted a Mac's ledger minutes after the owner answered. So carry those two folders (and only those) from
  # the old export into the new one BEFORE the swap, and abort the swap, leaving the old export untouched, if the copy fails.
  _carry_state() {
    local _d
    for _d in owner-decisions owner-questions; do
      [ -d "$GD/$_d" ] || continue
      rm -rf "$NEW/$_d"   # the old folder wins over anything the hub export might ship under the same name
      cp -Rp "$GD/$_d" "$NEW/$_d" || return 1
      diff -rq "$GD/$_d" "$NEW/$_d" >/dev/null 2>&1 || return 1
    done
    return 0
  }
  # Plain mv (BSD mv on macOS has no -T). Before each rename the destination must not exist, so mv can only rename, never nest into a folder.
  # After it: the folder must hold .exported-from-sha (when $3 is 1) and must not contain a folder named after the source (a nested copy).
  _mv_step() {   # src dst want_sha
    local _i _b; _b="$(basename "$1")"
    for _i in 1 2 3; do
      [ ! -e "$2" ] || { echo "  FAIL  $2 already exists; not renaming over it" >&2; return 1; }
      if mv "$1" "$2" 2>/dev/null; then
        if [ "$3" = 1 ] && [ ! -f "$2/.exported-from-sha" ]; then echo "  FAIL  $2 has no .exported-from-sha after the rename" >&2; return 1; fi
        if [ -e "$2/$_b" ]; then echo "  FAIL  a nested $_b appeared inside $2" >&2; return 1; fi
        return 0
      fi
      [ "$_i" -lt 3 ] && sleep 1
    done
    return 1
  }
  # Keep exactly ONE previous export (the newest timestamped name). Older ones are DELETED: they are rebuildable exports of hub main (R83 Three places),
  # not state. Only names of the timestamp pattern count; the plain afx-guard.prev of older installs is left to afx-home-audit.sh.
  _prune_prev() {
    ls -1d "$PD"/afx-guard.prev.* 2>/dev/null | sort -r | {
      local _n=0 _p _b
      while IFS= read -r _p; do
        _b="$(basename "$_p")"
        printf '%s\n' "$_b" | grep -Eq '^afx-guard\.prev\.[0-9]{14}\.[0-9]+$' || continue
        _n=$((_n+1)); [ "$_n" -le 1 ] && continue
        if rm -rf "$_p" 2>/dev/null; then did "deleted older previous export $_b (rebuildable)"; fi
      done
    }
  }
  _had_prev=0
  # Two renames, back to back: the old export moves to PREV, the new one moves into its place.
  if cp -R "$SRC/scripts/afx-guard" "$NEW" && echo "$SHA" > "$NEW/.exported-from-sha" && _carry_state; then
    if [ -d "$GD" ]; then
      if _mv_step "$GD" "$PREV" 0; then _had_prev=1
      else
        # 2026-11-16: Windows refuses to rename a directory while a running afx-land holds files open inside it, so every agent on the PC ran a stale
        # toolkit. Fall back to a per-file update of the existing export: write <file>.new, mv over the target, skip only files still locked and say which;
        # remove files deleted upstream; stamp the new commit only when every file went in, otherwise stamp "partial" and list the leftovers in .exported-partial.
        echo "  WARN  the directory swap failed (files in use?); updating $GD in place, file by file" >&2
        _X="$GD"; _locked="$(mktemp "${TMPDIR:-/tmp}/afx-boot-locked.XXXXXX")"; _cnt=0
        _skip_state() { case "$1" in owner-decisions|owner-decisions/*|owner-questions|owner-questions/*|.exported-from-sha|.exported-partial) return 0;; esac; return 1; }
        while IFS= read -r _f; do
          _f="${_f#./}"; _skip_state "$_f" && continue
          if [ -f "$_X/$_f" ] && cmp -s "$NEW/$_f" "$_X/$_f"; then continue; fi
          mkdir -p "$(dirname "$_X/$_f")" 2>/dev/null
          if cp -p "$NEW/$_f" "$_X/$_f.new" 2>/dev/null && mv -f "$_X/$_f.new" "$_X/$_f" 2>/dev/null; then _cnt=$((_cnt+1))
          else rm -f "$_X/$_f.new" 2>/dev/null; echo "$_f (update)" >> "$_locked"; fi
        done < <(cd "$NEW" && find . -type f | sort)
        while IFS= read -r _f; do   # deleted upstream
          _f="${_f#./}"; _skip_state "$_f" && continue
          case "$_f" in *.new) continue;; esac
          [ -f "$NEW/$_f" ] && continue
          rm -f "$_X/$_f" 2>/dev/null; [ -e "$_X/$_f" ] && echo "$_f (delete)" >> "$_locked"
        done < <(cd "$_X" && find . -type f | sort)
        rm -rf "$NEW"
        if [ -s "$_locked" ]; then
          echo "partial" > "$_X/.exported-from-sha"; cp "$_locked" "$_X/.exported-partial"
          echo "  WARN  partial export: $(wc -l < "$_locked" | tr -d ' ') file(s) still locked, left as they were:" >&2; sed 's/^/        /' "$_locked" >&2
          rm -f "$_locked"; did "updated $_cnt file(s) in place, partial"; echo "  FAIL  partial in-place update (see $_X/.exported-partial); the next refresh retries" >&2
          release_swap_lock; exit 3
        fi
        rm -f "$_locked" "$_X/.exported-partial"; echo "$SHA" > "$_X/.exported-from-sha"
        did "updated $_cnt file(s) in place (the directory swap was refused)"
        release_swap_lock; exit 0
      fi
    fi
    if ! _mv_step "$NEW" "$GD" 1; then
      rm -rf "$NEW"
      # "put back" is printed only once the restored copy's recorded sha is confirmed
      if [ "$_had_prev" = 1 ] && _mv_step "$PREV" "$GD" 1 && [ "$(cat "$GD/.exported-from-sha" 2>/dev/null)" = "$OLD_SHA" ]; then
        echo "  FAIL  could not move the new export into place (the old export was put back)" >&2
      else
        echo "  FAIL  could not move the new export into place, and the old export is NOT confirmed back at $GD (it is at $PREV)" >&2
      fi
      release_swap_lock; exit 2
    fi
    # PREV is kept, not deleted: a write that landed in the old folder after the copy lives there, and the ledger is hash-chained, so it is never merged blindly.
    for _d in owner-decisions owner-questions; do
      [ -d "$PREV/$_d" ] && ! diff -rq "$PREV/$_d" "$GD/$_d" >/dev/null 2>&1 && echo "  WARN  $_d changed during the refresh; the newer copy is in $PREV/$_d" >&2
    done
    [ "$_had_prev" = 1 ] && did "previous export kept at $(basename "$PREV")"
    _prune_prev
    did "exported $(ls "$GD" | wc -l | tr -d ' ') entries"
  else
    rm -rf "$NEW"; echo "  FAIL  could not copy the export; the previous export is untouched" >&2; release_swap_lock; exit 2
  fi
fi
# Closing check: the folder on disk must record the SHA this run fetched, whichever branch above ran.
if [ "$(cat "$GD/.exported-from-sha" 2>/dev/null)" != "$SHA" ]; then
  echo "  FAIL  $GD/.exported-from-sha does not record $SHA after the export" >&2; release_swap_lock; exit 2
fi
release_swap_lock

for _pf in afx-config.afx.json afx-config-defaults.afx.sh; do   # the private tenant preset travels with the export when the hub has it
  if [ -f "$GD/$_pf" ]; then ok "preset $_pf exported"; fi
done

echo "4. launcher"
L="$GD/afx-terminal-agent-launcher.sh"
if [ -f "$L" ]; then
  printf '#!/bin/bash\nexport AFX_GUARD_DIR="%s"\nexec bash "%s" "$@"\n' "$GD" "$L" > "$DEST/bin/afx-terminal-agent-launcher"
  chmod +x "$DEST/bin/afx-terminal-agent-launcher" 2>/dev/null
  ok "installed $DEST/bin/afx-terminal-agent-launcher"
  if [ -f "$GD/afx" ]; then
    printf '#!/bin/bash\nexport AFX_GUARD_DIR="%s"\nexec bash "%s" "$@"\n' "$GD" "$GD/afx" > "$DEST/bin/afx"
    chmod +x "$DEST/bin/afx" 2>/dev/null
    ok "installed $DEST/bin/afx (short name: afx list, afx <key>, afx fleet, afx gate ...)"
    case "$(uname -s)" in   # Windows: cmd and PowerShell cannot run the bash wrapper, so add afx.cmd beside it (bin/ is on the user PATH)
      MINGW*|MSYS*|CYGWIN*)
        printf '@echo off\r\nset "AFX_BASH=%%ProgramFiles%%\\Git\\bin\\bash.exe"\r\nif not exist "%%AFX_BASH%%" set "AFX_BASH=bash.exe"\r\n"%%AFX_BASH%%" "%%~dp0..\\afx-guard\\afx" %%*\r\n' > "$DEST/bin/afx.cmd"
        ok "installed $DEST/bin/afx.cmd (cmd and PowerShell; make sure $DEST/bin is on the Windows user PATH)" ;;
    esac
  fi
  echo "        add to PATH:  export PATH=\"$DEST/bin:\$PATH\"   (and export AFX_GUARD_DIR=\"$GD\")"
else
  echo "  note  this ref predates the renamed launcher; use $GD/afx-terminal-agent-launcher.sh"
fi

echo "5. registry"
if [ "$REGISTRY" = 1 ]; then
  if [ -n "${AFX_PROJECTS_JSON:-}" ] && [ -f "$AFX_PROJECTS_JSON" ]; then ok "using \$AFX_PROJECTS_JSON"
  elif [ -f "$DEST/afx-projects.json" ] || [ -f "$DEST/allforx-projects.json" ] || AFX_REGISTRY_QUIET=1 bash "$GD/afx-hub-path.sh" --registry >/dev/null 2>&1; then ok "registry already present (the AllForX root is its home: afx-projects.json; afx-registry-relocate.sh moves an older one)"
  elif [ -f "$GD/afx-projects.example.json" ]; then
    cp "$GD/afx-projects.example.json" "$DEST/afx-projects.json" && did "stub at $DEST/afx-projects.json: edit it to this machine's real paths, then export AFX_PROJECTS_JSON=$DEST/afx-projects.json"
  fi
fi
# 6. R83: the standard ~/.afx layout (guard/ secrets/ state/ logs/ cache/ set-aside/). A dry run by default (prints what would move); AFX_HOME_MIGRATE=apply moves it
#    (refused with exit 4 while a landing or lock is busy), AFX_HOME_MIGRATE=off skips the step. AFX Desktop reads state/layout.json.
if [ -f "$GD/afx-home-migrate.sh" ] && [ "${AFX_HOME_MIGRATE:-dry}" != off ]; then
  echo "6. standard ~/.afx layout (${AFX_HOME_MIGRATE:-dry})"
  _ma=""; [ "${AFX_HOME_MIGRATE:-dry}" = apply ] && _ma="--apply"
  AFX_HOME_ROOT="$DEST" bash "$GD/afx-home-migrate.sh" $_ma | tail -n 25 || echo "  WARN  afx-home-migrate.sh did not finish; run it by hand: bash $GD/afx-home-migrate.sh --apply" >&2
fi
echo
echo "afx-bootstrap: done at $SHA. Next (manual, per machine): gh auth is already set; install the Claude Code hooks with"
echo "  AFX_GUARD_DIR=$GD bash $GD/afx-install-claude-hooks.sh"
echo "and connect the AFX MCP through your Claude account's connectors (account-bound, not a shared secret)."
