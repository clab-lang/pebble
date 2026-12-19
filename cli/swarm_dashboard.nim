## Flight deck layout. Each animation is sourced from a real workflow event.
import std/[json, math, monotimes, strutils, times, unicode]
import cli/swarm_canvas
import core/swarm/[conversation, search, workflow]
import core/swarm/autonomy/[runner, cascade]

type
  Panel* = enum flight, agents, sessions, settings, laboratory, candidates, timeline, tools
  RunItem* = tuple[id, title, state: string]
  Station* = enum hub, worker, inspector, solver, verifier, repairs
  EventKind* = enum dispatch, candidate, branch, checkpoint, transmission, completed, diagnosticRelay
  FlightEvent* = object
    kind*: EventKind
    station*: Station
    since*: MonoTime
    label*: string
  Hardware* = object
    name*: string
    busy*, used*, capacity*: int
  Dashboard* = ref object
    session*: Session
    conversation*: Conversation
    objective*: Objective
    preferences*: Preferences
    chatModel*: string
    chatBusy*, providerOnline*: bool
    epoch*: MonoTime
    id*: string
    profile*: Profile
    strategy*: Strategy
    budget*: Budget
    limits*: SearchLimits
    panel*: Panel
    events*: seq[FlightEvent]
    search*: SearchStats
    exchange*, report*, installed*, residence*: JsonNode
    history*: seq[RunItem]
    historyIndex*, chatOffset*: int
    gpu*: seq[Hardware]
    ram*: Hardware
    index*, offset*, caret*: int
    paused*, editing*: bool
    notice*, input*, objectiveDraft*: string
    copyLines*: seq[string]
    copyX*, copyY*: int
    selecting*: bool
    selectRowA*, selectColA*, selectRowB*, selectColB*: int
  Point = tuple[x, y: float]

const
  tabNames = ["Flight", "Agents", "Sessions", "Settings", "Lab", "Candidates", "Traces", "Tools"]

proc mode*(deck: Dashboard): Strategy =
  if deck.session.isNil: deck.strategy else: deck.session.strategy

proc state(deck: Dashboard): string =
  if deck.chatBusy: "RECEIVING"
  elif not deck.conversation.isNil and deck.conversation.turns.len > 0:
    if deck.conversation.turns[^1].status in {stoppedTurn, failedTurn}: "STOPPED" else: "READY"
  elif deck.session.isNil: "STANDBY"
  elif deck.session.deadlineMs == 0: "READY"
  elif deck.paused: "PAUSING"
  else: ($deck.session.status).toUpperAscii

proc add*(deck: Dashboard; kind: EventKind; station: Station; label: string) =
  if deck.events.len >= 80: deck.events.delete(0)
  deck.events.add FlightEvent(kind: kind, station: station, since: getMonoTime(), label: label)

proc plot(sky: var Sky; point: Point; level: int) =
  sky.dot(point.x.round.int, point.y.round.int, level)

proc ellipse(center: Point; rx, ry, tilt, phase: float): Point =
  let x = rx * cos(phase)
  let y = ry * sin(phase)
  (center.x + x * cos(tilt) - y * sin(tilt),
    center.y + x * sin(tilt) + y * cos(tilt))

proc circle(sky: var Sky; center: Point; rx, ry, tilt: float; level: int) =
  let steps = max(32, (max(rx, ry) * 8).int)
  for i in 0 ..< steps:
    sky.plot(ellipse(center, rx, ry, tilt, TAU * i.float / steps.float), level)

proc disc(sky: var Sky; center: Point; radius: int; level: int) =
  for dy in -radius..radius:
    for dx in -radius..radius:
      if dx * dx + dy * dy <= radius * radius:
        sky.plot((center.x + dx.float, center.y + dy.float), level)

proc lerp(a, b: Point; t: float): Point =
  (a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)

