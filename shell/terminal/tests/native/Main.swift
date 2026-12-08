// SPDX-License-Identifier: BSD-3-Clause

// terminal-test (boot-terminal): rc in a terminal window, typed into through QEMU's keys
// (qemu.sh's `qemu: sendkey`), and the window's files, at /mnt/wsys:
// - winid, and the window's text: rc's prompt, `echo hi` and its output;
// - wdir after a `cd`, which rc writes at its prompt;
// - label, the window's title in Radharc's list;
// - Delete interrupting `sleep 100`; Escape holding a line until released;
// - wctl: its state, `move` and `resize` seen in it and in Radharc's list;
// - kbd: while open, the keys as messages, and none in the text;
// - terminal's wctl's `new`: a second window running a command in a
//   directory, gone when the command ends; `current` back to the first;
// - V5's exit budgets in each shipped theme (D123): a key typed in rc's
//   window until terminal's present (terminal.key_draw) and until it is shown
//   (terminal.key_glass), from Radharc's status; and minimal started cold
//   through the launcher until its first frame is shown (desktop.cold_start);
// - D124's: terminal's own file, linked against the shared libraries
//   (t1.app_size), and what the tier 1 programs running here (terminal, its
//   rc and this test) hold together, from /proc (desktop.shared_rss);
// - D129's: compose-cpu (radharc(4)), started once the others are done,
//   composing a 1080p scene on the CPU and passing (ui.compose_cpu.1080p);
// - `exit`: rc ends and its window goes.

import Node
import Sys
import VX
import VectraOSLibc

/// Keys, as QEMU's sendkey names them: a word's letters, `spc` between.
func type(_ text: String) {
  var keys: [String] = []
  for c in text {
    switch c {
    case " ": keys.append("spc")
    case "/": keys.append("slash")
    case "-": keys.append("minus")
    case ";": keys.append("semicolon")
    case ">": keys.append("shift-dot")
    case "\n": keys.append("ret")
    default: keys.append(String(c))
    }
  }
  print("qemu: sendkey " + keys.joined(separator: " "))
}

/// Radharc's status line starting `word `, its words after it.
func status(_ ns: Namespace, _ word: String) -> [Substring] {
  let text = ns.readText("/svc/windows/status") ?? ""
  guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix(word + " ") }) else { return [] }
  return line.split(separator: " ").dropFirst(word.split(separator: " ").count).map { $0 }
}

/// A number among `words` after `after`.
func number(_ words: [Substring], after: String) -> Int64? {
  guard let i = words.firstIndex(where: { $0 == after }), i + 1 < words.count else { return nil }
  return Int64(words[i + 1])
}

/// The exit's budgets in the theme in force, `theme`: ten keys in window
/// 1, each until drawn and shown; then minimal, cold, until its first
/// frame is shown.
func budgets(_ ns: Namespace, theme: String) {
  var draws: [Int64] = [], frames: [Int64] = []
  for k in 0..<10 {
    let timed = number(status(ns, "key draw"), after: "timed") ?? 0
    print("qemu: sendkey " + (k % 2 == 0 ? "x" : "backspace"))
    guard within(5, { (number(status(ns, "key draw"), after: "timed") ?? 0) > timed }) else { continue }
    let w = status(ns, "key draw")
    if let d = w.first.flatMap({ Int64($0) }) { draws.append(d * 1000) }
    if let f = number(w, after: "shown") { frames.append(f) }
  }
  check(draws.count == 10, "\(theme): ten keys drawn and timed")
  if let worst = draws.max(), let glass = frames.max() {
    let median = draws.sorted()[draws.count / 2]
    print("terminal-test: budget name=terminal.key_draw.\(theme) value=\(median) unit=ns limit=1000000")
    print("terminal-test: budget name=terminal.key_draw_max.\(theme) value=\(worst) unit=ns")
    print("terminal-test: budget name=terminal.key_glass.\(theme) value=\(glass) unit=frames limit=2")
  }
  let t0 = Clock.monotonic()
  check(ns.writeText("/svc/launcher/ctl", "start minimal\n"), "\(theme): the launcher starts minimal")
  var shownAt: Int64?
  check(within(10) {
    let w = status(ns, "first frame")
    if w.count >= 3, w[2] == "minimal", let at = Int64(w[1]), at > t0 { shownAt = at }
    return shownAt != nil
  }, "\(theme): minimal's first frame is shown")
  if let at = shownAt {
    print("terminal-test: budget name=desktop.cold_start.\(theme) value=\(at - t0) unit=ns limit=50000000")
  }
}

