// SPDX-License-Identifier: BSD-3-Clause

// deskbar-test (boot-deskbar): Deskbar on the desktop (D114). Its panel
// shows and gives Radharc the clock's place; the launcher lists an app
// (minimal, `app Minimal`) and starts it, and Deskbar lists it running
// until its window closes, though its manifest marks it a `test`, so the
// menu doesn't list it. The panel sits flush in the screen's top right
// corner, and its menu, opened by a click, is wholly left of it. With no input the desktop goes idle: Deskbar
// closes /proc/cpu and its loop doesn't wake at all; a key makes it active
// again, and the CPU gauge reads. minimal's manifest names an icon of bootfs's, which its row has. Gauges turned off in Settings close the
// CPU file.

import IPC
import Node
import Radharc
import Settings
import Sys
import VX
import VectraOSLibc

/// Deskbar's status lines.
func status(_ ns: Namespace) -> [String] {
  (ns.readText("/svc/deskbar/status") ?? "").split(separator: "\n").map(String.init)
}

func says(_ ns: Namespace, _ line: String) -> Bool { status(ns).contains(line) }

/// A status line's numbers after `word` (and any words between).
func numbers(_ ns: Namespace, _ word: String) -> [Int] {
  (status(ns).first { $0.hasPrefix(word + " ") } ?? "").split(separator: " ").compactMap { Int($0) }
}

func click(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  let p = (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").first { $0.hasPrefix("pointer ") }
    .map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } } ?? []
  guard p.count == 2 else { return false }
  print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
  guard within(10, { (ns.readText("/svc/windows/status") ?? "").contains("pointer \(x) \(y)\n") }) else { return false }
  print("qemu: mouse_button 1")
  sleep(until: Clock.monotonic() + 100_000_000)
  print("qemu: mouse_button 0")
  return true
}

func line(_ ns: Namespace, _ word: String) -> [String]? {
  status(ns).first { $0.hasPrefix(word + " ") }.map { $0.split(separator: " ").map(String.init) }
}

/// Radharc's popups, a line each (`popup <owner> <x> <y> <w> <h>`, bottom to top): the places of a menu's levels.
func popups(_ ns: Namespace) -> [[Int]] {
  (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").filter { $0.hasPrefix("popup ") }
    .map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } }
}

/// The composed pixel at (x, y), as Radharc's `pixel` reads it.
func composed(_ ns: Namespace, _ x: Int, _ y: Int) -> String? {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil else { return nil }
  return try? p.readText()
}

