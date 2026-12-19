# afx-platform.sh: OS-detection helpers so the rest of afx-guard runs the same
# way on macOS (BSD userland), Linux (Replit repls, GNU userland) and Windows
# (Git Bash / MSYS2, GNU userland). Source it, don't execute it:
#
#   . "$(dirname "$0")/afx-platform.sh"
#
# Design: there are really only two userlands to support, not three.
# Git for Windows' bash ships MSYS2's coreutils, which are the GNU tools
# (GNU sed, GNU stat, GNU md5sum). So every function below branches on
# "Darwin (BSD tools) vs everything else (GNU tools)", and a THIRD, narrower
# branch only where Windows genuinely has no POSIX equivalent at all
# (load average, swap/memory pressure) and has to shell out to PowerShell.
#
# Mac-only steps (xcodebuild, simctl, sips, altool) are NOT made portable here
# on purpose — they are gated with afx_platform_require_mac in the scripts
# that call them, per the task constraint that this is Apple tooling only.
#
# STABLE CONSUMER INTERFACE — AFX_GUARD_DIR: every afx-guard entrypoint that
# sources a sibling script (afx-platform.sh, afx-run.sh) resolves that
# sibling's directory in this order: (1) $AFX_GUARD_DIR if set, (2) the
# directory containing the invoked script itself (`dirname "$0"` /
# `dirname "${BASH_SOURCE[0]}"`). Other repos in the portfolio (e.g.
# afx-local-ai's mac/scripts/*.sh) call these scripts by path from outside
# this repo; today several of them hardcode an absolute path to one
# machine's clone of the hub (afx-hub, formerly afx-holding-group). Setting `export AFX_GUARD_DIR=/path/
# to/afx-hub/scripts/afx-guard` before calling any afx-guard
# script is the supported way to avoid that hardcoding — it does not change
# any script's own path or CLI/exit-code interface, it only changes where
# that script looks for ITS sibling scripts. Unset, behavior is unchanged
# from before this variable existed (pure backward compatibility).
set -u
# R83: standard ~/.afx paths come from the registry (afx_home). Single-file installs (no afx-home.sh / registry beside this script) get the flat v0 fallback.
_AFX_HD="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"; [ -f "$_AFX_HD/afx-home.sh" ] || _AFX_HD="${AFX_GUARD_DIR:-}"
[ -f "$_AFX_HD/afx-home.sh" ] && . "$_AFX_HD/afx-home.sh"
type afx_home >/dev/null 2>&1 || afx_home() { local r="${AFX_HOME_ROOT:-$HOME/.afx}" k="${1:-}" d; if [ "$k" != root ]; then for d in state logs secrets guard cache set-aside; do [ -e "$r/$d/$k" ] && { printf '%s' "$r/$d/$k${2:+/$2}"; return 0; }; done; r="$r/$k"; fi; printf '%s' "$r${2:+/$2}"; }

afx_platform_os() {
  # Prints: mac | linux | windows
  case "$(uname -s 2>/dev/null)" in
    Darwin) echo mac ;;
    Linux) echo linux ;;
    MINGW*|MSYS*|CYGWIN*) echo windows ;;
    *) echo unknown ;;
  esac
}

afx_native_path() {
  # Prints $1 as a native mixed path (C:/Users/x/...) on Git Bash / MSYS2, where bash shows its own mounts (/tmp, /c/Users/..) that node and git
  # do not understand. Elsewhere, or without cygpath, prints $1 unchanged.
  if [ "$(afx_platform_os)" = windows ] && command -v cygpath >/dev/null 2>&1; then cygpath -m -- "$1" 2>/dev/null || printf '%s' "$1"; else printf '%s' "$1"; fi
}


afx_platform_is_bsd() { [ "$(afx_platform_os)" = mac ]; }
afx_platform_is_gnu() { ! afx_platform_is_bsd; }

afx_platform_require_mac() {
  # Call at the top of any script that shells out to xcodebuild/simctl/sips/
  # altool. Prints why and exits 3 on any non-Mac platform.
  local caller="${1:-this step}"
  if [ "$(afx_platform_os)" != mac ]; then
    echo "$caller is Mac-only (Xcode/simctl toolchain); skipping on $(afx_platform_os)" >&2
    return 3
  fi
  return 0
}

afx_platform_ncpu() {
  case "$(afx_platform_os)" in
    mac) sysctl -n hw.ncpu 2>/dev/null ;;
    linux) nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null ;;
    windows)
      # Windows always exports this into every process, Git Bash included.
      if [ -n "${NUMBER_OF_PROCESSORS:-}" ]; then echo "$NUMBER_OF_PROCESSORS"
      else nproc 2>/dev/null || echo 4; fi
      ;;
    *) nproc 2>/dev/null || echo 4 ;;
  esac
}

