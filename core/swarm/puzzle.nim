## Bounded integer-list programs. All operations are implemented by Pebble.
import std/[algorithm, json, sets, strutils]

type
  Example* = object
    input*, expected*: seq[int]
    scalar*: bool
  Puzzle* = object
    id*, objective*: string
    examples*: seq[Example]
  Assessment* = object
    passed*, total*: int
    diagnostic*: string
    distance*: int
    counterexample*: JsonNode
  OpKind* = enum
    uniq = "unique", sortAsc = "sort", sortDesc = "sort_desc", flip = "reverse",
    positive, negative, nonzero, even, odd, magnitude = "abs", negate,
    double, increment, square, take, drop, slice, sum, minimum = "min",
    maximum = "max", count
  Operation* = object
    kind*: OpKind
    start*, length*: int
  Value* = object
    case scalar*: bool
    of true: number*: int
    of false: items*: seq[int]

const operations* = [
  "unique", "sort", "sort_desc", "reverse", "positive", "negative",
  "nonzero", "even", "odd", "abs", "negate", "double", "increment", "square",
  "take:1", "take:2", "take:3", "take:4", "take:5",
  "drop:1", "drop:2", "drop:3", "drop:4", "drop:5"
]

const reductions* = ["sum", "min", "max", "count"]

const rules* = "Pipe a list through operations in order. unique keeps first " &
  "occurrences. sort and sort_desc order ascending and descending. reverse " &
  "flips order. positive, negative, nonzero, even, odd filter. abs, negate, " &
  "double, increment, square map each value. take:N keeps the first N, drop:N " &
  "removes the first N. Use at most six operations. An empty array is identity."

proc integerList(node: JsonNode): seq[int] =
  if node.isNil or node.kind != JArray or node.len > 64:
    raise newException(ValueError, "expected a list of at most 64 integers")
  for value in node:
    if value.kind != JInt or value.getBiggestInt notin -1_000_000..1_000_000:
      raise newException(ValueError, "list integers must be within ±1000000")
    result.add(value.getInt)

proc parseExamples*(node: JsonNode): seq[Example] =
  if node.isNil or node.kind != JArray or node.len notin 1..16:
    raise newException(ValueError, "provide 1 to 16 examples")
  for item in node:
    if item.kind != JObject:
      raise newException(ValueError, "example needs input and expected lists")
    let expected = item{"expected"}
    var example = Example(input: integerList(item{"input"}))
    if not expected.isNil and expected.kind == JInt:
      if expected.getBiggestInt notin -64_000_000..64_000_000:
        raise newException(ValueError, "scalar output exceeds ±64000000")
      example.scalar = true
      example.expected = @[expected.getInt]
    elif item{"scalar"}.getBool and not expected.isNil and expected.kind == JArray and
        expected.len == 1 and expected[0].kind == JInt and
        expected[0].getBiggestInt in -64_000_000..64_000_000:
      example.scalar = true
      example.expected = @[expected[0].getInt]
    else:
      example.expected = integerList(expected)
    if result.len > 0 and result[0].scalar != example.scalar:
      raise newException(ValueError, "all examples must share an output type")
    result.add example

proc wireExamples*(examples: seq[Example]): JsonNode =
  result = newJArray()
  for example in examples:
    result.add %*{"input": example.input,
      "expected": (if example.scalar: %example.expected[0] else: %example.expected)}

proc parsePuzzle*(node: JsonNode): Puzzle =
  if node.isNil or node.kind != JObject:
    raise newException(ValueError, "task must be a JSON object")
  result = Puzzle(id: node{"id"}.getStr, objective: node{"objective"}.getStr,
    examples: parseExamples(node{"examples"}))
  if result.id.len notin 1..64 or not result.id.allCharsInSet(
      {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}):
    raise newException(ValueError, "task id must be 1 to 64 letters, digits, hyphens or underscores")
  if result.objective.strip.len == 0 or result.objective.len > 400:
    raise newException(ValueError, "task objective must be 1 to 400 bytes")
  if ($result.examples.wireExamples).len > 1500:
    raise newException(ValueError, "task examples exceed the prompt's 1500-byte limit")

proc operation*(token: string): Operation =
  if token.len notin 1..32:
    raise newException(ValueError, "invalid operation name length")
  let parts = token.split(':')
  result.kind = parseEnum[OpKind](parts[0])
  case result.kind
  of take, drop:
    if parts.len != 2: raise newException(ValueError, "take/drop need a length")
    result.length = parseInt(parts[1])
    if result.length notin 1..64: raise newException(ValueError, "length must be 1–64")
  of slice:
    if parts.len != 3: raise newException(ValueError, "slice needs start and length")
    result.start = parseInt(parts[1])
    result.length = parseInt(parts[2])
    if result.start notin 0..64 or result.length notin 1..64:
      raise newException(ValueError, "slice start must be 0–64 and length 1–64")
  else:
    if parts.len != 1: raise newException(ValueError, "operation takes no arguments")