proc orbit(canvas: var Canvas; rect: Rect; deck: Dashboard; now: MonoTime) =
  canvas.box(rect, "ORBITAL VIEW", true)
  let area = rect.inside
  if area.h < 4 or area.w < 24: return
  let compact = area.h < 15
  let top = area.y + 1
  let rows = area.h - 2
  var sky = initSky(area.w, rows)
  let t = if deck.preferences.reduced: 0.0 else:
    (now - deck.epoch).inMilliseconds.float / 1000
  var seed = 0x253d6193'u32
  for i in 0 ..< (area.w * rows div 19):
    seed = seed * 1664525'u32 + 1013904223'u32
    let x = ((seed shr 8).int mod sky.width + (t * (0.50 + (i mod 3).float * 0.17)).int) mod sky.width
    seed = seed * 1664525'u32 + 1013904223'u32
    let y = ((seed shr 8).int mod sky.height + (t * 0.24).int) mod sky.height
    let twinkle = sin(t * 0.84 + (seed mod 63).float * 0.27)
    sky.dot(x, y, if i mod 4 == 0 and twinkle > 0.35: 2 else: 1)

  let center: Point = (sky.width.float * 0.50, sky.height.float * 0.49)
  let rx = sky.width.float * (if compact: 0.34 else: 0.40)
  let ry = min(sky.height.float * 0.30, rx * 0.55)
  let inclination = ry / rx
  let tilt = sin(t * 0.17 - 0.71) * min(0.22, inclination * 0.62)
  let innerTilt = sin(t * 0.13 + 1.2) * min(0.38, inclination * 0.90)
  sky.circle(center, rx, ry, tilt, 2)
  sky.circle(center, rx * 0.83, ry * 0.74, innerTilt, 1)
  if not compact: sky.circle(center, rx * 1.07, ry * 1.22, tilt, 1)

  let core = if compact: 3 else: clamp((ry * 0.22).int, 5, 12)
  let breath = sin(t * 1.13) * (if compact: 0.65 else: 1.6)
  sky.circle(center, core.float + 2 + breath, core.float + 2 + breath, 0, 3)
  sky.circle(center, core.float * 0.75 + breath * 0.4, core.float * 0.75 + breath * 0.4, 0, 4)
  sky.disc(center, max(1, (core.float / 3 + breath * 0.4).round.int), 5)

  let strategy = deck.mode
  let chatMode = deck.session.isNil
  var visible = {hub}
  if chatMode: visible.incl worker
  else:
    visible.incl verifier
    if strategy.usesOllama: visible.incl worker
    if strategy.needsInspector: visible.incl inspector
    if strategy.isSearch: visible.incl solver
  let phase = t * 0.091
  let locations: array[Station, Point] = [
    center,
    ellipse(center, rx, ry, tilt, 3.67 + phase),
    ellipse(center, rx, ry, tilt, 4.98 + phase),
    ellipse(center, rx, ry, tilt, (if strategy.usesOllama: 2.07 else: 3.67) + phase),
    ellipse(center, rx, ry, tilt, 0.49 + phase),
    ellipse(center, rx * 0.83, ry * 0.74, innerTilt, 1.72 + phase)]
  var names: array[Station, string] = ["CORE", (if chatMode: "ASSISTANT"
    elif strategy in {guided, adaptive}: "GUIDE" else: "WORKER"),
    "INSPECTOR", "SEARCH", "VERIFIER", "REPAIRER"]
  var active: set[Station]
  if not deck.objective.isNil:
    let run = deck.objective
    names[worker] = "ENGINEER"
    names[solver] = "ARCHITECT"
    names[inspector] = "REVIEWER"
    visible.incl verifier
    if run.mode != scout and not run.singleAgent: visible.incl {solver, inspector}
    if run.mode == overdrive and run.rounds > 0: visible.incl repairs
    if deck.chatBusy:
      let checking = run.events.len > 0 and run.events[^1]{"kind"}.getStr == "check"
      active.incl(if checking: verifier else:
        case run.stage
        of architect: solver
        of engineer: worker
        of reviewer: inspector
        of repairer: repairs)
  elif deck.chatBusy:
    active.incl worker
  if not deck.session.isNil and deck.session.status == running and not deck.paused:
    if deck.session.attempts.len > 0 and deck.session.attempts[^1].state == reserved:
      active.incl(if deck.session.attempts[^1].role == "inspector": inspector else: worker)
    elif strategy.isSearch: active.incl solver

  if not deck.preferences.reduced:
    for event in deck.events:
      let age = (now - event.since).inMilliseconds
      if event.kind == completed:
        if age in 0..1400:
          let progress = age.float / 1400
          let radius = core.float + progress * min(rx * 0.82, ry * 1.3)
          sky.circle(center, radius * (if compact: 1.55 else: 1.15), radius, tilt,
            if age < 320: 4 elif age < 800: 2 else: 1)
        continue
      if age notin 0..1050 or event.kind == checkpoint: continue
      let source = if event.kind == dispatch: hub
        elif event.kind == diagnosticRelay: verifier else: event.station
      let destination = case event.kind
        of dispatch, diagnosticRelay: event.station
        of transmission: hub
        else: verifier
      if source notin visible or destination notin visible: continue
      let progress = age.float / 1050
      let a = locations[source]
      let b = locations[destination]
      let lift = if event.kind == branch:
          ry * (if event.since.ticks mod 2 == 0: 0.62 else: -0.62)
        else: ry * 0.43
      let elbow: Point = ((a.x + b.x) * 0.50, (a.y + b.y) * 0.50 - lift)
      for tail in 0..12:
        let u = progress - tail.float * 0.023
        if u < 0: continue
        sky.plot(lerp(lerp(a, elbow, u), lerp(elbow, b, u), u),
          if tail == 0: 5 elif tail < 5: 3 else: 2)
      if event.kind == branch:
        for k in 0 ..< (progress * 24).int:
          let u = k.float / 24
          sky.plot(lerp(lerp(a, elbow, u), lerp(elbow, b, u), u), 1)
      if age > 780: active.incl destination

  for station in visible - {hub}:
    let point = locations[station]
    sky.disc(point, if compact: 1 else: 2, if station in active: 5 else: 4)
    if station in active:
      let pulse = (t * 1.45) mod 1.0
      sky.circle(point, 3 + pulse * 4, 3 + pulse * 4, 0, 3)
  canvas.draw(sky, area.x, top)
  for station in visible:
    if compact and area.h < 8 and station in {hub, inspector}: continue
    let point = locations[station]
    let name = names[station]
    let dx = if station == hub: -(name.len div 2)
      elif point.x < center.x: -name.len - 2 else: 3
    let dy = if station == hub: (core + 4) div 4 + 1 else: 0
    let x = clamp((point.x / 2).int + dx, 0, max(0, area.w - name.len - 1))
    let y = clamp((point.y / 4).int + dy, 0, rows - 1)
    canvas.fill(Rect(x: area.x + max(0, x - 1), y: top + y,
      w: min(name.len + 2, area.w - max(0, x - 1)), h: 1), Rune(32), dim)
    canvas.text(area.x + x, top + y, name,
      if station in active or station == hub: bright else: soft, area.w - x)

  let objective = if deck.session.isNil: "Local conversation" else: deck.session.puzzle.objective
  canvas.text(area.x, area.y, objective, normal, area.w)
  let footer = if deck.session.isNil:
      (if deck.chatBusy: "Streaming from " & deck.chatModel else: deck.chatModel)
    elif deck.session.deadlineMs == 0: "Ready to launch"
    elif deck.events.len > 0: deck.events[^1].label
    else: deck.session.reason
  canvas.text(area.x, area.y + area.h - 1, footer, soft, area.w)

