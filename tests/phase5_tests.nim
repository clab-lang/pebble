import std/[json, strutils, unittest]
import core/swarm/autonomy/[artifacts, cascade, computation, diagnostics, repairrules, graph]

suite "Phase V cascade":
  test "artifact protocol accepts exact marker variants and rejects broken framing":
    let actions = bundleActions("<<<FILE a.nim\necho 1\n<<<END\n<<<FILE b.txt>>>\nhello\n<<<END>>>")
    check actions.len == 2
    check actions[0]["tool"].getStr == "create"
    check actions[0]["text"].getStr == "echo 1\n"
    expect ValueError: discard bundleActions("<<<FILE a>>>\nmissing end")
    expect ValueError: discard bundleActions("<<<FILE a>>>\ny\n<<<END>>>\n<<<FILE a\nz\n<<<END")
    check plainCode("```nim\necho 1\n```") == "echo 1\n"

  test "diagnostic improvements require compiler evidence or an authorized pass":
    let before = "/workspace/main.nim(2, 3) Error: invalid indentation, maybe you forgot a '=' at /workspace/main.nim(1, 20) ?"
    let after = "/workspace/main.nim(3, 2) Error: undeclared identifier: 'y'"
    let d = parseDiagnostic(before)
    check not d.progressed(d, before, before, false)
    check d.progressed(parseDiagnostic(after), before, after, false)
    check not d.progressed(Diagnostic(), before, "an assertion failed", false)
    check d.progressed(Diagnostic(), before, "passed", true)
    check registry().len >= 3

  test "a real parse repair may reveal an earlier type error":
    let before = "/workspace/main.nim(4, 30) Error: expected: ':', but got: 'keyword else'"
    let after = "/workspace/main.nim(2, 8) Error: type mismatch"
    let diagnostic = parseDiagnostic(before)
    let source = "import std/json\nlet x: int = 2\nlet ok = true\nlet z = if ok then 1 else 2"
    let candidate = diagnostic.propose(source, "revision")
    check candidate.action["text"].getStr == "let z = if ok: 1 else: 2"
    check diagnostic.progressed(parseDiagnostic(after), before, after, false)
    let member = "/workspace/main.nim(1, 5) Error: undeclared field: 'getSeq' for type json.JsonNode"
    check parseDiagnostic(member).category == "symbol.member"
    check diagnostic.progressed(parseDiagnostic(member), before, member, false)

  test "registry accepts only the diagnosed import pattern":
    let diagnostic = parseDiagnostic("/workspace/main.nim(2, 12) Error: undeclared identifier: 'filterIt'")
    let candidate = diagnostic.propose("import std/strutils\nlet a = @[4].filterIt(it > 0)\n", "revision")
    check candidate.rule == "nim.sequtils-import"
    check "import std/sequtils" in candidate.action["text"].getStr
    check diagnostic.propose("import std/sequtils\nlet a = @[4].filterIt(it > 0)\n", "revision").action.kind == JNull

  test "Python tracebacks map the operator copied source and skip tests":
    let d = parseDiagnostic("  File \"/tmp/test_tasks.py\", line 3, in test\n" &
      "  File \"/tmp/main.py\", line 9, in add\nFileNotFoundError: missing")
    check d.at.path == "main.py"
    check d.at.line == 9
    check d.category == "python.FileNotFoundError"

  test "policy requires installed tags and a distinct fallback during escalation":
    let policy = %*{"version":1,"categories":{"nim.repair":{"preferred":["small"],"fallback":["large"]}}}
    validatePolicy(policy)
    check policy.selectPolicy("nim.repair", ["small","large"], [], false) == "small"
    check policy.selectPolicy("nim.repair", ["small","large"], ["small"], true) == "large"
    check policy.selectPolicy("nim.repair", ["small"], ["small"], true) == ""

  test "native arithmetic is bounded and uses no model":
    check compute("calc -17 / 3") == "-5"
    check compute("calc 5 * 6") == "30"
    expect ValueError: discard compute("calc 5 / 0")

  test "ordered outputs preserve dependency order and reject duplicate or nested paths":
    var units = orderedOutputs(["module.nim", "test_module.nim", "README.md"])
    check units.nextUnit == 0
    units[0].state = checked
    check units.nextUnit == 1
    check units[1].inputs == @["module.nim"]
    expect ValueError: discard orderedOutputs(["x.nim", "x.nim"])
    expect ValueError: discard orderedOutputs(["../x.nim"])
    check "nim c" in artifactText("README.md", "# Usage\n```sh\nnim c app.nim\n```")

  test "JSON array repair requires the receiver type and a JsonNode result":
    let source = "let items = node.getSeq[JsonNode]()"
    let diagnostic = parseDiagnostic("/workspace/app.nim(1, 18) Error: undeclared field: 'getSeq' for type json.JsonNode")
    check diagnostic.propose(source, "revision").action["text"].getStr == "let items = node.getElems()"
    check diagnostic.propose("let items = node.getSeq[int]()", "revision").action.kind == JNull
    let others = parseDiagnostic("/workspace/app.nim(1, 18) Error: undeclared field: 'getSeq' for type Data")
    check others.propose(source, "revision").action.kind == JNull

  test "a staged source request only takes the first explicitly typed leading block":
    check artifactText("main.nim", "```nim\necho 1\n```\n```nim\necho 2\n```") == "echo 1\n"
    expect ValueError: discard artifactText("main.nim", "```python\nprint(1)\n```\nextra")
    expect ValueError: discard artifactText("main.nim", "```nim\necho 1")

  test "object literal repair requires the compiler error and simple members":
    let diagnostic = parseDiagnostic("/workspace/app.nim(1, 11) Error: expected: ')', but got: ':'")
    let proposed = diagnostic.propose("  %* \"size\": obj.size, \"ok\": true", "revision")
    check proposed.action["text"].getStr == "  %*{\"size\": obj.size, \"ok\": true}"
    check diagnostic.propose("%* \"size\": f(1), \"ok\": true", "revision").action.kind == JNull

  test "object literal repair handles the named-expression diagnostic":
    let diagnostic = parseDiagnostic("/workspace/app.nim(1, 15) Error: named expression expected")
    check diagnostic.propose("""    %* "value": n, "ok": true""", "revision").action.kind == JObject
    check diagnostic.propose("""let x = other("value": n)""", "revision").action.kind == JNull
