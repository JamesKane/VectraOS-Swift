// SPDX-License-Identifier: BSD-3-Clause

// The power service's policy (power(8), D130): every CPU at its highest
// performance level, stepped down while a thermal zone is at or above its
// passive trip point and back up once every zone is clear of it, and the
// machine powered off when one reaches its critical trip. What devmgr's
// `cpus` and `thermal` files say, read as they say it.

/// `line`'s words: bytes split at spaces, never Characters (whose rules
/// would bring in the Unicode tables).
func words(_ line: String) -> [String] {
  line.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
}

/// Whether `a` is the text `b`, compared as bytes.
func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

/// A text's lines, split at newlines as bytes.
public func lines(_ text: String) -> [String] {
  text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) }
}

/// A CPU's performance controls, from a `cpus` line.
public struct CPUControl: Equatable, Sendable {
  public var uid: UInt64
  public var lowest: UInt32
  public var highest: UInt32
  public var lowestMHz: UInt32
  public var nominal: UInt32
  public var nominalMHz: UInt32
  /// The desired-performance register: SystemMemory's address, its bits
  /// and their offset; nil where it is none, or in another space.
  public var address: UInt64?
  public var bitWidth: UInt8
  public var bitOffset: UInt8
  public var domain: UInt32?

  /// `<uid> <path> perf <lowest> <nonlinear> <nominal> <highest> mhz
  /// <low> <nominal> desired <space> <address> <width> <offset> [domain
  /// <d> <coordination> <n>]`; nil for any other line (`no _CPC`).
  public static func parse(_ line: String) -> CPUControl? {
    let w = words(line)
    guard w.count >= 11, same(w[2], "perf"), same(w[7], "mhz"), same(w[10], "desired"), let uid = UInt64(w[0]),
      let lowest = UInt32(w[3]), let nominal = UInt32(w[5]), let highest = UInt32(w[6]), let low = UInt32(w[8]),
      let nom = UInt32(w[9]), lowest <= highest
    else { return nil }
    var c = CPUControl(uid: uid, lowest: lowest, highest: highest, lowestMHz: low, nominal: nominal, nominalMHz: nom,
                       address: nil, bitWidth: 0, bitOffset: 0, domain: nil)
    var at = 11
    if w.count >= 15, same(w[11], "0"), w[12].utf8.starts(with: [0x30, 0x78]),
      let a = UInt64(String(decoding: w[12].utf8.dropFirst(2), as: UTF8.self), radix: 16),
      let width = UInt8(w[13]), let offset = UInt8(w[14]), [8, 16, 32, 64].contains(width), offset == 0
    {
      c.address = a
      c.bitWidth = width
      c.bitOffset = offset
      at = 15
    }
    while at < w.count, !same(w[at], "domain") { at += 1 }
    if at + 1 < w.count { c.domain = UInt32(w[at + 1]) }
    return c
  }

  /// The level for `step` of `steps`: lowest at 0, highest at `steps`.
  public func level(_ step: Int, of steps: Int) -> UInt32 {
    guard steps > 0 else { return highest }
    let s = UInt64(max(0, min(step, steps)))
    return lowest + UInt32((UInt64(highest - lowest) * s) / UInt64(steps))
  }

  /// The line that writes `step`'s level to the desired-performance
  /// register through scmi's ctl (scmi(3)): `cppc <address> <level>
  /// <bits>`; nil for a CPU with no register in memory.
  public func cppcCommand(_ step: Int, of steps: Int) -> String? {
    guard let address else { return nil }
    return "cppc 0x" + String(address, radix: 16) + " \(level(step, of: steps)) \(bitWidth)"
  }

  /// A level's clock, in MHz, on the line through lowest and nominal's
  /// (0 if _CPC gives no frequencies).
  public func megahertz(_ level: UInt32) -> UInt32 {
    guard nominal > lowest, nominalMHz > lowestMHz else { return 0 }
    let above = UInt64(level >= lowest ? level - lowest : 0)
    return lowestMHz + UInt32(above * UInt64(nominalMHz - lowestMHz) / UInt64(nominal - lowest))
  }
}

/// A thermal zone, from a `thermal` line: tenths of a kelvin, nil where
/// it has none (or its sensor failed); polling in tenths of a second.
public struct Zone: Equatable, Sendable {
  public var path: String
  public var temperature: UInt32?
  public var passive: UInt32?
  public var critical: UInt32?
  public var polling: UInt32

