#!/bin/bash
# afx-branch-subsumption.sh: for each unmerged branch, how much of its own work is ALREADY on the default branch?
# Read-only: the only git write is `git fetch --prune origin` (remote-tracking refs only: stale ones for branches deleted on GitHub are dropped so they are never classified; no tags, not git prune/gc). Never merges, deletes or pushes.
# Zero deps beyond git + awk/sort/comm/shasum (bash 3.2 and Node-free). Cheap enough for ~1,800 branches.
#
# Usage:
#   afx-branch-subsumption.sh --repo PATH --branch B [--branch B2 ...] [--default main] [--label KEY]
#   afx-branch-subsumption.sh --tsv census.tsv [--registry FILE | --map KEY=PATH ...] [--classes CONFLICT,CLEAN-AHEAD,STALE-UNMERGED]
#                             [--only KEY] [--limit N]
#   common: [--out results.tsv] [--md summary.md] [--json results.json] [--no-fetch] [--cap-lines N] [--quiet]
#
# Census TSV columns: repo<TAB>class<TAB>branch<TAB>ahead<TAB>behind. Branches resolve as origin/<branch>, else a local head.
#
# Method, per branch (base = origin/<default>, mb = merge-base; no merge-base, a shallow repo or any git diff error -> UNKNOWN):
#   1. `git diff --raw` lists the branch's own changed files. A file whose final mode+blob is already on base at the SAME path is
#      SAME (fully subsumed). Ignored paths (SUBSUME_IGNORE_RE) are trivial. Binary, mode-only and empty-file changes that are not
#      SAME cannot be verified (NOTEXT). Deleted files are reflected only if base no longer has the path.
#   2. For every other file, each added HUNK (its added lines plus context, deleted lines excluded, whitespace-normalised,
#      nothing dropped) must appear contiguous and in order in base's CURRENT version of that file. Unmatched hunks fall back to a
#      per-line score: same-file hit, or (len >= MOVED_MIN_LEN) found verbatim elsewhere in base (moved code). That ratio only
#      chooses MOSTLY versus UNIQUE; it never makes a branch SUBSUMED.
#   3. Deleted lines of kept files that base still has, and deleted files base still has, count as unreflected deletions.
#   Verdict, in order: EMPTY (the branch changes nothing) | UNKNOWN (only ignored/binary/mode/empty-file changes, or see above)
#     | UNIQUE (ratio < 0.80, or an added file absent from base by full path with ratio < 0.95) | DELETIONS (unreflected deletions)
#     | MOSTLY (an unmatched hunk, an added file not on base at the same path+blob, an unverifiable change, or a truncated sample)
#     | SUBSUMED (everything above is clean).
#   Columns 14-15 (sha, method): the scored tip and HOW "already in main" holds (ancestor|cherry|patch-id|tree-equal|file-newer|unknown), see proof_method.
#   Other verdicts: MISSING (ref not found), ERROR (repo or base unavailable).
#   Exit code: 0, or 3 when any row is ERROR, MISSING or UNKNOWN, or a fetch failed. (2 = usage.)
#
# Tunables (env): SUBSUME_IGNORE_RE (awk ERE of ignored paths), SUBSUME_GREP_EXCLUDE (pathspecs kept out of the main index),
#                 MOVED_MIN_LEN (default 10), CAP_LINES (default 5000), SUBSUMED_MIN (0.95), MOSTLY_MIN (0.80).
set -u
LC_ALL=C; export LC_ALL
AWK="${AWK:-awk}"   # test-overridable (e.g. AWK=gawk)
PYTHON3="${PYTHON3:-$(command -v /usr/bin/python3 || command -v python3)}"

SUBSUME_IGNORE_RE="${SUBSUME_IGNORE_RE:-(^|/)(pnpm-lock\\.yaml|package-lock\\.json|npm-shrinkwrap\\.json|[^/]*\\.lock|Podfile\\.lock)\$|(^|/)(dist|build|generated|node_modules|Pods|coverage|\\.next)/|\\.min\\.[^/]*\$|\\.map\$}"
SUBSUME_GREP_EXCLUDE="${SUBSUME_GREP_EXCLUDE:-:(exclude,glob)**/pnpm-lock.yaml :(exclude,glob)**/package-lock.json :(exclude,glob)**/*.lock :(exclude,glob)**/dist/** :(exclude,glob)**/build/** :(exclude,glob)**/generated/** :(exclude,glob)**/*.min.* :(exclude,glob)**/*.map :(exclude,glob)**/node_modules/**}"
MOVED_MIN_LEN="${MOVED_MIN_LEN:-10}"
INDEX_MAX_MB="${INDEX_MAX_MB:-300}"
INDEX_MAX_BLOB="${INDEX_MAX_BLOB:-200000}"
CAP_LINES="${CAP_LINES:-5000}"
SUBSUMED_MIN="${SUBSUMED_MIN:-0.95}"
MOSTLY_MIN="${MOSTLY_MIN:-0.80}"
export SUBSUME_IGNORE_RE MOVED_MIN_LEN SUBSUMED_MIN MOSTLY_MIN

