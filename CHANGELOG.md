# Changelog

## Unreleased

A data directory of 0.3.0 cannot be opened, because there is a new folder in it. Start with an empty
one.

- **`client terminate: id reason: text`** ends a workflow at once. Its code and all its activities are
  killed, and no cleanup runs. It is for a workflow whose cleanup does not end, and also ends a
  suspended one. The workflow gets the new status `#terminated`, which `list:` and `statusCounts` know,
  and the reason is the `error` of its record. Over HTTP, it is `POST /api/v1/workflows/:id/terminate`.
- **Several activities at once.** `ctx startActivity:method:with:` answers a handle without waiting,
  and `handle result` waits for the outcome. A workflow that returns while activities are open closes
  once they have ended. If it fails, or is cancelled, they are stopped.
- **Workflows take turns** when activities wait for a free place, so one that starts many does not
  hold up the others.
- **An error that a signal handler raises** no longer stops the activity that the workflow waits for
  in `runActivity:`. The activity runs on.
- **`client signal:`** raises `{#notRunning, workflowId}` at once if the workflow has returned and only
  waits for its activities, or for its children to start.
- **An activity that traps exits** no longer runs beside its next attempt if the supervisor of the
  activities is killed at the moment it starts the activity.
- **An activity that is asked to stop** now gets a `CancellationError` with the text "The activity was
  asked to stop", instead of "Workflow cancelled". It may also be stopped because its workflow failed.
- **Helper classes are `internal` now.** The compiler refuses their names in another package (E0401), so
  this release needs a new series, 0.4.0 (BT-7390). They are `ActivityDispatch`, `ActivityPool`,
  `ActivityTask`, `DirectoryLock`, `DurableFile`, `EventFrame`, `ExduraHttpApi`, `ExecutionStopper`,
  `FileLimit`, `HistoryMover`, `JsonText`, `LoadedCode`, `PredecessorWatch`, `ProcessLimit`,
  `TurnQueue`, `WorkflowBody` and `WorkflowId`. Nothing in the README or the SPEC asks you to use them.

## 0.3.0

The engine is new. It starts with an empty store: it does not read data of 0.2.0, and nothing
converts it. Code for 0.2.0 may need changes.
[SPEC.md](SPEC.md) is the contract, and the README shows how to use it.

It needs Beamtalk 0.10.0 and Erlang/OTP 28 or 29.

- **Starting a workflow** takes its class, id and arguments: `client start: OrderWorkflow id: "order-1"
  args: #(order)`. `taskQueue:` and `options:`, which were ignored, are gone.
- **Workflows** go on after a crash or a restart of the node, without being asked. An event is on
  disk (fsync) before the step it records counts.
- **Activities** have retries, timeouts and heartbeats, and those of different workflows run at the
  same time. When all places are taken, or the node has no room for another process, an activity
  waits instead of failing.
- **Timers, signals, conditions, queries and results** are waited for without polling, with a time
  limit or `#infinity`.
- **Child workflows** are never lost in a crash. What happens to them when their parent closes is an
  option of each.
- **Cancelling** lets a workflow run its cleanup. It is recorded as cancelled when that has ended.
- **Continue-as-new** starts a workflow again with an empty history.
- **Changed code** can be loaded while workflows run. Code that no longer fits a history suspends
  the workflow, and so does a damaged history: repair the cause, then call `client resume: id`.
  `ctx version:defaultVersion:maxVersion:` keeps old and new code apart.
- **`ctx now` and `ctx random`** answer the same in a replay.
- **Finished workflows** cost no memory and no time at a start. Their histories move to
  `closed/<status>/` in the data directory. A query answers for the 1,000 that closed last. `cancel:`
  and `signal:` raise `{#notRunning, workflowId}`, however long ago the workflow finished.
- **`client statusCounts`** answers how many workflows there are of each status.
- **One engine per data directory.** `connect:` raises if another one uses it.
- **An HTTP API** starts, lists, signals, queries, cancels and resumes workflows as JSON.
