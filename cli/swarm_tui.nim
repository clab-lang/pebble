## Terminal input and session controls. Rendering runs on its own frame clock.
import std/[algorithm, asyncdispatch, base64, json, monotimes, os, strutils, terminal, times, unicode]
import posix
import posix/termios
import cli/[swarm_canvas, swarm_dashboard]
import core/swarm/[conversation, ollama, puzzle, search, storage, workflow]
import core/swarm/autonomy/[runner, cascade, computation]
from core/swarm/autonomy/tools import Permission, readOnly, editing, commands, workspace

type
  Flight = ref object
    deck: Dashboard
    directory: string
    lock: cint
    task: Future[void]
    paused, closing, stopped, dirty, probe: bool
    inputHistory: seq[string]
    historyPosition: int
    unsent: string
    pauseAfter: int
    objectiveRoot: string
    objectiveMode: IntelligenceMode
    objectivePermission: Permission
    objectiveCheck: seq[string]
    objectiveEnabled, objectiveCascade: bool
  InputBuffer = object
    bytes: string
    changed: MonoTime
    pasted: bool

proc refreshHistory(deck: Dashboard) =
  var paths: seq[tuple[stamp: times.Time, name: string]]
  for root in [stateRoot, chatRoot(), chatRoot() / "objectives"]:
    if symlinkExists(root): continue
    let (pattern, filename) = if root == stateRoot: ("run-*", $checkpointFile)
      elif root == chatRoot(): ("chat-*", $conversationFile)
      else: ("objective-*", $objectiveFile)
    for path in walkDirs(root / pattern):
      try: paths.add (getLastModificationTime(path / filename), path.extractFilename)
      except CatchableError: discard
  paths.sort(proc(a, b: (times.Time, string)): int = cmp(b[0], a[0]))
  deck.history.setLen(0)
  for item in paths[0 ..< min(paths.len, 60)]:
    try:
      if item.name.startsWith("objective-"):
        let run = sessionPath(item.name).loadObjective
        deck.history.add (id: item.name, title: run.goal.splitLines()[0], state: $run.state)
      elif item.name.startsWith("chat-"):
        let conversation = conversationDir(item.name).loadConversation
        let title = if conversation.turns.len == 0: "Conversation" else: conversation.turns[0].input
        deck.history.add (id: item.name, title: title.splitLines()[0], state: "chat")
      else:
        let session = sessionDir(item.name).load
        deck.history.add (id: item.name, title: session.puzzle.objective, state: $session.status)
    except CatchableError: discard
  deck.historyIndex = min(deck.historyIndex, max(0, deck.history.high))

proc sampleHardware(deck: Dashboard) =
  deck.ram.capacity = 0
  try:
    var total, available: int64
    for row in lines("/proc/meminfo"):
      if row.startsWith("MemTotal:"): total = parseBiggestInt(strutils.splitWhitespace(row)[1])
      elif row.startsWith("MemAvailable:"): available = parseBiggestInt(strutils.splitWhitespace(row)[1])
    if total > 0: deck.ram = Hardware(used: ((total - available) div 1024).int,
      capacity: (total div 1024).int)
  except CatchableError: discard
  deck.gpu.setLen(0)
  for path in walkDirs("/sys/class/drm/card*"):
    let device = path / "device"
    if not fileExists(device / "gpu_busy_percent"): continue
    try:
      deck.gpu.add Hardware(name: path.extractFilename,
        busy: parseInt(strutils.strip(readFile(device / "gpu_busy_percent"))),
        used: (parseBiggestInt(strutils.strip(readFile(device / "mem_info_vram_used"))) div 1048576).int,
        capacity: (parseBiggestInt(strutils.strip(readFile(device / "mem_info_vram_total"))) div 1048576).int)
    except CatchableError: discard
  deck.gpu.sort(proc(a, b: Hardware): int = cmp(a.name, b.name))

proc frames(flight: Flight) {.async.} =
  var previous: Canvas
  var lastTick: MonoTime
  while not flight.stopped:
    let now = getMonoTime()
    let width = max(1, terminalWidth())
    let height = max(1, terminalHeight())
    let moving = flight.deck.panel == Panel.flight and not flight.deck.preferences.reduced
    if flight.dirty or moving or (now - lastTick).inMilliseconds >= 1000 or
        width != previous.width or height != previous.height:
      flight.dirty = false
      lastTick = now
      let current = flight.deck.frame(width, height, now)
      let outBytes = current.changes(previous)
      if outBytes.len > 0:
        stdout.write outBytes
        stdout.flushFile()
      previous = current
    let interval = if moving or flight.deck.chatBusy:
        (if flight.deck.preferences.fps == 60: 17 else: 33)
      else: 50
    await sleepAsync(max(1, interval - (getMonoTime() - now).inMilliseconds.int))

proc readTask(path: string): Puzzle =
  if getFileSize(path) > 8192: raise newException(ValueError, "Task file exceeds 8192 bytes.")
  parsePuzzle(parseFile(path))

proc taskFromInput(command, draft: string): Puzzle =
  if command.startsWith("{"):
    let node = parseJson(command)
    if node.kind != JObject: raise newException(ValueError, "Expected a JSON task object.")
    if not node.hasKey("id"): node["id"] = %"terminal-task"
    return parsePuzzle(node)
  let pieces = command.split('|', maxsplit = 1)
  if pieces.len == 1 and draft.len == 0: raise newException(ValueError, "Provide verification examples.")
  let objective = if pieces.len == 2: strutils.strip(pieces[0]) else: draft
  let examples = newJArray()
  for row in pieces[^1].split(';'):
    let values = row.split("=>", maxsplit = 1)
    if values.len != 2: raise newException(ValueError, "Use [input] => [expected] for each case.")
    examples.add %*{"input": parseJson(strutils.strip(values[0])), "expected": parseJson(strutils.strip(values[1]))}
  parsePuzzle(%*{"id": "terminal-task", "objective": objective, "examples": examples})

