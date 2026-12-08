// SPDX-License-Identifier: BSD-3-Clause

// A text area scrolls by whole lines (the HIG audit's RC1): the first line
// in view is whole, under the top padding, whatever moved the view (the
// caret, the wheel, the bar), as a terminal's is.

import GlyphAtlas
import Testing
import TextLayout
import UICore

/// The rows of the area's glyphs: where each distinct row's quads start.
private func glyphTops(_ a: Area) -> [Float] {
  Array(Set(a.u.painter.list.quads.filter { $0.isGlyph }.map { $0.y })).sorted()
}

@Test func aScrolledAreaShowsWholeLines() throws {
  var a = try Area((0..<200).map { "line \($0)" }.joined(separator: "\n"), height: 250)
  let style = a.u.theme.style("editor")
  // The caret on the last line: the view follows it, its first line whole
  // below the top padding.
  a.keys(KeyPress(.end, control: true))
  a.frame(FrameInput())
  a.frame(FrameInput())
  var tops = glyphTops(a)
  #expect(!tops.isEmpty && tops[0] >= style.padding.top - 1.5)
  // The wheel, a notch of a few pixels: a line's step, and still whole.
  var steps: [Float] = []
  for notch: Float in [-3, -30, 7] {
    let before = a.u.access.first { $0.label == "vertical scroll thumb" }?.y ?? 0
    a.frame(FrameInput(pointerX: 100, pointerY: 100, scroll: notch))
    a.frame(FrameInput(pointerX: 100, pointerY: 100))
    tops = glyphTops(a)
    #expect(tops[0] >= style.padding.top - 1.5, "a notch of \(notch): the first line starts at \(tops[0])")
    steps.append((a.u.access.first { $0.label == "vertical scroll thumb" }?.y ?? 0) - before)
  }
  #expect(steps[0] != 0, "a notch of 3 pixels moves a line")
}

/// terminal's window: the `terminal` part, many lines, the caret on the last.
@Test func aTerminalsFirstLineIsWholeAndItsBarIsAtTheEnd() throws {
  var a = try Area((0..<120).map { "line \($0)" }.joined(separator: "\n"), height: 250, class: "terminal")
  let style = a.u.theme.style("terminal")
  a.keys(KeyPress(.end, control: true))
  a.frame(FrameInput())
  a.frame(FrameInput())
  // The first line's top is at the content's top (under the padding): no
  // line's glyphs start above it.
  let tops = glyphTops(a)
  #expect(!tops.isEmpty && tops[0] >= style.padding.top - 1.5)
  // The bar: beside the text, its thumb at the end of its track, for the
  // caret on the last line.
  let track = try #require(a.u.access.first { $0.label == "vertical scrollbar" })
  let thumb = try #require(a.u.access.first { $0.label == "vertical scroll thumb" })
  #expect(thumb.y + thumb.height > track.y + track.height - Theme.cqw(1) - 1)
  #expect(track.x + track.width <= a.u.width + 0.5)
  // The last line is in view: its glyphs are within the box.
  let bottoms = a.u.painter.list.quads.filter { $0.isGlyph }.map { $0.y + $0.height }
  #expect((bottoms.max() ?? 0) <= a.u.height - style.padding.bottom + 1.5)
  // Home: the thumb at the start, the first line at the top.
  a.keys(KeyPress(.home, control: true))
  a.frame(FrameInput())
  a.frame(FrameInput())
  let first = try #require(a.u.access.first { $0.label == "vertical scroll thumb" })
  #expect(first.y < thumb.y)
  #expect(glyphTops(a)[0] >= style.padding.top - 1.5)
}