afx_platform_load1() {
  # Test hook: AFX_FAKE_LOAD1_FILE names a file holding the load number to report (tests change it mid-wait); never set in real use.
  if [ -n "${AFX_FAKE_LOAD1_FILE:-}" ] && [ -r "$AFX_FAKE_LOAD1_FILE" ]; then head -1 "$AFX_FAKE_LOAD1_FILE"; return 0; fi
  # Prints a 1-minute load-average-style number. On Windows there is no true
  # loadavg concept (no run-queue-length metric exposed cheaply); this
  # approximates it as (CPU% busy / 100 * ncpu), which is comparable enough
  # for a "is this machine saturated" preflight gate, not bit-for-bit
  # equivalent to POSIX loadavg. Documented as an approximation in the parity
  # matrix — do not use it for anything more precise than a go/no-go gate.
  case "$(afx_platform_os)" in
    mac) sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' ;;
    linux) awk '{print $1}' /proc/loadavg 2>/dev/null || uptime | sed -E 's/.*load average[s]?: ([0-9.]+).*/\1/' ;;
    windows)
      local pct ncpu
      pct=$(powershell.exe -NoProfile -Command \
        "(Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples.CookedValue" 2>/dev/null \
        | tr -d '\r' | head -1)
      ncpu=$(afx_platform_ncpu)
      if [ -n "$pct" ]; then awk -v p="$pct" -v n="$ncpu" 'BEGIN{printf "%.2f", (p/100.0)*n}'
      else echo 0; fi
      ;;
    *) echo 0 ;;
  esac
}

afx_platform_mem_summary() {
  # One-line human-readable memory/swap pressure summary for a preflight log.
  case "$(afx_platform_os)" in
    mac) sysctl vm.swapusage 2>/dev/null | sed 's/^vm\.swapusage: *//' ;;
    linux)
      if command -v free >/dev/null 2>&1; then free -h | awk 'NR==2{print "mem used="$3" free="$4" avail="$7} NR==3{print "swap used="$3" free="$4}'
      else awk '/MemTotal|MemAvailable|SwapTotal|SwapFree/{printf "%s=%dMB ", $1, $2/1024}' /proc/meminfo 2>/dev/null; echo; fi
      ;;
    windows)
      powershell.exe -NoProfile -Command \
        "\$o=Get-CimInstance Win32_OperatingSystem; '{0}={1}MB {2}={3}MB' -f 'freeMB',([math]::Round(\$o.FreePhysicalMemory/1024)),'totalMB',([math]::Round(\$o.TotalVisibleMemorySize/1024))" \
        2>/dev/null | tr -d '\r'
      ;;
    *) echo "unknown" ;;
  esac
}

afx_platform_mem_free_pct() {
  # Prints the macOS system-wide free memory percentage (from `memory_pressure`, e.g. "84"),
  # or empty when the tool is missing or the output has no such line. Mac-only: other
  # platforms print nothing, and callers treat empty as "unknown".
  # L-001 (2026-11-08): swap used stays high after pressure ends (macOS keeps swapped pages
  # until they are touched), so swap alone is not evidence of thrash. This is the real-pressure
  # signal that decides whether an over-threshold swap FAILs or only WARNs.
  case "$(afx_platform_os)" in
    mac)
      command -v memory_pressure >/dev/null 2>&1 || return 0
      memory_pressure 2>/dev/null | awk '/System-wide memory free percentage/ {gsub("%", "", $5); print $5; exit}'
      ;;
    *) ;;
  esac
}

afx_platform_swap_used_gb() {
  # Prints swap *used* in GB (one decimal), or empty if it cannot be determined.
  # L-001 (2026-09-26 PYP incident): swap thrash after long uptime silently
  # turned every build/sim step into a multi-minute timeout, and looked like a
  # code/network/lock problem until `sysctl vm.swapusage` was checked — by
  # then the Mac needed a restart. This is the machine-readable form of that
  # check, used by afx-preflight.sh to FAIL before a build starts instead of
  # after it has already wedged.
  case "$(afx_platform_os)" in
    mac)
      sysctl vm.swapusage 2>/dev/null | sed -nE 's/.*used = ([0-9.]+)M.*/\1/p' | awk '{printf "%.1f", $1/1024}'
      ;;
    linux)
      if command -v free >/dev/null 2>&1; then
        free -m 2>/dev/null | awk '/^Swap:/{printf "%.1f", $3/1024}'
      else
        awk '/SwapTotal/{t=$2} /SwapFree/{f=$2} END{if (t>0) printf "%.1f", (t-f)/1024/1024}' /proc/meminfo 2>/dev/null
      fi
      ;;
    windows)
      # No direct swap/pagefile-used counter cheaply available via CIM without
      # extra permissions; approximate as (committed - physical used) is not
      # reliable enough for a gate, so this is left unmeasured on Windows —
      # documented gap in AFX_PLATFORM_PARITY.md, not silently wrong.
      echo ""
      ;;
    *) echo "" ;;
  esac
}

