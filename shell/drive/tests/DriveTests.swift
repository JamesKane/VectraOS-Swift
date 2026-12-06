// SPDX-License-Identifier: BSD-3-Clause

// drive(1)'s scripts as it reads them, its keys as HID usages, and how it
// decides the screen has settled.

import Drive
import Testing

@Test func aScriptsLinesAreItsSteps() throws {
  #expect(try Step.parse("move 960 540") == .move(960, 540))
  #expect(try Step.parse("click") == .click(.left, nil, nil))
  #expect(try Step.parse("click right") == .click(.right, nil, nil))
  #expect(try Step.parse("click 10 20") == .click(.left, 10, 20))
  #expect(try Step.parse("rightclick 1700 900") == .click(.right, 1700, 900))
  #expect(try Step.parse("click middle 5 6") == .click(.middle, 5, 6))
  #expect(try Step.parse("press right") == .press(.right))
  #expect(try Step.parse("key enter esc a f5") == .keys([[0x28], [0x29], [0x04], [0x3E]]))
  #expect(try Step.parse("key ctrl+w shift+tab") == .keys([[0xE0, 0x1A], [0xE1, 0x2B]]))
  #expect(throws: ScriptError.badKey("ctrl+")) { try Step.parse("key ctrl+") }
  #expect(try Step.parse("type Hi 2") == .type([(0x0B, true), (0x0C, false), (0x2C, false), (0x1F, false)]))
  #expect(try Step.parse("wait 250") == .wait(250))
  #expect(try Step.parse("settle") == .settle(quiet: 300, limit: 10_000))
  #expect(try Step.parse("settle 500 3000") == .settle(quiet: 500, limit: 3000))
  #expect(try Step.parse("waitfor Tracker") == .waitFor("Tracker", limit: 10_000))
  #expect(try Step.parse("waitfor Disk Usage 2000") == .waitFor("Disk Usage", limit: 2000))
  #expect(try Step.parse("waitgone Taisce 3000") == .waitGone("Taisce", limit: 3000))
  #expect(try Step.parse("mark the menu, open") == .mark("the menu, open"))
  #expect(try Step.parse("keydraw 10 platinum-indigo") == .keyDraw(count: 10, theme: "platinum-indigo"))
  #expect(try Step.parse("keydraw 5") == .keyDraw(count: 5, theme: nil))
  #expect(try Step.parse("coldstart minimal neon-tab") == .coldStart(app: "minimal", theme: "neon-tab"))
  #expect(throws: ScriptError.usage("coldstart APP [THEME]")) { try Step.parse("coldstart") }
  #expect(try Step.parse("modeswitch 6") == .modeSwitch(count: 6))
  #expect(throws: ScriptError.usage("modeswitch COUNT")) { try Step.parse("modeswitch") }
  #expect(try Step.parse("  # a comment") == nil)
  #expect(try Step.parse("") == nil)
  #expect(throws: ScriptError.unknown("fly")) { try Step.parse("fly 3") }
  #expect(throws: ScriptError.badKey("blorp")) { try Step.parse("key blorp") }
  #expect(throws: ScriptError.badButton("fourth")) { try Step.parse("click fourth") }
  #expect(throws: ScriptError.badNumber("-4")) { try Step.parse("move -4 3") }
}

@Test func theScreenSettlesWhenNoFrameComesForTheQuietTime() {
  let ms: Int64 = 1_000_000
  var s = Settling(start: 0, frames: 100)
  var quiet: [Bool] = []
  for (t, f) in [(10, 101), (200, 105), (400, 105), (500, 105)] {
    quiet.append(s.sample(now: Int64(t) * ms, frames: f, quiet: 300 * ms))
  }
  #expect(quiet == [false, false, false, true])
  // Five frames, the first 10 ms and the last 200 ms after the input.
  #expect(s.composed == 5 && s.answered == 10 * ms && s.busy == 200 * ms)
  // A slow app: its first frame 700 ms after the input is waited for.
  var slow = Settling(start: 0, frames: 7)
  var seen: [Bool] = []
  for (t, f) in [(300, 7), (500, 7), (700, 8), (1000, 8), (1100, 8)] {
    seen.append(slow.sample(now: Int64(t) * ms, frames: f, quiet: 400 * ms))
  }
  #expect(seen == [false, false, false, false, true] && slow.busy == 700 * ms)
  // No frame at all: settled after two seconds.
  var none = Settling(start: 0, frames: 7)
  let early = none.sample(now: 1900 * ms, frames: 7, quiet: 400 * ms)
  let late = none.sample(now: 2000 * ms, frames: 7, quiet: 400 * ms)
  #expect(!early && late && none.composed == 0)
}

