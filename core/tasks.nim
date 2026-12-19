## in-memory FIFO scheduler and authoritative task registry.

import std/[algorithm, asyncdispatch, deques, options, strutils, tables]

type
  TaskKind* = enum
    tkImplement,
    tkAsk

  TaskState* = enum
    tsQueued,
    tsProcessing,
    tsAwaitingReview,
    tsCompleted,
    tsAccepted,
    tsDeclined,
    tsFailed,
    tsCancelled

  TaskRange* = object
    startLine*, startCharacter*, endLine*, endCharacter*: int

  TaskSource* = object
    documentUri*: string
    documentVersion*: int
    directiveRange*: TaskRange
    context*: string
    contextHash*: string

  Task* = object
    id*: uint64
    requestId*: Option[string]
    instruction*: string
    kind*: TaskKind
    state*: TaskState
    attempt*: int
    source*: Option[TaskSource]
    result*: Option[string]
    rejectionReason*: Option[string]

  TaskQueue* = object
    pending: Deque[uint64]
    tasks: Table[uint64, Task]
    requestIds: Table[string, uint64]
    nextId: uint64
    idExhausted: bool
    workWaiter: Future[void]

  TaskQueueRef* = ref TaskQueue

  TaskConflictError* = object of CatchableError
  TaskNotFoundError* = object of CatchableError
  InvalidTaskStateError* = object of CatchableError

proc initTaskQueue*(): TaskQueue =
  result.pending = initDeque[uint64]()
  result.tasks = initTable[uint64, Task]()
  result.requestIds = initTable[string, uint64]()
  result.nextId = 1

proc signalWork(queue: var TaskQueue) =
  if not queue.workWaiter.isNil and not queue.workWaiter.finished:
    queue.workWaiter.complete()
    queue.workWaiter = nil

proc enqueue*(queue: var TaskQueue; instruction: string;
              kind = tkImplement; requestId = none(string);
              source = none(TaskSource)): Task =
  ## store a task by ID and put only its ID in the FIFO scheduler.
  let normalizedInstruction = instruction.strip()
  if normalizedInstruction.len == 0:
    raise newException(ValueError, "task instruction must not be empty")

  if requestId.isSome:
    let key = requestId.get
    if key.len == 0:
      raise newException(ValueError, "request ID must not be empty")
    if queue.requestIds.hasKey(key):
      let existing = queue.tasks[queue.requestIds[key]]
      if existing.instruction == normalizedInstruction and
          existing.kind == kind and existing.source == source:
        return existing
      raise newException(TaskConflictError, "request ID was already used for a different task")

  if queue.idExhausted:
    raise newException(OverflowDefect, "task ID space is exhausted")

  result = Task(
    id: queue.nextId,
    requestId: requestId,
    instruction: normalizedInstruction,
    kind: kind,
    state: tsQueued,
    attempt: 1,
    source: source,
    result: none(string),
    rejectionReason: none(string)
  )

  if queue.nextId == high(uint64):
    queue.idExhausted = true
  else:
    inc queue.nextId

  queue.tasks[result.id] = result
  if requestId.isSome:
    queue.requestIds[requestId.get] = result.id
  queue.pending.addLast(result.id)
  queue.signalWork()

proc takeNext*(queue: var TaskQueue): Option[Task] =
  ## dequeue FIFO work and transition the authoritative task to processing.
  if queue.pending.len == 0:
    return none(Task)

  let id = queue.pending.popFirst()
  var task = queue.tasks[id]
  task.state = tsProcessing
  queue.tasks[id] = task
  some(task)

proc waitForWork*(queue: var TaskQueue): Future[void] =
  ## return immediately when work exists, otherwise await the next enqueue.
  result = newFuture[void]("TaskQueue.waitForWork")
  if queue.pending.len > 0:
    result.complete()
  else:
    queue.workWaiter = result

proc notifyWorker*(queue: var TaskQueue) =
  ## wake an idle worker, primarily so it can observe shutdown.
  queue.signalWork()

proc newTaskQueue*(): TaskQueueRef =
  new(result)
  result[] = initTaskQueue()

proc getTask*(queue: TaskQueue; id: uint64): Option[Task] =
  if queue.tasks.hasKey(id):
    some(queue.tasks[id])
  else:
    none(Task)

proc listTasks*(queue: TaskQueue): seq[Task] =
  result = newSeqOfCap[Task](queue.tasks.len)
  for task in queue.tasks.values:
    result.add(task)
  result.sort(proc(a, b: Task): int = cmp(b.id, a.id))

proc setFailed*(queue: var TaskQueue; id: uint64; attempt: int;
                reason: string) =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.state != tsProcessing or task.attempt != attempt:
    raise newException(InvalidTaskStateError, "task attempt is no longer processing")
  task.state = tsFailed
  task.rejectionReason = some(reason)
  queue.tasks[id] = task

proc complete*(queue: var TaskQueue; id: uint64; attempt: int;
               output: string) =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.state != tsProcessing or task.attempt != attempt:
    raise newException(InvalidTaskStateError, "task attempt is no longer processing")
  task.result = some(output)
  task.state = if task.kind == tkImplement: tsAwaitingReview else: tsCompleted
  queue.tasks[id] = task

proc accept*(queue: var TaskQueue; id: uint64) =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.kind != tkImplement or task.state != tsAwaitingReview:
    raise newException(InvalidTaskStateError, "only implementation proposals can be accepted")
  task.state = tsAccepted
  queue.tasks[id] = task

proc decline*(queue: var TaskQueue; id: uint64; reason = "declined by user") =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.state != tsAwaitingReview:
    raise newException(InvalidTaskStateError, "only proposals awaiting review can be declined")
  task.state = tsDeclined
  task.rejectionReason = some(reason)
  queue.tasks[id] = task

proc retry*(queue: var TaskQueue; id: uint64): Task =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.state notin {tsFailed, tsDeclined}:
    raise newException(InvalidTaskStateError, "only failed or declined tasks can be retried")
  inc task.attempt
  task.state = tsQueued
  task.result = none(string)
  task.rejectionReason = none(string)
  queue.tasks[id] = task
  queue.pending.addLast(id)
  queue.signalWork()
  task

proc cancel*(queue: var TaskQueue; id: uint64) =
  if not queue.tasks.hasKey(id):
    raise newException(TaskNotFoundError, "task not found")
  var task = queue.tasks[id]
  if task.state notin {tsQueued, tsProcessing}:
    raise newException(InvalidTaskStateError, "task cannot be cancelled in its current state")
  if task.state == tsQueued:
    var retained = initDeque[uint64]()
    while queue.pending.len > 0:
      let queuedId = queue.pending.popFirst()
      if queuedId != id:
        retained.addLast(queuedId)
    queue.pending = move(retained)
  task.state = tsCancelled
  queue.tasks[id] = task

proc pendingCount*(queue: TaskQueue): int =
  queue.pending.len
