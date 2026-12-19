## Pack prioritized structured fields without cutting JSON or UTF-8 sequences.
import std/[json]

type ContextField* = tuple[key: string, value: JsonNode]

proc prefix*(value: string; bytes: int): string =
  if bytes >= value.len: return value
  var stop = max(0, bytes)
  while stop > 0 and (ord(value[stop]) and 192) == 128: dec stop
  value[0 ..< stop]

proc compileContext*(fields: openArray[ContextField]; bytes: int): JsonNode =
  result = newJObject()
  for item in fields:
    if item.value.isNil or item.value.kind == JNull: continue
    if item.value.kind in {JString, JArray, JObject} and ($item.value).len <= 2: continue
    result[item.key] = item.value
    if ($result).len <= bytes: continue
    if item.value.kind == JString:
      let value = item.value.getStr
      let remaining = max(0, bytes - (($result).len - ($item.value).len) - 2)
      result[item.key] = %value.prefix(remaining)
      while ($result).len > bytes and result[item.key].getStr.len > 0:
        result[item.key] = %result[item.key].getStr.prefix(result[item.key].getStr.len div 2)
      if ($result).len <= bytes and result[item.key].getStr.len > 0: continue
    elif item.key == "diagnostic" and item.value.kind == JObject:
      let value = item.value
      let essential = %*{"path":value{"path"},"line":value{"line"},"column":value{"column"},
        "focus_line":value{"focus_line"},"revision":value{"revision"},"category":value{"category"},
        "message":value{"message"},"source":[]}
      let source = value{"source"}
      if not source.isNil and source.kind == JArray:
        for entry in source:
          if abs(entry{"line"}.getInt - value{"focus_line"}.getInt) <= 1:
            essential["source"].add entry
      result[item.key] = essential
      if ($result).len <= bytes: continue
      essential.delete("source")
      if ($result).len <= bytes: continue
    elif item.value.kind == JArray:
      result[item.key] = newJArray()
      for entry in item.value:
        if ($result).len + ($entry).len + 1 > bytes: break
        result[item.key].add entry
      if result[item.key].len > 0: continue
    result.delete(item.key)