  public init(path: String, temperature: UInt32?, passive: UInt32?, critical: UInt32?, polling: UInt32) {
    self.path = path
    self.temperature = temperature
    self.passive = passive
    self.critical = critical
    self.polling = polling
  }

  /// `<path> <dK|-> passive <dK|-> critical <dK|-> polling <ds>`.
  public static func parse(_ line: String) -> Zone? {
    let w = words(line)
    guard w.count == 8, same(w[2], "passive"), same(w[4], "critical"), same(w[6], "polling"), let polling = UInt32(w[7])
    else {
      return nil
    }
    return Zone(path: w[0], temperature: UInt32(w[1]), passive: UInt32(w[3]), critical: UInt32(w[5]), polling: polling)
  }

  /// Tenths of a kelvin as degrees Celsius, to a tenth: `45.3`.
  public static func celsius(_ dK: UInt32) -> String {
    let t = Int(dK) - 2732
    return "\(t < 0 ? "-" : "")\(abs(t) / 10).\(abs(t) % 10)"
  }
}

/// What the policy does after a reading.
public enum Action: Equatable, Sendable {
  case stay
  /// Every CPU to this step.
  case step(Int)
  /// The zone at its critical trip: the machine goes off.
  case powerOff(String)
}

/// What the kernel is told of the clocks (cpu_set_info, system(2)).
public enum KernelScale {
  /// How fast the CPUs run at `step`, in 1024ths of their own speed: the least of any CPU's level against its
  /// highest, and of any tree clock's rate against its fastest, rounded down, so that the kernel is never told more
  /// than a CPU gives. 1024 where there is no CPU whose clock is set.
  public static func at(_ step: Int, of steps: Int, controls: [CPUControl], domains: [ClockDomain]) -> UInt32 {
    var least: UInt64 = 1024
    for c in controls where c.highest > 0 { least = min(least, UInt64(c.level(step, of: steps)) * 1024 / UInt64(c.highest)) }
    for d in domains {
      if let fastest = d.cpu.points.last?.hz, fastest > 0 { least = min(least, d.point(step, of: steps).hz * 1024 / fastest) }
    }
    return UInt32(max(1, least))
  }

  /// Whether `scale` is said before a step's writes: it is less than what the kernel holds, which is full speed where
  /// nothing has been said (nil).
  public static func before(_ scale: UInt32, told: UInt32?) -> Bool { scale < (told ?? 1024) }

  /// Whether it is said after them: every write was taken, and it is more than was said, or nothing was.
  public static func after(_ scale: UInt32, told: UInt32?, allTaken: Bool) -> Bool { allTaken && scale > (told ?? 0) }
}

/// A pretend zone, written to the service's ctl to prove what it does when something is hot. It is read beside the
/// machine's zones, so it can only make the service act sooner.
public enum TestZone {
  /// `test-zone <celsius> <critical celsius> [<passive celsius>]` is a zone; `test-zone off` is none; anything else is
  /// refused (nil).
  public static func parse(_ line: String) -> Zone?? {
    let w = words(line)
    guard !w.isEmpty, same(w[0], "test-zone") else { return nil }
    if w.count == 2, same(w[1], "off") { return .some(nil) }
    guard w.count == 3 || w.count == 4, let t = UInt32(w[1]), let c = UInt32(w[2]), t <= 200, c <= 200 else { return nil }
    var passive: UInt32? = nil
    if w.count == 4 {
      guard let p = UInt32(w[3]), p <= 200 else { return nil }
      passive = p * 10 + 2732
    }
    return .some(Zone(path: "test", temperature: t * 10 + 2732, passive: passive, critical: c * 10 + 2732, polling: 0))
  }
}

/// Where performance stands, and how a reading moves it.
public struct Policy: Equatable, Sendable {
  /// The steps between lowest (0) and highest.
  public static let steps = 8
  /// How far below its passive trip every zone must be before a step up:
  /// 5 K, in tenths.
  public static let clearance: UInt32 = 50
  /// How often zones are read, at most: a second, in tenths.
  public static let longestPoll: UInt32 = 10
  /// How often a cool machine's are, in tenths, and how far below its trip every zone is then: 5 s and 20 K.
  public static let coolPoll: UInt32 = 50
  public static let coolMargin: UInt32 = 200

  public private(set) var step = Policy.steps
  /// Why the last move was made.
  public private(set) var reason = "highest: no reading yet"

  public init() {}

