## Language knowledge from a small reviewed catalog and the installed Nim sources.
import std/[os, strutils, json]
import core/swarm/autonomy/diagnostics

type KnowledgeProvider* = proc(objective: string; diagnostic: Diagnostic): JsonNode {.closure.}

proc nimKnowledge*(objective: string; diagnostic: Diagnostic): JsonNode =
  let query = (objective & " " & diagnostic.message & " " & diagnostic.expression).toLowerAscii
  result = newJArray()
  if "nim" notin query and not diagnostic.at.path.endsWith(".nim"): return
  result.add %*{"source":"Nim language guidance","text":
    "Nim uses double quotes for strings and single quotes for a single character. " &
    "Use an equals sign after a proc signature before its indented body. " &
    "Keep nested if/case/for statements on their own indented lines. Use var for values you mutate."}
  if "json" in query or "serializ" in query or "tuple" in query:
    result.add %*{"source":"Nim std/json","text":
      "A brace literal with key/value pairs is not a JsonNode by itself. Use the %* macro with mixed types: " &
      "let sample = %*{\"label\": \"blue\", \"count\": 2, \"enabled\": true}. " &
      "Use $node for JSON text, parseJson(text) to parse, newJArray() for an array and array.add(node) to append. " &
      "Use node[\"key\"].getStr/getInt/getBool after checking the kind. Set a member with obj[\"key\"] = %value. JsonNode array removal can rebuild an array with a loop."}
  if "jsonnode" in diagnostic.actual.toLowerAscii and "seq" in diagnostic.expected.toLowerAscii:
    result.add %*{"source":"Nim std/json getElems", "text":
      "parseJson returns JsonNode. If a sequence of JSON entries is required and the node is an array, " &
      "call getElems on the node to obtain seq[JsonNode]. Retain JsonNode throughout when editing tree members."}
  if diagnostic.category == "syntax.indentation":
    result.add %*{"source":"Nim language guidance","text":
      "Keep branch expressions out of nested quoted interpolation. Assign the branch result in its own statement, " &
      "then concatenate strings with & or pass separate arguments to echo."}
  if "filterit" in query:
    result.add %*{"source":"Nim std/sequtils","text":"filterIt is provided by std/sequtils. Import that module or use an explicit for loop."}
  if "getseq" in query or "tostr" in query or "newjsonparser" in query or "jsonparser" in query:
    result.add %*{"source":"Nim std/json", "text":
      "Use parseJson(text) directly with string input, getElems(node) for seq[JsonNode] from a JArray, " &
      "and $node to serialize. There is no getSeq method on JsonNode."}
  if "map" in query or "filter" in query:
    result.add %*{"source":"Nim std/sequtils", "text":
      "map and filter require std/sequtils. A mutable sequence uses var; use mitems or index mutation " &
      "when updating values in place."}
  if "dict" in query or "collect" in query:
    result.add %*{"source":"Nim std/tables","text":
      "Nim has no built-in dict type. Use Table[K,V] and initTable[K,V]() from std/tables, or JsonNode for heterogeneous JSON. " &
      "Use seq[T] for an ordered homogeneous collection."}
  if "cli" in query or "command" in query or "argv" in query or "file" in query or "storage" in query:
    result.add %*{"source":"Nim std/os and system","text":
      "Use import std/os, commandLineParams() for seq[string] without the executable name, " &
      "fileExists(path) before readFile(path), writeFile(path, text), and quit(1) on a CLI error. " &
      "Use when isMainModule for an entry point when tests import the module."}
  let executable = findExe("nim")
  if executable.len == 0: return
  let prefix = executable.parentDir.parentDir
  for root in [prefix / "lib/nim/lib", prefix / "lib/nim"]:
    if not dirExists(root / "pure"): continue
    for pair in [("json", "proc parseJson"), ("json", "proc getElems"),
        ("os", "proc commandLineParams"), ("strutils", "func parseInt")]:
      if pair[0] notin query and not (pair[0] == "os" and "cli" in query): continue
      for relative in ["pure/" & pair[0] & ".nim", "std/" & pair[0] & ".nim"]:
        let file = root / relative
        if not fileExists(file): continue
        try:
          for line in lines(file):
            let signature = line.strip
            if signature.startsWith(pair[1]):
              result.add %*{"source":file,"text":signature[0 ..< min(signature.len, 180)]}
              break
        except IOError: discard
    break
