## Compiler diagnostics and bounded source evidence for repair.
import std/[strutils, json, sha1]

type
  SourcePosition* = object
    path*: string
    line*, column*: int
  Diagnostic* = object
    at*, related*: SourcePosition
    category*, message*, actual*, expected*, expression*: string
    suggestions*: seq[string]
    omitted*: int

proc position(value: string): SourcePosition =
  let left = value.rfind('(')
  let right = value.rfind(')')
  if left <= 0 or right <= left: return
  let coords = value[left + 1 ..< right].split(',')
  if coords.len != 2: return
  try:
    result.line = parseInt(coords[0].strip)
    result.column = parseInt(coords[1].strip)
    result.path = value[0 ..< left].strip
    if result.path.startsWith("/workspace/"): result.path = result.path[11 .. ^1]
  except ValueError: discard

proc quoted(text: string; marker: string): string =
  let start = text.find(marker)
  if start < 0: return
  let tail = text[start + marker.len .. ^1]
  let last = tail.find('\'')
  if last >= 0: result = tail[0 ..< last]

proc parseNim*(output: string): Diagnostic =
  for line in output.splitLines():
    let error = line.find(" Error: ")
    if error >= 0:
      if result.message.len > 0:
        inc result.omitted
        continue
      result.at = position(line[0 ..< error])
      result.message = line[error + 8 .. ^1].strip
      let message = result.message
      result.category =
        if "indentation" in message or "nestable statement" in message: "syntax.indentation"
        elif message.startsWith("expected:") or "expression expected" in message or
            "closing " in message and " expected" in message: "syntax.token"
        elif "undeclared identifier" in message: "symbol.undeclared"
        elif "undeclared field" in message or "undeclared routine" in message: "symbol.member"
        elif "type mismatch" in message: "type.mismatch"
        elif "cannot open file" in message: "module.missing"
        else: "compiler.error"
      result.actual = quoted(message, "got '")
      result.expected = quoted(message, "expected '")
      let reference = message.find(" at ")
      if reference >= 0: result.related = position(message[reference + 4 .. ^1])
    elif result.message.len > 0:
      let trimmed = line.strip
      if trimmed.startsWith("expression:"):
        result.expression = trimmed["expression:".len .. ^1].strip
      elif trimmed.len in 1..220 and result.suggestions.len < 6 and
          (trimmed.startsWith("but expected") or trimmed.startsWith("required type") or
           trimmed.startsWith("first type mismatch") or "(edit distance" in trimmed or
           trimmed.startsWith("candidate")):
        result.suggestions.add trimmed

proc focus*(d: Diagnostic): SourcePosition =
  if d.related.path == d.at.path and d.related.line > 0: d.related
  else: d.at

proc fingerprint*(d: Diagnostic; output: string): string =
  if d.message.len == 0:
    # Preserve semantic assertion failures while discarding toolchain progress noise.
    for line in output.splitLines():
      if "[FAILED]" in line or "AssertionDefect" in line or "Error:" in line:
        return $secureHash(line.strip)
    return "nonzero verifier exit"
  let normalized = if d.category == "type.mismatch" and d.actual.len > 0:
      d.actual & " -> " & d.expected
    elif d.category == "syntax.indentation": d.category
    else: d.message
  $secureHash(d.category & ":" & d.at.path & ":" & normalized)

proc categoryKey*(d: Diagnostic): string =
  if d.message.len > 0: d.category & ":" & d.at.path else: "check.failure"

proc packet*(d: Diagnostic; source, revision: string): JsonNode =
  let target = d.focus
  let lines = source.splitLines()
  var context = newJArray()
  if target.line > 0:
    for index in max(0, target.line - 5) ..< min(lines.len, target.line + 4):
      let line = lines[index]
      context.add %*{"line": index + 1, "text": line[0 ..< min(line.len, 220)]}
  var declarations = newJArray()
  for index in countdown(min(lines.high, target.line - 6), 0):
    let line = lines[index]
    if line.startsWith("proc ") or line.startsWith("func ") or
        line.startsWith("type ") or line.startsWith("import "):
      declarations.add %*{"line":index + 1,"text":line[0 ..< min(line.len, 160)]}
      if declarations.len >= 3: break
  %*{"path":d.at.path,"line":d.at.line,"column":d.at.column,"focus_line":target.line,
    "category":d.category,"message":d.message[0 ..< min(d.message.len, 420)],"revision":revision,
    "expected":d.expected,"actual":d.actual,"expression":d.expression[0 ..< min(300,d.expression.len)],
    "source":context,"declarations":declarations,"suggestions":d.suggestions,"omitted":d.omitted}

