// SPDX-License-Identifier: BSD-3-Clause

// bin/drive (drive(1)): runs a script of a user's input against the
// desktop and says what each step cost. The pointer goes to the mouse
// service's mousein as absolute records (`A x y buttons`) and keys to
// kbdfs's kbin as HID usages, where xhci's and virtio-input's go, so
// everything above them sees a hand's input. `settle` waits until Radharc
// composes no frame for a while and prints the time from the last input
// to the last frame, the frames composed, and the processes that used
// CPU meanwhile (/proc); `waitfor` waits for a window's title in
// Radharc's list. Script(lib) parses the lines.

import IPC
import Node
import Radharc
import Sys

/// Radharc's `frames` count, from its status.
func frames(_ ns: Namespace) -> Int? {
  for line in lines(ns.readText("/svc/windows/status") ?? "") {
    let w = words(line)
    if w.count == 2, same(w[0], "frames") { return Int(w[1]) }
  }
  return nil
}

/// Whether a window titled `title` is in Radharc's list (`id x y w h
/// focused title`).
func showing(_ ns: Namespace, _ title: String) -> Bool {
  lines(ns.readText("/svc/windows/list") ?? "").contains { line in
    let w = words(line)
    return w.count >= 7 && same(w[6...].joined(separator: " "), title)
  }
}

func lines(_ text: String) -> [String] { text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) } }

/// Each process's name and CPU milliseconds (user and system), by pid,
/// from /proc's `status` lines (proc(4): name, user and state padded to
/// 27, 27 and 11 columns, then numbers of 11).
func cpuTimes(_ ns: Namespace) -> [(pid: String, name: String, ms: Int)] {
  var out: [(pid: String, name: String, ms: Int)] = []
  for e in (try? ns.list("/proc")) ?? [] {
    guard e.name.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let line = ns.readText("/proc/\(e.name)/status") else {
      continue
    }
    let b = Array(line.utf8)
    guard b.count >= 87 else { continue }
    func number(_ at: Int) -> Int { Int(String(decoding: b[at..<at + 11], as: UTF8.self).utf8.split(separator: 0x20).first.map { String(decoding: $0, as: UTF8.self) } ?? "") ?? 0 }
    let name = String(decoding: b[0..<27], as: UTF8.self).utf8.split(separator: 0x20).first.map { String(decoding: $0, as: UTF8.self) } ?? "?"
    out.append((e.name, name, number(65) + number(76)))
  }
  return out
}

/// What used CPU between two snapshots, the most first.
func spent(_ before: [(pid: String, name: String, ms: Int)], _ after: [(pid: String, name: String, ms: Int)]) -> String {
  var used: [(name: String, ms: Int)] = []
  // (Not drive's own, nor proc's, which serves its reads of /proc.)
  for a in after where !same(a.name, "drive") && !same(a.name, "proc") {
    let was = before.first { same($0.pid, a.pid) }?.ms ?? 0
    if a.ms > was { used.append((a.name, a.ms - was)) }
  }
  used.sort { $0.ms > $1.ms }
  let top = used.prefix(4).map { "\($0.name) \($0.ms) ms" }
  return top.isEmpty ? "no CPU" : "cpu " + top.joined(separator: ", ")
}

/// A mapping in a class, to keep in an array.
final class MapBox {
  let map: Mapping
  init(_ map: consuming Mapping) { self.map = map }
}

