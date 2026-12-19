## Pebble CLI: local model service and directive batch runner.

import std/[asyncdispatch, os, sets, strutils, options]
import core/[backend, directives, service, tasks, worker]
import cli/swarm_cli

proc usage() =
  echo "Pebble — Small models. Solid code."
  echo ""
  echo "Usage:"
  echo "  pebble serve [--port=8765]"
  echo "  pebble run [--fake] [source-file]"
  echo "  pebble swarm help"
  echo ""
  echo "run reads @implement and @ask comment lines from a file or stdin."
  echo "Model settings: PEBBLE_MODEL_BASE_URL, PEBBLE_MODEL, PEBBLE_MODEL_API_KEY."

proc fakeGenerator(task: Task): Future[string] {.async.} =
  if task.kind == tkAsk:
    return "Fake backend: this is a placeholder answer for task #" & $task.id & "."
  "Fake backend: proposed implementation for " & task.instruction

proc runBatch(args: seq[string]) {.async.} =
  var fake = false
  var filePath = ""
  for arg in args:
    if arg == "--fake":
      fake = true
    elif arg.startsWith("--"):
      raise newException(ValueError, "unknown run option: " & arg)
    elif filePath.len == 0:
      filePath = arg
    else:
      raise newException(ValueError, "run accepts at most one source file")

  let input = if filePath.len > 0: readFile(filePath) else: stdin.readAll()
  let queue = newTaskQueue()
  var parsedCount = 0
  for line in input.splitLines():
    let directive = parseDirective(line)
    if directive.isSome:
      discard queue[].enqueue(directive.get.instruction, directive.get.kind)
      inc parsedCount

  if parsedCount == 0:
    echo "No @implement or @ask directives found."
    return

  let backend = if fake: nil else: newModelBackend()
  var generator: GenerateProc = fakeGenerator
  if not fake:
    generator = proc(task: Task): Future[string] = backend.generate(task)

  echo "Queued ", parsedCount, " task(s). Processing FIFO."
  var reported = initHashSet[uint64]()
  while queue[].pendingCount > 0:
    discard await queue.processNext(generator)
    for candidate in queue[].listTasks():
      if candidate.id notin reported and candidate.state in
          {tsAwaitingReview, tsCompleted, tsFailed}:
        reported.incl(candidate.id)
        echo "#", candidate.id, " ", candidate.kind, " -> ", candidate.state
        if candidate.result.isSome:
          if candidate.kind == tkAsk:
            echo "# ", candidate.result.get.replace("\n", "\n# ")
          else:
            echo candidate.result.get
        elif candidate.rejectionReason.isSome:
          echo "  ", candidate.rejectionReason.get

  if not backend.isNil:
    backend.close()

proc serve(args: seq[string]) =
  var port = 8765
  for arg in args:
    if arg.startsWith("--port="):
      try:
        port = parseInt(arg["--port=".len .. ^1])
      except ValueError:
        raise newException(ValueError, "port must be an integer")
    else:
      raise newException(ValueError, "unknown serve option: " & arg)
  if port < 1 or port > 65535:
    raise newException(ValueError, "port must be between 1 and 65535")

  let token = createSessionToken()
  let queue = newTaskQueue()
  let backend = newModelBackend()
  echo "Pebble API listening on http://127.0.0.1:", port
  echo "PEBBLE_SESSION_TOKEN=", token
  echo "Model: ", backend.modelName
  waitFor serveApi(queue, backend, token, Port(port))

when isMainModule:
  let args = commandLineParams()
  try:
    if args.len == 0 or args[0] in ["help", "--help", "-h"]:
      usage()
    elif args[0] == "run":
      waitFor runBatch(if args.len > 1: args[1 .. ^1] else: @[])
    elif args[0] == "swarm":
      let status = swarmMain(args[1 ..< args.len])
      # Nim saturates POSIX exit codes to a signed byte. Preserve shell code 130.
      quit(cast[int8](status.uint8).int)
    elif args[0] == "serve":
      serve(if args.len > 1: args[1 .. ^1] else: @[])
    else:
      usage()
      quit(2)
  except CatchableError as error:
    stderr.writeLine("pebble: " & error.msg)
    quit(1)
