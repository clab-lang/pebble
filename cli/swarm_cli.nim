## Terminal entry point for Pebble's bounded orchestration lab.
import std/[asyncdispatch, json, jsonutils, monotimes, os, sequtils, strutils, terminal, times]
import cli/[swarm_dashboard, swarm_tui, autonomy_cli]
import core/swarm/[benchmark, conversation, lab, ollama, puzzle, search, storage, workflow]

proc swarmUsage() =
  echo """Pebble Swarm
  pebble swarm                             Interactive task runner
  pebble swarm run TASK.json [options]      Generate, verify and checkpoint
  pebble swarm resume SESSION [--pause-after=N]
  pebble swarm status SESSION
  pebble swarm models                      Discover installed Ollama models
  pebble swarm profile                     Print a reusable profile as JSON
  pebble swarm benchmark SUITE.json [options]
  pebble swarm tui [TASK.json] [options] [--fps=30|60] [--reduced-motion]
  pebble swarm tui --resume=SESSION [--report=BENCHMARK.json]
  pebble swarm lab SUITE.json MANIFEST.json [--trace]
  pebble swarm registry DEVELOPMENT.json VALIDATION.json
  pebble swarm objective help              General-purpose workspace execution

  --mode=single|persistent|swarm|swarm-persistent|best-of|enumerate|beam|guided|adaptive
  --nodes=N --depth=N --beam=N               Bound deterministic search
  --trace                                 Include exact benchmark model exchanges
  --profile=FILE --model=TAG --inspector=TAG --strict-500m
  --attempts=N --seconds=N --tokens=N --per-call=N --seed=N
  --pause-after=N pauses a run after N new attempts. Ctrl-C cancels inference.
  All inference uses Ollama at http://127.0.0.1:11434."""

type Options = object
  target: string
  profile: Profile
  budget: Budget
  modes: seq[Strategy]
  pauseAfter: int
  tracing: bool
  limits: SearchLimits

proc readBounded(path: string; limit: int): string =
  if getFileSize(path) > limit: raise newException(ValueError, "file exceeds the input size limit")
  readFile(path)

proc parseOptions(args: seq[string]; command: string; allowEmpty = false): Options =
  result = Options(profile: defaultProfile, budget: defaultBudget, limits: defaultSearch)
  for arg in args:
    if arg.startsWith("--profile=") and command in ["run", "benchmark"]:
      result.profile.fromJson(parseJson(readBounded(arg["--profile=".len .. ^1], 8192)))
  for arg in args:
    if not arg.startsWith("--"):
      if result.target.len > 0: raise newException(ValueError, "expected a single path or session id")
      result.target = arg
      continue
    let pieces = arg.split('=', maxsplit = 1)
    let key = pieces[0]
    let value = if pieces.len == 2: pieces[1] else: ""
    if key == "--trace" and command == "benchmark" and pieces.len == 1:
      result.tracing = true
      continue
    if key == "--pause-after" and command in ["run", "resume"]:
      result.pauseAfter = parseInt(value)
      if result.pauseAfter notin 1..32:
        raise newException(ValueError, "pause-after must be 1–32")
      continue
    if command notin ["run", "benchmark"]:
      raise newException(ValueError, "unknown " & command & " option: " & key)
    case key
    of "--mode":
      let selected = parseEnum[Strategy](value)
      if selected in result.modes or (command != "benchmark" and result.modes.len > 0):
        raise newException(ValueError, "repeat --mode only for distinct benchmark strategies")
      result.modes.add selected
    of "--nodes": result.limits.nodes = parseInt(value)
    of "--depth": result.limits.depth = parseInt(value)
    of "--beam": result.limits.beam = parseInt(value)
    of "--profile":
      if value.len == 0: raise newException(ValueError, "profile requires a JSON path")
    of "--model":
      result.profile.worker = value
      result.profile.inspector = value
    of "--inspector": result.profile.inspector = value
    of "--strict-500m":
      if pieces.len != 1: raise newException(ValueError, "strict-500m takes no value")
      result.profile.strict = true
    of "--attempts": result.budget.attempts = parseInt(value)
    of "--seconds": result.budget.seconds = parseInt(value)
    of "--tokens": result.budget.tokens = parseInt(value)
    of "--per-call": result.budget.perCall = parseInt(value)
    of "--seed": result.budget.seed = parseInt(value)
    else: raise newException(ValueError, "unknown swarm option: " & key)
  if result.target.len == 0 and not allowEmpty: raise newException(ValueError, "supply a path or session id")
  if result.modes.len == 0:
    result.modes = if command == "benchmark": @[single, persistent, swarm, swarmPersistent]
      else: @[swarmPersistent]
  for mode in result.modes:
    if mode in {guided, adaptive}: result.profile.strict = true
  result.profile.validate(result.budget)
  result.limits.validate()

