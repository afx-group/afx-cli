#!/bin/bash
# afx-hub-path.sh: print this machine's hub clone folder, whatever the folder is called.
#   afx-hub-path.sh              print the folder; exit 0 when it exists, exit 1 when not (prints the expected path anyway)
#   . afx-hub-path.sh; HUB="$(afx_hub_path)"      (sourcing defines the function only and prints nothing)
# The hub repo is the configured hubRepo. It was afx-holding-group until 2026-10-14, and clone folders on disk still differ by machine
# (the Max has afx-hub with an afx-holding-group symlink; older checkouts have afx-holding-group). Scripts must not hard-code either.
# Order of precedence:
#   1. $AFX_HUB                         explicit override (used as given)
#   2. machine.conf hub=                nested layouts (the Lenovo) set this; used only if the folder exists
#   3. <clones root>/afx-hub            the name GitHub uses
#   4. <clones root>/<legacy name>      AFX_HUB_LEGACY_NAMES, default "afx-holding-group" (registry/projects.json aliases for key "hub")
#   5. <clones root>/afx-hub            expected location, reported with exit 1
# Clones root: $AFX_CLONES_ROOT, else machine.conf root=, else the nearest parent of this script named _clones.
# machine.conf lives at $AFX_GUARD_DEST (default ~/.claude/hooks/afx-guard). Portable: macOS bash 3.2, Linux, Git Bash. No network, no git.

_afx_conf_key() { # _afx_conf_key <key>: value of key= from machine.conf, with a leading ~ expanded
  local f="${AFX_GUARD_DEST:-$HOME/.claude/hooks/afx-guard}/machine.conf" v
  [ -f "$f" ] || return 0
  v="$(sed -n "s/^$1=//p" "$f" 2>/dev/null | head -1 | tr -d '\r')"
  case "$v" in "~"*) v="$HOME${v#\~}";; esac
  printf '%s' "$v"
}

afx_hub_path() {
  local root conf legacy n d here
  [ -n "${AFX_HUB:-}" ] && { printf '%s\n' "$AFX_HUB"; [ -d "$AFX_HUB" ]; return; }
  conf="$(_afx_conf_key hub)"
  [ -n "$conf" ] && [ -d "$conf" ] && { printf '%s\n' "$conf"; return 0; }
  root="${AFX_CLONES_ROOT:-$(_afx_conf_key root)}"
  if [ -z "$root" ]; then
    here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; d="$here"
    while [ -n "$d" ] && [ "$d" != "/" ]; do
      [ "$(basename "$d")" = "_clones" ] && { root="$d"; break; }
      d="$(dirname "$d")"
    done
  fi
  if [ -z "$root" ]; then
    [ -n "$conf" ] && { printf '%s\n' "$conf"; return 1; }
    printf '%s\n' "afx-hub"; return 1
  fi
  legacy="${AFX_HUB_LEGACY_NAMES:-afx-holding-group}"
  for n in afx-hub $legacy; do
    [ -d "$root/$n" ] && { printf '%s\n' "$root/$n"; return 0; }
  done
  printf '%s\n' "${conf:-$root/afx-hub}"; return 1
}

# ---- the per-machine project registry (afx-projects.json) -------------------------------------------------------------------
# Owner decision 2026-11-14: the registry lives in the main folder (the AllForX root, the parent of _clones) on every machine.
#   afx_registry_root     print the AllForX root: $AFX_ROOT, else the parent of the clones root ($AFX_CLONES_ROOT, else machine.conf
#                         root=, else the nearest parent of this script named _clones); a clones root not named _clones is the root.
#   afx_registry_path     print the registry file, exit 0 when it exists, exit 1 when none does (prints the default target).
#                         Order: $AFX_REGISTRY, $AFX_PROJECTS_JSON (used as given), <root>/afx-projects.json, <root>/allforx-projects.json,
#                         then the legacy places (~/afx-projects.json, ~/allforx-projects.json, ~/Projects/{afx,allforx}-projects.json,
#                         ~/.afx/afx-projects.json, /c/Users/$USER/Projects/{...}). A legacy hit prints ONE stderr line pointing at
#                         afx-registry-relocate.sh (AFX_REGISTRY_QUIET=1 silences it). Python twin: afx_registry_path.py (keep in step).
#   afx-hub-path.sh --registry | --registry-root   the same, from the command line.
afx_registry_root() {
  local r here d
  [ -n "${AFX_ROOT:-}" ] && { printf '%s\n' "$AFX_ROOT"; return 0; }
  r="${AFX_CLONES_ROOT:-$(_afx_conf_key root)}"
  if [ -z "$r" ]; then
    here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; d="$here"
    while [ -n "$d" ] && [ "$d" != "/" ]; do
      [ "$(basename "$d")" = "_clones" ] && { r="$d"; break; }
      d="$(dirname "$d")"
    done
  fi
  [ -n "$r" ] || return 1
  r="${r%/}"
  [ "$(basename "$r")" = "_clones" ] && r="$(dirname "$r")"
  printf '%s\n' "$r"
}

afx_registry_legacy_candidates() { # one path per line
  local h="$HOME" u="${USER:-${USERNAME:-}}"
  printf '%s\n' "$h/afx-projects.json" "$h/allforx-projects.json" "$h/Projects/afx-projects.json" "$h/Projects/allforx-projects.json" "$h/.afx/afx-projects.json"
  [ -n "$u" ] && printf '%s\n' "/c/Users/$u/Projects/afx-projects.json" "/c/Users/$u/Projects/allforx-projects.json"
  return 0
}

afx_registry_path() {
  local root c v legacy
  for v in "${AFX_REGISTRY:-}" "${AFX_PROJECTS_JSON:-}"; do
    [ -n "$v" ] && { printf '%s\n' "$v"; [ -f "$v" ]; return; }
  done
  root="$(afx_registry_root 2>/dev/null)" || root=""
  if [ -n "$root" ]; then
    for c in "$root/afx-projects.json" "$root/allforx-projects.json"; do
      [ -f "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
  fi
  legacy="$(afx_registry_legacy_candidates)"
  while IFS= read -r c; do
    [ -n "$c" ] && [ -f "$c" ] || continue
    [ -n "${AFX_REGISTRY_QUIET:-}" ] || echo "afx: registry at $c is a legacy location; move it with afx-registry-relocate.sh" >&2
    printf '%s\n' "$c"; return 0
  done <<< "$legacy"
  printf '%s\n' "${root:-$HOME}/afx-projects.json"; return 1
}

# Run directly (not sourced): print the folder (or, with --registry / --registry-root, the registry file / its root).
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  case "${1:-}" in
    --registry) afx_registry_path; exit $? ;;
    --registry-root) afx_registry_root; exit $? ;;
  esac
  afx_hub_path; exit $?
fi