proc syntaxCandidate*(d: Diagnostic; source, revision: string): JsonNode =
  ## Repair only a compiler-identified missing procedure body delimiter.
  if d.category != "syntax.indentation" or "forgot a '='" notin d.message or
      d.related.path != d.at.path or d.related.line <= 0 or d.at.line != d.related.line + 1:
    return newJNull()
  let lines = source.splitLines()
  if d.at.line > lines.len: return newJNull()
  let signature = lines[d.related.line - 1].strip(trailing = true, leading = false)
  let declaration = signature.strip
  let body = lines[d.at.line - 1]
  if not (declaration.startsWith("proc ") or declaration.startsWith("func ")) or
      declaration.contains('#') or declaration.endsWith("=") or declaration.endsWith(";") or
      body.len - body.strip(leading = true, trailing = false).len <= signature.len - declaration.len:
    return newJNull()
  %*{"tool":"splice","path":d.at.path,"revision":revision,"line":d.related.line,
    "count":1,"text":signature & " ="}

proc typeCandidate*(d: Diagnostic; source, revision: string): JsonNode =
  ## A JSON array conversion is only proposed for an exact static type mismatch
  ## on a bare, one-line parseJson expression.
  if d.actual != "JsonNode" or d.expected != "seq[JsonNode]" or d.at.line <= 0:
    return newJNull()
  let lines = source.splitLines()
  if d.at.line > lines.len: return newJNull()
  let line = lines[d.at.line - 1]
  let start = line.find("parseJson(")
  if start < 0 or not line.endsWith(")") or '#' in line: return newJNull()
  let prefix = line[0 ..< start].strip
  if prefix != "return" and not prefix.endsWith("="): return newJNull()
  # Only call extraction on the result of parseJson, never on a larger expression.
  var depth = 0
  var quotedString, escape = false
  for index in start + "parseJson".len .. line.high:
    let ch = line[index]
    if quotedString:
      if escape: escape = false
      elif ch == '\\': escape = true
      elif ch == '"': quotedString = false
    elif ch == '"': quotedString = true
    elif ch == '(': inc depth
    elif ch == ')':
      dec depth
      if depth == 0 and index != line.high: return newJNull()
  if quotedString or depth != 0: return newJNull()
  %*{"tool":"splice","path":d.at.path,"revision":revision,"line":d.at.line,
    "count":1,"text":line & ".getElems()"}

proc parseDiagnostic*(output: string): Diagnostic =
  result = parseNim(output)
  if result.message.len > 0: return
  var at: SourcePosition
  for line in output.splitLines():
    let row = line.strip
    if row.startsWith("File \""):
      let quote = row.find('"', 6)
      let marker = row.find(", line ")
      if quote < 6 or marker < quote: continue
      let filename = row[6 ..< quote]
      if not (filename.startsWith("/workspace/") or filename.startsWith("/tmp/")) or
          not filename.endsWith(".py"): continue
      let relative = if filename.startsWith("/workspace/"): filename[11 .. ^1] else: filename[5 .. ^1]
      if relative.startsWith("test_"): continue
      let coords = row[marker + 7 .. ^1].split(',')
      try: at = SourcePosition(path:relative,line:parseInt(coords[0]))
      except ValueError: discard
    elif at.path.len > 0 and (row.startsWith("SyntaxError:") or row.startsWith("IndentationError:") or
        row.startsWith("FileNotFoundError:") or row.startsWith("NameError:") or
        row.startsWith("TypeError:") or row.startsWith("AttributeError:") or row.startsWith("KeyError:")):
      result.at = at
      result.category = "python." & row.split(':', maxsplit=1)[0]
      result.message = row
      return
