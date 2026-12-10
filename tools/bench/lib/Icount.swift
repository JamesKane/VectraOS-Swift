// SPDX-License-Identifier: BSD-3-Clause

// vx icount's logic, apart from what boots and builds: the bench program's
// lines (user/icount/Main.swift) and the QEMU plugin's (tools/icount/insn.c),
// the instructions per operation they come to, and the tables.
//
// The bench prints, for each timed loop, one `ICOUNT <id> <rep> <n>` line, in
// the order the loops ran; the plugin writes `CROIINSN <vcpu> <user>
// <kernel>` at each mark, two for a loop, the running totals of the
// instructions executed in user space and in the kernel. Loop i is the
// difference of marks 2i and 2i+1.

/// A workload the bench runs.
public struct IcountWorkload: Equatable, Sendable {
  public var id: String
  public var summary: String
}

/// The workloads, in the order the bench runs them (user/icount/Main.swift).
public let icountWorkloads: [IcountWorkload] = [
  IcountWorkload(id: "A1", summary: "null call"),
  IcountWorkload(id: "A2", summary: "a call number nothing answers"),
  IcountWorkload(id: "A3", summary: "object_get_info of a handle"),
  IcountWorkload(id: "A4", summary: "handle_duplicate and handle_close, 1 handle"),
  IcountWorkload(id: "A10", summary: "duplicate 8 handles, close them in one call"),
  IcountWorkload(id: "A11", summary: "duplicate 8 handles, close them one at a time"),
  IcountWorkload(id: "A12", summary: "duplicate 64 handles, close them in one call"),
  IcountWorkload(id: "A13", summary: "duplicate 64 handles, close them one at a time"),
  IcountWorkload(id: "A5", summary: "counter_add, 1 counter"),
  IcountWorkload(id: "A6", summary: "counter_add, 64 counters in one call"),
  IcountWorkload(id: "A9", summary: "channel_call round trip to a server process"),
  IcountWorkload(id: "A14", summary: "counter doorbell round trip through a server process"),
  IcountWorkload(id: "A14r", summary: "ring doorbell round trip through a server process"),
]

/// How many times the bench runs each loop (user/icount/Main.swift's `reps`).
public let icountRepetitions = 5

/// The loops (by the order the bench runs them) that are `id`'s repetitions, if it is a workload.
public func icountLoopRange(_ id: String) -> ClosedRange<Int>? {
  guard let i = icountWorkloads.firstIndex(where: { $0.id == id }) else { return nil }
  return i * icountRepetitions...(i * icountRepetitions + icountRepetitions - 1)
}

/// The totals the plugin wrote at one mark.
public struct IcountMark: Equatable {
  public var vcpu: Int
  public var user: UInt64
  public var kernel: UInt64

  public init(vcpu: Int, user: UInt64, kernel: UInt64) {
    self.vcpu = vcpu
    self.user = user
    self.kernel = kernel
  }
}

/// The marks in a log, in order. Other lines are skipped.
public func parseIcountMarks(_ text: String) -> [IcountMark] {
  var marks: [IcountMark] = []
  for line in text.split(whereSeparator: \.isNewline) {
    let f = line.split(separator: " ")
    guard f.count == 4, f[0] == "CROIINSN", let v = Int(f[1]), let u = UInt64(f[2]), let k = UInt64(f[3]) else {
      continue
    }
    marks.append(IcountMark(vcpu: v, user: u, kernel: k))
  }
  return marks
}

/// One timed loop the bench reports: a workload's repetition and its operations.
public struct IcountLoop: Equatable {
  public var id: String
  public var rep: Int
  public var n: Int
}

/// What the bench printed.
public struct IcountRun: Equatable {
  public var loops: [IcountLoop] = []
  public var began = false
  public var ended = false
  public var failures: [String] = []
}