proc adopt(flight: Flight; directory: string; session: Session; lock: cint) =
  let deck = flight.deck
  if flight.lock >= 0: flight.lock.release()
  flight.directory = directory
  flight.lock = lock
  deck.session = session
  deck.objective = nil
  deck.conversation = nil
  deck.chatOffset = 0
  deck.id = directory.extractFilename
  deck.profile = session.profile
  deck.strategy = session.strategy
  deck.budget = session.budget
  deck.limits = session.searchLimits
  deck.events.setLen(0)
  deck.search = if session.searches.len > 0: session.searches[^1] else: SearchStats()
  deck.exchange = nil
  deck.index = 0
  deck.offset = 0
  deck.panel = Panel.flight
  deck.refreshHistory()

proc stage(flight: Flight; puzzle: Puzzle) =
  let deck = flight.deck
  let session = newSession(puzzle, deck.strategy, deck.profile, deck.budget,
    newJObject(), deck.limits)
  let directory = createSessionDir()
  let lock = directory.acquire()
  try: directory.save(session)
  except CatchableError:
    lock.release()
    raise
  flight.adopt(directory, session, lock)

proc resetFlight(flight: Flight) =
  if flight.lock >= 0: flight.lock.release()
  flight.lock = -1
  flight.directory = ""
  let deck = flight.deck
  deck.session = nil
  deck.conversation = nil
  deck.objective = nil
  deck.id = ""
  deck.chatOffset = 0
  deck.events.setLen(0)
  deck.exchange = nil
  deck.panel = Panel.flight
  deck.editing = true
  deck.objectiveDraft = ""
  deck.notice = ""

proc adoptChat(flight: Flight; path: string; lock: cint; conversation: Conversation) =
  flight.resetFlight()
  flight.directory = path
  flight.lock = lock
  flight.deck.conversation = conversation
  flight.deck.id = path.extractFilename
  for turn in conversation.turns:
    if turn.input notin flight.inputHistory: flight.inputHistory.add turn.input
  flight.historyPosition = flight.inputHistory.len

proc restore(flight: Flight; id: string) =
  let conversational = id.startsWith("chat-")
  let directory = if conversational: conversationDir(id) else: sessionDir(id)
  if directory == flight.directory:
    flight.deck.panel = Panel.flight
    flight.deck.editing = conversational
    return
  let lock = directory.acquire()
  if conversational:
    var conversation: Conversation
    try: conversation = directory.loadConversation
    except CatchableError:
      lock.release()
      raise
    flight.adoptChat(directory, lock, conversation)
    return
  var session: Session
  try:
    session = directory.load()
    if session.status == running:
      session.status = paused
      session.reason = "Recovered checkpoint. Press r to resume."
  except CatchableError:
    lock.release()
    raise
  flight.adopt(directory, session, lock)

proc launch(flight: Flight) =
  let deck = flight.deck
  let session = deck.session
  if not flight.task.isNil: return
  if session.isNil:
    deck.editing = true
    deck.notice = "Enter an objective, then supply verification examples."
    return
  if session.status in {RunStatus.verified, exhausted}:
    deck.notice = "Enter a new objective to start another run."
    return
  if session.deadlineMs == 0:
    session.models = identities(deck.installed, session.strategy, session.profile)
  elif session.strategy.usesOllama:
    session.refreshModels(deck.installed)
  clearCancellation()
  deck.notice = ""
  deck.panel = Panel.flight
  let directory = flight.directory
  let saveSession: SessionSink = proc(current: Session) =
    directory.save(current)
    if current.status != running:
      deck.add(if current.status == verified: completed else: checkpoint, hub, current.reason)
    flight.dirty = true
  let onAttempt: AttemptSink = proc(attempt: Attempt; number, total: int) =
    let station = if attempt.role == "inspector": inspector else: worker
    if attempt.state == reserved:
      deck.add(dispatch, station, attempt.role.capitalizeAscii & " request " & $number & "/" & $total)
    else:
      deck.add(candidate, station, attempt.role.capitalizeAscii & " · " & $attempt.state &
        " · " & $attempt.passed & "/" & $session.puzzle.examples.len & " verified")
    flight.dirty = true
  let onSearch: SearchSink = proc(stats: SearchStats) =
    if stats.depth != deck.search.depth or stats.improvementCount != deck.search.improvementCount:
      deck.add(branch, solver, "Depth " & $stats.depth & " · " & $stats.tested & " nodes" &
        " · " & $max(0, stats.bestPassed) & "/" & $session.puzzle.examples.len & " verified")
    deck.search = stats
    flight.dirty = true
  let generate: Generator = proc(model: string; messages, format: JsonNode; seed, cap: int;
      deadline: MonoTime): Future[Reply] =
    deck.exchange = messages
    productionGenerate(model, messages, format, seed, cap, deadline)
  flight.task = session.execute(generate, saveSession, onAttempt, flight.pauseAfter,
    observeSearch = onSearch, pause = proc(): bool = flight.paused)

proc copyToClipboard(text: string): bool =
  if text.len == 0: return false
  let encoded = base64.encode(text)
  let sequence = "\e]52;c;" & encoded & "\a"
  if getEnv("TMUX").len > 0:
    stdout.write "\ePtmux;" & sequence.replace("\e", "\e\e") & "\e\\"
  else:
    stdout.write sequence
  stdout.flushFile()
  true