afx_platform_disk_free_gb() {
  # afx_platform_disk_free_gb <path>
  local p="${1:-.}"
  case "$(afx_platform_os)" in
    mac) df -g "$p" 2>/dev/null | awk 'NR==2{print $4}' ;;
    linux|windows) df -BG "$p" 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}' ;;
    *) df -k "$p" 2>/dev/null | awk 'NR==2{printf "%d", $4/1024/1024}' ;;
  esac
}

afx_platform_home_quota_gb() {
  # Linux-only: a Replit repl's `df` reports the container's overlay filesystem
  # (tens of GB free), but $HOME sits on a much smaller, separately-quota'd
  # volume (~5 GB in practice) that `df` does not reflect at all — a repl can
  # show "28GB free" from afx_platform_disk_free_gb and still hit EDQUOT
  # writing to $HOME. Confirmed 2026-09-27: HTR's repl hit EDQUOT (even under
  # /tmp, which is also inside the quota'd volume there) from two concurrent
  # agent E2E checkouts, fixed by afx-remote-gate.sh's flock serialization
  # (#198) and shared --store-dir (#199). This is a real `du` walk of $HOME
  # (excluding ~/workspace, which is the one large, legitimately-necessary
  # directory), so it costs real time on a large home — call it in preflight,
  # not in a hot loop.
  du -sm --exclude=workspace "$HOME" 2>/dev/null | awk '{printf "%.2f", $1/1024}'
}

afx_platform_md5() {
  # afx_platform_md5 <file> -> prints the hex digest only (no filename).
  local f="$1"
  if command -v md5sum >/dev/null 2>&1; then md5sum "$f" 2>/dev/null | awk '{print $1}'
  elif command -v md5 >/dev/null 2>&1; then md5 -q "$f" 2>/dev/null
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -md5 "$f" 2>/dev/null | awk '{print $NF}'
  else echo "NO_MD5_TOOL" >&2; return 1; fi
}

afx_platform_sed_inplace() {
  # afx_platform_sed_inplace 's/foo/bar/' file [file...]
  # GNU sed (Linux, and Windows Git Bash via MSYS2 coreutils) takes -i with
  # no argument for "no backup". BSD sed (macOS) requires -i '' (a mandatory,
  # even if empty, backup-suffix argument).
  local script="$1"; shift
  if afx_platform_is_bsd; then
    sed -i '' -e "$script" "$@"
  else
    sed -i -e "$script" "$@"
  fi
}

afx_platform_stat_mtime() {
  # afx_platform_stat_mtime <file> -> epoch seconds of last modification.
  local f="$1"
  if afx_platform_is_bsd; then stat -f %m "$f" 2>/dev/null
  else stat -c %Y "$f" 2>/dev/null; fi
}

afx_platform_date_to_epoch() {
  # afx_platform_date_to_epoch <UTC ISO 8601, e.g. 2026-09-27T11:00:00Z>
  # BSD date (macOS) needs -j -f with an explicit strptime format; GNU date
  # (Linux, Windows/Git-Bash) parses ISO 8601 directly with -d.
  local iso="$1"
  if afx_platform_is_bsd; then
    date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null
  else
    date -u -d "$iso" +%s 2>/dev/null
  fi
}