proc observe(attempt: Attempt; number, total: int) =
  let prefix = "  " & $number & "/" & $total & " " & attempt.role
  if attempt.state == reserved:
    stderr.writeLine(prefix & " · generating on " & attempt.model)
  else:
    let throughput = if attempt.evalNs > 0:
      " · " & formatFloat(attempt.outputTokens.float * 1e9 / attempt.evalNs.float,
        ffDecimal, 1) & " tok/s"
      else: ""
    stderr.writeLine(prefix & " · " & $attempt.state & " · " & $attempt.passed &
      " passed · " & $attempt.outputTokens & " generated" & throughput)
    if attempt.diagnostic.len > 0: stderr.writeLine("    " & attempt.diagnostic)

proc printSession(session: Session; directory: string) =
  echo directory.extractFilename, " · ", session.status, " · ", session.reason
  echo "Attempts: ", session.attempts.len, " · Generated-token budget charged: ",
    session.chargedTokens, "/", session.budget.tokens
  if session.hasBest:
    echo "Best candidate: ", $(%*{"steps": session.bestProgram})
    echo "Task examples: ", session.bestScore, "/", session.puzzle.examples.len

proc runSession(directory: string; session: Session; pauseAfter: int): Future[int] {.async.} =
  stderr.writeLine("Session " & directory.extractFilename & " · " & session.puzzle.id &
    " · " & $session.strategy)
  await session.execute(productionGenerate,
    proc(current: Session) = directory.save(current), observe, pauseAfter)
  printSession(session, directory)
  if cancelled(): return 130
  if session.status == verified: return 0
  if session.status == paused and session.reason.startsWith("Paused at"): return 0
  return 1

proc installCatalog(): Future[JsonNode] =
  catalog("/api/tags", getMonoTime() + initDuration(seconds = 5))

proc start(options: Options): Future[int] {.async.} =
  let puzzle = parsePuzzle(parseJson(readBounded(options.target, 8192)))
  let strategy = options.modes[0]
  let models = if strategy.usesOllama: identities(await installCatalog(), strategy, options.profile)
    else: newJObject()
  let session = newSession(puzzle, strategy, options.profile, options.budget, models, options.limits)
  let directory = createSessionDir()
  let lock = directory.acquire()
  defer: lock.release()
  return await runSession(directory, session, options.pauseAfter)

proc resume(options: Options): Future[int] {.async.} =
  let directory = sessionDir(options.target)
  let lock = directory.acquire()
  defer: lock.release()
  let session = directory.load()
  if session.status in {verified, exhausted}:
    printSession(session, directory)
    return (if session.status == verified: 0 else: 1)
  if session.strategy.usesOllama: session.refreshModels(await installCatalog())
  return await runSession(directory, session, options.pauseAfter)

