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

### What would not make it faster

Measured in December 2026 on main at 5dea703, on a 4-CPU cloud machine with a fast fsync. A workflow
with five activities makes about 13 fsyncs, 15 opens (2 of them of files that don't exist yet), 48
file information calls and 22 reads. Two ideas to save some of these were looked at, and neither is
in the engine.

**Keeping the history file open** while a workflow is active was built and measured. It cut the opens
from 15 to 4 and the file information calls from 48 to 29. The throughput stayed the same:

| activities | at once | workflows/s before | after | CPU ms per workflow before | after |
|---|---|---|---|---|---|
| 5 | 10 | 522 | 502 | 7.14 | 7.34 |
| 5 | 100 | 586 | 621 | 6.25 | 5.96 |
| 1 | 100 | 1366 | 1341 | 2.68 | 2.69 |

These are medians of six runs of 5 seconds for each version. The versions took turns, and the order
was swapped each round. Runs of the same version differ by up to 47 %, so none of the differences
means anything. With each fsync made 2 ms slower, two runs of each gave 1 to 4 % more, and those had
the library loaded that favours the change (see below).

- An open costs little on a local disk. The change needs a second way to append, which must repeat
  every check of who owns the file, and a limit on how many files stay open.
- Don't compare versions with a library loaded that counts the file calls. It makes each call
  slower, so the version with fewer calls looks better: by 6 to 18 % here, and by more than 30 % in
  the first runs.
- It would be worth another look on a file system where an open is slow, which was not measured, or
  with very many active workflows and a low limit on open files. With 3,000 active workflows and
  `ulimit -n 1000`, at most 339 history files were seen open at once, against 731 without it.

**Letting `ActivityCompleted` share the fsync of the next event** was not built. By count, it would
save 5 of the 13 fsyncs, which are what costs on a slow disk. But a result would then count before it
is on disk. If the node died in between, an activity that had ended would run again, and a query
could have shown a result that is gone.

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

Workflows that wait for a signal. Then some get theirs, one at a time. Measured on 2026-12-23 on
the same kind of machine, with Beamtalk 0.10.0-edge+98d1b7b.

| waiting | starts/s | KiB each | KiB each, collected | RSS KiB each | processes each | open files before / after | CPU idle | signal recorded ms | answered median ms | answered p99 ms |
|---|---|---|---|---|---|---|---|---|---|---|
| 1000 | 2325 | 13.62 | 8.70 | 35.31 | 2.00 | 21 / 21 | 0.30% | 0.54 | 1.06 | 2.32 |
| 10000 | 2175 | 13.33 | 9.49 | 43.18 | 2.00 | 21 / 21 | 1.30% | 0.50 | 0.96 | 2.08 |
| 100000 | 1809 | 12.91 | 9.49 | 16.04 | 2.00 | 21 / 21 | 10.60% | 0.55 | 1.09 | 2.77 |

A waiting workflow has two processes and no open file.
"CPU idle" is what all of them use together while nothing happens, as a share of one CPU.
"Answered" is from sending the signal to the workflow's result.

### What hibernation saves

The process of an execution hibernates when nothing has happened to it for 5 seconds: Erlang then
collects its garbage. The same machine and the same day, with and without that:

| waiting | KiB each without | with | RSS KiB each without | with |
|---|---|---|---|---|
| 1000 | 53.15 | 13.62 | 33.68 | 35.31 |
| 10000 | 51.42 | 13.33 | 42.22 | 43.18 |
| 100000 | 33.18 | 12.91 | 34.44 | 16.04 |

Without it the numbers differ a lot from run to run (19 to 61 KiB), because a heap grows in jumps.
**The operating system gets memory back only when many workflows start over a longer time,** as with
the 100,000. After a short burst the node keeps the memory, and uses it for what comes next.

By process, for 5,000 workflows that ran five activities before they wait, in KiB:

| | without | with | without, collected |
|---|---|---|---|
| the execution's process | 41.67 | 4.37 | 9.05 |
| the process of the body | 10.70 | 10.70 | 4.34 |
| all, with what they share | 64.16 | 20.66 | |

The body's process does not hibernate. It waits inside a call, and Beamtalk can hibernate only an
actor that is idle. That leaves about 6 KiB each.

What it costs, without and with:

- **Throughput:** 129 and 131 workflows/s with one client, and 621 and 671 with 100 (five activities,
  medians of five runs of 5 seconds, which took turns). Runs of the same version differ by more than that.
- **The first event after the wait:** recorded after 0.58 and 0.52 ms, and answered after 1.17 and
  1.05 ms (medians of three runs with 1,000 signals each). No difference beyond the spread.
- **Hibernating again and again:** about 0.08 ms of CPU each time. That was measured with a time of
  1 second and a signal every 1.5 seconds, where an event took 0.40 to 0.43 ms of CPU instead of
  0.33 to 0.34.

That last cost is why the time is 5 seconds and not 1: both free the same memory.

## Recovery after `kill -9`

The node is killed while workflows sleep. When the next one starts, all their timers are due.

| unfinished | listed after ms | first goes on ms | last goes on ms | all done ms | steps lost | steps repeated |
|---|---|---|---|---|---|---|
| 1000 | 295 | 614 | 983 | 1297 | 0 | 0 |
| 10000 | 3522 | 4045 | 9956 | 13239 | 0 | 0 |

"Listed" is when the engine answers requests again.

## One part of the engine crashes

Measured on 2026-12-23, after the histories of finished workflows got a folder of their own,
`closed/`, and on the commit before that, on the same kind of machine:

| finished workflows | engine away ms, before | after | CPU ms, before | after | KiB each in memory, before | after |
|---|---|---|---|---|---|---|
| 1000 | 153.54 | 23.00 | 450 | 26 | 11.03 | 7.47 |
| 10000 | 1669.84 | 23.00 | 4106 | 13 | 1.92 | 0.95 |
| 50000 | 9483.41 | 22.82 | 19476 | 13 | 1.58 | 0.16 |

If one of the engine's seven parts crashes, all of them start again and read the histories of the
workflows that have not finished. Before, they read every history. A node start does the same. The
engine keeps the last 1,000 finished ones in memory, so the memory for each gets less the more there are.

What asks for finished workflows now reads their folder and their histories:

| finished workflows | page of 100 ms, before | after | `statusCounts` ms |
|---|---|---|---|
| 1000 | 0.78 | 11.74 | 39.49 |
| 10000 | 23.73 | 72.75 | 63.41 |
| 50000 | 136.55 | 302.15 | 303.37 |

**Short workflows are a little slower.** When one closes, its files are linked into `closed/`, that
folder is fsynced, and the old names are deleted. The workflow doesn't wait for it, and the moves
keep up with the closes at full speed. When one starts, `closed/` is searched for its id, which takes
four file information calls. Both take CPU time, which is the limit here:

| activities | at once | workflows/s before | after | |
|---|---|---|---|---|
| 1 | 1 | 214 | 212 | −1 % |
| 1 | 10 | 1007 | 874 | −13 % |
| 1 | 100 | 1210 | 1162 | −4 % |
| 1 | 1000 | 1272 | 1166 | −8 % |
| 5 | 1 | 109 | 101 | −7 % |
| 5 | 10 | 491 | 463 | −6 % |
| 5 | 100 | 601 | 566 | −6 % |
| 5 | 1000 | 584 | 552 | −5 % |

These are means of three runs for each version, which took turns. Runs of the same version differ by
up to 47 %. Two things that were tried:

- **The registry searched `closed/` itself** at first. Every start goes through that one process, and
  with 100 and more at once the loss was 15 % with one activity.
- **Moving up to 200 workflows together,** with one fsync for each folder, made no difference, as the
  CPU is the limit and not the disk.

The tables above are from one run each. The other numbers in this document are from before the change.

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
- Memory grew by about 1.3 KiB for each finished execution, after garbage collection. It no longer
  does (see "One part of the engine crashes").
- CPU time grows from 19 to 50 seconds a minute at the same load. All of that growth comes from the
  kills, and a part of it is fixed since. The next section has the numbers.

### Why the CPU time grew

The same load for 2.5 to 3 minutes, on data directories that already hold finished histories. CPU
seconds a minute, without the first row, in which the engine reads all of them:

| histories at the start | no kills | a part of the engine a minute | workflow processes, before | after |
|---|---|---|---|---|
| 0 | 16 | 16 | 16, 17 | 16 |
| 24000 | 17 | 26 | 21, 24 | 16 |
| 48000 | 15 | 35 | 27, 37 | 17 |

One run for each number, on main at 58a14cd; "after" is the change to the staging files below.

- **Without kills nothing grows.** That also holds over time: in 30 minutes without kills, with 47,997
  executions at the end, each minute took 13 to 17 seconds. The first 15 minutes averaged 14.5 and
  the last 15.3, which is within the spread. So finished workflows do not slow a node down.
- **When a part of the engine is killed**, the engine starts again and reads all histories: about 20
  seconds of CPU time for 48,000.
- **When the process of a workflow was killed**, the next one looked for the staging files that it had
  left, and listed all histories for that: 423 ms for 48,000. Staging files now have a directory of
  their own, and only that is listed.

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
  as the reason. Since then, workflows wait for a free file instead.
  The section below says which limit to choose.
- **Disk.** The other 2,745 starts raised `suspended`, with `enospc` as the reason.

Suspended workflows go on with `resume:` once the cause is gone.

### How many open files to allow

A workflow opens its history for each event and closes it again. Many can do that at the same moment.
If the node has no room for another file then, the workflow waits until there is. That is new: before,
it was suspended, and a client that waits for a suspended workflow waits for ever.

Clients start a workflow of five activities and the next one when it ends, for 5 to 12 seconds.
"Before" is main at 58a14cd, 5dea703 or 56b5577:

| active at once | `ulimit -n` | before: runs in which workflows were suspended, or that hung | now |
|---|---|---|---|
| 1000 | 120 | 10 of 11 | 0 of 3 (prototype) |
| 1000 | 250 | 3 of 6 | 0 of 10 |
| 1000 | 500 | 0 of 3 | not run |
| 3000 | 500 | 1 of 5 | not run |
| 3000 | 1000 | 0 of 6 | not run |

The runs that hung had no second fault. In six of them that were looked at, every unfinished workflow
was suspended with `emfile`. The ten runs at 250 made 410 to 679 workflows per second.
With enough files, the change makes no difference that can be measured. In four runs each, taking
turns, 50 clients made 533 per second before and 570 now, and 1,000 clients 549 and 529. Runs of the
same version differ by up to 31 %.

At a node start every unfinished workflow reads and rewrites its history, also those that only wait.
With 3,000 of them and `ulimit -n 60`:

| | before | now |
|---|---|---|
| suspended soon after the start | 2 and 52, in two starts | 0, in ten starts |
| suspended once all their timers had fired | 2,945 and 2,946 | 0, in three starts |

**The files that activities open are not covered.** In the last of those three starts, 137 of the 3,000
workflows failed, because an activity of the load could not open its own file. The engine does not
keep any free for them.
So leave room for them in the limit, and give an activity that opens files a retry policy.

**Choose `ulimit -n` above the number of unfinished workflows, plus 100 for the node itself, plus the
HTTP connections and whatever else your code opens.** That follows from the code: a workflow has at
most one file open at a time. It is 1,100 for 1,000 workflows, and 3,100 for 3,000. The engine logs a
warning when it starts if the limit is below the number of unfinished workflows plus 100. With less,
workflows may have to wait for each other, and `start:` raises `{#fileLimit, limit}` if it finds no
room for 30 seconds.

A limit on how many files the engine opens at once was tried too. With one process that hands out 10,
20 or 40 places, 50 clients got 11 to 22 % fewer workflows per second, and 1,000 clients 6 to 11 %
fewer, in three runs each. That would slow down every node to help those with a limit that is too low.