@Test func radharcsStatusGivesTheBudgetsTheirNumbers() {
  let status = "theme neon-tab variant none\nwindows 4\nkey draw 412 us most 980 us shown 2 frames most 3 timed 17\n"
    + "first frame at 123456789 minimal\nrenderer cpu\n"
  #expect(RadharcStatus.keyDraw(status)! == (412, 2, 17))
  #expect(RadharcStatus.firstFrame(status)! == (123_456_789, "minimal"))
  #expect(RadharcStatus.keyDraw("windows 4\n") == nil && RadharcStatus.firstFrame("") == nil)
  #expect(RadharcStatus.theme(status) == "neon-tab" && RadharcStatus.theme("windows 4\n") == nil)
  let switched = "theme switch 3 frames switches 9\nswitch 2 frames switches 5\n"
  #expect(RadharcStatus.modeSwitch(switched)! == (2, 5))
  #expect(RadharcStatus.modeSwitch("theme switch 3 frames switches 9\n") == nil)
  #expect(budgetLine("terminal.key_glass", theme: "neon-tab", value: 2, unit: "frames", limit: 2)
    == "budget name=terminal.key_glass.neon-tab value=2 unit=frames limit=2")
  #expect(budgetLine("terminal.key_draw_max", theme: nil, value: 9, unit: "ns", limit: nil)
    == "budget name=terminal.key_draw_max value=9 unit=ns")
}

@Test func shotIsAScript() throws {
  #expect(try Step.parse("shot /mnt/term/root/desk.png") == .shot("/mnt/term/root/desk.png"))
  #expect(throws: ScriptError.self) { try Step.parse("shot") }
  #expect(throws: ScriptError.self) { try Step.parse("shot a b") }
}

/// The big-endian word at `at`.
private func word(_ b: [UInt8], _ at: Int) -> UInt32 {
  UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
}

@Test func aShotIsAPngOfStoredBlocksWhosePixelsAreTheFramesRows() {
  // 200 by 120 is 72,120 bytes of scanlines: two stored blocks, so the block boundary is crossed.
  let (w, h) = (200, 120)
  let png = Png.encode(width: w, height: h) { y, line in
    for x in 0..<w {
      line[3 * x] = UInt8(truncatingIfNeeded: x)
      line[3 * x + 1] = UInt8(truncatingIfNeeded: y)
      line[3 * x + 2] = UInt8(truncatingIfNeeded: x ^ y)
    }
  }
  #expect(Array(png[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  // Chunks: each with its length, type and CRC-32 over type and data.
  var at = 8
  var types: [String] = []
  var idat: [UInt8] = []
  var header: [UInt8] = []
  while at < png.count {
    let n = Int(word(png, at))
    let type = String(decoding: png[(at + 4)..<(at + 8)], as: UTF8.self)
    let data = Array(png[(at + 8)..<(at + 8 + n)])
    #expect(word(png, at + 8 + n) == Png.crc32(Png.crc32(0, Array(type.utf8)), data), "\(type)'s CRC")
    types.append(type)
    if type == "IDAT" { idat += data }
    if type == "IHDR" { header = data }
    at += 12 + n
  }
  #expect(at == png.count && types == ["IHDR", "IDAT", "IEND"])
  #expect(word(header, 0) == 200 && word(header, 4) == 120 && Array(header[8...]) == [8, 2, 0, 0, 0])
  // The zlib stream: its header, stored blocks, Adler-32.
  #expect(idat[0] == 0x78 && (UInt32(idat[0]) << 8 | UInt32(idat[1])) % 31 == 0)
  var raw: [UInt8] = []
  var p = 2
  var last = false
  var blocks = 0
  while !last {
    last = idat[p] == 1
    let n = Int(idat[p + 1]) | Int(idat[p + 2]) << 8
    #expect(UInt16(idat[p + 3]) | UInt16(idat[p + 4]) << 8 == ~UInt16(n), "a block's length and its complement")
    raw += idat[(p + 5)..<(p + 5 + n)]
    p += 5 + n
    blocks += 1
  }
  #expect(blocks == 2 && p + 4 == idat.count)
  var a: UInt32 = 1, b: UInt32 = 0
  for x in raw {
    a = (a + UInt32(x)) % 65521
    b = (b + a) % 65521
  }
  #expect(word(idat, p) == b << 16 | a, "the Adler-32")
  // The rows: filter 0, then each pixel's R, G, B.
  #expect(raw.count == (1 + 3 * w) * h)
  for y in [0, 59, 119] {
    let row = y * (1 + 3 * w)
    #expect(raw[row] == 0)
    for x in [0, 1, 77, 199] {
      #expect(raw[row + 1 + 3 * x] == UInt8(truncatingIfNeeded: x) && raw[row + 2 + 3 * x] == UInt8(y)
        && raw[row + 3 + 3 * x] == UInt8(truncatingIfNeeded: x ^ y))
    }
  }
}

@Test func theCrcIsTheStandardOne() {
  // The check value of CRC-32/ISO-HDLC, and continuing from a part is the same as one pass.
  let nine = Array("123456789".utf8)
  #expect(Png.crc32(0, nine) == 0xCBF4_3926)
  #expect(Png.crc32(Png.crc32(0, Array(nine[0..<4])), Array(nine[4...])) == 0xCBF4_3926)
}
