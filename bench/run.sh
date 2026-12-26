#!/usr/bin/env bash
# Copyright 2026 James Casey
# SPDX-License-Identifier: Apache-2.0
#
# The load test of exdura. Prints Markdown tables. Needs Linux.
#
#   bench/run.sh                 every part, with 30 minutes of mixed load
#   bench/run.sh tiny ...        in small, to see that it works
#   bench/run.sh throughput ...  only these parts: machine throughput growth waiting
#                                recovery restart history mixed limits
#
# BENCH_DIR is where the data goes (bench/_data). Its disk is what is measured.
# MINUTES is the length of the mixed load (30). WAITING is the list of counts for
# `waiting`. FILL_RATE is how many workflows per second `recovery` can surely
# start (20): their timers are due after that, and the node is killed before.

set -euo pipefail
cd "$(dirname "$0")"

dir="${BENCH_DIR:-$PWD/_data}"
rows="${MINUTES:-30}"; row_seconds=60
clients="1 10 100 1000"
seconds=10
windows=6
waiting="${WAITING:-1000 10000 100000}"
unfinished="1000 10000"
events="1000 10000"
finished="1000 10000 50000"
starts=3000

if [ "${1:-}" = tiny ]; then
  shift
  clients="1 10"; seconds=1; windows=2; waiting=100; unfinished=50; events=300; finished="50 100"; starts=300; rows=3; row_seconds=10
fi
all="machine throughput growth waiting recovery restart history mixed limits"
parts="${*:-$all}"
for part in $parts; do
  case " $all " in *" $part "*) ;; *) echo "unknown part $part, not one of: $all" >&2; exit 1 ;; esac
done

mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
marker="$dir/.exdura-bench"
if [ ! -e "$marker" ] && [ -n "$(ls -A "$dir")" ]; then
  echo "$dir is not empty, and is not from this script" >&2
  exit 1
fi
touch "$marker"
work="$dir/work"
node_pid=""
mounted=""

clean() {
  if [ -n "$mounted" ]; then umount "$work/data" 2>/dev/null || true; mounted=""; fi
  rm -rf "$work"
  mkdir -p "$work"
}
finish() {
  if [ -n "$node_pid" ]; then kill -9 -- "-$node_pid" 2>/dev/null || true; fi
  clean
}
trap finish EXIT

# The engine logs each kill. Only what the load test prints is kept.
load() {
  beamtalk run --optimize LoadTest main: "$@" >"$work.out" 2>"$work.log" || {
    tail -20 "$work.log" >&2
    return 1
  }
  grep -E '^(\||#|-)' "$work.out" || true
}

header() {
  printf '\n### %s\n\n' "$1"; shift
  local line="|" rule="|" cell
  for cell in "$@"; do line="$line $cell |"; rule="$rule---|"; done
  printf '%s\n%s\n' "$line" "$rule"
}

machine() {
  printf '\n### Machine\n\n'
  echo "- $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | xargs), $(nproc) CPUs," \
    "$(awk '/MemTotal/ {printf "%.0f", $2 / 1048576}' /proc/meminfo) GiB of memory"
  echo "- $(uname -sr), $(df --output=fstype,source "$dir" | tail -1 | xargs)," \
    "$(findmnt -no OPTIONS -T "$dir" 2>/dev/null || true)"
  echo "- $(beamtalk --version)"
  load machine "$work"
}

throughput() {
  header "Throughput" "activities" "at once" "workflows/s" "median ms" "p99 ms" "CPUs busy"
  local steps count
  for steps in 1 5; do
    for count in $clients; do clean; load throughput "$work" "$count" "$steps" "$seconds"; done
  done
}

growth() {
  header "Throughput as finished workflows add up" "known at the start" "workflows/s"
  clean
  load growth "$work" "$windows" "$seconds"
}

waiting() {
  header "Many that wait" "waiting" "starts/s" "KiB each" "KiB each, collected" "RSS KiB each" \
    "processes each" "open files before / after" "CPU idle" "signal recorded ms" \
    "answered median ms" "answered p99 ms"
  local count
  for count in $waiting; do clean; load waiting "$work" "$count"; done
}

recovery() {
  header "Recovery after kill -9" "unfinished" "answers after ms" "first goes on ms" \
    "last goes on ms" "all done ms" "steps lost" "steps repeated"
  local count until
  for count in $unfinished; do
    clean
    until=$(( ($(date +%s) + 20 + count / ${FILL_RATE:-20}) * 1000 ))
    setsid beamtalk run --optimize LoadTest main: fill "$work" "$count" "$until" \
      >"$work.log" 2>&1 &
    node_pid=$!
    while [ ! -e "$work/filled" ]; do
      if ! kill -0 "$node_pid" 2>/dev/null; then tail -20 "$work.log" >&2; exit 1; fi
      sleep 0.2
    done
    # The whole group: beamtalk and the Erlang node that it started.
    kill -9 -- "-$node_pid"
    wait "$node_pid" 2>/dev/null || true
    node_pid=""
    # Every timer is due when the next node starts.
    while [ "$(date +%s000)" -le "$until" ]; do sleep 0.2; done
    load recover "$work" "$count"
  done
}

restart() {
  header "One part of the engine crashes" "finished workflows" "engine away ms" "CPU ms" \
    "KiB each in memory" "a page of 100 ms" "count ms"
  clean
  # shellcheck disable=SC2086
  load restart "$work" $finished
}

history() {
  header "One long history" "events" "size KiB" "first 100 steps, ms each" \
    "last 100 steps, ms each" "all steps ms" "replay ms"
  local count
  for count in $events; do clean; load history "$work" "$count"; done
}

mixed() {
  header "Mixed load with kills" "seconds" "histories" "Erlang MiB" "RSS MiB" "processes" \
    "open files" "disk MiB" "CPU s"
  clean
  load mixed "$work" "$rows" "$row_seconds" 20
}

# Without processes the node itself may end, and then it has not said what it
# acknowledged. It must live through the other two.
limits() {
  header "Limits" "acknowledged" "there after" "lost"
  echo "# at most 2,048 processes"
  clean
  ERL_FLAGS="${ERL_FLAGS:-} +P 2048" load limit "$work" "$starts" || echo "# the node ended"
  if [ -e "$work/acknowledged" ]; then load after "$work"; else echo "# nothing to compare"; fi
  echo "# at most 60 open files"
  clean
  (ulimit -n 60; load limit "$work" "$starts")
  load after "$work"
  clean
  mkdir -p "$work/data"
  if mount -t tmpfs -o size=1m tmpfs "$work/data" 2>/dev/null; then
    mounted=yes
    echo "# a disk of 1 MiB"
    load limit "$work" "$starts"
    mount -o remount,size=1g "$work/data"
    load after "$work"
  else
    echo "# a full disk: not measured, because this user cannot mount a small one"
  fi
}

clean
beamtalk build --optimize >/dev/null
for part in $parts; do "$part"; done
