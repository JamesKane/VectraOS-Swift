// SPDX-License-Identifier: BSD-3-Clause

// The Inspector (inspector(4)), hosted, over /proc's status lines as
// proc(4) gives them: the lines parsed, CPU shares between two readings,
// a row selected, and paused while nobody is at the desktop.
// VECTRAOS_INSPECTOR_SAMPLE=FILE draws it.

import Foundation
import GlyphAtlas
import InspectorApp
import Kit
import OpenType
import Testing
import TextLayout
import UICore

/// proc's status line (Proc.statusLine): name, user and state padded to
/// 27, 27 and 11, then nine numbers of 11.
func status(_ name: String, _ state: String, ms: UInt64, kib: UInt64) -> String {
  func left(_ t: String, _ w: Int) -> String { t + String(repeating: " ", count: max(0, w - t.count)) }
  func right(_ n: UInt64) -> String { let t = "\(n)"; return String(repeating: " ", count: max(0, 11 - t.count)) + t }
  return left(name, 27) + " " + left("none", 27) + " " + left(state, 11)
    + [ms, 0, 0, 0, 0, 0, kib, 0, 0].map { " " + right($0) }.joined() + "\n"
}

func reading(consoleMs: UInt64) -> [ProcLine] {
  [ProcLine.parse(pid: 1068, status("console", "Running", ms: consoleMs, kib: 1400)),
   ProcLine.parse(pid: 1148, status("devmgr", "Running", ms: 90, kib: 2400)),
   ProcLine.parse(pid: 1031, status("a name past its twenty-seven columns", "New", ms: 0, kib: 3))].compactMap { $0 }
}

let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().path

func shipped(_ name: String) throws -> Theme {
  try Theme.resolve(ThemeStack(theme: name, variant: nil)) { n in
    (try? Data(contentsOf: URL(filePath: "\(repository)/ui/theme/themes/\(n)"))).map { [UInt8]($0) }
  }
}

func fonts() throws -> Fonts {
  var f = Fonts()
  for (path, role, weight) in [("barlow-condensed/BarlowCondensed-Medium.ttf", FontRole.ui, 500),
                               ("ibm-plex-sans/IBMPlexSans-Regular.ttf", .body, 400),
                               ("ibm-plex-mono/IBMPlexMono-Regular.ttf", .mono, 400)] {
    let data = try #require(try? Data(contentsOf: URL(filePath: "\(repository)/data/fonts/\(path)")))
    f.add(try Font([UInt8](data)), role: role, weight: weight)
  }
  return f
}

@Test func procsStatusLinesAreRead() {
  let p = reading(consoleMs: 52)
  #expect(p.count == 3)
  #expect(p[0] == ProcLine(pid: 1068, name: "console", state: "Running", milliseconds: 52, kib: 1400))
  #expect(p[2].name == "a name past its twenty-seven columns" && p[2].state == "New")
  #expect(ProcLine.parse(pid: 1, "console Running 1 2\n") == nil)
}

@MainActor @Test func cpuSharesComeFromTwoReadings() {
  let a = Inspector()
  a.update(reading(consoleMs: 52), at: 1_000_000_000)
  #expect(a.cells(a.processes.first { $0.pid == 1068 }!) == ["console", "Running", "—", "1.4 MiB", "1068"])
  // A second later, the console has had 250 ms more.
  a.update(reading(consoleMs: 302), at: 2_000_000_000)
  #expect(a.cpuShare[1068] == 0.25 && a.cpuShare[1148] == 0)
  #expect(a.cells(a.processes.first { $0.pid == 1068 }!)[2] == "25%")
  #expect(a.processes.map { $0.pid } == [1031, 1068, 1148])
  #expect(a.counts == "3 processes · 3.7 MiB")
}

