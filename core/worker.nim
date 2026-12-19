## One asynchronous worker that sleeps on scheduler notification while idle.

import std/[asyncdispatch, options]
import core/[backend, tasks]

type
  GenerateProc* = proc(task: Task): Future[string] {.closure, gcsafe.}

  Worker* = ref object
    queue: TaskQueueRef
    generate: GenerateProc
    running: bool
    finished*: Future[void]

proc processNext*(queue: TaskQueueRef; generate: GenerateProc): Future[bool] {.async.} =
  let selected = queue[].takeNext()
  if selected.isNone:
    return false
  let task = selected.get
  try:
    let output = await generate(task)
    try:
      queue[].complete(task.id, task.attempt, output)
    except InvalidTaskStateError:
      # The task was cancelled or superseded while the provider was working.
      discard
  except CatchableError as error:
    try:
      queue[].setFailed(task.id, task.attempt, error.msg)
    except InvalidTaskStateError:
      # Ignore late failures from a cancelled or superseded attempt.
      discard
  return true

proc run(worker: Worker): Future[void] {.async.} =
  while worker.running:
    await worker.queue[].waitForWork()
    if not worker.running:
      break
    discard await worker.queue.processNext(worker.generate)

proc startWorker*(queue: TaskQueueRef; generate: GenerateProc): Worker =
  if queue.isNil or generate.isNil:
    raise newException(ValueError, "worker needs a queue and a generator")
  new(result)
  result.queue = queue
  result.generate = generate
  result.running = true
  result.finished = result.run()

proc startWorker*(queue: TaskQueueRef; backend: ModelBackend): Worker =
  let generate: GenerateProc = proc(task: Task): Future[string] =
    backend.generate(task)
  startWorker(queue, generate)

proc stop*(worker: Worker) =
  if not worker.isNil and worker.running:
    worker.running = false
    worker.queue[].notifyWorker()