proc pair(canvas: var Canvas; area: Rect; row: int; label, value: string; valueTone = normal) =
  if row >= area.h or area.w < 2: return
  let n = min(value.runeLen, max(1, area.w * 2 div 3))
  canvas.text(area.x, area.y + row, label, muted, max(0, area.w - n - 1))
  canvas.text(area.x + area.w - n, area.y + row, value, valueTone, n)

proc meter(canvas: var Canvas; area: Rect; row, used, capacity: int) =
  if capacity <= 0 or row >= area.h: return
  let n = (area.w * used div capacity).clamp(0, area.w)
  canvas.fill(Rect(x: area.x, y: area.y + row, w: area.w, h: 1), Rune(0x2501), line)
  canvas.fill(Rect(x: area.x, y: area.y + row, w: n, h: 1), Rune(0x2501), soft)

proc gib(mib: int): string = formatFloat(mib.float / 1024, ffDecimal, 1)
proc usage(item: Hardware): string =
  if item.capacity <= 0: return "—"
  gib(item.used) & " / " & gib(item.capacity) & " GiB"

proc storageUsage(item: Hardware; compact: bool): string =
  if compact and item.capacity > 0: gib(item.used) & "/" & gib(item.capacity) & " GiB"
  else: item.usage

proc rate(tokens: int; ns: int64; compact: bool): string =
  if ns <= 0: return "—"
  let speed = tokens.float * 1e9 / ns.float
  if compact:
    if speed >= 1000: formatFloat(speed / 1000, ffDecimal, 1) & "k/s"
    else: $(speed.round.int) & "/s"
  else:
    formatFloat(speed, ffDecimal, (if speed >= 1000: 0 else: 1)).strip(chars = {'.'}) & " tok/s"

proc hardware(canvas: var Canvas; r: Rect; deck: Dashboard) =
  canvas.box(r, "HARDWARE")
  let area = r.inside
  var row = 0
  for gpu in deck.gpu:
    canvas.pair(area, row, "GPU  " & gpu.name, if gpu.busy < 0: "—" else: $gpu.busy & "%")
    inc row
    canvas.pair(area, row, "VRAM", gpu.storageUsage(area.w < 23))
    inc row
    if area.h >= deck.gpu.len * 3 + 2:
      canvas.meter(area, row, gpu.used, gpu.capacity)
      inc row
  if deck.gpu.len == 0:
    canvas.pair(area, row, "GPU", "—")
    inc row
  canvas.pair(area, row, (if area.w < 24: "RAM" else: "SYSTEM RAM"), deck.ram.storageUsage(area.w < 24))
  inc row
  if row < area.h: canvas.meter(area, row, deck.ram.used, deck.ram.capacity)

proc lastAttempt(deck: Dashboard): Attempt =
  if not deck.session.isNil and deck.session.attempts.len > 0: deck.session.attempts[^1]
  else: Attempt()

