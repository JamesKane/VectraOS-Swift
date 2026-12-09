// SPDX-License-Identifier: BSD-3-Clause

// What each process is (D218): the launcher's and devmgr's `about` files say, for each service's job, its group, name and
// plain-words description; a process belongs to the deepest of those jobs above it, which proc(4)'s `jobs` names. Inspector
// groups the list by that, and says what the selected process is. No table of its own.

/// Where Inspector lists a process.
public enum ProcessGroup: Int, CaseIterable, Sendable {
  case apps, desktop, drivers, system, other

  public init(word: String) {
    switch word {
    case "apps": self = .apps
    case "desktop": self = .desktop
    case "drivers": self = .drivers
    case "system": self = .system
    default: self = .other
    }
  }

  /// The word `about` files and Inspector's status say it by.
  public var word: String {
    switch self {
    case .apps: "apps"
    case .desktop: "desktop"
    case .drivers: "drivers"
    case .system: "system"
    case .other: "other"
    }
  }

  public var title: String {
    switch self {
    case .apps: "Apps"
    case .desktop: "Desktop"
    case .drivers: "Drivers"
    case .system: "System services"
    case .other: "Other"
    }
  }
}

/// A line of an `about` file: one service's job, its group, its name, its sentence and the services it uses.
public struct AboutEntry: Equatable, Sendable {
  public var job: UInt64
  public var group: ProcessGroup
  public var service: String
  public var describe: String
  public var uses: [String]

  public init(job: UInt64, group: ProcessGroup, service: String, describe: String, uses: [String]) {
    self.job = job
    self.group = group
    self.service = service
    self.describe = describe
    self.uses = uses
  }

  /// An `about` file's text: a line a service, its fields separated by tabs. A line that doesn't read is skipped.
  public static func parse(_ text: String) -> [AboutEntry] {
    var out: [AboutEntry] = []
    for line in text.split(whereSeparator: { $0 == "\n" }) {
      let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard f.count >= 4, let job = UInt64(f[0]) else { continue }
      var uses: [String] = []
      if f.count >= 5 { uses = f[4].split(separator: " ").map(String.init) }
      out.append(AboutEntry(job: job, group: ProcessGroup(word: f[1]), service: f[2], describe: f[3], uses: uses))
    }
    return out
  }
}

/// A row of the grouped list: a group's heading with its totals, or a process.
public enum InspectorRow: Equatable, Sendable {
  case heading(ProcessGroup, count: Int, kib: UInt64, collapsed: Bool)
  case process(ProcLine)
}

extension Inspector {
  /// What says what `p` is: the entry of the deepest job above it that one names.
  public func entry(of p: ProcLine) -> AboutEntry? {
    for job in p.jobs.reversed() {
      for e in about where e.job == job { return e }
    }
    return nil
  }

  public func group(of p: ProcLine) -> ProcessGroup { entry(of: p)?.group ?? .other }

  /// The rows the list shows. A plain list is the visible processes alone; grouped, each non-empty group has its heading and,
  /// unless collapsed, its processes in the sorted order.
  public var rows: [InspectorRow] {
    let shown = visible
    guard grouped else { return shown.map { .process($0) } }
    var out: [InspectorRow] = []
    for g in ProcessGroup.allCases {
      let members = shown.filter { group(of: $0) == g }
      guard !members.isEmpty else { continue }
      let closed = collapsed.contains(g)
      out.append(.heading(g, count: members.count, kib: members.reduce(0) { $0 + $1.kib }, collapsed: closed))
      if !closed { out.append(contentsOf: members.map { .process($0) }) }
    }
    return out
  }

  /// A click on a group's heading.
  public func toggle(_ g: ProcessGroup) {
    if let i = collapsed.firstIndex(of: g) { collapsed.remove(at: i) } else { collapsed.append(g) }
  }

  /// A heading's cells: the group's title with its count, then its CPU share and memory.
  public func cells(heading g: ProcessGroup, count: Int, kib: UInt64, collapsed closed: Bool) -> [String] {
    var share: Float = 0
    var any = false
    for p in visible where group(of: p) == g {
      if let s = cpuShare[p.pid] {
        share += s
        any = true
      }
    }
    let cpu = any ? "\(Int((min(share, 1) * 100).rounded()))%" : "—"
    return [(closed ? "▸ " : "▾ ") + g.title + " (\(count))", "", cpu, Self.size(kib << 10), ""]
  }

  /// The details pane's lines for the selected process: what it is, where it is listed, what it uses and what uses it.
  public var details: [String] {
    guard let pid = selected, let p = processes.first(where: { $0.pid == pid }) else { return [] }
    let e = entry(of: p)
    var lines = [e.flatMap { $0.describe.isEmpty ? nil : $0.describe } ?? p.name]
    lines.append("Listed under " + group(of: p).title + (e.map { " (service " + $0.service + ")" } ?? ""))
    if let e {
      if !e.uses.isEmpty { lines.append("Uses " + e.uses.joined(separator: ", ")) }
      let users = about.filter { $0.uses.contains(e.service) }.map { $0.service }
      if !users.isEmpty { lines.append("Used by " + users.joined(separator: ", ")) }
    }
    return lines
  }
}