@main struct DeskbarTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("deskbar-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    check(within(60) { says(ns, "ready") && line(ns, "clock") != nil }, "Deskbar shows its panel and places its clock")
    if let c = line(ns, "clock"), c.count == 6 {
      check((Int(c[3]) ?? 0) > 0 && (Int(c[4]) ?? 0) > 0 && c[5] == "24", "the clock's place has a size, in 24 hours")
    }
    let radharc = { (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").map(String.init) }
    check(within(10) { radharc().contains { $0.hasPrefix("clocks 1 ") } }, "Radharc draws one clock")
    check((ns.readText("/svc/launcher/apps") ?? "") == "minimal\tMinimal\tstopped\ttest\t\t/lib/icons/guide.icon\n",
          "the launcher lists minimal as a test, stopped, with its icon file")
    check(within(10) { says(ns, "apps 1") }, "Deskbar reads the launcher's apps")
    check(says(ns, "menu 0"), "its menu doesn't list a test")
    // Flush in the corner.
    check(within(10) { numbers(ns, "panel").count == 4 && numbers(ns, "screen").count == 2 }, "Deskbar says where its panel is")
    let screen = numbers(ns, "screen")
    check(within(10) { numbers(ns, "panel").count == 4 && numbers(ns, "panel")[1] == 0 }, "the panel is at the screen's top")
    let panel = numbers(ns, "panel")
    if panel.count == 4 && screen.count == 2 {
      check(panel[0] + panel[2] == screen[0], "the panel is flush in the top right corner")
      // A click on its first row opens the menu: beside the panel, not over it.
      check(click(ns, panel[0] + 40, 12), "the pointer goes to the VectraOS row")
      check(within(10) { numbers(ns, "menu open").count == 4 }, "a click opens the menu")
      let m = numbers(ns, "menu open")
      if m.count == 4 { check(m[0] + m[2] <= panel[0] && m[2] > 0, "the menu is outside the panel's frame, at its left") }
      check(within(10) { popups(ns).count == 1 }, "the menu's first level is a popup of its own")
      print("qemu: sendkey esc")
      check(within(10) { numbers(ns, "menu open").isEmpty }, "Escape closes it")
      check(within(10) { popups(ns).isEmpty }, "and its popup goes")

      // A cascaded menu is a popup for each of its levels (D200), and its keys are Be's: Down four times selects Recent
      // documents, Right opens its submenu, Left closes it, Escape closes the rest.
      check(click(ns, panel[0] + 40, 12), "the pointer goes to the VectraOS row again")
      check(within(10) { numbers(ns, "menu open").count == 4 && popups(ns).count == 1 }, "a click opens the menu again")
      for _ in 0..<4 { print("qemu: sendkey down") }
      print("qemu: sendkey right")
      check(within(10) { popups(ns).count == 2 }, "Right opens the selected item's submenu in a popup of its own")
      let levels = popups(ns)
      if levels.count == 2, levels[0].count == 5, levels[1].count == 5 {
        let (a, b) = (levels[0], levels[1])
        // The submenu is further left, beside its parent, and no higher than its item; the ground above it, beside the
        // parent, is in neither popup, and is the desk, as it is a little further left.
        check(b[1] < a[1] && b[1] + b[3] > a[1] && b[2] > a[2] + 2, "the submenu is beside its parent, lower than its top")
        let gap = composed(ns, b[1] + b[3] / 2, a[2] + 1), desk = composed(ns, max(0, b[1] - 8), a[2] + 1)
        check(gap != nil && gap == desk, "the pixel between the levels is the desk, not the menu's chrome")
      } else {
        check(false, "the two popups have places")
      }
      print("qemu: sendkey left")
      check(within(10) { popups(ns).count == 1 }, "Left closes the submenu's popup, not the menu's")
      print("qemu: sendkey right")
      check(within(10) { popups(ns).count == 2 }, "Right opens it again")
      print("qemu: sendkey esc")
      check(within(10) { popups(ns).isEmpty && numbers(ns, "menu open").isEmpty }, "Escape closes every level and its popup")
    }

    // Nobody at the desktop: idle, and the CPU file closed.
    check(within(40) { says(ns, "desktop idle") && says(ns, "cpu closed") },
          "with no input the desktop goes idle and Deskbar closes /proc/cpu")

    // Someone comes: active, the CPU file open, its gauge read.
    print("qemu: sendkey shift")
    check(within(15) { says(ns, "desktop active") && says(ns, "cpu open") }, "a key makes the desktop active and opens /proc/cpu")
    check(within(15) { line(ns, "gauge Processor").map { $0.count == 3 && $0[2].hasSuffix("%") } ?? false },
          "the CPU gauge reads a percentage")
    check(status(ns).contains { $0.hasPrefix("gauge GPU ") } && status(ns).contains { $0.hasPrefix("gauge Memory ") }, "the GPU and Memory gauges are shown")

    // An app started: listed running while its window is open.
    if var ctl = try? ns.open("/svc/launcher/ctl") { _ = try? ctl.writeText("start minimal") }
    check(within(30) { says(ns, "running minimal 1") }, "minimal, started, is listed running with its window")
    check(says(ns, "icon minimal own"), "its row has the icon its manifest names, read from bootfs's lib/icons")
    check((ns.readText("/svc/launcher/apps") ?? "").hasPrefix("minimal\tMinimal\trunning\t"), "the launcher says it runs")
    let id = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n")
      .first { $0.hasSuffix(" minimal") }.flatMap { $0.split(separator: " ").first.flatMap { UInt32($0) } }
    // A menu goes with a press elsewhere, which Deskbar never hears of: it loses the focus. A press in the menu keeps it.
    let at = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").first { $0.hasSuffix(" minimal") }
      .map { $0.split(separator: " ").prefix(5).compactMap { Int($0) } } ?? []
    if at.count == 5, panel.count == 4 {
      check(click(ns, panel[0] + 40, 12) && within(10, { popups(ns).count == 1 }), "the menu opens with a window beside it")
      if let p = popups(ns).first, p.count == 5 {
        check(click(ns, p[1] + p[3] / 2, p[2] + p[4] * 45 / 100), "a press on a Recent item, in the menu's popup")
        sleep(until: Clock.monotonic() + 500_000_000)
        check(popups(ns).count == 2 && numbers(ns, "menu open").count == 4, "a press in the menu keeps it open, its submenu out")
      }
      check(click(ns, at[1] + at[3] / 2, at[2] + at[4] / 2), "a press in the other window")
      check(within(10) { popups(ns).isEmpty && numbers(ns, "menu open").isEmpty }, "a press elsewhere closes the menu")
    } else {
      check(false, "minimal's place")
    }
    if let id, let wch = try? ns.connect("/svc/windows/windows") {
      var windows = RadharcIPC.WindowsClient(channel: wch)
      _ = try? windows.close(id: id)
      check(within(20) { !status(ns).contains { $0.hasPrefix("running minimal") } }, "closed, it's gone from Deskbar")
    } else {
      check(false, "minimal's window in the list")
    }

    // The gauges off: the CPU file closed.
    check(Settings.set(Settings.gauges, .bool(false), ns), "Deskbar:Gauges set off")
    check(within(15) { says(ns, "gauges off") && says(ns, "cpu closed") && line(ns, "gauge Processor") == nil },
          "with the gauges off, Deskbar closes /proc/cpu and shows none")
    _ = Settings.set(Settings.gauges, .bool(true), ns)

    Process.exit(code: finish())
  }
}
