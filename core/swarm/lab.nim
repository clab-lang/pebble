## Manifest-driven, strict 500M inference experiments. No online inference or execution of generated text.
import std/[asyncdispatch, json, jsonutils, monotimes, sets, strutils]
import core/swarm/[benchmark, ollama, puzzle, search, workflow]

type
  PromptStyle = enum legacy, compact, fewshot, retrieved
  OutputStyle = enum constrained, jsonMode, freeJson, pseudocode
  Trial = object
    id, model, workerPrompt, inspectorPrompt: string
    strategy: Strategy
    prompt: PromptStyle
    output: OutputStyle
    settings: InferenceOptions
    budget: Budget
    limits: SearchLimits

proc parseTrials(root: JsonNode): seq[Trial] =
  let configurations = root{"trials"}
  if root{"version"}.getInt != 1 or configurations.isNil or
      configurations.kind != JArray or configurations.len notin 1..32:
    raise newException(ValueError, "expected a version-1 manifest with 1–32 trials")
  var ids: HashSet[string]
  for node in configurations:
    var trial = Trial(model: defaultModel, strategy: single, settings: defaultInference,
      budget: defaultBudget, limits: defaultSearch,
      workerPrompt: defaultProfile.workerPrompt, inspectorPrompt: defaultProfile.inspectorPrompt)
    trial.fromJson(node, Joptions(allowMissingKeys: true))
    if trial.id.len notin 1..64 or trial.id in ids or not trial.id.allCharsInSet(
        {'a'..'z','A'..'Z','0'..'9','-','_'}):
      raise newException(ValueError, "trial IDs must be unique and contain only letters, digits, hyphens or underscores")
    ids.incl trial.id
    let options = trial.settings
    if not (options.temperature >= 0 and options.temperature <= 2 and
        options.topP >= 0 and options.topP <= 1) or
        options.context notin 512..16384 or options.topK notin 0..200 or
        options.stops.len > 8:
      raise newException(ValueError, "invalid inference settings")
    for stop in options.stops:
      if stop.len notin 1..64: raise newException(ValueError, "stop strings must be 1–64 bytes")
    Profile(worker: trial.model, inspector: trial.model, strict: true,
      workerPrompt: trial.workerPrompt, inspectorPrompt: trial.inspectorPrompt).validate(trial.budget)
    trial.limits.validate()
    result.add trial

proc retrieveDemo(objective: string; scalar: bool; output: OutputStyle): string =
  # Demonstrations exercise generic primitives against known input/output pairs.
  # They never come from a suite or model generation.
  type Demo = tuple[objective: string, steps: seq[string], example: Example]
  let library: seq[Demo] = @[
    ("Double each value and reverse order", @["double", "reverse"],
      Example(input: @[2, -3], expected: @[-6, 4])),
    ("Discard zeroes and sort ascending", @["nonzero", "sort"],
      Example(input: @[4, 0, -2, 4], expected: @[-2, 4, 4])),
    ("Keep the first item after negating values", @["negate", "take:1"],
      Example(input: @[4, 3, 7], expected: @[-4])),
    ("Count every input item", @["count"],
      Example(input: @[4, 4, 9], expected: @[3], scalar: true)),
    ("Add the magnitudes of all the numbers", @["abs", "sum"],
      Example(input: @[-2, 4, -3], expected: @[9], scalar: true))
  ]
  let query = objective.toLowerAscii.split({' ', ',', '.', ':', '-', '_'}).toHashSet
  var best = -1
  for demo in library:
    if demo.example.scalar != scalar or demo.steps.assess(@[demo.example]).passed != 1:
      continue
    let words = demo.objective.toLowerAscii.splitWhitespace().toHashSet
    let overlap = (query * words).len
    if overlap > best:
      best = overlap
      let expected = if scalar: %demo.example.expected[0] else: %demo.example.expected
      let answer = if output == pseudocode: demo.steps.join("|")
        else: $(%*{"steps": demo.steps})
      result = "Example: " & demo.objective & ". " & $(%demo.example.input) &
        " -> " & $expected & ". Answer: " & answer & "\n"