/// D124's budgets: terminal's file, which carries only its own code, and the
/// memory the tier 1 programs here hold together, each process's own and
/// its share of what it shares (proc(4)'s status: after the name's, the
/// user's and the state's columns, the seventh number, in KiB). Names are
/// compared as bytes (String's == normalizes).
func sharing(_ ns: Namespace) {
  if let terminal = try? ns.memory("/bin/terminal", executable: false) {
    print("terminal-test: budget name=t1.app_size value=\(terminal.size) unit=bytes limit=1048576")
  }
  let tier1 = [Array("terminal".utf8), Array("rc".utf8), Array("terminal-test".utf8)]
  var kib = 0
  var counted = 0
  for p in (try? ns.list("/proc")) ?? [] {
    guard let status = ns.readText("/proc/" + p.name + "/status") else { continue }
    let bytes = Array(status.utf8)
    let name = Array(bytes.prefix { $0 != 0x20 })
    guard tier1.contains(name), bytes.count > 65 else { continue }
    let numbers = String(decoding: bytes[65...], as: UTF8.self).split(separator: " ")
    guard numbers.count > 6, let k = Int(numbers[6]) else { continue }
    kib += k
    counted += 1
  }
  check(counted >= 3, "/proc lists terminal, its rc and this test (\(counted))")
  print("terminal-test: budget name=desktop.shared_rss value=\(kib * 1024) unit=bytes")
}

/// Whether a process called `name` is in /proc (its status's first word; compared as bytes).
func running(_ ns: Namespace, _ name: String) -> Bool {
  let want = Array(name.utf8)
  for p in (try? ns.list("/proc")) ?? [] {
    guard let status = ns.readText("/proc/" + p.name + "/status") else { continue }
    if Array(Array(status.utf8).prefix { $0 != 0x20 }) == want { return true }
  }
  return false
}

/// The six fields of a wctl read: four numbers, the focus, the visibility.
func wctl(_ ns: Namespace, _ w: Int) -> [Substring] {
  guard var f = try? ns.open("/mnt/wsys/wsys/\(w)/wctl"), let b = try? f.read(offset: 0, max: 128) else { return [] }
  return String(decoding: b, as: UTF8.self).split(separator: " ")
}

