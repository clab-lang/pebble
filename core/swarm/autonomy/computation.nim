## explicit integer expressions, without interpreting user text as code.
import std/[strutils]
import core/swarm/conversation

proc compute*(text: string): string =
  let input = text.strip
  if not input.startsWith("calc "): return directList(input)
  let expression = input[5 .. ^1].splitWhitespace()
  if expression.len != 3 or expression[1] notin ["+", "-", "*", "/", "%"]:
    raise newException(ValueError, "Use calc INTEGER OP INTEGER with spaces.")
  let a = parseBiggestInt(expression[0])
  let b = parseBiggestInt(expression[2])
  if a notin -1_000_000_000'i64 .. 1_000_000_000'i64 or
      b notin -1_000_000_000'i64 .. 1_000_000_000'i64:
    raise newException(ValueError, "Operands must be within a billion.")
  if b == 0 and expression[1] in ["/", "%"]:
    raise newException(ValueError, "Division by zero.")
  case expression[1]
  of "+": $(a + b)
  of "-": $(a - b)
  of "*": $(a * b)
  of "/": $(a div b)
  else: $(a mod b)
