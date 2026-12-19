## explicit operator authorizations for the workspace runner.
import std/[asyncdispatch, json, monotimes, os, strutils, times]
import core/swarm/ollama
import core/swarm/autonomy/[providers, runner, tools, cascade, repairrules, exploration, memory, computation, graph]

proc terminalText(value: string): string =
  for ch in value:
    if ch == '\n' or ch == '\t' or ch >= ' ' and ch != '\x7f':
      result.add ch

proc autonomyMain*(args: seq[string]): Future[int] {.async.} =
  if args.len == 0 or args[0] in ["help", "-h", "--help"]:
    echo """LE SWARM objectives
  pebble swarm objective run WORKSPACE OBJECTIVE [--mode=scout|swarm|overdrive]
      [--edit] [--single-agent] [--model=TAG] [--agents=FILE] [--endpoint=URL]
      [--seconds=N] [--tokens=N] [--context-bytes=N] [--outputs=FILE,FILE,... | --output-plan=PATH | --decompose] [--unit-compile]
      [--candidate=TAG ...] [--cascade] [--require-review] [--plain-artifacts] [--routing=FILE] [--no-rules] [--no-knowledge]
      [--calls=N] [--tool-calls=N] [--prompt-tokens=N] [--repairs=N]
      [--check -- /usr/bin/PROGRAM ARG ...]
  pebble swarm objective resume ID [--model=TAG] [--endpoint=URL]
      [--add-seconds=N] [--add-tokens=N] [--add-calls=N] [--add-tools=N]
      [--add-prompt-tokens=N] [--add-repairs=N]
  pebble swarm objective status ID [--json]
  pebble swarm objective verify WORKSPACE -- /usr/bin/PROGRAM ARG ...
  pebble swarm objective tools
  pebble swarm objective rules
  pebble swarm objective compute "calc 25 * 4"
  pebble swarm objective memory list|export|clear|record [ID]
  The default workspace access is read-only. --check authorizes exactly the
  supplied check argv inside Bubblewrap. Editing requires --edit."""
    return 0
  if args[0] == "compute":
    if args.len != 2: raise newException(ValueError, "Supply one quoted computation.")
    let value = computation.compute(args[1])
    if value.len == 0: raise newException(ValueError, "Unsupported native computation.")
    echo value
    return 0
  if args[0] == "memory":
    if args.len == 3 and args[1] == "record":
      let installed = await catalog("/api/tags", getMonoTime() + initDuration(seconds = 3))
      recordMemory(loadObjective(sessionPath(args[2])), args[2], installed)
    elif args == @["memory","list"]: echo readMemory().pretty
    elif args == @["memory","clear"]: clearMemory()
    elif args == @["memory","export"]:
      let installed = await catalog("/api/tags", getMonoTime() + initDuration(seconds = 3))
      echo exportPolicy(readMemory(), installed).pretty
    else: raise newException(ValueError, "Use memory list, export, clear or record ID.")
    return 0
  if args == @["rules"]:
    echo registry().pretty
    return 0
  if args == @["tools"]:
    echo specification().pretty
    return 0
  if args[0] == "verify":
    if args.len < 4 or args[2] != "--":
      raise newException(ValueError, "Supply a workspace and explicit verifier argv after --.")
    let path = sessionPath("")
    let artifacts = path / "artifacts"
    createDir(artifacts)
    let space = workspace(args[1], commands, args[3 .. ^1], artifacts)
    let result = await space.call(%*{"tool":"check"}, getMonoTime() + initDuration(seconds = 120))
    echo $(%*{"ok":result.ok, "exit":result.exitCode, "output":result.output,
      "milliseconds":result.milliseconds,"artifacts":artifacts})
    return (if result.ok: 0 else: 1)
  if args[0] notin ["run", "resume", "status"] or args.len < 2:
    raise newException(ValueError, "Use objective help for syntax.")
  var run: Objective
  var path, model, endpoint, manifest: string
  var candidates: seq[string]
  if args[0] == "run":
    if args.len < 3: raise newException(ValueError, "Supply an explicit workspace and objective.")
    var mode = overdrive
    var permission = readOnly
    var seconds = 0
    var limits: Limits
    var policy, outputs, outputPlan: string
    var cascadeEnabled, plain, withoutRules, withoutKnowledge, reviewRequired: bool
    var tokens = 24000
    var check: seq[string]
    var checkAuthorized = false
    var singleAgent, decompose, unitCompile: bool
    var contextBytes = 6500
    for index in 3 .. args.high:
      let arg = args[index]
      if arg == "--":
        check = args[index+1 .. ^1]
        break
      elif arg == "--edit": permission = editing
      elif arg == "--check": checkAuthorized = true
      elif arg == "--single-agent": singleAgent = true
      elif arg == "--decompose": decompose = true
      elif arg.startsWith("--output-plan="): outputPlan = arg[14 .. ^1]
      elif arg.startsWith("--outputs="): outputs = arg[10 .. ^1]
      elif arg == "--cascade": cascadeEnabled = true
      elif arg == "--plain-artifacts": plain = true
      elif arg == "--require-review": reviewRequired = true
      elif arg == "--no-rules": withoutRules = true
      elif arg == "--no-knowledge": withoutKnowledge = true
      elif arg.startsWith("--routing="): policy = arg[10 .. ^1]
      elif arg.startsWith("--calls="): limits.modelCalls = parseInt(arg[8 .. ^1])
      elif arg.startsWith("--tool-calls="): limits.toolCalls = parseInt(arg[13 .. ^1])
      elif arg.startsWith("--prompt-tokens="): limits.promptTokens = parseInt(arg[16 .. ^1])
      elif arg.startsWith("--repairs="): limits.repairs = parseInt(arg[10 .. ^1])
      elif arg == "--unit-compile": unitCompile = true
      elif arg.startsWith("--context-bytes="): contextBytes = parseInt(arg[16 .. ^1])
      elif arg.startsWith("--mode="): mode = parseEnum[IntelligenceMode](arg[7 .. ^1])
      elif arg.startsWith("--model="): model = arg[8 .. ^1]
      elif arg.startsWith("--candidate="): candidates.add arg[12 .. ^1]
      elif arg.startsWith("--endpoint="): endpoint = arg[11 .. ^1]
      elif arg.startsWith("--agents="): manifest = arg[9 .. ^1]
      elif arg.startsWith("--seconds="): seconds = parseInt(arg[10 .. ^1])
      elif arg.startsWith("--tokens="): tokens = parseInt(arg[9 .. ^1])
      else: raise newException(ValueError, "Unknown objective option " & arg)
    if checkAuthorized:
      if permission != editing:
        raise newException(ValueError, "Supply --edit with --check to authorize the full coding workflow.")
      permission = commands
    elif check.len > 0: raise newException(ValueError, "Supply --check to authorize the verification command.")
    if limits.modelCalls notin 0..200 or limits.toolCalls notin 0..2000 or
        limits.promptTokens notin 0..500000 or limits.repairs notin 0..100:
      raise newException(ValueError, "Invalid model, tool, prompt or repair budget.")
    if seconds == 0: seconds = defaultSeconds($mode)
    run = newObjective(args[2], args[1], mode, permission, check, seconds, tokens, singleAgent)
    if singleAgent and reviewRequired: raise newException(ValueError, "A single agent cannot require independent review.")
    if contextBytes notin 2048..12000:
      raise newException(ValueError, "Context budget must be 2048–12000 bytes.")
    if unitCompile and ((not decompose and outputs.len == 0 and outputPlan.len == 0) or permission != commands):
      raise newException(ValueError, "--unit-compile requires a graph from --decompose or --outputs, and an authorized check.")
    if decompose and (singleAgent or mode == scout or permission != commands):
      raise newException(ValueError, "--decompose requires a collaborative mode with an authorized check.")
    run.limits = limits
    run.cascadeEnabled = cascadeEnabled or plain or policy.len > 0
    run.rawRepair = plain
    run.reviewRequired = reviewRequired
    run.withoutRules = withoutRules
    run.withoutKnowledge = withoutKnowledge
    if policy.len > 0:
      if getFileSize(policy) > 32768: raise newException(ValueError, "Routing policy exceeds 32 KiB.")
      run.routingPolicy = parseFile(policy)
      run.routingPolicy.validatePolicy
    if outputs.len > 0 or outputPlan.len > 0:
      if permission != commands or decompose or mode != overdrive or
          (outputs.len > 0 and outputPlan.len > 0):
        raise newException(ValueError, "Ordered outputs require Overdrive and an authorized check. Choose one graph source.")
      if outputPlan.len > 0:
        if getFileSize(outputPlan) > 16000:
          raise newException(ValueError, "The output plan exceeds 16 KiB.")
        run.units = parseGraph(parseFile(outputPlan))
        for unit in run.units:
          if unit.outputs.len != 1:
            raise newException(ValueError, "A staged output plan requires one file per unit.")
      else: run.units = orderedOutputs(outputs.split(','))
      run.orderedArtifacts = true
      run.stage = engineer
    run.contextBytes = contextBytes
    run.decompose = decompose
    run.unitCompile = unitCompile
    if manifest.len > 0:
      if getFileSize(manifest) > 16384: raise newException(ValueError, "Agent manifest exceeds 16 KiB.")
      run.setAgents(parseFile(manifest))
    path = sessionPath("")
  else:
    path = sessionPath(args[1])
    run = loadObjective(path)
    if args[0] == "status":
      if args.len == 3 and args[2] == "--json":
        echo $(%*{"id":args[1], "state": $run.state, "reason":run.reason, "mode": $run.mode,
          "single_agent":run.singleAgent, "model_calls":run.attempts, "tool_calls":run.calls,
          "repair_rounds":run.rounds, "prompt_tokens":run.promptTokens, "charged_output_tokens":run.tokens,
          "elapsed_ms":run.elapsedMs, "load_ns":run.loadNs, "last_model":run.model,
          "peak_context_bytes":run.peakContextBytes,"checks":run.checks,"failed_checks":run.failedChecks,
          "invalid_actions":run.invalidActions,"repeated_actions":run.repeatedActions,
          "replans":run.replans,"units":run.units.len,
          "independent_passed":run.independentPassed,"current_acceptance":run.currentAcceptance,
          "review_status":run.reviewStatus,"best_snapshot":run.bestSnapshot,
          "first_failure":run.firstFailure,"deterministic_tried":run.deterministicTried,"deterministic_kept":run.deterministicKept,"rollbacks":run.rollbacks})
        return 0
      if args.len != 2: raise newException(ValueError, "Status accepts an objective ID and optional --json.")
      echo "State ", run.state, " · ", run.reason.terminalText
      echo "Model calls ", run.attempts, " · Tool calls ", run.calls, " · Repairs ", run.rounds
      echo "Prompt tokens ", run.promptTokens, " · Charged output tokens ", run.tokens
      echo "Elapsed ms ", run.elapsedMs, " · Model load ns ", run.loadNs
      if run.finalReport.len > 0: echo "Model report\n", run.finalReport.terminalText
      if run.review.len > 0: echo "Model review\n", run.review.terminalText
      if run.checkFeedback.len > 0: echo "Verifier output\n", run.checkFeedback.terminalText
      return 0
    var extra: array[6,int]
    var extend = false
    for arg in args[2 .. ^1]:
      let parts = arg.split('=', maxsplit = 1)
      let index = ["--add-seconds","--add-tokens","--add-calls","--add-tools",
        "--add-prompt-tokens","--add-repairs"].find(parts[0])
      if index >= 0 and parts.len == 2:
        extra[index] = parseInt(parts[1])
        extend = true
      elif arg.startsWith("--model="): model = arg[8 .. ^1]
      elif arg.startsWith("--endpoint="): endpoint = arg[11 .. ^1]
      else: raise newException(ValueError, "Unknown resume option.")
    if extend:
      path.extendSaved(extra[0],extra[1],extra[2],extra[3],extra[4],extra[5])
      run = loadObjective(path)
  if candidates.len > 0:
    if endpoint.len > 0 or model.len > 0:
      raise newException(ValueError, "Candidates use the installed local catalog and their own explicit tags.")
    let installed = await catalog("/api/tags", getMonoTime() + initDuration(seconds = 3))
    let result = await run.explore(installed, candidates, proc(event: JsonNode) = stderr.writeLine($event))
    var records = newJArray()
    for item in result.attempts: records.add item
    echo $(%*{"winner":result.winner,"winner_session":result.winnerSession,"candidates":records})
    return (if result.winner.len > 0: 0 else: 1)
  stderr.writeLine("Objective ", path.extractFilename, " · ", run.mode, " · ", run.permission)
  let observe: Observe = proc(event: JsonNode) = stderr.writeLine($event)
  if endpoint.len == 0:
    let installed = await catalog("/api/tags", getMonoTime() + initDuration(seconds = 3))
    await run.execute(path, installed, model, observe)
  else:
    let provider = compatibleProvider(endpoint)
    let models = await provider.discover(getMonoTime() + initDuration(seconds = 5))
    if models.len == 0: raise newException(ValueError, "Compatible endpoint did not list any models.")
    let generate: Generate = proc(tag: string; messages: JsonNode; cap: int; deadline: MonoTime): Future[Reply] =
      provider.generate(tag, messages, cap, deadline)
    await run.execute(path, nil, model, observe, generate, models)
  echo "State ", run.state, " · ", run.reason.terminalText
  if run.independentPassed: echo "Independent acceptance passed · Review ", run.reviewStatus
  if run.finalReport.len > 0: echo "Model report\n", run.finalReport.terminalText
  if run.review.len > 0: echo "Model review\n", run.review.terminalText
  if run.checkFeedback.len > 0: echo "Verifier output\n", run.checkFeedback.terminalText
  echo "Artifacts ", path / "artifacts"
  if run.state in {verified, delivered}: return 0
  return 1