# --- Holder liveness (2026-11-19) -----------------------------------------------------------------------------------------------------------
# A lock file stores a pid. On Windows Git Bash `$$` is an MSYS pid, NOT the Windows pid, MSYS pids are small and reused, and `kill -0` on a pid of
# another session's process tree is unreliable: a day-old heavy-gate-2.lock (a venture land, Lenovo, 2026-11-18) kept a gate slot. So a holder now records
# the MSYS pid, the Windows pid (/proc/<pid>/winpid), the host name and a process start token, and is judged by afx_platform_proc_alive:
#   windows : kill -0 on the MSYS pid, else `tasklist //FI "PID eq <winpid>"`; a pid that exists but whose start token differs (pid reuse) is dead
#   others  : kill -0, plus the `ps -o lstart=` start token when one was recorded
# AFX_PLATFORM_PROC_ROOT (default /proc) lets tests point at a fake /proc.
afx_platform_hostname() { hostname 2>/dev/null || uname -n 2>/dev/null || echo unknown; }
afx_platform_winpid() {  # afx_platform_winpid <pid>: the Windows pid of an MSYS pid (the pid itself elsewhere)
  local f="${AFX_PLATFORM_PROC_ROOT:-/proc}/$1/winpid" w=""
  if [ "$(afx_platform_os)" = windows ] && [ -r "$f" ]; then w="$(tr -d '\r\n ' < "$f" 2>/dev/null)"; fi
  printf '%s' "${w:-$1}"
}
afx_platform_proc_start() {  # afx_platform_proc_start <os pid: winpid on windows>: an opaque start token; empty when it cannot be read
  case "$(afx_platform_os)" in
    windows) powershell -NoProfile -NonInteractive -Command "try{(Get-Process -Id $1 -ErrorAction Stop).StartTime.ToFileTimeUtc()}catch{}" 2>/dev/null | tr -d '\r\n ' ;;
    *) ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//' | tr -s ' ' ;;
  esac
}
afx_platform_proc_record() {  # afx_platform_proc_record <msys pid>: one line "msys_pid=.. win_pid=.. host=.. proc_start=.." (values without spaces)
  local w st; w="$(afx_platform_winpid "$1")"; st="$(afx_platform_proc_start "$w" | tr -d ' ')"
  printf 'msys_pid=%s win_pid=%s host=%s proc_start=%s\n' "$1" "$w" "$(afx_platform_hostname | tr -d ' ')" "$st"
}
afx_platform_proc_alive() {  # afx_platform_proc_alive <pid> [winpid] [recorded start token] [recorded host]; 0 = alive (or cannot be judged)
  local pid="$1" w="${2:-}" st="${3:-}" host="${4:-}" now cur
  [ -n "$pid" ] || return 1
  if [ -n "$host" ] && [ "$host" != "$(afx_platform_hostname | tr -d ' ')" ]; then return 0; fi   # another machine's lock: a local pid says nothing
  if [ "$(afx_platform_os)" = windows ] && [ -n "$w" ]; then
    if kill -0 "$pid" 2>/dev/null; then
      if [ -r "${AFX_PLATFORM_PROC_ROOT:-/proc}/$pid/winpid" ]; then
        cur="$(afx_platform_winpid "$pid")"
        [ "$cur" = "$w" ] || return 1                     # the MSYS pid now belongs to another process (reused)
      fi
    elif command -v tasklist >/dev/null 2>&1; then
      case "$(tasklist //FI "PID eq $w" //NH //FO CSV 2>/dev/null)" in *"\"$w\""*) ;; *) return 1 ;; esac
    else return 1; fi
  else
    kill -0 "$pid" 2>/dev/null || return 1
  fi
  if [ -n "$st" ]; then
    now="$(afx_platform_proc_start "${w:-$pid}" | tr -d ' ')"
    [ -z "$now" ] || [ "$now" = "$(printf '%s' "$st" | tr -d ' ')" ] || return 1   # same pid, different start time: pid reuse
  fi
  return 0
}

afx_platform_trash_cmd() {
  # afx_platform_trash_cmd <folder> <repo-main-checkout> [merged-tip-commit...]
  # Prints the ONE-LINE command that disposes of a leftover worktree folder that `git worktree remove` could not delete ("Directory not
  # empty", "Permission denied", a pnpm hardlink tree): move it to the Trash (never rm -rf, per the owner rule) then prune git's records.
  # Run it only after confirming the branch tip is on GitHub (afx-land.sh --cleanup already did).
  local d="$1" r="$2" guard tips=""
  [ $# -ge 3 ] && { shift 2; tips="$(printf '%s,' "$@")"; tips="${tips%,}"; }
  guard="${AFX_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  [ -n "$guard" ] || guard="$(afx_home afx-guard)"
  case "$(afx_platform_os)" in
    mac) printf "osascript -e 'tell application \"Finder\" to delete POSIX file \"%s\"' && git -C \"%s\" worktree prune\n" "$d" "$r" ;;
    windows) if command -v cygpath >/dev/null 2>&1; then guard="$(cygpath -m "$guard")"; r="$(cygpath -m "$r")"; d="$(cygpath -m "$d")"; fi
             printf 'powershell -NoProfile -ExecutionPolicy Bypass -File "%s/windows/afx-worktree-remove.ps1" -RepoPath "%s" -WorktreePath "%s"%s\n' "$guard" "$r" "$d" "${tips:+ -TipCommit $tips}" ;;
    *) printf 'gio trash "%s" && git -C "%s" worktree prune\n' "$d" "$r" ;;
  esac
}

