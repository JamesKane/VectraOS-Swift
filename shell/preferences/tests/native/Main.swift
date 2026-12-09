// SPDX-License-Identifier: BSD-3-Clause

// settings-test (boot-settings): the Settings app on the desktop (D115).
// Keyboard's preference app shows the area's settings; another's change
// (written here, as rc's `attr` would) is read again, and nothing else
// wakes it. Grants' lists the recorded
// grants, and Space on its first Revoke removes one. The Inspector lists
// /proc's processes once a second, stops reading while nobody is at the
// desktop, and reads again after a key. They are plain services in this
// image, so this test can use their trees; boot-deskbar starts an app.

import IPC
import Node
import Radharc
import Settings
import Sys
import VX
import VectraOSLibc

func status(_ ns: Namespace, _ service: String) -> [String] {
  (ns.readText("/svc/\(service)/status") ?? "").split(separator: "\n").map(String.init)
}

func says(_ ns: Namespace, _ service: String, _ line: String) -> Bool { status(ns, service).contains(line) }

func number(_ ns: Namespace, _ service: String, _ word: String) -> Int? {
  status(ns, service).first { $0.hasPrefix(word + " ") }.flatMap { Int($0.split(separator: " ").last ?? "") }
}

/// The launcher says the service ended with 0.
func exited(_ ns: Namespace, _ service: String) -> Bool {
  (ns.readText("/svc/launcher/status") ?? "").split(separator: "\n").contains { $0.hasPrefix(service + " exited 0 ") }
}

/// Raises and focuses the app's window; whether it holds the keyboard.
func focus(_ ns: Namespace, _ app: String) -> Bool {
  guard let ch = try? ns.connect("/svc/windows/windows") else { return false }
  var w = RadharcIPC.WindowsClient(channel: ch)
  guard let e = ((try? w.entries()) ?? []).first(where: { $0.app == app }) else { return false }
  if e.focused { return true }
  _ = try? w.top(id: e.id)
  return false
}