proc selectedText(deck: Dashboard): string =
  if not deck.selecting or deck.copyLines.len == 0: return
  var r0 = deck.selectRowA.clamp(0, deck.copyLines.high)
  var c0 = max(0, deck.selectColA)
  var r1 = deck.selectRowB.clamp(0, deck.copyLines.high)
  var c1 = max(0, deck.selectColB)
  if r0 > r1 or (r0 == r1 and c0 > c1):
    swap(r0, r1)
    swap(c0, c1)
  for row in r0..r1:
    let runes = deck.copyLines[row].toRunes
    let first = if row == r0: min(c0, runes.len) else: 0
    let last = if row == r1: min(runes.len, c1 + 1) else: runes.len
    if last > first:
      result.add $runes[first ..< last]
    if row < r1: result.add '\n'

proc copyLastResponse(flight: Flight) =
  let deck = flight.deck
  if deck.conversation.isNil or deck.conversation.turns.len == 0:
    raise newException(ValueError, "Nothing to copy yet.")
  for i in countdown(deck.conversation.turns.high, 0):
    let response = deck.conversation.turns[i].response
    if response.len > 0:
      if copyToClipboard(response):
        deck.notice = "Copied reply to clipboard."
      return
  raise newException(ValueError, "Nothing to copy yet.")

proc close(flight: Flight) =
  flight.closing = true
  if not flight.task.isNil: interrupt()

proc pause(flight: Flight) =
  if flight.deck.chatBusy:
    interrupt()
  elif not flight.task.isNil:
    flight.paused = true
    flight.deck.paused = true
    flight.deck.notice = "Pausing at the next checkpoint…"

proc config(flight: Flight; strategy: Strategy; profile: Profile; limits: SearchLimits) =
  let deck = flight.deck
  let staged = not deck.session.isNil and deck.session.deadlineMs == 0
  if not flight.task.isNil:
    raise newException(ValueError, "Pause or cancel before changing settings.")
  let models = identities(deck.installed, strategy, profile)
  if staged:
    deck.session.strategy = strategy
    deck.session.profile = profile
    deck.session.searchLimits = limits
    deck.session.models = models
    flight.directory.save(deck.session)
  deck.strategy = strategy
  deck.profile = profile
  deck.limits = limits
  deck.notice = if staged or deck.session.isNil: "Run settings updated."
    else: "Settings saved for the next objective."

proc chooseModel(flight: Flight; name: string) =
  let deck = flight.deck
  if name notin deck.installed.eligibleChatModels:
    raise newException(ValueError, "Choose an installed local text model.")
  deck.preferences.model = name
  deck.chatModel = name
  deck.preferences.savePreferences()
  deck.notice = "Conversation model: " & name

proc chooseSwarm(flight: Flight; name: string) =
  let deck = flight.deck
  if not flight.task.isNil:
    raise newException(ValueError, "Stop the current request before changing models.")
  let choices = deck.installed.eligibleChatModels
  let selected = if name == "auto": deck.installed.selectChatModel(deck.preferences.model)
    elif name.len == 0:
      (if choices.len > 0: choices[(choices.find(deck.profile.worker) + 1) mod choices.len] else: "")
    else: name
  if selected notin choices:
    raise newException(ValueError, "Choose an installed local text model from Settings.")
  var profile = deck.profile
  profile.strict = false
  profile.worker = selected
  profile.inspector = selected
  flight.config(deck.strategy, profile, deck.limits)
  deck.preferences.workerModel = selected
  deck.preferences.inspectorModel = selected
  deck.preferences.savePreferences()
  deck.notice = "Swarm worker and inspector: " & selected

proc cycleAgent(flight: Flight; role: string) =
  let deck = flight.deck
  let choices = deck.installed.eligibleChatModels
  if choices.len == 0:
    raise newException(ValueError, "No installed local text models found.")
  var profile = deck.profile
  let current = if role == "worker": profile.worker else: profile.inspector
  let selected = choices[(choices.find(current) + 1) mod choices.len]
  profile.strict = false
  if role == "worker": profile.worker = selected
  else: profile.inspector = selected
  flight.config(deck.strategy, profile, deck.limits)
  deck.preferences.workerModel = profile.worker
  deck.preferences.inspectorModel = profile.inspector
  deck.preferences.savePreferences()
  deck.notice = role.capitalizeAscii & ": " & selected

proc cycleModel(flight: Flight) =
  let deck = flight.deck
  let names = deck.installed.eligibleChatModels
  if names.len == 0: raise newException(ValueError, "No eligible local text models found. Open /setup.")
  flight.chooseModel(names[(names.find(deck.chatModel) + 1) mod names.len])