proc inference(canvas: var Canvas; r: Rect; deck: Dashboard) =
  canvas.box(r, "INFERENCE")
  let area = r.inside
  let last = deck.lastAttempt
  let session = deck.session
  if not deck.mode.usesOllama:
    canvas.text(area.x, area.y, "Local synthesis", bright, area.w)
    canvas.pair(area, 1, "SEARCH DEPTH", $deck.search.depth)
    canvas.pair(area, 2, "SEARCH TIME", (if deck.search.searchNs <= 0: "—" else:
      formatFloat(deck.search.searchNs.float / 1e6, ffDecimal, 1) & " ms"))
    canvas.pair(area, 3, "NODE BUDGET", $deck.limits.nodes)
    return
  let compact = area.w < 24
  let decode = rate(last.outputTokens, last.evalNs, compact)
  let prefill = rate(last.promptTokens, last.promptNs, compact)
  let charged = if session.isNil: 0 else: session.chargedTokens
  let profile = if session.isNil: deck.profile else: session.profile
  let model = profile.worker
  let shortModel = if model.len > area.w and area.w > 1: model[0 ..< area.w - 1] & "…" else: model
  canvas.text(area.x, area.y, shortModel, bright, area.w)
  canvas.pair(area, 1, "DECODE", decode, bright)
  canvas.pair(area, 2, (if compact: "PROMPT" else: "PREFILL"), prefill)
  let tokens = if session.isNil: deck.budget.tokens else: session.budget.tokens
  canvas.pair(area, 3, "TOKEN BUDGET", $charged & " / " & $tokens)
  let models = deck.residence{"models"}
  if not models.isNil and models.kind == JArray:
    for row in models:
      if row{"name"}.getStr == profile.worker:
        canvas.pair(area, 4, "RESIDENT VRAM", $(row{"size_vram"}.getBiggestInt div 1048576) & " MiB")
        break
  if last.promptTokens > 0: canvas.pair(area, 5, "CONTEXT", $last.promptTokens & " / 4096")
  var decoded, checked: int64
  if not session.isNil:
    for attempt in session.attempts:
      decoded += attempt.evalNs
      checked += attempt.verificationNs
  if decoded + checked > 0:
    canvas.pair(area, 6, "DECODE / VERIFY", $(decoded div 1000000) & " / " &
      $(checked div 1000000) & " ms")


proc activity(canvas: var Canvas; r: Rect; deck: Dashboard) =
  canvas.box(r, "CANDIDATES")
  let area = r.inside
  let session = deck.session
  let score = if session.isNil or not session.hasBest: "—"
    else: $session.bestScore & " / " & $session.puzzle.examples.len
  canvas.pair(area, 0, (if area.w < 23: "CHECKS" else: "PUBLIC CHECKS"), score, bright)
  if not session.isNil and session.hasBest:
    let steps = session.bestProgram
    canvas.text(area.x, area.y + 1, if steps.len > 0: steps.join(" → ") else: "Identity", normal, area.w)
  if deck.mode.isSearch:
    canvas.pair(area, 2, "SEARCH NODES", $deck.search.tested)
  elif not session.isNil:
    canvas.pair(area, 2, "ATTEMPTS", $session.attempts.len & " / " & $session.budget.attempts)
  if area.h > 3:
    let last = deck.lastAttempt
    if last.role.len > 0: canvas.pair(area, 3, last.role.toUpperAscii, $last.state)

proc recorder(canvas: var Canvas; r: Rect; deck: Dashboard; now: MonoTime) =
  canvas.box(r, "FLIGHT RECORDER")
  let area = r.inside
  if deck.events.len == 0:
    canvas.text(area.x, area.y, "Waiting for launch", muted, area.w)
  for row in 0 ..< min(area.h, deck.events.len):
    let event = deck.events[deck.events.high - row]
    let age = max(0, (now - event.since).inMilliseconds div 1000)
    canvas.text(area.x, area.y + row, if age < 1: "now" else: $age & "s", muted, min(5, area.w))
    if area.w > 6:
      canvas.text(area.x + 6, area.y + row, event.label, if row == 0: normal else: soft, area.w - 6)

proc wrap(text: string; width: int): seq[string] =
  for line in text.splitLines:
    let chars = line.toRunes
    if chars.len == 0:
      result.add ""
      continue
    var first = 0
    while first < chars.len:
      var stop = min(chars.len, first + max(1, width))
      if stop < chars.len:
        var boundary = stop
        while boundary > first and chars[boundary].int != 32: dec boundary
        if boundary > first: stop = boundary
      result.add $chars[first ..< stop]
      first = stop
      if first < chars.len and chars[first].int == 32: inc first

proc selectionBounds(deck: Dashboard; row: int): tuple[first, last: int] =
  result = (-1, -1)
  if not deck.selecting or row < 0 or row >= deck.copyLines.len: return
  var r0 = deck.selectRowA
  var c0 = deck.selectColA
  var r1 = deck.selectRowB
  var c1 = deck.selectColB
  if r0 > r1 or (r0 == r1 and c0 > c1):
    swap(r0, r1)
    swap(c0, c1)
  if row < r0 or row > r1: return
  let count = deck.copyLines[row].runeLen
  let first = max(0, if row == r0: c0 else: 0)
  let last = min(count - 1, if row == r1: c1 else: count - 1)
  if last >= first: result = (first, last)

proc drawTranscriptLine(canvas: var Canvas; x, y, width: int; line: string;
    tone: Tone; deck: Dashboard; row: int) =
  let bounds = deck.selectionBounds(row)
  if bounds.first < 0:
    canvas.text(x, y, line, tone, width)
    return
  let runes = line.toRunes
  if runes.len == 0: return
  let first = min(bounds.first, runes.len)
  let last = min(bounds.last, runes.high)
  if first > 0:
    canvas.text(x, y, $runes[0 ..< first], tone, width)
  if last >= first:
    canvas.text(x + first, y, $runes[first .. last], selected, max(0, width - first))
  if last + 1 < runes.len:
    canvas.text(x + last + 1, y, $runes[last + 1 .. ^1], tone,
      max(0, width - last - 1))