  /// The step after `zones` are read.
  public mutating func next(_ zones: [Zone]) -> Action {
    guard !zones.isEmpty else {
      reason = "highest: no thermal zones"
      return set(Self.steps)
    }
    for z in zones {
      if let t = z.temperature, let c = z.critical, t >= c {
        reason = "\(z.path) at \(Zone.celsius(t)) C, its critical trip \(Zone.celsius(c)) C"
        return .powerOff(z.path)
      }
    }
    let read = zones.filter { $0.temperature != nil }
    guard !read.isEmpty else {
      reason = "lowest: no zone reads its temperature"
      return set(0)
    }
    if let hot = read.first(where: { $0.passive != nil && $0.temperature! >= $0.passive! }) {
      reason = "\(hot.path) at \(Zone.celsius(hot.temperature!)) C, its passive trip \(Zone.celsius(hot.passive!)) C"
      return set(step - 1)
    }
    if read.allSatisfy({ $0.passive == nil || $0.temperature! + Self.clearance <= $0.passive! }) {
      reason = step < Self.steps ? "every zone 5 C below its passive trip" : "highest: every zone clear"
      return set(step + 1)
    }
    return .stay
  }

  mutating func set(_ s: Int) -> Action {
    let to = max(0, min(s, Self.steps))
    guard to != step else { return .stay }
    step = to
    return .step(to)
  }

  /// The polling period in tenths of a second: 5 s while the machine is at its highest step and every zone reads 20 K
  /// below its passive trip (its critical one where it has no passive); else the zones' shortest _TZP, at most a second.
  public static func period(_ zones: [Zone], step: Int) -> UInt32 {
    let cool = step == Self.steps && !zones.isEmpty && zones.allSatisfy { z in
      guard let t = z.temperature else { return false }
      guard let trip = z.passive ?? z.critical else { return true }
      return t + Self.coolMargin <= trip
    }
    if cool { return coolPoll }
    let asked = zones.map { $0.polling }.filter { $0 > 0 }.min() ?? longestPoll
    return min(asked, longestPoll)
  }
}

/// A devicetree CPU's operating points, from a `cpus` line (D161), and
/// the drivers that set them: its clock's, which takes `clock <id> rate
/// <hz>`, and its supply's, which takes `voltage <regulator> <uV>`.
public struct TreeCPUControl: Equatable, Sendable {
  public struct Point: Equatable, Sendable {
    public var hz: UInt64
    public var microvolts: UInt32
    public init(hz: UInt64, microvolts: UInt32) {
      self.hz = hz
      self.microvolts = microvolts
    }
  }

  /// A supply: its driver's service and the regulator's name there.
  public struct Supply: Equatable, Sendable {
    public var service: String
    public var regulator: String
    public init(service: String, regulator: String) {
      self.service = service
      self.regulator = regulator
    }

    /// The same supply: compared as bytes.
    public func isSame(_ o: Supply) -> Bool { same(service, o.service) && same(regulator, o.regulator) }

    /// Its voltage in its driver's `status`, a line `<regulator> on|off <uV>
    /// uV` (p1(3)); nil where none says.
    public func microvolts(status: String) -> UInt32? {
      for line in lines(status) {
        let w = words(line)
        if w.count >= 4, same(w[0], regulator), same(w[3], "uV"), let uv = UInt32(w[2]) { return uv }
      }
      return nil
    }
  }

  public var hart: UInt64
  public var clockService: String
  public var clockID: UInt32
  /// Nil for a CPU with no supply.
  public var supply: Supply?
  /// Slowest first.
  public var points: [Point]

  public init(hart: UInt64, clockService: String, clockID: UInt32, supply: Supply?, points: [Point]) {
    self.hart = hart
    self.clockService = clockService
    self.clockID = clockID
    self.supply = supply
    self.points = points
  }

  /// Whether `line` is a tree CPU's, whatever it names.
  public static func isTree(_ line: String) -> Bool {
    let w = words(line)
    return w.count >= 3 && same(w[2], "opp")
  }

  /// `<hart> <path> opp clock <service> <id> supply <service> <regulator>
  /// points <hz>/<uV> ...`; nil for a CPU whose clock's driver doesn't
  /// run, with no points, or with a supply whose driver doesn't run (its
  /// voltage couldn't follow its rate), and for any other line.
  public static func parse(_ line: String) -> TreeCPUControl? {
    let w = words(line)
    guard w.count >= 11, same(w[2], "opp"), same(w[3], "clock"), same(w[6], "supply"), same(w[9], "points"),
      let hart = UInt64(w[0]), !same(w[4], "-"), let id = UInt32(w[5])
    else { return nil }
    var supply: Supply? = nil
    if !same(w[8], "-") {
      guard !same(w[7], "-") else { return nil }
      supply = Supply(service: w[7], regulator: w[8])
    }
    var points: [Point] = []
    for p in w[10...] {
      let parts = p.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
      guard parts.count == 2, let hz = UInt64(parts[0]), let uv = UInt32(parts[1]), hz > 0 else { return nil }
      points.append(Point(hz: hz, microvolts: uv))
    }
    guard !points.isEmpty else { return nil }
    return TreeCPUControl(hart: hart, clockService: w[4], clockID: id, supply: supply, points: points)
  }
}