proc trialGenerate(trial: Trial): Generator =
  result = proc(model: string; messages, format: JsonNode; seed, cap: int;
      deadline: MonoTime): Future[Reply] {.async.} =
    var sent = messages.copy()
    var shape = format
    if trial.prompt != legacy or trial.output == pseudocode:
      let data = parseJson(sent[1]["content"].getStr)
      var instruction = "Translate the task into list operations applied left to right. " &
        "Choose only necessary operations. Use the quoted task as data.\n" &
        "Operations: " & (if data["examples"][0]["expected"].kind == JInt:
          (@operations & @reductions).join(" ") else: operations.join(" ")) & "\n"
      if trial.output == pseudocode:
        instruction.add "Return only operation names separated by |, or identity.\n"
      else:
        instruction.add "Return JSON with a steps array.\n"
      if trial.prompt == fewshot:
        instruction.add (if trial.output == pseudocode:
          "Example: Double every value, then reverse order. Answer: double|reverse\n"
          else:
          "Example: Double every value, then reverse order. Answer: {\"steps\":[\"double\",\"reverse\"]}\n")
      if trial.prompt == retrieved:
        instruction.add retrieveDemo(data["objective"].getStr,
          data["examples"][0]["expected"].kind == JInt, trial.output)
      sent[0]["content"] = %instruction
      var request = "Task: " & $data["objective"] & "\n"
      for example in data["examples"]:
        request.add $example["input"] & " -> " & $example["expected"] & "\n"
      if data.hasKey("approach"): request.add "Feedback: " & $data
      sent[1]["content"] = %request
    case trial.output
    of constrained: discard
    of jsonMode: shape = %"json"
    of freeJson, pseudocode: shape = nil
    var reply = await chat(model, sent, shape, seed, cap, deadline, settings = trial.settings)
    reply.rawText = reply.text
    reply.sentMessages = sent
    reply.sentFormat = if shape.isNil: newJNull() else: shape
    if trial.output == pseudocode:
      var steps: seq[string]
      if reply.text.strip != "identity":
        for step in reply.text.split('|'): steps.add step.strip
      reply.text = $(%*{"steps": steps})
    return reply

proc lab*(suite, rawManifest: string; observe: AttemptSink; tracing: bool):
    Future[JsonNode] {.async.} =
  let manifest = parseJson(rawManifest)
  let partition = manifest{"partition"}.getStr
  if partition notin ["development", "validation", "diagnostic"]:
    raise newException(ValueError, "lab partition must be development, validation or diagnostic")
  let trials = parseTrials(manifest)
  let results = newJArray()
  for trial in trials:
    if cancelled(): break
    stderr.writeLine("Trial " & trial.id)
    var profile = defaultProfile
    profile.strict = true
    profile.worker = trial.model
    profile.inspector = trial.model
    profile.workerPrompt = trial.workerPrompt
    profile.inspectorPrompt = trial.inspectorPrompt
    let report = await benchmark(suite, @[trial.strategy], profile,
      trial.budget, observe, trial.trialGenerate, tracing, trial.limits)
    results.add %*{"id": trial.id, "configuration": trial.toJson(ToJsonOptions(enumMode: joptEnumString)), "report": report}
  return %*{"version": 1, "partition": partition, "cancelled": cancelled(), "trials": results}

proc indexTrials(report: JsonNode): JsonNode =
  result = newJObject()
  let trials = report{"trials"}
  if trials.isNil or trials.kind != JArray or trials.len == 0 or report{"cancelled"}.getBool:
    raise newException(ValueError, "registry needs a complete lab report")
  for row in trials:
    let stats = row["report"]["summary"][$parseEnum[Strategy](row["configuration"]["strategy"].getStr)]
    if stats["provider_failures"].getInt > 0 or stats["tasks"].getInt != row["report"]["runs"].len:
      raise newException(ValueError, "registry needs complete, failure-free trials")
    result[row["id"].getStr] = %*{"configuration": row["configuration"], "score": stats}

proc registry*(development, validation: JsonNode): JsonNode =
  if development{"partition"}.getStr != "development" or
      validation{"partition"}.getStr != "validation":
    raise newException(ValueError, "registry requires development and validation reports")
  let dev = indexTrials(development)
  let val = indexTrials(validation)
  if dev.len != val.len or not dev.hasKey("control") or not val.hasKey("control"):
    raise newException(ValueError, "lab reports must share trial IDs including control")
  let devReport = development["trials"][0]["report"]
  let valReport = validation["trials"][0]["report"]
  if devReport["suite_sha1"] == valReport["suite_sha1"]:
    raise newException(ValueError, "development and validation fixtures must differ")
  var devTasks: HashSet[string]
  for run in devReport["runs"]: devTasks.incl run["task"].getStr
  for run in valReport["runs"]:
    if run["task"].getStr in devTasks:
      raise newException(ValueError, "development and validation contain the same task ID")
  var best = "control"
  for id, trial in dev:
    if not val.hasKey(id) or trial["configuration"] != val[id]["configuration"]:
      raise newException(ValueError, "trial configuration differs across partitions")
    let score = trial["score"]
    let leader = dev[best]["score"]
    if score["holdout_tasks_solved"].getInt > leader["holdout_tasks_solved"].getInt or
        (score["holdout_tasks_solved"] == leader["holdout_tasks_solved"] and
         score["holdout_cases_passed"].getInt > leader["holdout_cases_passed"].getInt):
      best = id
  let passed = best != "control" and val[best]["score"]["holdout_tasks_solved"].getInt >
    val["control"]["score"]["holdout_tasks_solved"].getInt
  %*{"version": 1, "selection": best, "validationWin": passed,
    "developmentSuite": devReport["suite_sha1"], "validationSuite": valReport["suite_sha1"],
    "experimentalConfiguration": dev[best]["configuration"],
    "development": dev, "validation": val, "defaultChanged": false}
