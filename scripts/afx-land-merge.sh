#!/bin/bash
# afx-land-merge.sh: SOURCED helper. afx_merge_base <ref> merges <ref> (normally origin/main) into the current branch.
#   0  merged. Either cleanly, or the conflicts were only in generated files, which afx-regen-generated.sh regenerated and committed (KB-001)
#   1  a real conflict: the merge is aborted and nothing is changed (the caller dies with exit 3 as before)
# AFX_REGEN=0 turns the regeneration off (behaviour identical to the old abort-on-conflict).
afx_merge_base() {
  local ref="$1" dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
  git merge --no-edit -q "$ref" >/dev/null 2>&1 && return 0
  if [ "${AFX_REGEN:-1}" != 0 ] && [ -f "$dir/afx-regen-generated.sh" ]; then
    if bash "$dir/afx-regen-generated.sh" >&2 && git commit --no-edit -q >/dev/null 2>&1; then
      # Detached: a blocked speech daemon made `say` hang for minutes and killed gates as AFX-GATE-HUNG (2026-11-15); never wait for it.
      if type say >/dev/null 2>&1; then ( say "merge of $ref conflicted only in generated files: regenerated and committed" </dev/null >/dev/null 2>&1 & ); fi
      return 0
    fi
  fi
  git merge --abort >/dev/null 2>&1
  return 1
}
