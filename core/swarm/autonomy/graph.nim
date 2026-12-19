## Small dependency graphs proposed by the architect and checked by the host.
import std/[json, sets, strutils]

type
  UnitState* = enum pending, materialized, checked
  WorkUnit* = object
    id*, criterion*: string
    dependencies*, inputs*, outputs*: seq[string]
    state*: UnitState
    revisions*: seq[string]

proc names(node: JsonNode; limit: int): seq[string] =
  if node.isNil or node.kind != JArray or node.len > limit:
    raise newException(ValueError, "Expected a bounded list of names.")
  for item in node:
    let value = item.getStr
    if value.len notin 1..160 or value in result:
      raise newException(ValueError, "Invalid or repeated graph name.")
    result.add value

proc nextUnit*(units: openArray[WorkUnit]): int =
  var completed: HashSet[string]
  for unit in units:
    if unit.state != pending: completed.incl unit.id
  for index, unit in units:
    if unit.state == pending:
      var ready = true
      for dep in unit.dependencies:
        if dep notin completed: ready = false
      if ready: return index
  -1

proc parseGraph*(node: JsonNode): seq[WorkUnit] =
  if node.isNil or node.kind != JArray or node.len notin 1..6:
    raise newException(ValueError, "Expected 1–6 work units.")
  var ids, outputs: HashSet[string]
  for item in node:
    var unit = WorkUnit(id:item{"id"}.getStr, criterion:item{"criterion"}.getStr,
      dependencies:names(item{"dependencies"}, 5), inputs:names(item{"inputs"}, 6),
      outputs:names(item{"outputs"}, 6))
    if unit.id.len notin 1..32 or unit.id in ids or unit.criterion.len notin 1..400 or unit.outputs.len == 0:
      raise newException(ValueError, "Invalid unit ID, criterion or outputs.")
    for path in unit.inputs & unit.outputs:
      if path.startsWith("/") or ".." in path.split('/') or path.contains('\\'):
        raise newException(ValueError, "Unit paths must be workspace-relative.")
    for path in unit.outputs:
      if outputs.containsOrIncl(path):
        raise newException(ValueError, "Each output must have a single owner.")
    ids.incl unit.id
    result.add unit
  var trial = result
  for _ in 0 ..< trial.len:
    let index = trial.nextUnit
    if index < 0: raise newException(ValueError, "The graph has a cycle or missing dependency.")
    trial[index].state = checked

proc orderedOutputs*(paths: openArray[string]): seq[WorkUnit] =
  if paths.len notin 1..6:
    raise newException(ValueError, "Specify one to six ordered output files.")
  var graph = newJArray()
  var inputs, previous: seq[string]
  for index, path in paths:
    if path.len == 0 or path[0] == '.' or
        not path.allCharsInSet({'a'..'z','A'..'Z','0'..'9','_','-','.'}):
      raise newException(ValueError, "Ordered outputs must be plain root filenames.")
    let id = "output-" & $(index + 1)
    graph.add %*{"id":id,"criterion":"Complete " & path & " for the objective.",
      "inputs":inputs,"outputs":[path],"dependencies":previous}
    inputs.add path
    previous = @[id]
  parseGraph(graph)