proc stream(flight: Flight; directory: string; thread: Conversation; model: string;
    messages: JsonNode; budget, seconds: int) {.async.} =
  let deck = flight.deck
  let index = thread.turns.high
  var lastPacket = getMonoTime() - initDuration(seconds = 1)
  let sink: TokenSink = proc(text: string) =
    thread.turns[index].response.add text
    flight.dirty = true
    let now = getMonoTime()
    if (now - lastPacket).inMilliseconds >= 360:
      deck.add(transmission, worker, "Assistant is streaming")
      lastPacket = now
  try:
    let reply = await chat(model, messages, nil, deck.budget.seed, budget,
      getMonoTime() + initDuration(seconds = seconds), sink,
      InferenceOptions(temperature: 0.45, context: 8192, disableThinking: true))
    let turn = addr thread.turns[index]
    if reply.text.strip.len == 0:
      turn.status = failedTurn
      turn.response = "The local model returned no text. Try again or choose another model in Settings."
    else:
      turn.status = answered
      turn.response = reply.text
      turn.outputTokens = reply.outputTokens
      turn.promptTokens = reply.promptTokens
      turn.evalNs = reply.evalNs
      if reply.doneReason == "length":
        deck.notice = "Response reached its token limit. Ask to continue."
      deck.add(completed, hub, "Response complete")
  except Stopped:
    thread.turns[index].status = stoppedTurn
    deck.notice = if cancelled(): "Response stopped." else: "Response time limit reached."
    deck.add(checkpoint, hub, deck.notice)
  except CatchableError as error:
    thread.turns[index].status = failedTurn
    if thread.turns[index].response.len == 0:
      thread.turns[index].response = "The local model could not answer. " & error.msg
    deck.notice = "Inference failed. Check the model in Settings."
  finally:
    deck.chatBusy = false
    flight.dirty = true
    directory.saveConversation(thread)

proc sendMessage(flight: Flight; input: string) =
  let deck = flight.deck
  let limitation = externalAction(input)
  let direct = if limitation.len == 0: computation.compute(input) else: ""
  let local = if limitation.len > 0: limitation else: direct
  let model = deck.installed.selectChatModel(deck.preferences.model)
  if model.len == 0 and local.len == 0:
    deck.panel = settings
    flight.probe = true
    raise newException(ValueError, "Finish local model setup, then press Enter to retry your message.")
  if deck.conversation.isNil:
    let path = freshConversation()
    let lock = path.acquire()
    flight.adoptChat(path, lock, newConversation())
  let thread = deck.conversation
  let context = thread.messages(input)
  thread.turns.add Turn(input: input, response: local,
    model: (if local.len == 0: model else: ""),
    status: (if local.len > 0: answered else: queued))
  flight.directory.saveConversation(thread)
  deck.panel = Panel.flight
  deck.chatOffset = 0
  deck.editing = true
  if local.len > 0:
    if direct.len > 0: deck.add(completed, hub, "Local operation complete")
    return
  clearCancellation()
  deck.chatModel = model
  deck.exchange = context
  deck.chatBusy = true
  deck.add(dispatch, worker, "Message sent to " & model)
  flight.task = flight.stream(flight.directory, thread, model, context,
    deck.preferences.tokens, deck.budget.seconds)

proc taskJson(input: string): bool =
  if not input.startsWith("{"): return false
  try:
    let node = parseJson(input)
    result = node.kind == JObject and node.hasKey("objective") and node.hasKey("examples")
  except JsonParsingError:
    result = input.contains("\"objective\"") and input.contains("\"examples\"")

proc installModel(flight: Flight) {.async.} =
  let deck = flight.deck
  deck.notice = "Downloading the 400 MB local model. Ctrl+C to stop waiting."
  try:
    await pull(defaultModel, getMonoTime() + initDuration(minutes = 20))
    deck.installed = await catalog("/api/tags", getMonoTime() + initDuration(seconds = 2))
    deck.providerOnline = true
    deck.chatModel = deck.installed.selectChatModel(deck.preferences.model)
    deck.panel = Panel.flight
    deck.editing = true
    deck.notice = "Local model ready. Type a message."
  except Stopped:
    deck.notice = "Stopped waiting for the download. /setup refreshes the model list."
  except CatchableError as error:
    deck.notice = error.msg
  finally:
    flight.dirty = true

proc remember(flight: Flight; input: string) =
  if flight.inputHistory.len == 0 or flight.inputHistory[^1] != input:
    flight.inputHistory.add input
    if flight.inputHistory.len > 80: flight.inputHistory.delete(0)
  flight.historyPosition = flight.inputHistory.len
  flight.unsent = ""

proc objectiveTask(flight: Flight; run: Objective; path: string) {.async.} =
  let deck = flight.deck
  try:
    await run.execute(path, deck.installed, observe = proc(event: JsonNode) =
      let kind = event{"kind"}.getStr
      let station = if kind == "check": verifier
        else:
          case event{"stage"}.getStr
          of "architect": solver
          of "reviewer": inspector
          of "repairer": repairs
          else: worker
      deck.add((if kind == "dispatch": dispatch
        elif kind in ["verified", "delivered", "unitVerified"]: completed
        elif kind == "decompose": branch
        elif kind == "diagnostic": diagnosticRelay
        elif kind in ["retrieval", "routing", "specialist", "compilerRepair"]: transmission
        elif kind in ["check", "tool", "stream"]: transmission
        else: checkpoint), station, event{"stage"}.getStr & " · " & event{"detail"}.getStr)
      deck.chatBusy = run.state == RunState.active
      flight.dirty = true)
    deck.notice = $run.state & " · " & run.reason
  except CatchableError as error:
    deck.notice = error.msg
  finally:
    deck.chatBusy = false
    flight.dirty = true

proc launchObjective(flight: Flight; run: Objective; path: string) =
  if not flight.task.isNil: raise newException(ValueError, "Stop the current request first.")
  flight.resetFlight()
  let deck = flight.deck
  deck.objective = run
  deck.id = path.extractFilename
  clearCancellation()
  flight.task = flight.objectiveTask(run, path)

