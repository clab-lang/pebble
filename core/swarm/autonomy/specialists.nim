## install-local specialist registration and measured per-objective routing.
import std/[json, strutils]

type ModelScore* = object
  tag*, language*: string
  calls*, checks*, passed*, repairChecks*, repairPassed*, actions*, invalid*: int
  generated*, prompt*: int
  evalNs*, prefillNs*, loadNs*: int64

proc specialty*(manifest: JsonNode; language: string; contextBytes: int;
    choices: openArray[string]; failed: int): JsonNode =
  let catalog = manifest{"specialists"}
  if catalog.isNil or catalog.kind != JArray: return newJNull()
  for definition in catalog:
    let tag = definition{"model"}.getStr
    if tag notin choices or definition{"context_bytes"}.getInt > contextBytes or
        failed < definition{"after_failures"}.getInt: continue
    let languages = definition{"languages"}
    if languages.isNil or languages.kind != JArray: continue
    for value in languages:
      if value.getStr == language: return definition
  newJNull()

proc validateSpecialists*(manifest: JsonNode) =
  let values = manifest{"specialists"}
  if values.isNil: return
  if values.kind != JArray or values.len > 8:
    raise newException(ValueError, "Expected at most eight specialists.")
  for item in values:
    let languages = item{"languages"}
    if item.kind != JObject or item{"model"}.getStr.len notin 1..180 or
        item{"provider"}.getStr("ollama") != "ollama" or
        item{"prompt"}.getStr.len > 1600 or item{"context_bytes"}.getInt notin 0..12000 or
        item{"after_failures"}.getInt notin 0..12 or
        languages.isNil or languages.kind != JArray or languages.len notin 1..8:
      raise newException(ValueError, "Invalid local specialist model, language or context requirement.")
    for language in languages:
      if language.getStr.len notin 1..24 or language.getStr.toLowerAscii != language.getStr:
        raise newException(ValueError, "Specialist languages must be lowercase identifiers.")

proc scoreSlot*(scores: var seq[ModelScore]; tag, language: string): int =
  for index, score in scores:
    if score.tag == tag and score.language == language: return index
  result = scores.len
  scores.add ModelScore(tag:tag, language:language)

proc observedChoice*(scores: openArray[ModelScore]; choices: openArray[string]; language: string): string =
  var best: ModelScore
  for item in scores:
    if item.language != language or item.tag notin choices or item.repairPassed == 0: continue
    let numerator = item.repairPassed + 1
    let denominator = item.repairChecks + 2
    let left = numerator * (best.repairChecks + 2)
    let right = (best.repairPassed + 1) * denominator
    if best.tag.len == 0 or left > right or left == right and item.tag < best.tag:
      best = item
  best.tag
