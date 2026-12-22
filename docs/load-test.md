# Load test, 2026-12-22

What one node can do, measured by `bench/run.sh` in one run of 50 minutes. The numbers are for
this machine. Run the script on yours before you rely on them.

| | |
|---|---|
| Machine | Intel Xeon at 2.10 GHz, 4 CPUs, 16 GiB of memory, a virtual machine in a cloud |
| System | Linux 6.18, ext4, mounted with `nobarrier` |
| Disk | append 200 bytes and fsync: median 0.09 ms, p99 0.33 ms |
| Beamtalk | 0.10.0-edge+fbe74a2 (2026-12-22), Erlang/OTP 28 |
| Exdura | commit 3261f55, just before 0.3.0, optimised build |

**The disk answers an fsync very fast.** With `nobarrier`, an fsync doesn't wait until the disk
has emptied its own cache. Every step waits for an fsync, so on a disk that takes 1 ms or more
for one, each step takes longer, and one workflow after another gets slower by as much.

Beamtalk builds older than fbe74a2 are much slower. They copied an actor's whole state for
every call by name, and the engine's registry holds every workflow it knows.

## Throughput

Clients start a workflow, wait for its result, and start the next one. An activity returns at
once, so this measures the engine alone. Each row ran for 10 seconds on an empty data directory.

| activities | at once | workflows/s | median ms | p99 ms | CPUs busy |
|---|---|---|---|---|---|
| 1 | 1 | 251 | 3.86 | 7.11 | 1.93 |
| 1 | 10 | 1122 | 8.44 | 18.28 | 3.68 |
| 1 | 100 | 1407 | 70.88 | 107.09 | 3.64 |
| 1 | 1000 | 1351 | 735.09 | 1065.23 | 3.59 |
| 5 | 1 | 113 | 8.56 | 14.42 | 1.85 |
| 5 | 10 | 505 | 19.39 | 31.35 | 3.68 |
| 5 | 100 | 633 | 156.35 | 198.88 | 3.72 |
| 5 | 1000 | 618 | 1538.69 | 2299.85 | 3.68 |

A second run of this part alone was 5 to 19 % slower in every row, with nothing else running. So
take these as rough numbers.

**The CPU is the limit.** From 10 workflows at once on, 3.6 to 3.7 of the 4 CPUs are busy, and more
clients only make each one wait longer. In the profile, processes are mostly in file calls: fsync
first, then open, file information and read.

## Throughput as finished workflows add up

| known at the start | workflows/s |
|---|---|
| 0 | 1205 |
| 12050 | 1219 |
| 24240 | 1092 |
| 35159 | 1215 |
| 47312 | 1132 |
| 58636 | 1061 |

10 clients, one activity. The rate stays within the spread between runs. Finished workflows don't
slow down new ones.

## Many that wait

Workflows that wait for a signal. Then some get theirs, one at a time.

| waiting | starts/s | KiB each | KiB each, collected | RSS KiB each | processes each | open files before / after | CPU idle | signal recorded ms | answered median ms | answered p99 ms |
|---|---|---|---|---|---|---|---|---|---|---|
| 1000 | 1648 | 45.19 | 11.09 | 30.77 | 2.00 | 21 / 21 | 0.40% | 0.59 | 1.20 | 2.64 |
| 10000 | 1994 | 43.66 | 11.80 | 37.32 | 2.00 | 21 / 21 | 1.30% | 0.55 | 1.12 | 2.57 |
| 100000 | 2007 | 44.29 | 11.49 | 36.35 | 2.00 | 21 / 21 | 12.50% | 0.54 | 1.10 | 2.50 |

A waiting workflow has two processes and no open file. It holds about 44 KiB, of which 11 to 12
KiB are in use. The rest is garbage that Erlang collects only when the process works again.
"CPU idle" is what all of them use together while nothing happens, as a share of one CPU.
"Answered" is from sending the signal to the workflow's result.

## Recovery after `kill -9`

The node is killed while workflows sleep. When the next one starts, all their timers are due.

| unfinished | listed after ms | first goes on ms | last goes on ms | all done ms | steps lost | steps repeated |
|---|---|---|---|---|---|---|
| 1000 | 295 | 614 | 983 | 1297 | 0 | 0 |
| 10000 | 3522 | 4045 | 9956 | 13239 | 0 | 0 |

"Listed" is when the engine answers requests again.

## One part of the engine crashes

| finished workflows | engine away ms | CPU ms |
|---|---|---|
| 1000 | 260.64 | 626 |
| 10000 | 1996.72 | 4130 |
| 50000 | 10968.13 | 22000 |

If one of the engine's six parts crashes, all of them start again and read every history, finished
ones included. Until then no request is answered. The time grows with the number of workflows ever
run in the data directory. A node start reads them in the same way.

## One long history

| events | size KiB | first 100 steps, ms each | last 100 steps, ms each | all steps ms | replay ms |
|---|---|---|---|---|---|
| 999 | 152 | 1.93 | 1.45 | 787.88 | 33.48 |
| 9999 | 1558 | 1.99 | 1.65 | 8519.54 | 243.17 |

A step costs about the same at the end of a long history as at its start.

## 30 minutes of mixed load with kills

20 workflows a second: activities, timers, signals, children and continue-as-new. Meanwhile, the
process of a random workflow is killed each second, and a part of the engine each minute.

| seconds | histories | Erlang MiB | RSS MiB | processes | open files | disk MiB | CPU s |
|---|---|---|---|---|---|---|---|
| 0 | 0 | 89 | 138 | 456 | 21 | 0 | 4.91 |
| 300 | 8001 | 114 | 187 | 498 | 21 | 31 | 102.00 |
| 600 | 16008 | 135 | 229 | 498 | 21 | 63 | 231.88 |
| 900 | 24018 | 181 | 296 | 500 | 21 | 94 | 387.89 |
| 1200 | 32033 | 210 | 343 | 500 | 21 | 126 | 573.33 |
| 1500 | 40051 | 256 | 420 | 498 | 21 | 158 | 785.12 |
| 1800 | 47997 | 234 | 328 | 457 | 21 | 189 | 1024.22 |
| after | 47997 | 150 | 306 | 456 | 21 | 189 | 1024.42 |

- 35,999 workflows ran, 47,997 with their children. 707 workflow processes and 30 parts of the
  engine were killed. None was lost, left open or suspended, and no result was wrong.
- Processes and open files stay level.
- Disk use is about 4 KiB for each execution.
- Memory grows by about 1.3 KiB for each finished execution, after garbage collection.
- CPU time grows from 19 to 50 seconds a minute at the same load. Most of that is the engine
  reading all histories again after a part was killed. What the rest is
  wasn't measured.

## Limits

3,000 starts, with too little of something. "Acknowledged" means that `start:` returned.

| | acknowledged | there after the next start | lost |
|---|---|---|---|
| at most 2,048 processes | 952 | 952 | 0 |
| at most 60 open files | 2,999 | 2,999 | 0 |
| a disk of 1 MiB | 255 | 255 | 0 |

- **Processes.** The other 2,048 starts raised `child_start_failed`, which doesn't name the cause.
  124 of the acknowledged workflows were suspended with "crashed 3 times within a minute".
  Since then, all three messages name the limit: that of `start:`, that of a suspended workflow, and
  that of an activity that could not start.
  Erlang's own limit is about a million processes, and a waiting workflow needs two.
- **Open files.** One start raised `suspended`. In all, 9 executions were suspended, with `emfile`
  as the reason.
- **Disk.** The other 2,745 starts raised `suspended`, with `enospc` as the reason.

Suspended workflows go on with `resume:` once the cause is gone.
