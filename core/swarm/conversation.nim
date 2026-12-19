## Local text conversations. The verified-run workflow is a separate execution route.
import std/[algorithm, json, jsonutils, os, posix, strutils]
import std/tempfiles
import core/swarm/[ollama, puzzle, storage, workflow]

type
  TurnState* = enum queued, answered, stoppedTurn, failedTurn
  Turn* = object
    input*, response*, model*: string
    status*: TurnState
    outputTokens*, promptTokens*: int
    evalNs*: int64
  Conversation* = ref object
    version*: int
    turns*: seq[Turn]
  Preferences* = object
    version*, fps*, tokens*: int
    model*, workerModel*, inspectorModel*: string
    reduced*: bool

const defaultPreferences* = Preferences(version: 1, fps: 30, tokens: 4096,
  model: "qwen3.5:4b", workerModel: "qwen3.5:4b", inspectorModel: "qwen3.5:4b")

proc chatRoot*(): string =
  let state = getEnv("XDG_STATE_HOME")
  (if state.len > 0 and state.isAbsolute: state else: getHomeDir() / ".local" / "state") /
    "leswarm"

proc ensureChatRoot*(): string =
  result = chatRoot()
  if symlinkExists(result): raise newException(IOError, "LE SWARM state directory cannot be a symlink.")
  if not dirExists(result):
    createDir(result.parentDir)
    if posix.mkdir(result.cstring, Mode(0o700)) != 0 and not dirExists(result):
      raiseOSError(osLastError(), result)

proc freshConversation*(): string = createTempDir("chat-", "", ensureChatRoot())

proc conversationDir*(id: string): string =
  if not id.startsWith("chat-") or id.len notin 6..64 or
      not id.allCharsInSet({'a'..'z','A'..'Z','0'..'9','-'}):
    raise newException(ValueError, "Invalid conversation ID.")
  result = chatRoot() / id
  if symlinkExists(chatRoot()) or symlinkExists(result) or not dirExists(result):
    raise newException(IOError, "Conversation not found: " & id)

proc newConversation*(): Conversation = Conversation(version: 1)

proc saveConversation*(directory: string; item: Conversation) =
  var size = 0
  var first = item.turns.len
  while first > 0 and item.turns.len - first < 80:
    let turn = item.turns[first - 1]
    # JSON can expand escaped characters, so retain a conservative byte budget.
    let charge = ($(turn.toJson)).len
    if size + charge > 440_000: break
    dec first
    size += charge
  if first > 0: item.turns = item.turns[first .. ^1]
  directory.saveDocument(conversationFile, item[].toJson)

proc loadConversation*(directory: string): Conversation =
  let node = directory.loadDocument(conversationFile)
  if node{"version"}.getInt != 1:
    raise newException(ValueError, "Unsupported conversation version.")
  new(result)
  result[].fromJson(node)
  for turn in result.turns.mitems:
    if turn.status == queued: turn.status = stoppedTurn

proc loadPreferences*(): Preferences =
  result = defaultPreferences
  let root = chatRoot()
  if symlinkExists(root) or not fileExists(root / $preferencesFile): return
  let json = root.loadDocument(preferencesFile)
  if json{"version"}.getInt == 1:
    result.fromJson(json, Joptions(allowMissingKeys: true))
    if result.fps notin [30, 60]: result.fps = 30
    result.tokens = result.tokens.clamp(64, 4096)

proc savePreferences*(preferences: Preferences) =
  ensureChatRoot().saveDocument(preferencesFile, preferences.toJson)

