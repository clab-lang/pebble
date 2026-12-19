## Pure parsing helpers for inline Pebble directives.

import std/[options, strutils]
import core/tasks

type Directive* = object
  kind*: TaskKind
  instruction*: string
  commentPrefix*: string

const CommentMarkers = ["#", "//", "--"]

proc parseDirective*(sourceLine: string): Option[Directive] =
  ## Parse a complete comment line beginning with @implement or @ask.
  ## Returns none for code, unrelated comments, malformed directives, or empty prompts.
  let line = sourceLine.strip(leading = true, trailing = false)

  for marker in CommentMarkers:
    if line.len <= marker.len or not line.startsWith(marker):
      continue

    var body = line[marker.len .. ^1].strip(leading = true, trailing = false)
    if body.len == 0 or body[0] != '@':
      return none(Directive)

    var kind: TaskKind
    var directiveLength: int
    if body.startsWith("@implement"):
      kind = tkImplement
      directiveLength = "@implement".len
    elif body.startsWith("@ask"):
      kind = tkAsk
      directiveLength = "@ask".len
    else:
      return none(Directive)

    if body.len <= directiveLength or not body[directiveLength].isSpaceAscii:
      return none(Directive)

    let instruction = body[directiveLength .. ^1].strip()
    if instruction.len == 0:
      return none(Directive)

    return some(Directive(
      kind: kind,
      instruction: instruction,
      commentPrefix: marker & " "
    ))

  none(Directive)

proc renderAskComment*(directive: Directive; answer: string): string =
  ## Format an answer as one or more comment lines using the directive's marker.
  if directive.kind != tkAsk:
    raise newException(ValueError, "comment answers are only valid for @ask directives")

  let lines = answer.splitLines()
  for line in lines:
    if result.len > 0:
      result.add('\n')
    result.add(directive.commentPrefix)
    result.add(line)