/// The screen as Radharc's `capture` gives it (D210), each output's last presented image, side by side, written to `path`
/// as a PNG. Nil, or what went wrong.
func shot(_ ns: Namespace, _ path: String) -> (done: String?, fault: String?) {
  guard let channel = try? ns.connect("/svc/windows/capture") else {
    return (nil, "no /svc/windows/capture (the grant is `grant windows capture`, in the namespace's manifest)")
  }
  var client = RadharcIPC.CaptureClient(channel: channel)
  guard let outputs = try? client.outputs() else { return (nil, "capture doesn't answer") }
  guard !outputs.isEmpty else { return (nil, "the screen has no output to capture") }
  var maps: [(x: Int, width: Int, height: Int, stride: Int, map: MapBox)] = []
  var serial: UInt64 = 0
  for o in outputs {
    let f: RadharcIPC.CaptureFrame
    do throws(IPCError<RadharcIPC.CaptureError>) { f = try client.frame(output: o.index) } catch {
      guard case .remote(let why) = error else { return (nil, "capture doesn't answer") }
      switch why {
      case .secure: return (nil, "a trusted surface is up: no frame")
      case .nothing: return (nil, "output \(o.index) has presented nothing yet")
      case .busy: return (nil, "this channel has taken all the frames it may")
      case .denied: return (nil, "the grant was revoked")
      case .invalid: return (nil, "output \(o.index) gave no frame")
      }
    }
    let bytes = (Int(f.stride) * Int(f.height) + 4095) & ~4095
    guard let m = try? VMO.map(f.image, length: bytes, writable: false) else { return (nil, "can't map output \(o.index)'s frame") }
    maps.append((Int(o.x), Int(f.width), Int(f.height), Int(f.stride), MapBox(m)))
    serial = max(serial, f.serial)
  }
  let width = maps.map { $0.x + $0.width }.max() ?? 0, height = maps.map { $0.height }.max() ?? 0
  let png = Png.encode(width: width, height: height) { y, line in
    for i in 0..<line.count { line[i] = 0 }
    for m in maps where y < m.height {
      for px in 0..<m.width {
        let w = unsafe m.map.map.address.load(fromByteOffset: y * m.stride + px * 4, as: UInt32.self)
        let at = (m.x + px) * 3
        line[at] = UInt8((w >> 16) & 0xFF)
        line[at + 1] = UInt8((w >> 8) & 0xFF)
        line[at + 2] = UInt8(w & 0xFF)
      }
    }
  }
  var node: NodeIPC.NodeClient
  do throws(NamespaceError) {
    if (try? ns.open(path)) != nil {
      try ns.wstat(path, NodeIPC.Wstat(size: 0))
      node = try ns.open(path)
    } else {
      node = try ns.create(path, kind: .file)
    }
  } catch { return (nil, "can't create \(path)") }
  var file = NodeFile(node)
  var at = 0
  do throws(NodeIPC.NodeClient.Failure) {
    while at < png.count {
      let n = min(NodeFile.preferredIO, png.count - at)
      try file.write(offset: UInt64(at), Array(png[at..<at + n]))
      at += n
    }
    try file.finish()
  } catch { return (nil, "can't write \(path)") }
  return ("\(path), \(width)x\(height), frame \(serial)", nil)
}

