## Alternate generation protocol. It only produces ordinary workspace tool requests.
import std/[json, strutils]

proc bundleActions*(text: string): JsonNode =
  result = newJArray()
  if text.len > 48_000: raise newException(ValueError, "Artifact bundle is too large.")
  var name, content: string
  var seen: seq[string]
  var lines = text.strip.splitLines()
  if lines.len >= 2 and lines[0] in ["```", "```plaintext", "```text"] and lines[^1] == "```":
    lines = lines[1 ..< lines.high]
  for line in lines:
    if name.len == 0:
      if line.strip.len == 0: continue
      if not line.startsWith("<<<FILE "):
        raise newException(ValueError, "Expected a file header.")
      name = line[8 .. ^1].strip(chars = {'>'})
      if name.len notin 1..512 or name in seen or seen.len >= 8:
        raise newException(ValueError, "Invalid or duplicate bundle path.")
      seen.add name
    elif line in ["<<<END>>>", "<<<END>>", "<<<END>", "<<<END"]:
      if content.len == 0: raise newException(ValueError, "Empty artifact.")
      result.add %*{"tool":"create","path":name,"text":content}
      name = ""
      content = ""
    else:
      content.add line & "\n"
  if name.len != 0 or result.len == 0:
    raise newException(ValueError, "Incomplete artifact bundle.")

proc plainCode*(text: string): string =
  var lines = text.strip(leading = false).splitLines()
  while lines.len > 0 and lines[0].strip.len == 0: lines.delete(0)
  if lines.len > 1 and lines[0].startsWith("```") and lines[^1] == "```":
    lines = lines[1 ..< lines.high]
  result = lines.join("\n") & "\n"
  if result.len notin 2..12000 or chr(0) in result or "```" in result:
    raise newException(ValueError, "Invalid or truncated replacement source.")

proc artifactText*(path, contents: string): string =
  if not path.endsWith(".md"):
    let language = if path.endsWith(".nim"): "nim" elif path.endsWith(".py"): "python" else: ""
    let lines = contents.strip(leading = false).splitLines()
    if language.len > 0 and lines.len > 2 and lines[0] == "```" & language:
      for index in 1 .. lines.high:
        if lines[index].strip == "```":
          return plainCode(lines[1 ..< index].join("\n"))
    return plainCode(contents)
  result = contents.strip & "\n"
  if result.len notin 2..12000 or chr(0) in result:
    raise newException(ValueError, "Invalid documentation artifact.")