afx_platform_timeout() {
  # afx_platform_timeout <seconds> <command...>
  # Prefers a real `timeout` (GNU coreutils: stock on Linux; on macOS only if
  # `coreutils` is brew-installed; on Windows Git Bash it is NOT bundled by
  # default). Falls back to `gtimeout` (Homebrew's prefixed name), then to a
  # pure-bash background+kill implementation so this never hard-depends on an
  # external binary that might be missing on a given machine.
  local secs="$1"; shift
  # type -P (executables only): a caller may define a `timeout` shell function that points back here
  if type -P timeout >/dev/null 2>&1; then
    command timeout "$secs" "$@"
    return $?
  elif type -P gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"
    return $?
  fi
  # Pure fallback (no timeout/gtimeout binary). CRITICAL: must preserve stdin.
  # Callers pipe a heredoc into `ssh bash -s`; a backgrounded command in
  # non-interactive bash has its stdin silently redirected from /dev/null, so the
  # old `"$@" &` made afx-remote-gate.sh reach ssh with an EMPTY script and exit 0
  # with no output — the 2026-09-30 "gate runs 40+ min, no result" incident.
  # Prefer perl: it forks so the child inherits our stdin via exec, while the
  # parent enforces the timeout (124 on timeout, like GNU timeout).
  if command -v perl >/dev/null 2>&1; then
    perl -e '
      my $s = shift @ARGV;
      my $pid = fork();
      die "afx_timeout fork: $!\n" unless defined $pid;
      if ($pid == 0) { exec { $ARGV[0] } @ARGV or exit 127; }
      my $timed_out = 0;
      local $SIG{ALRM} = sub { $timed_out = 1; kill "TERM", $pid; };
      alarm $s;
      waitpid($pid, 0);
      my $st = $?;
      exit 124 if $timed_out;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@"
    return $?
  fi
  # Last-resort bash fallback: keep stdin with <&0 so the heredoc still reaches
  # the command even though it is backgrounded for the timeout.
  "$@" <&0 &
  local cmd_pid=$!
  ( sleep "$secs" && kill -TERM "$cmd_pid" 2>/dev/null ) &
  local watcher_pid=$!
  local rc
  wait "$cmd_pid" 2>/dev/null
  rc=$?
  kill "$watcher_pid" 2>/dev/null
  wait "$watcher_pid" 2>/dev/null
  return "$rc"
}

# afx_config_get <key>: one configuration value (org, hubRepo, extraOrgs, clonesRootMac, clonesRootWindows, registryFile, brand,
# quickstartDoc, enabledModules, policyPacks). Order: $AFX_CONFIG, then ~/.afx/afx.config.json (read by afx-config.mjs, needs
# node), else the built-ins from afx-config-defaults.sh (no node needed): neutral, or the tenant preset
# afx-config-defaults.afx.sh when that private file sits next to it. Paths come back with a leading "~"; expand
# with ${v/#\~/$HOME}. Prints nothing and returns 1 for an unknown key. Schema: afx.config.schema.json.
_AFX_PLATFORM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
[ -f "$_AFX_PLATFORM_DIR/afx-config-defaults.sh" ] && . "$_AFX_PLATFORM_DIR/afx-config-defaults.sh"
afx_config_get() {
  local key="$1" f="${AFX_CONFIG:-$(afx_home afx.config.json)}" js v
  js="$_AFX_PLATFORM_DIR/afx-config.mjs"
  if [ -f "$f" ] && [ -f "$js" ] && command -v node >/dev/null 2>&1; then
    js=$(cygpath -m "$js" 2>/dev/null || echo "$js")
    if v=$(node "$js" get "$key" 2>/dev/null); then echo "$v"; return 0; fi
  fi
  if type _afx_config_default >/dev/null 2>&1; then _afx_config_default "$key"; else return 1; fi
}

# afx_owner_regex: ERE that matches a git remote URL owned by the configured org (config keys org + extraOrgs); never matches
# when none is configured. Callers let AFX_GH_OWNERS override it.
afx_owner_regex() {
  local list x
  list=$(afx_config_get org)
  for x in $(afx_config_get extraOrgs); do list="${list:+$list|}$x"; done
  if [ -n "$list" ]; then echo "[:/]($list)/"; else echo "a^"; fi
}

