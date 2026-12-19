## bounded execution budgets and tier policy.
import std/[json, strutils]

type
  Limits* = object
    modelCalls*, toolCalls*, promptTokens*, repairs*: int
  Tier* = enum native, retrieval, lightweight, specialist, collaboration, persistence
  RouteProfile* = object
    preferred*, fallback*: seq[string]

proc profileLimits*(mode: string): Limits =
  case mode
  of "scout": Limits(modelCalls:4, toolCalls:48, promptTokens:18000, repairs:3)
  of "swarm": Limits(modelCalls:10, toolCalls:100, promptTokens:42000, repairs:8)
  else: Limits(modelCalls:32, toolCalls:240, promptTokens:100000, repairs:18)

proc defaultSeconds*(mode: string): int =
  case mode
  of "scout": 60
  of "swarm": 300
  else: 1200

proc inferredTier*(role: string; hasDiagnostic, alternative, repeated: bool): Tier =
  if alternative or repeated: persistence
  elif role in ["architect","reviewer"]: collaboration
  elif role == "repairer" and hasDiagnostic: lightweight
  else: specialist

proc category*(role, language: string; diagnostic: bool): string =
  if role == "repairer" or diagnostic: language & ".repair"
  elif role == "architect": language & ".planning"
  elif role == "reviewer": language & ".review"
  else: language & ".implementation"

proc selectPolicy*(policy: JsonNode; category: string; choices, seen: openArray[string];
    escalated: bool): string =
  let rule = policy{"categories",category}
  if rule.isNil: return
  let order = if escalated: @["fallback","preferred"] else: @["preferred","fallback"]
  for field in order:
    let tags = rule{field}
    if tags.isNil or tags.kind != JArray: continue
    for tag in tags:
      let name = tag.getStr
      if name in choices and (not escalated or name notin seen): return name

proc validatePolicy*(policy: JsonNode) =
  if policy{"version"}.getInt != 1 or policy{"categories"}.isNil or policy["categories"].kind != JObject or
      policy["categories"].len > 32: raise newException(ValueError, "Expected a version-1 routing policy.")
  for key, rule in policy["categories"]:
    if key.len notin 1..80 or not key.allCharsInSet({'a'..'z','0'..'9','-','_','.'}) or rule.kind != JObject:
      raise newException(ValueError, "Invalid routing category.")
    for field, tags in rule:
      if field notin ["preferred","fallback"] or tags.kind != JArray or tags.len > 16:
        raise newException(ValueError, "Invalid routing model preference list.")
      for tag in tags:
        if tag.getStr.len notin 1..180: raise newException(ValueError, "Invalid preferred model tag.")