proc eligibleChatModels*(installed: JsonNode): seq[string] =
  let models = installed{"models"}
  if models.isNil or models.kind != JArray: return
  var scored: seq[tuple[score: int, name: string]]
  for model in models:
    let name = model{"name"}.getStr
    try: discard modelInfo(installed, name, false)
    except ValueError: continue
    let capabilities = model{"capabilities"}
    if not capabilities.isNil and capabilities.kind == JArray and capabilities.len > 0:
      var completion = false
      for item in capabilities:
        if item.getStr == "completion": completion = true
      if not completion: continue
    let lower = name.toLowerAscii
    if (capabilities.isNil or capabilities.kind != JArray or capabilities.len == 0) and
        lower.contains("embed"): continue
    let size = model{"size"}.getBiggestInt
    let score = (if name == defaultModel: 100 else: 0) +
      (if lower.contains("instruct"): 20 else: 0) -
      (if lower.contains("coder") or lower.contains("embed"): 15 else: 0) -
      min(60, (size div 250_000_000).int)
    scored.add (score, name)
  scored.sort(proc(a,b: (int,string)): int =
    result = cmp(b[0], a[0])
    if result == 0: result = cmp(a[1], b[1]))
  for item in scored: result.add item.name

proc selectChatModel*(installed: JsonNode; preferred: string): string =
  let choices = installed.eligibleChatModels
  if preferred in choices: preferred
  elif choices.len > 0: choices[0]
  else: ""

proc messages*(item: Conversation; current: string): JsonNode =
  let system = "You are LE SWARM, a local conversational assistant. Answer the current message " &
    "and use relevant context from earlier messages. Be direct. You can explain, write, plan, and " &
    "reason in text. You have no file, shell, web, device, or external messaging tools. Never " &
    "claim to have taken an external action. If asked to take an external action, explain that " &
    "limit and offer help in text. Reply in readable plain text."
  result = %*[{"role": "system", "content": system}]
  var remaining = max(0, 7000 - system.len - current.len)
  var start = item.turns.len
  while start > 0:
    let turn = item.turns[start - 1]
    let cost = turn.input.len + turn.response.len + 48
    if cost > remaining: break
    remaining -= cost
    dec start
  for i in start ..< item.turns.len:
    let turn = item.turns[i]
    if turn.status == answered and turn.response.len > 0:
      result.add %*{"role": "user", "content": turn.input}
      result.add %*{"role": "assistant", "content": turn.response}
  result.add %*{"role": "user", "content": current}

proc externalAction*(text: string): string =
  var input = text.strip.toLowerAscii
  for prefix in ["can you ", "could you ", "please "]:
    if input.startsWith(prefix): input = input[prefix.len .. ^1]
  for prefix in ["run the command ", "run this command ", "execute this shell ", "execute the shell ",
      "browse the web", "search the web", "look up online", "delete my ", "edit my files",
      "send an email", "send this email", "send an sms", "open my browser", "install this package",
      "modify my repository", "commit these changes", "check my calendar", "set a reminder"]:
    if input.startsWith(prefix):
      return "I can help with the objective in text. This conversation has no shell, file, web, or messaging access."

proc directList*(text: string): string =
  ## An unambiguous operation with a literal list needs no model or examples.
  let opening = text.find('[')
  if opening <= 0: return
  var intent = text[0 ..< opening].strip(chars = {' ', '\t', ':', '\n'}).toLowerAscii
  if intent.startsWith("please "): intent = intent["please ".len .. ^1]
  let step = case intent
    of "sort", "sort ascending", "sort this list": "sort"
    of "sort descending": "sort_desc"
    of "reverse", "reverse this list": "reverse"
    of "sum", "sum this list", "sum of", "add up": "sum"
    of "count", "count the items in": "count"
    of "minimum of", "min": "min"
    of "maximum of", "max": "max"
    of "deduplicate", "remove duplicates from": "unique"
    else: ""
  if step.len == 0: return
  let closing = text.rfind(']')
  if closing < opening or text[closing + 1 .. ^1].strip notin ["", ".", "?"]: return
  try:
    let values = parseExamples(%*[{"input": parseJson(text[opening .. closing]),
      "expected": []}])[0].input
    let output = operation(step).execute(Value(scalar: false, items: values))
    result = $output.toWire
  except CatchableError as error:
    result = "I couldn't apply " & step & " to that list. " & error.msg
