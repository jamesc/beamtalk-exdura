# Exdura

[![CI](https://github.com/jamesc/beamtalk-exdura/actions/workflows/ci.yml/badge.svg)](https://github.com/jamesc/beamtalk-exdura/actions/workflows/ci.yml)

A Temporal-inspired durable workflow engine built in [Beamtalk](https://beamtalk.dev) on the BEAM.

Workflows are ordinary sequential code. The engine handles persistence, retries, and failure recovery transparently through event-sourced replay.

## Example

Define a workflow and its activities:

```beamtalk
/// Activities are stateless — class methods that do real work.
Activity subclass: OrderActivities

  class reserveInventory: args =>
    // Call external inventory service...
    #{#status => "reserved", #itemId => (args at: #itemId)}

  class chargePayment: args =>
    // Call payment gateway...
    #{#status => "charged", #amount => (args at: #amount)}
```

```beamtalk
/// Workflows are sequential code. The engine makes them durable.
Workflow subclass: OrderWorkflow

  class run: order ctx: ctx =>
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

Start the engine and run a workflow:

```beamtalk
// Boot the supervision tree
client := ExduraClient connect: #{}

// Start a workflow
handle := client
  start: OrderWorkflow
  id: "order-123"
  args: #(#{#itemId => "SKU-42", #amount => 2999})
  taskQueue: "default"
  options: #{}

// Block until the workflow completes (5 second timeout)
result := handle result: 5000
// => #{#inventory => #{#status => "reserved", ...},
//     #payment => #{#status => "charged", ...}}
```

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

## Features

- **Durable execution** — workflows survive crashes via event-sourced replay
- **Activity retry** — exponential backoff with configurable retry policies
- **Supervised worker pool** — activities run in isolated, supervised processes
- **Signals** — send data to running workflows; a signal sent before the workflow waits is kept
- **Queries** — read workflow state without affecting execution
- **Timers** — durable sleep that reconstructs remaining time on replay
- **Child workflows** — fan-out/fan-in patterns with parent-close policies
- **Continue-as-new** — reset event history for long-running workflows
- **Versioning** — safe code changes for in-flight workflows
- **Cancellation** — propagates through child workflows with cleanup hooks
- **File persistence** — append-only ETF event logs survive node restarts

## Activity heartbeats

On the new engine, `ExduraCore`, a long activity can say that it is alive and store how far it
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
- **Writing.** While an attempt runs, its details are written at most once in 5 seconds
  (`#heartbeatWriteInterval` of `ExduraCore start:`), and the last ones when it ends. Every
  heartbeat restarts the timeout, written or not. If the node dies, the details of up to the
  last interval can be lost.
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
  killed at once, and so is any activity of a child that its parent terminates.

## Reloading code

On the new engine, you can reload any class while workflows run, as often as you like. The
runtime keeps two versions of a class. The second reload kills the processes that still run the
oldest one, and takes the code of its blocks. The engine notices that and goes on:

- **A workflow** that loses its code is replayed from its history with the new code. This is not
  a crash, and it writes nothing to the history. Steps that were recorded do not run again. A
  signal that comes meanwhile is recorded as ever, and a query waits until the replay is as far
  as the workflow was. If the new code does not fit the history, the execution is suspended, as
  after a restart.
- **The activity that a workflow waits for** goes on running when only the workflow is reloaded.
- **A running activity** goes on through the first reload of its class, or of a helper that it is
  in. The second one kills it. The attempt is then lost, as when the node dies, and has not
  failed: it runs again from the start with the new code, under the same number, and uses no
  retry. So an activity must be safe to run twice (it must be anyway). One that sends heartbeats
  can go on from `Activity lastHeartbeatDetails`, which has the last details it sent. One that
  was already asked to cancel does not run again.
- **A query of a closed execution** raises `{#queryStateNotAvailable, workflowId}` once its
  handler's code is gone.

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

```beamtalk
// Load the example workflows (src/ is auto-loaded)
:load "examples/"

// Boot the engine and run a workflow
client := ExduraClient connect: #{}

handle := client
  start: DoubleWorkflow
  id: "demo-1"
  args: #(5)
  taskQueue: "default"
  options: #{}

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

> **Note:** CI uses nightly beamtalk builds to track the latest compiler features.

```bash
beamtalk build
```

## Testing

```bash
beamtalk test
```

## Project Structure

```
src/              Library source — engine, actors, data model
test/             BUnit test suites
test/fixtures/    Test-only workflows and activities
SPEC.md           Full specification
AGENTS.md         Agent development guide
```

## Spec

[SPEC.md](SPEC.md) is the contract for v0.3.0, the engine rewrite tracked in
[BT-6645](https://linear.app/beamtalk/issue/BT-6645). It describes the engine being built,
which differs from this release in places:

- SPEC.md §12 lists every difference from v0.2.0 and the issue that makes the change. The
  two that matter most today: an activity longer than 5 seconds fails, and activities of all
  workflows run one at a time.
- The new engine is being built beside the old one, as `ExduraCore`. So far it runs
  workflows with activities, heartbeats, timers, signals, queries, cancellation, child
  workflows and continue-as-new. When it starts, it resumes the workflows that had not closed.
  A workflow that cannot be replayed is suspended, and can be resumed or cancelled.
  One engine at a time can use a data directory; a second one does not start, and the error
  names the first. This does not cover engines on different machines that share a network
  file system, nor Windows.
  `ExduraClient`, `ExduraSupervisor` and the HTTP server still use the v0.2.0 engine.
- SPEC.md §13 lists what is not implemented, including task queues, sagas and metrics.
