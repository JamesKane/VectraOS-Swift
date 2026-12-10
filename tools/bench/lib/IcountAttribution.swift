// SPDX-License-Identifier: BSD-3-Clause

// vx icount --attribute's logic, apart from what boots and builds: the second plugin's table
// (tools/icount/profile.c: the kernel instructions executed at each address in the loops of one
// workload), the kernel's line saying where it put its image (KASLR), the image's symbols, and
// the functions and instructions per operation they come to.

/// The symbol whose first instruction every entry from user space executes (kernel/arch/arm64/exceptions.S).
public let icountEntrySymbol = "exception_common_user"
/// The mangled prefix of the system call dispatcher (Kernel.Syscalls.dispatch), entered once per system call.
public let icountDispatchPrefix = "$e6Kernel8SyscallsO8dispatch"
/// The workloads that have a server process (user/icount/Main.swift).
public let icountServerWorkloads = ["A9", "A14", "A14r"]

/// Machine-outlined fragments are named by a counter in each file, so one name is many pieces of
/// code; they are one row.
public let icountOutlinedPrefix = "OUTLINED_FUNCTION_"

/// One address the plugin saw executed, and how often in each profiled loop.
public struct IcountSite: Equatable {
  public var address: UInt64
  public var counts: [UInt64]

  public init(address: UInt64, counts: [UInt64]) {
    self.address = address
    self.counts = counts
  }
}

/// What the profile plugin wrote.
public struct IcountProfile: Equatable {
  public var marks: Int
  /// The first and last loop profiled, by the bench's order.
  public var first: Int
  public var last: Int
  public var sites: [IcountSite]

  public init(marks: Int, first: Int, last: Int, sites: [IcountSite]) {
    self.marks = marks
    self.first = first
    self.last = last
    self.sites = sites
  }
}

/// The plugin's table: `# marks <n> loops <first> <last>`, then `<hex address> <count>...` lines, one
/// count for each loop. Nil if there is no header or a line is malformed.
public func parseIcountProfile(_ text: String) -> IcountProfile? {
  var header: (marks: Int, first: Int, last: Int)?
  var sites: [IcountSite] = []
  for line in text.split(whereSeparator: \.isNewline) {
    let f = line.split(separator: " ")
    if f.first == "#" {
      guard f.count == 6, f[1] == "marks", f[3] == "loops", let m = Int(f[2]), let a = Int(f[4]), let b = Int(f[5]),
        a <= b
      else { return nil }
      header = (m, a, b)
      continue
    }
    guard let header, f.count == header.last - header.first + 2, let address = UInt64(f[0], radix: 16) else { return nil }
    var counts: [UInt64] = []
    for word in f.dropFirst() {
      guard let c = UInt64(word) else { return nil }
      counts.append(c)
    }
    sites.append(IcountSite(address: address, counts: counts))
  }
  guard let header else { return nil }
  return IcountProfile(marks: header.marks, first: header.first, last: header.last, sites: sites)
}

private func hexValue<S: StringProtocol>(_ word: S) -> UInt64? {
  UInt64(word.hasPrefix("0x") ? word.dropFirst(2) : word[...], radix: 16)
}

/// How far the kernel's image runs from its link address, from the line the kernel logs
/// (`kaslr: image 0x<start>-0x<end>, link 0x<link>`; `kaslr: off` when it is unslid). Nil if the
/// console has neither.
public func parseKernelSlide(_ console: String) -> UInt64? {
  for line in console.split(whereSeparator: \.isNewline) {
    guard let at = line.firstRange(of: "kaslr: ") else { continue }
    let rest = line[at.upperBound...]
    if rest.hasPrefix("off") { return 0 }
    guard rest.hasPrefix("image ") else { continue }
    // image <start> <end> link <link>
    let words = rest.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "," })
    guard words.count >= 5, words[3] == "link", let start = hexValue(words[1]), let link = hexValue(words[4]) else {
      continue
    }
    return start &- link
  }
  return nil
}

/// A function in the kernel image: where it starts, as linked.
public struct IcountSymbol: Equatable {
  public var address: UInt64
  public var name: String

  public init(address: UInt64, name: String) {
    self.address = address
    self.name = name
  }
}

/// The code symbols in `llvm-nm --defined-only` output (types t, T, w and W), by address.
public func parseIcountSymbols(_ text: String) -> [IcountSymbol] {
  var symbols: [IcountSymbol] = []
  for line in text.split(whereSeparator: \.isNewline) {
    let f = line.split(separator: " ")
    guard f.count == 3, f[1].count == 1, "tTwW".contains(f[1]), let address = UInt64(f[0], radix: 16) else { continue }
    symbols.append(IcountSymbol(address: address, name: String(f[2])))
  }
  return symbols.enumerated().sorted { ($0.element.address, $0.offset) < ($1.element.address, $1.offset) }.map(\.element)
}

/// One row of the attribution: a function (or all the machine-outlined fragments) and its instructions per operation.
public struct IcountFunction: Equatable {
  public var name: String
  public var perOperation: Double
  /// How many distinct symbols that ran have this name.
  public var symbols: Int
  /// How often its first instruction ran per operation: calls, near enough (a call to a function that
  /// returns early counts too).
  public var calls: Double

  public init(name: String, perOperation: Double, symbols: Int, calls: Double = 0) {
    self.name = name
    self.perOperation = perOperation
    self.symbols = symbols
    self.calls = calls
  }
}