afx_platform_clones_root() {
  # Best-effort default root for the "all venture clones" directory, used by
  # preflight/fragment-audit/preserve-all when no root is passed explicitly.
  # Only meaningful on the Mac coordinator today; other platforms should pass
  # an explicit root and this is just a sane fallback so a bare invocation
  # doesn't crash with an empty path.
  local _acr
  case "$(afx_platform_os)" in
    mac) _acr=$(afx_config_get clonesRootMac); echo "${_acr/#\~/$HOME}" ;;
    linux) echo "$HOME/workspace" ;;
    windows) echo "${AFX_CLONES_ROOT:-$HOME/Projects}" ;;
    *) echo "$HOME" ;;
  esac
}

# afx_clones_root: THE one clones root of this machine (owner 2026-11-19: one clones root per machine, from machine.conf).
# Order: env AFX_CLONES_ROOT, machine.conf `clones=`, machine.conf `root=`, then afx_platform_clones_root. Windows paths (C:\x) are
# converted to the POSIX form when cygpath exists. Prints nothing when no root is known (Replit). Mac: a _clones folder under its Projects folder.
# Windows: a _clones folder under its Projects folder (confirmed 2026-11-19).
afx_clones_root() {
  local v="${AFX_CLONES_ROOT:-}" c="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
  [ -z "$v" ] && v=$(sed -n 's/^clones=//p' "$c" 2>/dev/null | head -1 | tr -d '\r')
  [ -z "$v" ] && v=$(sed -n 's/^root=//p' "$c" 2>/dev/null | head -1 | tr -d '\r')
  [ -z "$v" ] && v=$(afx_platform_clones_root 2>/dev/null)
  v="${v/#\~/$HOME}"
  case "$v" in *\\*|[A-Za-z]:[\\/]*) command -v cygpath >/dev/null 2>&1 && v=$(cygpath -u "$v" 2>/dev/null || echo "$v");; esac
  printf '%s\n' "${v%/}"
}
# afx_wt_root: where the ONLY extra checkouts live: <clones root>/_wt (short path, so Windows path limits are not hit).
afx_wt_root() { local r; r=$(afx_clones_root); [ -n "$r" ] && printf '%s/_wt\n' "$r"; }

# afx_git_fix_credential_helper
# A repo-level `credential.helper store --file=.git/credentials` is relative to the working directory, and in a worktree `.git` is a
# FILE, so every authenticated git call there fails (lesson 28). Rewrite that one relative form in the shared repo config to the
# absolute <git-common-dir>/credentials, so the main clone and every worktree read the same file. Any other helper is left alone.
# Silent; always returns 0. Call it from inside a repo or worktree.
afx_git_fix_credential_helper() {
  local gc cur
  gc="$(git rev-parse --git-common-dir 2>/dev/null)" || return 0
  gc="$(cd "$gc" 2>/dev/null && pwd)" || return 0
  cur="$(git config --local --get-all credential.helper 2>/dev/null)" || return 0
  case "$cur" in
    *"--file=.git/credentials"*|*"--file=./.git/credentials"*)
      git config --local --unset-all credential.helper 2>/dev/null
      printf '%s\n' "$cur" | while IFS= read -r h; do
        h="${h//--file=.\/.git\/credentials/--file=$gc/credentials}"
        h="${h//--file=.git\/credentials/--file=$gc/credentials}"
        git config --local --add credential.helper "$h" 2>/dev/null
      done;;
  esac
  return 0
}