proc transcript(canvas: var Canvas; r: Rect; deck: Dashboard) =
  canvas.box(r, (if deck.objective.isNil: "CONVERSATION" else: "OBJECTIVE"), true)
  let area = r.inside
  deck.copyLines.setLen(0)
  if not deck.objective.isNil:
    let run = deck.objective
    var entries = @[$run.mode & " / " & $run.state, run.goal,
      $run.stage & "  " & run.model,
      $run.attempts & " calls · " & $run.calls & " tools · " & $run.tokens & " tokens"]
    for value in run.events[max(0, run.events.len - 4) .. ^1]:
      entries.add value{"kind"}.getStr & "  " & value{"detail"}.getStr
    entries.add @[run.reason, run.finalReport, run.review]
    var lines: seq[string]
    for entry in entries: lines.add wrap(entry, max(1, area.w))
    deck.chatOffset = min(deck.chatOffset, max(0, lines.len - area.h))
    let first = max(0, lines.len - area.h - deck.chatOffset)
    let count = min(area.h, lines.len - first)
    deck.copyLines = lines[first ..< first + count]
    deck.copyX = area.x
    deck.copyY = area.y
    for row in 0 ..< count:
      canvas.drawTranscriptLine(area.x, area.y + row, area.w,
        lines[first + row], normal, deck, row)
    return
  if area.h < 1 or area.w < 8: return
  if deck.conversation.isNil or deck.conversation.turns.len == 0:
    canvas.text(area.x, area.y + 1, "What are we working on?", heading, area.w)
    canvas.text(area.x, area.y + 3, "Type a message and press Enter.", normal, area.w)
    return
  var lines: seq[tuple[value: string, tone: Tone]]
  let turns = deck.conversation.turns
  for turn in turns[max(0, turns.len - 24) .. ^1]:
    lines.add ("YOU", soft)
    for value in wrap(turn.input, area.w): lines.add (value, bright)
    lines.add ("", dim)
    lines.add ("LE SWARM" & (case turn.status
      of queued: "  ·  RECEIVING"
      of stoppedTurn: "  ·  STOPPED"
      of failedTurn: "  ·  ERROR"
      else: ""), heading)
    let response = if turn.response.len > 0: turn.response
      elif turn.status == queued: "Waiting for the first token…"
      elif turn.status == stoppedTurn: "Response stopped."
      else: "No response."
    for value in wrap(response, area.w): lines.add (value, normal)
    lines.add ("", dim)
  if lines.len > 0: lines.setLen(lines.len - 1)
  let last = turns[^1]
  let hasMetrics = area.h >= 5 and last.outputTokens > 0
  let rows = area.h - (if hasMetrics: 1 else: 0)
  deck.chatOffset = min(deck.chatOffset, max(0, lines.len - rows))
  let begin = max(0, lines.len - rows - deck.chatOffset)
  let count = min(rows, lines.len - begin)
  deck.copyLines.setLen(count)
  for i in 0 ..< count: deck.copyLines[i] = lines[begin+i].value
  deck.copyX = area.x
  deck.copyY = area.y
  for i in 0 ..< count:
    canvas.drawTranscriptLine(area.x, area.y + i, area.w,
      lines[begin+i].value, lines[begin+i].tone, deck, i)
  if hasMetrics:
    let hint = if lines.len > rows and area.w >= 29: " · PgUp older" else: ""
    canvas.pair(area, area.h - 1, $last.outputTokens & " tokens" & hint,
      rate(last.outputTokens, last.evalNs, area.w < 24))

