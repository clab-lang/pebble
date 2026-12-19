import std/[asyncdispatch, options, unittest]
import core/tasks
import core/directives

suite "FIFO task scheduler":
  test "IDs increase monotonically and tasks remain in registry":
    var queue = initTaskQueue()
    let first = queue.enqueue("write a function")
    let second = queue.enqueue("write tests")

    check first.id == 1'u64
    check second.id == 2'u64
    check first.state == tsQueued
    check queue.getTask(first.id).get.instruction == "write a function"
    check queue.pendingCount == 2

  test "takeNext returns tasks in FIFO order and marks them processing":
    var queue = initTaskQueue()
    discard queue.enqueue("first")
    discard queue.enqueue("second")

    let first = queue.takeNext()
    let second = queue.takeNext()

    check first.isSome
    check first.get.instruction == "first"
    check first.get.state == tsProcessing
    check queue.getTask(first.get.id).get.state == tsProcessing
    check second.isSome
    check second.get.instruction == "second"
    check queue.pendingCount == 0

  test "empty queue returns none immediately":
    var queue = initTaskQueue()
    check queue.takeNext().isNone

  test "deque preserves FIFO order after wrapping":
    var queue = initTaskQueue()
    for i in 0 ..< 12:
      discard queue.enqueue($i)
    for i in 0 ..< 9:
      check queue.takeNext().get.instruction == $i
    for i in 12 ..< 25:
      discard queue.enqueue($i)
    for i in 9 ..< 25:
      check queue.takeNext().get.instruction == $i
    check queue.takeNext().isNone

  test "deque preserves FIFO order for a large queue":
    var queue = initTaskQueue()
    for i in 0 ..< 10_000:
      discard queue.enqueue($i)
    for i in 0 ..< 10_000:
      check queue.takeNext().get.instruction == $i
    check queue.pendingCount == 0

  test "implementation completion enters review and can be accepted":
    var queue = initTaskQueue()
    discard queue.enqueue("implement feature")
    let task = queue.takeNext().get
    queue.complete(task.id, task.attempt, "proposed patch")

    check queue.getTask(task.id).get.state == tsAwaitingReview
    check queue.getTask(task.id).get.result.get == "proposed patch"
    queue.accept(task.id)
    check queue.getTask(task.id).get.state == tsAccepted

  test "ask completion ends completed without a review action":
    var queue = initTaskQueue()
    discard queue.enqueue("explain this", tkAsk)
    let task = queue.takeNext().get
    queue.complete(task.id, task.attempt, "an explanation")

    check queue.getTask(task.id).get.state == tsCompleted
    check queue.getTask(task.id).get.result.get == "an explanation"

  test "declined tasks retry with same ID and increased attempt":
    var queue = initTaskQueue()
    let queued = queue.enqueue("implement feature")
    let task = queue.takeNext().get
    queue.complete(task.id, task.attempt, "proposal")
    queue.decline(task.id, "needs changes")
    let retried = queue.retry(task.id)

    check retried.id == queued.id
    check retried.attempt == 2
    check retried.state == tsQueued
    check retried.result.isNone
    check queue.takeNext().get.id == queued.id

  test "stale attempt completion is rejected after retry":
    var queue = initTaskQueue()
    let queued = queue.enqueue("implement feature")
    let firstAttempt = queue.takeNext().get
    queue.setFailed(queued.id, firstAttempt.attempt, "temporary failure")
    discard queue.retry(queued.id)
    let secondAttempt = queue.takeNext().get
    expect InvalidTaskStateError:
      queue.complete(queued.id, firstAttempt.attempt, "stale")
    queue.complete(queued.id, secondAttempt.attempt, "current")
    check queue.getTask(queued.id).get.result.get == "current"

  test "queued cancellation removes work from FIFO":
    var queue = initTaskQueue()
    let cancelled = queue.enqueue("cancel me")
    let next = queue.enqueue("keep me")
    queue.cancel(cancelled.id)
    check queue.pendingCount == 1
    check queue.takeNext().get.id == next.id
    check queue.getTask(cancelled.id).get.state == tsCancelled

  test "request ID makes identical submissions idempotent":
    var queue = initTaskQueue()
    let requestId = some("client-1")
    let first = queue.enqueue("same request", requestId = requestId)
    let duplicate = queue.enqueue("same request", requestId = requestId)
    check first.id == duplicate.id
    check queue.pendingCount == 1
    expect TaskConflictError:
      discard queue.enqueue("different request", requestId = requestId)

  test "idle waiter is completed when work arrives":
    var queue = initTaskQueue()
    let waiter = queue.waitForWork()
    check not waiter.finished
    discard queue.enqueue("wake worker")
    check waiter.finished

suite "Inline directive parser":
  test "parses implement directive and classifies task":
    let parsed = parseDirective("  # @implement add a binary search function  ")
    check parsed.isSome
    check parsed.get.kind == tkImplement
    check parsed.get.instruction == "add a binary search function"
    check parsed.get.commentPrefix == "# "

  test "parses ask directive with common comment markers":
    let hashAsk = parseDirective("# @ask what does this function do?")
    let slashAsk = parseDirective("// @ask explain this expression")
    check hashAsk.isSome
    check hashAsk.get.kind == tkAsk
    check slashAsk.isSome
    check slashAsk.get.commentPrefix == "// "

  test "ignores code, ordinary comments, malformed, and empty directives":
    check parseDirective("let value = 1 # @ask explain").isNone
    check parseDirective("# ordinary comment").isNone
    check parseDirective("# @ask").isNone
    check parseDirective("# @implement ").isNone
    check parseDirective("# @asker explain").isNone

  test "formats an ask answer as comment lines":
    let directive = parseDirective("# @ask explain this").get
    check renderAskComment(directive, "First line\nSecond line") ==
      "# First line\n# Second line"
