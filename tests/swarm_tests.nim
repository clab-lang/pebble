import std/[asyncdispatch, json, monotimes, os, strutils, tempfiles, times, unittest]
import core/swarm/[conversation, ollama, puzzle, search, storage, workflow]

let demo = parsePuzzle(%*{"id": "unique-odd",
  "objective": "Return distinct odd integers in original order.",
  "examples": [{"input": [5, 5, 2, 1], "expected": [5, 1]}]})

proc scripted(outputs: seq[string]; prompts: ref seq[JsonNode] = nil): Generator =
  var count = 0
  result = proc(model: string; messages, format: JsonNode; seed, cap: int;
      deadline: MonoTime): Future[Reply] =
    result = newFuture[Reply]("scripted test generator")
    if not prompts.isNil: prompts[].add messages
    result.complete Reply(text: outputs[count], outputTokens: min(cap, 12))
    inc count

proc noSave(_: Session) = discard

suite "Pebble Swarm verifier":
  test "operation order, signed parity and duplicate removal":
    let program = parseProgram("""{"steps":["odd","unique","abs"]}""")
    let cases = parseExamples(%*[
      {"input": [-5, 5, -5, 2, -3], "expected": [5, 5, 3]},
      {"input": [], "expected": []}])
    check program.assess(cases).passed == 2

  test "rejects arbitrary operations and bounds intermediate values":
    expect ValueError:
      discard parseProgram("""{"steps":["shell"]}""")
    check @["square"].assess(@[Example(input: @[1001], expected: @[])]).passed == 0

  test "strict mode uses catalog metadata and admits at most 500M":
    let fixture = %*{"models": [
      {"name": "small", "size": 100, "digest": "a", "details": {"parameter_size": "0.5B"}},
      {"name": "large", "size": 100, "digest": "b", "details": {"parameter_size": "501M"}},
      {"name": "unknown", "size": 100, "digest": "c", "details": {}},
      {"name": "remote", "size": 100, "digest": "d", "remote_host": "example.test"}]}
    check fixture.modelInfo("small", true)["digest"].getStr == "a"
    expect ValueError: discard fixture.modelInfo("large", true)
    expect ValueError: discard fixture.modelInfo("unknown", true)
    expect ValueError: discard fixture.modelInfo("remote", false)

suite "Pebble Swarm workflow":
  test "fresh inspector uses verified failure, and a checkpoint resumes":
    let dir = createTempDir("pebble-test-", "")
    defer: removeDir(dir)
    let lock = dir.acquire()
    defer: lock.release()
    expect IOError: discard dir.acquire()
    let session = newSession(demo, swarmPersistent, defaultProfile,
      defaultBudget, newJObject())
    let prompts = new(seq[JsonNode])
    let saveCheckpoint = proc(current: Session) = dir.save(current)
    waitFor session.execute(scripted(@["""{"steps":["odd"]}"""], prompts),
      saveCheckpoint, pauseAfter = 1)
    check session.status == paused
    let resumed = dir.load()
    check resumed.bestProgram == @["odd"]
    waitFor resumed.execute(scripted(@["""{"steps":["odd","unique"]}"""], prompts),
      saveCheckpoint)
    check resumed.status == verified
    check resumed.attempts[1].role == "inspector"
    check resumed.bestProgram == @["odd", "unique"]
    check resumed.chargedTokens == 24
    check prompts[].len == 2
    check prompts[][0][0]["content"].getStr.startsWith("Worker")
    check prompts[][1][0]["content"].getStr.startsWith("Inspector")
    check "expected" in prompts[][1][1]["content"].getStr
    check dir.load().status == verified

  test "unfinished work retains the reserved charge and consumes an attempt":
    let session = newSession(demo, persistent, defaultProfile,
      Budget(attempts: 3, seconds: 10, tokens: 28, perCall: 16, seed: 0), newJObject())
    session.attempts.add Attempt(state: reserved, charged: 16)
    let resumed = decode(session.encode)
    waitFor resumed.execute(scripted(@[]), noSave)
    check resumed.status == exhausted
    check resumed.attempts[0].state == interrupted
    check resumed.chargedTokens == 16

  test "independent candidates cannot overwrite a better program":
    let session = newSession(demo, swarm, defaultProfile, defaultBudget, newJObject())
    let prompts = new(seq[JsonNode])
    waitFor session.execute(scripted(@["""{"steps":["odd","unique"]}""",
      """{"steps":["even"]}"""], prompts), noSave)
    check session.status == verified
    check session.best == 0
    check session.attempts[1].regression
    check prompts[][0][1] == prompts[][1][1]

  test "duplicates and repeated failures trigger an alternative strategy":
    let session = newSession(demo, persistent, defaultProfile, defaultBudget, newJObject())
    let wrong = """{"steps":["even"]}"""
    waitFor session.execute(scripted(@[wrong, wrong,
      """{"steps":["unique","odd"]}"""]), noSave)
    check session.status == verified
    check session.attempts[1].state == duplicate
    check session.attempts[2].approach.startsWith("Try a different operation sequence")