@main struct TerminalTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("terminal-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let w1 = "/mnt/wsys/wsys/1"
    check(within(30) { ns.readText(w1 + "/winid") == "          1 " }, "terminal's first window, winid 1")
    func text() -> String { ns.readText(w1 + "/text") ?? "" }
    /// A check on the window's text, which a failure shows the end of.
    func checkText(_ ok: Bool, _ what: String) {
      check(ok, what)
      if !ok { note("terminal-test: the text ends: \(String(text().suffix(60)).debugDescription)") }
    }
    check(within(20) { text().hasSuffix("% ") }, "rc prompts in it")
    let state = wctl(ns, 1)
    check(state.count == 6 && state[4] == "current" && state[5] == "visible", "wctl: \(state.joined(separator: " "))")

    type("echo hi\n")
    check(within(10) { text().hasSuffix("% echo hi\nhi\n% ") }, "what's typed goes to rc, and its output comes back")
    type("cd /lib\n")
    check(within(10) { ns.readText(w1 + "/wdir") == "/lib" }, "rc tells wdir its directory")

    // The clipboard, through the window's /dev/snarf, read on rc's line.
    type("echo snarfed >/dev/snarf\n")
    type("cat /dev/snarf\n")
    check(within(10) { text().hasSuffix("% cat /dev/snarf\nsnarfed\n% ") }, "rc writes /dev/snarf and reads it back")

    // Its /bin holds the commands a person types (programs with a page in
    // the manual's section 1), not the system's drivers, services and tests.
    type("ls /bin\n")
    check(within(10) { text().hasSuffix("\n% ") && text().contains("\n/bin/sleep\n") }, "rc's /bin lists its commands")
    let bin = text()
    checkText(bin.contains("\n/bin/rc\n") && bin.contains("\n/bin/ls\n") && bin.contains("\n/bin/plumb\n"), "rc's /bin has rc, ls and plumb")
    for hidden in ["virtio-blk", "virtio-gpu", "xhci", "devmgr", "sys-test", "trace-test", "warmboot-test"] {
      checkText(!bin.contains("\n/bin/" + hidden + "\n"), "rc's /bin has no \(hidden)")
    }

    check(ns.writeText(w1 + "/label", "terminal test"), "label is written")
    check(within(5) { (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").contains { $0.hasSuffix(" terminal test") } },
          "and is the window's title")

    type("sleep 100\n")
    check(within(20) { running(ns, "sleep") }, "rc runs sleep")
    print("qemu: sendkey delete")
    checkText(within(5) { text().hasSuffix("sleep 100\n% ") }, "Delete interrupts sleep")

    print("qemu: sendkey esc")
    type("echo held\n")
    _ = within(10) { text().hasSuffix("% echo held\n") }
    sleep(until: Clock.monotonic() + 500_000_000)
    checkText(text().hasSuffix("% echo held\n"), "Escape holds the line")
    print("qemu: sendkey esc")
    check(within(5) { text().hasSuffix("% echo held\nheld\n% ") }, "and Escape again sends it")

    check(ns.writeText(w1 + "/wctl", "move -minx 100 -miny 80"), "wctl takes move")
    check(within(5) {
      let s = wctl(ns, 1)
      return s.count == 6 && s[0] == "100" && s[1] == "80"
    }, "the window moves")
    check((ns.readText("/svc/windows/list") ?? "").split(separator: "\n").contains { $0.contains(" 100 80 ") },
          "in Radharc's list too")
    check(ns.writeText(w1 + "/wctl", "resize -dx 500 -dy 300"), "wctl takes resize")
    check(within(5) {
      let s = wctl(ns, 1).compactMap { Int($0) }
      return s.count == 4 && s[2] - s[0] == 500 && s[3] - s[1] == 300
    }, "the window takes the size")
    check(!ns.writeText(w1 + "/wctl", "bottom"), "wctl refuses bottom")

    // kbd: the keys as messages, none in the text.
    if var kbd = try? ns.open(w1 + "/kbd") {
      let before = text()
      print("qemu: sendkey a")
      var got: [UInt8] = []
      let end = Clock.monotonic() + 5_000_000_000
      while Clock.monotonic() < end && !got.split(separator: 0).contains(where: { $0 == Array("K".utf8)[...] }) {
        guard let b = try? kbd.read(offset: 0, max: 256) else { break }
        got += b
      }
      let messages = got.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
      check(messages.contains("ka") && messages.contains("ca") && messages.contains("K"), "kbd: \(messages)")
      sleep(until: Clock.monotonic() + 300_000_000)
      check(text() == before, "and the text has none of it")
      _ = consume kbd
    } else {
      check(false, "kbd opens")
    }

    // A second window from terminal's wctl.
    check(ns.writeText("/mnt/wsys/wctl", "new -cd /bin -dx 400 -dy 200 pwd; sleep 2"), "terminal's wctl takes new")
    var second: String? = nil
    check(within(10) {
      second = ns.readText("/mnt/wsys/wsys/2/text") ?? second
      return second == "/bin\n"
    }, "its command runs in its directory")
    if second != "/bin\n" { note("terminal-test: its text: \(second.debugDescription)") }
    check(within(10) { ns.readText("/mnt/wsys/wsys/2/winid") == nil }, "and its window goes when it ends")
    check(ns.writeText(w1 + "/wctl", "current"), "wctl takes current")
    check(within(5) { wctl(ns, 1).count == 6 && wctl(ns, 1)[4] == "current" }, "the first window has the focus again")

    // V5's exit budgets, in each shipped theme.
    for theme in ["platinum-indigo", "neon-tab"] {
      check(ns.writeText("/svc/windows/theme/ctl", "load \(theme)\n"), "the theme \(theme) loads")
      check(ns.writeText(w1 + "/wctl", "current"), "\(theme): window 1 is current")
      sleep(until: Clock.monotonic() + 500_000_000)
      budgets(ns, theme: theme)
      // minimal draws its frames and quits.
      check(within(10) { !(ns.readText("/svc/launcher/status") ?? "").contains("minimal running") },
            "\(theme): minimal quits")
    }
    check(ns.writeText(w1 + "/wctl", "current"), "window 1 is current again")
    sharing(ns)
    // D129's: Radharc's CPU renderer, timed by compose-cpu alone, once this
    // test's own timings are done.
    check(ns.writeText("/svc/launcher/ctl", "start compose-cpu\n"), "the launcher starts compose-cpu")
    var composed = ""
    check(within(60) {
      let all = (ns.readText("/svc/launcher/status") ?? "").split(whereSeparator: \.isNewline)
      composed = all.first { $0.hasPrefix("compose-cpu ") }.map(String.init) ?? composed
      return composed.hasPrefix("compose-cpu exited")
    }, "compose-cpu ends")
    check(composed.hasPrefix("compose-cpu exited 0"), "compose-cpu passes (\(composed))")
    sleep(until: Clock.monotonic() + 300_000_000)

    type("exit\n")
    check(within(10) { ns.readText(w1 + "/winid") == nil }, "exit ends rc, and its window goes")
    check(!(ns.readText("/svc/windows/list") ?? "").contains(" terminal test"), "from Radharc's list too")
    Process.exit(code: finish())
  }
}