proc flightView(canvas: var Canvas; r: Rect; deck: Dashboard; now: MonoTime) =
  if deck.session.isNil and r.h >= 10:
    if r.w >= 104:
      let orbitWidth = r.w * 60 div 100
      canvas.orbit(Rect(x: r.x, y: r.y, w: orbitWidth, h: r.h), deck, now)
      canvas.transcript(Rect(x: r.x + orbitWidth + 1, y: r.y, w: r.w - orbitWidth - 1, h: r.h), deck)
    else:
      let orbitHeight = max(6, r.h * 47 div 100)
      canvas.orbit(Rect(x: r.x, y: r.y, w: r.w, h: orbitHeight), deck, now)
      canvas.transcript(Rect(x: r.x, y: r.y + orbitHeight, w: r.w, h: r.h - orbitHeight), deck)
  elif r.w >= 104 and r.h >= 26:
    let orbitWidth = r.w * 61 div 100
    canvas.orbit(Rect(x: r.x, y: r.y, w: orbitWidth, h: r.h), deck, now)
    let x = r.x + orbitWidth + 1
    let width = r.w - orbitWidth - 1
    let linkHeight = if r.h >= 33: 9 else: 7
    let scoreHeight = if r.h >= 33: 7 else: 5
    let hardwareHeight = min(r.h - linkHeight - scoreHeight - 4,
      min(12, max(7, deck.gpu.len * 3 + 4)))
    canvas.hardware(Rect(x: x, y: r.y, w: width, h: hardwareHeight), deck)
    canvas.inference(Rect(x: x, y: r.y + hardwareHeight, w: width, h: linkHeight), deck)
    let scoreY = r.y + hardwareHeight + linkHeight
    canvas.activity(Rect(x: x, y: scoreY, w: width, h: scoreHeight), deck)
    canvas.recorder(Rect(x: x, y: scoreY + scoreHeight, w: width,
      h: r.h - hardwareHeight - linkHeight - scoreHeight), deck, now)
  elif r.h >= 13:
    let orbitHeight = max(9, r.h * 59 div 100)
    canvas.orbit(Rect(x: r.x, y: r.y, w: r.w, h: orbitHeight), deck, now)
    let lowerY = r.y + orbitHeight
    let lowerHeight = r.h - orbitHeight
    let third = if r.w >= 60: r.w div 3 else: r.w div 2
    canvas.hardware(Rect(x: r.x, y: lowerY, w: third, h: lowerHeight), deck)
    canvas.inference(Rect(x: r.x + third, y: lowerY, w: third, h: lowerHeight), deck)
    if r.w >= 60:
      if lowerHeight >= 9:
        let top = 5
        canvas.activity(Rect(x: r.x + 2 * third, y: lowerY, w: r.w - 2 * third, h: top), deck)
        canvas.recorder(Rect(x: r.x + 2 * third, y: lowerY + top, w: r.w - 2 * third,
          h: lowerHeight - top), deck, now)
      else:
        canvas.activity(Rect(x: r.x + 2 * third, y: lowerY, w: r.w - 2 * third, h: lowerHeight), deck)
  else:
    canvas.orbit(r, deck, now)