REPO_ARG=""; BRANCHES=(); DEFAULT=main; LABEL=""; TSV=""; REGISTRY=""; MAPS=(); CLASSES="CONFLICT,CLEAN-AHEAD,STALE-UNMERGED"
FROM=""; ONLY=""; LIMIT=0; OUT=""; MD=""; JSON=""; FETCH=1; QUIET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO_ARG="$2"; shift 2;;
    --branch) BRANCHES+=("$2"); shift 2;;
    --default) DEFAULT="$2"; shift 2;;
    --label) LABEL="$2"; shift 2;;
    --tsv) TSV="$2"; shift 2;;
    --registry) REGISTRY="$2"; shift 2;;
    --map) MAPS+=("$2"); shift 2;;
    --classes) CLASSES="$2"; shift 2;;
    --only) ONLY="$2"; shift 2;;
    --limit) LIMIT="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --md) MD="$2"; shift 2;;
    --json) JSON="$2"; shift 2;;
    --no-fetch) FETCH=0; shift;;
    --cap-lines) CAP_LINES="$2"; shift 2;;
    --quiet) QUIET=1; shift;;
    --from-results) FROM="$2"; shift 2;;   # re-render --md/--json/--out from existing result rows (header optional)
    -h|--help) sed -n 2,31p "$0"; exit 0;;
    *) echo "afx-branch-subsumption: unknown arg $1" >&2; exit 2;;
  esac