proc tui(args: seq[string]): Future[int] {.async.} =
  if not stdin.isatty or not stdout.isatty:
    raise newException(ValueError, "the Swarm TUI requires an interactive terminal")
  var optionsArgs: seq[string]
  var report: JsonNode
  var existing, modelOverride: string
  var preferences = try: loadPreferences()
    except CatchableError: defaultPreferences
  for arg in args:
    if arg.startsWith("--report="):
      report = parseJson(readBounded(arg["--report=".len .. ^1], 16 * 1024 * 1024))
    elif arg.startsWith("--resume="): existing = arg["--resume=".len .. ^1]
    elif arg.startsWith("--fps="):
      preferences.fps = parseInt(arg["--fps=".len .. ^1])
      if preferences.fps notin [30, 60]: raise newException(ValueError, "Choose 30 or 60 FPS.")
    elif arg == "--reduced-motion": preferences.reduced = true
    elif arg.startsWith("--model="):
      modelOverride = arg["--model=".len .. ^1]
      optionsArgs.add arg
    else: optionsArgs.add arg
  var installed = %*{"models": []}
  var online = false
  try:
    installed = await catalog("/api/tags", getMonoTime() + initDuration(milliseconds = 450))
    online = true
  except CatchableError:
    discard
  if existing.len > 0 and optionsArgs.len > 0:
    raise newException(ValueError, "TUI resume only takes a session and optional report")
  let options = parseOptions(optionsArgs, "run", allowEmpty = true)
  var strategy = enumerate
  for option in optionsArgs:
    if option.startsWith("--mode="): strategy = options.modes[0]
  if modelOverride.len > 0: preferences.model = modelOverride
  var profile = options.profile
  # Saved assignments apply unless the launch explicitly supplies a profile or model.
  let explicitProfile = optionsArgs.anyIt(it.startsWith("--profile=") or it.startsWith("--model="))
  if not explicitProfile:
    let choices = installed.eligibleChatModels
    let fallback = installed.selectChatModel(preferences.model)
    if preferences.workerModel in choices: profile.worker = preferences.workerModel
    elif fallback.len > 0: profile.worker = fallback
    if not optionsArgs.anyIt(it.startsWith("--inspector=")):
      if preferences.inspectorModel in choices: profile.inspector = preferences.inspectorModel
      elif fallback.len > 0: profile.inspector = fallback
  let deck = Dashboard(profile: profile, strategy: strategy,
    budget: options.budget, limits: options.limits, installed: installed, report: report,
    preferences: preferences, providerOnline: online,
    chatModel: installed.selectChatModel(preferences.model))
  return await runTui(deck, options.target, existing, options.pauseAfter)

proc interactive(): int =
  echo "Pebble Swarm · verified integer-list tasks"
  echo "Enter a path to a task JSON file. Enter a blank line to exit."
  while not cancelled():
    stdout.write("task> ")
    stdout.flushFile()
    var line: string
    if not stdin.readLine(line) or line.strip.len == 0: break
    try:
      discard waitFor start(parseOptions(@[line.strip, "--strict-500m"], "run"))
    except CatchableError as error:
      stderr.writeLine("pebble swarm: " & error.msg)
  if cancelled(): return 130
  0

proc swarmMain*(args: seq[string]): int =
  setControlCHook(interrupt)
  if args.len == 0: return interactive()
  let tail = args[1 ..< args.len]
  case args[0]
  of "help", "--help", "-h": swarmUsage()
  of "profile":
    if tail.len > 0: raise newException(ValueError, "profile takes no arguments")
    echo defaultProfile.toJson.pretty
  of "models":
    if tail.len > 0: raise newException(ValueError, "models takes no arguments")
    echo (waitFor installCatalog()).pretty
  of "tui": return waitFor tui(tail)
  of "objective": return waitFor autonomyMain(tail)
  of "run": return waitFor start(parseOptions(tail, "run"))
  of "resume": return waitFor resume(parseOptions(tail, "resume"))
  of "status":
    let directory = sessionDir(parseOptions(tail, "status").target)
    printSession(directory.load(), directory)
  of "lab":
    if tail.len notin 2..3 or (tail.len == 3 and tail[2] != "--trace"):
      raise newException(ValueError, "lab expects a suite, a manifest and optional --trace")
    echo (waitFor lab(readBounded(tail[0], 256 * 1024), readBounded(tail[1], 65536),
      observe, tail.len == 3)).pretty
    if cancelled(): return 130
  of "registry":
    if tail.len != 2: raise newException(ValueError, "registry expects two lab reports")
    echo registry(parseJson(readBounded(tail[0], 16 * 1024 * 1024)),
      parseJson(readBounded(tail[1], 16 * 1024 * 1024))).pretty
  of "benchmark":
    let options = parseOptions(tail, "benchmark")
    let report = waitFor benchmark(readBounded(options.target, 256 * 1024),
      options.modes, options.profile, options.budget, observe, tracing = options.tracing, searchLimits = options.limits)
    echo report.pretty
    if cancelled(): return 130
    for _, summary in report["summary"]:
      if summary["provider_failures"].getInt > 0: return 1
  else: raise newException(ValueError, "unknown swarm command")