proc details(deck: Dashboard): seq[string] =
  let session = deck.session
  case deck.panel
  of flight: discard
  of agents:
    if not deck.objective.isNil:
      let run = deck.objective
      result.add "CURRENT ASSIGNMENT"
      result.add $run.stage & "   " & run.model
      result.add run.goal
      result.add ""
      result.add "PLAN"
      result.add run.plan
      if run.units.len > 0:
        result.add ""
        result.add "DEPENDENCIES AND ACCEPTANCE"
        for unit in run.units:
          result.add unit.id & " · " & $unit.state & " · " & unit.criterion
          if unit.dependencies.len > 0: result.add "  Requires " & unit.dependencies.join(", ")
      result.add ""
      result.add "INTELLIGENCE"
      let budgets = run.limitProfile
      if run.cascadeEnabled:
        result.add "Active tier " & $ord(run.routedTier) & " · " & $run.routedTier
        result.add "Calls " & $run.attempts & "/" & $budgets.modelCalls &
          "  Tools " & $run.calls & "/" & $budgets.toolCalls &
          "  Review " & run.reviewStatus
        for entry in run.ledger[max(0, run.ledger.len - 8) .. ^1]:
          result.add "Tier " & $entry{"tier"}.getInt & " · " & entry{"reason"}.getStr &
            " · " & entry{"outcome"}.getStr
      if run.independentPassed: result.add "Independent acceptance passed at least once"
      result.add "Checks " & $run.checks & " · failed " & $run.failedChecks &
        " · duplicate actions " & $run.repeatedActions & " · context peak " & $run.peakContextBytes & " B"
      result.add run.intervention
      for event in run.events:
        if event{"kind"}.getStr in ["diagnostic", "specialist", "routing", "replan", "compilerRepair"]:
          result.add event{"kind"}.getStr & " · " & event{"detail"}.getStr
      result.add ""
      result.add "REVIEW"
      result.add run.review
      return
    let profile = if session.isNil: deck.profile else: session.profile
    if deck.mode.usesOllama: result.add "Worker     " & profile.worker
    if deck.mode.needsInspector: result.add "Inspector  " & profile.inspector
    if deck.mode.isSearch: result.add "Search     Local synthesis"
    result.add "Verifier   Public examples"
    result.add "w worker · i inspector · s both · cycle installed models"
    result.add ""
    result.add "  /swarm MODEL     Set both roles"
    result.add "Agents keys: w worker · i inspector · s both"
    result.add "  /swarm auto      Use default local model"
    result.add "  /agent worker|inspector MODEL"
    result.add "Agents keys: w worker · i inspector · s both (cycle)"
    result.add ""
    result.add "LAST DISPATCHED REQUEST"
    if deck.exchange.isNil: result.add "Waiting for an inference request."
    else:
      for message in deck.exchange:
        result.add message["role"].getStr.toUpperAscii
        result.add message["content"].getStr.splitLines()
        result.add ""
  of candidates:
    if not deck.objective.isNil:
      result.add "RECORDED WORKSPACE CHANGES"
      for record in deck.objective.evidence:
        if record{"ok"}.getBool and record{"tool"}.getStr in ["create", "replace", "rewrite"]:
          result.add record{"tool"}.getStr & "   " & record{"path"}.getStr
      result.add ""
      result.add "Latest verifier output"
      result.add deck.objective.checkFeedback.splitLines()
      return
    if session.isNil or not session.hasBest: result.add "Candidates appear after evaluation."
    else:
      result.add "SELECTED PROGRAM"
      result.add $(%*{"steps": session.bestProgram})
      result.add "Public examples   " & $session.bestScore & " / " & $session.puzzle.examples.len
    if not session.isNil and session.attempts.len > 0:
      let i = deck.index.clamp(0, session.attempts.high)
      let attempt = session.attempts[i]
      result.add ""
      result.add "ATTEMPT " & $(i + 1) & " / " & $session.attempts.len
      result.add attempt.role & " · " & $attempt.state & " · " & $attempt.outputTokens & " tokens"
      result.add $(%attempt.program)
      result.add attempt.diagnostic
    if deck.mode.isSearch:
      result.add ""
      result.add "Depth " & $deck.search.depth & " · visited " & $deck.search.tested &
        " · equivalent " & $deck.search.equivalent & " · pruned " & $deck.search.impossible
  of timeline:
    if not deck.objective.isNil:
      result.add "Architect → Engineer → Verifier → Reviewer"
      result.add "Overdrive repairs failed checks and negative reviews before rechecking."
      result.add "Current stage   " & $deck.objective.stage
      result.add ""
      for event in deck.objective.events:
        result.add event{"kind"}.getStr & "  " & event{"stage"}.getStr & "  " & event{"detail"}.getStr
      return
    if deck.events.len == 0: result.add "Waiting for launch."
    for event in deck.events: result.add $event.kind & "    " & event.label
  of laboratory:
    let report = if deck.report{"summary"}.isNil:
        deck.report{"strict_494m_and_model_free", "summary"}
      else: deck.report["summary"]
    if report.isNil: result.add "Load a benchmark with --report=PATH."
    elif report.kind == JObject:
      for mode, summary in report:
        result.add mode.alignLeft(20) & "    " & $summary{"holdout_tasks_solved"}.getInt &
          "/" & $summary{"tasks"}.getInt & " solved    " & $summary{"generated_tokens"}.getInt & " tokens"
    result.add ""
    result.add "Budget   " & $deck.budget.seconds & " s · " & $deck.budget.tokens &
      " tokens · " & $deck.limits.nodes & " search nodes"
    result.add "Before launch   m strategy · + / - node budget"
  of settings:
    if deck.chatModel.len == 0:
      result.add "SETUP"
      if not deck.providerOnline:
        result.add "1. Start the local Ollama service with ollama serve."
      result.add "2. Enter /download to install the 400 MB local chat model."
      result.add "3. Return to Flight and send a message."
      result.add "The catalog refreshes automatically. /setup checks again now."
      result.add ""
    else:
      result.add "CONVERSATION MODEL   " & deck.chatModel
    result.add "MOTION   " & (if deck.preferences.reduced: "Reduced" else: $deck.preferences.fps & " FPS")
    result.add "RESPONSE BUDGET   " & $deck.preferences.tokens & " tokens"
    result.add "n next model · m motion · f frame rate · /budget TOKENS"
    result.add ""
    result.add "LOCAL MODELS"
    let installed = deck.installed{"models"}
    if not installed.isNil and installed.kind == JArray:
      for model in installed:
        let name = model{"name"}.getStr
        result.add (if name == deck.chatModel: "●  " else: "   ") & name & "   " &
          model{"details", "parameter_size"}.getStr & "   " & model{"details", "quantization_level"}.getStr
    result.add ""
    result.add "PLUGINS"
    result.add "Ollama · local chat     List algebra · verified runs     Terminal · UI"
    result.add "SWARM MODELS"
    result.add "Worker     " & deck.profile.worker
    result.add "Inspector  " & deck.profile.inspector
    result.add "Enter /swarm MODEL to set both, or /swarm to cycle."
    result.add "Use /agent worker MODEL or /agent inspector MODEL separately."
  of sessions:
    if deck.history.len == 0: result.add "No saved conversations or verified runs."
    for index, item in deck.history:
      result.add (if index == deck.historyIndex: "› " else: "  ") & item.id &
        "   " & item.state.alignLeft(9) & "   " & item.title
    result.add ""
    result.add "Up / Down select · Enter reopen · /new start fresh"
  of tools:
    result = @["Ollama         Loopback inference", "List algebra   Deterministic operations",
      "Verifier       Public examples", "Search         Bounded enumeration and beam",
      "Profiles       Custom worker and inspector prompts via --profile", "",
      "COMMANDS", "/open PATH        Load a task", "/resume RUN_ID    Open a checkpoint",
      "/mode scout|swarm|overdrive    Select interaction mode",
      "/strategy STRATEGY            Select verified list strategy",
      "/workspace PATH               Select objective workspace",
      "/permissions read|edit        Set workspace access",
      "/authorize-check JSON_ARRAY   Grant one verifier executable and argv",
      "/model TAG                    Choose a conversation model",
      "/copy [all]                   Copy last reply or full chat to clipboard",
      "/new  /run  /pause  /cancel  /quit", "/setup  /download  /fps  /motion  /budget", "",
      "TASK INPUT", "Objective | [input] => [expected]; [input] => [expected]",
      "Or paste a JSON task with objective and examples."]