/// The bench's lines in a console's text.
public func parseIcountConsole(_ text: String) -> IcountRun {
  var run = IcountRun()
  for line in text.split(whereSeparator: \.isNewline) {
    // Anything the console puts before the bench's word is left out.
    let words = line.split(separator: " ")
    guard let at = words.firstIndex(of: "ICOUNT") else { continue }
    let f = Array(words[(at + 1)...])
    if f.count == 1, f[0] == "begin" {
      run.began = true
    } else if f.count == 1, f[0] == "end" {
      run.ended = true
    } else if f.count >= 1, f[0] == "FAIL" {
      run.failures.append(f.joined(separator: " "))
    } else if f.count == 3, let rep = Int(f[1]), let n = Int(f[2]), n > 0 {
      run.loops.append(IcountLoop(id: String(f[0]), rep: rep, n: n))
    }
  }
  return run
}

/// One repetition's instructions per operation.
public struct IcountRep: Equatable {
  public var id: String
  public var user: Double
  public var kernel: Double
  public var total: Double { user + kernel }

  public init(id: String, user: Double, kernel: Double) {
    self.id = id
    self.user = user
    self.kernel = kernel
  }
}

public enum IcountError: Error, Equatable, CustomStringConvertible {
  case failed([String])
  case unfinished
  case markCount(loops: Int, marks: Int)
  case backwards(String)

  public var description: String {
    switch self {
    case .failed(let lines): return "the bench failed: \(lines.joined(separator: "; "))"
    case .unfinished: return "the bench didn't print its end line"
    case .markCount(let loops, let marks): return "\(marks) marks for \(loops) timed loops (2 for each)"
    case .backwards(let id): return "\(id): a mark's count is below the one before it"
    }
  }
}

/// Each loop's instructions per operation: the marks' differences, over its operations.
public func icountReps(_ run: IcountRun, marks: [IcountMark]) throws(IcountError) -> [IcountRep] {
  if !run.failures.isEmpty { throw .failed(run.failures) }
  if !run.began || !run.ended { throw .unfinished }
  if marks.count != 2 * run.loops.count { throw .markCount(loops: run.loops.count, marks: marks.count) }
  var reps: [IcountRep] = []
  for (i, loop) in run.loops.enumerated() {
    let a = marks[2 * i], b = marks[2 * i + 1]
    guard b.user >= a.user, b.kernel >= a.kernel else { throw .backwards(loop.id) }
    reps.append(IcountRep(id: loop.id, user: Double(b.user - a.user) / Double(loop.n),
                          kernel: Double(b.kernel - a.kernel) / Double(loop.n)))
  }
  return reps
}

/// A workload's figures over every repetition of every boot.
public struct IcountResult: Equatable {
  public var id: String
  public var user: Double
  public var kernel: Double
  public var total: Double
  /// The highest kernel figure less the lowest: what the other repetitions
  /// saw beyond the lowest, a timer's interrupt in a loop for one.
  public var spread: Double
  public var samples: Int

  public init(id: String, user: Double, kernel: Double, total: Double, spread: Double, samples: Int) {
    self.id = id
    self.user = user
    self.kernel = kernel
    self.total = total
    self.spread = spread
    self.samples = samples
  }
}

/// The lowest of each column, in the order the workloads first appear.
///
/// Counting is exact, but a loop can take an interrupt (the timer's, by the
/// host's clock) that the same loop in another repetition didn't, and that
/// only adds instructions; the lowest is the loop's own cost.
public func summarizeIcount(_ reps: [IcountRep]) -> [IcountResult] {
  var order: [String] = []
  var by: [String: [IcountRep]] = [:]
  for r in reps {
    if by[r.id] == nil { order.append(r.id) }
    by[r.id, default: []].append(r)
  }
  return order.map { id in
    let rs = by[id]!
    let kernels = rs.map(\.kernel)
    return IcountResult(id: id, user: rs.map(\.user).min()!, kernel: kernels.min()!, total: rs.map(\.total).min()!,
                        spread: kernels.max()! - kernels.min()!, samples: rs.count)
  }
}

