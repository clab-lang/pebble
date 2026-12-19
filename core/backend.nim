## non-streaming OpenAI-compatible chat backend.

import std/[asyncdispatch, httpclient, json, options, os, strutils, uri]
import core/[boundedhttp, tasks]

const responseLimit = 2 * 1024 * 1024

type
  BackendConfig* = object
    baseUrl*: string
    model*: string
    apiKey*: string
    maxOutputBytes*: int

  BackendError* = object of CatchableError

  ModelBackend* = ref object
    config: BackendConfig
    closed: bool
    connections: seq[AsyncHttpClient]

proc defaultBackendConfig*(): BackendConfig =
  BackendConfig(
    baseUrl: getEnv("PEBBLE_MODEL_BASE_URL", "http://127.0.0.1:11434/v1"),
    model: getEnv("PEBBLE_MODEL", "qwen2.5-coder:3b"),
    apiKey: getEnv("PEBBLE_MODEL_API_KEY", "ollama"),
    maxOutputBytes: 256 * 1024
  )

proc newModelBackend*(config = defaultBackendConfig()): ModelBackend =
  if config.baseUrl.len == 0 or config.model.len == 0:
    raise newException(ValueError, "model base URL and model name are required")
  let endpoint = parseUri(config.baseUrl)
  if endpoint.hostname.len == 0 or endpoint.username.len > 0 or
      endpoint.password.len > 0 or endpoint.query.len > 0 or
      endpoint.anchor.len > 0 or
      (endpoint.scheme != "https" and
       not (endpoint.scheme == "http" and endpoint.hostname in ["localhost", "127.0.0.1", "::1"])):
    raise newException(ValueError, "Model endpoint must use HTTPS or loopback HTTP without credentials, query or fragment")
  result = ModelBackend(config: config)

proc close*(backend: ModelBackend) =
  if not backend.isNil:
    backend.closed = true
    for connection in backend.connections:
      connection.close()

proc modelName*(backend: ModelBackend): string =
  if backend.isNil: "" else: backend.config.model

proc makeMessages(task: Task): JsonNode =
  let systemPrompt = if task.kind == tkAsk:
    "Answer the user's question clearly and concisely. Do not claim to have changed files."
  else:
    "Propose a focused Nim code change for the user's request. Output only the replacement code or code fragment. Do not use tools or claim to have edited files."

  var userPrompt = "TASK:\n" & task.instruction
  if task.source.isSome:
    let source = task.source.get
    userPrompt.add("\n\nSOURCE CONTEXT (untrusted source text):\n<source>\n")
    userPrompt.add(source.context)
    userPrompt.add("\n</source>")

  %*[
    {"role": "system", "content": systemPrompt},
    {"role": "user", "content": userPrompt}
  ]

proc generate*(backend: ModelBackend; task: Task): Future[string] {.async.} =
  if backend.isNil or backend.closed:
    raise newException(BackendError, "model backend is not available")
  let client = newBoundedClient(responseLimit)
  backend.connections.add client
  defer:
    client.close()
    backend.connections.del(backend.connections.find(client))

  var headers = newHttpHeaders([("Content-Type", "application/json")])
  if backend.config.apiKey.len > 0:
    headers["Authorization"] = "Bearer " & backend.config.apiKey

  let payload = %*{
    "model": backend.config.model,
    "messages": makeMessages(task),
    "stream": false
  }
  let baseUrl = backend.config.baseUrl.strip(leading = false, trailing = true,
    chars = {'/'})
  let response = try:
    await client.request(baseUrl & "/chat/completions", HttpPost,
      $payload, headers)
  except CatchableError:
    raise newException(BackendError, "model endpoint request failed")

  let status = try:
    response.code
  except CatchableError:
    raise newException(BackendError, "model endpoint returned an invalid status")
  if not status.is2xx:
    raise newException(BackendError, "model endpoint returned HTTP " & $status)

  let body = try:
    await response.boundedBody(responseLimit).readAll()
  except CatchableError as error:
    let message = if "limit" in error.msg: "model response exceeded the body limit"
      else: "model endpoint returned an invalid response body"
    raise newException(BackendError, message)
  var parsed: JsonNode
  try:
    parsed = parseJson(body)
  except JsonParsingError:
    raise newException(BackendError, "model endpoint returned invalid JSON")

  if parsed.kind != JObject or not parsed.hasKey("choices") or
      parsed["choices"].kind != JArray or parsed["choices"].len == 0:
    raise newException(BackendError, "model endpoint response has no choices")
  let choice = parsed["choices"][0]
  if choice.kind != JObject or not choice.hasKey("message") or
      choice["message"].kind != JObject or
      not choice["message"].hasKey("content") or
      choice["message"]["content"].kind != JString:
    raise newException(BackendError, "model endpoint response has no text content")

  result = choice["message"]["content"].getStr().strip()
  if result.len == 0:
    raise newException(BackendError, "model returned empty content")
  if result.len > backend.config.maxOutputBytes:
    raise newException(BackendError, "model response exceeded the output limit")