done
export CAP_LINES
TAB="$(printf '\t')"
[ -n "$JSON" ] && { [ -n "$PYTHON3" ] && [ -x "$PYTHON3" ] || { echo "afx-branch-subsumption: --json needs an executable python3 (PYTHON3=$PYTHON3)" >&2; exit 2; }; }
[ -z "$FROM" ] && [ -z "$TSV" ] && { [ -z "$REPO_ARG" ] || [ ${#BRANCHES[@]} -eq 0 ]; } && { echo "afx-branch-subsumption: give --tsv FILE, or --repo PATH with --branch B" >&2; exit 2; }


WORK="$(mktemp -d)"; FETCH_FAILED=0
trap 'rm -rf "$WORK"; [ -n "$OUT" ] && rm -f "$OUT.partial"' EXIT
trap 'exit 130' INT; trap 'exit 143' TERM
RESULTS="$WORK/results.tsv"; [ -n "$OUT" ] && RESULTS="$OUT.partial"; : > "$RESULTS"   # streamed; the partial file is removed on every exit
HEADER="repo${TAB}class${TAB}branch${TAB}verdict${TAB}ratio${TAB}meaningful${TAB}same${TAB}moved${TAB}unique_lines${TAB}unique_files${TAB}deleted_in_main${TAB}truncated${TAB}evidence${TAB}sha${TAB}method"
progress() { [ "$QUIET" = 1 ] || echo "$*" >&2; }

# sha256 of stdin (cache ids): /usr/bin/shasum, else sha256sum
if [ -x /usr/bin/shasum ]; then sha256() { /usr/bin/shasum -a 256 | cut -d' ' -f1; }; else sha256() { sha256sum | cut -d' ' -f1; }; fi
# whitespace-normalise only (trim, collapse runs). Nothing is dropped.
nz() { $AWK '{ gsub(/[ \t\r]+/," "); sub(/^ /,""); sub(/ $/,""); print }'; }
# index-only normaliser: also drops blank / pure-punctuation / over-long lines (used ONLY for the moved-code lookup, never to decide SUBSUMED)
norm() { $AWK '{ gsub(/[ \t\r]+/," "); sub(/^ /,""); sub(/ $/,""); if ($0=="" || $0 ~ /^[][{}()<>;,.:|&\\\/*#+=-]*$/ || length($0)>400) next; print }'; }

# ---- registry key -> path/default (only needed in --tsv mode) ----
declare_map_file="$WORK/keymap.tsv"; : > "$declare_map_file"
if [ -n "$TSV" ]; then
  for m in ${MAPS[@]+"${MAPS[@]}"}; do printf '%s\t%s\t%s\n' "${m%%=*}" "${m#*=}" "$DEFAULT" >> "$declare_map_file"; done
  if [ ${#MAPS[@]} -eq 0 ]; then
    if [ -z "$REGISTRY" ]; then [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" ] && . "$(dirname "${BASH_SOURCE[0]:-$0}")/afx-hub-path.sh" 2>/dev/null; if command -v afx_registry_path >/dev/null 2>&1; then c="$(afx_registry_path)" && REGISTRY="$c"; fi; fi
    [ -z "$REGISTRY" ] && { echo "afx-branch-subsumption: no registry; pass --registry FILE or --map KEY=PATH" >&2; exit 2; }
    if command -v python3 >/dev/null 2>&1; then
      python3 -I - "$REGISTRY" > "$declare_map_file" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
for p in d.get("projects", []):
    if p.get("path"):
        print("\t".join([p.get("key", ""), p["path"], p.get("defaultBranch") or "main"]))
PYEOF
    elif command -v node >/dev/null 2>&1; then
      node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8").replace(/^﻿/,""));for(const p of d.projects||[])if(p.path)console.log([p.key||"",p.path,p.defaultBranch||"main"].join("\t"))' "$REGISTRY" > "$declare_map_file"
    else echo "afx-branch-subsumption: need python3 or node to read the registry (or use --map)" >&2; exit 2; fi
  fi
fi

# ---- per-repo preparation: base ref, tree listing, sorted index of every normalised line on base ----
RK=""; RP=""; RBASE=""; RDIR=""; RDEF=""; RSHALLOW=false; RTREEBAD=0
prep_repo() { # key path default
  RK="$1"; RP="$2"; RDEF="$3"; RBASE="origin/$3"
  RDIR="$WORK/repo_$(printf %s "$1" | sha256)"; mkdir -p "$RDIR/cache"
  if ! git -C "$RP" rev-parse --git-dir >/dev/null 2>&1; then RBASE=""; return 1; fi
  if [ "$FETCH" = 1 ]; then
    if ! GIT_TERMINAL_PROMPT=0 git -C "$RP" -c gc.auto=0 -c maintenance.auto=false fetch -q --prune --no-tags --no-auto-gc origin 2>"$RDIR/fetch.err"; then
      FETCH_FAILED=1; progress "  [$RK] FETCH FAILED: $(head -c 200 "$RDIR/fetch.err" | tr '\n\t' '  ')"
    fi
  fi
  RSHALLOW="$(git -C "$RP" rev-parse --is-shallow-repository 2>/dev/null)"
  git -C "$RP" rev-parse --verify -q "$RBASE" >/dev/null || { RBASE=""; return 1; }
  git -C "$RP" ls-tree -r -z "$RBASE" > "$RDIR/tree.z" 2>/dev/null
  RTREEBAD=0; [ "$(tr -dc '\n' < "$RDIR/tree.z" | wc -c | tr -d ' ')" != 0 ] && RTREEBAD=1   # LF only occurs inside a path
  tr '\0' '\n' < "$RDIR/tree.z" | $AWK -F'\t' '{ split($1,m," "); print m[1] "\t" m[3] "\t" $2 }' > "$RDIR/tree.tsv"
  cut -f3 "$RDIR/tree.tsv" | sort -u > "$RDIR/paths.txt"
  # Index of every normalised line on base. Huge trees (> INDEX_MAX_MB tracked) only index blobs <= INDEX_MAX_BLOB bytes.
  local mb_tree; mb_tree="$(git -C "$RP" ls-tree -r -l "$RBASE" 2>/dev/null | $AWK '{ if ($4 ~ /^[0-9]+$/) s+=$4 } END { printf "%d", s/1048576 }')"
  if [ "${mb_tree:-0}" -gt "$INDEX_MAX_MB" ]; then
    progress "  [$RK] tree is ${mb_tree} MB: indexing only blobs <= $INDEX_MAX_BLOB bytes"
    git -C "$RP" ls-tree -r -l "$RBASE" 2>/dev/null | $AWK -F'\t' -v mx="$INDEX_MAX_BLOB" -v ig="$SUBSUME_IGNORE_RE" '{ split($1,m," "); if (m[2]=="blob" && m[4]+0<=mx && $2 !~ ig) print m[3] }' \
      | git -C "$RP" cat-file --batch 2>/dev/null | $AWK '/^[0-9a-f]{40} blob [0-9]+$/ { next } { print }' | norm | sort -u > "$RDIR/index.txt"
  else
    # shellcheck disable=SC2086
    git -C "$RP" -c core.quotepath=false grep -h -I --no-color -e '' "$RBASE" -- . $SUBSUME_GREP_EXCLUDE 2>/dev/null | norm | sort -u > "$RDIR/index.txt"
  fi
  progress "  [$RK] base $RBASE: $(wc -l < "$RDIR/paths.txt" | tr -d ' ') files, $(wc -l < "$RDIR/index.txt" | tr -d ' ') distinct lines indexed"
  return 0
}

unk() { printf 'UNKNOWN\t-\t0\t0\t0\t0\t0\t0\t0\t%s\n' "$(printf '%s' "$1" | tr '\n\t' '  ')"; }

# ---- analyse one branch; prints one TSV row (without repo/class/branch) ----
analyze() { # branch
  local b="$1" ref mb d="$WORK/b"
  rm -rf "$d"; mkdir -p "$d"
  if git -C "$RP" rev-parse --verify -q "refs/remotes/origin/$b^{commit}" >/dev/null; then ref="refs/remotes/origin/$b"
  elif git -C "$RP" rev-parse --verify -q "refs/heads/$b^{commit}" >/dev/null; then ref="refs/heads/$b"
  else printf 'MISSING\t-\t0\t0\t0\t0\t0\t0\t0\tref not found\n'; return; fi
  if [ "$RSHALLOW" = true ]; then unk "shallow repository: history incomplete, cannot score"; return; fi
  [ "$RTREEBAD" = 1 ] && { unk "base tree has a path containing a newline: cannot parse safely"; return; }
  mb="$(git -C "$RP" merge-base "$RBASE" "$ref" 2>/dev/null)"
  [ -z "$mb" ] && { unk "no merge-base with $RBASE"; return; }
  # stage 1: raw file list + numstat (errors are kept, never discarded)
  local rc1 rc2 dflags="--no-renames --no-ext-diff --no-textconv --ignore-submodules=none --no-color"
  # shellcheck disable=SC2086
  git -C "$RP" -c core.quotepath=false diff --raw -z --abbrev=40 $dflags "$mb" "$ref" > "$d/raw.z" 2> "$d/err.txt"; rc1=$?
  # shellcheck disable=SC2086
  git -C "$RP" -c core.quotepath=false diff --numstat -z $dflags "$mb" "$ref" > "$d/num.z" 2>> "$d/err.txt"; rc2=$?
  if [ "$rc1" != 0 ] || [ "$rc2" != 0 ]; then
    unk "git diff failed: $(head -c 200 "$d/err.txt")"; return; fi
  # -z output holds LF only inside a path: the record parser is line-based, so fail closed
  if [ "$(cat "$d/raw.z" "$d/num.z" | tr -dc '\n' | wc -c | tr -d ' ')" != 0 ]; then unk "a changed path contains a newline: cannot parse safely"; return; fi
  tr '\0' '\n' < "$d/raw.z" > "$d/raw.txt"; tr '\0' '\n' < "$d/num.z" > "$d/num.txt"
  $AWK -F'\t' -v tree="$RDIR/tree.tsv" -v num="$d/num.txt" '
    BEGIN { IGN=ENVIRON["SUBSUME_IGNORE_RE"]; split("package-lock.json pnpm-lock.yaml yarn.lock Cargo.lock poetry.lock go.sum Gemfile.lock composer.lock Pipfile.lock",LN," ")
      split("package.json package.json package.json Cargo.toml pyproject.toml go.mod Gemfile composer.json Pipfile",LM," ")
      for (k in LN) LOCKM[LN[k]]=LM[k]
      while ((getline l < tree) > 0) { split(l,a,"\t"); TM[a[3]]=a[1]; TB[a[3]]=a[2] }
      while ((getline l < num) > 0) { split(l,a,"\t"); bin[a[3]]=(a[1]=="-"); chg[a[3]]=(a[1]=="-")?1:a[1]+a[2]; addc[a[3]]=(a[1]=="-")?1:a[1]+0 } }
    function lockok(q,  a,n,b,dir) { n=split(q,a,"/"); b=a[n]; dir=substr(q,1,length(q)-length(b)); return ((b in LOCKM) && (dir=="" || ((dir LOCKM[b]) in TB))) }
    /^:/ { split($0,h," "); nm=h[2]; nb=h[4]; st=substr(h[5],1,1); om=substr(h[1],2); getline p
      if (p ~ /\t/) { gsub(/\t/," ",p); print p "\tNOTEXT\t" st "\t0"; next }
      if (st=="D") c=(p ~ IGN) ? "IGN" : ((p in TB) ? "DELP" : "DELA")
      else if ((p in TB) && TB[p]==nb && TM[p]==nm) c="SAME"
      else if (p ~ IGN) c=(lockok(p) || addc[p]+0==0) ? "IGN" : "IGNX"
      else if (nm=="160000" || bin[p] || chg[p]+0==0) c="NOTEXT"
      else c="TEXT"
      md=((om!=nm) && (p in TB) && (TM[p]!=nm)) ? 1 : 0
      print p "\t" c "\t" st "\t" md }' "$d/raw.txt" > "$d/class.tsv"
  # stage 2: cache base version of every TEXT file, then diff -U3 and per-hunk contiguous matching
  : > "$d/files.map"
  local f id
  $AWK -F'\t' '$2=="TEXT"{print $1}' "$d/class.tsv" | while IFS= read -r f; do
    [ -z "$f" ] && continue
    id="$(printf %s "$f" | sha256)"
    if [ ! -e "$RDIR/cache/$id" ] && [ ! -e "$RDIR/cache/$id.miss" ]; then
      if git -C "$RP" cat-file -e "$RBASE:$f" 2>/dev/null; then git -C "$RP" show "$RBASE:$f" 2>/dev/null | nz > "$RDIR/cache/$id"; else : > "$RDIR/cache/$id.miss"; fi
    fi
    if [ -e "$RDIR/cache/$id.miss" ]; then printf '%s\t-\n' "$f"; else printf '%s\t%s\n' "$f" "$RDIR/cache/$id"; fi
  done > "$d/files.map"
  : > "$d/diff.txt"
  $AWK -F'\t' '$2=="TEXT"{print $1}' "$d/class.tsv" | while IFS= read -r f; do
    printf '@@FILE\t%s\n' "$f" >> "$d/diff.txt"
    git -C "$RP" diff -U3 --text $dflags "$mb" "$ref" -- ":(literal)$f" >> "$d/diff.txt" 2>> "$d/err.txt" || : > "$d/difffail"
  done
  if [ -e "$d/difffail" ]; then unk "git diff failed: $(head -c 200 "$d/err.txt")"; return; fi
  $AWK -F'\t' -v cls="$d/class.tsv" -v map="$d/files.map" -v unm="$d/unmatched.tsv" -v fst="$d/fstats.tsv" -v meta="$d/meta" '
    function nz(s) { gsub(/[ \t\r]+/," ",s); sub(/^ /,"",s); sub(/ $/,"",s); return s }
    function loadf(f,  p,x) { delete M; delete S; m=0; p=mp[f]; if (p!="" && p!="-") { while ((getline x < p) > 0) { M[++m]=x; S[x]=1 }; close(p) } }
    function findseq(h,  i,j,ok) { if (h<1 || h>m) return 0
      for (i=1;i<=m-h+1;i++) { if (M[i]!=sq[1]) continue; ok=1
        for (j=2;j<=h;j++) if (M[i+j-1]!=sq[j]) { ok=0; break }
        if (ok) return 1 }
      return 0 }
    function flush(  i,line) {
      if (hf!="" && na>0) {
        if (total+na>CAP) trunc=1
        else { total+=na; tot[hf]+=na
          if (findseq(h)) { same[hf]+=na; if (ctx<3 && nt<3) weak[hf]=1 }
          else { uh[hf]++; for (i=1;i<=na;i++) { line=ad[i]; if (line in S) same[hf]++; else print hf "\t" isnew[hf] "\t" line > unm } } } }
      h=0; na=0; ctx=0; nt=0 }
    BEGIN { CAP=ENVIRON["CAP_LINES"]+0; ctx=0; nt=0; total=0; trunc=0; dtot=0; dun=0; hf=""; print "" > unm
      while ((getline l < cls) > 0) { split(l,a,"\t"); cl[a[1]]=a[2]; isnew[a[1]]=(a[3]=="A")?1:0 }
      while ((getline l < map) > 0) { split(l,a,"\t"); mp[a[1]]=a[2] } }
    /^@@FILE\t/ { flush(); hf=""; cur=substr($0,8); inh=1; next }
    /^diff --git / { flush(); hf=""; inh=1; next }
    inh && /^@@/ { inh=0; flush(); hf=""
      if (cur!="" && cl[cur]=="TEXT") { hf=cur; if (hf!=lastf) { loadf(hf); lastf=hf; seen[hf]=1 } }
      next }
    inh { next }
    /^@@/ { flush(); next }
    hf=="" { next }
    /^ / { sq[++h]=nz(substr($0,2)); ctx++; next }
    /^\+/ { x=nz(substr($0,2)); sq[++h]=x; ad[++na]=x; if (x!="" && x !~ /^[][{}()<>;,.:|&\\\/*#+=-]*$/) nt++; next }
    /^-/ { x=nz(substr($0,2)); dtot++; if (m>0 && (x in S)) dun++; next }
    END { flush(); for (f in seen) print f "\t" isnew[f] "\t" tot[f]+0 "\t" same[f]+0 "\t" uh[f]+0 > fst
      nweak=0; for (f in weak) nweak++
      print trunc "\t" dtot "\t" dun "\t" nweak > meta }' "$d/diff.txt"
  : >> "$d/fstats.tsv"
  local trunc; trunc="$(cut -f1 "$d/meta" 2>/dev/null | head -1)"; [ -z "$trunc" ] && trunc=0
  # stage 3: whole-tree (moved/renamed) lookup for lines the same file did not have
  $AWK -F'\t' -v m="$MOVED_MIN_LEN" 'NF>=3 && length($3)>=m {print $3}' "$d/unmatched.tsv" | sort -u > "$d/pats.txt"
  comm -12 "$d/pats.txt" "$RDIR/index.txt" > "$d/found.txt"
  # final: roll up per file, verdict, evidence
  $AWK -F'\t' -v found="$d/found.txt" -v fst="$d/fstats.tsv" -v paths="$RDIR/paths.txt" -v cls="$d/class.tsv" -v meta="$d/meta" \
      -v trunc="$trunc" -v m="$MOVED_MIN_LEN" '
    BEGIN { SUB_MIN=ENVIRON["SUBSUMED_MIN"]+0; MOST_MIN=ENVIRON["MOSTLY_MIN"]+0
      while ((getline l < found) > 0) F[l]=1
      while ((getline l < paths) > 0) P[l]=1
      while ((getline l < fst) > 0) { split(l,a,"\t"); if (a[1]=="") continue; files[a[1]]=1; nw[a[1]]=a[2]; tot[a[1]]=a[3]; same[a[1]]=a[4]; uh_[a[1]]=a[5] }
      while ((getline l < cls) > 0) { split(l,a,"\t"); raw++; cc[a[2]]++; if (a[3]=="A" && a[2]!="SAME" && a[2]!="IGN") newns++; if (a[2]=="DELP") ndp++; if (a[4]==1 && a[2]!="SAME") mdiff++; if (a[2]=="TEXT") tp[a[1]]=1 }
      getline l < meta; split(l,a,"\t"); dun=a[3]+0; nweak=a[4]+0
      ns=0 }
    NF>=3 { f=$1; if (length($3)>=m && ($3 in F)) moved[f]++; else { uq[f]++; if (ns<40) { ns++; sf[ns]=f; sl[ns]=$3 } } }
    END {
      T=0; S=0; M=0; U=0; UF=0; ne=0; UH=0
      for (f in files) { T+=tot[f]; S+=same[f]; M+=moved[f]; U+=uq[f]; UH+=uh_[f]
        if (nw[f]==1 && !(f in P) && tot[f]>0 && (same[f]+moved[f])/tot[f] < SUB_MIN) { UF++; ufn[UF]=f; ufc[UF]=uq[f]+0 } }
      DL=ndp+dun; r="-"; note=""
      if (raw==0) { v="EMPTY"; note="branch changes nothing" }
      else if (cc["TEXT"]+cc["SAME"]+cc["DELP"]+cc["DELA"]==0) { v="UNKNOWN"; note="only ignored-path, binary, mode-only or empty-file changes: cannot verify" }
      else {
        if (T>0) r=(S+M)/T
        if (T>0 && (r < MOST_MIN || UF>0)) v="UNIQUE"
        else if (DL>0) { v="DELETIONS"; note="DELETIONS still on main: " ndp+0 " file(s), " dun+0 " line(s)" }
        else if (UH>0 || newns>0 || cc["NOTEXT"]>0 || trunc==1 || nweak>0 || mdiff>0 || cc["IGNX"]>0) { v="MOSTLY"
          note=(UH>0 ? UH " unmatched hunk(s)" : "") (newns>0 ? " " newns " added/new file(s) not on main at same path+blob" : "") (cc["NOTEXT"]>0 ? " " cc["NOTEXT"] " binary/mode/empty change(s) unverified" : "") (trunc==1 ? " sample truncated" : "") (nweak>0 ? " " nweak " file(s) with context-less trivial hunks" : "") (cc["IGNX"]>0 ? " " cc["IGNX"] " ignored-path file(s) with added lines (build/generated/map)" : "") (mdiff>0 ? " " mdiff " file mode(s) differ from main" : "") }
        else v="SUBSUMED" }
      miss=0; for (f in tp) if (!(f in files)) miss++
      if (miss>0) { v="UNKNOWN"; r="-"; note="fail closed: " miss " changed text file(s) produced no parsed hunks" }
      if (v=="UNIQUE" && DL>0) note="also DELETIONS still on main: " ndp+0 " file(s), " dun+0 " line(s)"
      ev=note; used[0]=0
      for (k=1;k<=5;k++) { best=0; bi=0; for (i=1;i<=UF;i++) if (!(i in used) && ufc[i]>=best) { best=ufc[i]; bi=i }
        if (bi==0) break; used[bi]=1; ev=ev (ev==""?"":" || ") "NEW FILE " ufn[bi] " (" ufc[bi] " unmatched lines)"; ne++ }
      for (i=1; i<=ns && ne<5; i++) { x=sl[i]; if (length(x)>90) x=substr(x,1,90) "..."; ev=ev (ev==""?"":" || ") sf[i] ": " x; ne++ }
      printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\n", v, (r=="-")?"-":sprintf("%.3f",r), T, S, M, U, UF, DL, trunc+0, ev }' "$d/unmatched.tsv"
}

# ---- proof method (R71/D2): HOW "already in main" holds, recomputed from git; afx-branch-retire.sh recomputes it again and never trusts this column ----
# ancestor | cherry (git cherry has no "+") | patch-id (every commit's --stable patch-id is on main) | tree-equal (each changed file has main's blob) | file-newer
# (SUBSUMED/EMPTY by this scorer's file-level hunk match only: NOT change-by-change proof, retire archive-tags those first) | unknown. Prints "<tip sha><TAB><method>".
proof_method() { # branch verdict
  local b="$1" v="$2" ref tip mb out f a c n=0 t2="$WORK/pm" m=""
  if git -C "$RP" rev-parse --verify -q "refs/remotes/origin/$b^{commit}" >/dev/null; then ref="refs/remotes/origin/$b"
  elif git -C "$RP" rev-parse --verify -q "refs/heads/$b^{commit}" >/dev/null; then ref="refs/heads/$b"
  else printf '\t\n'; return; fi
  tip="$(git -C "$RP" rev-parse "$ref" 2>/dev/null)"
  if git -C "$RP" merge-base --is-ancestor "$tip" "$RBASE" 2>/dev/null; then m=ancestor
  elif mb="$(git -C "$RP" merge-base "$RBASE" "$tip" 2>/dev/null)" && [ -n "$mb" ]; then
    out="$(git -C "$RP" cherry "$RBASE" "$tip" 2>/dev/null)"
    if [ -n "$out" ] && ! printf '%s\n' "$out" | grep -q '^+'; then m=cherry; fi
    if [ -z "$m" ]; then
      git -C "$RP" log --no-merges -p --format=%H --max-count=20000 "$mb..$RBASE" 2>/dev/null | git -C "$RP" patch-id --stable 2>/dev/null | $AWK '{print $1}' | sort -u > "$t2.main"
      git -C "$RP" log --no-merges -p --format=%H "$mb..$tip" 2>/dev/null | git -C "$RP" patch-id --stable 2>/dev/null | $AWK '{print $1}' | sort -u > "$t2.tip"
      if [ -s "$t2.tip" ] && [ -z "$(grep -vxFf "$t2.main" "$t2.tip" 2>/dev/null)" ]; then m=patch-id; fi
    fi
    if [ -z "$m" ]; then
      m=tree-equal
      while IFS= read -r -d '' f; do
        n=$((n+1)); [ "$n" -le 5000 ] || { m=""; break; }
        a="$(git -C "$RP" rev-parse -q --verify "$tip:$f" 2>/dev/null)"; c="$(git -C "$RP" rev-parse -q --verify "$RBASE:$f" 2>/dev/null)"
        [ "$a" = "$c" ] || { m=""; break; }
      done < <(git -C "$RP" diff --name-only -z --no-renames "$mb" "$tip" 2>/dev/null)
      [ "$n" -gt 0 ] || m=""
    fi
  fi
  if [ -z "$m" ]; then case "$v" in SUBSUMED|EMPTY) m=file-newer;; *) m=unknown;; esac; fi
  printf '%s\t%s\n' "$tip" "$m"
}

# ---- run ----
if [ -n "$FROM" ]; then grep -v "^repo${TAB}class${TAB}" "$FROM" | LC_ALL=C tr -c '\011\012\040-\176' '?' > "$WORK/from.tsv"; RESULTS="$WORK/from.tsv"; TSV=""; REPO_ARG=""; else
emit() { printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" | LC_ALL=C tr -c '\011\040-\176' '?' >> "$RESULTS"; printf '\n' >> "$RESULTS"; }   # ASCII only: md/JSON stay valid
if [ -n "$TSV" ]; then
  ROWS="$WORK/rows.tsv"
  $AWK -F'\t' -v cl=",$CLASSES," -v only="$ONLY" 'index(cl, "," $2 ",")>0 && (only=="" || $1==only)' "$TSV" | sort -s -t"$TAB" -k1,1 > "$ROWS"
  [ "$LIMIT" -gt 0 ] && head -n "$LIMIT" "$ROWS" > "$ROWS.l" && mv "$ROWS.l" "$ROWS"
  N=$(wc -l < "$ROWS" | tr -d ' '); i=0; cur=""; ok=0
  progress "afx-branch-subsumption: $N branches"
  while IFS="$TAB" read -r key cls branch ahead behind; do
    [ -z "$key" ] && continue
    i=$((i+1))
    if [ "$key" != "$cur" ]; then
      cur="$key"; ok=0
      line="$($AWK -F'\t' -v k="$key" '$1==k {print; exit}' "$declare_map_file")"
      if [ -n "$line" ]; then
        p="$(printf '%s' "$line" | cut -f2)"; dflt="$(printf '%s' "$line" | cut -f3)"
        prep_repo "$key" "$p" "$dflt" && ok=1
      fi
    fi
    if [ "$ok" = 0 ]; then emit "$key" "$cls" "$branch" "ERROR${TAB}-${TAB}0${TAB}0${TAB}0${TAB}0${TAB}0${TAB}0${TAB}0${TAB}repo or base ref unavailable"; continue; fi
    res="$(analyze "$branch")"; res="$res${TAB}$(proof_method "$branch" "$(printf '%s' "$res" | cut -f1)")"
    emit "$key" "$cls" "$branch" "$res"
    progress "[$i/$N] $key $(printf '%s' "$res" | cut -f1,2) $branch"
  done < "$ROWS"
else
  LBL="${LABEL:-$(basename "$REPO_ARG")}"
  prep_repo "$LBL" "$REPO_ARG" "$DEFAULT" || { echo "afx-branch-subsumption: $REPO_ARG has no usable origin/$DEFAULT" >&2; exit 2; }
  for b in "${BRANCHES[@]}"; do
    res="$(analyze "$b")"; res="$res${TAB}$(proof_method "$b" "$(printf '%s' "$res" | cut -f1)")"; emit "$LBL" "-" "$b" "$res"; progress "$LBL $(printf '%s' "$res" | cut -f1,2) $b"
  done
fi

fi
# ---- outputs ----
{ printf '%s\n' "$HEADER"; cat "$RESULTS"; } > "$WORK/final.tsv"
OUTFAIL=0
if [ -n "$OUT" ]; then cp "$WORK/final.tsv" "$WORK/out.tsv" && mv "$WORK/out.tsv" "$OUT" || OUTFAIL=1; else cat "$WORK/final.tsv"; fi

if [ -n "$MD" ]; then
  $AWK -F'\t' '
    function esc(s,  o,i,c) { o=""; for (i=1;i<=length(s);i++) { c=substr(s,i,1); if (c=="\\" || c=="|" || c=="`") o=o "\\"; o=o c }; return o }
    NR==1 { next }
    { r=esc($1); v=$4; cnt[r SUBSEP v]++; rep[r]=1; tot[r]++; vs[v]=1; all[v]++
      if (v=="UNIQUE") { n++; row[n]=$0; uql[n]=$9+0 } }
    END {
      print "# Branch subsumption report"; print ""
      print "Read-only analysis against each repo default branch. SUBSUMED = every added hunk and file already on main and no deletion left to apply; MOSTLY = nearly; UNIQUE = < 80% or a file main lacks; DELETIONS = deletes something main still has; UNKNOWN = cannot verify (binary, mode, ignored-only, shallow, no merge-base, diff error); EMPTY = the branch changes nothing."; print ""
      printf "| repo | branches | SUBSUMED | MOSTLY | UNIQUE | DELETIONS | EMPTY | UNKNOWN | MISSING/ERROR |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n"
      for (r in rep) { printf "| %s | %d | %d | %d | %d | %d | %d | %d | %d |\n", r, tot[r], cnt[r SUBSEP "SUBSUMED"], cnt[r SUBSEP "MOSTLY"], cnt[r SUBSEP "UNIQUE"], cnt[r SUBSEP "DELETIONS"], cnt[r SUBSEP "EMPTY"], cnt[r SUBSEP "UNKNOWN"], cnt[r SUBSEP "MISSING"]+cnt[r SUBSEP "ERROR"]; T+=tot[r] }
      printf "| **all** | %d | %d | %d | %d | %d | %d | %d | %d |\n\n", T, all["SUBSUMED"], all["MOSTLY"], all["UNIQUE"], all["DELETIONS"], all["EMPTY"], all["UNKNOWN"], all["MISSING"]+all["ERROR"]
      print "## Largest UNIQUE branches (by unmatched line count)"; print ""
      print "| # | repo | branch | class | unique lines | unique files | ratio | evidence |\n|--:|---|---|---|--:|--:|--:|---|"
      for (k=1;k<=20;k++) { best=-1; bi=0; for (i=1;i<=n;i++) if (!(i in used) && uql[i]>best) { best=uql[i]; bi=i }
        if (bi==0) break; used[bi]=1; split(row[bi],a,"\t"); e=esc(a[13])
        printf "| %d | %s | %s | %s | %s | %s | %s | %s |\n", k, esc(a[1]), esc(a[3]), a[2], a[9], a[10], a[5], e }
    }' "$WORK/final.tsv" > "$WORK/out.md"; mdrc=$?
  if [ "$mdrc" = 0 ]; then mv "$WORK/out.md" "$MD" || OUTFAIL=1; else OUTFAIL=1; echo "afx-branch-subsumption: md generation failed; not written" >&2; fi
fi

if [ -n "$JSON" ]; then
  "$PYTHON3" -I -c '
import sys, json
def n(x):
    try: return int(x)
    except ValueError: return 0
rows = []
for i, l in enumerate(sys.stdin.buffer.read().decode("utf-8", "replace").split("\n")):
    if i == 0 or not l: continue
    f = (l.split("\t") + [""] * 15)[:15]
    rows.append({"repo": f[0], "class": f[1], "branch": f[2], "verdict": f[3], "ratio": None if f[4] == "-" else float(f[4]),
                 "meaningful": n(f[5]), "same": n(f[6]), "moved": n(f[7]), "unique_lines": n(f[8]), "unique_files": n(f[9]),
                 "deleted_in_main": n(f[10]), "truncated": n(f[11]), "evidence": f[12], "sha": f[13], "method": f[14] or "unknown"})
print(json.dumps(rows, indent=1))' < "$WORK/final.tsv" > "$WORK/out.json"; jrc=$?
  if [ "$jrc" = 0 ]; then mv "$WORK/out.json" "$JSON" || OUTFAIL=1; else OUTFAIL=1; echo "afx-branch-subsumption: json generation failed; not written" >&2; fi
fi

[ "$OUTFAIL" = 1 ] && { echo "afx-branch-subsumption: an output file could not be produced -> exit 4" >&2; exit 4; }
bad="$($AWK -F'\t' 'NR>1 && ($4=="ERROR" || $4=="MISSING" || $4=="UNKNOWN") {n++} END {print n+0}' "$WORK/final.tsv")"
if [ "$bad" -gt 0 ] || [ "$FETCH_FAILED" = 1 ]; then
  echo "afx-branch-subsumption: $bad ERROR/MISSING/UNKNOWN row(s), fetch_failed=$FETCH_FAILED -> exit 3" >&2; exit 3
fi
exit 0
