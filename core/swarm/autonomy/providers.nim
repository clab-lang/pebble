## OpenAI-compatible provider for explicitly configured loopback model servers.
import std/[asyncdispatch, httpclient, json, monotimes, strutils, uri]
import core/boundedhttp
import core/swarm/ollama

const responseLimit = 512 * 1024

type CompatibleProvider* = object
  base*: string

proc compatibleProvider*(base: string): CompatibleProvider =
  let url = parseUri(base)
  if url.scheme != "http" or url.hostname != "127.0.0.1" or url.port.len == 0 or
      url.username.len > 0 or url.password.len > 0 or url.query.len > 0 or url.anchor.len > 0:
    raise newException(ValueError, "Use an explicit loopback HTTP endpoint with port, such as http://127.0.0.1:8080/v1.")
  CompatibleProvider(base: base.strip(trailing = true, leading = false, chars = {'/'}))

proc readWithin[T](future: Future[T]; deadline: MonoTime): Future[T] {.async.} =
  while not future.finished:
    checkStop(deadline)
    discard await future.withTimeout(40)
  checkStop(deadline)
  return future.read()

proc request(provider: CompatibleProvider; endpoint: string; payload: JsonNode;
    deadline: MonoTime): Future[JsonNode] {.async.} =
  let client = newBoundedClient(responseLimit)
  defer: client.close()
  let answer = if payload.isNil: await client.get(provider.base & endpoint).readWithin(deadline)
    else: await client.request(provider.base & endpoint, HttpPost, $payload,
      newHttpHeaders([("Content-Type", "application/json")])).readWithin(deadline)
  if answer.code != Http200:
    raise newException(IOError, "Compatible provider returned " & $answer.code)
  return parseJson(await answer.boundedBody(responseLimit).readAll().readWithin(deadline))

proc discover*(provider: CompatibleProvider; deadline: MonoTime): Future[seq[string]] {.async.} =
  let answer = await provider.request("/models", nil, deadline)
  let models = answer{"data"}
  if models.isNil or models.kind != JArray:
    raise newException(ValueError, "Compatible provider returned an invalid model list.")
  for model in models:
    let tag = model{"id"}.getStr
    if tag.len in 1..180: result.add tag

proc generate*(provider: CompatibleProvider; model: string; messages: JsonNode; cap: int;
    deadline: MonoTime): Future[Reply] {.async.} =
  let payload = %*{"model":model, "messages":messages, "max_tokens":cap,
    "temperature":0.2, "stream":false, "response_format":{"type":"json_object"}}
  let answer = await provider.request("/chat/completions", payload, deadline)
  let choices = answer{"choices"}
  if choices.isNil or choices.kind != JArray or choices.len == 0:
    raise newException(IOError, "Compatible provider returned no choices.")
  result.text = choices[0]{"message", "content"}.getStr
  result.doneReason = choices[0]{"finish_reason"}.getStr
  result.promptTokens = answer{"usage", "prompt_tokens"}.getInt
  result.outputTokens = answer{"usage", "completion_tokens"}.getInt(cap)
  if result.outputTokens notin 0..cap or result.promptTokens < 0:
    raise newException(IOError, "Compatible provider reported invalid token usage.")
