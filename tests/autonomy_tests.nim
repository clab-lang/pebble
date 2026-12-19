import std/[asyncdispatch, json, monotimes, os, strutils, tempfiles, times, unittest]
import core/swarm/autonomy/[exploration, graph, providers, runner, tools]
import core/swarm/[ollama, workflow]

suite "Workspace objectives":
  setup:
    let root = createTempDir("pebble-test-", "")
    createDir(root / "workspace")
    createDir(root / "run")
    createDir(root / "run" / "artifacts")
    let home = root / "workspace"
    let artifacts = root / "run" / "artifacts"
    let deadline = getMonoTime() + initDuration(seconds = 10)
  teardown:
    removeDir(root)

  test "typed edits reject traversal, links, conflicts, and read-only writes":
    let editable = workspace(home, editing, @[], artifacts)
    let reader = workspace(home, readOnly, @[], artifacts)
    writeFile(root / "outside", "outside")
    createSymlink(root / "outside", home / "link")
    check not (waitFor reader.call(%*{"tool":"read","path":"link"}, deadline)).ok
    check not (waitFor reader.call(%*{"tool":"read","path":"../outside"}, deadline)).ok
    check not (waitFor reader.call(%*{"tool":"create","path":"new","text":"value"}, deadline)).ok
    check (waitFor editable.call(%*{"tool":"create","path":"new","text":"value"}, deadline)).ok
    check not (waitFor editable.call(%*{"tool":"create","path":"new","text":"overwrite"}, deadline)).ok
    check (waitFor editable.call(%*{"tool":"replace","path":"new","old":"value","text":"second"}, deadline)).ok
    check readFile(home / "new") == "second"
    check readFile(root / "outside") == "outside"

  test "simulated model reports cannot verify an objective":
    let run = newObjective("Report", home, runner.scout, readOnly, @[])
    let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
    let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
        deadline: MonoTime): Future[Reply] {.async.} =
      return Reply(text: """{"done":true,"summary":"All tests passed.","approve":true,"actions":[]}""", outputTokens: 20)
    waitFor run.execute(root / "run", models, override = defaultModel, generate = scripted)
    check run.state == delivered
    check (root / "run").loadObjective().tokens == 20
    check (root / "run").loadObjective().reason.contains("No independent verification")

  test "compatible endpoint is restricted to explicit loopback":
    check compatibleProvider("http://127.0.0.1:8080/v1").base.endsWith("/v1")
    expect ValueError:
      discard compatibleProvider("http://example.com:8080/v1")

  test "rewrite requires the observed file revision":
    let editable = workspace(home, editing, @[], artifacts)
    writeFile(home / "source", "first")
    let observed = waitFor editable.call(%*{"tool":"read","path":"source"}, deadline)
    let revision = observed.output.splitLines()[0][9 .. ^1]
    let action = %*{"tool":"rewrite", "path":"source", "revision":revision, "text":"next"}
    check (waitFor editable.call(action, deadline)).ok
    check not (waitFor editable.call(action, deadline)).ok
    check readFile(home / "source") == "next"

  test "a passing isolated command preserves the verified snapshot":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      writeFile(home / "visible.txt", "visible")
      writeFile(home / ".private", "hidden")
      let checked = workspace(home, commands, @["/usr/bin/sh", "-ec",
        "test \"$(cat visible.txt)\" = visible && test ! -e .private && " &
        "test -z \"$PEBBLE_TEST_ISOLATION\" && echo verified > /out/result.txt"], artifacts)
      let result = waitFor checked.call(%*{"tool":"check"}, deadline)
      checkpoint result.output
      check result.ok
      check result.exitCode == 0
      check result.output.contains("Verified source snapshot")
      check not fileExists(home / "result.txt")

  test "repeated verifier errors trigger replanning then a bounded blocker":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let run = newObjective("Check the project", home, runner.overdrive, commands,
        @["/usr/bin/false"], seconds = 15)
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        return Reply(text: """{"done":true,"summary":"Ready to check.","approve":true,"actions":[]}""", outputTokens: 5)
      waitFor run.execute(root / "run", models, override = defaultModel, generate = scripted)
      check run.state == blocked
      check run.replans == 1
      check run.rounds == 4
      check run.reason.contains("repeatedly failed")

  test "the reviewer receives changed source and the host checks it independently":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let run = newObjective("Write the fixture", home, runner.swarm, commands,
        @["/usr/bin/sh", "-ec", "test \"$(cat deliverable.txt)\" = reviewed"], seconds = 15)
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      var called = 0
      let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        inc called
        let text = case called
          of 1: """{"done":true,"summary":"Write a deliverable.","approve":false,"actions":[]}"""
          of 2: """{"done":true,"summary":"Created the source.","approve":false,"actions":[{"tool":"create","path":"deliverable.txt","text":"reviewed"}]}"""
          else:
            let context = parseJson(messages[1]["content"].getStr)
            check context["review_sources"][0]["path"].getStr == "deliverable.txt"
            check context["review_sources"][0]["content"].getStr.endsWith("\nreviewed")
            """{"done":true,"summary":"Checked the source.","approve":true,"actions":[]}"""
        return Reply(text: text, outputTokens: 10)
      waitFor run.execute(root / "run", models, override = defaultModel, generate = scripted)
      check called == 3
      check run.state == RunState.verified
      check run.changedPaths == @["deliverable.txt"]

  test "a revision-checked splice preserves adjacent lines and rejects stale edits":
    let editable = workspace(home, editing, @[], artifacts)
    writeFile(home / "source", "keep\nold\nlast\n")
    let observed = waitFor editable.call(%*{"tool":"read","path":"source"}, deadline)
    let revision = observed.output.splitLines()[0][9 .. ^1]
    let request = %*{"tool":"splice","path":"source","revision":revision,
      "line":2,"count":1,"text":"new"}
    check (waitFor editable.call(request, deadline)).ok
    check not (waitFor editable.call(request, deadline)).ok
    check readFile(home / "source") == "keep\nnew\nlast\n"

  test "dependency units are type-checked before dependent source is requested":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let run = newObjective("Create two small Nim modules", home, runner.overdrive, commands,
        @["/usr/bin/sh", "-ec",
          "nim c --hints:off --nimcache:/tmp/cache --out:/out/app main.nim && test \"$(/out/app)\" = 6"],
        seconds = 20)
      run.decompose = true
      run.unitCompile = true
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      var step = 0
      let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        inc step
        let answer = case step
          of 1:
            %*{"done":true,"summary":"Build library then entry point.","actions":[],"units":[
              {"id":"entry","criterion":"CLI prints the result","dependencies":["library"],"inputs":["calc.nim"],"outputs":["main.nim"]},
              {"id":"library","criterion":"Library type-checks","dependencies":[],"inputs":[],"outputs":["calc.nim"]}]}
          of 2:
            check parseJson(messages[1]["content"].getStr)["current_subtask"]["id"].getStr == "library"
            %*{"done":true,"summary":"Library ready.","actions":[
              {"tool":"create","path":"calc.nim","text":"proc twice*(n: int): int = n * 2\n"}]}
          of 3:
            let context = parseJson(messages[1]["content"].getStr)
            check context["current_subtask"]["id"].getStr == "entry"
            check "proc twice*" in context["verified_inputs"][0]["content"].getStr
            check run.units[1].state == checked
            %*{"done":true,"summary":"Entry point ready.","actions":[
              {"tool":"create","path":"main.nim","text":"import calc\necho twice(3)\n"}]}
          else:
            %*{"done":true,"approve":true,"summary":"Inspected both files.","findings":[],"actions":[]}
        return Reply(text: $answer, outputTokens: 20)
      waitFor run.execute(root / "run", models, override = defaultModel, generate = scripted)
      check run.state == RunState.verified
      check run.checks == 3
      check run.units[0].state == checked

  test "a deterministic patch is rolled back when the authorized diagnostic does not change":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let source = "proc calc(n: int): int\n  n + 1\n"
      writeFile(home / "sample.nim", source)
      let run = newObjective("Fix sample.nim", home, runner.overdrive, commands,
        @["/usr/bin/sh","-ec",
          "echo \"/workspace/sample.nim(2, 3) Error: invalid indentation, maybe you forgot a '=' at /workspace/sample.nim(1, 21) ?\"; exit 1"],
        seconds = 15)
      run.limits.modelCalls = 1
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      let ignore: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        return Reply(text: """{"done":false,"summary":"Need evidence.","actions":[]}""", outputTokens: 8)
      waitFor run.execute(root / "run", models, override = defaultModel, generate = ignore)
      check run.deterministicTried == 1
      check run.deterministicKept == 0
      check run.rollbacks == 1
      check readFile(home / "sample.nim") == source

  test "review interruption preserves an independently passed check":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let run = newObjective("Create evidence", home, runner.swarm, commands,
        @["/usr/bin/sh","-ec","test \"$(cat note.txt)\" = evidence"], seconds = 15)
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      var calls = 0
      let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        inc calls
        case calls
        of 1: return Reply(text: """{"done":true,"summary":"Plan.","actions":[]}""", outputTokens: 8)
        of 2: return Reply(text: """{"done":true,"summary":"Created.","actions":[{"tool":"create","path":"note.txt","text":"evidence"}]}""", outputTokens: 8)
        else: raise newException(Stopped, "review deadline")
      waitFor run.execute(root / "run", models, override = defaultModel, generate = scripted)
      check run.state == RunState.verified
      check run.currentAcceptance
      check run.reviewStatus == "interrupted"
      check run.bestSnapshot.startsWith("verified-")

  test "sequential exploration isolates candidates and selects a verified workspace":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let prior = getEnv("XDG_STATE_HOME")
      let existed = existsEnv("XDG_STATE_HOME")
      putEnv("XDG_STATE_HOME", root / "branch-state")
      defer:
        if existed: putEnv("XDG_STATE_HOME", prior)
        else: delEnv("XDG_STATE_HOME")
      writeFile(home / "base.txt", "source")
      let models = %*{"models":[
        {"name":"trial-a","size":1,"digest":"first"},
        {"name":"trial-b","size":1,"digest":"second"}]}
      let seed = newObjective("Create a choice file", home, runner.scout, commands,
        @["/usr/bin/sh","-ec","test \"$(cat choice.txt)\" = good"], seconds = 20)
      let scripted: Generate = proc(model: string; messages: JsonNode; cap: int;
          deadline: MonoTime): Future[Reply] {.async.} =
        let answer = if model == "trial-a": "bad" else: "good"
        return Reply(text: $(%*{"done":true,"actions":[
          {"tool":"create","path":"choice.txt","text":answer}]}), outputTokens: 6)
      let selected = waitFor seed.explore(models, @["trial-a","trial-b"], generate = scripted)
      check selected.attempts.len == 2
      check selected.winner.len > 0
      check readFile(selected.winner / "choice.txt") == "good"
      check not fileExists(home / "choice.txt")
      check readFile(home / "base.txt") == "source"

  test "explicit extension reopens a budget stop and preserves usage":
    let run = newObjective("Bounded objective", home, runner.scout, readOnly, @[])
    run.limits.modelCalls = 1
    let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
    let one: Generate = proc(model: string; messages: JsonNode; cap: int;
        deadline: MonoTime): Future[Reply] {.async.} =
      return Reply(text: """{"done":false,"actions":[]}""", outputTokens: 5)
    waitFor run.execute(root / "run", models, override = defaultModel, generate = one)
    check run.reason.contains("budget")
    (root / "run").extendSaved(15, 800, 2, 0, 0, 0)
    let extended = (root / "run").loadObjective
    check extended.tokens == 5
    check extended.attempts == 1
    check extended.limits.modelCalls == 3

  test "tool deadline during speculative recompilation restores the prior revision":
    if getEnv("PEBBLE_TEST_ISOLATION") != "1":
      skip()
    else:
      let source = "proc calc(n: int): int\n  n + 1\n"
      writeFile(home / "sample.nim", source)
      let run = newObjective("Fix sample.nim", home, runner.overdrive, commands,
        @["/usr/bin/sh","-ec",
          "if grep -q '=' sample.nim; then sleep 3; else " &
          "echo \"/workspace/sample.nim(2, 3) Error: invalid indentation, maybe you forgot a '=' at /workspace/sample.nim(1, 21) ?\"; exit 1; fi"],
        seconds = 1)
      let models = %*{"models":[{"name":defaultModel,"size":1,"digest":"test"}]}
      waitFor run.execute(root / "run", models, override = defaultModel)
      check run.state == stopped
      check run.deterministicTried == 1
      check run.rollbacks == 1
      check readFile(home / "sample.nim") == source