proc token*(op: Operation): string =
  result = $op.kind
  case op.kind
  of slice: result.add ":" & $op.start & ":" & $op.length
  of take, drop: result.add ":" & $op.length
  else: discard

proc reduces*(op: Operation): bool =
  op.kind in {sum, minimum, maximum, count}

proc compileProgram*(program: openArray[string]): seq[Operation] =
  if program.len > 6: raise newException(ValueError, "maximum of six operations")
  for index, step in program:
    let op = operation(step)
    if op.reduces and index < program.high:
      raise newException(ValueError, "a scalar reduction must be the final operation")
    result.add op

proc parseProgram*(raw: string): seq[string] =
  let node = parseJson(raw)
  let steps = node{"steps"}
  if node.kind != JObject or node.len != 1 or steps.isNil or
      steps.kind != JArray or steps.len > 6:
    raise newException(ValueError, "expected an object with a steps array of at most six operations")
  var names: seq[string]
  for step in steps:
    if step.kind != JString: raise newException(ValueError, "expected operation name")
    names.add step.getStr
  for op in compileProgram(names): result.add op.token

proc schema*(scalar = false): JsonNode =
  var choices = @operations
  if scalar: choices.add reductions
  %*{"type": "object", "required": ["steps"], "additionalProperties": false,
    "properties": {"steps": {"type": "array", "maxItems": 6,
      "items": {"type": "string", "enum": choices}}}}

proc execute*(op: Operation; input: Value): Value =
  if input.scalar: raise newException(ValueError, "list operation applied to a scalar")
  let values = input.items
  if op.reduces:
    var number = 0
    case op.kind
    of count: number = values.len
    of sum:
      for value in values: number += value
    of minimum, maximum:
      if values.len == 0: raise newException(ValueError, "minimum/maximum require a nonempty list")
      number = if op.kind == minimum: min(values) else: max(values)
    else: discard
    return Value(scalar: true, number: number)
  result = input
  case op.kind
  of sortAsc: result.items.sort()
  of sortDesc: result.items.sort(Descending)
  of flip: result.items.reverse()
  of take: result.items.setLen(min(values.len, op.length))
  of drop: result.items = values[min(values.len, op.length) ..< values.len]
  of slice:
    result.items = values[min(values.len, op.start) ..< min(values.len, op.start + op.length)]
  else:
    result.items = @[]
    var seen: HashSet[int]
    for value in values:
      var output = value
      var keep = true
      case op.kind
      of uniq: keep = not seen.containsOrIncl(value)
      of positive: keep = value > 0
      of negative: keep = value < 0
      of nonzero: keep = value != 0
      of even: keep = value mod 2 == 0
      of odd: keep = value mod 2 != 0
      of magnitude: output = abs(value)
      of negate: output = -value
      of double: output = value * 2
      of increment: output = value + 1
      of square: output = value * value
      else: raise newException(ValueError, "unsupported list operation")
      if keep:
        if output notin -1_000_000..1_000_000:
          raise newException(ValueError, "intermediate value exceeds ±1000000")
        result.items.add(output)

proc distance*(value: Value; example: Example): int =
  if value.scalar != example.scalar: return 128
  if value.scalar: return int(value.number != example.expected[0])
  result = abs(value.items.len - example.expected.len)
  for i in 0 ..< min(value.items.len, example.expected.len):
    if value.items[i] != example.expected[i]: inc result

proc toWire*(value: Value): JsonNode =
  if value.scalar: %value.number else: %value.items

proc assess*(program: seq[string]; examples: seq[Example]): Assessment =
  result.total = examples.len
  let operations = compileProgram(program)
  for example in examples:
    var value = Value(scalar: false, items: example.input)
    let expected = if example.scalar: %example.expected[0] else: %example.expected
    try:
      for op in operations: value = op.execute(value)
      let difference = value.distance(example)
      result.distance += difference
      if difference == 0:
        inc result.passed
      elif result.diagnostic.len == 0:
        result.counterexample = %*{"input": example.input, "expected": expected,
          "actual": value.toWire}
        result.diagnostic = "Input " & $(%example.input) & " expected " &
          $expected & " but got " & $value.toWire & "."
    except ValueError as error:
      result.distance += 128
      if result.diagnostic.len == 0:
        result.counterexample = %*{"input": example.input, "expected": expected,
          "error": error.msg}
        result.diagnostic = "Operation error: " & error.msg
  result.diagnostic.setLen(min(result.diagnostic.len, 420))