suite "Typed synthesis":
  let scalarTask = parsePuzzle(%*{"id": "total-even",
    "objective": "Sum even inputs",
    "examples": [{"input": [0,3,2,-4], "expected": -2},
      {"input": [5,6,7,10], "expected": 16},
      {"input": [3,5], "expected": 0}]})

  test "typed reductions and slices validate their contracts":
    check @["even", "sum"].assess(scalarTask.examples).passed == 3
    check @["even"].assess(scalarTask.examples).passed == 0
    check parseProgram("""{"steps":["slice:2:3","sum"]}""") == @["slice:2:3", "sum"]
    expect ValueError: discard parseProgram("""{"steps":["sum","reverse"]}""")
    expect ValueError: discard parseProgram("""{"steps":["slice:-1:3"]}""")
    let emptyMin = @["min"].assess(@[Example(input: @[], expected: @[0], scalar: true)])
    check emptyMin.passed == 0
    check emptyMin.counterexample.hasKey("error")

  test "enumeration fits examples with no inference and honors the node budget":
    let session = newSession(scalarTask, enumerate, defaultProfile, defaultBudget,
      newJObject(), SearchLimits(nodes: 3000, depth: 3, beam: 0))
    waitFor session.execute(scripted(@[]), noSave)
    check session.status == verified
    check session.bestScore == 3
    check session.attempts.len == 0
    check session.searches[0].tested <= 3000
    check decode(session.encode).bestProgram == session.bestProgram
    let capped = waitFor synthesize(scalarTask.examples, @[],
      SearchLimits(nodes: 1, depth: 3), getMonoTime() + initDuration(seconds = 1))
    check capped.tested == 1
    check not capped.solved

  test "guidance can prioritize a branch without changing verification":
    let session = newSession(scalarTask, guided, defaultProfile, defaultBudget,
      newJObject(), SearchLimits(nodes: 300, depth: 3))
    let prompts = new(seq[JsonNode])
    waitFor session.execute(scripted(@["""{"steps":["even"]}"""], prompts), noSave)
    check session.status == verified
    check session.bestProgram == @["even", "sum"]
    check session.attempts[0].role == "guide"
    check prompts[].len == 1

  test "old checkpoints supply defaults for added fields":
    let previous = newSession(demo, single, defaultProfile, defaultBudget, newJObject()).encode
    previous.delete("searchLimits")
    previous.delete("searches")
    check decode(previous).searchLimits.nodes == defaultSearch.nodes

suite "LE SWARM conversations":
  test "chat selection prefers the local general model and excludes embedding and cloud tags":
    let installed = %*{"models": [
      {"name": "example-embed", "digest": "embed", "size": 200000000},
      {"name": "example-cloud", "digest": "cloud", "size": 450000000},
      {"name": "coder:1.5b-instruct", "digest": "coder", "size": 900000000},
      {"name": defaultModel, "digest": "general", "size": 397000000}
    ]}
    check installed.eligibleChatModels == @[defaultModel, "coder:1.5b-instruct"]
    check installed.selectChatModel("example-cloud") == defaultModel
    check installed.selectChatModel("coder:1.5b-instruct") == "coder:1.5b-instruct"

  test "follow-ups receive complete turns without feeding stopped output back":
    let thread = newConversation()
    thread.turns = @[Turn(input: "My project is Cedar.", response: "Got it.", status: answered),
      Turn(input: "A stopped request", response: "unfinished", status: stoppedTurn)]
    let request = thread.messages("What is the project name?")
    check request.len == 4
    check request[1]["content"].getStr == "My project is Cedar."
    check request[2]["role"].getStr == "assistant"
    check request[3]["content"].getStr == "What is the project name?"
    thread.turns.add Turn(input: "A very large older message", response: repeat("x", 8000), status: answered)
    check thread.messages("Latest").len == 2

  test "saved conversations keep partial output and recover interrupted requests":
    let folder = createTempDir("leswarm-chat-test-", "")
    defer: removeDir(folder)
    let original = newConversation()
    original.turns = @[Turn(input: "First", response: "done", status: answered, outputTokens: 2),
      Turn(input: "Second", response: "partial", status: queued)]
    folder.saveConversation(original)
    let restored = folder.loadConversation()
    check restored.turns[0] == original.turns[0]
    check restored.turns[1].status == stoppedTurn
    check restored.turns[1].response == "partial"

  test "direct external actions and requests for advice are distinguished":
    check externalAction("Can you run the command uptime?").len > 0
    check externalAction("How can I run the command uptime?").len == 0

  test "literal list requests use the typed operations without guessed verification data":
    check directList("Sort this list: [3,1,2].") == "[1,2,3]"
    check directList("sum [-2,4,9]") == "11"
    check directList("Explain how to sort [2,1]") == ""
    check directList("min []").contains("nonempty")
