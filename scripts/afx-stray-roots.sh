#!/bin/bash
# afx-stray-roots.sh: report-only check for the places where project files must NOT live (machine level, cheap).
#   scripts/afx-guard/afx-stray-roots.sh [canonical-_readiness-dir]
# Lines look like:  STRAY-ROOT <path> :: <why and what to do>. It never deletes or moves anything; the owner or a session
# merges the content into its permanent home. Run by afx-fragment-audit.sh, so every sweep (and the briefing) surfaces it.
# Why it exists: on the Lenovo (2026-10-26) a second _readiness appeared at C:\_readiness and under Downloads\Projects because
# a tool derived its root wrongly, plus HTR-DEV, code\, C:\tmp, setup logs and loose files had piled up in the drive root and home.
# Test overrides: AFX_STRAY_HOME, AFX_STRAY_DRIVE_ROOT.
set -u
HOME_DIR="${AFX_STRAY_HOME:-$HOME}"
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*) DRIVE="${AFX_STRAY_DRIVE_ROOT:-/c}" ;;
  *) DRIVE="${AFX_STRAY_DRIVE_ROOT:-}" ;;
esac
# Extra base folders to scan: none in the core; a tenant preset (afx-config-defaults.afx.sh, private tier) overrides this.
_afx_stray_extra_bases() { :; }
_SR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
[ -f "$_SR_DIR/afx-config-defaults.sh" ] && . "$_SR_DIR/afx-config-defaults.sh"
CANON="${1:-}"
canon_real=""; [ -n "$CANON" ] && [ -d "$CANON" ] && canon_real="$(cd "$CANON" && pwd -P)"

count() { find "$1" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '; }
report() { echo "STRAY-ROOT $1 :: $2"; }

# 1. a second _readiness (the canonical one is passed in)
for base in "$DRIVE" "$HOME_DIR" "$HOME_DIR/Downloads/Projects" $(_afx_stray_extra_bases "$HOME_DIR"); do
  [ -n "$base" ] && [ -d "$base/_readiness" ] || continue
  [ "$(cd "$base/_readiness" && pwd -P)" = "$canon_real" ] && continue
  n="$(count "$base/_readiness")"
  [ "$n" = 0 ] && report "$base/_readiness" "empty second _readiness folder: remove it" || report "$base/_readiness" "second _readiness with $n entries: merge into ${CANON:-the canonical _readiness} (a tool derived its root wrongly), then remove"
done

# 2. a Projects tree under Downloads is a Mac-style default applied on the wrong OS
[ -d "$HOME_DIR/Downloads/Projects" ] && report "$HOME_DIR/Downloads/Projects" "a Projects tree under Downloads: nothing may live here; move its content to the real Projects folder"

# 3. names that are forbidden or are legacy scratch places, directly under the drive root and home
for base in "$DRIVE" "$HOME_DIR"; do
  [ -n "$base" ] && [ -d "$base" ] || continue
  for nm in afx scratch w c bnp HTR-DEV code; do
    [ -d "$base/$nm" ] || continue
    n="$(count "$base/$nm")"
    [ "$n" = 0 ] || report "$base/$nm" "forbidden or legacy folder with $n entries: its content belongs in a canonical clone (allforx-projects.json); do not work here"
  done
  for d in "$base"/delete-* "$base"/*-expo; do
    [ -d "$d" ] && report "$d" "legacy delete-/-expo sibling folder: move its content to the canonical clone"
  done
done
# C:\tmp is recreated by scripts that write /tmp on Windows: only files left in it are a finding
if [ -n "$DRIVE" ] && [ -d "$DRIVE/tmp" ]; then
  n="$(count "$DRIVE/tmp")"; [ "$n" = 0 ] || report "$DRIVE/tmp" "$n leftover scratch entries: set them aside (this folder is scratch only)"
fi

# 4. loose files at the drive root (installer and setup logs) and in the home folder (non-hidden)
if [ -n "$DRIVE" ] && [ -d "$DRIVE" ]; then
  n="$(find "$DRIVE" -mindepth 1 -maxdepth 1 -type f \( -name 'setup_log*' -o -name '*.log' -o -name '*.diff' -o -name '*.txt' \) ! -name 'DumpStack*' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$n" = 0 ] || report "$DRIVE" "$n loose log/text files in the drive root: set them aside"
fi
if [ -d "$HOME_DIR" ]; then
  n="$(find "$HOME_DIR" -mindepth 1 -maxdepth 1 -type f ! -name '.*' ! -name 'desktop.ini' ! -name 'NTUSER*' ! -name 'ntuser*' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$n" != 0 ]; then
    names="$(find "$HOME_DIR" -mindepth 1 -maxdepth 1 -type f ! -name '.*' ! -name 'desktop.ini' ! -name 'NTUSER*' ! -name 'ntuser*' 2>/dev/null | head -5 | sed 's#.*/##' | tr '\n' ' ')"
    report "$HOME_DIR" "$n loose files in the home folder (e.g. ${names}): move them to their permanent home"
  fi
fi
exit 0