proc submit(flight: Flight) =
  let deck = flight.deck
  let input = strutils.strip(deck.input)
  if input.len == 0: return
  deck.notice = ""
  if input.startsWith("/"):
    let split = strutils.splitWhitespace(input, maxsplit = 1)
    let arg = if split.len > 1: split[1] else: ""
    case split[0]
    of "/quit": flight.close()
    of "/run": flight.launch()
    of "/pause": flight.pause()
    of "/cancel":
      if not flight.task.isNil: interrupt()
    of "/help": deck.panel = tools
    of "/lab": deck.panel = laboratory
    of "/setup":
      deck.panel = settings
      flight.probe = true
    of "/download":
      if not flight.task.isNil: raise newException(ValueError, "Stop the current request first.")
      if not deck.providerOnline: raise newException(ValueError, "Start Ollama before downloading a model.")
      if deck.chatModel.len > 0: raise newException(ValueError, "A local chat model is already ready.")
      clearCancellation()
      deck.panel = settings
      flight.task = flight.installModel()
    of "/open", "/resume", "/new":
      if not flight.task.isNil: raise newException(ValueError, "Stop the current request first.")
      if split[0] == "/new": flight.resetFlight()
      elif arg.len == 0: raise newException(ValueError, "Supply a path or session ID.")
      elif split[0] == "/open": flight.stage(readTask(arg))
      elif arg.startsWith("objective-"):
        let path = sessionPath(arg)
        flight.launchObjective(path.loadObjective, path)
      else: flight.restore(arg)
      deck.objectiveDraft = ""
    of "/mode":
      if arg in ["scout", "swarm", "overdrive"]:
        flight.objectiveMode = parseEnum[IntelligenceMode](arg)
        flight.objectiveEnabled = arg != "scout"
        deck.notice = "Mode " & arg & " · " & $flight.objectivePermission &
          " · workspace " & (if flight.objectiveRoot.len > 0: flight.objectiveRoot else: getCurrentDir())
      else: flight.config(parseEnum[Strategy](arg), deck.profile, deck.limits)
    of "/strategy": flight.config(parseEnum[Strategy](arg), deck.profile, deck.limits)
    of "/workspace":
      if not flight.task.isNil: raise newException(ValueError, "Stop the current objective first.")
      if arg.len > 0:
        flight.objectiveRoot = workspace(arg, readOnly, @[], "").root
        flight.objectivePermission = readOnly
        flight.objectiveCheck.setLen(0)
      deck.notice = "Workspace " & (if flight.objectiveRoot.len > 0: flight.objectiveRoot else: getCurrentDir())
    of "/permissions":
      if not flight.task.isNil: raise newException(ValueError, "Stop the current objective first.")
      case arg
      of "read":
        flight.objectivePermission = readOnly
        flight.objectiveCheck.setLen(0)
      of "edit":
        if flight.objectiveRoot.len == 0: raise newException(ValueError, "Select an explicit /workspace PATH before granting edits.")
        flight.objectivePermission = editing
        flight.objectiveCheck.setLen(0)
      of "": discard
      else: raise newException(ValueError, "Use /permissions read or /permissions edit.")
      deck.notice = "Workspace permission " & $flight.objectivePermission
    of "/authorize-check":
      if not flight.task.isNil: raise newException(ValueError, "Stop the current objective first.")
      if flight.objectiveRoot.len == 0 or flight.objectivePermission == readOnly:
        raise newException(ValueError, "Select /workspace PATH and grant /permissions edit first.")
      let argv = parseJson(arg)
      if argv.kind != JArray or argv.len notin 1..32:
        raise newException(ValueError, "Supply a JSON array with 1–32 command arguments.")
      var check: seq[string]
      for item in argv:
        if item.kind != JString or item.getStr.len > 2048 or '\0' in item.getStr:
          raise newException(ValueError, "Check arguments must be strings of up to 2048 bytes.")
        check.add item.getStr
      if not check[0].startsWith("/usr/bin/"):
        raise newException(ValueError, "The check executable must be under /usr/bin/.")
      flight.objectiveCheck = check
      flight.objectivePermission = commands
      deck.notice = "Check authorized for new objectives in the selected workspace."
    of "/cascade":
      flight.objectiveCascade = not flight.objectiveCascade
      deck.notice = if flight.objectiveCascade: "Cascade and plain artifacts enabled for the next objective."
        else: "Cascade disabled for the next objective."
    of "/tasks": deck.panel = timeline
    of "/diff":
      if deck.objective.isNil: raise newException(ValueError, "Open a workspace objective to inspect its recorded changes.")
      deck.panel = candidates
    of "/plugins":
      deck.notice = "Agent definitions are loaded with objective run --agents=FILE."
      deck.panel = tools
    of "/agents": deck.panel = agents
    of "/models": deck.panel = settings
    of "/model": flight.chooseModel(arg)
    of "/copy":
      if arg.len == 0:
        flight.copyLastResponse()
      elif arg == "all" and not deck.conversation.isNil:
        var text: string
        for turn in deck.conversation.turns:
          text.add "YOU\n" & turn.input & "\n\n"
          if turn.response.len > 0: text.add "LE SWARM\n" & turn.response & "\n\n"
        if copyToClipboard(text.strip): deck.notice = "Copied conversation to clipboard."
        else: raise newException(ValueError, "Nothing to copy yet.")
      else:
        raise newException(ValueError, "Use /copy or /copy all.")
    of "/swarm": flight.chooseSwarm(arg)
    of "/agent":
      let parts = strutils.splitWhitespace(arg, maxsplit = 1)
      if parts.len != 2 or parts[0] notin ["worker", "inspector"]:
        raise newException(ValueError, "Use /agent worker|inspector MODEL.")
      var profile = deck.profile
      if parts[1] notin deck.installed.eligibleChatModels:
        raise newException(ValueError, "Choose an installed local text model.")
      profile.strict = false
      discard modelInfo(deck.installed, parts[1], profile.strict)
      if parts[0] == "worker": profile.worker = parts[1]
      else: profile.inspector = parts[1]
      flight.config(deck.strategy, profile, deck.limits)
      deck.preferences.workerModel = profile.worker
      deck.preferences.inspectorModel = profile.inspector
      deck.preferences.savePreferences()
    of "/fps":
      let fps = parseInt(arg)
      if fps notin [30, 60]: raise newException(ValueError, "Choose 30 or 60 FPS.")
      deck.preferences.fps = fps
      deck.preferences.savePreferences()
    of "/motion":
      if arg notin ["full", "reduced"]: raise newException(ValueError, "Use /motion full or /motion reduced.")
      deck.preferences.reduced = arg == "reduced"
      deck.preferences.savePreferences()
    of "/budget":
      let tokens = parseInt(arg)
      if tokens notin 64..4096: raise newException(ValueError, "Use a response budget of 64–4096 tokens.")
      deck.preferences.tokens = tokens
      deck.preferences.savePreferences()
    of "/verify":
      if arg.len notin 1..400: raise newException(ValueError, "Use /verify OBJECTIVE, then enter examples.")
      deck.objectiveDraft = arg
      deck.notice = "Enter examples as [input] => [expected]."
      deck.panel = Panel.flight
    of "/clear": deck.objectiveDraft = ""
    else: raise newException(ValueError, "Unknown command. Type /help to see commands.")
    deck.editing = deck.objectiveDraft.len > 0 or split[0] in ["/new", "/clear"] or
      (split[0] == "/resume" and not deck.conversation.isNil)
  elif not flight.task.isNil:
    raise newException(ValueError, "Wait for the current request or press Ctrl+C to stop it.")
  elif deck.objectiveDraft.len > 0 or taskJson(input) or
      (input.contains('|') and strutils.strip(input.split('|', maxsplit = 1)[1]).startsWith("[") and
        input.contains("=>")):
    let puzzle = taskFromInput(input, deck.objectiveDraft)
    flight.stage(puzzle)
    deck.objectiveDraft = ""
    deck.editing = false
    flight.launch()
  elif input.startsWith("calc "): flight.sendMessage(input)
  elif flight.objectiveEnabled:
    let root = if flight.objectiveRoot.len > 0: flight.objectiveRoot else: getCurrentDir()
    let run = newObjective(input, root, flight.objectiveMode, flight.objectivePermission, flight.objectiveCheck)
    if flight.objectiveCascade: run.seconds = defaultSeconds($flight.objectiveMode)
    run.cascadeEnabled = flight.objectiveCascade
    run.rawRepair = flight.objectiveCascade
    flight.launchObjective(run, sessionPath(""))
  else:
    flight.sendMessage(input)
  flight.remember(input)
  deck.input = ""
  deck.caret = 0
  deck.offset = 0

