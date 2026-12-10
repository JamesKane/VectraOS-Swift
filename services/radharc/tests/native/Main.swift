// SPDX-License-Identifier: BSD-3-Clause

// bin/desktop-test (boot-desktop, D107): Radharc on the boot framebuffer,
// as its first clients see it. It opens a window, places it, presents a
// solid layer and an image over it, and looks at the screen through
// Radharc's `pixel`; types a key and moves the mouse through QEMU's monitor
// (qemu.sh's `qemu: sendkey` and `qemu: mouse_move`) and reads them from
// the window's ring; asks the trusted prompt questions and answers them
// with the same keys and clicks, and has factotum ask one for a pass
// key; checks that the console moved into a window; presents mailbox in a
// second window, faster than the vblank (D184), and keeps a window presenting mailbox as fast as it can while the
// pointer follows moves and another client's call is answered; and works the theme tree:
// Platinum Indigo in force and mapped, Neon Tab loaded through ctl, heard
// on events and drawn, a missing theme refused. The
// screen is read back through `pixel`, from the framebuffer Radharc copied
// to: the window's layers where it placed them, on Platinum Indigo's desk.

import Factotum
import IPC
import Light
import Node
import Radharc
import Settings
import Synchronization
import Sys
import Themes

nonisolated(unsafe) var checks = 0
nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: StaticString) {
  checks += 1
  if !condition {
    failures += 1
    print("desktop-test: FAILED: \(name)")
  }
}

/// Whether `text` holds `part` (bytes).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<i + p.count]) == p { return true }
  return false
}

/// Whether the composed pixel at (x, y) is `rgb`, as Radharc's `pixel`
/// reads it (compared as bytes: String's == needs Unicode tables).
func pixel(_ ns: Namespace, _ x: Int, _ y: Int, is rgb: String) -> Bool {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil,
    let text = try? p.readText()
  else { return false }
  return text.utf8.filter { $0 != 0x0A }.elementsEqual(rgb.utf8)
}

/// The composed pixel at (x, y) as Radharc's `pixel` reads it, 0xRRGGBB.
func composedPixel(_ ns: Namespace, _ x: Int, _ y: Int) -> UInt32? {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil,
    let text = try? p.readText()
  else { return nil }
  var v: UInt32 = 0
  var digits = 0
  for c in text.utf8 {
    switch c {
    case 0x30...0x39: v = v << 4 | UInt32(c - 0x30)
    case 0x61...0x66: v = v << 4 | UInt32(c - 0x61 + 10)
    default: continue
    }
    digits += 1
  }
  return digits == 6 ? v : nil
}

/// `v` as six hex digits, as `pixel` reads one.
func hex6(_ v: UInt32) -> String {
  var digits: [UInt8] = []
  for shift in stride(from: 20, through: 0, by: -4) {
    let d = UInt8((v >> UInt32(shift)) & 0xF)
    digits.append(d < 10 ? 0x30 + d : 0x57 + d)
  }
  return String(decoding: digits, as: UTF8.self)
}

/// The place and size (x, y, width, height) of the window titled `title` in `/svc/windows/list`, whose lines are
/// `id x y w h [focused] title` (bytes: Embedded String has no suffix test).
func listedArea(_ ns: Namespace, _ title: String) -> [Int]? {
  let text = Array((ns.readText("/svc/windows/list") ?? "").utf8), want = Array(title.utf8)
  for slice in text.split(separator: 0x0A) {
    let line = Array(slice)
    guard line.count > want.count, Array(line.suffix(want.count)) == want, line[line.count - want.count - 1] == 0x20 else {
      continue
    }
    var numbers: [Int] = []
    var v = 0, digits = 0
    for b in line {
      if b >= 0x30 && b <= 0x39 {
        v = v * 10 + Int(b - 0x30)
        digits += 1
      } else if digits > 0 {
        numbers.append(v)
        v = 0
        digits = 0
      }
      if numbers.count == 5 { break }
    }
    return numbers.count == 5 ? Array(numbers[1...]) : nil
  }
  return nil
}

/// The brightest channel of a pixel.
func brightest(_ p: UInt32) -> UInt32 { max(p >> 16 & 0xFF, p >> 8 & 0xFF, p & 0xFF) }

/// Waits for `want` in the window's events, up to `seconds`.
func waitFor(_ client: inout RadharcIPC.WindowClient, seconds: Int64, _ want: (RadharcIPC.WindowEvent) -> Bool) -> Bool {
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while let e = try? client.nextEvent(deadline: deadline) {
    if want(e) { return true }
  }
  return false
}

/// Takes events from the ring until `want` passes one, up to `seconds`.
func waitFor(_ ring: inout InputConsumer, _ doorbell: borrowing Handle, seconds: Int64,
           _ want: (InputEvent) -> Bool) -> Bool
{
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while Clock.monotonic() < deadline {
    while let e = ring.pop() {
      if want(e) { return true }
    }
    let rung = (try? Counter.read(doorbell)) ?? 0
    if ring.prepareSleep() { _ = try? Counter.wait(doorbell, until: rung + 1, deadline: deadline) }
    ring.endSleep()
  }
  return false
}

