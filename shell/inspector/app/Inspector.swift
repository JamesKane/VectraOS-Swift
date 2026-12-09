// SPDX-License-Identifier: BSD-3-Clause

// The Inspector (inspector(4), D115; desktop.md's system visibility):
// every process proc(4) serves, a row each in Tracker's table: its name,
// its state, its CPU share over the last reading, its memory and its pid.
// It is what Plan 9's `ps` lists, kept current. Its host reads /proc once
// a second while someone is at the desktop and hands it the status lines;
// while nobody is, it says it's paused.

import Kit
import UICore

extension String {
  /// Without leading and trailing spaces.
  var trimmingSpaces: String {
    var b = Array(utf8)
    while b.first == 0x20 { b.removeFirst() }
    while b.last == 0x20 { b.removeLast() }
    return String(decoding: b, as: UTF8.self)
  }
}

/// A process, as its /proc/<pid>/status gives it.
public struct ProcLine: Equatable, Sendable {
  public var pid: UInt64
  public var name: String
  public var state: String
  /// Milliseconds on a CPU, all told.
  public var milliseconds: UInt64
  public var kib: UInt64
  /// The koids of the jobs above it, outermost first (proc(4)'s `jobs`), which say what it is (`Inspector.about`).
  public var jobs: [UInt64] = []

  public init(pid: UInt64, name: String, state: String, milliseconds: UInt64, kib: UInt64, jobs: [UInt64] = []) {
    self.jobs = jobs
    self.pid = pid
    self.name = name
    self.state = state
    self.milliseconds = milliseconds
    self.kib = kib
  }

  /// Plan 9's status line: the name, user and state, then nine numbers.
  /// Read from the right, so a name with spaces or past its column reads
  /// whole.
  public static func parse(pid: UInt64, _ text: String) -> ProcLine? {
    let w = text.split(whereSeparator: { $0 == " " || $0.isNewline }).map(String.init)
    guard w.count >= 12 else { return nil }
    let n = w.suffix(9).compactMap { UInt64($0) }
    guard n.count == 9 else { return nil }
    let state = w[w.count - 10]
    let name = w[..<(w.count - 11)].joined(separator: " ")
    return ProcLine(pid: pid, name: name, state: state, milliseconds: n[0], kib: n[6])
  }
}

@MainActor public final class Inspector: App {
  public private(set) var processes: [ProcLine] = []
  /// Each process's CPU share over the last interval (0 to 1, all CPUs'
  /// time counting as one), by pid.
  public private(set) var cpuShare: [UInt64: Float] = [:]
  public var selected: UInt64?
  /// What the list is narrowed to: processes whose name or pid holds it (case ignored); empty shows all.
  public var search = ""
  /// The sorted column (Name, State, CPU, Memory, PID: 0 to 4) and its direction; the pid, ascending, to begin.
  public var sortColumn = 4
  public var sortDescending = false
  /// Nobody at the desktop: the host doesn't read.
  public var paused = false
  /// What each service's job is (the launcher's and devmgr's `about`), which groups the list and describes a process (D218).
  public var about: [AboutEntry] = []
  /// Whether the list is grouped under headings (the default), and the groups folded away.
  public var grouped = true
  public var collapsed: [ProcessGroup] = []
  var last: (at: Int64, ms: [UInt64: UInt64])?
  var none = ""

  public init() {}

  public var title: String { "Inspector" }

  /// A reading: every process's status, and when it was read (ns).
  public func update(_ lines: [ProcLine], at now: Int64, about entries: [AboutEntry]? = nil) {
    if let entries { about = entries }
    var ms: [UInt64: UInt64] = [:]
    for p in lines { ms[p.pid] = p.milliseconds }
    if let l = last, now > l.at {
      var share: [UInt64: Float] = [:]
      for (k, m) in ms {
        guard let before = l.ms[k], m >= before else { continue }
        share[k] = max(0, min(1, Float(m - before) * 1_000_000 / Float(now - l.at)))
      }
      cpuShare = share
    }
    last = (now, ms)
    processes = lines.sorted { $0.pid < $1.pid }
    if let s = selected, !processes.contains(where: { $0.pid == s }) { selected = nil }
  }

  /// A click on a column's header: that column, ascending (the biggest first for the numbers' columns, CPU and
  /// Memory); on the column already sorted, the other way.
  public func sort(by column: Int) {
    if column == sortColumn {
      sortDescending.toggle()
    } else {
      sortColumn = column
      sortDescending = column == 2 || column == 3
    }
  }

  static func lowered(_ s: String) -> [UInt8] {
    s.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
  }

  /// Whether `hay` holds `needle`, as bytes, both lowercased.
  static func holds(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty else { return true }
    guard hay.count >= needle.count else { return false }
    for i in 0...(hay.count - needle.count) where Array(hay[i..<(i + needle.count)]) == needle { return true }
    return false
  }

