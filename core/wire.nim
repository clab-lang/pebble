## JSON request validation and response serialization for API v1.

import std/[json, options, parseutils, strutils]
import core/tasks

type
  WireError* = object of CatchableError
    httpStatus*: int
    errorCode*: string

proc fail(status: int; code, message: string) {.noreturn.} =
  var error = newException(WireError, message)
  error.httpStatus = status
  error.errorCode = code
  raise error

proc requireObject(node: JsonNode; name: string): JsonNode =
  if node.kind != JObject:
    fail(400, "invalid_request", name & " must be an object")
  node

proc requireString(node: JsonNode; name: string; maxLength: int): string =
  if node.kind != JString:
    fail(400, "invalid_request", name & " must be a string")
  result = node.getStr().strip()
  if result.len == 0 or result.len > maxLength:
    fail(400, "invalid_request", name & " is empty or too long")

proc requireInt(node: JsonNode; name: string): int =
  if node.kind != JInt or node.getInt() < 0:
    fail(400, "invalid_request", name & " must be a nonnegative integer")
  result = node.getInt()

proc required(node: JsonNode; key, parent: string): JsonNode =
  if not node.hasKey(key):
    fail(400, "invalid_request", parent & "." & key & " is required")
  node[key]

proc parseSource(node: JsonNode): TaskSource =
  discard requireObject(node, "source")
  result.documentUri = requireString(required(node, "documentUri", "source"),
    "source.documentUri", 4096)
  result.documentVersion = requireInt(required(node, "documentVersion", "source"),
    "source.documentVersion")

  let rangeNode = requireObject(required(node, "directiveRange", "source"),
    "source.directiveRange")
  result.directiveRange = TaskRange(
    startLine: requireInt(required(rangeNode, "startLine", "source.directiveRange"),
      "source.directiveRange.startLine"),
    startCharacter: requireInt(required(rangeNode, "startCharacter", "source.directiveRange"),
      "source.directiveRange.startCharacter"),
    endLine: requireInt(required(rangeNode, "endLine", "source.directiveRange"),
      "source.directiveRange.endLine"),
    endCharacter: requireInt(required(rangeNode, "endCharacter", "source.directiveRange"),
      "source.directiveRange.endCharacter")
  )
  if result.directiveRange.endLine < result.directiveRange.startLine or
      (result.directiveRange.endLine == result.directiveRange.startLine and
       result.directiveRange.endCharacter < result.directiveRange.startCharacter):
    fail(400, "invalid_request", "source.directiveRange end precedes start")

  if node.hasKey("context"):
    if node["context"].kind != JString:
      fail(400, "invalid_request", "source.context must be a string")
    result.context = node["context"].getStr()
  if result.context.len > 64 * 1024:
    fail(413, "request_too_large", "source.context exceeds 65536 bytes")
  if node.hasKey("contextHash"):
    result.contextHash = requireString(node["contextHash"], "source.contextHash", 128)

proc parseSubmitRequest*(body: string): tuple[requestId: string,
    instruction: string, kind: TaskKind, source: Option[TaskSource]] =
  if body.len > 1024 * 1024:
    fail(413, "request_too_large", "request body exceeds 1 MiB")
  var root: JsonNode
  try:
    root = parseJson(body)
  except JsonParsingError:
    fail(400, "invalid_json", "request body is not valid JSON")
  discard requireObject(root, "request")

  result.requestId = requireString(required(root, "clientRequestId", "request"),
    "clientRequestId", 128)
  result.instruction = requireString(required(root, "instruction", "request"),
    "instruction", 16 * 1024)
  let kindName = requireString(required(root, "kind", "request"), "kind", 16)
  case kindName
  of "implement": result.kind = tkImplement
  of "ask": result.kind = tkAsk
  else: fail(400, "invalid_request", "kind must be 'implement' or 'ask'")

  if root.hasKey("source"):
    result.source = some(parseSource(root["source"]))
  else:
    result.source = none(TaskSource)

proc taskKindName*(kind: TaskKind): string =
  case kind
  of tkImplement: "implement"
  of tkAsk: "ask"

proc taskStateName*(state: TaskState): string =
  case state
  of tsQueued: "queued"
  of tsProcessing: "processing"
  of tsAwaitingReview: "awaitingReview"
  of tsCompleted: "completed"
  of tsAccepted: "accepted"
  of tsDeclined: "declined"
  of tsFailed: "failed"
  of tsCancelled: "cancelled"

proc sourceJson(source: TaskSource; includeContext: bool): JsonNode =
  result = %*{
    "documentUri": source.documentUri,
    "documentVersion": source.documentVersion,
    "directiveRange": {
      "startLine": source.directiveRange.startLine,
      "startCharacter": source.directiveRange.startCharacter,
      "endLine": source.directiveRange.endLine,
      "endCharacter": source.directiveRange.endCharacter
    }
  }
  if source.contextHash.len > 0:
    result["contextHash"] = %source.contextHash
  if includeContext:
    result["context"] = %source.context

proc taskJson*(task: Task; includeContext = false): JsonNode =
  result = %*{
    "id": $task.id,
    "kind": task.kind.taskKindName,
    "instruction": task.instruction,
    "state": task.state.taskStateName,
    "attempt": task.attempt
  }
  if task.requestId.isSome:
    result["clientRequestId"] = %task.requestId.get
  if task.source.isSome:
    result["source"] = sourceJson(task.source.get, includeContext)
  if task.result.isSome:
    if task.kind == tkAsk:
      result["answer"] = %task.result.get
    else:
      result["proposal"] = %task.result.get
  if task.rejectionReason.isSome:
    result["error"] = %task.rejectionReason.get

proc taskListJson*(tasks: openArray[Task]): JsonNode =
  result = newJObject()
  result["tasks"] = newJArray()
  for task in tasks:
    result["tasks"].add(task.taskJson())

proc errorJson*(code, message: string): JsonNode =
  %*{"error": {"code": code, "message": message}}

proc healthJson*(modelName: string): JsonNode =
  %*{
    "protocolVersion": "1",
    "ready": true,
    "model": modelName
  }

proc parseTaskId*(text: string): uint64 =
  if text.len == 0 or text.len > 20:
    fail(400, "invalid_request", "task ID must be a decimal uint64 string")
  var value: uint64
  try:
    let consumed = parseBiggestUInt(text, value)
    if consumed != text.len or value == 0:
      fail(400, "invalid_request", "task ID must be a positive decimal uint64 string")
  except ValueError:
    fail(400, "invalid_request", "task ID must be a positive decimal uint64 string")
  value
