# Changelog

## 0.3.0

The engine is new. Workflow and activity classes keep their API (`ctx runActivity:…`,
`ctx sleep:`, signals, queries, child workflows, continue-as-new, `ctx version:…`), with the
differences below. SPEC.md §12 lists every difference in behaviour.

### Before you upgrade

- **Beamtalk 0.10.0 is needed,** with Erlang/OTP 28 or 29. The engine does not work on Beamtalk
  0.9.0.
- **v0.2.0 data is not read.** `connect:` refuses the directory and leaves it as it is. Let
  your workflows finish on v0.2.0, then use a new directory.
- **An id is used once.** `start:` raises for an id that has an execution, running or closed.
  Ids are made of `A-Z a-z 0-9 . _ -`, at most 200 characters.
- **One engine per data directory.** `connect:` raises if another one uses it.

### What works now

- Workflows go on after a crash or a restart of the node, without being asked.
- Activities can take as long as they need, and those of different workflows run at the same
  time. When all places are taken, an activity waits for one instead of failing.
- Waiting for a result, a signal, a condition or a timer no longer polls, and `#infinity` is a
  valid timeout.
- An event is on disk (fsync) before the step it records counts.
- Code that no longer fits a history suspends the workflow, and so does a damaged history.
  Repair the cause, then call `client resume: id`.
- Classes can be reloaded while workflows run.
- New: activity heartbeats, `ctx now`, `ctx random`, `client resume:`, and
  `POST /api/v1/workflows/:id/resume`.
- A cancelled workflow runs its cleanup, and is recorded as cancelled when that has ended.
- A child workflow that was started is never lost in a crash, even if its parent ends right after
  starting it. The parent closes once the child's start is on disk. If that cannot be written, the
  parent is suspended.

### Changes for workflow code

- `ctx version:defaultVersion:maxVersion:` answers 0 for a history from before the version point was
  added, where it answered `defaultVersion`. So `defaultVersion` has to be 1 or more, and at most
  `maxVersion`; anything else raises. Code that reads a recorded version above its `maxVersion` is
  too old for that history, and the workflow is suspended.
- `ctx waitForSignal:timeout:` and `ctx waitForCondition:timeout:` raise a `WaitTimeoutError` when the
  time is over, where they raised a plain `Error`. The messages are new too.
- An activity option or a retry policy key that does not exist, such as a misspelt one, raises. It was
  ignored.
- A child with `#parentClosePolicy => #requestCancel` runs its cleanup when its parent closes in any
  way. When the parent was cancelled, such a child was treated as with `#terminate`, and otherwise it
  ran on.
- Activities of different workflows now run at the same time, so they must not rely on running one
  after the other.
- Methods of `ctx` that were there for the engine are gone, such as `getVars`, `workflowState` and
  `pollSignals`. `getVar:`, `setVar:to:` and `setState:to:` are still there.

### Changes in the API

- `ExduraClient` is a value. `ExduraClient for: supervisor` makes one for an engine that runs
  already.
- Errors are `EventStoreError`, `WaitTimeoutError` and others with a `reason` to match on
  (SPEC.md §10).
- `getExecution:` raises for an unknown id, where it answered nil. It and `list:` answer
  `ExecutionRecord`s. The reason of a failure is in `error`, no longer in `result`.
  `suspended` has the reason of a suspension.
- An activity that cannot start because the node has as many processes as it may have (`erl +P`)
  waits until there is room, and has not failed. The record's `delayed`, also over HTTP, says why it
  waits. It is in memory only, and nil once the activity has started.
- `signal:` and `cancel:` raise if the workflow is closed or suspended.
- `handle result` keeps waiting for a suspended workflow. With a time limit, the `WaitTimeoutError`
  says that it is suspended and why, also as its `reason`, `{#suspended, workflowId, why}`.
- `start:` raises an `EventStoreError` with reason `{#processLimit, limit}` when the node has as many
  processes as it may have (`erl +P`). Nothing is recorded, and the id is free. HTTP answers 503.
- When no more files can be opened (`ulimit -n`), workflows wait until some are closed, and are not
  suspended. `start:` raises an `EventStoreError` with reason `{#fileLimit, limit}` if that takes 30
  seconds. Nothing is recorded then, and the id is free. HTTP answers 503.
- `client engine` is an `ExduraCore` and `client eventStore` a `HistoryStore`.
  Use it to read histories (`readEvents: id fromSeq: 1`).
- `client destroy` stops the engine and keeps the data directory, which v0.2.0 deleted.
  Requests of that client then raise `{#engineNotRunning}`.
- Event timestamps are milliseconds.
- HTTP: an execution has the fields `workflowId`, `workflowType`, `status`, `result`, `error`,
  `suspended`, `delayed`, `parentWorkflowId`, `startedAt` and `closedAt`, with times in milliseconds.
  `runId` and `taskQueue` are gone, and the reason of a failure is in `error`, not in `result`.
- HTTP: the cancel route answers `{"status": "cancelRequested"}`, where it said `"cancelled"`. The
  workflow is cancelled when its cleanup has ended.
- HTTP: `:id` and `:name` are percent-encoded.
- HTTP: errors answered 400 or 404. They can be 409, 500 and 503 too; the README has the list.
- HTTP: an unknown `?status=` is a 400, where it listed everything.
- HTTP: `GET /api/v1/workflows` answers at most 100 workflows, where it listed all. If there are more,
  the answer has `next`: send it as `?after=` for the next page. `?limit=` asks for 1 to 1000. The
  README says what holds while workflows change.
- `list:` takes `#limit` and `#after` too, and still answers all workflows without them. The order is
  that of the ids, now without regard to case.
- HTTP: a value that JSON has no form for, such as a tuple, is written as the text that it prints
  as. It made the whole answer a 500.
- HTTP: an unexpected error is a 500 with "internal error", and its message is in the log.
- `ExduraWorker` is gone. Use `ExduraClient connect:`, with `#workflows` inside `#http`.
- Removed: `WorkflowEngine`, `EventStore`, `WorkflowExecution`, `ActivityWorkerPool`,
  `TimerManager`, the replay snapshots, and `setSupervisor:`, `setHttpServer:`,
  `currentEngine` and `currentEventStore` of the client.
