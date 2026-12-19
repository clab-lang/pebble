## Monochrome terminal cells and row-differential ANSI output.
import std/[strutils, unicode]

type
  Tone* = enum dim, line, muted, soft, normal, bright, heading, selected, fieldTone, fieldHint, cursorTone
  Cell = object
    glyph: Rune
    tone: Tone
  Canvas* = object
    width*, height*: int
    cells: seq[Cell]
  Rect* = object
    x*, y*, w*, h*: int
  Dot = object
    level: uint8
  Sky* = object
    width*, height*: int
    dots: seq[Dot]

const
  foreground = [68, 78, 125, 164, 207, 247, 255, 255, 222, 137, 0]
  background = [0, 0, 0, 0, 0, 0, 0, 35, 20, 20, 238]
  brailleDot = [[1, 2, 4, 64], [8, 16, 32, 128]]

proc wcwidth(rune: cint): cint {.importc, header: "<wchar.h>".}
proc setlocale(category: cint; locale: cstring): cstring {.importc, header: "<locale.h>".}
var lcCtype {.importc: "LC_CTYPE", header: "<locale.h>".}: cint
proc initGlyphs*() = discard setlocale(lcCtype, "")

proc displayRune*(rune: Rune): Rune =
  if rune.int in 32..126 or rune.int >= 160 and wcwidth(rune.cint) == 1: rune
  elif rune.int in [9, 10, 13]: Rune(32)
  else: Rune(63)

proc initCanvas*(width, height: int): Canvas =
  Canvas(width: width, height: height, cells: newSeq[Cell](width * height))

proc put*(canvas: var Canvas; x, y: int; glyph: Rune; tone = normal) =
  if x in 0 ..< canvas.width and y in 0 ..< canvas.height:
    canvas.cells[y * canvas.width + x] = Cell(glyph: glyph, tone: tone)

proc text*(canvas: var Canvas; x, y: int; text: string; tone = normal; maxWidth = int.high) =
  var offset = 0
  for rune in text.runes:
    if offset >= maxWidth or x + offset >= canvas.width: break
    canvas.put(x + offset, y, rune.displayRune, tone)
    inc offset

proc fill*(canvas: var Canvas; rect: Rect; glyph: Rune; tone: Tone) =
  for y in rect.y ..< rect.y + rect.h:
    for x in rect.x ..< rect.x + rect.w:
      canvas.put(x, y, glyph, tone)

proc box*(canvas: var Canvas; r: Rect; title: string; focused = false) =
  if r.w < 3 or r.h < 2: return
  let edge = if focused: muted else: line
  canvas.fill(Rect(x: r.x + 1, y: r.y, w: r.w - 2, h: 1), Rune(0x2500), edge)
  canvas.fill(Rect(x: r.x + 1, y: r.y + r.h - 1, w: r.w - 2, h: 1), Rune(0x2500), edge)
  canvas.fill(Rect(x: r.x, y: r.y + 1, w: 1, h: r.h - 2), Rune(0x2502), edge)
  canvas.fill(Rect(x: r.x + r.w - 1, y: r.y + 1, w: 1, h: r.h - 2), Rune(0x2502), edge)
  canvas.put(r.x, r.y, Rune(0x256d), edge)
  canvas.put(r.x + r.w - 1, r.y, Rune(0x256e), edge)
  canvas.put(r.x, r.y + r.h - 1, Rune(0x2570), edge)
  canvas.put(r.x + r.w - 1, r.y + r.h - 1, Rune(0x256f), edge)
  canvas.text(r.x + 2, r.y, " " & title & " ", if focused: heading else: soft, r.w - 4)

proc inside*(r: Rect): Rect =
  Rect(x: r.x + 2, y: r.y + 1, w: max(0, r.w - 4), h: max(0, r.h - 2))

proc style(tone: Tone): string =
  "\e[0;38;2;" & ($foreground[ord(tone)] & ";").repeat(2) & $foreground[ord(tone)] &
    ";48;2;" & ($background[ord(tone)] & ";").repeat(2) & $background[ord(tone)] &
    (if tone == heading: ";1m" else: "m")

proc changes*(current, previous: Canvas): string =
  let resized = current.width != previous.width or current.height != previous.height
  if resized: result.add "\e[0;40m\e[2J"
  var active = low(Tone)
  var hasStyle = false
  for y in 0 ..< current.height:
    let start = y * current.width
    var x = 0
    while x < current.width:
      if not resized and current.cells[start + x] == previous.cells[start + x]:
        inc x
        continue
      if resized and current.cells[start + x].glyph.int == 0:
        inc x
        continue
      let first = x
      var last = x
      inc x
      while x < current.width and x - last <= 5:
        if resized or current.cells[start + x] != previous.cells[start + x]: last = x
        inc x
      result.add "\e[" & $(y + 1) & ";" & $(first + 1) & "H"
      for col in first..last:
        let cell = current.cells[start + col]
        if not hasStyle or cell.tone != active:
          active = cell.tone
          hasStyle = true
          result.add style(active)
        if cell.glyph.int == 0: result.add ' ' else: result.add cell.glyph.toUTF8

proc initSky*(columns, rows: int): Sky =
  Sky(width: columns * 2, height: rows * 4, dots: newSeq[Dot](columns * rows * 8))

proc dot*(sky: var Sky; x, y, level: int) =
  if x in 0 ..< sky.width and y in 0 ..< sky.height:
    let i = y * sky.width + x
    sky.dots[i].level = max(sky.dots[i].level, level.uint8)

proc draw*(canvas: var Canvas; sky: Sky; left, top: int) =
  for row in 0 ..< sky.height div 4:
    for col in 0 ..< sky.width div 2:
      var bits, peak: int
      for dx in 0..1:
        for dy in 0..3:
          let level = sky.dots[(row * 4 + dy) * sky.width + col * 2 + dx].level.int
          if level > 0:
            bits = bits or brailleDot[dx][dy]
            peak = max(peak, level)
      if bits > 0:
        # Keep a bright emitter from lighting nearby dim orbit points.
        if peak >= 4:
          bits = 0
          for dx in 0..1:
            for dy in 0..3:
              if sky.dots[(row * 4 + dy) * sky.width + col * 2 + dx].level.int >= peak - 1:
                bits = bits or brailleDot[dx][dy]
        canvas.put(left + col, top + row, Rune(0x2800 + bits),
          [dim, dim, muted, soft, normal, bright][peak])