/// Where one workload's kernel instructions went.
public struct IcountAttribution: Equatable {
  public var id: String
  public var operations: Int
  /// Which of the profiled loops this is: the one with the fewest instructions (as the table's lowest).
  public var loop: Int
  public var loops: Int
  /// The kernel's instructions per operation in it.
  public var total: Double
  /// Entries from user space per operation (`icountEntrySymbol` executed), nil if that symbol isn't in the image.
  public var entries: Double?
  /// System calls per operation (the dispatcher entered).
  public var syscalls: Double?
  /// By instructions per operation, most first; ties by name.
  public var functions: [IcountFunction]
}

/// The attribution of `profile`'s lowest loop: each executed address (less `slide`) goes to the last
/// symbol at or below it. `symbols` is sorted by address; `operations` is each loop's.
public func attributeIcount(_ profile: IcountProfile, id: String, slide: UInt64, symbols: [IcountSymbol],
                            operations: Int) -> IcountAttribution? {
  let columns = profile.last - profile.first + 1
  guard operations > 0, columns > 0, !symbols.isEmpty else { return nil }
  var totals = [UInt64](repeating: 0, count: columns)
  for site in profile.sites { for (i, c) in site.counts.enumerated() { totals[i] += c } }
  guard let best = totals.indices.min(by: { totals[$0] < totals[$1] }), totals[best] > 0 else { return nil }
  let n = Double(operations)

  /// The last symbol at or below `address`.
  func symbolIndex(of address: UInt64) -> Int? {
    var lo = 0, hi = symbols.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if symbols[mid].address <= address { lo = mid + 1 } else { hi = mid }
    }
    return lo > 0 ? lo - 1 : nil
  }

  var bySymbol: [Int: UInt64] = [:]
  var unknown: UInt64 = 0
  var atAddress: [UInt64: UInt64] = [:]
  for site in profile.sites where site.counts[best] > 0 {
    let address = site.address &- slide
    atAddress[address, default: 0] += site.counts[best]
    if let i = symbolIndex(of: address) {
      bySymbol[i, default: 0] += site.counts[best]
    } else {
      unknown += site.counts[best]
    }
  }
  var byName: [String: (count: UInt64, symbols: Int, calls: UInt64)] = [:]
  for (i, count) in bySymbol {
    let name = symbols[i].name.hasPrefix(icountOutlinedPrefix) ? icountOutlinedPrefix + "*" : symbols[i].name
    var entry = byName[name] ?? (0, 0, 0)
    entry.count += count
    entry.symbols += 1
    entry.calls += atAddress[symbols[i].address, default: 0]
    byName[name] = entry
  }
  if unknown > 0 { byName["?"] = (unknown, 1, 0) }
  let functions = byName.map {
    IcountFunction(name: $0.key, perOperation: Double($0.value.count) / n, symbols: $0.value.symbols,
                   calls: Double($0.value.calls) / n)
  }.sorted { ($1.perOperation, $0.name) < ($0.perOperation, $1.name) }

  /// How often the first symbol that matches was entered, per operation.
  func entered(_ matches: (String) -> Bool) -> Double? {
    guard let symbol = symbols.first(where: { matches($0.name) }) else { return nil }
    return Double(atAddress[symbol.address, default: 0]) / n
  }
  return IcountAttribution(
    id: id, operations: operations, loop: best, loops: columns, total: Double(totals[best]) / n,
    entries: entered { $0 == icountEntrySymbol }, syscalls: entered { $0.hasPrefix(icountDispatchPrefix) },
    functions: functions)
}

/// The table `vx icount --attribute` prints: the `top` functions by instructions per operation and their
/// share of the kernel's, the rest as one row. `names` maps a symbol's name to the name to show (demangled).
public func renderIcountAttribution(_ a: IcountAttribution, commit: String, top: Int,
                                    names: [String: String] = [:]) -> String {
  var text = "# Kernel instructions per operation by function: \(a.id) (\(icountSummary(of: a.id))), \(commit)\n\n"
  text += "| Rank | Per op | Calls | Share | Function |\n|---:|---:|---:|---:|---|\n"
  var shown = 0.0
  for (rank, f) in a.functions.prefix(top).enumerated() {
    shown += f.perOperation
    var label = names[f.name] ?? f.name
    if f.symbols > 1 { label += " (\(f.symbols) fragments)" }
    text += "| \(rank + 1) | \(fixed(f.perOperation, 1)) | \(fixed(f.calls, 2)) | \(fixed(f.perOperation / a.total * 100, 1))% | `\(label)` |\n"
  }
  if a.functions.count > top {
    let rest = a.total - shown
    text += "| | \(fixed(rest, 1)) | | \(fixed(rest / a.total * 100, 1))% | \(a.functions.count - top) other functions |\n"
  }
  text += "| | \(fixed(a.total, 1)) | | 100.0% | kernel total |\n\n"
  text += "Kernel entries from user space per operation: \(a.entries.map { fixed($0, 2) } ?? "-"); "
    + "system calls per operation: \(a.syscalls.map { fixed($0, 2) } ?? "-"). "
    + "The lowest of \(a.loops) repetitions of \(a.operations) operations (repetition \(a.loop + 1)), "
    + "under QEMU's TCG at -smp 1: counts, not time. Machine-outlined fragments are one row; calls is how often a function's first instruction ran."
    + (icountServerWorkloads.contains(a.id)
      ? " The whole CPU is counted: the server process's kernel work is in the figures.\n" : "\n")
  return text
}
