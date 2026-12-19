## native Ollama API for constrained and streaming inference on loopback.
import std/[asyncdispatch, httpclient, json, monotimes, strutils]

import core/boundedhttp

const responseLimit = 2 * 1024 * 1024

type
  Stopped* = object of CatchableError
  Reply* = object
    text*, rawText*, doneReason*: string
    sentMessages*, sentFormat*: JsonNode
    promptTokens*, outputTokens*: int
    evalNs*, loadNs*, promptNs*: int64
  InferenceOptions* = object
    temperature*, topP*: float
    context*, topK*: int
    stops*: seq[string]
    disableThinking*: bool
  TokenSink* = proc(text: string) {.closure.}

const endpoint = "http://127.0.0.1:11434"
const defaultInference* = InferenceOptions(temperature: 0.25, context: 4096)

var interrupted {.volatile.}: bool

proc interrupt*() {.noconv.} = interrupted = true
proc cancelled*(): bool = interrupted
proc clearCancellation*() = interrupted = false

proc checkStop*(deadline: MonoTime) =
  if cancelled(): raise newException(Stopped, "cancelled")
  if getMonoTime() >= deadline: raise newException(Stopped, "time budget exhausted")

proc guard[T](pending: Future[T]; deadline: MonoTime): Future[T] {.async.} =
  while not pending.finished:
    checkStop(deadline)
    discard await pending.withTimeout(50)
  checkStop(deadline)
  return pending.read()

proc client(): AsyncHttpClient =
  newBoundedClient(responseLimit)

proc catalog*(path: string; deadline: MonoTime): Future[JsonNode] {.async.} =
  if path notin ["/api/tags", "/api/ps", "/api/version"]:
    raise newException(ValueError, "unknown Ollama metadata path")
  let http = client()
  defer: http.close()
  let response = await guard(http.get(endpoint & path), deadline)
  if response.code != Http200:
    raise newException(IOError, "Ollama returned " & $response.code)
  return parseJson(await guard(response.boundedBody(responseLimit).readAll(), deadline))

proc modelInfo*(catalog: JsonNode; name: string; strict: bool): JsonNode =
  let models = catalog{"models"}
  if not models.isNil and models.kind == JArray:
    for model in models:
      if model{"name"}.getStr != name: continue
      let tag = name.toLowerAscii
      if model{"size"}.getBiggestInt <= 0 or tag.endsWith("-cloud") or
          tag.endsWith(":cloud") or model{"remote_model"}.getStr.len > 0 or
          model{"remote_host"}.getStr.len > 0:
        raise newException(ValueError, "Ollama model must have local weights: " & name)
      if strict:
        let size = model{"details", "parameter_size"}.getStr.toUpperAscii
        var millions = 0.0
        try:
          if size.endsWith("M"): millions = parseFloat(size[0 ..< size.high])
          elif size.endsWith("B"): millions = 1000 * parseFloat(size[0 ..< size.high])
        except ValueError: discard
        if not (millions > 0 and millions <= 500):
          raise newException(ValueError, name & " needs verified Ollama metadata of at most 500M parameters")
      if model{"digest"}.getStr.len == 0:
        raise newException(ValueError, name & " has no digest in the Ollama catalog")
      return model
  raise newException(ValueError, "Ollama model is not installed: " & name)

proc decodeLine(line: string; reply: var Reply; sink: TokenSink; cap: int): bool =
  let chunk = parseJson(line)
  if chunk{"error"}.getStr.len > 0:
    raise newException(IOError, "Ollama reported a generation error")
  let fragment = chunk{"message", "content"}.getStr
  if reply.text.len + fragment.len > 65536:
    raise newException(IOError, "Ollama response exceeded 64 KiB")
  reply.text.add fragment
  if not sink.isNil and fragment.len > 0: sink(fragment)
  if not chunk{"done"}.getBool: return false
  if chunk{"eval_count"}.isNil or chunk{"eval_count"}.kind != JInt:
    raise newException(IOError, "Ollama did not report generated token usage")
  reply.outputTokens = chunk{"eval_count"}.getInt
  reply.promptTokens = chunk{"prompt_eval_count"}.getInt
  reply.evalNs = chunk{"eval_duration"}.getBiggestInt
  reply.loadNs = chunk{"load_duration"}.getBiggestInt
  reply.promptNs = chunk{"prompt_eval_duration"}.getBiggestInt
  reply.doneReason = chunk{"done_reason"}.getStr
  if reply.outputTokens notin 0..cap or reply.promptTokens < 0:
    raise newException(IOError, "Ollama reported invalid token usage")
  true

proc chat*(model: string; messages, format: JsonNode; seed, cap: int;
    deadline: MonoTime; sink: TokenSink = nil;
    settings = defaultInference): Future[Reply] {.async.} =
  let http = client()
  defer: http.close()
  let payload = %*{"model": model, "messages": messages, "stream": true,
    "keep_alive": "5m", "options": {"temperature": settings.temperature, "seed": seed,
      "num_ctx": settings.context, "num_predict": cap}}
  if settings.disableThinking: payload["think"] = %false
  if settings.topK > 0: payload["options"]["top_k"] = %settings.topK
  if settings.topP > 0: payload["options"]["top_p"] = %settings.topP
  if settings.stops.len > 0: payload["options"]["stop"] = %settings.stops
  if not format.isNil: payload["format"] = format
  let response = await guard(http.request(endpoint & "/api/chat", HttpPost,
    $payload, newHttpHeaders([("Content-Type", "application/json")])), deadline)
  if response.code != Http200:
    raise newException(IOError, "Ollama generation returned " & $response.code)
  let body = response.boundedBody(responseLimit)
  var buffer: string
  var reply: Reply
  while true:
    let (available, fragment) = await guard(body.read(), deadline)
    if not available: break
    buffer.add fragment
    var start = 0
    while true:
      let newline = buffer.find('\n', start)
      if newline < 0: break
      let line = buffer[start ..< newline].strip
      if line.len > 0 and decodeLine(line, reply, sink, cap): return reply
      start = newline + 1
    if start > 0: buffer = buffer[start .. ^1]
    if buffer.len > 128 * 1024:
      raise newException(IOError, "Ollama stream line exceeded the size limit")
  if buffer.strip.len > 0 and decodeLine(buffer, reply, sink, cap): return reply
  raise newException(IOError, "Ollama stream ended without a final usage record")

proc pull*(model: string; deadline: MonoTime): Future[void] {.async.} =
  ## called by the setup workflow after the user explicitly requests a download.
  let http = client()
  defer: http.close()
  let payload = %*{"model": model, "stream": false}
  let response = await guard(http.request(endpoint & "/api/pull", HttpPost, $payload,
    newHttpHeaders([("Content-Type", "application/json")])), deadline)
  if response.code != Http200:
    raise newException(IOError, "Ollama model download returned " & $response.code)
  let result = parseJson(await guard(response.boundedBody(responseLimit).readAll(), deadline))
  if result{"status"}.getStr != "success":
    raise newException(IOError, result{"error"}.getStr("Ollama did not finish the download."))
