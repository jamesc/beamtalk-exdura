# Exdura — Durable Workflow Engine Specification

Status: the contract of the engine. §12 lists what is deliberately not built. §13 records the
decisions taken while this was written.

The word **must** is a requirement on the engine.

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
Temporal's protocol or SDKs, task queues, scheduling. §12 has the full list.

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

1. **Durable progress.** An event that has been acknowledged survives a crash of the node,
   a crash of the OS, and power loss, provided the storage honours fsync (§9). A step
   whose result event is in the history is never carried out again for that execution.
2. **Activities run at least once.** An activity whose `ActivityScheduled` is recorded and
   whose result is not is run again after a restart, as its next unrecorded attempt. Activities must
   therefore be safe to repeat. Heartbeat details (§4.3) let a repeat pick up where the last
   attempt stopped.
3. **Replay is exact or it stops.** Replaying a history with the code that wrote it reaches
   the same position with the same local state and writes nothing. Replaying with code that
   issues a different kind of command, a different activity class or selector, or a different
   child class suspends the execution with `NonDeterminismError` (§6.3). It is not failed, so
   rolling back or fixing the code lets it continue. Such a step is never handed another
   step's recorded result. The check stops at those identity fields: see the
   limits below.
4. **An acknowledged signal is recorded.** `signal:name:payload:` answers only after
   `SignalReceived` is in the history.
5. **One slow workflow does not slow another.** No call that serves one execution waits on
   another execution's activity, timer or body.

Two ways of breaking guarantee 3 are not detected:

- **A body that is not deterministic.** Direct I/O, wall-clock reads and random numbers
  inside a body make a replay diverge; use activities, `ctx now` and `ctx random`.
  So does going through a Dictionary, if the order shows in the steps: it can hand out the same
  entries in another order after a restart of the node. Sort the keys first:
  `order keys sort do: [:key | ...]`.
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
appear in them. The engine does not validate this (§12).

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
attempt is retried after the backoff interval if the policy allows. Each failed attempt that
will be retried is recorded as `ActivityAttemptFailed` with its attempt number and reason, so
`#maximumAttempts` counts every recorded failure across restarts and the history shows each
one. An attempt that is still running when the node dies is not recorded, and it runs again
under the same number. An activity that brings the node down can therefore be retried without
limit. Each recorded failure adds one fsynced event, so unlimited retry grows the history for
as long as it lasts.

An attempt that cannot start because the node has as many processes as it may have (`erl +P`) is
not an attempt. Nothing is recorded or counted against the retry policy, and the activity keeps
its place among the running ones (§7). The engine tries again until the attempt can start, under
the same number: whenever another activity has ended, and after 100 ms, and then after delays
that double up to 2 seconds. Once an attempt has started, the delays begin with 100 ms again. The
timeouts of an attempt begin when it does. Until then the record's `delayed` says why the
activity waits (§5.3). It is `nil` once the attempt has started. Like the record it is in memory
only: after a restart it is `nil`, until the attempt finds no room again. An attempt that cannot
start for any other reason has failed.

The final outcome is recorded as `ActivityCompleted`, `ActivityFailed`, or `ActivityTimedOut`
when the last attempt ended by a timeout. A final failure raises an `Error` in the body whose
message carries the reason. Replay uses `ActivityAttemptFailed` only to count attempts. It is
never a step's result.

A running attempt goes on through one reload of a class it runs, because the runtime keeps two
versions of a class. The second reload kills it. Such an attempt is lost, and has not failed:
it runs again from the start with the new code, under the same number, and uses no retry. The
engine takes a kill, or an error from a block that has no code any more, for the work of a
reload if any class was loaded since the attempt began. If the code of the activity's own class
has changed since then, the attempt runs again however often that happens, after a delay of 0,
250, 500, 1000, 2000, 4000 and from then on 8000 ms. Loads of other classes are taken for the
cause at most 20 times for one attempt. After that it has failed.

No timeout applies to an activity unless an option sets one. The number of activities running
at once across all workflows is capped by `#maxConcurrentActivities`; further activities
queue. The executions take turns in that queue: a place that becomes free goes to the next
execution that has an activity waiting, and to the oldest one of that execution. So a workflow
that starts a thousand activities does not make the others wait for all of them. A workflow has no
limit of its own.

#### Several at once

`ctx startActivity: aClass method: aSelector with: args` and `…options:` start an activity and
answer an `ActivityHandle` without waiting. The options are those of `runActivity:`.

```beamtalk
    price := ctx startActivity: Orders method: #price: with: #(order)
    stock := ctx startActivity: Orders method: #stock: with: #(order)
    #{#price => price result, #stock => stock result}
```

- `handle result` parks until the activity has a final outcome, and answers its result or raises,
  as `runActivity:` does. Asked again, it answers or raises the same. `handle result: ms` does the
  same with a deadline, under the rules of §4.5. The activity runs on when the deadline passes.
- `ctx runActivity:…` is `startActivity:…` followed at once by `result`. It writes the same events.
- Each activity has its own attempts, retries, timeouts and heartbeats.
- A handle belongs to the body that got it. It must not be put in a history. If this run has not
  started the activity, `result` raises an `Error`, "This run has not started an activity", with the
  command id, because no outcome could ever come. It records nothing.

An activity is **open** from its `ActivityScheduled` until its final outcome is recorded, or until
it is stopped and its attempt has ended. A final failure is raised only by `result`. It does not
touch the other open activities: they go on, and the body can still ask for their results. If the
body lets the error out, it ends, and they are stopped.

Any other error that a step raises touches no activity either, such as a `WaitTimeoutError`, or the
error of a signal handler (§7) that reaches the body in `result` or `runActivity:`. A body that
catches it cannot stop the activity yet: there is no message for that. The activity runs on, and the
run waits for it. What bounds it is its own `#startToCloseTimeout` and `#maximumAttempts`. Only a
cancel request (§4.8), a body that fails, the close of the parent (§4.7) and a suspension (§6.3) stop
an activity.

**A run closes only once none of its activities is open.** What happens to those that are open when
the body ends depends on how it ends. The same holds for the activities that a cleanup started
after a cancel request; the request itself has stopped the earlier ones (§4.8).

| The body | Its open activities |
|---|---|
| returns, or answers `continueAsNew:` | run on to their final outcome, with their retries. The run closes after the last one. |
| fails | are stopped. One that was asked to stop may still record an outcome, so that the history shows what it did. The others have none. |

Stopping kills an attempt at once, or asks it to stop if it has a `#heartbeatTimeout`, as in §4.8.
The run closes only when the attempts that were asked to stop have ended, so no outcome comes after
the closing event.

A failure that no `result` asked for does not change how the run closes. It is in the history and
is logged. While a run waits for its activities it is `#running`, as while it waits for its
children to begin (§4.7), and a first cancel request still stops them and closes it `cancelled`. An
activity that is retried without limit can therefore keep a run open until it is cancelled. If a
cleanup started it, no cancel request ends it, because a second one is ignored, but `terminate:`
does (§4.8). The same holds for a cleanup that waits for such an activity in `runActivity:`. So an
activity that a cleanup starts should have a `#maximumAttempts`.

### 4.3 Heartbeats

