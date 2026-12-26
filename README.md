# Exdura

[![CI](https://github.com/jamesc/beamtalk-exdura/actions/workflows/ci.yml/badge.svg)](https://github.com/jamesc/beamtalk-exdura/actions/workflows/ci.yml)

A Temporal-inspired durable workflow engine built in [Beamtalk](https://beamtalk.dev) on the BEAM.

Workflows are ordinary sequential code. The engine handles persistence, retries, and failure recovery transparently through event-sourced replay.

## Requirements

- **Beamtalk 0.10.0 or newer**: `curl -fsSL https://beamtalk.dev/install.sh | sh`. Beamtalk 0.9.0
  compiles exdura with warnings, but the engine stops when a workflow gives up an activity: `Queue`
  has no `withAll:` and `asList` there.
- **Erlang/OTP 28 or 29.** CI runs the tests on both.

Add exdura to a project:

```bash
beamtalk deps add exdura
```

## Example

Define a workflow and its activities. Each class is a file of its own. This is
`src/order_activities.bt`:

```beamtalk
/// Activities are stateless — class methods that do real work.
Activity subclass: OrderActivities

  // The arguments arrive as a list, here with the order in it.
  class reserveInventory: args :: List(Dictionary) -> Dictionary =>
    order := args first
    // Call external inventory service...
    #{#status => "reserved", #itemId => (order at: #itemId)}

  class chargePayment: args :: List(Dictionary) -> Dictionary =>
    order := args first
    // Call payment gateway...
    #{#status => "charged", #amount => (order at: #amount)}
```

And this is `src/order_workflow.bt`:

```beamtalk
/// Workflows are sequential code. The engine makes them durable.
Workflow subclass: OrderWorkflow

  class run: order :: Object ctx: ctx :: WorkflowContext -> Dictionary =>
    // Each activity is recorded — on crash, replay skips completed steps
    inventory := ctx
      runActivity: OrderActivities
      method: #reserveInventory:
      with: #(order)

    payment := ctx
      runActivity: OrderActivities
      method: #chargePayment:
      with: #(order)

    #{#inventory => inventory, #payment => payment}
```

Start the engine and run a workflow, for example in `beamtalk repl`:

```beamtalk
// Boot the supervision tree
client := ExduraClient connect: #{}

// Start a workflow
order := #{#itemId => "SKU-42", #amount => 2999}
handle := client start: OrderWorkflow id: "order-123" args: #(order)

// Block until the workflow completes (5 second timeout)
result := handle result: 5000
// => #{#inventory => #{#status => "reserved", ...},
//     #payment => #{#status => "charged", ...}}
```

`handle result` without a time limit waits until the workflow ends, also while it is suspended, as
after a code change that does not fit its history. So give a time limit in a service. The
`WaitTimeoutError` says if the workflow is suspended and why, and `client list: #{}` shows it in
`suspended`.

`client destroy` stops the engine and keeps the data directory. The next `connect:` on that
directory goes on with the workflows that have not ended.

The full event history is persisted automatically:

```
1: WorkflowStarted   — OrderWorkflow with args
2: ActivityScheduled  — OrderActivities.reserveInventory:
3: ActivityCompleted  — #{#status => "reserved", ...}
4: ActivityScheduled  — OrderActivities.chargePayment:
5: ActivityCompleted  — #{#status => "charged", ...}
6: WorkflowCompleted  — final result
```

If the process crashes after step 3, the engine replays events 1-3 (skipping the completed activity) and resumes live execution from step 4.

A replay runs the workflow's code again, so that code must take the same steps each time:

- Do I/O in activities, and take the time and random numbers from `ctx now` and `ctx random`.
- Sort the keys of a Dictionary before you go through it: `order keys sort do: [:key | ...]`. Its
  own order can be another one after a restart of the node, and an activity would then be given
  the recorded result of another key.

## Features

- **Durable execution** — workflows survive crashes via event-sourced replay
- **Activity retry** — exponential backoff with configurable retry policies
- **Several activities at once** — `startActivity:` answers a handle, and workflows take turns for free places
- **Activity pool** — activities run in processes of their own, 10 at once unless you set
  `#maxConcurrentActivities`; the others wait for a place. If the node has as many processes as it
  may have (`erl +P`), an activity waits until it can start, which does not count as an attempt. The
  workflow's record, also over HTTP, says why in `delayed`
- **Signals** — send data to running workflows; a signal sent before the workflow waits is kept
- **Queries** — read workflow state without affecting execution
- **Timers** — durable sleep that reconstructs remaining time on replay
- **Child workflows** — fan-out/fan-in patterns with parent-close policies
- **Continue-as-new** — reset event history for long-running workflows
- **Versioning** — safe code changes for in-flight workflows
- **Cancellation** — propagates through child workflows with cleanup hooks
- **Termination** — ends a workflow at once, when its cleanup does not
- **File persistence** — each event is on disk before the step it records counts, and workflows
  go on after a node restart
- **HTTP API** — start, look at, signal, query, cancel, terminate and resume workflows as JSON

## What one node can do

Measured on 2026-12-25 on a virtual machine with 4 CPUs and a very fast disk. A slower disk makes
each step slower.

- **Throughput:** about 500 to 600 workflows with five activities each per second, or about 1,000
  with one. The CPU is the limit.
- **Waiting:** 100,000 workflows that wait for a signal took about 1.8 GiB of memory, and one was
  answered about 1 ms after its signal.
- **Recovery:** after `kill -9` with 10,000 unfinished workflows, the engine answered again after
  about 3 seconds, and all of them went on within 10 seconds. No recorded step was lost or ran again.

[docs/load-test.md](docs/load-test.md) has all results, and `bench/run.sh` measures your machine.

## Limits

- **Finished workflows are kept.** Nothing deletes the history of a finished workflow, so disk
  use grows with every workflow you run (about 4 KiB each in the load test). Their files move to
  `closed/` in the data directory. Memory and the time of a start don't grow with them.
- **A list takes longer the more finished workflows there are,** unless it asks for `#running`
  ones. In the load test a page of 100 took 0.3 seconds with 50,000 finished workflows, and so did
  `client statusCounts`. A page of a rare `#workflowType` may have to read many histories.
- **One node.** A data directory belongs to one engine at a time.

## Backups

Stop the engine, and copy the whole data directory:

```bash
tar -czf backup.tar.gz data
```

A copy must keep empty folders, as `tar` does. The engine makes the folders in `closed/` only once.
If `closed/` is missing, `connect:` refuses the directory, and if a folder in it is missing, finished
workflows that belong there can't move. Git leaves empty folders out. `tar` says that it ignores the
sockets in `lock/`, which are not needed.

## Several activities at once

`startActivity:` starts an activity and answers a handle without waiting. `result` waits for it:

```beamtalk
price := ctx startActivity: Orders method: #price: with: #(order)
stock := ctx startActivity: Orders method: #stock: with: #(order)
#{#price => price result, #stock => stock result}
```

- **Failure.** `result` raises if the activity has failed for good. The others go on.
- **Deadline.** `result: 5000` raises a `WaitTimeoutError` after 5 seconds. The activity runs on, and
  can be asked again.
- **The end.** If the workflow returns while activities are open, it closes once they have ended. An
  activity that is retried without limit can keep it open until it is cancelled. If the workflow
  fails, or is cancelled or terminated, they are stopped.
- **Stopping one.** There is no message for that yet. Give an activity that may be given up a
  `#startToCloseTimeout`.

## Cancelling and terminating

`client cancel: "order-1"` asks a workflow to end. The step that it is in raises `CancellationError`,
and the workflow can catch that and clean up. It is `#cancelled` when the cleanup has ended. A second
`cancel:` changes nothing.

`client terminate: "order-1" reason: "the payment service is gone"` ends a workflow at once. Its code
and all its activities are killed, and no cleanup runs. It is `#terminated` when the message
answers, and `error` in its record is the reason. Use it when a cleanup hangs, or when a workflow
does not react to `cancel:`. It also ends a suspended workflow. Child workflows are treated by their
`#parentClosePolicy`: by default they are terminated too.

- **Give the activities of a cleanup a `#maximumAttempts`.** One that is retried without limit can
  keep a cancelled workflow open for good, and then only `terminate:` ends it.
- **An activity that is killed** may have done its work, or half of it. The history does not say.

## Activity heartbeats

A long activity can say that it is alive and store how far it
got:

```beamtalk
Activity subclass: ImportActivities

  class importRows: args =>
    rows := args at: 1
    done := Activity lastHeartbeatDetails ifNil: [0]
    (rows drop: done) do: [:row |
      self importRow: row
      done := done + 1
      Activity heartbeat: done
    ]
    done
```

```beamtalk
ctx
  runActivity: ImportActivities
  method: #importRows:
  with: #(rows)
  options: #{#heartbeatTimeout => 30000, #retryPolicy => #{#maximumAttempts => 3}}
```

- **API.** `Activity heartbeat`, `Activity heartbeat: details` and
  `Activity lastHeartbeatDetails`. They are for the process that runs the activity; anywhere
  else they raise an `ActivityContextError`. None of them waits for the engine.
- **Timeout.** With `#heartbeatTimeout`, an attempt that is silent for that many milliseconds
  is killed, and the retry policy applies. If it was the last attempt, `ActivityTimedOut` has
  the reason `#heartbeatTimeout` (`#timeout` is for `#startToCloseTimeout`).
- **Writing.** While an attempt runs, its details are written at most once in 5 seconds,
  and the last ones when it ends. Every heartbeat restarts the timeout, written or not. If the
  node dies, the details of up to the last 5 seconds can be lost.
- **Reading.** `lastHeartbeatDetails` answers what was stored last before this attempt began,
  or `nil`.
- **Replay.** `ActivityHeartbeat` events are not steps, and a replay reads only their details.
- **Cancellation.** An activity with a `#heartbeatTimeout` is not killed at once when its
  workflow is cancelled. Its next heartbeat raises `CancellationError`, and the timeout is no
  longer restarted, so it stops or is killed within that time. The workflow's step raises
  `CancellationError` when the activity has ended, so cleanup never runs beside it. Its
  outcome is recorded, whatever it is, but the step raises all the same, and there is no
  retry. `#startToCloseTimeout` still applies. If the node or the workflow's process dies
  meanwhile, the activity is not run again. An activity without a `#heartbeatTimeout` is
  killed at once, and so is any activity
  of a workflow that is terminated, or of a child that its parent terminates.

## HTTP API

Name a port and the workflows that a request may start:

```beamtalk
client := ExduraClient connect: #{
  #dataDir => "data",
  #http => #{#port => 4100, #workflows => #(DoubleWorkflow)}
}
```

```bash
curl -X POST localhost:4100/api/v1/workflows \
  -d '{"workflowType": "DoubleWorkflow", "id": "double-1", "args": [5]}'
curl localhost:4100/api/v1/workflows/double-1
```

| Request | Does |
|---|---|
| `POST /api/v1/workflows` | start |
| `GET /api/v1/workflows` | list, 100 at a time (`?status=`, `?workflowType=`, `?limit=`, `?after=`; see below) |
| `GET /api/v1/workflows/:id` | status |
| `GET /api/v1/workflows/:id/history` | event history |
| `POST /api/v1/workflows/:id/signal/:name` | signal; the body is the payload |
| `GET /api/v1/workflows/:id/query/:name` | query |
| `POST /api/v1/workflows/:id/cancel` | ask a workflow to cancel. The answer is `{"status": "cancelRequested"}`, as its cleanup may still run |
| `POST /api/v1/workflows/:id/terminate` | end a workflow at once, without cleanup. The body is `{"reason": "..."}`, and the answer is `{"status": "terminated"}` |
| `POST /api/v1/workflows/:id/resume` | replay a suspended workflow with the current code |

The list route answers at most 100 workflows, in the order of their ids without regard to case.
`?limit=` changes that, up to 1000. If there are more, the answer has `next`. Send it as `?after=`,
with the same filters, to get the next page:

```bash
curl 'localhost:4100/api/v1/workflows?status=completed&limit=2'
# {"workflows": [...], "next": "b3JkZXItMg"}
curl 'localhost:4100/api/v1/workflows?status=completed&limit=2&after=b3JkZXItMg'
```

- An answer without `next` is the last page. Go by that and not by the number of workflows: a page
  may have fewer than the limit and still have a `next`.
- Do not take a cursor apart or make your own. What it looks like may change.
- Workflows may start, finish and change while you go through the pages. One that is there all the
  time, and matches the filters all the time, is answered exactly once. One that starts, or begins or
  stops matching meanwhile, is answered once or not at all. Each page shows its workflows as they are
  when it is answered.
- The walk ends. Only new workflows with later ids can make it longer.

In Beamtalk, `client list:` answers all of them unless you give a `#limit`. `#after` is then the id of
the last record that you have: `client list: #{#limit => 100, #after => "order-2"}`.

A result, an argument or a payload that JSON has no form for, such as a tuple, is written as the
text that it prints as. Read it in Beamtalk if you need the exact value. The arguments of a
workflow that is started here are decoded JSON, so the keys of an object are
strings, not symbols. `:id` and `:name` are percent-encoded. Send the `#` in the id of a child workflow as `%23`.

An error is `{"error": "..."}` with one of these codes:

| Code | Reason |
|---|---|
| 400 | the body, the path, the workflow id, or the `?status=`, `?limit=` or `?after=` is not valid |
| 404 | there is no such workflow or query |
| 409 | the state does not allow it: the id is taken, the workflow is closed, suspended, or (for `resume`) not suspended, or a closed workflow has no query state any more |
| 503 | the engine is starting again, or the node has no room for another workflow's process, or for another open file; nothing was done, so send the request again |
| 500 | anything else, also when the engine cannot say whether a request was recorded. An unexpected error says only "internal error"; its message is in the log |

## Reloading code

You can reload any class while workflows run, as often as you like. The
runtime keeps two versions of a class. The second reload kills the processes that still run the
oldest one, and takes the code of its blocks. The engine notices that and goes on:

- **A workflow** that loses its code is replayed from its history with the new code. This is not
  a crash, and it writes nothing to the history. Steps that were recorded do not run again. A
  signal that comes meanwhile is recorded as ever, and a query waits until the replay is as far
  as the workflow was. If the new code does not fit the history, the execution is suspended, as
  after a restart.
- **The open activities of a workflow** go on running when only the workflow is reloaded.
- **A running activity** goes on through the first reload of its class, or of a helper that it is
  in. The second one kills it. The attempt is then lost, as when the node dies, and has not
  failed: it runs again from the start with the new code, under the same number, and uses no
  retry. So an activity must be safe to run twice (it must be anyway). One that sends heartbeats
  can go on from `Activity lastHeartbeatDetails`, which has the last details it sent. One that
  was already asked to cancel does not run again.
- **A query of a closed execution** raises `{#queryStateNotAvailable, workflowId}` once its
  handler's code is gone, if the execution closed before its body began, if it closed before the
  engine last started, or if it is not among the 1,000 that closed last.

Limits:

- A workflow or activity that catches every error also catches the `{badfun, ...}` error of a
  block without code, and the engine does not see it.
- The engine takes a kill for the work of a reload if a class was loaded since the attempt
  began. An activity that something else killed after a load gets one more run. Each such run, and
  each replay, is logged as a warning.
- An activity whose own class is reloaded faster than it can finish does not fail. It runs again
  after a delay that grows to 8 seconds, and finishes once the reloads pause.
- One attempt is run again at most 20 times for reloads of other classes, its helpers included.
  After that it has failed, and the retry policy applies.
- A workflow that waits in a step is replayed however often it is reloaded. One that is lost 20
  times within a minute while it computes is suspended.
- A new version of a native Erlang module does not count as a load, so what it kills has failed.
- A process that waits in `core resultOf:` is killed if `ExduraCore` itself is reloaded twice.
  The execution goes on, and another process can ask again.
- A REPL may refuse to reload a changed `ExecutionProcess`, the engine's largest class, with
  "The edit was killed, most likely for using more memory than an install may". Nothing is lost,
  and the old code goes on. Until beamtalk compiles large classes in less memory, raise its limit
  of 512 MB and reload again:

  ```beamtalk
  (Erlang application) set_env: #beamtalk_workspace with: #install_job_max_heap_mb with: 2048
  ```

## Try it in the REPL

```bash
beamtalk repl
```

In this repository, the REPL loads `src/` and starts an engine on the directory `data`. So give the
example an engine of its own, on another directory:

```beamtalk
// Load an example workflow and its activities
Workspace load: "examples/math_activities.bt"
Workspace load: "examples/double_workflow.bt"

// Boot the engine and run a workflow. An id is used once, so the next one is "demo-2".
client := ExduraClient connect: #{#dataDir => "/tmp/exdura-demo"}

handle := client start: DoubleWorkflow id: "demo-1" args: #(5)

result := handle result: 5000
// => 20  (5 doubled to 10, then 10+10=20)

// Inspect the event history
history := client eventStore readEvents: "demo-1" fromSeq: 1
history do: [:e | Transcript show: "{e eventId}: {e eventType}"; cr]
// 1: WorkflowStarted
// 2: ActivityScheduled
// 3: ActivityCompleted
// 4: ActivityScheduled
// 5: ActivityCompleted
// 6: WorkflowCompleted
```

## Building

```bash
beamtalk build
```

## Testing

```bash
beamtalk test
```

`bench/run.sh` runs a load test on Linux and prints its measurements. It takes about an hour, and
`bench/run.sh tiny` a few minutes.

## Project Structure

```
src/              Library source — engine, actors, data model
test/             BUnit test suites
test/fixtures/    Test-only workflows and activities
examples/         Workflows to try in the REPL
bench/            Load test, a package of its own
docs/             Results of the load test
SPEC.md           Full specification
CHANGELOG.md      What changed in each version
AGENTS.md         Agent development guide
```

## Spec

[SPEC.md](SPEC.md) is the contract of the engine.

- One engine at a time can use a data directory. A second one does not start, and the error
  names the first. This does not cover engines on different machines that share a network file
  system, nor Windows.
- A data directory must be new or empty. `connect:` refuses one with other files in it, or with
  data in another format. Files such as `.DS_Store` and `.gitkeep` count too, and so does the
  `lost+found` in the root of a new volume: use a directory below it.
- SPEC.md §12 lists what is not implemented, including task queues, sagas and metrics.

## License

Apache-2.0 -- Copyright 2026 James Casey
