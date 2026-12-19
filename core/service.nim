## local HTTP API for the task scheduler.

import std/[asyncdispatch, httpcore, json, options,
            strutils, sysrand, uri, sequtils]
when compiles(newAsyncHttpServer(readTimeout = 10000)):
  import std/asynchttpserver
else:
  import core/timedhttpserver as asynchttpserver

import core/[backend, tasks, wire, worker]

type ServiceState = ref object
  queue: TaskQueueRef
  backend: ModelBackend
  token: string

proc createSessionToken*(): string =
  let bytes = urandom(32)
  for value in bytes:
    result.add(toHex(int(value), 2).toLowerAscii())

proc constantTimeEquals(a, b: string): bool =
  if a.len != b.len:
    return false
  var difference = 0
  for i in 0 ..< a.len:
    difference = difference or (ord(a[i]) xor ord(b[i]))
  difference == 0

proc authorized(request: Request; token: string): bool =
  let header = request.headers.getOrDefault("Authorization")
  if not header.startsWith("Bearer "):
    return false
  constantTimeEquals(header[7 .. ^1], token)

proc jsonHeaders(): HttpHeaders =
  newHttpHeaders([("Content-Type", "application/json; charset=utf-8"),
                 ("Cache-Control", "no-store")])

proc respondJson(request: Request; status: HttpCode; body: JsonNode): Future[void] {.async.} =
  await request.respond(status, $body, jsonHeaders())

proc taskResponse(task: Task): JsonNode =
  task.taskJson()

proc parseListOptions(request: Request): tuple[state: Option[TaskState], limit: int] =
  result.limit = 100
  for key, value in decodeQuery(request.url.query):
    if key == "limit":
      try:
        result.limit = parseInt(value)
      except ValueError:
        raise newException(ValueError, "limit must be an integer")
      if result.limit < 1 or result.limit > 500:
        raise newException(ValueError, "limit must be between 1 and 500")
    elif key == "state":
      var found = false
      for state in TaskState:
        if state.taskStateName == value:
          result.state = some(state)
          found = true
      if not found:
        raise newException(ValueError, "unknown task state")

proc handleRequest(request: Request; service: ServiceState): Future[void] {.async.} =
  if not request.authorized(service.token):
    await request.respondJson(Http401, errorJson("unauthorized", "missing or invalid session token"))
    return

  let path = request.url.path
  if request.reqMethod == HttpGet and path == "/v1/health":
    await request.respondJson(Http200, healthJson(service.backend.modelName))
    return

  if request.reqMethod == HttpPost and path == "/v1/tasks":
    try:
      let submitted = parseSubmitRequest(request.body)
      let task = service.queue[].enqueue(submitted.instruction, submitted.kind,
        some(submitted.requestId), submitted.source)
      await request.respondJson(Http202, taskResponse(task))
    except WireError as error:
      await request.respondJson(HttpCode(error.httpStatus),
        errorJson(error.errorCode, error.msg))
    except TaskConflictError as error:
      await request.respondJson(Http409, errorJson("request_id_conflict", error.msg))
    except ValueError as error:
      await request.respondJson(Http400, errorJson("invalid_request", error.msg))
    return

  if request.reqMethod == HttpGet and path == "/v1/tasks":
    try:
      let options = parseListOptions(request)
      var tasks = service.queue[].listTasks()
      if options.state.isSome:
        tasks = tasks.filterIt(it.state == options.state.get)
      if tasks.len > options.limit:
        tasks.setLen(options.limit)
      await request.respondJson(Http200, taskListJson(tasks))
    except ValueError as error:
      await request.respondJson(Http400, errorJson("invalid_request", error.msg))
    return

  if path.startsWith("/v1/tasks/"):
    let segments = path["/v1/tasks/".len .. ^1].split('/')
    try:
      if segments.len == 1 and request.reqMethod == HttpGet:
        let id = parseTaskId(segments[0])
        let task = service.queue[].getTask(id)
        if task.isNone:
          await request.respondJson(Http404, errorJson("task_not_found", "task not found"))
        else:
          await request.respondJson(Http200, taskResponse(task.get))
        return

      if segments.len == 2 and request.reqMethod == HttpPost:
        let id = parseTaskId(segments[0])
        case segments[1]
        of "cancel":
          service.queue[].cancel(id)
        of "retry":
          discard service.queue[].retry(id)
        of "decline":
          service.queue[].decline(id)
        else:
          await request.respondJson(Http404, errorJson("route_not_found", "route not found"))
          return
        await request.respondJson(Http200, taskResponse(service.queue[].getTask(id).get))
        return
    except WireError as error:
      await request.respondJson(HttpCode(error.httpStatus),
        errorJson(error.errorCode, error.msg))
      return
    except TaskNotFoundError as error:
      await request.respondJson(Http404, errorJson("task_not_found", error.msg))
      return
    except InvalidTaskStateError as error:
      await request.respondJson(Http409, errorJson("state_conflict", error.msg))
      return

  await request.respondJson(Http404, errorJson("route_not_found", "route not found"))

proc serveApi*(queue: TaskQueueRef; backend: ModelBackend; token: string;
               port: Port = Port(8765); host = "127.0.0.1"): Future[void] {.async.} =
  if host notin ["127.0.0.1", "localhost", "::1"]:
    raise newException(ValueError, "Pebble API must bind to loopback")
  let service = ServiceState(queue: queue, backend: backend, token: token)
  let taskWorker = startWorker(queue, backend)
  let server = newAsyncHttpServer(maxBody = 1024 * 1024, readTimeout = 10_000)
  try:
    await server.serve(port, proc(request: Request): Future[void] =
      handleRequest(request, service), address = host)
  finally:
    server.close()
    taskWorker.stop()
    backend.close()
