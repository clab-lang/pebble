## run sequential candidates independently and select only a passing private workspace.
import std/[asyncdispatch, json, os, tempfiles]
import core/swarm/autonomy/[runner, tools, cascade]

type Exploration* = object
  winner*, winnerSession*: string
  attempts*: seq[JsonNode]

proc explore*(templateRun: Objective; installed: JsonNode; models: seq[string];
    observe: Observe = nil; generate: Generate = nil): Future[Exploration] {.async.} =
  if models.len notin 2..4 or templateRun.permission != commands:
    raise newException(ValueError, "Exploration requires two to four candidates and an authorized check.")
  let root = sessionPath("")
  let baseline = createTempDir("baseline-", "", root)
  workspace(templateRun.root, readOnly, @[], "").snapshotInto(baseline)
  for index, tag in models:
    let path = sessionPath("")
    let project = createTempDir("candidate-", "", path)
    workspace(baseline, readOnly, @[], "").snapshotInto(project)
    var candidate: Objective
    new(candidate)
    candidate[] = templateRun[]
    candidate.root = project
    candidate.seconds = max(1, templateRun.seconds div models.len)
    candidate.tokenLimit = max(512, templateRun.tokenLimit div models.len)
    let limits = templateRun.limitProfile
    candidate.limits = Limits(modelCalls:max(1,limits.modelCalls div models.len),
      toolCalls:max(1,limits.toolCalls div models.len),promptTokens:max(1,limits.promptTokens div models.len),
      repairs:max(1,limits.repairs div models.len))
    candidate.cascadeEnabled = true
    candidate.rawRepair = index mod 2 == 0
    if not observe.isNil:
      observe(%*{"kind":"branch","detail":"Candidate " & $(index+1) & " · " & tag,
        "project":project,"strategy":(if candidate.rawRepair: "plain artifacts" else: "structured tool actions")})
    await candidate.execute(path, installed, tag, observe, generate)
    result.attempts.add %*{"session":path.extractFilename,"workspace":project,"model":tag,
      "passed":candidate.currentAcceptance,"review":candidate.reviewStatus,"state": $candidate.state,
      "model_calls":candidate.attempts,"tokens":candidate.tokens,"elapsed_ms":candidate.elapsedMs}
    if candidate.currentAcceptance and candidate.state == verified:
      result.winner = project
      result.winnerSession = path.extractFilename
      break
    if not observe.isNil:
      observe(%*{"kind":"candidateRejected","detail":"Verification did not select candidate " & $(index+1)})
    if candidate.reason == "cancelled": break