# afx_clone_dir <clones-root> <local-dir> <slug>
# Prints the canonical clone folder of one venture, or nothing (rc 1) when it cannot be found.
# 1. flat layout (Macs): <clones-root>/<local-dir>
# 2. nested layout (the Lenovo): the composed per-machine registry, allforx-projects.json, found at $AFX_PROJECTS_JSON, else
#    <AllForX root = parent of the clones root>/afx-projects.json, else <clones-root>/afx-projects.json (the pre-0.1.3 name allforx-projects.json is also read); the project whose key, name or repo basename (repo/slug/github/path field), or an entry of its `aliases` array (so
#    org/repo-name matches "repo-name") matches the local dir or the slug (case-insensitive). Uses python3, else python, else the Windows `py -3` launcher (Git Bash).
# Never guesses a path that does not hold a git checkout.
afx_clone_dir() {
  local root="$1" ldir="$2" slug="$3" d reg p
  d="$root/$ldir"
  if [ -d "$d/.git" ] || [ -f "$d/.git" ]; then printf '%s
' "$d"; return 0; fi
  reg="${AFX_PROJECTS_JSON:-}"
  if [ -z "$reg" ]; then   # the registry lives in the AllForX root (parent of a _clones folder), else in the clones root itself; either name
    local _n _r; for _r in "${root%/*}" "$root"; do for _n in afx-projects.json allforx-projects.json; do
      [ -z "$reg" ] && [ -f "$_r/$_n" ] && reg="$_r/$_n"; done; done
    [ -z "$reg" ] && reg="$root/afx-projects.json"
  fi
  local py=()
  if command -v python3 >/dev/null 2>&1; then py=(python3); elif command -v python >/dev/null 2>&1; then py=(python); elif command -v py >/dev/null 2>&1; then py=(py -3); fi
  [ -f "$reg" ] && [ "${#py[@]}" -gt 0 ] || return 1
  p="$("${py[@]}" -I - "$reg" "$ldir" "$slug" <<'PYEOF'
import json, sys
reg, ldir, slug = sys.argv[1:4]
want = {ldir.lower(), slug.lower()}
for pr in json.load(open(reg, encoding="utf-8-sig")).get("projects", []):
    names = {str(pr.get("key", "")).lower(), str(pr.get("name", "")).lower()}
    al = pr.get("aliases", [])
    for a in (al if isinstance(al, list) else [al]):
        if str(a).strip():
            names.add(str(a).strip().replace("\\", "/").rstrip("/").split("/")[-1].lower())
    for f in ("repo", "slug", "github", "path"):
        v = str(pr.get(f, "")).replace("\\", "/").rstrip("/")
        if v:
            names.add(v.split("/")[-1].lower())
    if names & want:
        print(pr.get("path", ""))
        break
PYEOF
)" || return 1
  [ -n "$p" ] || return 1
  command -v cygpath >/dev/null 2>&1 && p="$(cygpath -u "$p")"
  if [ -d "$p/.git" ] || [ -f "$p/.git" ]; then printf '%s
' "$p"; return 0; fi
  return 1
}

afx_platform_set_aside_dest() {
  # afx_platform_set_aside_dest <worktree>
  # Prints the folder where things from a worktree that is about to be removed are kept: <root>/<date>/<repo>/<worktree-name>.
  # Root is $AFX_SET_ASIDE_DIR, default ~/.afx/set-aside (outside every clone, never in git, never emptied by an agent).
  local wt="$1" common repo
  common=$(cd "$wt" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd) || common=""
  repo=$(basename "$(dirname "${common:-$wt}")")
  printf '%s/%s/%s/%s\n' "${AFX_SET_ASIDE_DIR:-$(afx_home set-aside)}" "$(date +%Y-%m-%d)" "$repo" "$(basename "$wt")"
}

afx_platform_set_aside_secrets() {
  # afx_platform_set_aside_secrets <worktree>
  # `git worktree remove` deletes gitignored files without a word, and a clean `git status` does not show them. On 2026-10-13 an
  # untracked .env.production went that way with no copy. Before a worktree is removed, copy every gitignored or untracked env/key
  # file (.env, .env.*, *.p8, *.pem, *.jks, *.keystore, *.mobileprovision; not *.example/*.sample/*.template/*.dist) to the set-aside
  # folder, mode 600. Prints one line when it kept something. Returns 1 if a file could not be copied (the caller must then not remove).
  local wt="$1" dest n=0 f rel
  dest="$(afx_platform_set_aside_dest "$wt")/secrets"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$rel" in */) continue;; esac
    case "$(basename "$rel")" in
      *.example|*.sample|*.template|*.dist) continue;;
      .env|.env.*|*.p8|*.pem|*.jks|*.keystore|*.mobileprovision) ;;
      *) continue;;
    esac
    f="$wt/$rel"; [ -f "$f" ] || continue
    mkdir -p "$dest/$(dirname "$rel")" && cp -p "$f" "$dest/$rel" && chmod 600 "$dest/$rel" || { echo "afx-platform: could not set aside $f" >&2; return 1; }
    n=$((n+1))
  done <<AFX_SA_EOF
$( { git -C "$wt" ls-files --others --exclude-standard --directory; git -C "$wt" ls-files --others --ignored --exclude-standard --directory; } 2>/dev/null | sort -u)
AFX_SA_EOF
  [ "$n" -gt 0 ] && echo "set aside $n env/key file(s) from $(basename "$wt") in $dest (mode 600)"
  return 0
}