@MainActor @Test func aRowIsSelectedAndAGoneOneIsNot() throws {
  let a = Inspector()
  a.update(reading(consoleMs: 52), at: 1)
  let r = Runner(app: a, painter: Painter(theme: try shipped("neon-tab"), fonts: try fonts(), scale: 2,
                                          cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                 width: 640, height: 420)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.role == .cell && $0.label == "devmgr" })
  #expect(r.ui.access.contains { $0.label == "Updates every second" })
  let row = try #require(r.ui.access.first { $0.role == .cell && $0.label == "devmgr" })
  let at = (row.x + row.width / 2, row.y + row.height / 2)
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, down: true, pressed: true))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, released: true))
  #expect(a.selected == 1148)
  a.update(reading(consoleMs: 60).filter { $0.pid != 1148 }, at: 2)
  #expect(a.selected == nil)
  a.paused = true
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label == "Paused while no one is at the desktop" })
  guard let path = ProcessInfo.processInfo.environment["VECTRAOS_INSPECTOR_SAMPLE"] else { return }
  var canvas = Canvas(width: 1280, height: 840, color: 0x0A0A12)
  r.ui.painter.render(into: &canvas)
  var ppm = Array("P6\n\(canvas.width) \(canvas.height)\n255\n".utf8)
  for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
  try Data(ppm).write(to: URL(filePath: path))
}

@MainActor @Test func theListSortsByAColumnAndNarrowsBySearch() {
  let a = Inspector()
  a.update(reading(consoleMs: 52), at: 1_000_000_000)
  a.update(reading(consoleMs: 302), at: 2_000_000_000)
  // To begin: by pid.
  #expect(a.visible.map { $0.pid } == [1031, 1068, 1148])
  // Name: ascending, then the other way on a second click on the column.
  a.sort(by: 0)
  #expect(a.visible.map { $0.pid } == [1031, 1068, 1148] && a.sortColumn == 0 && !a.sortDescending)
  a.sort(by: 0)
  #expect(a.visible.map { $0.pid } == [1148, 1068, 1031] && a.sortDescending)
  // A numbers' column begins with the biggest: CPU (console 25%, devmgr 0, the third 0), Memory.
  a.sort(by: 2)
  #expect(a.visible.map { $0.pid } == [1068, 1031, 1148] && a.sortDescending, "ties go by pid")
  a.sort(by: 3)
  #expect(a.visible.map { $0.pid } == [1148, 1068, 1031])
  a.sort(by: 3)
  #expect(a.visible.map { $0.pid } == [1031, 1068, 1148])
  // The search: names and pids, case ignored, spaces round it ignored; the count says so.
  a.sort(by: 4)
  a.search = "  DEV "
  #expect(a.visible.map { $0.pid } == [1148] && a.counts == "1 of 3 processes · 2.3 MiB")
  a.search = "1068"
  #expect(a.visible.map { $0.pid } == [1068])
  a.search = "10"
  #expect(a.visible.map { $0.pid } == [1031, 1068])
  a.search = "nothing"
  #expect(a.visible.isEmpty)
  a.search = ""
  #expect(a.visible.count == 3 && a.counts == "3 processes · 3.7 MiB")
  // A selection holds through a sort and a search that hides it.
  a.selected = 1148
  a.sort(by: 0)
  a.search = "console"
  #expect(a.selected == 1148 && a.visible.map { $0.pid } == [1068])
}

@MainActor @Test func aHeaderClickSortsAndTheSearchFieldNarrows() throws {
  let a = Inspector()
  a.update(reading(consoleMs: 52), at: 1)
  let r = Runner(app: a, painter: Painter(theme: try shipped("neon-tab"), fonts: try fonts(), scale: 2,
                                          cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                 width: 640, height: 420)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.role == .textField && $0.label == "Search processes" })
  let header = try #require(r.ui.access.first { $0.role == .columnHeader && $0.label == "Name" })
  let at = (header.x + header.width / 2, header.y + header.height / 2)
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, down: true, pressed: true))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, released: true))
  r.frame(FrameInput())
  #expect(a.sortColumn == 0 && !a.sortDescending)
  #expect(r.ui.access.contains { $0.role == .columnHeader && $0.label == "Name" })
}