/// The numbers on Radharc's status line `word ...`.
func statusNumbers(_ ns: Namespace, _ word: String) -> [Int] {
  let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
    .first { $0.starts(with: Array((word + " ").utf8)) } ?? []
  return line.split(separator: 0x20).dropFirst().filter { $0.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
    .map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
}

/// An image of one colour for the mailbox window, with its counters.
final class SolidImage {
  let mapping: Mapping
  let acquire: Handle
  let release: Handle
  init(mapping: consuming Mapping, acquire: consuming Handle, release: consuming Handle) {
    self.mapping = mapping
    self.acquire = acquire
    self.release = release
  }
}

/// What the window's ring gets while a key is held until its first repeat has come (no time is guessed: the key is
/// released when the repeat is seen): the press, the repeats and whether the release came.
func holdKey(_ name: String, _ ring: inout InputConsumer, _ doorbell: borrowing Handle)
  -> (press: InputEvent?, repeats: [InputEvent], released: Bool)
{
  print("qemu: keydown \(name)")
  var press: InputEvent? = nil
  var repeats: [InputEvent] = []
  var released = false
  var letGo = false
  _ = waitFor(&ring, doorbell, seconds: 60) { e in
    if e.kind == .keyDown && e.flags & InputEvent.isRepeat == 0 && press == nil {
      press = e
    } else if e.kind == .keyDown {
      repeats.append(e)
      if !letGo {
        letGo = true
        print("qemu: keyup \(name)")
      }
    } else if e.kind == .keyUp {
      released = true
      return true
    }
    return false
  }
  return (press, repeats, released)
}

/// Key repeat and the keyboard's layout (radharc(4)): a held key repeats after Settings' delay at its rate and stops on
/// release, nothing repeats with no key held, and a layout chosen in Settings changes what a key gives.
func keyboardChecks(_ ns: Namespace, _ ring: inout InputConsumer, _ doorbell: borrowing Handle) {
  func keyboard() -> [Int] {
    let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
      .first { $0.starts(with: Array("keyboard ".utf8)) } ?? []
    return line.split(separator: 0x20).filter { $0.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
      .map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }  // delay, rate, repeats sent
  }
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 60_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  // The earlier key's release, then nothing is held: no repeat, however long.
  _ = waitFor(&ring, doorbell, seconds: 5) { $0.kind == .keyUp }
  let idle = keyboard()
  check(idle.count == 3 && idle[0] == 500 && idle[1] == 30, "Radharc says the default repeat: 500 ms, 30 a second")
  check(!waitFor(&ring, doorbell, seconds: 2) { $0.kind == .keyDown } && keyboard().last == idle.last,
        "with no key held nothing repeats")

  // Held at 500 ms and 30 a second, until its first repeat: repeats while held, none before the delay. How
  // many, and how far apart, are timings a loaded host changes; KeyRepeatTests judges them.
  let held = holdKey("a", &ring, doorbell)
  check(held.released && held.press?.code == 0x04, "a held key goes down once and comes up")
  check(!held.repeats.isEmpty && held.repeats.allSatisfy { $0.code == 0x04 && $0.character == 0x61 }
          && held.repeats.allSatisfy { $0.flags & InputEvent.isRepeat != 0 && $0.ax == 0x61 }, "it repeats while held, flagged, with its character")
  if let p = held.press, let first = held.repeats.first {
    check(first.time - p.time >= 500_000_000, "no repeat comes before the 500 ms delay")
  } else {
    check(false, "the repeats have times")
  }
  let sent = keyboard().last ?? 0
  check(sent >= held.repeats.count, "Radharc counts the repeats it sent")
  check(!waitFor(&ring, doorbell, seconds: 2) { $0.kind == .keyDown } && keyboard().last == sent,
        "after the release nothing repeats")

  // Settings' delay and rate: 300 ms and 10 a second.
  check(Settings.set(Settings.repeatDelay, .int(300), ns) && Settings.set(Settings.repeatRate, .int(10), ns),
        "the repeat's delay and rate set in Settings")
  check(until { keyboard().prefix(2) == [300, 10] }, "Radharc follows them")
  let slow = holdKey("b", &ring, doorbell)
  check(slow.released && !slow.repeats.isEmpty, "at 10 a second a held key repeats")
  if let p = slow.press, let first = slow.repeats.first {
    check(first.time - p.time >= 300_000_000, "none comes before the 300 ms delay")
  } else {
    check(false, "the slower repeats have times")
  }
  _ = Settings.set(Settings.repeatDelay, .int(500), ns)
  _ = Settings.set(Settings.repeatRate, .int(30), ns)
  check(until { keyboard().prefix(2) == [500, 30] }, "the defaults again")

  // The layout: the same key, another character. QEMU's `y` is the key at usage 0x1C.
  func typed(_ keys: String, want: @escaping (InputEvent) -> Bool) -> InputEvent? {
    var got: InputEvent? = nil
    print("qemu: sendkey \(keys)")
    _ = waitFor(&ring, doorbell, seconds: 20) { e in
      guard e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0, want(e) else { return false }
      got = e
      return true
    }
    return got
  }
  func layout(_ name: String) -> Bool {
    let want = Array((name + "\n").utf8)
    let status = Array(("keyboard " + name + " ").utf8)
    return Settings.set(Settings.layout, .string(name), ns) && until { Array((ns.readText("/svc/kbdfs/layout") ?? "").utf8) == want }
      && until { Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A).contains { $0.starts(with: status) } }
  }
  let us = typed("y") { $0.code == 0x1C }
  check(us?.character == 0x79 && us?.ax == 0x79, "US: the key at usage 0x1C gives y")
  check(layout("de"), "German chosen: kbdfs and Radharc are on it")
  let de = typed("y") { $0.code == 0x1C }
  check(de?.character == 0x7A && de?.ax == 0x7A, "German: the same key gives z")
  let quote = typed("shift-2") { $0.code == 0x1F }
  check(quote?.ax == 0x22 && quote?.modifiers == InputEvent.Modifier.shift, "German: shift-2 types a double quote")
  check(layout("uk"), "British chosen")
  let pound = typed("shift-3") { $0.code == 0x20 }
  check(pound?.ax == 0xA3, "British: shift-3 types the pound sign")
  check(layout("us"), "US chosen again")
  let back = typed("shift-3") { $0.code == 0x20 }
  check(back?.ax == 0x23, "US: shift-3 types #")
  _ = waitFor(&ring, doorbell, seconds: 1) { _ in false }
}

/// Whether `windows` is told of a change to the list within `seconds` (0: it has been already).
func heard(_ windows: inout RadharcIPC.WindowsClient, seconds: Int) -> Bool {
  let deadline = Clock.monotonic() + Int64(seconds) * 1_000_000_000
  guard let e = try? windows.nextEvent(deadline: deadline), case .changed = e else { return false }
  return true
}

/// Moves window `id`, then calls again: that call returns once Radharc has sent what the move made it send.
func moved(_ windows: inout RadharcIPC.WindowsClient, _ id: UInt32, _ x: Int32) -> Bool {
  (try? windows.move(id: id, x: x, y: 100)) != nil && (try? windows.hidden()) != nil
}

