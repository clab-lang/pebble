## Versioned, compiler-grounded rules. A proposal is never a verification result.
import std/[json, strutils]
import core/swarm/autonomy/diagnostics

type
  Rule* = object
    id*, category*, context*, precondition*, effect*, limit*: string
  RepairProposal* = object
    rule*: string
    action*: JsonNode

const ruleVersion* = 1
const rules* = [
  Rule(id:"nim.body-delimiter", category:"syntax.indentation", context:"Declaration and next line",
    precondition:"Compiler identifies a missing equals; next line is an indented body",
    effect:"Add the missing procedure body delimiter", limit:"One-line proc or func declaration"),
  Rule(id:"nim.json-array", category:"type.mismatch", context:"Diagnosed source line",
    precondition:"JsonNode is assigned to seq[JsonNode] by a bare parseJson call",
    effect:"Extract entries from the JSON array", limit:"One-line assignment or return expression"),
  Rule(id:"nim.sequtils-import", category:"symbol.undeclared", context:"Module imports and diagnosed source",
    precondition:"filterIt is called, sequtils is absent, and the file begins with an import",
    effect:"Import std/sequtils before the first import", limit:"No existing sequtils reference"),
  Rule(id:"nim.inline-conditional", category:"syntax.token", context:"Exact line with a foreign conditional delimiter",
    precondition:"Nim expected a colon at else and the one-line assignment uses then and else without a colon",
    effect:"Use Nim's colon delimiters", limit:"Single non-quoted assignment expression")
, 
  Rule(id:"nim.json-entries", category:"symbol.member", context:"Receiver type and diagnosed method spelling",
    precondition:"Nim identifies getSeq on json.JsonNode and the requested element type is JsonNode",
    effect:"Use std/json getElems", limit:"Explicit getSeq[JsonNode] or getSeq() only"),
  Rule(id:"nim.json-object-braces", category:"syntax.token", context:"Compiler-identified bare JSON member list",
    precondition:"Nim reports a colon or named-expression error in a standalone percent-star macro with simple key-value pairs",
    effect:"Wrap the member list in a Nim JSON object literal", limit:"Single line with simple tokens")
]

proc registry*(): JsonNode =
  result = newJArray()
  for rule in rules:
    result.add %*{"id":rule.id,"version":ruleVersion,"language":"nim","compiler":"nim",
      "diagnostic":rule.category,"context":rule.context,"precondition":rule.precondition,
      "effect":rule.effect,"limit":rule.limit,"verification":"Rerun the same authorized check and compare diagnostics"}

proc propose*(diagnostic: Diagnostic; source, revision: string): RepairProposal =
  result.action = newJNull()
  if not diagnostic.at.path.endsWith(".nim"): return
  case diagnostic.category
  of "syntax.indentation":
    result = RepairProposal(rule:rules[0].id, action:diagnostic.syntaxCandidate(source, revision))
  of "type.mismatch":
    result = RepairProposal(rule:rules[1].id, action:diagnostic.typeCandidate(source, revision))
  of "symbol.undeclared":
    if "'filterIt'" notin diagnostic.message or "sequtils" in source: return
    let lines = source.splitLines()
    if lines.len < diagnostic.at.line or diagnostic.at.line <= 0 or
        not lines[0].startsWith("import ") or ".filterIt(" notin lines[diagnostic.at.line - 1]: return
    result = RepairProposal(rule:rules[2].id, action: %*{"tool":"splice","path":diagnostic.at.path,
      "revision":revision,"line":1,"count":1,"text":"import std/sequtils\n" & lines[0]})
  of "syntax.token":
    if ("expected: ')'" in diagnostic.message and "got: ':'" in diagnostic.message) or
        diagnostic.message == "named expression expected":
      let lines = source.splitLines()
      if diagnostic.at.line notin 1..lines.len: return
      let line = lines[diagnostic.at.line - 1]
      let trimmed = line.strip
      if not trimmed.startsWith("%* \"") or trimmed.len > 400: return
      let items = trimmed[3 .. ^1].split(',')
      if items.len notin 2..8: return
      for item in items:
        let pair = item.split(':')
        if pair.len != 2: return
        let key = pair[0].strip
        let value = pair[1].strip
        if key.len < 3 or key[0] != '"' or key[^1] != '"' or value.len == 0 or
            not key[1 ..< key.high].allCharsInSet({'a'..'z','A'..'Z','0'..'9','_','-'}) or
            not value.allCharsInSet({'a'..'z','A'..'Z','0'..'9','_','.','-'}): return
      result = RepairProposal(rule:rules[5].id, action: %*{"tool":"splice","path":diagnostic.at.path,
        "revision":revision,"line":diagnostic.at.line,"count":1,
        "text":line[0 ..< line.find("%*")] & "%*{" & items.join(",") & "}"})
      return
    if "expected: ':'" notin diagnostic.message or "keyword else" notin diagnostic.message: return
    let lines = source.splitLines()
    if diagnostic.at.line notin 1..lines.len: return
    let line = lines[diagnostic.at.line - 1]
    if " = if " notin line or line.count(" then ") != 1 or line.count(" else ") != 1 or
        '"' in line or '\'' in line or '#' in line: return
    result = RepairProposal(rule:rules[3].id, action: %*{"tool":"splice","path":diagnostic.at.path,
      "revision":revision,"line":diagnostic.at.line,"count":1,
      "text":line.replace(" then ", ": ").replace(" else ", " else: ")})
  of "symbol.member":
    if "undeclared field: 'getSeq' for type json.JsonNode" notin diagnostic.message: return
    let lines = source.splitLines()
    if diagnostic.at.line notin 1..lines.len: return
    let line = lines[diagnostic.at.line - 1]
    const calls = [".getSeq[JsonNode]", ".getSeq()"]
    for call in calls:
      let start = line.find(call)
      if start < 1 or line.count(".getSeq") != 1 or diagnostic.at.column notin start..start + call.len + 3:
        continue
      let tail = start + call.len
      let callEnd = if call.endsWith("]") and line.continuesWith("()", tail): tail + 2 else: tail
      result = RepairProposal(rule:rules[4].id, action: %*{"tool":"splice","path":diagnostic.at.path,
        "revision":revision,"line":diagnostic.at.line,"count":1,
        "text":line[0 ..< start] & ".getElems()" & line[callEnd .. ^1]})
      break
  else: discard

proc progressed*(before, after: Diagnostic; previous, current: string; passed: bool): bool =
  if passed: return true
  if before.message.len == 0: return false
  if after.message.len == 0:
    # A different command failure is not enough. Require Nim's successful
    # compiler record before treating a behavioral failure as forward motion.
    return "[SuccessX]" in current
  if before.fingerprint(previous) == after.fingerprint(current): return false
  if before.at.path != after.at.path: return false
  # Nim can report parse failures before type-checking even earlier lines.
  if before.category.startsWith("syntax.") and after.category in ["type.mismatch", "symbol.undeclared", "symbol.member"]: return true
  after.at.line >= before.at.line
