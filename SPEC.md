# Exdura — Durable Workflow Engine Specification

Status: contract for v0.3.0. It describes the engine that the rewrite in
[BT-6645](https://linear.app/beamtalk/issue/BT-6645) builds, not v0.2.0. Where the two differ,
§12 says how and names the issue that makes the change. §13 lists what is deliberately not
built. §14 lists the decisions still open.

Words used with a fixed meaning: **must** is a requirement on the engine; **today** means
v0.2.0 behaviour that this document replaces.

## 1. Purpose and scope

Exdura runs long-lived workflows on one BEAM node. A workflow is ordinary sequential Beamtalk
code. Everything it does to the outside world goes through recorded steps, so that after a
crash or a restart the engine can run the code again from the top, hand back the recorded
outcome of every step that already finished, and continue from the first one that did not.

In scope:

- workflows, activities with retry and timeouts, durable timers, signals, queries, child
  workflows, cancellation, continue-as-new, code versioning;
- a file-backed event history per workflow;
- resuming in-flight workflows when the node starts;
- a Beamtalk client and an optional HTTP API.

Out of scope: more than one node, storage backends other than local files, compatibility with
Temporal's protocol or SDKs, task queues, scheduling. §13 has the full list.

## 2. Terms

- **Workflow class**: a subclass of `Workflow` with a class-side `run:ctx:`.
- **Execution**: one run of a workflow class, named by a caller-chosen **workflow id**.
- **Body**: the code of `run:ctx:` for one execution.
- **Context** (`ctx`): the object the body uses for every recorded step.
- **Command**: a `ctx` call that records events: `runActivity:…`, `sleep:`,
  `startChildWorkflow:…`, `version:…`, `now`, `random`, `continueAsNew:`.
- **Wait**: a `ctx` call that may park the body until something is recorded: every command
  that has a result, plus `waitForSignal:timeout:`, `waitForCondition:timeout:` and
  `ChildWorkflowHandle result`.
- **Step**: a command or a wait.
- **History**: the ordered list of events of one execution.
- **Input**: anything that reaches an execution from outside its body: an activity result, a
  timer firing, a signal, a child's result, a cancel request.
- **Replay**: running the body against an existing history.

## 3. Guarantees

1. **Durable progress.** An event that has been appended survives a node restart. A step
   whose result event is in the history is never carried out again for that execution.
2. **Activities run at least once.** An activity whose `ActivityScheduled` is recorded and
   whose result is not is run again after a restart, from attempt 1. Activities must
   therefore be safe to repeat. Heartbeat details (§4.3) let a repeat pick up where the last
   attempt stopped.
3. **Replay is exact or it fails.** Replaying a history with the code that wrote it reaches
   the same position with the same local state and writes nothing. Replaying with code that
   issues a different kind of command, a different activity class or selector, or a different
   child class fails the workflow with `NonDeterminismError` (§6.3); such a step is never
   handed another step's recorded result. The check stops at those identity fields: see the
   limits below.
4. **An acknowledged signal is recorded.** `signal:name:payload:` answers only after
   `SignalReceived` is in the history.
5. **One slow workflow does not slow another.** No call that serves one execution waits on
   another execution's activity, timer or body.

Two ways of breaking guarantee 3 are not detected:

- **A body that is not deterministic.** Direct I/O, wall-clock reads and random numbers
  inside a body make a replay diverge; use activities, `ctx now` and `ctx random`.
- **A code change that keeps the identity fields.** Arguments are not compared (§6.3). If
  changed code reorders or drops one of two calls to the same activity class and selector,
  replay hands each remaining call the result recorded at its position, which may belong to
  a call with different arguments. Guard such a change with a version point (§4.10).

## 4. Programming model

### 4.1 Workflows

A workflow class is stateless. Its state is the body's local variables plus the values it
stores in `ctx`; replay rebuilds both.

```beamtalk
Workflow subclass: OrderWorkflow

  class run: order :: Object ctx: ctx :: WorkflowContext -> Dictionary =>
    inventory := ctx
      runActivity: OrderActivities
      method: #reserveInventory:
      with: #(order)
    payment := ctx
      runActivity: OrderActivities
      method: #chargePayment:
      with: #(order)
      options: #{#startToCloseTimeout => 60000, #retryPolicy => #{#maximumAttempts => 3}}
    #{#inventory => inventory, #payment => payment}
```

`run:ctx:` receives the first element of the start arguments. Its return value is the
workflow's result. An error that leaves the body fails the workflow.

Everything stored in a history must survive `term_to_binary`: activity arguments and results,
signal payloads, workflow arguments and results. Blocks, pids and actor references must not
appear in them. The engine does not validate this (§13).

### 4.2 Activities

An activity is a class-side method on a subclass of `Activity`, taking the argument list
given to `with:`. It runs in a worker process of its own, outside the workflow.

```beamtalk
Activity subclass: OrderActivities

  class reserveInventory: args :: List -> Dictionary =>
    order := args at: 1
    #{#status => "reserved", #itemId => (order at: #itemId)}
```

`ctx runActivity: aClass method: aSelector with: args` and `…options:` park the body until the
activity has a final outcome, then answer its result or raise.

Options:

| Key | Meaning | Default |
|---|---|---|
| `#startToCloseTimeout` | Milliseconds one attempt may run before its worker is killed | none: no limit |
| `#heartbeatTimeout` | Longest gap in milliseconds between heartbeats before the attempt is killed (§4.3) | none |
| `#retryPolicy` | Dictionary, below | no retry |

**Giving a retry policy without `#maximumAttempts` means retry without limit.** With no
`#retryPolicy` an activity is tried once; `#retryPolicy => #{#initialInterval => 500}` retries
it forever. Set `#maximumAttempts` unless unlimited retry is intended.

Retry policy keys: `#maximumAttempts` (absent means unlimited), `#initialInterval` (ms,
default 1000), `#backoffCoefficient` (default 2.0), `#maximumInterval` (ms, absent means no
cap), `#nonRetryableErrors` (list of error class names that end retrying at once).

An attempt that raises, times out or misses its heartbeat is a failed attempt. A failed
attempt is retried after the backoff interval if the policy allows. Only the final outcome
is recorded: `ActivityCompleted`, `ActivityFailed`, or `ActivityTimedOut` when the last
attempt ended by a timeout. A final failure raises an `Error` in the body whose message
carries the reason.

No timeout applies to an activity unless an option sets one. The number of activities running
at once across all workflows is capped by `#maxConcurrentActivities`; further activities
queue.

### 4.3 Heartbeats

Specified by [BT-6653](https://linear.app/beamtalk/issue/BT-6653). Inside an activity:

- `Activity heartbeat` and `Activity heartbeat: details` tell the engine the attempt is alive
  and optionally store progress details.
- `Activity lastHeartbeatDetails` answers the details stored by the previous attempt of this
  activity, or `nil`.

Called outside an activity, each raises a structured error. With `#heartbeatTimeout` set, an
attempt that does not heartbeat within the interval is killed and counts as timed out. The
last details are recorded (`ActivityHeartbeat`), so they survive a restart; replay ignores
them. A heartbeat after the workflow was cancelled raises `CancellationError` in the activity.

### 4.4 Timers

`ctx sleep: ms` parks the body for `ms` milliseconds. The fire time is recorded, so after a
restart the timer fires at the original time, or at once if that time has passed. No process
sleeps to implement a timer.

### 4.5 Signals

A signal is a named message with a payload, sent to a running execution by
`ExduraClient signal:name:payload:`.

```beamtalk
Workflow subclass: ApprovalWorkflow

  class run: _requestId :: String ctx: ctx :: WorkflowContext -> Dictionary =>
    ctx setVar: #approved to: false;
      onSignal: "approve" do: [:payload :vars | vars at: #approved put: true]
    ctx waitForCondition: [:vars | vars at: #approved] timeout: 86400000
    #{#status => "approved"}
```

- `ctx setVar: aSymbol to: value` and `ctx getVar: aSymbol` hold workflow variables.
- `ctx onSignal: name do: [:payload :vars | …]` registers a handler. The handler answers the
  new variables dictionary. It must be pure.
- `ctx waitForSignal: name timeout: ms` answers the payload of the oldest recorded signal of
  that name that no earlier `waitForSignal:` consumed, parking until there is one.
- `ctx waitForCondition: aBlock timeout: ms` parks until `aBlock value: vars` is true.

Rules:

1. A signal is recorded when it is delivered (§5.2). Its handler, if one is registered for
   its name at that moment, runs exactly once, immediately after the event is appended.
2. A signal with no handler is kept until a `waitForSignal:` for its name consumes it.
   Running a handler does not consume the signal.
3. A signal sent before the body waits is not lost: it is delivered at the body's next step.
4. A signal for an execution that is not running raises a structured error to the sender.

`timeout:` is milliseconds, or `#infinity` for no deadline. A finite deadline is recorded
when the wait starts, so a replay waits only for the time left. When the deadline passes the
wait raises `WaitTimeoutError` in the body.

### 4.6 Queries

A query reads an execution's state without changing it.

```beamtalk
  class registerQueries: ctx :: WorkflowContext -> Nil =>
    ctx setState: #status to: "pending";
      onQuery: "getStatus" do: [:snap | snap status]
```

`registerQueries:` runs once when the execution's process starts, on first run and on replay
alike. `ctx setState: aSymbol to: value` sets a field of the query state; a handler's
argument answers each field by name. Handlers must be pure.

A query is answered by the execution's own process and never waits for the body: while the
body is parked in an activity, a timer or a wait, a query answers at once with the state as
of the body's last `ctx` call. Queries are not recorded. A query on a closed execution
answers from the state it closed with, for as long as the node stays up.

### 4.7 Child workflows

`ctx startChildWorkflow: aClass method: #run: with: args` and `…options:` start another
execution and answer a `ChildWorkflowHandle` without waiting. `handle result` parks until the
child closes and answers its result, or raises if it failed or was cancelled.
`handle result: ms` does the same with a deadline, under the rules of §4.5.

The child's workflow id is `"<parent id>#<run token>#<n>"`, where the run token is the parent
run's `runToken` (§4.9) and `n` is the event id of the parent's `ChildWorkflowStarted`.
Caller-chosen workflow ids are 1 to 200 characters from `[A-Za-z0-9._-]`, and do not start with
`.`. `start:` and the HTTP API both reject any other id with a structured error before anything
is written. Such an id cannot contain `/`, `\`, NUL or `..` as a path component, so it always
stays inside `<dataDir>/events/` (§9), and it cannot contain `#`. A child id is longer than its
parent's by at least 35 characters per level of nesting, so it is not used as a file name when
it is long. §9 maps every id to a file name of bounded length. No caller-chosen id
can equal a child id, and children of different parent runs never share an
id. This holds across a continue-as-new, where event ids restart at 1, and across a new
execution started under a closed id (§8). The id is recorded in `ChildWorkflowStarted` and
read from there on replay. A child has its own history and its own process. Its record's
`parentWorkflowId` names the parent.

Starting a child is idempotent by id. The parent appends `ChildWorkflowStarted`, then starts the
child with the recorded type and arguments. An execution with that id already exists if it has
a record, or a history: a history file holding at least one complete frame after a torn tail
is removed (§9). A history file with no complete frame is deleted and counts as no execution,
so the parent starts the child. Its history's `WorkflowStarted` is appended before its record
is written, so after a crash a history can exist with no record. The record is then rebuilt
from the history and the child is resumed from it, not started again. An existing
execution with that id can only be this run's child, because the id contains the run token.
The parent never raises "already running" for its own child, and never restarts a child that
has a history.

A child reports its close to its parent by message. That message is lost if the parent's
process is down, so the message is never the only route to the result. Before the parent waits
on a child, at its start and on every resume (§6.2), it registers with the registry as the
child's parent and then reads the child's execution record. If the record says the child has
closed, the parent delivers the child's closing event as an input, as if the message had
arrived. A child that closes after that read notifies the parent by message, addressed by the
parent's workflow id. The parent accepts a child's closing input only if this run's history
holds a `ChildWorkflowStarted` with that `childWorkflowId` and no closing event for it yet. It
discards any other closing input silently (§5.1): a second one for the same child, or one from
a child of an earlier run or an earlier execution under the same id, such as an `#abandon`ed
child that outlived a continue-as-new.

`#parentClosePolicy` says what happens to a child still running when its parent closes:

| Policy | Effect |
|---|---|
| `#terminate` (default) | The child is stopped without running cleanup. It closes `cancelled` if the parent was cancelled, otherwise `failed` with "Parent workflow closed". |
| `#requestCancel` | The child receives a cancel request (§4.8) and runs its cleanup. |
| `#abandon` | The child is left running. |

The parent never writes to a child's history. When it closes, the parent's process sends each
running `#terminate` or `#requestCancel` child a message. On a terminate message the child's
own execution process kills its body process, so no cleanup code runs, stops any activity
worker it was waiting for, and appends the child's closing event itself. A child that has
already closed ignores the message.

### 4.8 Cancellation

`ExduraClient cancel: workflowId` sends a cancel request. It is an input like a signal. When
it is delivered, the step the body is parked in, or is entering, raises `CancellationError`;
an activity that step was waiting for has its worker stopped. The body may catch the error
and run further steps as cleanup; those are not cancelled. When the body ends, the execution
closes `cancelled`, whatever the body returned. A second cancel request is ignored.

```beamtalk
    [ctx runActivity: OrderActivities method: #chargePayment: with: #(order)]
      on: CancellationError
      do: [:e |
        ctx runActivity: OrderActivities method: #releaseInventory: with: #(order)
        e signal
      ]
```

### 4.9 Continue-as-new

A body that answers `ctx continueAsNew: args` closes the current run and starts a new run of
the same class under the same workflow id, with `args` and an empty history. This is the only
mechanism for bounding history length. Signals recorded but not consumed in the old run are
not carried over.

Each run has a run token, a string that no other run of any execution has: 16 random bytes,
hex-encoded, generated when the run starts, whether by `start:` or by a continue-as-new. It is
recorded in the run's `WorkflowStarted` as `runToken`, and a run reads it from there on replay.
Child workflow ids include it (§4.7). v0.2.0 never writes `runToken`, and its histories do not
replay (§9).

A continue-as-new closes the old run, so the old run's children that are still running are
handled under their `#parentClosePolicy` exactly as at any other close (§4.7). A `#terminate`
child fails with "Parent workflow closed". An `#abandon`ed child keeps running, and the new run
gets no result from it.

### 4.10 Versioning

A version point lets changed code keep replaying histories written by the old code.

```beamtalk
    v := ctx version: "payment-flow" defaultVersion: 2 maxVersion: 2
    v < 2
      ifTrue: [ctx runActivity: Payments method: #chargeV1: with: #(order)]
      ifFalse: [ctx runActivity: Payments method: #chargeV2: with: #(order)]
```

- At the end of the history (a new step), it records `VersionMarker` with `defaultVersion`
  and answers it.
- On replay, if the next command in the history is the marker for this name, it answers the
  recorded version. A recorded version above `maxVersion` raises `NonDeterminismError`: the
  history was written by newer code.
- On replay, if the next command in the history is anything else, the history predates this
  version point. It answers `0` and records nothing.

A version point may be removed from the code only when no history that contains its marker
will be replayed again.

### 4.11 Time and randomness

`ctx now` answers the current time in milliseconds. `ctx random` answers a `Float` in
`[0, 1)`. Each call records the value it answered and answers the recorded value on replay.

## 5. History

### 5.1 Events

An event has `eventId` (1-based position in its history), `eventType`, `timestamp`
(seconds) and `payload`. The engine writes exactly these types:

| Event | Payload | Written when |
|---|---|---|
| `WorkflowStarted` | `workflowId`, `workflowType`, `args`, `runToken`, `parentWorkflowId` | an execution or a new run starts |
| `WorkflowCompleted` | `result` | the body returns |
| `WorkflowFailed` | `error` | an error leaves the body, or a `#terminate` child's parent closed |
| `WorkflowCancelled` | `workflowId` | the body ends after a cancel request, or a `#terminate` child's parent was cancelled |
| `WorkflowContinuedAsNew` | `args` | the body answers `continueAsNew:` |
| `ActivityScheduled` | `activityClass`, `selector`, `args`, `options` | `runActivity:…` |
| `ActivityCompleted` | `commandId`, `result` | the activity succeeds |
| `ActivityFailed` | `commandId`, `error` | the last attempt fails |
| `ActivityTimedOut` | `commandId` | the last attempt times out |
| `ActivityHeartbeat` | `commandId`, `details` | heartbeat details are stored (§4.3) |
| `TimerStarted` | `duration`, `fireAt` | `sleep:` |
| `TimerFired` | `commandId`, `duration` | the timer fires |
| `WaitStarted` | `kind`, `name`, `deadline` | a wait with a finite deadline starts |
| `WaitTimedOut` | `commandId` | that deadline passes first |
| `SignalReceived` | `signalName`, `payload` | a signal is delivered |
| `CancelRequested` | none | a cancel request is delivered |
| `ChildWorkflowStarted` | `childWorkflowId`, `workflowType`, `args`, `parentClosePolicy` | `startChildWorkflow:…` |
| `ChildWorkflowCompleted` | `childWorkflowId`, `result` | the child completes |
| `ChildWorkflowFailed` | `childWorkflowId`, `error` | the child fails or is cancelled |
| `VersionMarker` | `name`, `version` | a version point records (§4.10) |
| `ValueRecorded` | `kind` (`#now` or `#random`), `value` | `ctx now`, `ctx random` |

`commandId` is the `eventId` of the event that started the step. It ties a result to its
command when other events lie between them.

A history ends with exactly one closing event: `WorkflowCompleted`, `WorkflowFailed`,
`WorkflowCancelled` or `WorkflowContinuedAsNew`. Nothing is appended after it. An input that
reaches an execution's process after the body has returned or the execution has closed is
not recorded:

- a signal or cancel request, whose sender is waiting for an answer, is answered with the
  same structured "not running" error as §4.5 rule 4, so the sender never hangs and is never
  told the input was recorded;
- an input with no one waiting for it, such as a late activity result, a child's closing
  message or a terminate message, is discarded silently. So is a child's closing message
  that reaches a run whose history has no `ChildWorkflowStarted` for that child (§4.7), even
  while the run is open.

### 5.2 Who writes, and when

Each execution has one process that owns its history. **It is the only writer.** No other
process appends to that history.

An input reaches that process as a message. The process **delivers** it, meaning it appends
the input's event and acts on it, at one of two moments only:

- at once, if the body is parked in a wait;
- otherwise as the first thing the body's next step does, before that step's own event.

Inputs are delivered in arrival order. Calls that are not steps (`getVar:`, `setVar:to:`,
`setState:to:`, `onSignal:do:`, `onQuery:do:`) never deliver anything.

The consequence is the property replay depends on: **the order of events in a history is the
order in which the body could observe them.** Between two steps the body sees a fixed set of
variables, because no signal handler runs there.

### 5.3 Execution records

Each execution has a record: `workflowId`, `workflowType`, `args`, `status` (`#running`,
`#completed`, `#failed`, `#cancelled`, `#continued_as_new`), `result`, `error`,
`parentWorkflowId`, `startedAt`, `closedAt`. Records survive a restart
([BT-6648](https://linear.app/beamtalk/issue/BT-6648)). A record can be rebuilt from its
history; the history is the source of truth. Whenever the two disagree, the record is
rebuilt from the history (§9).

## 6. Replay

### 6.1 Procedure

The process loads the history, runs `registerQueries:`, then runs the body from the top with
a cursor at event 1. For each step the body takes:

1. Events between the cursor and the step's own event that are inputs are delivered again in
   order, without being appended: signal handlers run, a `CancelRequested` raises.
2. A command is matched against the next command event in the history (§6.3).
3. If the step's result event is in the history, the cursor moves to it, delivering inputs
   on the way, and the step answers the recorded result or raises the recorded failure.
4. If the history ends first, replay is over. The execution is live and the step continues
   from what was recorded (§6.2).

Replay appends nothing. Replaying a closed history leaves it unchanged.

### 6.2 Resuming a step that was in flight

The step in flight is the one whose command event is the last in the history with no result
event. Input events recorded after it, such as a `SignalReceived` that arrived while an
activity was parked, do not change which row applies. They are delivered again, in order, as
the step resumes. If one of them is `CancelRequested`, the step raises `CancellationError`
instead of resuming, as it would have live.

| The step in flight is | On resume |
|---|---|
| `ActivityScheduled` | the activity is dispatched again, from attempt 1 |
| `TimerStarted` | the timer is armed for `fireAt`, or fires at once if that has passed |
| `WaitStarted` | the wait continues until `deadline` |
| none, or `ChildWorkflowStarted` (starting a child does not wait) | the body runs on; if it is in a wait with no deadline, the wait continues |

Children are reconciled apart from the step in flight. `startChildWorkflow:` does not wait, so
a body can have several children outstanding and be parked on something else. On every resume,
before the body is answered, the parent reconciles each `ChildWorkflowStarted` in its history
that has no `ChildWorkflowCompleted` or `ChildWorkflowFailed` (§4.7). If the child has no
execution, meaning neither a record nor a history with a complete frame (§4.7), the parent
starts it with the
recorded id, type and arguments. If the child has closed, the parent delivers its closing event as an input. Otherwise the parent waits for
the child's message, and the child resumes from its own history.

At node start every execution whose record is `#running` is resumed this way
([BT-6647](https://linear.app/beamtalk/issue/BT-6647)). Before that, every history file is read
(§9). A file left with no complete frame is deleted. A record that is missing, or that
disagrees with its history, is rebuilt from the history, so the set of `#running` records is
taken from the histories. A history whose last event is `WorkflowContinuedAsNew` is a
continue-as-new whose swap (§9) did not finish. The engine finishes it: it starts the new run
from the event's `args` with a fresh run token, and the new run is then resumed like any
other. An execution whose class cannot be
found, or whose history cannot be read, is reported by workflow id and left `#running`; it is
never dropped or closed silently.

### 6.3 Matching

A replayed command matches a recorded one when the event type is the one that command
writes and the identity fields agree:

| Command | Must agree |
|---|---|
| `runActivity:…` | `activityClass`, `selector` |
| `sleep:` | nothing further |
| `startChildWorkflow:…` | `workflowType` |
| `version:…` | `name` (a different event means "no marker", §4.10) |
| `now`, `random` | `kind` |
| a wait with a deadline | `kind`, `name` |

Arguments are not compared, so a change that only reorders calls to the same activity is
not detected (§3). A mismatch, or a body that ends while unconsumed command events
remain, raises `NonDeterminismError` naming the workflow id, the event id, what was recorded
and what the code asked for. The execution closes `failed`.

## 7. Runtime structure

- **One process per execution**, under a dynamic supervisor. It owns the history, the cursor,
  the variables, the query state, the pending inputs and the cancel state.
- **The body runs in a second process** linked to it. A step is a call to the execution
  process; a step that must wait is parked and answered when its result is delivered. That
  call has no time limit.
- **Activity workers** are supervised processes that report an outcome by message. A pool
  admits at most `#maxConcurrentActivities` at once. A worker is linked to the execution
  process that dispatched it, so when that process dies its workers die with it. Each dispatch
  also carries a token that is unique to that dispatch, and the worker's outcome carries it
  back. The execution process accepts an outcome only if its token matches the step's current
  dispatch, and discards any other outcome. A stale attempt therefore never completes a step,
  not even one with the same `commandId`.
- **Timers, deadlines and retry backoff** are messages scheduled for a later time.
- **A registry** maps workflow ids to execution processes. It starts executions, lists them
  and routes signals, queries and cancel requests. It never waits on an execution.
- **The event store** appends and reads histories and execution records.

Nothing polls: no wait, timer, backoff or result handle is implemented by sleeping in a loop.

A crash of the body process fails the workflow. A crash of the execution process is a
restart: the supervisor starts it again and it replays.

## 8. Client API

```beamtalk
client := ExduraClient connect: #{#dataDir => "data", #maxConcurrentActivities => 10}

handle := client
  start: OrderWorkflow
  id: "order-123"
  args: #(#{#itemId => "SKU-42"})
  taskQueue: "default"
  options: #{}

handle result            // parks until the workflow closes
handle result: 30000     // the same, with a deadline in milliseconds

client signal: "order-123" name: "approve" payload: #{#approver => "alice"}
client query: "order-123" name: "getStatus"
client cancel: "order-123"
client list: #{#status => #running, #workflowType => "OrderWorkflow"}
client getExecution: "order-123"
client destroy
```

- `connect:` boots the supervision tree. Keys: `#dataDir`, `#maxConcurrentActivities`,
  `#http` (a dictionary with `#port` and `#workflows`, the classes the HTTP API may start).
- `start:…` answers a `WorkflowHandle`. Starting an id that is already `#running` raises, and
  so does an id outside the allowed set (§4.7). Starting an id whose execution has closed
  begins a new execution under that id. Its history replaces the old one with the same atomic
  swap as continue-as-new (§9), and then its record replaces the old record. Its run token is new, so it
  never adopts the old execution's children. `taskQueue:` and `options:` are accepted and
  ignored (§13).
- `handle result` answers the result, or raises if the workflow failed or was cancelled.
- `list:` filters on `#status` and `#workflowType`; both are optional.

The HTTP API, when `#http` is given, exposes the same operations as JSON:

```
POST   /api/v1/workflows                    start
GET    /api/v1/workflows                    list (?status=, ?workflowType=)
GET    /api/v1/workflows/:id                status
GET    /api/v1/workflows/:id/history        event history
POST   /api/v1/workflows/:id/signal/:name   signal; the body is the payload
GET    /api/v1/workflows/:id/query/:name    query
POST   /api/v1/workflows/:id/cancel         cancel
```

`:id` is percent-encoded. A child id contains `#`, which a URL would otherwise read as the
start of a fragment, so it is sent as `%23`.

## 9. Persistence

- One append-only file per execution, `<dataDir>/events/<name>.etf`, holding its events
  in order. Each event is one frame, made of a 12-byte header and then the ETF bytes. The
  header holds a 4-byte big-endian length of the ETF bytes, a 4-byte CRC32 of that length,
  and a 4-byte CRC32 of the ETF bytes. All three fields are big-endian.
- `<name>` is the workflow id when the id is at most 200 bytes. Every caller-chosen id is that
  short, and so are v0.2.0's file names. A longer id, such as a deeply nested child id, maps to
  `#` followed by the 64 hex characters of the id's SHA-256. No caller-chosen id starts with
  `#`, so the two kinds of name never collide. Every name, with `.etf.torn` or `.etf.new` added,
  stays well under the 255-byte file name limit. Nesting depth is therefore unlimited. The full
  id is in the history's `WorkflowStarted`, so it is never recovered from the file name.
- Execution records are stored so that `list:` and `getExecution:` are correct after a
  restart.
- An append is on disk before the call that caused it answers.
- A frame is torn only when the file ends before the frame does. That happens in two cases:
  the file ends inside its 12-byte header, or its header checks out against its length CRC
  and the length runs past the end of the file. Only a crash part-way through an append leaves
  one, and that append was never acknowledged. The cut-off bytes are moved to
  `<name>.etf.torn` rather than discarded, the file is truncated to the last complete
  frame, the truncation is logged with the workflow id, and the execution resumes from what is
  left.
- Any other frame that cannot be read is an error reported with the workflow id, and the
  readable prefix is not used silently. That includes a complete header whose length CRC does
  not match, so a corrupted length is never mistaken for a torn frame. It also includes a
  complete frame whose ETF CRC does not match or whose ETF does not decode, wherever it is in
  the file, the last frame included. A complete
  but corrupt closing event is therefore never truncated away, and a closed execution is never
  reopened.
- When an execution record and its history disagree in either direction, the record is rebuilt
  from the history, which is the source of truth. A record that says closed over a history with
  no closing event is one case. A crash between the rename and the record update of a swap
  (below) leaves exactly that. A record that says `#running` over a closed history is the
  other. The execution is then handled by what the history says: it is resumed if open, and
  left as it is if closed.
- Continue-as-new must leave the file holding only the new run's events, so a restart does
  not replay the old run. The swap is atomic, and runs in four steps. First,
  `WorkflowContinuedAsNew` is appended to the old file. Second, the new run's `WorkflowStarted`
  is written to `<name>.etf.new` and synced. Third, that file is renamed over the old one
  and the directory is synced. Fourth, the record is updated. A crash leaves either the old run's
  file, ending in `WorkflowContinuedAsNew`, which node start finishes (§6.2), or the new run's
  file. A leftover `.etf.new` is deleted at node start. Starting a closed id again (§8) uses the
  same write-then-rename.

Event files written by v0.2.0 remain readable: closed executions from them load and list.
They hold bare ETF terms with no frames. A file whose first byte is 131, the ETF version byte,
is read that way. A frame's first byte cannot be 131, because that would need an event of
more than 2 GiB. The torn-frame rule does not apply to such files, so any term that does not
decode is an error.
A v0.2.0 execution that was still running is not guaranteed to replay, because its signal
events were written at arrival time (§12); it is reported under the rule in §6.2.

## 10. Errors

| Error | Raised |
|---|---|
| `CancellationError` | in the body, at the step where a cancel request is delivered; in an activity that heartbeats after cancellation |
| `NonDeterminismError` | replay finds a command that does not match (§6.3); closes the workflow `failed` |
| `WaitTimeoutError` | in the body, when a wait's deadline passes |
| `Error` with the reason in its message | in the body, when an activity or a child fails; from `handle result`, when the workflow failed |

Errors that cross the client API (unknown workflow id, signal to a closed execution, unknown
query name, starting a running id) are structured errors, never `nil`.

## 11. Observability

The event history is the audit trail and is readable through `client eventStore
readEvents: id fromSeq: 1` and the HTTP history route. Lifecycle steps are logged with the
workflow id in the log context. There are no metrics (§13).

## 12. Changes from v0.2.0

Each row is behaviour that v0.2.0 has and this document replaces.

| Area | v0.2.0 | v0.3.0 | Issue |
|---|---|---|---|
| Activity duration | an activity longer than 5 s fails with a call timeout | no limit unless an option sets one | BT-6646 |
| Concurrency | every activity runs inside the one engine process, so activities of all workflows run one at a time | §3 guarantee 5 | BT-6646 |
| Replay matching | compares event types only; pairs a command with the event directly after it | §6.3, with `commandId` | BT-6646 |
| History writer | the engine appends `SignalReceived` when a signal arrives; the workflow's own events are appended separately | one writer, delivery order (§5.2) | BT-6649 |
| Signal during a timer | leaves `TimerStarted, SignalReceived, TimerFired`; replay then appends a second `TimerFired` and runs the next completed activity again (`ReplayPinTest`) | replays cleanly | BT-6649 |
| Signal handlers | run only inside `waitForSignal:` / `waitForCondition:`, once per polling round | once, at delivery (§4.5) | BT-6649 |
| Waits | poll every 50 ms; the deadline restarts on replay; expiry raises a plain `Error` | no polling, recorded deadline, `WaitTimeoutError`, `#infinity` | BT-6649 |
| Timers | the workflow process sleeps | scheduled message (§4.4) | BT-6649 |
| Queries | answered by the engine from a snapshot taken after the last command | answered by the execution's process (§4.6) | BT-6649 |
| Cancellation | `WorkflowCancelled` is written at the request, before cleanup events | `CancelRequested` at delivery, `WorkflowCancelled` when the body ends (§4.8) | BT-6649 |
| `#requestCancel` | identical to `#terminate` | the child runs its cleanup (§4.7) | BT-6650 |
| Version point on a history with no marker | appends a `VersionMarker` to that history and answers `defaultVersion` (`ReplayPinTest`) | answers `0`, records nothing (§4.10) | BT-6650 |
| `maxVersion` | ignored | checked on replay (§4.10) | BT-6650 |
| Replay snapshots | `StateSnapshot` events and `ReplaySnapshot` are written; replay still starts at event 1 with the full history | removed; continue-as-new bounds history | BT-6650 |
| `ctx now`, `ctx random` | absent | §4.11 | BT-6650 |
| Replay of a closed history | appends another `WorkflowCompleted` | appends nothing (§6.1) | BT-6646 |
| Execution records | held in memory only; `list:` is empty after a restart | persisted (§5.3) | BT-6648 |
| Start-up | nothing resumes | §6.2 | BT-6647 |
| Continue-as-new | clears the in-memory history; the file keeps the old run's events | §9 | BT-6650 |
| Child workflow ids | `"<parent id>-child-<n>"`, which repeats across continue-as-new runs and restarts of a closed id, and can equal a caller-chosen id | `"<parent id>#<run token>#<n>"`, with `#` reserved (§4.7) | BT-6650 |
| Child in flight at a restart | not handled: nothing resumes | the parent starts a child that was never created, or collects a child that closed meanwhile (§4.7, §6.2) | BT-6647 |
| Heartbeats | absent | §4.3 | BT-6653 |
| Event file format | bare ETF terms; a torn tail cannot be told from corruption | framed events with a checksummed header; a torn final frame is set aside and truncated (§9) | BT-6648 |
| Workflow ids | any string, concatenated into the event file path | `[A-Za-z0-9._-]`, at most 200 characters, enforced by `start:` and HTTP (§4.7) | BT-6646 |

The rows for the history writer, replay snapshots, execution records, start-up and
continue-as-new come from reading the v0.2.0 source. The two `ReplayPinTest` rows and the two
activity rows were reproduced by running it.

## 13. Not implemented

Named so that nothing here is assumed to exist. Each was in the v0.2.0 specification.

- **Workflows as actors with `state:` fields**, `self runActivity:`, `>>` method references:
  the API is the `ctx` API in §4.
- **Task queues.** `taskQueue:` is accepted and ignored. A `TaskQueue` actor was built and
  removed as unused.
- **`Saga` helper.** Built and removed as unused. Compensation is written with `on:do:`.
- **`ExduraTestEnv`** and activity mocking. Tests run real workflows against a temporary
  data directory.
- **`ActivityError`, `WorkflowError`, `NonRetryableError` classes.** Failures are `Error`
  with the reason in the message; `#nonRetryableErrors` matches class names.
- **Workflow execution and run timeouts**, `WorkflowTimedOut`, the `timed_out` status.
- **`scheduleToClose` and `scheduleToStart` activity timeouts.**
- **`ActivityStarted`, `ActivityCancelled`, `TimerCancelled`, `StateSnapshot` events.**
- **Validation that payloads are ETF-serialisable.**
- **A history size limit.**
- **Workflow retry policy** (`options:` on `start:…` is ignored).
- **`run_id`, search attributes, filtering `list:` by start time.**
- **Scheduler, visibility store, metrics.**
- **Other storage backends** (Khepri, PostgreSQL) and **multi-node operation.**

## 14. Open decisions

1. **Marker-less version answer.** §4.10 answers `0`. The alternative is a fourth argument
   naming the pre-change version. `0` needs no API change but reserves a value.
2. **Per-attempt activity events.** Only the final outcome is recorded, so a restart loses
   the attempt count and a policy with `#maximumAttempts` can run more attempts in total.
   Recording each failed attempt would fix that at the cost of longer histories.
3. **Signal acknowledgement while the body is computing.** §3 guarantee 4 makes `signal:`
   wait until the body's next step. A body that computes for a long time between steps delays
   the sender. The alternative is a separate arrival log, which brings back two writers.
4. **Event timestamps.** They are in seconds, except `TimerStarted`, which v0.2.0 writes in
   milliseconds. Left as is to keep the file format; `fireAt` and `deadline` are milliseconds.
5. **Query on a closed execution after a restart.** §4.6 answers only while the node stays
   up. Answering later means replaying closed histories on demand.