# ---- Posture (owner directive 2026-10-21: zero users, so monitors must not wake paid Replit apps) ----
# afx_posture_resolve: prints "<value> <source>" where source is env | machine.conf | default.
# Order: env AFX_POSTURE, else the `posture=` line of machine.conf (read like `root=` in afx-sweep.sh; AFX_MACHINE_CONF overrides the
# path for tests), else parked. Only the literal value `live` is live; unset or anything else is PARKED.
afx_posture_resolve() {
  local v="" src=default conf="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
  if [ -n "${AFX_POSTURE:-}" ]; then v="$AFX_POSTURE"; src=env
  else
    v=$(sed -n 's/^posture=//p' "$conf" 2>/dev/null | head -1 | tr -d '\r')
    [ -n "$v" ] && src=machine.conf
  fi
  [ "$v" = live ] || v=parked
  printf '%s %s\n' "$v" "$src"
}
# afx_posture_parked: returns 0 (true) when parked, 1 when live.
afx_posture_parked() { [ "$(afx_posture_resolve | cut -d' ' -f1)" != live ]; }
# afx_posture_gate <script-name> <force 0|1>: call at the top of a fleet monitor. Returns 0 to carry on, 1 after printing the single
# skip line (the caller then does `exit 0`). A manual --force run (force=1) always proceeds.
afx_posture_gate() {
  [ "${2:-0}" = 1 ] && return 0
  if afx_posture_parked; then
    echo "$1: parked: skipped (set posture=live in machine.conf or AFX_POSTURE=live to run)"
    return 1
  fi
  local why; why="$(afx_posture_timer_parked "$1")" || return 0
  echo "$1: parked: skipped ($why)"
  return 1
}
# PER-TIMER POSTURE (owner 2026-11-29: posture=live un-parked every timer at once, and the Replit-touching ones cost money). posture=live still means "live" for every timer
# EXCEPT the ones parked below; a per-timer setting can only PARK a timer, never un-park one on a parked machine. The timer key is the gate name without the leading `afx-` and
# a trailing `-timer`, dashes as underscores: afx-main-health(-timer) -> main_health, afx-replit-sync(-timer) -> replit_sync, afx-sync-clones-timer -> sync_clones,
# afx-consolidate-timer -> consolidate, afx-scheduler -> scheduler, afx-uptime-probe -> uptime_probe, afx-replit-size-keeper(-timer) -> replit_size_keeper, afx-trackers-timer -> trackers.
# Ways to park one (first hit wins), in machine.conf (AFX_MACHINE_CONF) or env:
#   <key>_posture=parked      e.g. replit_sync_posture=parked
#   timers=a,b,c              an ALLOW list: when the line exists, only the listed timers run (dashes or underscores), every other timer is parked
#   AFX_POSTURE_<KEY>=parked  env (upper-case key), e.g. AFX_POSTURE_REPLIT_SYNC=parked
# Default (no such keys): posture=live behaves as before. --force always bypasses.
afx_posture_timer_key() { printf '%s' "$1" | sed -E 's/^afx-//; s/-timer$//; s/-/_/g'; }
afx_posture_timer_parked() {  # prints the reason and returns 0 when this timer is parked by a per-timer setting; returns 1 otherwise
  local k conf ev v t item kk
  k="$(afx_posture_timer_key "$1")"; conf="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
  kk="$(printf '%s' "$k" | tr 'a-z' 'A-Z')"; eval "ev=\"\${AFX_POSTURE_$kk:-}\""
  if [ "$ev" = parked ]; then printf 'timer %s is parked by AFX_POSTURE_%s=parked' "$k" "$kk"; return 0; fi
  v="$(sed -n "s/^${k}_posture=//p" "$conf" 2>/dev/null | head -1 | tr -d '\r ')"
  if [ "$v" = parked ]; then printf 'timer %s is parked by %s_posture=parked in machine.conf' "$k" "$k"; return 0; fi
  t="$(sed -n 's/^timers=//p' "$conf" 2>/dev/null | head -1 | tr -d '\r ')"
  if [ -n "$t" ]; then
    for item in $(printf '%s' "$t" | tr ',' ' '); do [ "$(afx_posture_timer_key "$item")" = "$k" ] && return 1; done
    printf 'timer %s is not in timers=%s in machine.conf' "$k" "$t"; return 0
  fi
  return 1
}

# afx_timer_max_load: load limit above which the AFX timers skip a run. Precedence: env AFX_TIMER_MAX_LOAD, then
# `timer_max_load=N` in machine.conf (AFX_MACHINE_CONF), then 8. Per machine: the 8 default is an 8 GB-Mac number.
afx_timer_max_load() {
  local v c
  if [ -n "${AFX_TIMER_MAX_LOAD:-}" ]; then printf '%s\n' "$AFX_TIMER_MAX_LOAD"; return 0; fi   # returned as-is: a bad env value stays a usage error in the timers that validate it
  c="${AFX_MACHINE_CONF:-$HOME/.claude/hooks/afx-guard/machine.conf}"
  v="$(sed -n 's/^timer_max_load=//p' "$c" 2>/dev/null | head -1 | tr -d '\r')"
  case "$v" in ''|*[!0-9.]*) v=8;; esac
  printf '%s\n' "$v"
}