/// The frame (D199): Platinum Indigo's pixels at their documented offsets around the window placed at (100, 100), 200 by
/// 120; the content's first row below the tab; a drag on an edge resizes, one in the client's own corner reaches the
/// client; a window that says it is not resizable keeps its size; zoom leaves a panel's corner; and the window put back.
/// Every check waits on state (the pixels drawn, the list's rectangle), never on a time.
func frameChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient, _ ring: inout InputConsumer,
                 _ doorbell: borrowing Handle, _ window: inout RadharcIPC.WindowClient, screen: (Int, Int))
{
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 20_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  /// My window's id and its content (x, y, width, height), from the list.
  func mine() -> (id: UInt32, rect: [Int])? {
    for line in Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A) {
      let s = String(decoding: line, as: UTF8.self)
      guard holds(s, " desktop-test") else { continue }
      let n = line.split(separator: 0x20).prefix(5).map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
      if n.count == 5 { return (UInt32(n[0]), Array(n.dropFirst())) }
    }
    return nil
  }
  func rect() -> [Int] { mine()?.rect ?? [] }
  func move(_ x: Int, _ y: Int) -> Bool {
    let p = statusNumbers(ns, "pointer")
    guard p.count == 2 else { return false }
    print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
    return until { statusNumbers(ns, "pointer") == [x, y] }
  }
  /// Press at (x, y), drag to (x2, y2), release.
  func drag(_ x: Int, _ y: Int, to x2: Int, _ y2: Int) -> Bool {
    guard move(x, y) else { return false }
    print("qemu: mouse_button 1")
    guard move(x2, y2) else { return false }
    print("qemu: mouse_button 0")
    return true
  }
  guard let me = mine(), let wch = try? ns.connect("/svc/windows/windows") else {
    check(false, "the frame's checks find the window")
    return
  }
  var windows = RadharcIPC.WindowsClient(channel: wch)
  check(me.rect == [100, 100, 200, 120], "the window is where it placed itself")

  // The frame's pixels: Platinum Indigo's 5 px border outside the content (95..99, 300..304; rows 95..99 and 220..224),
  // lit from the top left, the outermost pixel darkest at the bottom and right.
  check(until { pixel(ns, 96, 160, is: "f9f7f1") }, "the left border's second pixel is the light")
  check(until { pixel(ns, 97, 160, is: "d8d4cb") }, "its third is the frame's own colour")
  check(until { pixel(ns, 304, 160, is: "2b2618") && pixel(ns, 302, 160, is: "d8d4cb") }, "the right border's outermost pixel is the darkest")
  check(until { pixel(ns, 200, 224, is: "2b2618") && pixel(ns, 200, 222, is: "d8d4cb") }, "the bottom border's, the same")
  // The corner's marks, a grip's length (22) from the corner, across the border.
  check(until { pixel(ns, 302, 203, is: "827d72") && pixel(ns, 283, 222, is: "827d72") }, "the corner is marked 22 pixels from it")
  // The content starts below the tab and the border: its first row is the client's, the rows above are the frame's.
  check(pixel(ns, 150, 100, is: "336699") && !pixel(ns, 150, 99, is: "336699") && !pixel(ns, 150, 95, is: "336699"),
        "the content's first row is below the border and the tab")
  check(!pixel(ns, 120, 90, is: "3f5868") && !pixel(ns, 120, 90, is: "336699"), "the tab is above the border, on the frame")

  // The window's shadow (D200, Platinum Indigo's `window.shadow`: 2 right, 3 down, blurred over 7): a pixel just outside
  // the frame's bottom right (the frame is 95..304 by 70..224) is darker than the desk, one beside the bottom edge and
  // one beside the right edge too, a pixel far away is the desk, and the room it takes is 10 pixels, not more.
  // Only the desk lies under those pixels: the system log window, which a pixel there would be over, shows text that
  // moves, and "darker than the desk" over bright text is not what the shadow makes it. It is moved below them, and
  // the checks wait on the desk showing beside the frame, which is when it has gone.
  let log = (try? windows.entries())?.first { $0.title.utf8.elementsEqual("System log".utf8) }
  check(log.map { (try? windows.move(id: $0.id, x: 32, y: 320)) != nil } == true, "the system log window moves below the shadow")
  check(until { pixel(ns, 330, 160, is: "3f5868") && pixel(ns, 200, 240, is: "3f5868") }, "the desk shows beside the frame")
  let desk = brightest(0x3F_5868)
  func darker(_ x: Int, _ y: Int) -> Bool { composedPixel(ns, x, y).map { brightest($0) < desk } ?? false }
  check(until { darker(306, 225) }, "a pixel just outside the frame's bottom right is darker than the desk")
  check(darker(306, 160) && darker(200, 226), "and beside its right edge and below its bottom one")
  check(pixel(ns, 20, 20, is: "3f5868") && pixel(ns, 790, 10, is: "3f5868") && pixel(ns, 5, 5, is: "3f5868"),
        "far from the window the desk is the desk")
  check(composedPixel(ns, 306, 160).flatMap { a in composedPixel(ns, 312, 160).map { brightest(a) <= brightest($0) } } ?? false,
        "the shadow is darker next to the frame than farther from it")

  // A press in the client's own corner reaches the client, and resizes nothing.
  check(move(298, 218), "the pointer goes to the content's last pixel")
  print("qemu: mouse_button 1")
  let pressed = waitFor(&ring, doorbell, seconds: 20) { $0.kind == .buttonDown }
  print("qemu: mouse_button 0")
  _ = waitFor(&ring, doorbell, seconds: 20) { $0.kind == .buttonUp }
  check(pressed && rect() == [100, 100, 200, 120], "a press in the client's corner is the client's")

  // A drag on an edge resizes: the right edge wider, the left one wider and moving the content's corner.
  check(drag(302, 160, to: 342, 160) && until { rect() == [100, 100, 240, 120] }, "a drag on the right edge resizes")
  check(drag(97, 160, to: 87, 160) && until { rect() == [90, 100, 250, 120] }, "a drag on the left edge resizes and moves it")
  check(drag(150, 97, to: 150, 87) && until { rect() == [90, 90, 250, 130] }, "a drag on the top edge resizes")
  check(drag(200, 223, to: 200, 233) && until { rect() == [90, 90, 250, 140] }, "a drag on the bottom edge resizes")

  // Not resizable: the same drag does nothing.
  check((try? window.setLimits(flags: 1, minWidth: 0, minHeight: 0)) != nil, "it says it is not resizable")
  check(move(100, 100), "the pointer moves aside")
  check(drag(342, 160, to: 380, 160), "the edge is dragged")
  check(rect() == [90, 90, 250, 140], "a window that is not resizable keeps its size")
  check((try? window.setLimits(flags: 0, minWidth: 0, minHeight: 0)) != nil, "and resizable again")

  // Zoom leaves a panel's corner: a panel at the screen's top right, 150 by 300; the window zoomed lies left of it.
  if let opened = try? compositor.open(title: "panel", width: 150, height: 300) {
    var bar = RadharcIPC.WindowClient(channel: opened.takeWindow())
    check((try? bar.setPanel(true)) != nil && (try? bar.place(x: Int32(screen.0 - 158), y: 8)) != nil,
          "a panel opens in the corner")
    check((try? windows.zoom(id: me.id)) != nil && until { rect().count == 4 && rect()[2] > 300 }, "the window zooms")
    let z = rect()
    check(z.count == 4 && z[0] + z[2] + 5 <= screen.0 - 158 && z[1] > 25 && z[1] < 35 && z[1] + z[3] + 5 == screen.1,
          "zoomed, its frame is left of the panel and fills the screen's height")
    check((try? windows.zoom(id: me.id)) != nil && until { rect() == [90, 90, 250, 140] }, "zoomed again, it is back")
    _ = consume bar
  } else {
    check(false, "a panel opens")
  }

  // Put back where the rest of the checks have it.
  check((try? windows.resize(id: me.id, width: 200, height: 120)) != nil && (try? windows.move(id: me.id, x: 100, y: 100)) != nil
          && until { rect() == [100, 100, 200, 120] }, "the window is put back")
  check(until { pixel(ns, 150, 180, is: "336699") }, "and drawn again")

  // The list's events go only to a connection that asks, one for each ask: a connection that only calls (as terminal's and
  // Deskbar's do) is sent nothing, however much changes, so its channel never fills (the kernel kills the writer).
  check(!heard(&windows, seconds: 0), "a connection that never asked has heard nothing")
  check((try? windows.watch()) != nil && heard(&windows, seconds: 20), "asked, it hears of the changes made before")
  check(moved(&windows, me.id, 104) && !heard(&windows, seconds: 0), "and nothing more until it asks again")
  check((try? windows.watch()) != nil && heard(&windows, seconds: 20), "asked again, it hears of that change")
  check(moved(&windows, me.id, 100) && (try? windows.watch()) != nil && heard(&windows, seconds: 20), "and of one after that")
  _ = consume windows
}


/// Mailbox (D184): a window presenting faster than the vblank is never refused, and each present drawn replaces the one
/// queued before it, whose image is free once the next is shown; a present not yet drawn leaves the drawn one before it to
/// be shown, and is shown once drawn. The window is closed after.
func mailboxChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  let size = 64
  guard let opened = try? compositor.open(title: "mailbox", width: UInt32(size), height: UInt32(size)) else {
    check(false, "a mailbox window opens")
    return
  }
  let first = opened.first
  var window = RadharcIPC.WindowClient(channel: opened.takeWindow())
  check((try? window.place(x: 400, y: 300)) != nil && (try? window.setPresentMode(.mailbox)) != nil,
        "it places itself and presents mailbox")
  // Three images: red, green and blue.
  var made: [SolidImage] = []
  for (k, colour) in [0x00C0_1010, 0x0010_C010, 0x0010_10C0].enumerated() {
    guard let vmo = try? VMO.create(size: size * size * 4), let m = try? VMO.map(vmo, length: size * size * 4),
      let acquire = try? Counter.create(), let release = try? Counter.create(), let a = try? acquire.duplicate(),
      let r = try? release.duplicate(), let shared = try? vmo.duplicate()
    else {
      check(false, "the mailbox window's images")
      return
    }
    let p = unsafe m.address.assumingMemoryBound(to: UInt32.self)
    for i in 0..<(size * size) { unsafe p[i] = UInt32(colour) }
    guard (try? window.addImage(id: UInt32(k + 1), vmo: shared, width: UInt32(size), height: UInt32(size),
                                stride: UInt32(size), acquire: a, release: r)) != nil
    else {
      check(false, "the mailbox window takes its images")
      return
    }
    made.append(SolidImage(mapping: m, acquire: acquire, release: release))
  }
  let images = made
  let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size), height: Int32(size))
  /// Present `number` of image `k` (0 to 2), drawn now or not.
  func present(_ window: inout RadharcIPC.WindowClient, _ k: Int, _ number: Int64, drawn: Bool) -> Bool {
    if drawn, let now = try? Counter.read(images[k].acquire), now < number { try? Counter.add(images[k].acquire, number - now) }
    return (try? window.present(seq: first.seq, width: UInt32(size), height: UInt32(size),
                                layers: [RadharcIPC.Layer(image: UInt32(k + 1), color: 0, area: all)], damage: [],
                                acquire: number, number: number)) != nil
  }
  func released(_ k: Int) -> Int64 { (try? Counter.read(images[k].release)) ?? 0 }
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 15_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  func frame(_ window: inout RadharcIPC.WindowClient, _ number: Int64) -> Bool {
    waitFor(&window, seconds: 60) { e in
      if case .frame(let f) = e { return f.presented == number }
      return false
    }
  }
  check(present(&window, 0, 1, drawn: true) && frame(&window, 1), "red is shown")
  // Green and blue in turn, as fast as the calls go: none refused.
  var refused = 0
  for n in Int64(2)...31 {
    let k = 1 + Int(n % 2)
    if !present(&window, k, n, drawn: true) { refused += 1 }
  }
  check(refused == 0, "no mailbox present is refused (noCredit)")
  check(frame(&window, 31) && pixel(ns, 420, 320, is: "1010c0"), "the last is shown")
  // How many were replaced and how many a vblank showed depends on the vblanks between the calls; what holds however
  // they fell is that once the last is shown, every image but its own is free (green's last was present 30, the red's 1).
  check(until { released(1) >= 30 && released(0) >= 1 }, "every other image is free once the last is shown")
  check((statusNumbers(ns, "mailbox").first ?? 0) >= 1, "status counts the mailbox window")
  // Green drawn and red not yet: green is shown, red waits; drawn, red is shown and green is free.
  check(present(&window, 1, 32, drawn: true) && present(&window, 0, 33, drawn: false), "a drawn present and one not")
  check(frame(&window, 32) && pixel(ns, 420, 320, is: "10c010"), "the drawn one is shown")
  sleep(until: Clock.monotonic() + 100_000_000)
  check(pixel(ns, 420, 320, is: "10c010") && released(0) < 33, "the one not drawn waits")
  if let now = try? Counter.read(images[0].acquire), now < 33 { try? Counter.add(images[0].acquire, 33 - now) }
  check(frame(&window, 33) && pixel(ns, 420, 320, is: "c01010") && released(1) >= 32, "drawn, it is shown")
  _ = consume window
  withExtendedLifetime(images) {}
}