@main struct Drive {
  static func main() {
    let start = Startup.current
    let args = Array(start.args.dropFirst())
    guard args.count == 1 else { Process.fail("usage: drive SCRIPT") }
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    guard let text = ns.readText(args[0]) else { Process.fail("can't read \(args[0])") }
    var steps: [(line: String, step: Step)] = []
    for (i, line) in lines(text).enumerated() {
      do throws(ScriptError) {
        if let s = try Step.parse(line) { steps.append((line, s)) }
      } catch {
        Process.fail("\(args[0]):\(i + 1): \(error.text)")
      }
    }
    guard var mouse = try? ns.open("/svc/mouse/mousein") else { Process.fail("no /svc/mouse/mousein (its namespace's `use mouse`)") }
    guard var keys = try? ns.open("/svc/kbdfs/kbin") else { Process.fail("no /svc/kbdfs/kbin (its namespace's `use kbdfs`)") }

    var x: Int32 = 0, y: Int32 = 0, buttons: Int32 = 0
    var lastInput = Clock.monotonic()
    var before = cpuTimes(ns)
    // The step being measured: from its first input (Radharc's frames read
    // just before it), sampled through its own pauses, so a frame that
    // comes before its last input (a key's release) still counts.
    var measuring: Settling?
    func begin() {
      guard measuring == nil else { return }
      let f = frames(ns) ?? 0
      measuring = Settling(start: Clock.monotonic(), frames: f)
    }
    func pointer() {
      begin()
      _ = try? mouse.writeText("A \(x) \(y) \(buttons)\n")
      lastInput = Clock.monotonic()
    }
    func key(_ usage: UInt8, _ down: Bool) {
      begin()
      _ = try? keys.write(offset: 0, [usage, down ? 1 : 0])
      lastInput = Clock.monotonic()
    }
    func pause(_ ms: Int) {
      let until = Clock.monotonic() + Int64(ms) * 1_000_000
      while true {
        let now = Clock.monotonic()
        guard now < until else { return }
        if var s = measuring, let f = frames(ns) {
          _ = s.sample(now: now, frames: f, quiet: Int64.max)
          measuring = s
        }
        Sys.sleep(until: min(until, Clock.monotonic() + 5_000_000))
      }
    }
    let began = Clock.monotonic()

    for (line, step) in steps {
      switch step {
      case .move(let px, let py):
        (x, y) = (px, py)
        pointer()
      case .press(let b):
        buttons |= b.rawValue
        pointer()
      case .release(let b):
        buttons &= ~b.rawValue
        pointer()
      case .click(let b, let px, let py):
        if let px, let py {
          (x, y) = (px, py)
          pointer()
          pause(30)
        }
        buttons |= b.rawValue
        pointer()
        pause(60)
        buttons &= ~b.rawValue
        pointer()
      case .keys(let chords):
        for chord in chords {
          for u in chord { key(u, true) }
          pause(30)
          for u in chord.reversed() { key(u, false) }
          pause(30)
        }
      case .type(let chars):
        for c in chars {
          if c.shift { key(0xE1, true) }
          key(c.usage, true)
          pause(20)
          key(c.usage, false)
          if c.shift { key(0xE1, false) }
          pause(20)
        }
      case .wait(let ms):
        pause(ms)
      case .settle(let quiet, let limit):
        guard let f0 = frames(ns) else { Process.fail("no /svc/windows/status (its namespace's `use windows`)") }
        var s = measuring ?? Settling(start: lastInput, frames: f0)
        measuring = nil
        let until = s.start + Int64(limit) * 1_000_000
        var settled = false
        while Clock.monotonic() < until {
          if s.sample(now: Clock.monotonic(), frames: frames(ns) ?? s.frames, quiet: Int64(quiet) * 1_000_000) {
            settled = true
            break
          }
          pause(10)
        }
        let after = cpuTimes(ns)
        print("drive: \(line): \(s.answered / 1_000_000) ms to the first frame, \(s.busy / 1_000_000) ms to the last, \(s.composed) frames"
          + (settled ? "" : ", not settled in \(limit) ms") + "; \(spent(before, after))")
        before = after
      case .waitFor(let title, let limit):
        let from = measuring?.start ?? lastInput
        measuring = nil
        let until = Clock.monotonic() + Int64(limit) * 1_000_000
        while !showing(ns, title) && Clock.monotonic() < until { pause(10) }
        let found = showing(ns, title)
        print("drive: \(line): " + (found ? "\((Clock.monotonic() - from) / 1_000_000) ms" : "not in \(limit) ms"))
      case .waitGone(let title, let limit):
        let from = measuring?.start ?? lastInput
        measuring = nil
        let until = Clock.monotonic() + Int64(limit) * 1_000_000
        while showing(ns, title) && Clock.monotonic() < until { pause(10) }
        let gone = !showing(ns, title)
        print("drive: \(line): " + (gone ? "\((Clock.monotonic() - from) / 1_000_000) ms" : "still there after \(limit) ms"))
      case .mark(let label):
        print("drive: \(label)")
      case .shot(let path):
        let r = shot(ns, path)
        if let done = r.done { print("drive: \(line): \(done)") }
        else { Process.fail("drive: \(line): \(r.fault ?? "failed")") }
      case .keyDraw(let count, let named):
        // The theme the budgets are named for: the script's, else the one
        // Radharc says is in force.
        let theme = named ?? RadharcStatus.theme(ns.readText("/svc/windows/status") ?? "")
        // Each key until Radharc has timed it: x and backspace in turn,
        // so the window's text ends as it began.
        var micros: [Int64] = [], frames: [Int] = []
        for k in 0..<count {
          let before = RadharcStatus.keyDraw(ns.readText("/svc/windows/status") ?? "")?.timed ?? 0
          let usage: UInt8 = k % 2 == 0 ? 0x1B : 0x2A
          key(usage, true)
          pause(30)
          key(usage, false)
          let until = Clock.monotonic() + 5_000_000_000
          while Clock.monotonic() < until {
            if let d = RadharcStatus.keyDraw(ns.readText("/svc/windows/status") ?? ""), d.timed > before {
              micros.append(d.micros)
              frames.append(d.frames)
              break
            }
            pause(5)
          }
          pause(50)
        }
        measuring = nil
        guard let worst = micros.max(), let glass = frames.max() else {
          print("drive: \(line): no key was timed (is a window that draws keys focused?)")
          continue
        }
        let median = micros.sorted()[micros.count / 2]
        print("drive: \(line): \(micros.count) of \(count) keys timed, median \(median) us, most \(worst) us, "
          + "shown within \(glass) frames")
        print("drive: " + budgetLine("terminal.key_draw", theme: theme, value: median * 1000, unit: "ns", limit: 1_000_000))
        print("drive: " + budgetLine("terminal.key_draw_max", theme: theme, value: worst * 1000, unit: "ns", limit: nil))
        print("drive: " + budgetLine("terminal.key_glass", theme: theme, value: Int64(glass), unit: "frames", limit: 2))
      case .coldStart(let app, let named):
        let theme = named ?? RadharcStatus.theme(ns.readText("/svc/windows/status") ?? "")
        guard var ctl = try? ns.open("/svc/launcher/ctl") else { Process.fail("no /svc/launcher/ctl") }
        let t0 = Clock.monotonic()
        guard (try? ctl.writeText("start \(app)\n")) != nil else {
          print("drive: \(line): the launcher refused to start \(app)")
          continue
        }
        var shown: Int64?
        let until = t0 + 10_000_000_000
        while shown == nil && Clock.monotonic() < until {
          if let f = RadharcStatus.firstFrame(ns.readText("/svc/windows/status") ?? ""), f.at > t0,
            same(f.title, app)
          {
            shown = f.at
          }
          pause(5)
        }
        measuring = nil
        guard let shown else {
          print("drive: \(line): \(app)'s first frame not shown in 10 s")
          continue
        }
        print("drive: \(line): \((shown - t0) / 1000) us to its first frame shown")
        print("drive: " + budgetLine("desktop.cold_start", theme: theme, value: shown - t0, unit: "ns", limit: 50_000_000))
      case .modeSwitch(let count):
        // Super-Shift-T, chords' tile/space toggle, each until Radharc
        // has timed the switch; an even count leaves the mode as it was.
        var took: [Int] = []
        for _ in 0..<count {
          let before = RadharcStatus.modeSwitch(ns.readText("/svc/windows/status") ?? "")?.switches ?? 0
          for u in [UInt8(0xE3), 0xE1, 0x17] { key(u, true) }
          pause(30)
          for u in [UInt8(0x17), 0xE1, 0xE3] { key(u, false) }
          let until = Clock.monotonic() + 5_000_000_000
          while Clock.monotonic() < until {
            if let s = RadharcStatus.modeSwitch(ns.readText("/svc/windows/status") ?? ""), s.switches > before {
              took.append(s.frames)
              break
            }
            pause(5)
          }
          pause(500)
        }
        measuring = nil
        guard let most = took.max() else {
          print("drive: \(line): no switch was timed (does chords hold its shortcuts?)")
          continue
        }
        print("drive: \(line): \(took.count) of \(count) switches timed, frames \(took.map(String.init).joined(separator: " "))")
        print("drive: " + budgetLine("desktop.mode_switch", theme: nil, value: Int64(most), unit: "frames", limit: 2))
      }
    }
    print("drive: done, \(steps.count) steps in \((Clock.monotonic() - began) / 1_000_000) ms")
    _ = consume mouse
    _ = consume keys
  }
}