// MARK: Groups and descriptions (D218)

let aboutText = """
  10\tsystem\tproc\tProcess list: shows every running program\t
  11\tdesktop\twindows\tWindow system: draws the desktop\tproc
  12\tdrivers\trge-61\tNetwork driver: Realtek RTL8126 5 GbE\t
  20\tapps\tinspector\tInspector: lists every running program\twindows proc
  """

@MainActor func grouped() -> Inspector {
  let a = Inspector()
  var lines = reading(consoleMs: 52)
  // The console is in no job anyone names; devmgr's job (12's parent) holds a driver host in job 12; the Inspector's in 20.
  lines[1].jobs = [1, 5, 12]
  lines[0].jobs = [1, 11]
  lines.append(ProcLine(pid: 1200, name: "inspector", state: "Running", milliseconds: 5, kib: 900, jobs: [1, 20]))
  lines.append(ProcLine(pid: 1300, name: "proc", state: "Running", milliseconds: 5, kib: 100, jobs: [1, 10]))
  a.update(lines, at: 1, about: AboutEntry.parse(aboutText))
  return a
}

@MainActor @Test func anAboutFileIsReadAndAProcessBelongsToTheDeepestJobItHas() {
  let e = AboutEntry.parse(aboutText + "\nnot a line\nx\tdesktop\tbad\t\t\n")
  #expect(e.count == 4 && e[2] == AboutEntry(job: 12, group: .drivers, service: "rge-61", describe: "Network driver: Realtek RTL8126 5 GbE", uses: []))
  #expect(e[3].uses == ["windows", "proc"] && ProcessGroup(word: "nonsense") == .other)
  let a = grouped()
  func group(_ pid: UInt64) -> ProcessGroup { a.group(of: a.processes.first { $0.pid == pid }!) }
  #expect(group(1068) == .desktop && group(1148) == .drivers && group(1200) == .apps && group(1300) == .system)
  // A process in no job named, as 1031 (no jobs at all), is Other.
  #expect(group(1031) == .other && a.entry(of: a.processes.first { $0.pid == 1031 }!) == nil)
}

@MainActor @Test func theListIsGroupedUnderHeadingsThatFoldAndSearchHides() {
  let a = grouped()
  func titles() -> [String] {
    a.rows.map { r in
      switch r {
      case .heading(let g, let n, _, let closed): "\(closed ? "-" : "+")\(g.title) \(n)"
      case .process(let p): p.name
      }
    }
  }
  #expect(titles() == ["+Apps 1", "inspector", "+Desktop 1", "console", "+Drivers 1", "devmgr", "+System services 1", "proc", "+Other 1",
                       "a name past its twenty-seven columns"])
  a.toggle(.drivers)
  #expect(titles().contains("-Drivers 1") && !titles().contains("devmgr"))
  a.toggle(.drivers)
  // A search runs across the groups, and a group with no match is hidden.
  a.search = "pro"
  #expect(titles() == ["+System services 1", "proc"])
  a.search = ""
  // A plain list is the processes alone, in the sorted order.
  a.grouped = false
  #expect(a.rows.count == 5 && a.rows.allSatisfy { if case .process = $0 { true } else { false } })
  // A heading's cells: its count, CPU and memory.
  a.grouped = true
  #expect(a.cells(heading: .apps, count: 1, kib: 900, collapsed: false) == ["▾ Apps (1)", "", "—", "900 KiB", ""])
}

@MainActor @Test func theDetailsSayWhatTheSelectedProcessIsAndWhatItUses() {
  let a = grouped()
  #expect(a.details.isEmpty)
  a.selected = 1200
  #expect(a.details == ["Inspector: lists every running program", "Listed under Apps (service inspector)",
                        "Uses windows, proc"])
  a.selected = 1300
  #expect(a.details == ["Process list: shows every running program", "Listed under System services (service proc)",
                        "Used by windows, inspector"])
  a.selected = 1031
  #expect(a.details == ["a name past its twenty-seven columns", "Listed under Other"])
}