/// A window presenting mailbox as fast as the calls go must not starve input or other clients (D197): while a thread of
/// this program presents in a loop, the pointer follows moves injected through QEMU, each applied (its position in
/// status), and another client's call is answered. Waits on state; only a hang ends a wait.
let floodStop = Atomic<Int>(0)
let floodPresents = Atomic<Int>(0)

func floodChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  let size = 64
  guard let opened = try? compositor.open(title: "flood", width: UInt32(size), height: UInt32(size)) else {
    check(false, "a flooding window opens")
    return
  }
  let first = opened.first
  var window = RadharcIPC.WindowClient(channel: opened.takeWindow())
  guard (try? window.place(x: 500, y: 400)) != nil, (try? window.setPresentMode(.mailbox)) != nil,
    let vmo = try? VMO.create(size: size * size * 4), let m = try? VMO.map(vmo, length: size * size * 4),
    let acquire = try? Counter.create(), let release = try? Counter.create(), let a = try? acquire.duplicate(),
    let r = try? release.duplicate(), let shared = try? vmo.duplicate(),
    (try? window.addImage(id: 1, vmo: shared, width: UInt32(size), height: UInt32(size), stride: UInt32(size),
                          acquire: a, release: r)) != nil
  else {
    check(false, "the flooding window's image")
    return
  }
  let p = unsafe m.address.assumingMemoryBound(to: UInt32.self)
  for i in 0..<(size * size) { unsafe p[i] = 0x00A0_A0A0 }
  let raw = window.takeConnection().takeChannel().release()
  let acquireRaw = acquire.raw
  let seq = first.seq
  let flooder = try? Thread.spawn {
    var client = RadharcIPC.WindowClient(channel: Handle(raw: raw))
    let counter = Handle(raw: acquireRaw)
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size), height: Int32(size))
    var number: Int64 = 0
    while floodStop.load(ordering: .relaxed) == 0 {
      number += 1
      try? Counter.add(counter, 1)
      _ = try? client.present(seq: seq, width: UInt32(size), height: UInt32(size),
                              layers: [RadharcIPC.Layer(image: 1, color: 0, area: all)], damage: [],
                              acquire: number, number: number)
      floodPresents.add(1, ordering: .relaxed)
    }
    _ = counter.release()
  }
  check(flooder != nil, "a thread floods presents")
  func pointerNow() -> [Int] { statusNumbers(ns, "pointer") }
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 20_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 5_000_000)
    }
    return true
  }
  _ = until { floodPresents.load(ordering: .relaxed) > 100 }
  // The pointer, moved a few times while the flood goes on, is where it was moved to each time.
  var followed = 0
  let targets = [(300, 300), (320, 310), (340, 320), (360, 330), (380, 340), (300, 300)]
  for (x, y) in targets {
    let at = pointerNow()
    guard at.count == 2 else { break }
    print("qemu: mouse_move \(x - at[0]) \(y - at[1])")
    if until({ pointerNow() == [x, y] }) { followed += 1 }
  }
  check(followed == targets.count, "the pointer follows the moves made while a mailbox window floods presents")
  // Another client's call is answered: the list holds the flooding window.
  let list = ns.readText("/svc/windows/list") ?? ""
  check(holds(list, " flood\n"), "another client's call is answered while a mailbox window floods presents")
  let count = floodPresents.load(ordering: .relaxed)
  check(until { floodPresents.load(ordering: .relaxed) > count + 100 }, "it keeps presenting")
  floodStop.store(1, ordering: .relaxed)
  if let flooder { _ = try? Thread.join(flooder) }
  withExtendedLifetime(m) {}
  _ = consume acquire
}

/// A window that never reads its events, moved more times than a channel holds messages (D213): Radharc lives, queues
/// no more than its limit for it, and told that it has read, sends where the window is now.
func deafChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  guard let opened = try? compositor.open(title: "deaf", width: 64, height: 64), let ch = try? ns.connect("/svc/windows/windows")
  else {
    check(false, "a window that won't read opens")
    return
  }
  var window = RadharcIPC.WindowClient(channel: opened.takeWindow())
  var windows = RadharcIPC.WindowsClient(channel: ch)
  guard (try? window.place(x: 100, y: 100)) != nil, let id = try? window.listID() else {
    check(false, "it places itself")
    return
  }
  var done = 0
  while done < 4000 && moved(&windows, id, 100 + Int32(done % 300)) { done += 1 }
  check(done == 4000, "Radharc outlives 4000 moves of a window that reads nothing")
  var read = 0
  var reader = EventReader()
  var at: Int32 = -1
  func take(_ deadline: Int64) -> Bool {
    guard let e = try? window.nextEvent(deadline: deadline) else { return false }
    read += 1
    if case .moved(let x, _) = e { at = x }
    return true
  }
  while take(0) {}
  check(read >= Int(EventFlow.limit) && read < Int(EventFlow.limit) + 64, "no more than its limit was queued for it")
  // What it read, reported: Radharc sends what it held, the last move (done 3999: 100 + 99).
  _ = try? window.heard(events: UInt32(read))
  let deadline = Clock.monotonic() + 20_000_000_000
  while at != 199 && take(deadline) {
    if let n = reader.read() { _ = try? window.heard(events: n) }
  }
  check(at == 199, "told it has read, Radharc sends where the window is now")
}