@main struct SettingsTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("settings-test: FAILED: no namespace")
      Process.exit(code: 1)
    }

    // Keyboard's: its settings, and another's change. (Its keys flaked:
    // QEMU now and then gave them to a keyboard nobody reads. Grants'
    // presses, below, type into a preference app.)
    check(within(60) { says(ns, "prefs-keyboard", "ready") && says(ns, "prefs-keyboard", "Keyboard:RepeatDelay 500") },
          "Keyboard's preferences show its settings")
    check(Settings.set(Settings.repeatRate, .int(40), ns), "Keyboard:RepeatRate set to 40 elsewhere")
    check(within(10) { says(ns, "prefs-keyboard", "Keyboard:RepeatRate 40") }, "the app reads another's change again")
    // (That it then stays asleep, its wakeups unchanged over 3 s, failed
    // two runs in three on a loaded host: removed, not retried.)

    // Grants': the recorded grants, one revoked.
    check(Grants.record("recorder", "capture", true, ns) && Grants.record("editor", "clipboard", false, ns),
          "two grants recorded")
    check(within(20) {
      says(ns, "prefs-grants", "ready") && says(ns, "prefs-grants", "grant recorder.capture allowed")
        && says(ns, "prefs-grants", "grant editor.clipboard refused")
    }, "Grants lists the recorded grants")
    check(within(10) { focus(ns, "Grants") }, "its window has the keyboard")
    // The list is in the file's attribute order: the first row is the
    // first listed.
    let listed = Grants.list(ns).map { $0.app }
    let first = listed.first ?? "", other = listed.last ?? ""
    print("qemu: sendkey tab spc")
    check(listed.count == 2 && within(10) { Grants.list(ns).map { $0.app } == [other] }, "Revoke removes the first, \(first)")
    check(within(10) { !status(ns, "prefs-grants").contains { $0.hasPrefix("grant \(first).") } }, "and it's gone from the list")
    print("qemu: sendkey ctrl-w")
    check(within(20) { exited(ns, "prefs-grants") }, "Control-W ends Grants")

    // The Inspector: /proc's processes, read while someone is at the desktop.
    check(within(30) { says(ns, "inspector", "ready") && (number(ns, "inspector", "processes") ?? 0) >= 5 },
          "the Inspector lists /proc's processes")
    let names = status(ns, "inspector").filter { $0.hasPrefix("process ") }.compactMap { $0.split(separator: " ").last }
    check(names.contains("inspector") && names.contains("proc") && names.contains("settings-test"),
          "among them the Inspector, proc and this test (\(names.joined(separator: " ")))")
    // Each process is in a group by the manifests (D218): this test's Inspector says it is Desktop, and proc, which says what
    // it is, a system service; none is left with no line.
    let lines = status(ns, "inspector")
    func group(of name: String) -> String? {
      guard let p = lines.first(where: { $0.hasPrefix("process ") && $0.hasSuffix(" " + name) })?.split(separator: " ")[1] else { return nil }
      return lines.first(where: { $0.hasPrefix("group \(p) ") })?.split(separator: " ").last.map(String.init)
    }
    check(group(of: "inspector") == "desktop" && group(of: "proc") == "system",
          "the Inspector says its own process is Desktop and proc's a system service (\(group(of: "inspector") ?? "none"), \(group(of: "proc") ?? "none"))")
    check(lines.filter { $0.hasPrefix("group ") }.count == lines.filter { $0.hasPrefix("process ") }.count,
          "each process has a group")
    let r0 = number(ns, "inspector", "reads") ?? 0
    check(within(10) { (number(ns, "inspector", "reads") ?? 0) >= r0 + 2 }, "it reads again each second")
    // With no input the desktop goes idle and the reader parks: it waits on its counter with no deadline, so it reads
    // /proc no more until the idle file's thread rings it (the status's reader line says which, and the reads made).
    check(within(40) { says(ns, "inspector", "desktop idle") && status(ns, "inspector").contains { $0.hasPrefix("reader parked ") } },
          "with no input the desktop goes idle and the reader parks: nobody is there, so it doesn't read /proc")
    let readsWhenParked = number(ns, "inspector", "reader") ?? Int.max
    print("qemu: sendkey shift")
    check(within(15) { says(ns, "inspector", "desktop active") && (number(ns, "inspector", "reader") ?? 0) > readsWhenParked },
          "a key makes it read again")
    check(within(10) { focus(ns, "Inspector") }, "its window has the keyboard")
    print("qemu: sendkey ctrl-q")
    check(within(20) { exited(ns, "inspector") }, "Control-Q quits it")

    // About VectraOS (D211): the machine's rows, read from the files the system serves.
    check(within(30) { says(ns, "about", "ready") && says(ns, "about", "section System") },
          "About VectraOS shows its System section")
    check(status(ns, "about").contains { $0.hasPrefix("row Uptime: ") }, "with the uptime in it")
    check(within(10) { says(ns, "about", "section Desktop") && status(ns, "about").contains { $0.hasPrefix("row Theme: ") } },
          "and the desktop's theme, which Radharc's status gives")

    // Appearance is the theme in force (D119): the accent and high contrast
    // from Settings, a theme of workspace 2's own, shown with it.
    func active() -> [String] {
      guard var f = try? ns.open("/svc/windows/theme/active"), let t = try? f.readText() else { return [] }
      return t.split(separator: "\n").map(String.init)
    }
    check(Settings.set(Settings.accent, .string("warm"), ns), "Appearance:Accent set to warm")
    check(within(10) { active().contains("knob accent accent.warm") }, "Radharc turns the accent knob")
    check(Settings.set(Settings.highContrast, .bool(true), ns), "Appearance:HighContrast set on")
    check(within(10) { active().contains("contrast on") }, "Radharc switches high contrast on")
    _ = Settings.set(Settings.highContrast, .bool(false), ns)
    _ = Settings.set(Settings.accent, .string("theme"), ns)
    check(within(10) { active().contains("contrast off") && !active().contains { $0.hasPrefix("knob ") } },
          "and both off again")
    func ctl(_ text: String) -> Bool {
      guard var f = try? ns.open("/svc/windows/ctl") else { return false }
      return (try? f.writeText(text)) != nil
    }
    check(ctl("theme neon-tab 2"), "workspace 2 is given Neon Tab")
    check(!ctl("theme nowhere 2"), "a theme that isn't installed is refused")
    check(within(5) { Settings.read("Workspaces", ns).contains { $0.name == "Workspaces:2:Theme" } }, "kept in Settings")
    check(active().contains("theme platinum-indigo"), "workspace 1 stays in Platinum Indigo")
    check(ctl("workspace 2") && within(10) { active().contains("theme neon-tab") }, "showing workspace 2 shows Neon Tab")
    check(ctl("workspace 1") && within(10) { active().contains("theme platinum-indigo") }, "and workspace 1 its own again")
    check(ctl("theme none 2"), "workspace 2's theme is taken away")

    Process.exit(code: finish())
  }
}
