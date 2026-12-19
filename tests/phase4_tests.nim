import std/[json, strutils, unittest]
import core/swarm/autonomy/[context, diagnostics, graph, knowledge, specialists]

suite "Phase IV compiler intelligence":
  test "primary diagnostic locates the related declaration and ignores cascades":
    let log = "/workspace/main.nim(2, 3) Error: invalid indentation, maybe you forgot a '=' at /workspace/main.nim(1, 25) ?\n" &
      "/workspace/main.nim(3, 2) Error: expression expected"
    let item = parseNim(log)
    check item.category == "syntax.indentation"
    check item.at.path == "main.nim"
    check item.at.column == 3
    check item.focus.line == 1
    check item.omitted == 1
    let source = "proc twice(n: int): int\n  n * 2"
    let candidate = item.syntaxCandidate(source, "revision")
    check candidate["text"].getStr == "proc twice(n: int): int ="
    check item.syntaxCandidate("proc twice(n: int): int =\n  n * 2", "revision").kind == JNull

  test "type recovery and language retrieval include tested JSON construction":
    let item = parseNim("/workspace/sample.nim(1, 1) Error: type mismatch: got '(string, bool)' but expected '(string, int)'")
    check item.actual == "(string, bool)"
    check item.expected == "(string, int)"
    check "%* macro" in $nimKnowledge("Build a Nim JSON CLI", item)
    # Keep the catalog's generic example executable against the installed Nim library.
    let sample = %*{"label": "blue", "count": 2, "enabled": true}
    check parseJson($sample)["enabled"].getBool

  test "JSON conversion candidate is local and matches the diagnosed types":
    let item = parseNim("/workspace/sample.nim(1, 1) Error: type mismatch: got 'JsonNode' but expected 'seq[JsonNode]'")
    let expression = "  return parseJson(readFile(\"test.json\"))"
    check item.typeCandidate(expression, "test")["text"].getStr.endsWith(".getElems()")
    check item.typeCandidate(expression & " & other()", "test").kind == JNull
    check item.typeCandidate("  echo parseJson(\"[]\")", "test").kind == JNull
    let entries: seq[JsonNode] = parseJson("[1,2]").getElems()
    check entries.len == 2

  test "context is byte bounded and keeps whole structured values":
    let objective = "λ".repeat(1800)
    let evidence = newJArray()
    evidence.add %*{"provenance":"compiler","content":"a".repeat(5000)}
    let output = compileContext([("objective", %objective), ("evidence", evidence)], 2048)
    check ($output).len <= 2048
    check parseJson($output)["objective"].getStr.len > 0
    check output["objective"].getStr.len mod 2 == 0

  test "graph follows dependencies and rejects cycles":
    let nodes = %*[
      {"id":"tests","criterion":"Tests run","outputs":["tests.nim"],"inputs":["library.nim"],"dependencies":["library"]},
      {"id":"library","criterion":"Compiles","outputs":["library.nim"],"inputs":[],"dependencies":[]}]
    var tasks = parseGraph(nodes)
    check tasks.nextUnit == 1
    tasks[1].state = checked
    check tasks.nextUnit == 0
    nodes[1]["dependencies"] = %*["tests"]
    expect ValueError: discard parseGraph(nodes)

  test "specialists require an installed tag, matching language and enough context":
    let manifest = %*{"specialists":[{"model":"local-coder","languages":["nim"],"context_bytes":3000,"after_failures":2}]}
    manifest.validateSpecialists()
    check manifest.specialty("nim", 4096, ["local-coder"], 2)["model"].getStr == "local-coder"
    check manifest.specialty("nim", 2048, ["local-coder"], 2).kind == JNull
    check manifest.specialty("nim", 4096, ["other"], 2).kind == JNull
    check observedChoice([ModelScore(tag:"unproven",language:"nim"),
                          ModelScore(tag:"local-coder",language:"nim",repairChecks:3,repairPassed:2)],
                         ["unproven","local-coder"], "nim") == "local-coder"