@main struct DesktopTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(Startup.current) } catch {
      print("desktop-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let status = ns.readText("/svc/windows/status") ?? ""
    print("desktop-test: radharc: \(status)")
    check(holds(status, "display framebuffer "), "Radharc is on the boot framebuffer")
    check(holds(status, "input keys /dev/kbd, pointer /dev/mouse"), "Radharc reads /dev/kbd and /dev/mouse")

    // The console in a window: Radharc's first client.
    var consoleWindow = false
    for _ in 0..<200 where !consoleWindow {
      consoleWindow = holds(ns.readText("/svc/windows/list") ?? "", " System log\n")
        && holds(ns.readText("/mnt/console/status") ?? "", "window ")
      if !consoleWindow { sleep(until: Clock.monotonic() + 50_000_000) }
    }
    check(consoleWindow, "the console moved into a window")

    guard let channel = try? ns.connect("/svc/windows/compositor") else {
      check(false, "/svc/windows/compositor")
      Process.exit(code: 1)
    }
    var compositor = RadharcIPC.CompositorClient(channel: channel)
    let screen = try? compositor.screen()
    check(screen.map { $0.width >= 640 && $0.height >= 480 } == true, "the screen is the framebuffer's")
    let (w, h) = (200, 120)
    guard let opened = try? compositor.open(title: "desktop-test", width: UInt32(w), height: UInt32(h)),
      let input = try? opened.input.duplicate(), let doorbell = try? opened.doorbell.duplicate()
    else {
      check(false, "a window opens")
      Process.exit(code: 1)
    }
    let first = opened.first
    var window = RadharcIPC.WindowClient(channel: opened.takeWindow())
    check(first.width == UInt32(w) && first.height == UInt32(h) && first.focused, "its first configure: its size, focused")
    check((try? window.place(x: 100, y: 100)) != nil, "it places itself")
    // An image of 40 by 20, its first row red, the rest green.
    let bytes = 40 * 20 * 4
    guard let vmo = try? VMO.create(size: bytes), let pixels = try? VMO.map(vmo, length: 4096),
      let acquire = try? Counter.create(), let release = try? Counter.create(),
      let a = try? acquire.duplicate(), let r = try? release.duplicate(), let shared = try? vmo.duplicate()
    else {
      check(false, "its image")
      Process.exit(code: 1)
    }
    let p = unsafe pixels.address.assumingMemoryBound(to: UInt32.self)
    for i in 0..<(40 * 20) { unsafe p[i] = i < 40 ? 0x00FF_0000 : 0x0000_FF00 }
    check((try? window.addImage(id: 1, vmo: shared, width: 40, height: 20, stride: 40, acquire: a, release: r)) != nil,
          "it adds an image")
    try? Counter.add(acquire, 1)
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(w), height: Int32(h))
    let presented = (try? window.present(
      seq: first.seq, width: UInt32(w), height: UInt32(h),
      layers: [RadharcIPC.Layer(image: 0, color: 0x0033_6699, area: all),
               RadharcIPC.Layer(image: 1, color: 0, area: RadharcIPC.Area(x: 10, y: 10, width: 40, height: 20))],
      damage: [], acquire: 1, number: 1)) != nil
    check(presented, "it presents")
    var credits: UInt32 = 0
    check(waitFor(&window, seconds: 10) { e in
      if case .frame(let f) = e, f.presented == 1 {
        credits = f.credits
        return true
      }
      return false
    }, "a frame for its present")
    check(credits == 1, "the frame gives its credit back")
    // Where it is now, from the list: its content at 100, 100.
    let list = ns.readText("/svc/windows/list") ?? ""
    print("desktop-test: the list: \(list)")
    check(holds(list, " 100 100 200 120 focused desktop-test\n"), "the list has it where it placed itself, focused")
    check(pixel(ns, 150, 180, is: "336699"), "the solid layer is on the screen")
    check(pixel(ns, 110, 110, is: "ff0000") && pixel(ns, 149, 110, is: "ff0000"), "the image's first row")
    check(pixel(ns, 120, 125, is: "00ff00"), "the image's second color")

    // Colour: a second image, half-transparent white, tagged straight, is
    // blended over the solid layer in light; tags naming another transfer
    // or primaries are refused.
    guard let vmo2 = try? VMO.create(size: 10 * 10 * 4), let pixels2 = try? VMO.map(vmo2, length: 4096),
      let acquire2 = try? Counter.create(), let release2 = try? Counter.create(),
      let a2 = try? acquire2.duplicate(), let r2 = try? release2.duplicate(), let shared2 = try? vmo2.duplicate()
    else {
      check(false, "its second image")
      Process.exit(code: 1)
    }
    let p2 = unsafe pixels2.address.assumingMemoryBound(to: UInt32.self)
    for i in 0..<(10 * 10) { unsafe p2[i] = 0x80FF_FFFF }
    check((try? window.addImage(id: 2, vmo: shared2, width: 10, height: 10, stride: 10, acquire: a2, release: r2)) != nil,
          "it adds a second image")
    func refused(_ window: inout RadharcIPC.WindowClient, _ tag: RadharcIPC.PixelTag, id: UInt32 = 2,
                 _ want: RadharcIPC.WindowError) -> Bool
    {
      do throws(IPCError<RadharcIPC.WindowError>) {
        try window.tagImage(id: id, tag: tag)
        return false
      } catch {
        if case .remote(let e) = error { return e == want }
        return false
      }
    }
    check(refused(&window, RadharcIPC.PixelTag(transfer: .pq), .transfer), "a tag of PQ is refused as its transfer")
    check(refused(&window, RadharcIPC.PixelTag(primaries: .p3), .primaries), "a tag of P3 is refused as its primaries")
    check(refused(&window, RadharcIPC.PixelTag(alpha: .straight), id: 9, .noImage), "a tag of no image is refused")
    check((try? window.tagImage(id: 2, tag: RadharcIPC.PixelTag(alpha: .straight))) != nil, "it tags the image straight")
    try? Counter.add(acquire2, 1)
    let blended = (try? window.present(
      seq: first.seq, width: UInt32(w), height: UInt32(h),
      layers: [RadharcIPC.Layer(image: 0, color: 0x0033_6699, area: all),
               RadharcIPC.Layer(image: 1, color: 0, area: RadharcIPC.Area(x: 10, y: 10, width: 40, height: 20)),
               RadharcIPC.Layer(image: 2, color: 0, area: RadharcIPC.Area(x: 60, y: 10, width: 10, height: 10))],
      damage: [], acquire: 1, number: 2)) != nil
    check(blended && waitFor(&window, seconds: 10) { e in
      if case .frame(let f) = e { return f.presented == 2 }
      return false
    }, "it presents the second image")
    // Half white's light over 0x336699's: 0xbfc7d4, where the bytes' blend
    // would give 0x99b3cc.
    check(Light.over(straight: 0x80FF_FFFF, 0x33_6699) == 0xBF_C7D4 && pixel(ns, 165, 115, is: "bfc7d4"),
          "the image with alpha is blended over the layer beneath in light")
    _ = consume release2

    // Input: a key to the focused window, the pointer over it.
    guard let ringSize = try? VMO.size(input), let ringMapping = try? VMO.map(input, length: ringSize),
      var ring = unsafe InputConsumer(attaching: ringMapping.address, size: ringSize)
    else {
      check(false, "its input ring")
      Process.exit(code: 1)
    }
    print("qemu: sendkey a")
    var key: InputEvent? = nil
    let typed = waitFor(&ring, doorbell, seconds: 20) { e in
      if e.kind == .keyDown { key = e }
      return e.kind == .keyDown
    }
    if !typed { print("desktop-test: radharc after the key: \(ns.readText("/svc/windows/status") ?? "")") }
    check(typed && key?.code == 0x04 && key?.character == 0x61, "a key typed comes to the focused window: a, usage 4")
    keyboardChecks(ns, &ring, doorbell)

