## fixed-suite comparison that keeps holdout examples out of workflow state and prompts.
import std/[asyncdispatch, json, jsonutils, monotimes, strutils, times]
# the bundled SHA-1 is used only as a fixture fingerprint.
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import core/swarm/[ollama, puzzle, search, workflow]

proc peakProcessRssKiB(): JsonNode =
  try:
    for line in lines("/proc/self/status"):
      if line.startsWith("VmHWM:"): return %parseInt(line.splitWhitespace()[1])
  except CatchableError: discard
  newJNull()

proc benchmark*(raw: string; strategies: seq[Strategy]; profile: Profile;
    budget: Budget; observe: AttemptSink; generate: Generator = productionGenerate;
    tracing = false; searchLimits = defaultSearch): Future[JsonNode] {.async.} =
  let fixture = parseJson(raw)
  let tasks = fixture{"tasks"}
  if fixture{"version"}.getInt != 1 or tasks.isNil or
      tasks.kind != JArray or tasks.len notin 1..128:
    raise newException(ValueError, "expected a version-1 suite with 1 to 128 tasks")
  var suites: seq[tuple[puzzle: Puzzle, holdout: seq[Example]]]
  for entry in tasks:
    let task = parsePuzzle(entry)
    for existing in suites:
      if existing.puzzle.id == task.id: raise newException(ValueError, "duplicate benchmark task id")
    let holdout = parseExamples(entry{"holdout"})
    if holdout[0].scalar != task.examples[0].scalar:
      raise newException(ValueError, "public and holdout output types must match")
    for item in holdout:
      for example in task.examples:
        if item.input == example.input:
          raise newException(ValueError, "benchmark input occurs in both public and holdout cases")
    suites.add (task, holdout)

  let discoveryDeadline = getMonoTime() + initDuration(seconds = 5)
  var needsOllama = false
  for strategy in strategies:
    if strategy.usesOllama: needsOllama = true
  let installed = if needsOllama: await catalog("/api/tags", discoveryDeadline) else: newJObject()
  let ollamaVersion = if needsOllama: await catalog("/api/version", discoveryDeadline) else: newJNull()
  var summaries: array[Strategy, tuple[completed, hiddenCorrect, hiddenTotal, solved,
    generated, charged, prompts, repairs, regressions, duplicates, providerFailures,
    wallMs, publicSolved, searchNodes: int, maxVramBytes, searchNs, verifyNs: int64]]
  let records = newJArray()
  for index, suite in suites:
    for offset in 0 ..< strategies.len:
      if cancelled(): break
      let strategy = strategies[(index + offset) mod strategies.len]
      stderr.writeLine(suite.puzzle.id & " · " & $strategy)
      let session = newSession(suite.puzzle, strategy, profile, budget,
        identities(installed, strategy, profile), searchLimits)
      let start = getMonoTime()
      let trace = newJArray()
      let tracked: Generator = proc(model: string; messages, format: JsonNode;
          seed, cap: int; deadline: MonoTime): Future[Reply] {.async.} =
        let reply = await generate(model, messages, format, seed, cap, deadline)
        if tracing:
          let actualMessages = if reply.sentMessages.isNil: messages else: reply.sentMessages
          let actualFormat = if reply.sentMessages.isNil: format else: reply.sentFormat
          let rawText = if reply.sentMessages.isNil: reply.text else: reply.rawText
          trace.add %*{"model": model, "messages": actualMessages, "format": actualFormat,
            "seed": seed, "cap": cap, "raw": rawText, "done_reason": reply.doneReason,
            "prompt_ns": reply.promptNs}
        return reply
      await session.execute(tracked, proc(_: Session) = discard, observe)
      let elapsed = (getMonoTime() - start).inMilliseconds.int
      var holdout = Assessment(total: suite.holdout.len)
      if session.hasBest: holdout = session.bestProgram.assess(suite.holdout)
      var generated, prompts, repairs, regressions, duplicates, failures, searchNodes: int
      var verificationNs, searchNs: int64
      for pass in session.searches:
        searchNodes += pass.tested
        searchNs += pass.searchNs
      for attempt in session.attempts:
        generated += attempt.outputTokens
        prompts += attempt.promptTokens
        verificationNs += attempt.verificationNs
        if attempt.approach != "independent" and attempt.role != "guide": inc repairs
        if attempt.regression: inc regressions
        if attempt.state == duplicate: inc duplicates
        if attempt.state == providerFailed: inc failures
      var residency = newJNull()
      var vramBytes: int64
      if not cancelled() and strategy.usesOllama:
        try:
          let loaded = await catalog("/api/ps", getMonoTime() + initDuration(seconds = 2))
          residency = newJArray()
          let residents = loaded{"models"}
          if not residents.isNil and residents.kind == JArray:
            for model in residents:
              if session.models.hasKey(model{"name"}.getStr):
                vramBytes += model{"size_vram"}.getBiggestInt
                residency.add model
        except CatchableError:
          discard
      records.add %*{"task": suite.puzzle.id, "mode": $strategy,
        "status": $session.status, "reason": session.reason, "wall_ms": elapsed,
        "public_passed": max(0, session.bestScore), "public_total": suite.puzzle.examples.len,
        "search_nodes": searchNodes, "search_ns": searchNs, "verification_ns": verificationNs,
        "searches": session.searches.toJson,
        "holdout_passed": holdout.passed, "holdout_total": holdout.total,
        "generated_tokens": generated, "charged_tokens": session.chargedTokens,
        "prompt_tokens": prompts, "repair_attempts": repairs, "regressions": regressions,
        "duplicates": duplicates, "provider_failures": failures, "residency": residency,
        "candidate": (if session.hasBest: %session.bestProgram else: newJNull()),
        "attempts": session.encode["attempts"], "models": session.models}
      if tracing: records[records.len - 1]["trace"] = trace
      var summary = summaries[strategy]
      inc summary.completed
      if holdout.passed == holdout.total: inc summary.solved
      summary.hiddenCorrect += holdout.passed
      summary.hiddenTotal += holdout.total
      summary.generated += generated
      summary.charged += session.chargedTokens
      summary.prompts += prompts
      summary.repairs += repairs
      summary.regressions += regressions
      summary.duplicates += duplicates
      summary.providerFailures += failures
      summary.wallMs += elapsed
      summary.searchNs += searchNs
      summary.searchNodes += searchNodes
      summary.verifyNs += verificationNs
      if session.status == verified: inc summary.publicSolved
      summary.maxVramBytes = max(summary.maxVramBytes, vramBytes)
      summaries[strategy] = summary

  let results = newJObject()
  for strategy in strategies:
    let summary = summaries[strategy]
    results[$strategy] = %*{"tasks": summary.completed, "holdout_tasks_solved": summary.solved,
      "holdout_tasks_failed": summary.completed - summary.solved,
      "holdout_cases_passed": summary.hiddenCorrect, "holdout_cases_total": summary.hiddenTotal,
      "generated_tokens": summary.generated, "charged_tokens": summary.charged,
      "prompt_tokens": summary.prompts, "repair_attempts": summary.repairs,
      "regressions": summary.regressions, "duplicates": summary.duplicates,
      "provider_failures": summary.providerFailures, "total_wall_ms": summary.wallMs,
      "public_tasks_solved": summary.publicSolved, "search_nodes": summary.searchNodes,
      "search_ns": summary.searchNs, "verification_ns": summary.verifyNs,
      "tokens_per_solved_task": (if summary.solved > 0:
        %(summary.generated.float / summary.solved.float) else: newJNull()),
      "max_sampled_model_vram_bytes": summary.maxVramBytes}
  return %*{"version": 1, "suite_sha1": $secureHash(raw), "ollama": ollamaVersion,
    "budget": {"attempts": budget.attempts, "seconds": budget.seconds,
      "tokens": budget.tokens, "per_call": budget.perCall, "seed": budget.seed},
    "search_limits": searchLimits.toJson,
    "peak_process_rss_kib": peakProcessRssKiB(),
    "sequential_inference": true, "strict_500m": profile.strict,
    "profile": {"worker": profile.worker, "inspector": profile.inspector,
      "workerPrompt": profile.workerPrompt, "inspectorPrompt": profile.inspectorPrompt},
    "cancelled": cancelled(), "summary": results, "runs": records}
