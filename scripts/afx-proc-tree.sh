#!/bin/bash
# afx-proc-tree.sh: portable process-tree helpers for the gate idle watchdog and the gate reaper (source it).
#   afx_proc_tree_available        0 when `ps -A -o pid=,ppid=,uid=,time=` works here (macOS, Linux; usually NOT Git Bash)
#   afx_proc_tree <root> [uid]     prints "<total_cpu_centiseconds> <pid> <pid> ..." for <root> and every descendant;
#                                  with <uid>, the pid list holds only that user's processes (the CPU total is always the whole tree).
#                                  Exit 1 when <root> is gone or ps is unusable.
#   afx_proc_dwait <root>          prints how many processes of <root>'s tree are in uninterruptible disk wait right now (ps state U on
#                                  macOS, D on Linux). Such a process is blocked on I/O, not hung, so callers count it as ACTIVE.
# Only POSIX ps columns are used (pid, ppid, uid, time). `time` is [[dd-]hh:]mm:ss with optional fractions (macOS prints 0:01.23).
# Note a process's CPU time does not include children that already exited, so a finished child makes the total DROP; callers treat
# any drop as activity.
afx_proc_tree_available() { [ -n "$(ps -A -o pid=,ppid=,uid=,time= 2>/dev/null | head -n 1)" ]; }
afx_proc_tree() {
  local root="$1" uid="${2:-}"
  ps -A -o pid=,ppid=,uid=,time= 2>/dev/null | awk -v root="$root" -v uid="$uid" '
    function cs(t,   a, b, d, h, m, s, n) {
      d = 0; h = 0; m = 0; s = 0
      if (index(t, "-")) { split(t, a, "-"); d = a[1]; t = a[2] }
      n = split(t, b, ":")
      if (n == 3) { h = b[1]; m = b[2]; s = b[3] } else if (n == 2) { m = b[1]; s = b[2] } else { s = b[1] }
      return int((((d * 24 + h) * 60 + m) * 60 + s) * 100 + 0.5)
    }
    NF >= 4 { n++; p[n] = $1; pp[n] = $2; u[n] = $3; c[n] = cs($4); idx[$1] = n }
    END {
      if (!(root in idx)) exit 1
      seen[root] = 1
      do { ch = 0; for (i = 1; i <= n; i++) if (!(p[i] in seen) && (pp[i] in seen)) { seen[p[i]] = 1; ch = 1 } } while (ch)
      tot = 0; list = ""
      for (i = 1; i <= n; i++) if (p[i] in seen) { tot += c[i]; if (uid == "" || u[i] == uid) list = list " " p[i] }
      print tot list
    }'
}
afx_proc_dwait() {
  ps -A -o pid=,ppid=,stat= 2>/dev/null | awk -v root="$1" '
    NF >= 3 { n++; p[n] = $1; pp[n] = $2; st[n] = $3; idx[$1] = n }
    END {
      if (!(root in idx)) { print 0; exit }
      seen[root] = 1
      do { ch = 0; for (i = 1; i <= n; i++) if (!(p[i] in seen) && (pp[i] in seen)) { seen[p[i]] = 1; ch = 1 } } while (ch)
      c = 0; for (i = 1; i <= n; i++) if ((p[i] in seen) && substr(st[i], 1, 1) ~ /[UD]/) c++
      print c
    }'
}
# afx_proc_has_cmd <root> <awk-regex>: prints how many processes of <root>'s tree (root included) have a command line matching the regex.
# 2026-11-11: the gate reaper uses it to recognise a remote-gate wrapper (afx-remote-gate.sh polling the repl over ssh), whose local tree is
# silent by design: the work and its CPU are on Replit, so ~0 local CPU there is not a hang.
afx_proc_has_cmd() {
  ps -A -o pid=,ppid=,command= 2>/dev/null | awk -v root="$1" -v re="$2" '
    NF >= 2 { n++; p[n] = $1; pp[n] = $2; cmd[n] = $0; sub(/^[ ]*[0-9]+[ ]+[0-9]+[ ]*/, "", cmd[n]); idx[$1] = n }
    END {
      if (!(root in idx)) { print 0; exit }
      seen[root] = 1
      do { ch = 0; for (i = 1; i <= n; i++) if (!(p[i] in seen) && (pp[i] in seen)) { seen[p[i]] = 1; ch = 1 } } while (ch)
      c = 0; for (i = 1; i <= n; i++) if ((p[i] in seen) && cmd[i] ~ re) c++
      print c
    }'
}
# afx_proc_kill_tree <TERM-grace-seconds> <pid...>: TERM, wait up to the grace, then KILL whatever is left (best effort).
afx_proc_kill_tree() {
  local grace="$1" p w=0; shift
  for p in "$@"; do kill -TERM "$p" 2>/dev/null; done
  while [ "$w" -lt "$grace" ]; do
    local alive=0
    for p in "$@"; do kill -0 "$p" 2>/dev/null && alive=1; done
    [ "$alive" = 0 ] && return 0
    sleep 1; w=$(( w + 1 ))
  done
  for p in "$@"; do kill -KILL "$p" 2>/dev/null; done
  return 0
}