/// `value` with `decimals` places, rounded.
public func fixed(_ value: Double, _ decimals: Int = 0) -> String {
  var scale = 1.0
  for _ in 0..<decimals { scale *= 10 }
  let scaled = Int((abs(value) * scale).rounded())
  var whole = String(scaled / Int(scale))
  if decimals > 0 {
    var frac = String(scaled % Int(scale))
    frac = String(repeating: "0", count: decimals - frac.count) + frac
    whole += "." + frac
  }
  return (value < 0 && scaled != 0 ? "-" : "") + whole
}

/// The change from `old` to `new` in percent, with its sign: "+3.2%", "-17.4%", "0.0%".
public func percentChange(from old: Double, to new: Double) -> String {
  guard old > 0 else { return "-" }
  let change = (new - old) / old * 100
  let text = fixed(change, 1)
  return change > 0 && text != "0.0" ? "+\(text)%" : "\(text)%"
}

func icountSummary(of id: String) -> String { icountWorkloads.first { $0.id == id }?.summary ?? "" }

/// A table of one tree's results.
public func renderIcount(_ results: [IcountResult], commit: String, boots: Int) -> String {
  var text = "# Instructions per operation, \(commit)\n\n"
    + "| Workload | Does | Kernel | User | Total | Kernel spread |\n|---|---|---:|---:|---:|---:|\n"
  for r in results {
    text += "| \(r.id) | \(icountSummary(of: r.id)) | \(fixed(r.kernel)) | \(fixed(r.user)) | \(fixed(r.total)) "
      + "| \(fixed(r.spread)) |\n"
  }
  text += "\nThe lowest of \(results.first?.samples ?? 0) repetitions (\(boots) boot\(boots == 1 ? "" : "s")), "
    + "under QEMU's TCG at -smp 1: counts, not time. User is the bench's loop and the libraries' code "
    + "it runs; kernel is what the call costs.\n"
  return text
}

/// Two trees' results side by side: `old` (the reference) and `new`.
public func renderIcountCompare(old: [IcountResult], oldLabel: String, new: [IcountResult], newLabel: String,
                                boots: Int) -> String {
  var text = "# Instructions per operation: \(newLabel) against \(oldLabel)\n\n"
    + "| Workload | Kernel \(oldLabel) | Kernel \(newLabel) | Change | User \(oldLabel) | User \(newLabel) "
    + "| Total \(oldLabel) | Total \(newLabel) | Change |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n"
  var ids = new.map(\.id)
  for r in old where !ids.contains(r.id) { ids.append(r.id) }
  for id in ids {
    let a = old.first { $0.id == id }, b = new.first { $0.id == id }
    func cell(_ r: IcountResult?, _ f: (IcountResult) -> Double) -> String { r.map { fixed(f($0)) } ?? "-" }
    func change(_ f: (IcountResult) -> Double) -> String {
      guard let a, let b else { return "-" }
      return percentChange(from: f(a), to: f(b))
    }
    text += "| \(id) | \(cell(a, \.kernel)) | \(cell(b, \.kernel)) | \(change(\.kernel)) "
      + "| \(cell(a, \.user)) | \(cell(b, \.user)) | \(cell(a, \.total)) | \(cell(b, \.total)) | \(change(\.total)) |\n"
  }
  text += "\nThe lowest of every repetition over \(boots) boot\(boots == 1 ? "" : "s") of each tree, under QEMU's TCG "
    + "at -smp 1, the same bench program on both kernels: counts, not time. Kernel is the column a kernel "
    + "change moves; user is the bench's own code.\n"
  return text
}

/// The history lines' samples: `<id>.kernel`, `.user` and `.total` for each workload.
public func icountSamples(_ results: [IcountResult], date: String, commit: String) -> [Sample] {
  results.flatMap { r in
    [("kernel", r.kernel), ("user", r.user), ("total", r.total)].map {
      Sample(date: date, commit: commit, name: "\(r.id).\($0.0)", seconds: $0.1)
    }
  }
}
