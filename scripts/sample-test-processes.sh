#!/bin/bash
# Records, at a fixed interval, what the test processes of a CI test step are doing, so a
# run that stalls leaves the evidence behind (#398, #386). The step's log cannot show a
# stall: its lines reach the log up to minutes after they were printed.
#
# usage: sample-test-processes.sh <out-dir> <root-pid> [interval-seconds] [max-ticks]
#
# <out-dir>/host.txt       CPU count and OS version of the runner, written once.
# <out-dir>/processes.txt  every tick: the load average, the busiest processes on the
#                          runner, and every process the step started (the descendants of
#                          <root-pid>, the step's shell, without this script's own).
# <out-dir>/HHMMSS-PID.txt every tick: a two-second `sample` of each test process among
#                          those descendants, so a process that is not this step's is
#                          never touched.
# <out-dir>/self-check.txt a `sample` of <root-pid> taken once at start, so every run
#                          shows that `sample` works on the runner.
# <out-dir>/errors.txt     the samples that could not be taken.
#
# SwiftPM runs XCTest and Swift Testing in a helper process. CI's toolchain (Swift Testing
# 1902) runs the whole package in one helper per `swift test` call, which lives 4-12 s in a
# green run, so a green run is sampled only when a tick falls inside that window.
# Newer toolchains (2403) start one helper per test target, each living well under a
# second. A stalled helper lives for minutes and is sampled on every tick.
#
# It never fails the step and never holds it up: every command may fail, it writes nothing
# to the caller's output, and it stops on SIGTERM between two commands or after
# <max-ticks> ticks. That is why there is no `set -e` / `pipefail`: a sample that could
# not be taken is recorded in errors.txt, and the next tick still runs.
set -u

out=$1
root=$2
interval=${3:-15}
max_ticks=${4:-100}
self=$$

mkdir -p "$out" || exit 0

sleeper=
trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM

{
  printf 'hw.ncpu: %s\n' "$(sysctl -n hw.ncpu)"
  printf 'hw.perflevel0.logicalcpu: %s\n' "$(sysctl -n hw.perflevel0.logicalcpu)"
  printf 'hw.perflevel1.logicalcpu: %s\n' "$(sysctl -n hw.perflevel1.logicalcpu)"
  printf 'hw.memsize: %s\n' "$(sysctl -n hw.memsize)"
  sw_vers
} > "$out/host.txt" 2>&1

# Prints "pid ppid %cpu time state command" for each process whose chain of parents
# reaches <root-pid>, except this script and what it runs. The command is a path and may
# hold spaces, so it is everything after the fifth field.
descendants() {
  ps -A -o pid=,ppid=,pcpu=,time=,state=,comm= | awk -v root="$root" -v self="$self" '
    { parent[$1] = $2; row[$1] = $0 }
    END {
      for (p in row) {
        q = p
        while (q != root && q != self && (q in parent) && q > 1) q = parent[q]
        if (q == root && p != root) print row[p]
      }
    }'
}

# Prints the pid of each test process among the descendants.
test_pids() {
  descendants | awk '
    {
      name = $0
      sub(/^ *[0-9]+ +[0-9]+ +[0-9.]+ +[0-9:.]+ +[^ ]+ +/, "", name)
      sub(/.*\//, "", name)
    }
    name == "swiftpm-testing-helper" || name == "swiftpm-xctest-helper" || name == "xctest" {
      print $1
    }'
}

# Two seconds at 10 ms; `sudo -n` covers a runner where sampling needs root, and never asks.
sampled() {
  local pid=$1 file=$2
  sample "$pid" 2 10 -mayDie -file "$file" > /dev/null 2>&1 \
    || sudo -n sample "$pid" 2 10 -mayDie -file "$file" > /dev/null 2>&1
}

# Proves on every run, a green one included, that `sample` works on this runner: the test
# helper of a green run lives only a few seconds and is seldom caught by a tick. The step's
# own shell is sampled, never a test process.
sampled "$root" "$out/self-check.txt" \
  || printf 'self-check: sample of %s failed\n' "$root" >> "$out/errors.txt"

tick=0
while [[ "$tick" -lt "$max_ticks" ]]; do
  # In the background, so that SIGTERM ends the wait instead of waiting for the sleep.
  sleep "$interval" &
  sleeper=$!
  wait "$sleeper"
  tick=$((tick + 1))
  stamp=$(date -u +%H%M%S)
  {
    printf '== %s tick %s load %s\n' "$stamp" "$tick" "$(sysctl -n vm.loadavg)"
    printf -- '-- busiest on the runner\n'
    ps -A -o pid=,ppid=,pcpu=,time=,state=,comm= | sort -k3 -nr | head -n 20
    printf -- '-- started by the step\n'
    descendants | sort -n
  } >> "$out/processes.txt" 2>&1
  while IFS= read -r pid; do
    sampled "$pid" "$out/$stamp-$pid.txt" \
      || printf '%s: sample of %s failed\n' "$stamp" "$pid" >> "$out/errors.txt"
  done < <(test_pids)
done