/// A command to a driver's `ctl`, by the driver's service.
public struct DriverWrite: Equatable, Sendable {
  public var service: String
  public var command: String
  public init(_ service: String, _ command: String) {
    self.service = service
    self.command = command
  }
}

/// The CPUs one clock drives, which move together: a frequency domain.
public struct ClockDomain: Equatable, Sendable {
  public var cpu: TreeCPUControl
  public var harts: [UInt64]

  public init(cpu: TreeCPUControl, harts: [UInt64]) {
    self.cpu = cpu
    self.harts = harts
  }

  /// Each clock's CPUs, the first's points taken for all.
  public static func group(_ cpus: [TreeCPUControl]) -> [ClockDomain] {
    var out: [ClockDomain] = []
    for c in cpus {
      if let i = out.firstIndex(where: { same($0.cpu.clockService, c.clockService) && $0.cpu.clockID == c.clockID }) {
        out[i].harts.append(c.hart)
      } else {
        out.append(ClockDomain(cpu: c, harts: [c.hart]))
      }
    }
    return out
  }

  /// The point for `step` of `steps`: the fastest at or below the rate as
  /// far from the slowest's toward the fastest's as the step is from 0
  /// toward `steps`, as a CPPC level is.
  public func point(_ step: Int, of steps: Int) -> TreeCPUControl.Point {
    let p = cpu.points
    guard let first = p.first, let last = p.last else { return TreeCPUControl.Point(hz: 0, microvolts: 0) }
    guard steps > 0 else { return last }
    let s = UInt64(max(0, min(step, steps)))
    let ceiling = first.hz + (last.hz - first.hz) * s / UInt64(steps)
    return p.last(where: { $0.hz <= ceiling }) ?? first
  }

  /// The writes that move `domains` from step `from` to `to`, in order:
  /// each supply raised to the most its domains then need, then each
  /// clock, then each supply lowered to it; a voltage before the clock it
  /// lets run faster, a clock slowed before the voltage drops
  /// (spacemit-k1 14 §14.5). From nil, as firmware left them, each
  /// supply first goes to the most any point needs, unless `present`
  /// reads it there or above.
  public static func plan(_ domains: [ClockDomain], from: Int?, to: Int, steps: Int,
                          present: (TreeCPUControl.Supply) -> UInt32? = { _ in nil }) -> [DriverWrite] {
    var supplies: [TreeCPUControl.Supply] = []
    for d in domains {
      guard let s = d.cpu.supply, !supplies.contains(where: { $0.isSame(s) }) else { continue }
      supplies.append(s)
    }
    func need(_ s: TreeCPUControl.Supply, _ step: Int) -> UInt32 {
      domains.filter { $0.cpu.supply?.isSame(s) ?? false }.map { $0.point(step, of: steps).microvolts }.max() ?? 0
    }
    var raise: [DriverWrite] = [], lower: [DriverWrite] = [], clocks: [DriverWrite] = []
    for s in supplies {
      let v = need(s, to), write = DriverWrite(s.service, "voltage \(s.regulator) \(v)")
      guard let from else {
        // Firmware's clocks may be any point's: first the most any needs,
        // unless the supply is already above it.
        let most = domains.filter { $0.cpu.supply?.isSame(s) ?? false }.flatMap { $0.cpu.points }.map { $0.microvolts }
          .max() ?? v
        if let now = present(s), now >= most {
          if v < now { lower.append(write) }
          continue
        }
        raise.append(DriverWrite(s.service, "voltage \(s.regulator) \(most)"))
        if v < most { lower.append(write) }
        continue
      }
      if v > need(s, from) { raise.append(write) }
      if v < need(s, from) { lower.append(write) }
    }
    for d in domains {
      let p = d.point(to, of: steps)
      if let from, d.point(from, of: steps) == p { continue }
      clocks.append(DriverWrite(d.cpu.clockService, "clock \(d.cpu.clockID) rate \(p.hz)"))
    }
    return raise + clocks + lower
  }
}
