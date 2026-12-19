## bounded, example-driven synthesis over a typed list algebra.
import std/[algorithm, asyncdispatch, json, monotimes, sets, times]
import core/swarm/[ollama, puzzle]

type
  SearchStats* = object
    tested*, equivalent*, impossible*, invalid*, clipped*, depth*, frontier*: int
    bestPassed*, bestDistance*, improvementCount*: int
    stopped*, solved*: bool
    searchNs*: int64
    bestProgram*: seq[string]
  StopQuery* = proc(): bool {.closure.}
  SearchSink* = proc(stats: SearchStats) {.closure.}
  SearchLimits* = object
    nodes*, depth*, beam*: int
  Node = object
    values: seq[Value]
    program: seq[string]
    distance, passed: int

const defaultSearch* = SearchLimits(nodes: 20_000, depth: 5, beam: 128)

proc validate*(limits: SearchLimits) =
  if limits.nodes notin 1..200_000 or limits.depth notin 1..6 or
      limits.beam notin 0..512:
    raise newException(ValueError, "search limits: nodes 1–200000, depth 1–6, beam 0–512")

proc score(node: var Node; examples: seq[Example]) =
  for index, value in node.values:
    let gap = value.distance(examples[index])
    node.distance += gap
    if gap == 0: inc node.passed

proc signature(node: Node): string =
  # use full observed outputs to identify equivalence classes without hash-only pruning.
  for value in node.values: result.add $value.toWire & ";"

proc remember(stats: var SearchStats; node: Node) =
  if node.passed > stats.bestPassed or
      (node.passed == stats.bestPassed and node.distance < stats.bestDistance):
    stats.bestPassed = node.passed
    stats.bestDistance = node.distance
    stats.bestProgram = node.program
    inc stats.improvementCount

proc catalog(examples: seq[Example]; hint: seq[string]): seq[Operation] =
  let scalar = examples[0].scalar
  var vocabulary = @operations
  if scalar: vocabulary.add reductions
  # submitted programs accept named arguments outside 1–5. the search
  # extends the catalog with observed output lengths using the same algebra.
  if not scalar:
    for example in examples:
      let size = example.expected.len
      if size in 6..64:
        vocabulary.add "take:" & $size
  var seen: HashSet[string]
  for name in hint & vocabulary:
    let op = operation(name)
    if (scalar or not op.reduces) and not seen.containsOrIncl(op.token):
      result.add op

proc unreachable(node: Node; examples: seq[Example]): bool =
  # no primitive can increase a list's cardinality.
  if examples[0].scalar: return false
  for index, value in node.values:
    if value.items.len < examples[index].expected.len: return true

proc finish(stats: var SearchStats; started: MonoTime; stopped = false) =
  stats.stopped = stopped
  stats.searchNs = (getMonoTime() - started).inNanoseconds

proc synthesize*(examples: seq[Example]; hint: seq[string]; limits: SearchLimits;
    deadline: MonoTime; observe: SearchSink = nil; pause: StopQuery = nil): Future[SearchStats] {.async.} =
  limits.validate()
  if examples.len == 0: raise newException(ValueError, "search requires examples")
  let started = getMonoTime()
  let vocabulary = catalog(examples, hint)
  var stats = SearchStats(bestPassed: -1, bestDistance: int.high)
  var root: Node
  for example in examples: root.values.add Value(scalar: false, items: example.input)
  root.score(examples)
  stats.remember(root)
  if root.passed == examples.len:
    stats.solved = true
    stats.finish(started)
    return stats
  var seen: HashSet[string]
  seen.incl root.signature
  var frontier = @[root]
  for depth in 1..limits.depth:
    stats.depth = depth
    var next: seq[Node]
    var nextSeen: HashSet[string]
    for parent in frontier:
      for op in vocabulary:
        let stopped = cancelled() or getMonoTime() >= deadline or
          (not pause.isNil and pause())
        if stats.tested >= limits.nodes or stopped:
          stats.finish(started, stopped)
          return stats
        if stats.tested mod 128 == 0:
          stats.frontier = frontier.len
          stats.searchNs = (getMonoTime() - started).inNanoseconds
          if not observe.isNil: observe(stats)
          await sleepAsync(0)
        inc stats.tested
        var child = Node(program: parent.program & @[op.token])
        try:
          for value in parent.values: child.values.add op.execute(value)
        except ValueError:
          inc stats.invalid
          continue
        child.score(examples)
        stats.remember(child)
        if child.passed == examples.len:
          stats.solved = true
          stats.finish(started)
          return stats
        if op.reduces or child.unreachable(examples):
          inc stats.impossible
          continue
        if depth == limits.depth: continue
        if limits.beam == 0 and next.len >= 4096:
          inc stats.clipped
          continue
        let key = child.signature
        if key in seen or nextSeen.containsOrIncl(key):
          inc stats.equivalent
          continue
        next.add child
    if next.len == 0: break
    if limits.beam > 0:
      next.sort(proc(a, b: Node): int =
        result = cmp(b.passed, a.passed)
        if result == 0: result = cmp(a.distance, b.distance), order = Ascending)
      stats.clipped += max(0, next.len - limits.beam)
      next.setLen(min(limits.beam, next.len))
    for item in next: seen.incl item.signature
    frontier = move(next)
  stats.finish(started)
  return stats