proc detailView(canvas: var Canvas; r: Rect; deck: Dashboard) =
  canvas.box(r, tabNames[ord(deck.panel)].toUpperAscii, true)
  let area = r.inside
  if area.w < 1 or area.h < 1: return
  var rows: seq[string]
  for entry in deck.details:
    let chars = entry.toRunes
    if chars.len == 0: rows.add ""
    else:
      let width = min(area.w, 120)
      for i in countup(0, chars.high, width):
        rows.add $chars[i ..< min(chars.len, i + width)]
  deck.offset = min(deck.offset, max(0, rows.len - area.h))
  let offset = if deck.panel == timeline: max(0, rows.len - area.h - deck.offset)
    elif deck.panel == sessions: max(0, deck.historyIndex - area.h + 1)
    else: min(deck.offset, max(0, rows.len - area.h))
  for row in 0 ..< min(rows.len - offset, area.h):
    let value = rows[offset + row]
    let emphasis = value.len > 1 and value == value.toUpperAscii
    canvas.text(area.x, area.y + row, value, if emphasis: heading else: normal, area.w)

proc frame*(deck: Dashboard; width, height: int; now: MonoTime): Canvas =
  result = initCanvas(width, height)
  if deck.panel != Panel.flight:
    deck.copyLines.setLen(0)
    deck.selecting = false
  if width < 31 or height < 10:
    result.text(0, 0, "LE SWARM", heading)
    result.text(0, 1, "Enlarge terminal · q quit", soft)
    return
  result.text(1, 0, "◈  LE SWARM", heading)
  let state = deck.state
  let stateX = width - state.len - 3
  result.text(stateX, 0, " " & state & " ", selected)
  let identity = if deck.id.len > 0: deck.id &
      (if deck.session.isNil: "  /  chat" else: "  /  " & $deck.mode)
    elif deck.session.isNil: "LOCAL"
    else: $deck.mode
  if stateX > 29:
    result.text(max(14, stateX - identity.len - 3), 0, identity, muted, stateX - 15)
  var x = 0
  let advanced = deck.panel in {laboratory, candidates, timeline, tools}
  for panel in Panel.flight..settings:
    let label = " " & $(ord(panel) + 1) & " " & tabNames[ord(panel)] & " "
    result.text(x, 2, label, if deck.panel == panel: selected else: soft)
    x += label.len
  if x + 9 <= width:
    result.text(width - 8, 2, " 5 Lab ", if advanced: selected else: muted)
  if advanced:
    result.text(2, 3, "5 Overview   6 Candidates   7 Traces   8 Tools", muted, width - 4)

  let inputWidth = width - 7
  let chars = deck.input.toRunes
  var editor: seq[seq[Rune]] = @[@[]]
  var cursorRow, cursorColumn: int
  for i in 0 .. chars.len:
    if editor[^1].len == inputWidth: editor.add @[]
    if i == deck.caret:
      cursorRow = editor.high
      cursorColumn = editor[^1].len
    if i == chars.len: break
    if chars[i].int == 10: editor.add @[]
    else: editor[^1].add chars[i]
  let count = min(editor.len, if height >= 18: 4 else: 2)
  let top = min(max(0, cursorRow - count + 1), editor.len - count)
  let dockY = height - count - 3
  let body = Rect(x: 0, y: 4, w: width, h: dockY - 4)
  if deck.panel == flight: result.flightView(body, deck, now)
  else: result.detailView(body, deck)
  let title = if deck.objectiveDraft.len > 0: "VERIFICATION EXAMPLES" else: "MESSAGE"
  result.box(Rect(x: 0, y: dockY, w: width, h: count + 2), title, deck.editing)
  result.text(2, dockY + 1, "›", heading)
  let hint = if deck.objectiveDraft.len > 0: "[3,1,2] => [1,2,3]"
    elif not deck.session.isNil and deck.session.deadlineMs == 0: "r to launch staged objective · or type a message"
    else: "Type a message…"
  for row in 0 ..< count:
    let screenY = dockY + 1 + row
    result.fill(Rect(x: 4, y: screenY, w: inputWidth, h: 1), Rune(32), fieldTone)
    if chars.len == 0: result.text(5, screenY, hint, fieldHint, inputWidth - 2)
    else: result.text(4, screenY, $editor[top+row], fieldTone, inputWidth)
  if deck.editing and cursorRow in top ..< top + count:
    let line = editor[cursorRow]
    let glyph = if cursorColumn < line.len: line[cursorColumn].displayRune else: Rune(32)
    result.put(4 + cursorColumn, dockY + 1 + cursorRow - top, glyph, cursorTone)
  let footer = if deck.notice.len > 0: deck.notice
    elif deck.chatBusy: "Ctrl+C  stop response"
    elif deck.editing: "Enter  send    Alt+Enter  newline    Esc  navigation"
    elif deck.panel == sessions: "↑/↓ select   Enter open   i message   q quit"
    elif deck.panel == Panel.flight: "i message   y copy reply   drag select/copy   q quit"
    else: "i  message    r  run/resume    p  pause    c  cancel    q  quit"
  result.text(1, height - 1, footer, soft, width - 2)