proc insert(deck: Dashboard; value: string) =
  if deck.input.len + value.len > 8192:
    deck.notice = "Command is limited to 8192 bytes."
    return
  let offset = if deck.caret >= deck.input.runeLen: deck.input.len else: deck.input.runeOffset(deck.caret)
  deck.input.insert(value, offset)
  deck.caret += value.runeLen

proc lineStart(chars: seq[Rune]; caret: int): int =
  result = caret
  while result > 0 and chars[result - 1].int != 10: dec result

proc lineEnd(chars: seq[Rune]; caret: int): int =
  result = caret
  while result < chars.len and chars[result].int != 10: inc result

proc editorArrow(flight: Flight; down: bool) =
  let deck = flight.deck
  let chars = deck.input.toRunes
  let start = chars.lineStart(deck.caret)
  let finish = chars.lineEnd(deck.caret)
  let column = deck.caret - start
  if down and finish < chars.len:
    deck.caret = min(finish + 1 + column, chars.lineEnd(finish + 1))
  elif not down and start > 0:
    deck.caret = min(start - 1, chars.lineStart(start - 1) + column)
  elif start == 0 and finish == chars.len:
    if flight.historyPosition == flight.inputHistory.len: flight.unsent = deck.input
    flight.historyPosition = (flight.historyPosition + (if down: 1 else: -1)).clamp(0, flight.inputHistory.len)
    deck.input = if flight.historyPosition < flight.inputHistory.len: flight.inputHistory[flight.historyPosition]
      else: flight.unsent
    deck.caret = deck.input.runeLen