Specified by [BT-6653](https://linear.app/beamtalk/issue/BT-6653). Inside an activity:

- `Activity heartbeat` and `Activity heartbeat: details` tell the engine the attempt is alive
  and optionally store progress details.
- `Activity lastHeartbeatDetails` answers the details stored last by any earlier attempt of
  this activity, or `nil`. An attempt that stores none does not erase them.

Each raises an `ActivityContextError` in any process but the one that runs the activity. With
`#heartbeatTimeout` set, an attempt that does not heartbeat within the interval is killed and
counts as timed out. The last details are recorded (`ActivityHeartbeat`), so they survive a
restart. An `ActivityHeartbeat` is not a step, and a replay reads only its details. If the
workflow was cancelled, the next heartbeat raises `CancellationError` in the activity, and the
step raises only once every activity that was stopped has ended (§4.8). The same error comes if the
body has failed (§4.2). Its message, "The activity was asked to stop", holds for both.

Every heartbeat resets the timeout, but not every one is written to the history. One without
details never is. While an attempt runs, `ActivityHeartbeat` is recorded at most once every 5
seconds, and the last details are recorded when the attempt ends. If the node dies mid-attempt,
the details from up to the last 5 seconds can be lost. These events make the history of a long
activity longer, by up to 12 a minute.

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

1. A signal is recorded when it arrives, and acted on when it is delivered (§5.2). Its handler,
   if one is registered for its name at the moment of delivery, runs exactly once per recorded
   `SignalReceived` that is delivered, at delivery. A signal recorded after the body's last
   step is never delivered (§5.2), and its handler does not run. If an append fails (§9), or
   the execution's process dies before it answers, `signal:` raises `{#outcomeUnknown,
   workflowId}` (§10): the signal may or may not have been recorded. A caller that retries may
   record it twice, and then the handler runs twice.
2. A signal with no handler is kept until a `waitForSignal:` for its name consumes it. Running
   a handler does not consume the signal. Signals that nothing consumes are kept without limit
   until the run closes.
3. A signal sent before the body waits is not lost: it is delivered at the body's next step.
4. A signal for an execution that is closed or suspended raises `{#notRunning, workflowId}` to
   the sender. So does one for a run whose body has ended, while it waits for its activities (§4.2)
   or for its children to begin (§4.7), because nothing can take the signal any more. If a
   continue-as-new follows, the signal is for the next run: the sender waits until that has recorded
   it. If a cancel request, a `terminate:` or the close of the parent then ends the execution
   instead, the sender gets the error at once.
5. `signal:` answers as soon as `SignalReceived` is appended, which is when the signal
   arrives. A body that computes for a long time between steps does not hold the sender.

`timeout:` is milliseconds, or `#infinity` for no deadline. A finite deadline is recorded
when the wait starts, so a replay waits only for the time left. When the deadline passes the
wait raises `WaitTimeoutError` in the body.

A wait with no deadline records nothing. It takes the inputs that wait one at a time, only
until it is satisfied, and leaves the rest to the next step (§5.2).

### 4.6 Queries

A query reads an execution's state without changing it.

```beamtalk
  class registerQueries: ctx :: WorkflowContext -> Nil =>
    ctx setState: #status to: "pending";
      onQuery: "getStatus" do: [:snap | snap status]
```

`registerQueries:` runs before `run:ctx:` each time the body is started, on first run and on
replay alike. `ctx setState: aSymbol to: value` sets a field of the query state; a handler's
argument answers each field by name. Handlers must be pure.

A query is answered by the execution's own process and never waits for the body: while the body
is parked in an activity, a timer or a wait, a query answers at once with the state as of the
body's last `ctx` call. Queries are not recorded. A query that comes before `registerQueries:`
has run is held until then. During the replay after a restart, the state is that of the place
the replay has reached, so a query can answer an older state than before the restart. When a
reload has taken the body's code (§7), queries are held until the new body is as far as the old
one was.

A query on a suspended execution raises `{#notRunning, workflowId}`. A query on a closed execution
answers from the state it closed with, for as long as the engine keeps that execution in memory
(§5.3). It raises `{#queryStateNotAvailable, workflowId}` if there is no such state: the execution
is no longer in memory, or closed before its body began or before the engine last started, or was
cancelled or terminated while it was suspended, or the code of the handler is gone because its class
was reloaded twice since. Answering it would mean replaying closed histories on demand, which the
engine does not do.

### 4.7 Child workflows

`ctx startChildWorkflow: aClass method: #run: with: args` and `…options:` start another execution
and answer a `ChildWorkflowHandle` without waiting. `handle result` parks until the child closes and
answers its result, or raises if it failed, was cancelled or was terminated. For a cancelled child,
the message is "Child workflow failed: Child workflow cancelled", and for a terminated one "Child
workflow failed: Child workflow terminated: " and the reason. `handle result: ms` does the same with
a deadline, under the rules of §4.5. A method other than `#run:`, or an option other than
`#parentClosePolicy`, raises, and records nothing.

The child's workflow id is `"<run token>#<n>"`, where the run token is the parent run's
`runToken` (§4.9) and `n` is the event id of the parent's `ChildWorkflowStarted`. The parent is
named by the child's `parentWorkflowId`, not by its id, so a child id stays short at any depth
of nesting.
Caller-chosen workflow ids are 1 to 200 characters from `[A-Za-z0-9._-]`, and do not start with
`.`. `start:` and the HTTP API both reject any other id with a structured error before anything
is written. Ids are unique regardless of case: `start:` also raises for an id that differs
from an existing one only in case, because macOS and Windows file systems treat the two as
one file name. Such an id cannot contain `/`, `\`, NUL or `..` as a path component, so it always
stays inside `<dataDir>/events/` (§9), and it cannot contain `#`. No caller-chosen id
can equal a child id, and children of different parent runs never share an id. This holds
across a continue-as-new, where event ids restart at 1. The id is recorded in
`ChildWorkflowStarted` and read from there on replay. A child has its own history and its own
process. Its record's
`parentWorkflowId` names the parent.

Starting a child is idempotent by id. The parent appends `ChildWorkflowStarted`, then has the
registry start the child with the recorded type and arguments. The registry does so only if there
is no execution with that id, in memory or on disk. An id has an execution on disk if it has a
history, meaning a file with at least one complete frame, or a marker (§6.3), in
`events/` or in `closed/` (§9). The registry knows all those in `events/` from node start (§6.2)
on, and looks into `closed/` for an id that it does not know. A child that has a
marker is never started or resumed, whatever its history holds. A child that has a history and no
marker is resumed from it, not started again. An existing execution with that id can only be this
run's child, because the id contains the run token. The parent never raises "already running" for
its own child, and never restarts a child that has a history.

**A run closes only once each child in its history has its own first event stored**, so no crash can
lose a child that its parent's history says was started. `startChildWorkflow:` does not wait for
that, but every closing event does: when the body has returned or failed, when the run was
cancelled, is terminated or closes for its own parent, before the swap of a continue-as-new (§4.9),
and when a suspended execution is cancelled or terminated (§6.3). A child that has no execution then
is started first. A child that has closed since, or that was suspended after its first event, for
example because its class cannot be found, has begun and holds up nothing. The parent waits for no
more than its own children's first events, never for their work.

Until then the execution is `#running`. It answers queries, and a cancel request is recorded, or a
`terminate:` or a close of its own parent acted on, and can still change how the run closes. The
body has ended, so §4.5 rule 4 holds for signals. If a child's first event cannot be stored, for
example because the disk is full, nothing is closed. The parent is suspended with that reason
(§6.3), and `resume:` goes on from there.

A child reports its close to its parent by message. That message is lost if the parent's
process is down, so the message is never the only route to the result. When the parent starts a
child, and on every resume (§6.2), it reads the child's execution record. If the record says
the child has closed, the parent delivers the child's closing event as an input, as if the
message had arrived. A child that closes after that read notifies the parent by message,
addressed by the parent's workflow id. The parent accepts a child's closing input only if this
run's history holds a `ChildWorkflowStarted` with that `childWorkflowId` and no closing event
for it yet. It discards any other closing input silently (§5.1): a second one for the same
child, or one from a child of an earlier run or an earlier execution under the same id, such as
an `#abandon`ed child that outlived a continue-as-new.

A child closed by a marker (§6.3) has no closing event in its history. Wherever the parent would
deliver that child's closing event, whether from its message or from its record, the parent builds a
`ChildWorkflowFailed` instead, with the error "Child workflow cancelled", or "Child workflow
terminated: " and the reason. If the marker cannot be read, the reason is "the reason is lost".

`#parentClosePolicy` says what happens to a child still running when its parent closes:

| Policy | Effect |
|---|---|
| `#terminate` (default) | The child is stopped without running cleanup. It closes `terminated` with the reason "Parent workflow terminated" if the parent was terminated. It closes `cancelled` if the parent was cancelled or the child already holds a cancel request, otherwise `failed` with "Parent workflow closed". |
| `#requestCancel` | The child receives a cancel request (§4.8) and runs its cleanup. |
| `#abandon` | The child is left running. |

The parent never writes to a child's history. When it closes, the registry passes that on to
each running `#terminate` or `#requestCancel` child as a message. On a terminate message the
child's own execution process kills its body process, so no cleanup code runs, stops any
activity worker it was waiting for, and appends the child's closing event itself. A child that
has already closed ignores the message. The registry also remembers that the parent run has
closed, for a child whose process is just starting.

That message can be lost too, for example to a crash right after the parent's closing event. So
a child with a `#terminate` or `#requestCancel` policy checks its parent on every resume,
before it replays, so the check runs even for a child that would be suspended (§6.3). The child
compares its parent's record with the run that started it, whose token is the first part of the
child's id. The parent run has closed in two cases: the parent's record is closed, or the
record's `runToken` differs from that token, meaning that run ended in a continue-as-new. In
either case the child acts as if the message had arrived. A closed parent is found in `closed/`
if it is not in memory. If the parent has no execution at all, in neither place, the child
goes on running. The policy is recorded in the child's `WorkflowStarted`.

A suspended child has no process, so it stays suspended when its parent closes. It acts on that
close when it is resumed, or at the next node start. `cancel:` and `terminate:` close it at once
(§6.3).

A child's continue-as-new is not a close as far as its parent is concerned. The child sends its
parent no closing message then. The parent keeps waiting, and receives the outcome of the
child's final run.

### 4.8 Cancellation

`ExduraClient cancel: workflowId` sends a cancel request. It is an input like a signal. When it
is delivered, the step the body is parked in, or is entering, raises `CancellationError`, and
every open activity (§4.2) is stopped. The body may catch the error and run further
steps as cleanup; those are not cancelled. When the body ends, the execution closes
`cancelled`, whatever the body returned. The same holds when the request was recorded but the
body returned before it was delivered. A second cancel request is ignored. `terminate:` ends an
execution without cleanup (see below).

How an activity is stopped depends on its options. Without `#heartbeatTimeout`, the attempt is
killed at once. With it, a running attempt is asked to stop. Its next heartbeat raises
`CancellationError` in the activity, and no longer resets the timeout, so the attempt ends by itself
or is killed within that time. The step raises once every attempt has ended, also if it is a
`sleep:` or waits for something else than an activity, so cleanup never runs beside an activity it
undoes. The outcome of an attempt that was asked to stop is recorded after `CancelRequested`, but
nothing is retried. Inputs that arrive meanwhile are recorded, and wait for the next step. If the
execution's process dies meanwhile, the activities are not run again. `terminate:`, and a
`#terminate` from a parent (§4.7), kill all attempts at once in either case.

The activities are stopped when the request is recorded, even if the body is computing and gets it
only at its next step. The place of `CancelRequested` in the history therefore decides: an activity
that was scheduled before it, and has no final outcome before it, was stopped by it. Its `result`
raises `CancellationError`, also in the cleanup, whatever outcome is recorded later. The `result`
of an activity that was finished before still answers. Activities that the cleanup starts are not
stopped.

```beamtalk
    [ctx runActivity: OrderActivities method: #chargePayment: with: #(order)]
      on: CancellationError
      do: [:e |
        ctx runActivity: OrderActivities method: #releaseInventory: with: #(order)
        e signal
      ]
```

Nothing limits how long a cleanup takes. An activity that it runs should have a `#maximumAttempts`
(§4.2), because one that is retried without limit can keep the execution open for good.

#### Terminating

`ExduraClient terminate: workflowId reason: text` ends an execution at once, without cleanup. It is
for one that does not end by itself: a cleanup that hangs, waits for a signal or computes without
end, or a body that catches `CancellationError` and goes on. No `cancel:` has to come before it.

```beamtalk
client terminate: "order-123" reason: "the payment service is gone"
```

The execution's process kills the body and every attempt, also those with a `#heartbeatTimeout`, and
appends `WorkflowTerminated` with the reason. No body code runs after that, not even an `ensure:`.
What the killed attempts did is unknown, and the history does not say it. The execution closes
`#terminated`, and its record's `error` is the reason. Its children are treated by their
`#parentClosePolicy`, as at any close (§4.7).

- **The answer.** `terminate:` answers once `WorkflowTerminated` is stored, so an answered one
  always holds. If the execution's process dies before that, `terminate:` raises `{#outcomeUnknown,
  workflowId}`. The execution then goes on after a restart, unless the event was stored, and
  `terminate:` can be sent again.
- **Children that have not begun** are waited for first, as at every close (§4.7). The body and the
  attempts are dead by then. If a child cannot be started, the execution is suspended, and
  `terminate:` raises `{#suspended, childId}`, as for a suspended execution (§6.3).
- **During a replay** it ends the replay.
- **After the body has ended**, while the run waits for its activities or children, it replaces the
  outcome that would have been recorded. After `continueAsNew:` there is then no next run. During
  the swap (§9) it waits, and ends the new run.
- **Two at once.** The first one counts. The other, and a `cancel:` that comes after it, raise
  `{#notRunning, workflowId}` once the execution has closed.
- **A suspended execution** is closed without replay (§6.3).

`terminate:` is handled by the execution's process, like every input. A signal handler or a block of
`waitForCondition:` runs in that process too, and one that computes without end holds up
`terminate:` as well.

### 4.9 Continue-as-new

A body that answers `ctx continueAsNew: args` closes the current run and starts a new run of
the same class under the same workflow id, with `args` and an empty history. This is the only
mechanism for bounding history length. Signals recorded but not consumed in the old run are not
carried over. The execution's process goes on with the new run, so a signal, a cancel request, a
`terminate:` or a query that arrives during the swap (§9) goes to the new run.

Each run has a run token, a string that no other run of any execution has: 16 random bytes,
hex-encoded, generated when the run starts, whether by `start:` or by a continue-as-new. It is
recorded in the run's `WorkflowStarted` as `runToken`, and a run reads it from there on replay.
Child workflow ids include it (§4.7).

A continue-as-new closes the old run, so the old run's children that are still running are
handled under their `#parentClosePolicy` exactly as at any other close (§4.7). A `#terminate`
child fails with "Parent workflow closed". An `#abandon`ed child keeps running, and the new run
gets no result from it. The old run closes, and its history is swapped, only once they have all
begun (§4.7), and once the old run's open activities have ended (§4.2). The new run has no handle
to them.

### 4.10 Versioning

A version point lets changed code keep replaying histories written by the old code.

```beamtalk
    v := ctx version: "payment-flow" defaultVersion: 2 maxVersion: 2
    v < 2
      ifTrue: [ctx runActivity: Payments method: #chargeV1: with: #(order)]
      ifFalse: [ctx runActivity: Payments method: #chargeV2: with: #(order)]
```

- At the end of the history (a new step), it records `VersionMarker` with `defaultVersion` and
  answers it. `defaultVersion` must be at least 1 and at most `maxVersion`. A call with any
  other value raises, and records nothing. `0` is reserved for "this history predates the
  version point".
- On replay, if the next command in the history is the marker for this name, it answers the
  recorded version. A recorded version above `maxVersion` is a `NonDeterminismError`, which
  suspends the execution (§6.3): the history was written by newer code.
- On replay, if the next command in the history is anything else, the history predates this
  version point. It answers `0` and records nothing.

A version point delivers no inputs (§5.2). Signals and cancel requests that wait are left to
the next step.

A wait with no deadline leaves no event. So if the old code passed the place of a new version
point, and after it only such waits, the history does not show it. The point then counts as a
new step, and records `defaultVersion`.

A version point may be removed from the code only when no history that contains its marker
will be replayed again.

### 4.11 Time and randomness

`ctx now` answers the current time in milliseconds. `ctx random` answers a `Float` in
`[0, 1)`. Each call records the value it answered and answers the recorded value on replay.

## 5. History

### 5.1 Events

An event has `eventId` (1-based position in its history), `eventType`, `timestamp`
(milliseconds since the epoch) and `payload`. The ids of a history are exactly 1, 2, 3 and so
on. An id that is repeated, missing or out of order is damage (§9). The engine writes exactly
these types:

| Event | Payload | Written when |
|---|---|---|
| `WorkflowStarted` | `workflowId`, `workflowType`, `args`, `runToken`, `parentWorkflowId`, `parentClosePolicy` | an execution or a new run starts |
| `WorkflowCompleted` | `result` | the body returns |
| `WorkflowFailed` | `error` | an error leaves the body, or a `#terminate` child's parent closed |
| `WorkflowCancelled` | `workflowId` | the body ends after a cancel request, a suspended execution is cancelled (§6.3), or the parent of a `#terminate` child closes (§4.7) |
| `WorkflowTerminated` | `reason` | an execution is terminated (§4.8, §6.3), or the parent of a `#terminate` child is terminated (§4.7) |
| `WorkflowContinuedAsNew` | `args` | the body answers `continueAsNew:` |
| `ActivityScheduled` | `activityClass`, `selector`, `args`, `options` | `runActivity:…`, `startActivity:…` |
| `ActivityCompleted` | `commandId`, `result` | the activity succeeds |
| `ActivityFailed` | `commandId`, `error` | the last attempt fails |
| `ActivityTimedOut` | `commandId`, `reason` | the last attempt times out; `reason` is `#timeout` for the time limit or `#heartbeatTimeout` for a missed heartbeat |
| `ActivityAttemptFailed` | `commandId`, `attempt`, `error` | an attempt fails and will be retried (§4.2) |
| `ActivityHeartbeat` | `commandId`, `details` | heartbeat details are stored, at most once every 5 seconds per attempt and when it ends (§4.3) |
| `TimerStarted` | `duration`, `fireAt` | `sleep:` |
| `TimerFired` | `commandId`, `duration` | the timer fires |
| `WaitStarted` | `kind`, `name`, `deadline` | a wait with a finite deadline starts; for `handle result: ms` of an activity, `kind` is `#activity` and `name` its `commandId` |
| `WaitTimedOut` | `commandId` | that deadline passes first |
| `SignalReceived` | `signalName`, `payload` | a signal arrives |
| `CancelRequested` | none | a cancel request arrives, or a suspended execution is cancelled (§6.3) |
| `ChildWorkflowStarted` | `childWorkflowId`, `workflowType`, `args`, `parentClosePolicy` | `startChildWorkflow:…` |
| `ChildWorkflowCompleted` | `childWorkflowId`, `result` | the child completes |
| `ChildWorkflowFailed` | `childWorkflowId`, `error` | the child fails, is cancelled or is terminated |
| `VersionMarker` | `name`, `version` | a version point records (§4.10) |
| `ValueRecorded` | `kind` (`#now` or `#random`), `value` | `ctx now`, `ctx random` |

`commandId` is the `eventId` of the event that started the step or the activity. It ties a result
to its command when other events lie between them. The events of activities that run at once lie
between each other, in the order in which the execution's process recorded them.

A history ends with exactly one closing event: `WorkflowCompleted`, `WorkflowFailed`,
`WorkflowCancelled`, `WorkflowTerminated` or `WorkflowContinuedAsNew`. It is appended only once
every child in the history has begun (§4.7) and no activity is open (§4.2). Nothing is appended
after it, and an event that follows it is damage (§9). An input that reaches an execution's process
after the closing event is not recorded, unless that event is a `WorkflowContinuedAsNew`, whose next
run gets it (§4.9):

- a signal, a cancel request or a `terminate:`, whose sender is waiting for an answer, is answered
  with the same structured "not running" error as §4.5 rule 4, so the sender never hangs and is
  never told the input was recorded;
- an input with no one waiting for it, such as a late activity result, a child's closing
  message or a terminate message, is discarded silently. So is a child's closing message
  that reaches a run whose history has no `ChildWorkflowStarted` for that child (§4.7), even
  while the run is open.

### 5.2 Who writes, and when

Each execution has one process that owns its history. **It is the only writer.** No other
process appends to that history. The registry repairs histories at node start, before any of
these processes runs (§6.2).

An input reaches that process as a message. The process **records** it when it arrives, by
appending the input's event, and then answers its sender. The final outcome of an activity is an
input too, and so is a child's closing. It **delivers** it, meaning it acts
on it (runs a signal handler, raises a cancellation, answers a parked step), at one of two
moments only:

- at once, if the body is parked in a wait;
- otherwise as the first thing the body's next step does, before that step's own event.

Three steps differ. A version point delivers nothing (§4.10). A wait with no deadline, such as
`handle result`, has no event of its own to mark its place, so it delivers the inputs that wait
one at a time, and only until it is satisfied. A step that waits for activities to stop (§4.8)
delivers nothing more.
What they leave is delivered by the next step.

Inputs are recorded and delivered in arrival order. An input recorded while the body is
computing therefore always lies before the event of the body's next step. That is exactly
where replay delivers it (§6.1). Calls that are not steps (`getVar:`, `setVar:to:`,
`setState:to:`, `onSignal:do:`, `onQuery:do:`) never deliver anything.

The consequence is the property replay depends on: **the order of events in a history is the
order in which the body could observe them.** Between two steps the body sees a fixed set of
variables, because no signal handler runs there. If the body returns before an input it
recorded is delivered, that input is never acted on, live or on replay. The one exception is a
`CancelRequested`: an execution whose history holds one closes `cancelled` (§4.8), unless it is
terminated.

### 5.3 Execution records

Each execution has a record: `workflowId`, `workflowType`, `args`, `runToken`, `status` (`#running`,
`#completed`, `#failed`, `#cancelled`, `#terminated`), `suspended` (the reason, or `nil`; §6.3),
`delayed` (why an open activity cannot start, or `nil`; §4.2), `result`, `error`,
`parentWorkflowId`, `parentClosePolicy`, `startedAt`, `closedAt`. Records are held in memory only.
They are a view of the histories, never a second store. There is one exception to "memory only": the
`.cancelled` or `.terminated` marker (§6.3). It closes an execution whose history cannot be appended
to, and a record built for that execution has the marker's status. No separate record store is
written.

**Open executions, suspended ones included, are always in memory.** At node start the event
store reads every history in `events/` and builds its record. The registry owns the table of
records. It restarts only with the whole engine (§7), and then builds the table again in the
same way. While a node runs, an execution's process updates its record after each append that
changes it. A restarted execution process first rebuilds its own record from its history. That
covers a process that crashed between appending its closing event and updating the record. If
the history is closed, the restarted process reports that, which answers any waiting result
handles, tells the run's children (§4.7), and stops.

**Closed executions are read when somebody asks.** Once an execution has closed, its files move to
`closed/` (§9). The registry keeps the 1,000 executions that closed last in memory, with their query
state (§4.6), and drops older ones. It drops none whose files have not moved yet, or moved less than
2 seconds ago (§9). For an id that it does not know, `getExecution:`, `handle result`, `signal:`,
`cancel:`, `terminate:`, `resume:`, `query:`, the HTTP routes, and a parent or child that needs the
record (§4.7) look into `closed/`, read that one history or marker, and build the record from it.
The caller's process does the reading, not the registry, so a long history holds up nobody else. The
answer is the one that memory would have given, except for `query:`, which raises
`{#queryStateNotAvailable, workflowId}`.

The cost of a start, and the memory that the engine uses, therefore depend on the number of
open executions, and not on how many have ever run. Nothing deletes a closed history, so the
disk use still grows.

## 6. Replay

### 6.1 Procedure

The process takes over the history (§9), runs `registerQueries:`, then runs the body from the
top with a cursor at event 1. For each step the body takes:

1. Events between the cursor and the step's own event that are inputs are delivered again in
   order, without being appended: signal handlers run, a `CancelRequested` raises. A wait with
   no deadline takes only those it took before (§5.2).
2. A command is matched against the next command event in the history (§6.3).
3. If the step's result event is in the history, the cursor moves to it, delivering inputs on
   the way, and the step answers the recorded result or raises the recorded failure. The
   outcome of an activity that a `CancelRequested` stopped is passed over (§4.8).
   Activities may have ended in any order. The body cannot see that order: `result` answers for
   its own activity only, and an outcome that is delivered earlier is kept until it is asked for.
4. If the history ends first, replay is over. The execution is live and the step continues
   from what was recorded (§6.2).

Replay appends nothing. Replaying a closed history leaves it unchanged. A body that loses its
code to a reload is replayed in the same way, in the process that is running (§7).

### 6.2 Resuming a step that was in flight

The step in flight is the one whose command event is the last in the history with no result
event. Activities are resumed apart from it, below. Input events recorded after it, such as a
`SignalReceived` that arrived while a timer ran, do not change which row applies. They are
delivered again, in order, as the step resumes. If one of them is `CancelRequested`, the step raises `CancellationError`
instead of resuming, as it would have live.

| The step in flight is | On resume |
|---|---|
| `TimerStarted` | the timer is armed for `fireAt`, or fires at once if that has passed |
| `WaitStarted` | the wait continues until `deadline` |
| none, `ChildWorkflowStarted` or `ActivityScheduled` (starting one does not wait) | the body runs on; if it is in a wait with no deadline, such as `handle result`, the wait continues |

**Each open activity is dispatched again on its own**, as attempt `k + 1`, where `k` is the number
of its `ActivityAttemptFailed` events; the policy's `#maximumAttempts` still applies. They are
dispatched in the order of their `ActivityScheduled`, all at the same moment: when the replay is
over, because the body waits for something that the history does not have, takes a step that is new,
or returns. Not earlier, so that a body which does not match its history (§6.3), or which only
fails again, has started nothing. One that a `CancelRequested` in the history stopped is not
dispatched.

Children are reconciled apart from the step in flight. `startChildWorkflow:` does not wait, so
a body can have several children outstanding and be parked on something else. On every resume,
before the body is answered, the parent reconciles each `ChildWorkflowStarted` in its history
that has no `ChildWorkflowCompleted` or `ChildWorkflowFailed` (§4.7). If the child has no
execution (§4.7), the parent starts it with the recorded id, type and arguments. If the child
has closed, the parent delivers its closing event as an input. Otherwise the parent waits for
the child's message, and the child resumes from its own history.

Node start runs in this order. First, the staging files that a crash left are deleted (§9). Second,
every history file in `events/` is read whole, one after another, and its record is built (§5.3).
`closed/` is not read or listed. On the way, a torn tail is removed (§9), and a file left with no
complete frame is deleted. A closed history that is still in `events/` is fsynced, and moves to
`closed/` once the engine answers requests (§9). A history whose last event is
`WorkflowContinuedAsNew` is a continue-as-new whose swap (§9) did not finish. The engine finishes
it, starting the new run from the event's `args` with a fresh run token. An execution that has a
marker (§6.3) gets its record from that, and its history is left alone. Third, every
execution whose history has no closing event is resumed this way
([BT-6647](https://linear.app/beamtalk/issue/BT-6647)). Requests wait until the records are built.
Because all swaps are finished before anything is resumed, a child that checks its parent at resume
(§4.7) always sees the parent's current run token, and a parent run that ended in a continue-as-new
is seen as closed. A parent or child that has already moved is read from `closed/`. An execution
whose class cannot be found, or whose history cannot be read, is suspended (§6.3) and reported by
workflow id. It is never dropped or closed silently.

### 6.3 Matching

A replayed command matches a recorded one when the event type is the one that command
writes and the identity fields agree:

| Command | Must agree |
|---|---|
| `runActivity:…`, `startActivity:…` | `activityClass`, `selector` |
| `sleep:` | nothing further |
| `startChildWorkflow:…` | `workflowType` |
| `version:…` | `name` (a different event means "no marker", §4.10) |
| `now`, `random` | `kind` |
| a wait with a deadline | `kind`, `name` |

Starts are matched in the order in which the body made them. A body that waits takes no further
command, so a command event that lies between a wait and what satisfies it is a mismatch. It means
that the recorded code went on where this code waits.

Arguments are not compared, so a change that only reorders calls to the same activity is
not detected (§3). A mismatch, or a body that ends while unconsumed command events remain, is
detected by the execution process, not raised in the body. The execution process stops the
body process at once, so body code never sees the error and a catch-all `on: Error do:` cannot
swallow it. The engine reports a `NonDeterminismError` naming the workflow id, the event id,
what was recorded and what the code asked for.

`NonDeterminismError` does not fail the workflow. It **suspends** the execution. Its processes
stop, nothing is appended, and the error is logged. The execution stays `#running` with its
record's `suspended` set to the reason, so `list:` shows it. Suspension is for problems in the
code or the deployment that a fix can cure, so the history is kept intact for the fixed code to
replay. The same applies to a workflow class that cannot be found, a history that cannot be
read, a file operation that fails (§9), an execution process that keeps crashing, and a body
that keeps losing its code (§7). A suspended execution is replayed again by `client resume:
workflowId`, after the code is rolled back or fixed, or at the next node start. `resume:`
answers once the process is started, and the replay may suspend the execution again. On an
execution that is not suspended it raises `{#notSuspended, workflowId}`. Of two concurrent
`resume:` calls, one resumes and the other gets that error. Signals to a suspended execution,
and queries of it, raise `{#notRunning, workflowId}`. A parent waiting on a suspended child
keeps waiting, and so does `handle result`.

`cancel:` and `terminate:` on a suspended execution close it without replay. For `cancel:`, the
engine appends `CancelRequested`, unless the history has one, and `WorkflowCancelled`. For
`terminate:`, it appends only `WorkflowTerminated`, also if the history has a `CancelRequested`. The
rest of this section holds for both, and says `cancel:`. The engine then applies the close policy to
the execution's running children (§4.7). That is how an execution whose class is gone for good, or
whose history stays unreadable, is ended. A child that the history has a `ChildWorkflowStarted` for,
but that has no execution, is started before that, as on a resume (§4.7). If it cannot be, nothing
is closed: `cancel:` raises `{#suspended, childId}`, and the execution stays suspended and can be
cancelled again. If the history is damaged or missing, nothing can be appended to it, so the close
is recorded in a marker file beside it, `<name>.cancelled` or `<name>.terminated`. Such a history
does not tell which children there should be, so none is started then. If a file operation fails
while the history is taken over (§9), as on a full disk, nothing is written. `cancel:` then raises
`{#io, path, posix}`, and the execution stays suspended and can be cancelled again once the cause is
fixed. If the file can never be opened or read again, an operator moves it out of `events/` and then
calls `cancel:`, because the history now counts as missing. Both happen while the engine runs: after
a node start, an id with no file has no execution. The marker's record then has only what the engine
knew. No `resume:` of the execution should be under way meanwhile. A process that one has started
may run the open activities again. It finds the file gone at its next append (§9), and acknowledges
nothing after that; an append that was already under way is in the moved file. A `cancel:` that
reaches such a process raises `{#outcomeUnknown, workflowId}`, and the next one writes the marker.

A `cancel:` that arrives while an execution is replayed, as after `resume:`, is recorded, and
the workflow handles it once the replay is done. If the replay suspends the execution instead,
the engine closes it like any suspended one. If a file operation fails then, the execution
stays suspended, and the request holds for the replay after the next `resume:`. If the engine
dies between the answer to `cancel:` and that close, the execution can be suspended after the
restart with the request in its history. Another `cancel:` then closes it. A `terminate:` that
arrives during a replay ends it (§4.8). If the replay suspends the execution first, the execution is
closed like any suspended one.

The marker holds the execution's record as it stood at `cancel:`. That is every field the engine
knew, which may be only the workflow id. It always includes `workflowId`, and it includes
`workflowType`, `args`, `runToken`, `parentWorkflowId`, `parentClosePolicy` and `startedAt` when
they could be read from the history's first frame. Fields that could not be read are `nil`. The
record in a `.terminated` marker has the reason as its `error`. The marker is written to a temporary
file, fsynced, renamed, and followed by a directory fsync. It is written once and never changed. If
it cannot be written, `cancel:` raises `{#outcomeUnknown, workflowId}` and the execution stays
suspended. If the process that writes it is killed, the marker may still appear after that error,
and it counts. At node start, an execution with that marker is `#cancelled` or `#terminated`, by the
marker's name, with its record taken from the marker. If such a late marker leaves an execution with
both, `.terminated` counts. It is neither resumed nor suspended. The marker wins over the history,
even if the history later becomes readable again. The marker and what is left of the history move to
`closed/` like the files of any closed execution (§9). To bring such an execution back, an operator
moves its history back to `events/<name>.etf` and deletes the marker while the node is down.

Once the marker is durable, the engine sends the close-policy messages to the execution's running
children, which it finds by their `parentWorkflowId`. If the execution's own `parentWorkflowId` is
known, it also sends the parent the closing message (§4.7). These messages can be lost, so recovery
does not depend on them, and they are not sent again. A child checks its parent at every resume
(§4.7) and sees a `#cancelled` or `#terminated` record. A parent reads the child's record when it
reconciles. An execution that learns of a close in both ways acts on it once: a closed child ignores
a terminate message, a second cancel request is ignored, and a parent discards a second closing
input. If `parentWorkflowId` is `nil`, the parent learns of the close only when it reconciles.

## 7. Runtime structure

- **One process per execution**, under a dynamic supervisor. It owns the history, the cursor,
  the variables, the query state, the pending inputs and the cancel state. It opens and
  appends to its own history file through the event store's functions. The event store is a
  library, not a shared process, so one execution's appends never queue behind another's.
- **User code never crashes the execution process.** A signal handler or a `waitForCondition:`
  block that raises makes the step where it was delivered raise that error in the body, which
  may catch it. A query handler that raises makes that query raise `{#queryFailed, workflowId,
  name}`.
- **The body runs in a second process** linked to it. A step is a call to the execution
  process; a step that must wait is parked and answered when its result is delivered. That
  call is made with an infinite timeout, and the execution process answers it later with a
  deferred reply. A client's `handle result` waits the same way.
- **Activity workers** are supervised processes that report an outcome by message. A pool
  admits at most `#maxConcurrentActivities` at once. A worker is linked to the execution
  process that dispatched it, so when that process dies its workers die with it. A worker may
  trap exits and live on. So before the execution goes on in another process, or is suspended
  for its crashes, that process has the pool kill what is left, and waits until it is dead. No
  attempt ever runs beside a later one or a later step, except as told below. Each dispatch
  also carries a token that is unique to that dispatch, and the worker's outcome carries it
  back. The execution process accepts an outcome only if its token matches the current dispatch
  of one of its open activities, and discards any other outcome. A stale attempt therefore never
  completes an activity, not even one with the same `commandId`. Killing "what is left" means the
  attempts of all its open activities, and the process waits for all of them.
- **Timers, deadlines and retry backoff** are messages scheduled for a later time. Times such
  as `fireAt` and `deadline` are wall-clock milliseconds. A delay longer than the runtime's
  limit for one scheduled message (2³²−1 ms, about 49.7 days) is scheduled in parts.
- **A registry** maps workflow ids to execution processes. It starts executions, lists them
  and routes signals, queries, cancel requests and `terminate:`. It never waits on an execution.
- **The event store** holds the functions that append and read histories and execution records
  (§9).

Nothing polls: no wait, timer, backoff or result handle is implemented by sleeping in a loop. The
one exception is an open that finds no room for another file (§9), as nothing tells when there is.

The engine is one supervision tree with seven parts. In the order of their start, they are the
lock on the data directory (§9), the mover of closed histories (§9), the supervisor of the
activity workers, the pool, the supervisor of the execution processes, the registry, and a stopper. They stop in the reverse
order. The stopper does nothing but stop the executions first, while the registry and the pool
still answer. If one of the seven crashes, all stop and start again, and the executions are
resumed as at node start. This costs as much as a node start: the engine reads the histories of
the open executions, and none of a closed one that has moved. An execution loses nothing by
that. It is not a crash of the execution, and an activity that dies with its supervisor has not
failed: it runs again under the same number.

When an activity's process dies, the execution therefore asks the supervisor of the activity
workers for a sign of life before it records anything. One that shuts down gives none, however
long its last activity takes to stop. The execution does not wait for the answer. It goes on
answering queries and recording inputs, and the dead attempt can no longer time out.

When the engine stops, the pool stops the supervisor of the activity workers and waits for it. A
worker that traps exits has 5 seconds, and is killed then. If that supervisor is killed itself, at
any time, it cannot stop such a worker, and the pool kills it before the engine starts again. If
the pool is killed at almost the same moment, nobody does, and such an activity may run at the same
time as its next attempt.

If the supervisor of the whole tree is killed, its parts live on for a moment. A new engine
with the same name waits up to 10 seconds for them to end. If a living engine has the name, the
new one fails at once.

An error raised by the body and not caught fails the workflow. Whatever else goes wrong after
an append never reaches the workflow. The execution's process ends instead, since its event is
on disk and must not be undone in memory, and the next process replays. A process that finds no
registry or no pool just stops, because the engine is about to start again.

A crash of the execution process is a restart: the supervisor starts it again and it replays. A
body process that dies without a report counts as one. An execution whose process crashes three
times within a minute is suspended (§6.3) instead of being restarted again, so one broken
execution never uses up the dynamic supervisor's restart intensity and takes the others down. A
crash is not counted if a class was loaded since the process started, because the reload may
have caused it, or cured it. At most 20 crashes a minute are left out in that way.

A reload is not a crash. The runtime keeps two versions of a class, so a body and its handlers
go on with the code they started with through one reload. The second reload kills the body, and
takes the code of its signal handlers, wait conditions and query handlers. The execution
process then stays, and replays the history in place with the current code, which also
registers the handlers again. The open activities go on, and inputs, their outcomes among them, are
recorded meanwhile. A body that is lost while it waits in a step is replaced however often that
happens. One that is lost while it computes is replaced at most 20 times within a minute, and
then the execution is suspended. If the current code does not match the history, the execution
is suspended as after a restart.

No two living processes run one execution: the registry admits a new process only when the last
one is dead. There is one exception. If the registry and the supervisor of the executions are
killed at almost the same moment, nobody stops the old processes. An old one finds at its next
append that its history has a new file (§9), appends nothing, and dies. Only a
marker that it writes still counts (§6.3). Its activity may have run at the same time as the
new one's.

## 8. Client API

```beamtalk
client := ExduraClient connect: #{#dataDir => "data", #maxConcurrentActivities => 10}

handle := client
  start: OrderWorkflow
  id: "order-123"
  args: #(#{#itemId => "SKU-42"})

handle result            // parks until the workflow closes
handle result: 30000     // the same, with a deadline in milliseconds

client signal: "order-123" name: "approve" payload: #{#approver => "alice"}
client query: "order-123" name: "getStatus"
client cancel: "order-123"
client terminate: "order-123" reason: "the cleanup hangs"   // at once, without cleanup (§4.8)
client resume: "order-123"     // replay a suspended execution (§6.3)
client list: #{#status => #running, #workflowType => "OrderWorkflow"}
client statusCounts            // => #{#running => 3, #suspended => 1, #completed => 120, ...}
client getExecution: "order-123"
client destroy
```

- `connect:` boots the supervision tree. It raises `{#directoryInUse, dataDir, holder}` if
  another engine uses the data directory (§9). Keys: `#dataDir`, `#maxConcurrentActivities`,
  `#http` (a dictionary with `#port` and `#workflows`, the classes the HTTP API may start).
- `start:…` answers a `WorkflowHandle`. It raises a structured error for an id that already
  has an execution, running or closed, and for an id outside the allowed set (§4.7). An id is
  never reused, so every history is kept and a closed execution's file is never replaced. To
  run the same work again, choose a new id.
- `handle result` answers the result, or raises if the workflow failed, was cancelled or was
  terminated. For a terminated one the message is "Workflow terminated: " and the reason.
  After a continue-as-new it follows the workflow id to the new run and answers that run's
  outcome. A handle names only a workflow id, so it still works after a node restart.
  While the workflow is suspended (§6.3), it keeps waiting, because the workflow can still
  complete after a `resume:`. So a service should give a deadline and look at `list:` for records
  with `suspended` set. If the workflow is suspended when the deadline passes, the
  `WaitTimeoutError` says why, and its `reason` is `{#suspended, workflowId, why}`. It is nil for a
  workflow that is only slow.
- `terminate:reason:` answers `nil` once the workflow has closed `#terminated` (§4.8). The reason is
  a String. Anything else raises an `Error`, and nothing is done.
- `list:` filters on `#status` and `#workflowType`; both are optional. The records come in the
  order of their ids, compared without regard to case. `#limit` is the most records to answer,
  and `#after` is an id: the answer begins with the next one. Without `#limit` it answers all.
  `#status => #running` is answered from memory. Otherwise the caller's process first asks the
  registry for the executions in memory, then lists the names in `closed/`, and leaves out those
  that the registry answered. So an execution that closes meanwhile is answered once. Then it
  reads closed histories in the order of their ids until it has `#limit` records. With
  `#workflowType`, it also reads those of other types on the way, so a page of a rare type can
  read every closed history.
- `statusCounts` answers a dictionary with the number of executions that are `#running`,
  `#suspended` (which are also counted as `#running`), `#completed`, `#failed`, `#cancelled` and
  `#terminated`. It counts each id once. The registry answers the open executions, and the closed
  ones that have not moved yet. The caller's process then lists the names in `closed/`, takes all
  files of one `<key>` as one execution with that folder's status, and leaves out the ids that the
  registry answered, compared in lower case. It reads no file.

The HTTP API, when `#http` is given, exposes the same operations as JSON:

```
POST   /api/v1/workflows                    start
GET    /api/v1/workflows                    list (?status=, ?workflowType=, ?limit=, ?after=)
GET    /api/v1/workflows/:id                status
GET    /api/v1/workflows/:id/history        event history
POST   /api/v1/workflows/:id/signal/:name   signal; the body is the payload
GET    /api/v1/workflows/:id/query/:name    query
POST   /api/v1/workflows/:id/cancel         cancel
POST   /api/v1/workflows/:id/terminate      terminate; the body is {"reason": "..."}
POST   /api/v1/workflows/:id/resume         resume a suspended execution
```

`:id` is percent-encoded. A child id contains `#`, which a URL would otherwise read as the
start of a fragment, so it is sent as `%23`.

`cancel` answers `{"status": "cancelRequested"}`, because the workflow's cleanup may still run
(§4.8). `terminate` answers `{"status": "terminated"}`, because the workflow has closed.

The list route answers at most 100 executions unless `?limit=`, from 1 to 1,000, says otherwise.
If there are more, the answer has `next`, the value for `?after=` with the same filters. An answer
without `next` is the last page. A page with a `next` may have fewer executions than the limit.
`next` is opaque: it is not an id, and its form may change. The route reads at most 1,000 closed
histories for one page. If it has read so many, it answers what it has found, which may be nothing,
with a `next` that goes on after the last history it read.

Executions may start, close and change between two pages. One that exists and matches the filters
during the whole walk is answered exactly once. Any other is answered once or not at all. Each page
goes on after the last id of the one before, so only new executions with later ids can make a walk
longer.

An execution has the fields `workflowId`, `workflowType`, `status`, `result`, `error`,
`suspended`, `delayed`, `parentWorkflowId`, `startedAt` and `closedAt`, with times in
milliseconds. A value that JSON cannot represent, such as a tuple, is written as its
`printString`.

An error is `{"error": "..."}` with one of these codes. The reasons are those of §10.

| Code | For |
|---|---|
| 400 | a body, path, workflow id, `?status=`, `?limit=` or `?after=` that is not valid |
| 404 | `unknownExecution`, `unknownQuery` |
| 409 | `executionExists`, `notRunning`, `notSuspended`, `suspended`, `queryStateNotAvailable` |
| 503 | `engineNotRunning`, `processLimit`, `fileLimit`. The request did nothing |
| 500 | every other reason, `damaged` and `outcomeUnknown` included, the latter because clients retry a 503 by themselves and could record a signal twice |

An unexpected error is a 500 that says only "internal error". Its message is in the log.

## 9. Persistence

- One append-only file per execution, `<dataDir>/events/<name>.etf`, holding its events in
  order. The file starts with a header of 21 bytes: `EXDU`, a token of 16 random bytes that no
  other file has, and a claim byte, which is 0. Each event then is one frame, made of a 12-byte
  header and then the ETF bytes. The frame's header holds a 4-byte length of the ETF bytes, a
  4-byte CRC32 of that length, and a 4-byte CRC32 of the ETF bytes. All three fields are
  big-endian. A file without the 21 bytes is damaged (see below).
- `<name>` is the workflow id. Caller-chosen ids are at most 200 ASCII characters, and child ids are
  at most about 45, so every name stays under the 255-byte file name limit, even with the longest
  ending of a staging file added. A `.cancelled` or `.terminated` marker (§6.3) is the only status
  that an execution keeps on disk outside its history.
- **Closed executions** have a folder of their own. Their files are at
  `<dataDir>/closed/<status>/<xx>/<key>.etf`, where `<status>` is `completed`, `failed`, `cancelled`
  or `terminated`, `<key>` is the workflow id in lower case, and `<xx>` is the first two hexadecimal
  digits of the SHA-256 of `<key>`, which spreads the files over 256 folders. The bytes of a file
  are those that it had in `events/`. The id as the caller wrote it is in the `WorkflowStarted`
  event. A marker and an `.etf.torn` file move with their history and keep their endings. So the
  place of a file says that the execution is closed and how, nothing has to be read to know it, and
  a few lookups by name tell whether an id is taken, in any spelling.
- **All folders under `closed/` exist before anything moves.** The engine creates `closed/`, the
  four status folders and the 256 in each of them before it writes `FORMAT`, and fsyncs each folder
  that got new entries, `<dataDir>` included. If that is cut short, there is no `FORMAT` yet, and the
  next start does all of it again. So a move never creates a folder. If one is missing later, the
  move fails. If `closed/` itself is missing, `connect:` raises `{#io, path, #enoent}`, because the ids
  of what was in it would otherwise be free. So a backup has to keep empty folders. `events/` and
  `closed/` must be on one file system. If they are not, `connect:` raises `{#io, path, #exdev}`.
- **The move** happens after the closing event is acknowledged and fsynced, and the close is reported.
  It holds up no request, and no caller waits for it. It has these steps:
  1. Each file is linked into its new folder. If the name is there already, from a move that was cut
     short, it stays as it is, because the events of a closed history never change.
  2. The new folder is fsynced, also when every name was there already.
  3. The names in `events/` are deleted: `.etf.torn` first, then `.etf`. If there is a
     marker, `events/` is then fsynced, and the marker is deleted last.

  Until step 2 is done, everything is still in `events/`, so no crash and no power loss leaves an
  execution in neither place. The last deletions are not fsynced. If they are lost, the files are in
  both places, and the next node start finds the close and moves them again. The fsync before the
  marker's deletion is needed, because a history that came back without its marker would look open.
  An `.etf.torn` that came back alone is deleted at node start, if `closed/` has it.
- **Who moves.** The registry has a move made for every close that it learns of while the files are in
  `events/`: from the execution's process, from the close of a suspended execution, or from the
  histories read at node start. A part of the engine of its own does the moves (§7), up to 16
  executions at a time, so that their fsyncs share the disk. The registry drops a record from memory
  only after it has heard that the files have moved. If a move fails, as on a full disk, that is
  logged, and the execution stays closed, in memory and in `events/`. The registry tries again after a
  minute, and node start does too. While moves fail, memory grows with every close.
- **Who looks where.** A reader looks into `events/` first and then into `closed/`. Files move only
  in that direction, and have both names for a moment, so it cannot miss one. A process that is
  started for an execution that has closed, because its predecessor died after that, takes nothing
  over and writes nothing: it reports the close and stops. A continue-as-new is no close: the history
  stays in `events/`, and only that of the last run moves.
- **Whether an id is used.** The registry serves all executions, so a start must not make it wait
  for the disk: one slow lookup would hold up everybody. The process that asks for the start looks
  into `closed/` instead: a client's caller, or the parent of a child. It looks first, and tells the
  registry when it did, by the monotonic clock. The registry then checks its memory. If
  the look was less than 2 seconds ago, an execution whose files have moved since is still there. If
  it is older, or older than the registry itself, the registry looks into `closed/` too. So an id is
  never used twice, however slow the caller is.
- **Damage in `closed/`** is found when the history is read, not at node start. The execution is
  closed all the same, and is never suspended. A request for its record or result raises
  `{#damaged, workflowId, offset}`, and `list:` answers a record with the id, the status from
  the folder, and the damage as `error`. If the first event cannot be read, the id is `<key>`. A
  parent that needs the result of such a child is suspended (§6.3). A child whose parent is
  damaged needs only the folder, which says how the parent closed.
- **Failure model.** An append is written and fsynced before the call that caused it answers.
  Each input is appended, with its own fsync, when it arrives (§5.2). Events that one message
  produces together share one write and one fsync. Creating or renaming a file is followed by
  an fsync of `events/`. That covers a crash of the BEAM, a crash of the OS, and power loss on
  storage that honours fsync. The cost is about one fsync per step, so a body that runs many
  cheap steps, such as many `ctx now` calls, is bound by the disk's fsync rate. The fsyncs come
  from Erlang FFI. Windows has none for a directory.
- **Take-over.** A process that is killed inside a write is dead at once, but the write goes
  on, and can reach the file later. So before a process appends to a history, it gives that a
  new file. It sets the claim byte of the old file to 1, reads the file, writes the complete
  frames under a new token to a staging file, fsyncs that and renames it over the old one.
  Apart from the claim byte, nothing is changed or cut in place. A late write goes to the old
  file, and was never acknowledged. The cost is that each start of an execution's process reads
  and writes its whole history, and for a moment needs as much free space again.
- **Ownership.** A process remembers the token and the size of its file. It compares them, and
  the claim byte, before each write, and again after the fsync, before it acknowledges
  anything. If they differ, the append fails with `{#io, path, #estale}`, and the process dies
  without suspending the execution; a sender that waits gets "outcome unknown". So every
  acknowledged event is in the new file. If the old process has put the file of a next run in
  place meanwhile, the take-over starts again with that. One window is accepted: a file that
  appears between the last look and the rename, two system calls apart, is replaced with what
  it holds.
- **Staging files.** A new file is written as `<name>.etf.<n>.new`, `<name>.cancelled.<n>.new`,
  `<name>.terminated.<n>.new` or `<name>.etf.torn.<n>.new` in the directory `events/staging/`, and
  then renamed into `events/`. `<n>` differs each time, so a late write of a dead process never
  touches the staging file of another. Only `events/` is fsynced after the rename: a staging file
  that a power loss brings back is one that a crash left. `events/staging/` is inside `events/` so
  that both are on one file system, without which there is no atomic rename. A rename or delete that
  a dead process asked for is waited for first. Node start deletes all staging files that are left.
  The process that follows one that died deletes those of its own execution. Both list only
  `events/staging/`, so that takes no longer with many histories.
- **Permissions.** New files can be read and written by their owner only (`0600`). A file that
  replaces another keeps the mode of the old one. If the file system refuses to set a mode, the
  engine logs a warning and goes on.
- **No room for another file.** If a file cannot be opened because the node or the system has as
  many open as it may have (EMFILE, `ulimit -n`; ENFILE), the caller waits and tries that open
  again, after 10 ms at first and at least once a second. A failed open has done nothing itself,
  so this holds in the middle of an operation too, as for the fsync of `events/` after a rename.
  Nothing is recorded or counted for it, and no execution is suspended. While it waits, an
  execution's process handles nothing else, as with a slow disk: a signal, a cancel request or a
  timer takes effect only after that. A process never has a file open while it waits for another, so
  the engine's processes cannot block each other for good. Only `start:` gives up: if its
  first file cannot be opened for 30 seconds, when nothing is recorded yet, it raises
  `{#fileLimit, limit}`, and the id is free. After that it waits like the rest. The node logs that something waits, at most once a minute. At its start the engine loads
  the code it may use, because that needs files too. It also logs a warning if the limit is below
  the number of executions that it resumes, plus 100.
- Any other write or fsync that fails without a crash, such as ENOSPC, EIO or a failed fsync, is
  fatal for that execution. Its process stops without appending anything more, the caller gets an
  error, and the execution is suspended (§6.3). A failed fsync is never retried, because a retry can
  report success for data the kernel already dropped. An append that reported an error may or may
  not be in the history. A complete frame can reach the disk before its fsync fails, and resume or
  node start then reads it as part of the history. A torn tail it left is removed when the history
  is taken over next. A `signal:`, `cancel:` or `terminate:` whose append failed raises the
  structured "outcome unknown" error (§4.5). A caller that retries after it may record the input
  twice, so an input is delivered at least once across such a failure, not exactly once. A signal
  handler that must not run twice should check the payload for a key it has already seen.
- A full disk therefore suspends every execution that writes while the disk is full, and every
  one whose process starts then, because a take-over needs space. Each of them needs `resume:`
  once there is space again, or a node start.
- A frame is torn only when the file ends before the frame does. That happens in two cases: the
  file ends inside its 12-byte header, or its header checks out against its length CRC and the
  length runs past the end of the file. Only a crash or a failed write part-way through an
  append leaves one, and that append was never acknowledged. The take-over leaves the cut-off
  bytes out of the new file and adds them to `<name>.etf.torn`, logs that with the workflow id,
  and the execution resumes from what is left. If the take-over fails after that, the next one
  adds the same bytes again, so `.etf.torn` can hold them twice.
- A file without its whole 21-byte header is damaged at byte 0, whatever its length. No crash leaves
  one, because a file only gets its name when it is complete. It is not changed, and its id stays
  taken.
- Any other frame that cannot be read is an error reported with the workflow id, and the
  readable prefix is not used silently. That includes a complete header whose length CRC does
  not match, so a corrupted length is never mistaken for a torn frame. It also includes a
  complete frame whose ETF CRC does not match or whose ETF does not decode, wherever it is in
  the file, the last frame included. The same holds for an event whose id is not the next one,
  and for one after a closing event (§5.1). A complete but corrupt closing event is therefore
  never cut off, and a closed execution is never reopened.
- Continue-as-new must leave the file holding only the new run's events, so a restart does not
  replay the old run. The swap is atomic, and runs in three steps. First,
  `WorkflowContinuedAsNew` is appended to the old file. Second, the new run's `WorkflowStarted`
  is written to a staging file and synced. Third, that file is renamed over the old one, and
  the directory is synced. A crash leaves either the old run's file, ending in
  `WorkflowContinuedAsNew`, which node start (§6.2) or the execution's next process finishes,
  or the new run's file.

The engine writes `<dataDir>/FORMAT` holding `exdura-5` when it first uses a data directory, and
before any event file exists. It is written to a temporary file, which is fsynced, renamed and
followed by a directory fsync. If the file is empty or holds anything else, `connect:` raises
`{#wrongFormat, dataDir, found}`, with the value it found, and touches nothing. Data of another
format is never read.

A directory without a `FORMAT` file must be empty, or `connect:` raises the same error with nil
as `found`. Only what an engine makes before `FORMAT` may be there, because a crash can leave it:
the directory `lock/`, `FORMAT.tmp`, `events/` with nothing in it but an empty `staging/`, and
`closed/` with nothing in it but folders that belong there.

**One engine per data directory.** Two engines on one directory would run its workflows twice.
So an engine listens on a Unix domain socket in the directory, `lock/<n>`, for as long as it
runs. The directory is taken if its highest `<n>` accepts connections. If not, the next engine
takes `<n>` + 1. The socket closes with the engine, or with its OS process, however that ends.
So a killed engine never blocks the next one, and nothing has to be renewed. `connect:` on a
directory that is taken raises `{#directoryInUse, dataDir, holder}`, where `holder` is a text
that says which engine has it, or `nil` if that did not answer. It changes nothing then. The
path by which an engine gets to the directory does not matter. The lock is the first part of
the engine to start and the last to stop, and a reload does not end it. A backup can leave
`lock/` out. The engine does not start on a file system without Unix sockets or hard links, nor
on one where a second hard link to a socket is not the same socket, as on some FUSE file
systems. `connect:` then raises `{#io, path, posix}`.

The lock does not protect:

- a directory on a network file system from an engine on another machine;
- a directory that two operating systems share on one machine, such as a Mac and a Linux
  container on it;
- a directory on Windows, where Erlang has no such sockets. The engine starts without a lock
  and logs a warning;
- a directory that is renamed or replaced, or whose `lock/` is deleted, while an engine runs;
- the moment after the lock's process alone was killed, until the engine has stopped its other
  parts. An engine in another OS process can take the directory then. It takes the histories
  over, so nothing acknowledged is lost, but an activity may run twice;
- the time in which the parts of an engine whose supervisor was killed come to their end, if
  the lock's class is reloaded twice in it;
- on macOS, a directory whose engine no longer accepts connections, for example because it is
  stopped with `SIGSTOP`, once more than a hundred wait.

## 10. Errors

| Error | Raised |
|---|---|
| `ActivityContextError` | from the heartbeat calls (§4.3) outside an activity |
| `CancellationError` | in the body, at the step where a cancel request is delivered; in an activity with `#heartbeatTimeout` that heartbeats after cancellation |
| `NonDeterminismError` | never raised in the body. The engine reports it when replay finds a command that does not match (§6.3), and it suspends the execution, never fails it |
| `WaitTimeoutError` | in the body, when a wait's deadline passes; from `handle result: ms`, when its deadline passes |
| `Error` with the reason in its message | in the body, when an activity or a child fails; from `handle result`, when the workflow failed, was cancelled or was terminated |
| `EventStoreError` | from the client API, with one of the reasons below |

Errors that cross the client API are structured errors, never `nil`. The `reason` of an
`EventStoreError` is a tuple:

| Reason | Raised |
|---|---|
| `{#engineNotRunning}` | by any request, when the engine has stopped or is starting again. The request did nothing |
| `{#outcomeUnknown, workflowId}` | by `start:`, `signal:`, `cancel:`, `terminate:` and `resume:`, when the append failed or a process died before it answered. The request may or may not have been recorded. Also by `query:`, when the process died, although a query records nothing |
| `{#processLimit, limit}` | by `start:`, when the node has as many processes as it may have (`limit`, set by `erl +P`), so the execution's process could not start. Nothing was recorded, and the id is free |
| `{#fileLimit, limit}` | by `start:`, when the node could open no file for 30 seconds, because it has as many open as it may have (`limit`, set by `ulimit -n`), or the system has (§9). Nothing was recorded, and the id is free |
| `{#unknownExecution, workflowId}` | by any request for an id that has no execution |
| `{#notRunning, workflowId}` | by `signal:`, `cancel:` and `terminate:` on a closed execution, by `signal:` and `query:` on a suspended one, and by `signal:` once the body has ended and no next run follows (§4.5). The request did nothing |
| `{#notSuspended, workflowId}` | by `resume:` on an execution that is running or closed |
| `{#invalidWorkflowId, id}` | by `start:`, for an id outside the allowed set (§4.7), and by `list:`, for an `#after` that is neither such an id nor that of a child |
| `{#invalidLimit, limit}` | by `list:`, for a `#limit` that is not an integer of 1 or more |
| `{#executionExists, id}` | by `start:`, for an id that has an execution, or differs from that of one only in case |
| `{#suspended, workflowId}` | by `start:`, when the execution was suspended before its start was acknowledged. It may or may not be in the history. By `cancel:` on a suspended execution, and by `terminate:`, with the id of a child that it had recorded and that could not be started. Nothing was closed, and the execution is suspended (§4.8, §6.3) |
| `{#unknownQuery, workflowId, name}` | by `query:`, when there is no handler of that name |
| `{#queryFailed, workflowId, name}` | by `query:`, when the handler raises |
| `{#queryStateNotAvailable, workflowId}` | by `query:`, when a closed execution has no query state any more (§4.6) |
| `{#damaged, workflowId, offset}` | by a request for the record, result or history of a closed execution whose history cannot be read (§9) |
| `{#wrongFormat, dataDir, found}` | by `connect:`, for a data directory of another format, or one that is not empty and has no `FORMAT` (§9) |
| `{#directoryInUse, dataDir, holder}` | by `connect:`, when another engine uses the data directory (§9) |
| `{#io, path, posix}` | by `connect:`, when a file operation fails. By `cancel:` and `terminate:` on a suspended execution, when its history could not be taken over: nothing was recorded, and it is still suspended (§6.3). Any other failed file operation suspends its execution (§9) |

A damaged or missing history of an open execution raises nothing at the client. It suspends
the execution, and the record's `suspended` says why.

## 11. Observability

The event history is the audit trail and is readable through `client eventStore
readEvents: id fromSeq: 1` and the HTTP history route. Lifecycle steps are logged with the
workflow id in the log context. There are no metrics (§12).

## 12. Not implemented

Named so that nothing here is assumed to exist.

- **Workflows as actors with `state:` fields**, `self runActivity:`, `>>` method references:
  the API is the `ctx` API in §4.
- **Task queues.** A `TaskQueue` actor was built and removed as unused. If they come, `start:` gets
  an additional form with `options:`.
- **`Saga` helper.** Built and removed as unused. Compensation is written with `on:do:`.
- **`ExduraTestEnv`** and activity mocking. Tests run real workflows against a temporary
  data directory.
- **Stopping one activity** (`handle cancel`), and **waiting for the first of several**
  (`ctx firstOf:`). They belong together: whoever takes the first result wants to stop the others.
- **`ActivityError`, `WorkflowError`, `NonRetryableError` classes.** Failures are `Error`
  with the reason in the message; `#nonRetryableErrors` matches class names.
- **Workflow execution and run timeouts**, `WorkflowTimedOut`, the `timed_out` status.
- **`scheduleToClose` and `scheduleToStart` activity timeouts.**
- **`ActivityStarted`, `ActivityCancelled`, `TimerCancelled`, `StateSnapshot` events.**
- **Validation that payloads are ETF-serialisable.**
- **A history size limit.**
- **Workflow retry policy.** If it comes, it is another option of that form.
- **`run_id`, search attributes, filtering `list:` by start time.**
- **Scheduler, visibility store, metrics.**
- **Other storage backends** (Khepri, PostgreSQL) and **multi-node operation.**

## 13. Decisions

These were open questions while the contract was written. Each is now decided, and the body
of the document states it. They are listed here with the alternative that was turned down.

1. **Version answer when a history has no marker** (§4.10). The answer is `0`, and
   `defaultVersion` must be at least 1. Turned down: a fourth argument that names the
   pre-change version. It would leave `0` free, but every call site would grow.
2. **Activity attempts** (§4.2). Each failed attempt that will be retried is recorded as
   `ActivityAttemptFailed`, so `#maximumAttempts` holds across restarts. Turned down:
   recording only the final outcome. It gives shorter histories, but a restart resets the
   count.
3. **Signal acknowledgement** (§4.5 rule 5, §5.2). A signal is recorded when it arrives, and
   `signal:` answers then. Delivery waits for the body's next step. Turned down: recording a
   signal at delivery, which holds the sender while the body computes and can run past the
   5-second call timeout.
4. **Event timestamps** (§5.1). All are milliseconds. Turned down: seconds for most, and
   milliseconds only for timers.
5. **Query on a closed execution after a restart** (§4.6). It raises a structured error.
   Turned down: replaying closed histories on demand.
6. **Reusing a workflow id** (§8). `start:` on an id that already has an execution raises,
   even when that execution is closed. Turned down: replacing the old history, which loses
   the audit trail, or archiving it, which adds files and listing rules.
7. **Code that no longer matches a history** (§6.3, §7). The execution is suspended and kept,
   and a killed body replays. Turned down: failing the workflow, which lets one bad deploy
   permanently fail every in-flight workflow.
8. **Failure model** (§9). An acknowledged event survives power loss: every step's events are
   fsynced. Turned down: a plain write, which is much faster but survives only a crash of the
   BEAM.
9. **Execution records** (§5.3). They are held in memory and built from the histories, at node
   start or on demand (decision 16). Turned down: a persisted record file. It gives a faster
   start-up, but it is a second store that can disagree with the histories after a crash.
10. **Closing an unreadable history** (§6.3). A write-once marker, `.cancelled` or `.terminated`, is
    the one status kept on disk outside a history. It is accepted despite decision 9 for two
    reasons. Nothing else can close an execution whose history cannot be appended to. And the marker
    is never updated, so it cannot drift from the history the way a record file can. Turned down:
    leaving such executions suspended forever, which leaks their ids and their parents' waits.
11. **Cancelling a running activity** (§4.3, §4.8). One with `#heartbeatTimeout` stops first,
    at its next heartbeat or killed within the timeout, and only then does the step raise
    `CancellationError`. Turned down: raising at once while the activity may still be running,
    which lets cleanup run beside the activity it undoes.
12. **Version points and inputs** (§4.10). A version point delivers no inputs. Turned down:
    delivering them as at any other step. A cancel request would then raise before the marker
    is recorded, and a replay could not tell that history from one that predates the version
    point.
13. **Attempts lost to a reload** (§4.2). They are run again and use no retry. Turned down:
    counting them as failed attempts, which lets a few reloads fail a healthy workflow.
14. **Take-over by copy** (§9). Each process gives the history a new file with a random token.
    Turned down: going on with the old file, which costs no copy, but a late write of a killed
    process can reach it. Also turned down: telling files apart by inode, because file systems
    use inode numbers again.
15. **A lock on the data directory** (§9). An engine holds a Unix domain socket in it. Turned
    down: a file that names the engine's OS process, which stays after a kill and may then name
    another process, and a lease, which has to be renewed and blocks the next engine until it
    runs out.
16. **Closed histories are apart from open ones** (§5.3, §9). The folder says that an execution
    is closed, so a start reads the open ones only. Turned down: an index file, which is a
    second store that can disagree with the histories (decision 9), and has to be written by one
    process and compacted. Also turned down: a marker file beside each closed history, because
    every start would still list all names, and there would be twice as many. And reading
    everything, but faster, which only moves the limit.

17. **Several activities at once** (§4.2). `startActivity:` answers a handle, and
    an outcome is an input like a child's closing. Turned down: a general future or task, whose
    completion is not in the history, so that a replay could answer otherwise. Also turned down: a
    step that takes a list of activities and answers all results, which cannot do other steps
    meanwhile, and would be a second way beside the child handles.
18. **Activities that are open when the body returns** (§4.2). The run waits for
    them. Turned down: stopping them, because one that nobody asks for would then be cut off or not,
    depending on timing, and the history would not say that. And closing beside them, because an
    activity must not outlive its run.
19. **A signal after the body has ended** (§4.5). It is refused at once, unless a next run follows.
    Turned down: letting the sender wait for the close, because an open activity
    can take hours, and the answer is known already.
20. **Ending an execution without cleanup** (§4.8). `terminate:reason:` does it, with a status of
    its own, so that nobody takes it for one that has cleaned up. Turned down: a second `cancel:`
    that ends the cleanup, because a request can be sent twice without that being meant, as by an
    HTTP client that retries or a caller that got `{#outcomeUnknown, …}`, and would cut off a
    cleanup that is going well. Also turned down: a time limit for the cleanup, because the right
    one is hard to know, and a slow cleanup would be cut off with nobody looking. It could still be
    added as an option that terminates.

Still open, not decided by this document:

- **Retention.** Nothing deletes a closed history, so the disk use grows without limit. An
  option to delete those that closed long ago, off by default, needs rules of its own: the id
  could be used again, and a parent that is still open must not lose its child's result,
  because it would run the child a second time.
- **Operator controls.** `cancel:` and `terminate:` end an execution (§4.8, §6.3). There is no way
  to delete one.