  /// The processes the list shows: those `search` matches, in the sorted order; ties by pid.
  public var visible: [ProcLine] {
    let needle = Self.lowered(search.trimmingSpaces)
    let matching = processes.filter { p in
      needle.isEmpty || Self.holds(Self.lowered(p.name), needle) || Self.holds(Array("\(p.pid)".utf8), needle)
    }
    func before(_ a: ProcLine, _ b: ProcLine) -> Bool {
      let order: Int
      switch sortColumn {
      case 0: order = Self.compare(Self.lowered(a.name), Self.lowered(b.name))
      case 1: order = Self.compare(Self.lowered(a.state), Self.lowered(b.state))
      case 2:
        let x = cpuShare[a.pid] ?? -1, y = cpuShare[b.pid] ?? -1
        order = x < y ? -1 : x > y ? 1 : 0
      case 3: order = a.kib < b.kib ? -1 : a.kib > b.kib ? 1 : 0
      default: order = a.pid < b.pid ? -1 : a.pid > b.pid ? 1 : 0
      }
      if order == 0 { return a.pid < b.pid }
      return sortDescending ? order > 0 : order < 0
    }
    return matching.sorted(by: before)
  }

  static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
    for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
    return a.count < b.count ? -1 : a.count > b.count ? 1 : 0
  }

  /// A row's cells: Name, State, CPU, Memory, PID.
  public func cells(_ p: ProcLine) -> [String] {
    let share = cpuShare[p.pid].map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
    return [p.name, p.state, share, Self.size(p.kib << 10), "\(p.pid)"]
  }

  static func size(_ b: UInt64) -> String {
    if b < 1024 { return "\(b) B" }
    if b < 1 << 20 { return "\(b >> 10) KiB" }
    let tenths = (b * 10 + (1 << 19)) >> 20
    return "\(tenths / 10).\(tenths % 10) MiB"
  }

  public var counts: String {
    let shown = visible
    let kib = shown.reduce(UInt64(0)) { $0 + $1.kib }
    let of = shown.count == processes.count ? "" : " of \(processes.count)"
    return "\(shown.count)\(of) processes · \(Self.size(kib << 10))"
  }

  /// Control-Q: the host ends it.
  public var onQuit: (() -> Void)?

  public var actions: [ActionHandler] {
    func ctrl(_ c: Character) -> KeyPress { KeyPress(.character(c.unicodeScalars.first!.value), control: true) }
    return [
      ActionHandler(Action("inspector.deselect", label: "Deselect process")) { [self] _ in
        selected = nil
      },
      ActionHandler(Action("inspector.groups", label: "Group or list processes")) { [self] _ in grouped.toggle() },
      ActionHandler(Action("inspector.quit", label: "Quit Inspector", key: ctrl("q"))) { [self] _ in onQuit?() },
    ]
  }

  public var body: Group {
    VStack(width: .percent(1), height: .percent(1)) {
      // The program's menu: Be's groups, Quit last below a rule.
      MenuBar([MenuSpec("Inspector", entries: [MenuItem("inspector.deselect", dimmed: selected == nil),
                                              MenuItem("inspector.groups"),
                                              MenuItem("inspector.quit", ruleBefore: true)])])
      HStack(class: "query", width: .percent(1)) {
        Text("Search", class: "query.label")
        Spacer(Theme.cqw(0.6))
        TextField("Search processes", text: Binding(self, \.search)).id("search")
        Spacer(Theme.cqw(0.6))
        Button(grouped ? "Plain list" : "Groups") { [self] in grouped.toggle() }.id("grouping")
      }
      InspectorTable(app: self)
      if !details.isEmpty {
        VStack(class: "status", width: .percent(1)) {
          for line in details { Text(line, class: "status") }
        }
      }
      HStack(class: "status", width: .percent(1)) {
        Text(counts, class: "status")
        Spacer()
        Text(paused ? "Paused while no one is at the desktop" : "Updates every second", class: "status")
      }
    }
  }
}

struct InspectorTable: View {
  let app: Inspector

  @MainActor func build(_ c: inout BuildContext, id: String) {
    let a = app
    let rows = a.rows
    let cq = Theme.cqw
    let columns = ["Name", "State", "CPU", "Memory", "PID"]
    var widths: [Float] = [0, cq(8), cq(6), cq(7), cq(6)]
    widths[0] = max(cq(14), c.ui.width - widths.dropFirst().reduce(0, +))
    let events = c.ui.table("processes", label: "Processes", count: rows.count, rowHeight: cq(1.7), columns: columns,
                            widths: widths, numeric: [false, false, true, true, true],
                            sort: (a.sortColumn, a.sortDescending), editText: &a.none) { r in
      switch rows[r] {
      case .heading(let g, let count, let kib, let closed):
        return TableRow(cells: a.cells(heading: g, count: count, kib: kib, collapsed: closed), state: "")
      case .process(let p):
        return TableRow(cells: a.cells(p), state: a.selected == p.pid ? "selected" : "")
      }
    }
    if let h = events.header { a.sort(by: h) }
    for (r, s) in events.rows where r < rows.count && s.pressed {
      switch rows[r] {
      case .heading(let g, _, _, _): a.toggle(g)
      case .process(let p): a.selected = p.pid
      }
    }
  }
}