proc key(flight: Flight; value: string; pasted: bool) =
  let deck = flight.deck
  flight.dirty = true
  try:
    if pasted:
      deck.editing = true
      if value == "\n": deck.insert("\n")
      elif value == "\t": deck.insert("    ")
      elif value[0] >= ' ': deck.insert(value)
    elif value == "\e":
      deck.editing = false
      deck.notice = ""
    elif value.startsWith("\e[<") and value.len > 4 and
        (value.endsWith("M") or value.endsWith("m")):
      # SGR mouse reports use one-based terminal coordinates.
      let fields = value[3 ..< value.high].split(';')
      if fields.len == 3:
        let release = value.endsWith("m")
        let button = parseInt(fields[0])
        let row = parseInt(fields[2])
        let mouseCol = parseInt(fields[1]) - 1
        let column = button and 3
        let motion = (button and 32) != 0
        let wheel = (button and 64) != 0
        if wheel and column in [0, 1]:
          let up = column == 0
          if row >= 5 and row < terminalHeight() - 3:
            if deck.panel == Panel.flight and (not deck.conversation.isNil or not deck.objective.isNil):
              deck.chatOffset = max(0, deck.chatOffset + (if up: 3 else: -3))
            elif deck.panel == sessions and deck.history.len > 0:
              deck.historyIndex = (deck.historyIndex + (if up: -3 else: 3)).clamp(0, deck.history.high)
            elif deck.panel == timeline:
              deck.offset = max(0, deck.offset + (if up: 3 else: -3))
            else:
              deck.offset = max(0, deck.offset + (if up: -3 else: 3))
        elif deck.panel == Panel.flight and deck.copyLines.len > 0:
          let line = row - 1 - deck.copyY
          let col = mouseCol - deck.copyX
          if release and deck.selecting:
            deck.selectRowB = line.clamp(0, deck.copyLines.high)
            deck.selectColB = max(0, col)
            let text = deck.selectedText
            deck.selecting = false
            if text.len > 0:
              discard copyToClipboard(text)
              deck.notice = "Copied " & $text.len & " characters to clipboard."
            else:
              deck.notice = "Nothing selected."
          elif motion and deck.selecting:
            deck.selectRowB = line.clamp(0, deck.copyLines.high)
            deck.selectColB = max(0, col)
          elif not release and column == 0 and line in 0 ..< deck.copyLines.len and col >= 0:
            deck.selecting = true
            deck.selectRowA = line
            deck.selectColA = col
            deck.selectRowB = line
            deck.selectColB = col
    elif value == "\t":
      deck.editing = not deck.editing
    elif value in ["\e[5~", "\e[6~"] and deck.panel == Panel.flight:
      deck.chatOffset = (deck.chatOffset + (if value == "\e[5~": 8 else: -8)).clamp(0, 1000)
    elif deck.editing:
      let length = deck.input.runeLen
      case value
      of "\r", "\n": flight.submit()
      of "\e\r", "\e\n", "\e[13;2u", "\e[27;2;13~": deck.insert("\n")
      of "\e[D": deck.caret = max(0, deck.caret - 1)
      of "\e[C": deck.caret = min(length, deck.caret + 1)
      of "\e[A": flight.editorArrow(false)
      of "\e[B": flight.editorArrow(true)
      of "\e[H", "\eOH", "\x01": deck.caret = deck.input.toRunes.lineStart(deck.caret)
      of "\e[F", "\eOF", "\x05": deck.caret = deck.input.toRunes.lineEnd(deck.caret)
      of "\x15":
        deck.input = ""
        deck.caret = 0
      of "\x7f", "\b", "\e[3~", "\x17":
        var first = if value == "\e[3~": deck.caret else: deck.caret - 1
        let endIndex = if value == "\e[3~": deck.caret + 1 else: deck.caret
        if value == "\x17":
          let chars = deck.input.toRunes
          while first >= 0 and chars[first].int in [10, 32]: dec first
          while first > 0 and chars[first - 1].int notin [10, 32]: dec first
          first = max(0, first)
        if first in 0 ..< length and endIndex > first:
          let begin = deck.input.runeOffset(first)
          let stop = if endIndex >= length: deck.input.len else: deck.input.runeOffset(endIndex)
          deck.input.delete(begin ..< stop)
          deck.caret = first
      else:
        if value[0] >= ' ' and value[0] != '\x7f': deck.insert(value)
    else:
      case value
      of "\r", "\n":
        if deck.panel == sessions and deck.history.len > 0:
          if not flight.task.isNil: raise newException(ValueError, "Stop the current request before switching sessions.")
          let id = deck.history[deck.historyIndex].id
          if id.startsWith("objective-"):
            let path = sessionPath(id)
            flight.launchObjective(path.loadObjective, path)
          else: flight.restore(id)
        else: deck.editing = true
      of ":": deck.editing = true
      of "/":
        deck.editing = true
        deck.insert("/")
      of "?": deck.panel = tools
      of "l": deck.panel = laboratory
      of "q": flight.close()
      of "y":
        if deck.panel == Panel.flight: flight.copyLastResponse()
      of "c":
        if not flight.task.isNil: interrupt()
      of "r": flight.launch()
      of "p": flight.pause()
      of "m":
        if deck.panel == settings:
          deck.preferences.reduced = not deck.preferences.reduced
          deck.preferences.savePreferences()
        elif deck.panel >= laboratory:
          let mode = if deck.strategy == Strategy.high: Strategy.low else: succ(deck.strategy)
          flight.config(mode, deck.profile, deck.limits)
      of "f":
        if deck.panel == settings:
          deck.preferences.fps = if deck.preferences.fps == 30: 60 else: 30
          deck.preferences.savePreferences()
      of "w", "i", "s":
        if deck.panel == agents and value in ["w", "i"]:
          flight.cycleAgent(if value == "w": "worker" else: "inspector")
        elif deck.panel in {agents, settings} and value == "s":
          flight.chooseSwarm("")
        elif value == "i":
          deck.editing = true
      of "n":
        if deck.panel == settings: flight.cycleModel()
        elif deck.panel == sessions and flight.task.isNil: flight.resetFlight()
      of "+", "-":
        if deck.panel >= laboratory:
          var limits = deck.limits
          limits.nodes = if value == "+": min(200_000, limits.nodes * 2) else: max(1, limits.nodes div 2)
          flight.config(deck.strategy, deck.profile, limits)
      of "[", "\e[A", "]", "\e[B":
        let direction = if value in ["[", "\e[A"]: -1 else: 1
        if deck.panel == sessions and deck.history.len > 0:
          deck.historyIndex = (deck.historyIndex + direction).clamp(0, deck.history.high)
        elif deck.panel == candidates and not deck.session.isNil:
          deck.index = (deck.index + direction).clamp(0, max(0, deck.session.attempts.high))
        elif deck.panel == Panel.flight and (not deck.conversation.isNil or not deck.objective.isNil):
          deck.chatOffset = (deck.chatOffset - direction * 4).clamp(0, 1000)
        else:
          deck.offset = (deck.offset + (if deck.panel == timeline: -direction else: direction)).clamp(0, 512)
      else:
        if value.len == 1 and value[0] in {'1'..'8'}:
          deck.panel = Panel(ord(value[0]) - ord('1'))
          deck.offset = 0
          if deck.panel == sessions: deck.refreshHistory()
  except CatchableError as error:
    deck.notice = error.msg