    // The pointer from where Radharc has it to (150, 160): over the
    // window's content, at (50, 60) in it.
    let pointer = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
      .first { $0.starts(with: Array("pointer ".utf8)) }
      .map { $0.split(separator: 0x20).dropFirst().map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } } } ?? []
    check(pointer.count == 2, "Radharc's status says where the pointer is")
    var over: InputEvent? = nil
    if pointer.count == 2 {
      print("qemu: mouse_move \(150 - pointer[0]) \(160 - pointer[1])")
      _ = waitFor(&ring, doorbell, seconds: 20) { e in
        guard e.kind == .pointerAbsolute else { return false }
        over = e
        return e.x == 50 && e.y == 60
      }
    }
    check(over.map { $0.x == 50 && $0.y == 60 } == true,
          "the pointer over the window comes to it, in its content's coordinates")
    let after = ns.readText("/svc/windows/status") ?? ""
    check(holds(after, "\nkeys ") && !holds(after, "\nkeys 0 "), "Radharc counts the keys it routed")

    // The trusted prompt: a question asked on `prompt` is up over every
    // window, black to `pixel`, the rest dimmed, and no window hears a key;
    // a click on Once answers it; one closed is withdrawn and the next
    // shows; escape denies; a key's fields are typed into it; and factotum
    // asks through it.
    let (sw, sh) = screen.map { (Int($0.width), Int($0.height)) } ?? (0, 0)
    func layout(_ entry: String, asker: String = "desktop-test") -> PromptLayout? {
      guard let q = try? PromptQuestion(parsing: Array(entry.utf8), id: 0, asker: asker) else { return nil }
      return PromptLayout(q, screenWidth: sw, screenHeight: sh)
    }
    /// The numbers on status's line `word ...`.
    func numbers(_ word: String) -> [Int] {
      let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
        .first { $0.starts(with: Array((word + " ").utf8)) } ?? []
      return line.split(separator: 0x20).dropFirst().filter { $0.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
        .map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
    }
    func until(_ done: () -> Bool) -> Bool {
      let deadline = Clock.monotonic() + 10_000_000_000
      while !done() {
        if Clock.monotonic() > deadline { return false }
        sleep(until: Clock.monotonic() + 20_000_000)
      }
      return true
    }
    func queued(_ n: Int) -> Bool { until { numbers("prompts").first == n } }
    /// The pointer moved to (x, y) and clicked, once the question has been
    /// up long enough for a click to land.
    func click(_ x: Int, _ y: Int) -> Bool {
      sleep(until: Clock.monotonic() + 700_000_000)
      let p = numbers("pointer")
      guard p.count == 2 else { return false }
      print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
      guard until({ numbers("pointer") == [x, y] }) else { return false }
      print("qemu: mouse_button 1")
      sleep(until: Clock.monotonic() + 100_000_000)
      print("qemu: mouse_button 0")
      return true
    }
    func center(_ r: Rect) -> (Int, Int) { (r.x + r.width / 2, r.y + r.height / 2) }
    func dimmed(_ rgb: UInt32) -> String {
      func d(_ v: UInt32) -> UInt32 { Light.encode(Light.decode(v) / 4) }
      let c = d(rgb >> 16 & 0xFF) << 16 | d(rgb >> 8 & 0xFF) << 8 | d(rgb & 0xFF)
      let digits = Array("0123456789abcdef".utf8)
      return String(decoding: stride(from: 20, through: 0, by: -4).map { digits[Int(c >> UInt32($0) & 0xF)] }, as: UTF8.self)
    }
    func answer(_ file: inout NodeIPC.NodeClient) -> String {
      String(decoding: (try? file.read(offset: 0, max: 512)) ?? [], as: UTF8.self)
    }

    let confirm = "ask=confirm thing=desktop-test\n"
    guard let cl = layout(confirm), var asking = try? ns.open("/svc/windows/prompt") else {
      check(false, "a client granted it opens /svc/windows/prompt")
      Process.exit(code: 1)
    }
    // Capture (D210): the desk as the output presented it, handed over, not copied. The grant is recorded, as an
    // answered prompt leaves it.
    check(Grants.record("desktop-test", "capture", true, ns), "the capture grant is recorded")
    guard let captureChannel = try? ns.connect("/svc/windows/capture") else {
      check(false, "a client granted it opens /svc/windows/capture")
      Process.exit(code: 1)
    }
    var c = RadharcIPC.CaptureClient(channel: captureChannel)
    // Deskbar's lamp reads who holds `capture`: this program, named, while its channel is open.
    check(until { (ns.readText("/svc/windows/capturing") ?? "").utf8.elementsEqual("desktop-test\n".utf8) }, "`capturing` names the holder")
    /// The word of `frame` at (x, y), as 0xRRGGBB, and the frame's width.
    func word(_ f: borrowing RadharcIPC.CaptureFrame, _ x: Int, _ y: Int) -> UInt32? {
      let bytes = (Int(f.stride) * Int(f.height) + 4095) & ~4095
      guard x < Int(f.width), y < Int(f.height), let m = try? VMO.map(f.image, length: bytes, writable: false) else { return nil }
      return unsafe m.address.load(fromByteOffset: y * Int(f.stride) + x * 4, as: UInt32.self) & 0xFF_FFFF
    }
    var before: UInt64 = 0
    do {
      let outputs = (try? c.outputs()) ?? []
      check(outputs.count == 1 && outputs[0].x == 0, "capture lists the screen's output")
      if let o = outputs.first, let f = try? c.frame(output: o.index) {
        check(f.width == o.width && f.height == o.height && f.stride == f.width * 4, "a frame is the output's size")
        check(word(f, 20, 20) == 0x3F_5868 && word(f, 150, 180) == composedPixel(ns, 150, 180),
              "and holds what pixel reads: the desk and the window")
        before = f.serial
        check(f.serial > 0, "its serial counts the frames the output presented")
        // Handed over read only: it can't be mapped writable.
        check((try? VMO.map(f.image, length: 4096, writable: true)) == nil, "a frame can't be written")
      } else {
        check(false, "capture gave the first frame")
      }
    }
    check((try? asking.writeText(confirm)) != nil && queued(1), "a question asked is up")
    let (px, py) = center(cl.panel)
    if let o = (try? c.outputs())?.first {
      // While the prompt is up there is no frame, though one asked for earlier is as it was: it was taken out of the
      // rotation, and nothing is drawn into it.
      do throws(IPCError<RadharcIPC.CaptureError>) {
        _ = try c.frame(output: o.index)
        check(false, "no frame while the prompt is up")
      } catch {
        if case .remote(.secure) = error { check(true, "no frame while the prompt is up") }
        else { check(false, "no frame while the prompt is up") }
      }
    }
    check(pixel(ns, px, py, is: "000000"), "the prompt is black to pixel")
    check(until { pixel(ns, 20, 20, is: dimmed(0x3F_5868)) }, "the desk beneath it is dimmed, once it is drawn")
    check(cl.panel.contains(150, 180) || pixel(ns, 150, 180, is: dimmed(0x33_6699)), "and the window too")
    let keysBefore = numbers("keys").first ?? 0
    print("qemu: sendkey b")
    check(until { (numbers("keys").first ?? 0) > keysBefore }
            && !waitFor(&ring, doorbell, seconds: 1) { $0.kind == .keyDown || $0.kind == .keyUp },
          "while it is up, a key reaches no window")
    let (ox, oy) = center(cl.buttons[cl.buttons.count - 1])
    check(click(ox, oy) && answer(&asking).utf8.elementsEqual("once\n".utf8), "a click on Once answers once")
    check(queued(0) && until { pixel(ns, 20, 20, is: "3f5868") }, "answered, it goes, and the desk is as it was")
    if let o = (try? c.outputs())?.first {
      // A frame taken after it is a new one, of the desk without the prompt.
      var served = false
      for _ in 0..<50 where !served {
        if let f = try? c.frame(output: o.index), f.serial > before, word(f, 20, 20) == 0x3F_5868 { served = true }
      }
      check(served, "once it is answered, a frame is served again, of the desk as it is")
    }
    _ = consume asking

    // Two asked: the first on screen; closed, it is withdrawn and the
    // second shows; escape denies it.
    if var older = try? ns.open("/svc/windows/prompt"), var newer = try? ns.open("/svc/windows/prompt") {
      check((try? older.writeText(confirm)) != nil && (try? newer.writeText("ask=confirm thing=second\n")) != nil
              && queued(2), "questions queue")
      _ = consume older
      check(queued(1), "one closed is withdrawn")
      sleep(until: Clock.monotonic() + 700_000_000)
      print("qemu: sendkey esc")
      check(answer(&newer).utf8.elementsEqual("deny\n".utf8), "escape denies")
      _ = consume newer
    } else {
      check(false, "questions queue")
    }
    _ = queued(0)

    // A key typed into it: `jk`, tab, `hi`, return.
    let keyQuestion = "ask=key server=test user? !password?\n"
    if var typing = try? ns.open("/svc/windows/prompt"), (try? typing.writeText(keyQuestion)) != nil, queued(1) {
      sleep(until: Clock.monotonic() + 700_000_000)
      print("qemu: sendkey j k tab h i ret")
      check(answer(&typing).utf8.elementsEqual("once user=jk !password=hi\n".utf8), "a key's fields are typed into it")
      _ = consume typing
    } else {
      check(false, "a key's question is up")
    }
    _ = queued(0)
    check(numbers("prompts").count == 3 && numbers("prompts")[1] == 4, "status counts the questions asked")

    // factotum asks it: a pass key, which it reveals only on a yes.
    if var keys = try? ns.open("/svc/factotum/ctl") {
      check((try? keys.writeText("key proto=pass server=desktop user=jk !password=secret")) != nil, "factotum takes a key")
    } else {
      check(false, "factotum takes a key")
    }
    var revealed = false
    if let auth = try? ns.open("/svc/factotum/auth"), let ends = try? Channel.create() {
      var f = AuthIPC.FactotumClient(channel: auth.takeChannel())
      let theirs = ends.b
      if (try? f.startSession(pattern: "proto=pass server=desktop", role: .client, session: theirs)) != nil {
        var s = AuthIPC.AuthSessionClient(channel: ends.a)
        let asked = (try? s.next())?.kind == .needConfirm && queued(1)
        check(asked, "a pass session asks the prompt, through factotum")
        if asked, let fl = layout("ask=confirm app=desktop-test proto=pass server=desktop user=jk", asker: "factotum") {
          let (fx, fy) = center(fl.buttons[fl.buttons.count - 1])
          if click(fx, fy), case .answered? = try? s.nextEvent(deadline: Clock.monotonic() + 10_000_000_000) {
            revealed = (try? s.next()).map { $0.kind == .done && $0.secret == Array("secret".utf8) } == true
          }
        }
        _ = consume s
      }
    }
    check(revealed, "Once given, the session has the password")

    // The clipboard: snarf's text and clip/new's entries committed when
    // their channels close, read back by the focused window that has had a
    // key; refused once focus leaves, and when it comes back until a key.
    func commits(_ n: Int) -> Bool { until { numbers("clip").first == n } }
    func put(_ path: String, _ text: String) -> Bool {
      guard var f = try? ns.open(path) else { return false }
      let wrote = (try? f.writeText(text)) != nil
      _ = consume f
      return wrote
    }
    func names() -> [String] { ((try? ns.list("/svc/windows/clip")) ?? []).map { $0.name } }
    func named(_ list: [String], _ want: [String]) -> Bool {
      list.count == want.count && zip(list, want).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
    let commitsBefore = numbers("clip").first ?? 0
    check(put("/svc/windows/snarf", "copied text") && commits(commitsBefore + 1), "a write of snarf is committed on close")
    check(ns.readText("/svc/windows/snarf").map { holds($0, "copied text") } == true,
          "the focused window, given a key, reads snarf")
    let entry = "type=text/plain;charset=utf-8 length=4\nnew!type=image/x-test length=3\nabc"
    check(put("/svc/windows/clip/new", entry) && commits(commitsBefore + 2), "an entry written on clip/new is committed")
    check(named(names(), ["new", "text.plain", "image.x-test"]), "clip lists the entry's representations")
    check(ns.readText("/svc/windows/clip/image.x-test").map { holds($0, "abc") } == true
      && ns.readText("/svc/windows/snarf").map { holds($0, "new!") } == true, "they read back, snarf the text")
    check(!put("/svc/windows/clip/new", "type=nothing length=1\n") && numbers("clip").first == commitsBefore + 2,
          "an entry not well formed is refused")
    // Focus to another window (the console's), then back.
    let others = Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A)
      .filter { !holds(String(decoding: $0, as: UTF8.self), " desktop-test") }
      .compactMap { $0.split(separator: 0x20).first.map { UInt32($0.reduce(0) { $0 * 10 + Int($1) - 0x30 }) } }
    if let other = others.first, let wch = try? ns.connect("/svc/windows/windows") {
      var windows = RadharcIPC.WindowsClient(channel: wch)
      let mine = Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A)
        .first { holds(String(decoding: $0, as: UTF8.self), " desktop-test") }
        .flatMap { $0.split(separator: 0x20).first.map { UInt32($0.reduce(0) { $0 * 10 + Int($1) - 0x30 }) } } ?? 0
      check((try? windows.top(id: other)) != nil && ns.readText("/svc/windows/snarf") == nil
        && named(names(), ["new"]), "focus elsewhere, the clipboard is refused and clip lists only new")
      check((try? windows.top(id: mine)) != nil && ns.readText("/svc/windows/snarf") == nil,
            "focused again, refused until it has had input")
      print("qemu: sendkey c")
      _ = waitFor(&ring, doorbell, seconds: 20) { $0.kind == .keyDown }
      check(ns.readText("/svc/windows/snarf").map { holds($0, "new!") } == true, "given a key, it reads again")
      check((numbers("clip").dropFirst().first ?? 0) >= 2, "status counts the reads refused")
      _ = consume windows
    } else {
      check(false, "another window to focus")
    }

    frameChecks(ns, &compositor, &ring, doorbell, &window, screen: (sw, sh))
    mailboxChecks(ns, &compositor)
    floodChecks(ns, &compositor)
    deafChecks(ns, &compositor)

    // The theme: Platinum Indigo in force, its resolved form mapped, the
    // desk in its colour; another loaded through ctl, heard on events and
    // drawn; one that isn't there refused.
    let active = ns.readText("/svc/windows/theme/active") ?? ""
    check(holds(active, "theme platinum-indigo\nvariant none\n"), "Platinum Indigo is the theme in force")
    let listed = (try? ns.list("/svc/windows/theme/themes")) ?? []
    check(listed.contains { $0.name.utf8.elementsEqual("platinum-indigo".utf8) }
      && listed.contains { $0.name.utf8.elementsEqual("neon-tab".utf8) }, "the installed themes are listed")
    func resolved() -> Theme? {
      let memory: NodeIPC.Memory
      do throws(NamespaceError) { memory = try ns.memory("/svc/windows/theme/resolved", executable: false) } catch {
        print("desktop-test: theme/resolved: no memory: \(error)")
        return nil
      }
      // Read only, as every client has it.
      guard let m = try? VMO.map(memory.vmo, length: (Int(memory.size) + 4095) & ~4095, writable: false) else {
        print("desktop-test: theme/resolved: can't map \(memory.size) bytes")
        return nil
      }
      let bytes = (0..<Int(memory.size)).map { m.load(UInt8.self, at: $0) }
      guard let wire = RadharcIPC.ResolvedTheme(decoding: bytes) else {
        print("desktop-test: theme/resolved: \(bytes.count) bytes aren't a theme: \(bytes.prefix(16))")
        return nil
      }
      return Theme(wire)
    }
    let pi = resolved()
    check(pi.map { $0.color("desk") & 0xFF_FFFF == 0x3F_5868 && $0.title.utf8.elementsEqual("Platinum Indigo".utf8) }
      == true, "the resolved theme, mapped, is Platinum Indigo's")
    let (dx, dy) = (Int(screen?.width ?? 640) - 4, Int(screen?.height ?? 480) - 4)
    check(pixel(ns, dx, dy, is: "3f5868"), "the desk is Platinum Indigo's")
    var events = try? ns.open("/svc/windows/theme/events")
    check(events != nil, "theme/events opens")
    var ctl = try? ns.open("/svc/windows/theme/ctl")
    check((try? ctl?.writeText("load neon-tab\n")) != nil, "ctl loads Neon Tab")
    let heard = (try? events?.readText()) ?? ""
    check(holds(heard, "theme neon-tab variant none generation 2\n"), "events hears it")
    var redrawn = false
    for _ in 0..<500 where !redrawn {
      redrawn = pixel(ns, dx, dy, is: "0a0a12")
      if !redrawn { sleep(until: Clock.monotonic() + 20_000_000) }
    }
    check(redrawn, "the desk is redrawn in Neon Tab's")
    check(resolved().map { $0.name.utf8.elementsEqual("neon-tab".utf8) } == true, "resolved is Neon Tab's")
    check((try? ctl?.writeText("load nowhere\n")) == nil, "a theme that isn't there is refused")
    check(holds(ns.readText("/svc/windows/theme/ctl") ?? "", "no theme nowhere"), "ctl says why")
    check(holds((try? events?.readText()) ?? "", "refused nowhere: no theme nowhere\n"), "events hears the refusal")
    check(holds(ns.readText("/svc/windows/theme/active") ?? "", "theme neon-tab\n"), "the theme before stays")
    check((try? ctl?.writeText("load platinum-indigo\n")) != nil, "and Platinum Indigo again")
    // Every pixel of the desk and the window, since the desk is redrawn
    // before the window's area and a corner alone left the image in Neon
    // Tab's colours.
    redrawn = false
    for _ in 0..<500 where !redrawn {
      redrawn = pixel(ns, dx, dy, is: "3f5868") && pixel(ns, 20, 20, is: "3f5868")
        && pixel(ns, 150, 180, is: "336699") && pixel(ns, 110, 110, is: "ff0000") && pixel(ns, 120, 125, is: "00ff00")
      if !redrawn { sleep(until: Clock.monotonic() + 20_000_000) }
    }
    check(redrawn, "the desk and the window are Platinum Indigo's again")
    _ = consume ctl
    _ = consume events

    // A UI scale other than 1 (D203): `ctl scale 150` and a window that asks to hear its scale. It is asked for in
    // logical pixels (200 by 120), is 300 by 180 pixels, hears 200 by 120 at 180/120 before its configure, opens
    // in the middle of the screen (not by pixels from a corner), and its frame is at the scale: its border 8
    // pixels where it is 5 at 100%, read back through `pixel` at the offsets from its content.
    scaled: do {
      guard var scaleCtl = try? ns.open("/svc/windows/ctl"), let theme = pi else {
        check(false, "the windows ctl and the theme")
        break scaled
      }
      check((try? scaleCtl.writeText("scale 150\n")) != nil, "ctl sets the UI scale to 150%")
      check((try? scaleCtl.writeText("scale 99\n")) == nil && (try? scaleCtl.writeText("scale 7 150\n")) == nil,
            "a scale under 100% and an output that isn't there are refused")
      let said = ns.readText("/svc/windows/status") ?? ""
      check(holds(said, "\nscale 150%\n") && holds(said, " 150% set\n"), "status says the scale, and that it was set")
      guard let o = try? compositor.open(title: "scaled", width: 200, height: 120),
        let sinput = try? o.input.duplicate(), let sbell = try? o.doorbell.duplicate()
      else {
        check(false, "a window opens at 150%")
        break scaled
      }
      let sfirst = o.first
      var scaledWindow = RadharcIPC.WindowClient(channel: o.takeWindow())
      // Not asking, it is configured in its pixels, as a client of protocol 13 is.
      check(sfirst.width == 300 && sfirst.height == 180, "a window asked for 200 by 120 is 300 by 180 pixels at 150%")
      try? scaledWindow.acceptScaling()
      var told: RadharcIPC.Scaling?
      check(waitFor(&scaledWindow, seconds: 10) { e in
        if case .scaling(let s) = e {
          told = s
          return true
        }
        return false
      }, "the window hears its scale")
      check(told.map { $0.seq == sfirst.seq && $0.width == 200 && $0.height == 120 && $0.scale == 180 } == true,
            "its size in logical pixels and its scale, for its first configure")
      // Opened unplaced: in the middle of what the panels leave, not at the corner's pixels.
      let at = listedArea(ns, "scaled") ?? []
      let size = Int(screen?.width ?? 640), tall = Int(screen?.height ?? 480)
      check(at.count == 4 && at[2] == 300 && at[3] == 180, "the list has it 300 by 180")
      // The frame-rate meter (D211): asked for by the window's title, counted in `status`, refused for a window that
      // isn't there, and taken away.
      check((try? scaleCtl.writeText("meter on scaled\n")) != nil && holds(ns.readText("/svc/windows/status") ?? "", "\nmeters 1\n"),
            "ctl meter shows a window's meter by its title, and status counts it")
      check((try? scaleCtl.writeText("meter on nowhere\n")) == nil && (try? scaleCtl.writeText("meter maybe scaled\n")) == nil,
            "a meter for a window that isn't there, or neither on nor off, is refused")
      check((try? scaleCtl.writeText("meter off scaled\n")) != nil && holds(ns.readText("/svc/windows/status") ?? "", "\nmeters 0\n"),
            "and ctl meter off takes it away")
      if at.count == 4 {
        let step = 24 * 3 / 2 + 8
        check(abs(at[0] + at[2] / 2 - size / 2) <= 5 * step && abs(at[1] + at[3] / 2 - tall / 2) <= 5 * step,
              "it opened about the middle of the screen, not at a corner")
      }
      check((try? scaledWindow.place(x: 100, y: 100)) != nil, "it places itself")
      let whole = RadharcIPC.Area(x: 0, y: 0, width: 300, height: 180)
      check((try? scaledWindow.present(seq: sfirst.seq, width: 300, height: 180,
                                       layers: [RadharcIPC.Layer(image: 0, color: 0x00AA_4422, area: whole)], damage: [],
                                       acquire: 0, number: 1)) != nil, "it presents its 300 by 180")
      check(waitFor(&scaledWindow, seconds: 10) { e in
        if case .frame(let f) = e, f.presented == 1 { return true }
        return false
      }, "a frame for its present")
      var drawn = false
      for _ in 0..<250 where !drawn {
        drawn = pixel(ns, 100, 100, is: "aa4422") && pixel(ns, 399, 279, is: "aa4422")
        if !drawn { sleep(until: Clock.monotonic() + 20_000_000) }
      }
      check(drawn, "its content is on the screen at 100, 100 to 399, 279")
      // The frame, at the scale: the border is 5 logical pixels, 8 device pixels (the hairline's 1.5 rounded to a whole
      // pixel each, the outline 2), and the outermost pixel at the right and the bottom is the theme's outline.
      let outline = hex6(theme.color("outline") & 0xFF_FFFF)
      // The content can be on the screen a pass before its frame is: wait for the frame's outer pixel, as for the content.
      var framed = false
      for _ in 0..<250 where !framed {
        framed = pixel(ns, 400 + 7, 150, is: outline)
        if !framed { sleep(until: Clock.monotonic() + 20_000_000) }
      }
      check(pixel(ns, 400 + 7, 150, is: outline) && pixel(ns, 400 + 6, 150, is: outline),
            "the right border's outline is 2 pixels at its outer edge, 8 pixels from the content")
      check(!pixel(ns, 400, 150, is: "aa4422") && !pixel(ns, 400 + 7, 150, is: "aa4422"), "the border is the frame's")
      check(pixel(ns, 200, 280 + 7, is: outline), "the bottom border's outer pixel is the outline, 8 pixels down")
      check(!pixel(ns, 99, 150, is: "aa4422") && !pixel(ns, 100 - 8, 150, is: "aa4422"), "the left border is the frame's")
      // The tab, a title's height above the border: not the desk, and above it, the desk.
      check(!pixel(ns, 110, 100 - 8 - 20, is: "3f5868"), "the tab is above the border")
      check(pixel(ns, 110, 20, is: "3f5868"), "and the desk well above the tab")
      check((try? scaleCtl.writeText("scale auto\n")) != nil, "ctl gives the scale back to the output")
      check(holds(ns.readText("/svc/windows/status") ?? "", "\nscale auto\n"), "status says it is automatic")
      _ = consume scaleCtl
      withExtendedLifetime(sinput) {}
      _ = consume sbell
      _ = consume scaledWindow
    }
    // The window and its connection live to here: a value's life ends at
    // its last use, and the window with its channel.
    withExtendedLifetime(pixels) {}
    withExtendedLifetime(pixels2) {}
    withExtendedLifetime(ringMapping) {}
    _ = consume doorbell
    _ = consume window
    _ = consume compositor
    print("desktop-test: \(checks - failures) of \(checks) checks passed")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
