// SPDX-License-Identifier: BSD-3-Clause

// The frame-rate meter (D211, Meter.swift): its rates and text, the presents it
// counts (taken, and latched to the screen), and the scene drawing it in a
// window's corner: white glyphs on a black ground, gone when it is taken away.

import Radharc
import Testing

@Test func aRateIsACountOverTheTimeItTook() {
  #expect(Meter.rate(60, over: 1_000_000_000) == 60)
  #expect(Meter.rate(5973, over: 1_000_000_000) == 5973)
  #expect(Meter.rate(150, over: 2_500_000_000) == 60)
  #expect(Meter.rate(1, over: 3_000_000_000) == 0 && Meter.rate(2, over: 3_000_000_000) == 1)
  #expect(Meter.rate(5, over: 0) == 0 && Meter.rate(-3, over: 1_000_000_000) == 0)
  #expect(Meter.lines(drawn: 5973, shown: 60) == ["5973 fps drawn", "60 fps shown"])
  #expect(Meter.lines(drawn: nil, shown: nil) == ["- fps drawn", "- fps shown"])
}

@Test func presentsCountWhatWasTakenAndWhatReachedTheScreen() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  let all = drawn([1, 2, 3, 4])
  for n in 1...3 { #expect(w.take(present(Int64(n), [UInt32(n)]), drawn: all, releases: &r)) }
  // Three taken; the vblank shows the newest, the other two replaced and never shown.
  #expect(w.taken == 3 && w.latched == 0)
  #expect(w.latch(drawn: all, releases: &r)?.number == 3)
  #expect(w.taken == 3 && w.latched == 1 && w.replaced == 2)
  #expect(w.latch(drawn: all, releases: &r) == nil && w.latched == 1)
}

@Test func aMeterIsDrawnInTheTopRightOfAWindowsContent() {
  let s = Scene(width: 400, height: 300)
  let (w, _) = s.open(title: "vkmark", width: 200, height: 100)
  let everything = Rect(x: 0, y: 0, width: 400, height: 300)
  var list = DrawList()
  s.displayList(everything, into: &list)
  let before = list.quads.count
  _ = s.takeDamage()
  s.setMeter(w.id, Meter.lines(drawn: 5973, shown: 60))
  // 14 characters at most: 14 * 8 + 12 wide, two lines: 2 * 16 + 8 tall, 8 in from the content's corner.
  let box = Rect(x: w.content.maxX - 124 - 8, y: w.content.y + 8, width: 124, height: 40)
  #expect(s.takeDamage() == box)
  list = DrawList()
  s.displayList(everything, into: &list)
  let inside = list.quads.filter { box.contains(Int($0.x), Int($0.y)) }
  #expect(inside.contains { $0.kind == Quad.fill && $0.color == 0xFF00_0000 })
  let first = inside.filter { $0.kind == Quad.glyph && Int($0.y) < box.y + 4 + 16 }.map { $0.texture }
  #expect(first == Array("5973 fps drawn".unicodeScalars.map { $0.value }))
  let second = inside.filter { $0.kind == Quad.glyph && Int($0.y) >= box.y + 4 + 16 }.map { $0.texture }
  #expect(second == Array("60 fps shown".unicodeScalars.map { $0.value }))
  #expect(inside.filter { $0.kind == Quad.glyph }.allSatisfy { $0.color == 0xFFFF_FFFF })
  // A new reading damages it again; taken away, nothing of it is left and its box is damaged once more.
  _ = s.takeDamage()
  s.setMeter(w.id, Meter.lines(drawn: 61, shown: 60))
  #expect(s.takeDamage() == box)
  s.setMeter(w.id, [])
  #expect(s.takeDamage() == Rect(x: w.content.maxX - 108 - 8, y: w.content.y + 8, width: 108, height: 40))
  list = DrawList()
  s.displayList(everything, into: &list)
  #expect(list.quads.count == before)
  // A window too small for it clips it to its content, and one that isn't there takes none.
  s.setMeter(9999, ["x"])
}
