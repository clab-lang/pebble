## opt-in metadata memory that excludes objectives, prompts, tests and patches.
import std/[json, os, algorithm]
import core/swarm/[conversation, storage]
import core/swarm/autonomy/runner

proc memoryRoot(): string =
  result = ensureChatRoot() / "memory-v5"
  if symlinkExists(result): raise newException(IOError, "Memory directory must not be a symbolic link.")
  createDir(result)

proc readAt(root: string): JsonNode =
  if fileExists(root / $executionMemoryFile):
    result = root.loadDocument(executionMemoryFile)
    if result{"version"}.getInt != 1 or (result{"records"}.isNil or result{"records"}.kind != JArray):
      raise newException(ValueError, "Unsupported memory file.")
  else: result = %*{"version":1,"records":[]}

proc readMemory*(): JsonNode =
  let root = memoryRoot()
  let lock = root.acquire()
  defer: lock.release()
  result = root.readAt

proc clearMemory*() =
  let root = memoryRoot()
  let lock = root.acquire()
  defer: lock.release()
  root.saveDocument(executionMemoryFile, %*{"version":1,"records":[]})

proc recordMemory*(run: Objective; id: string; installed: JsonNode) =
  if run.state != verified or not run.currentAcceptance:
    raise newException(ValueError, "Only a completed objective with current acceptance evidence can be recorded.")
  let root = memoryRoot()
  let lock = root.acquire()
  defer: lock.release()
  let data = root.readAt
  for entry in data["records"]:
    if entry{"session"}.getStr == id: return
  let models = installed{"models"}
  let entries = newJArray()
  for score in run.modelScores:
    if score.passed <= 0 or models.isNil or models.kind != JArray: continue
    for model in models:
      if model{"name"}.getStr != score.tag: continue
      let digest = model{"digest"}.getStr
      if digest.len == 0: break
      entries.add %*{"tag":score.tag,"digest":digest,"language":score.language,
        "passes":score.passed,"checks":score.checks,"repair_passes":score.repairPassed,
        "repair_checks":score.repairChecks}
      break
  data["records"].add %*{"session":id,"harness":"phase5","nim_version":NimVersion,
    "compiler_candidates_kept":run.deterministicKept,"rollbacks":run.rollbacks,"models":entries}
  if data["records"].len > 128:
    let recent = newJArray()
    for index in data["records"].len - 128 ..< data["records"].len: recent.add data["records"][index]
    data["records"] = recent
  root.saveDocument(executionMemoryFile, data)

proc exportPolicy*(data, installed: JsonNode): JsonNode =
  let categories = newJObject()
  let models = installed{"models"}
  if not models.isNil and models.kind == JArray:
    var observations: seq[tuple[category, tag: string, passed, total: int]]
    for record in data["records"]:
      for evidence in record["models"]:
        let tag = evidence{"tag"}.getStr
        var sameDigest = false
        for model in models:
          if model{"name"}.getStr == tag and model{"digest"}.getStr == evidence{"digest"}.getStr:
            sameDigest = true
        if not sameDigest: continue
        let language = evidence{"language"}.getStr
        if evidence{"repair_passes"}.getInt > 0:
          observations.add (language & ".repair", tag, evidence{"repair_passes"}.getInt, evidence{"repair_checks"}.getInt)
        let implementations = evidence{"passes"}.getInt - evidence{"repair_passes"}.getInt
        if implementations > 0:
          observations.add (language & ".implementation", tag, implementations,
            evidence{"checks"}.getInt - evidence{"repair_checks"}.getInt)
    observations.sort(proc(a,b: tuple[category,tag:string,passed,total:int]): int =
      let score = cmp(b.passed * (a.total + 1), a.passed * (b.total + 1))
      if score != 0: score else: cmp(a.tag,b.tag))
    for entry in observations:
      if not categories.hasKey(entry.category): categories[entry.category] = %*{"preferred":[]}
      var seen = false
      for tag in categories[entry.category]["preferred"]:
        if tag.getStr == entry.tag: seen = true
      if not seen and categories[entry.category]["preferred"].len < 16:
        categories[entry.category]["preferred"].add %entry.tag
  %*{"version":1,"categories":categories}