proc consume(input: var InputBuffer; flight: Flight) =
  var i = 0
  while i < input.bytes.len and not flight.closing:
    let anchor = i
    let byte = input.bytes[i]
    if byte == '\e':
      inc i
      if i < input.bytes.len and input.bytes[i] in {'[', 'O'}:
        inc i
        while i < input.bytes.len and input.bytes[i] notin {'@'..'~'}: inc i
        if i < input.bytes.len: inc i
        elif (getMonoTime() - input.changed).inMilliseconds < 45:
          i = anchor
          break
      elif i < input.bytes.len and input.bytes[i] in {'\r','\n'}:
        inc i
      elif i == input.bytes.len and (getMonoTime() - input.changed).inMilliseconds < 45:
        i = anchor
        break
    else:
      let size = input.bytes.runeLenAt(i)
      if i + size > input.bytes.len: break
      i += size
    let chunk = input.bytes[anchor ..< i]
    case chunk
    of "\e[200~": input.pasted = true
    of "\e[201~": input.pasted = false
    else: flight.key(chunk, input.pasted)
  if i > 0: input.bytes.delete(0 ..< i)

proc runTui*(deck: Dashboard; target, existing: string; pauseAfter: int): Future[int] {.async.} =
  if not stdin.isatty or not stdout.isatty:
    raise newException(ValueError, "LE SWARM requires an interactive terminal.")
  let flight = Flight(deck: deck, lock: -1, dirty: true, pauseAfter: pauseAfter)
  defer:
    if flight.lock >= 0: flight.lock.release()
  deck.epoch = getMonoTime()
  if existing.len > 0: flight.restore(existing)
  elif target.len > 0: flight.stage(readTask(target))
  else:
    deck.editing = true
    if deck.chatModel.len == 0: deck.panel = settings

  initGlyphs()
  var original: Termios
  if tcGetAttr(STDIN_FILENO, addr original) != 0: raiseOSError(osLastError())
  var mode = original
  mode.c_lflag = mode.c_lflag and not (ICANON or ECHO)
  mode.c_iflag = mode.c_iflag and not IXON
  if tcSetAttr(STDIN_FILENO, TCSANOW, addr mode) != 0: raiseOSError(osLastError())
  defer:
    discard tcSetAttr(STDIN_FILENO, TCSANOW, addr original)
    stdout.write "\e[0m\e[?1000l\e[?1006l\e[?2004l\e[?25h\e[?1049l"
    stdout.flushFile()
  stdout.write "\e[?1049h\e[?25l\e[?2004h\e[?1000h\e[?1006h"
  stdout.flushFile()

  var input: InputBuffer
  var residency: Future[JsonNode]
  var catalogUpdate: Future[JsonNode]
  var sampled, catalogSampled: MonoTime
  let renderer = flight.frames()
  try:
    while not flight.closing or not flight.task.isNil:
      if renderer.finished: renderer.read()
      if not flight.task.isNil and flight.task.finished:
        try: flight.task.read()
        except CatchableError as error: deck.notice = error.msg
        flight.task = nil
        flight.paused = false
        deck.paused = false
        if deck.notice.startsWith("Pausing"): deck.notice = ""
        flight.dirty = true
      if cancelled() and flight.task.isNil: clearCancellation()
      if not residency.isNil and residency.finished:
        try: deck.residence = residency.read()
        except CatchableError: deck.residence = nil
        residency = nil
        flight.dirty = true
      if not catalogUpdate.isNil and catalogUpdate.finished:
        try:
          deck.installed = catalogUpdate.read()
          deck.providerOnline = true
          if not deck.chatBusy:
            deck.chatModel = deck.installed.selectChatModel(deck.preferences.model)
        except CatchableError:
          if not cancelled(): deck.providerOnline = false
        catalogUpdate = nil
        flight.dirty = true
      let now = getMonoTime()
      if (now - sampled).inMilliseconds >= 1000:
        sampled = now
        deck.sampleHardware()
        if residency.isNil and deck.mode.usesOllama and not flight.closing:
          residency = catalog("/api/ps", now + initDuration(milliseconds = 600))
        flight.dirty = true
      if (flight.probe or (now - catalogSampled).inMilliseconds >= 5000) and
          catalogUpdate.isNil and not flight.closing:
        flight.probe = false
        catalogSampled = now
        catalogUpdate = catalog("/api/tags", now + initDuration(milliseconds = 750))
      var descriptor = TPollfd(fd: STDIN_FILENO, events: POLLIN)
      if not flight.closing and posix.poll(addr descriptor, 1, 0) > 0:
        var bytes: array[4096, char]
        let n = posix.read(STDIN_FILENO, addr bytes[0], bytes.len)
        if n <= 0: flight.close()
        else:
          for i in 0 ..< n: input.bytes.add bytes[i]
          input.changed = now
      input.consume(flight)
      await sleepAsync(20)
  finally:
    flight.stopped = true
    if not renderer.finished: await renderer
  return 0
