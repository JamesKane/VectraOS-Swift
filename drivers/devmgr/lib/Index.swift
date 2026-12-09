// SPDX-License-Identifier: BSD-3-Clause

// The drivers' match records (M4h, after NeoVectra's drivers-on-demand
// sketch, docs/19 §6 there). Each driver's directory holds a
// `driver.manifest`, one directive a line, `#` starting a comment:
//
//     driver hda                 # first: the program, bootfs's bin/NAME
//     class audio                # its function class (drivers/CLASS)
//     match pci 8086:2668        # a PCI vendor and device
//     match pci-class 04.03      # a PCI class and subclass, or cc.ss.pp
//     match acpi PNP0B00         # an ACPI hardware id
//     match acpi-compatible PNP0C50   # an ACPI compatible id
//     match dt spacemit,k1-emac  # a devicetree compatible
//     fallback                   # a generic driver: any other's match wins
//     dma-bits 28                # its device's DMA address width
//     power-write 0x07000034 0x20000000   # a word devmgr writes last in its power-up graph
//     dma-window 0x90000000 0x80000000 0   # the physical memory it reaches, and that memory's first
//                                #   bus address, where firmware says nothing (D182)
//     sd F                       # a disk's sd(3) letter: /dev/sdF0, sdF1, ...
//     poweroff                   # its ctl takes `poweroff`: the machine off
//     coherence noncoherent SRC  # its device's DMA coherence as observed, and where
//     own-mmu                    # its device translates through tables the driver writes
//     firmware PATH              # a file of bootfs's lib/firmware its host may read (D164)
//     power-up graph             # devmgr powers its device up in its graph's order first
//     power-clocks NAME...       # ... turning on only these of its clocks
//     power-resets NAME...       # ... pulsing or releasing only these of its resets
//     reset-pulse US             # ... pulsing its resets, not only releasing them
//
// A device with no driver, left alone on purpose (D171), has a record of
// its own, which no program follows:
//
//     leave serial-console       # first: a name for the group
//     match acpi ARMH0011        # what it covers, as a driver's match
//     reason firmware's own      # why no driver serves it
//
// td collects them into bootfs's `etc/drivers`, and devmgr matches each
// device against the index as data: exact ids first (PCI vendor and
// device, ACPI hardware id), then compatible ids (ACPI's, or a devicetree
// node's, in the order the device lists them), then classes (with a
// programming interface before without), then a fallback driver's rules
// in the same order. The first level any driver matches at decides; two
// drivers there is an error and neither runs. td refuses an index in which
// two drivers share a rule.

import Directives
import PCI

/// A rule a driver matches devices by.
public enum MatchRule: Equatable, Sendable {
  case pci(vendor: UInt16, device: UInt16)
  case pciClass(UInt8, UInt8, progIF: UInt8?)
  case acpi(String)
  case acpiCompatible(String)
  case dt(String)
  /// An ACPI device by its namespace path, `*` standing for any bytes
  /// (`\_SB_.TZ*`): for a device with no hardware id. A `leave` record's only: a
  /// driver binds by what a device is, not where it sits.
  case acpiPath(String)
  /// An IOMMU unit by its register base, which is no device: a `leave`
  /// record's only, for a unit the kernel owns whole.
  case iommu(UInt64)

  public var description: String {
    func h(_ v: UInt32, _ n: Int) -> String {
      let s = String(v, radix: 16)
      return String(repeating: "0", count: max(0, n - s.utf8.count)) + s
    }
    switch self {
    case .pci(let v, let d): return "pci \(h(UInt32(v), 4)):\(h(UInt32(d), 4))"
    case .pciClass(let c, let s, let p):
      return "pci-class \(h(UInt32(c), 2)).\(h(UInt32(s), 2))" + (p.map { "." + h(UInt32($0), 2) } ?? "")
    case .acpi(let id): return "acpi \(id)"
    case .acpiCompatible(let id): return "acpi-compatible \(id)"
    case .dt(let id): return "dt \(id)"
    case .acpiPath(let p): return "acpi-path \(p)"
    case .iommu(let base): return "iommu \(String(base, radix: 16))"
    }
  }
}

public struct DriverManifest: Sendable {
  /// The launcher's `about` of devmgr's hosts with each line's group said as `drivers` (D218).
  public static func hostsAbout(_ launcherAbout: String) -> String {
    // By bytes: the Character view of a String needs Unicode tables that tier 0 doesn't link.
    var out: [UInt8] = []
    var fields: [[UInt8]] = [[]]
    func end() {
      if fields.count >= 5 {
        out += fields[0] + [9] + Array("drivers".utf8) + [9] + fields[2] + [9] + fields[3] + [9] + fields[4] + [10]
      }
      fields = [[]]
    }
    for b in launcherAbout.utf8 {
      if b == 10 {
        end()
      } else if b == 9 {
        fields.append([])
      } else {
        fields[fields.count - 1].append(b)
      }
    }
    if fields.count > 1 { end() }
    return String(decoding: out, as: UTF8.self)
  }

  /// What Inspector says of a host this driver runs for a device with `ids` (D218): the driver's own `describe`, else its class and
  /// the device's ids, else its class. No name of the vendor or the device: that is a table of someone else's data.
  public static func about(describe: String, deviceClass: String, ids: String) -> String {
    // A comment starts at a `#` and a line ends at a newline in the manifest a host is made from: neither is kept.
    func plain(_ s: String) -> String { String(decoding: s.utf8.filter { $0 != 0x23 && $0 != 0x0A }, as: UTF8.self) }
    if !describe.isEmpty { return plain(describe) }
    let kind = deviceClass.isEmpty ? "Device" : plain(deviceClass)
    let id = plain(ids)
    return id.isEmpty || id.utf8.elementsEqual("-".utf8) ? kind + " driver" : kind + " driver for " + id
  }

  /// The program, bootfs's `bin/NAME`.
  public var name: String
  public var deviceClass = ""
  /// `describe WORDS`: a sentence saying what the driver's device is, for Inspector (D218); empty for none.
  public var describe = ""
  public var rules: [MatchRule] = []
  public var fallback = false
  /// The device's DMA address width: its BTI is narrowed to it.
  public var addressBits: UInt32 = 64
  /// The physical memory its device reaches without an IOMMU, and the bus
  /// address of that memory's first byte (`dma-window CPU-BASE SIZE
  /// BUS-BASE`, D182): its passthrough BTI's window and bus offset.
  public var dmaWindow: DMAWindow?
  /// A block driver's sd(3) letter (D106): its units are /dev/sd<letter><n>.
  public var sdLetter = ""
  /// Its `ctl` takes `poweroff`, which turns the machine off: /dev/reboot's
  /// `poweroff` goes to it before the firmware.
  public var powerOff = false
  /// Its device's DMA coherence as observed, which wins over `_CCA`
  /// (`coherence coherent|noncoherent SOURCE...`), and where it was observed.
  public var coherence: Bool?
  public var coherenceSource = ""
  /// Its device translates through tables its driver writes (`own-mmu`):
  /// no IOMMU confines it, whatever the IORT names.
  public var ownMMU = false
  /// devmgr powers its device up before starting the driver (`power-up graph`),
  /// in its links' order (PowerOrder.swift), turning on only the clocks named
  /// by `power-clocks` (all of them where none), and pulsing each reset for
  /// `reset-pulse` microseconds where that is set.
  public var powerUp = false
  public var powerClocks: [String] = []
  /// `power-resets NAME...`: only these of its resets (all where none).
  public var powerResets: [String] = []
  public var resetPulse: UInt32?
  /// `power-write ADDRESS VALUE`: words devmgr writes last in its power-up,
  /// in order, to a register page no device's tables give (the Sky1's
  /// audio RCSU).
  public var powerWrites: [(address: UInt64, value: UInt32)] = []
  /// `firmware PATH`: the files of bootfs's `lib/firmware/` its driver may read,
  /// mounted read only at the host's /lib/firmware (D164).
  public var firmware: [String] = []
  /// Where it was read, for errors: "file:line".
  public var origin: String

  public init(name: String, origin: String) {
    self.name = name
    self.origin = origin
  }
}

/// Devices left alone on purpose (D171): what a `leave` record matches,
/// and why no driver serves them. A check over a board's description
/// (`vx dtc --check`, the board tests) takes an enabled device that
/// neither a driver nor one of these matches as a mistake.
public struct LeftAlone: Equatable, Sendable {
  public var name: String
  public var rules: [MatchRule] = []
  public var reason = ""
  public var origin: String

  public init(name: String, origin: String) {
    self.name = name
    self.origin = origin
  }

  public init(name: String, rules: [MatchRule], reason: String, origin: String = "") {
    self.name = name
    self.rules = rules
    self.reason = reason
    self.origin = origin
  }

  public static func == (a: LeftAlone, b: LeftAlone) -> Bool {
    same(a.name, b.name) && a.rules == b.rules && same(a.reason, b.reason)
  }
}

public struct IndexError: Error, Equatable, CustomStringConvertible, Sendable {
  public let description: String
  public init(_ description: String) { self.description = description }
}

/// What a device binds to.
public enum Binding: Equatable, Sendable {
  /// The index's driver `n`.
  case driver(Int)
  case none
  /// Two or more drivers match at the deciding level: none runs.
  case ambiguous([String])
}

public struct DriverIndex: Sendable {
  public var drivers: [DriverManifest] = []
  /// The `leave` records: devices no driver serves, on purpose.
  public var leftAlone: [LeftAlone] = []

  public init(drivers: [DriverManifest], leftAlone: [LeftAlone] = []) {
    self.drivers = drivers
    self.leftAlone = leftAlone
  }

  /// The directives a driver's manifest takes (driver(6)).
  public static let directives: [StaticString] = ["driver", "class", "describe", "fallback", "dma-bits", "dma-window", "sd", "poweroff", "coherence", "own-mmu", "power-up", "power-clocks", "power-resets", "power-write", "reset-pulse", "firmware", "leave", "reason", "match"]

  /// Manifests, one after another (a driver starts at its `driver` line),
  /// read as directives (D86).
  public init(text: String, file: String) throws(IndexError) {
    let read: [Directive]
    do throws(DirectiveError) { read = try Directives.read(Array(text.utf8), file: file, known: Self.directives) } catch {
      throw IndexError(error.description)
    }
    // Whether the record being read is a `leave` one.
    var leaving = false
    for d in read {
      let line = d.line, directive = d.name, rest = d.arguments
      func fail(_ what: String) -> IndexError { IndexError("\(file):\(line): \(what)") }
      if same(directive, "driver") {
        guard rest.count == 1, !rest[0].isEmpty else { throw fail("'driver' takes a program's name") }
        drivers.append(DriverManifest(name: rest[0], origin: "\(file):\(line)"))
        leaving = false
        continue
      }
      if same(directive, "leave") {
        guard rest.count == 1, !rest[0].isEmpty else { throw fail("'leave' takes a name") }
        leftAlone.append(LeftAlone(name: rest[0], origin: "\(file):\(line)"))
        leaving = true
        continue
      }
      guard !drivers.isEmpty || !leftAlone.isEmpty else { throw fail("'driver' must come first") }
      if leaving {
        let n = leftAlone.count - 1
        if same(directive, "match") {
          guard rest.count == 2 else { throw fail("'match' takes a kind and an id") }
          guard let rule = Self.rule(rest[0], rest[1]) else { throw fail("bad match '\(rest[0]) \(rest[1])'") }
          leftAlone[n].rules.append(rule)
        } else if same(directive, "reason") {
          guard !rest.isEmpty else { throw fail("'reason' takes the reason") }
          leftAlone[n].reason = Directives.join(rest[0...])
        } else {
          throw fail("'\(directive)' belongs to a driver; a 'leave' record takes 'match' and 'reason'")
        }
        continue
      }
      if same(directive, "reason") { throw fail("'reason' belongs to a 'leave' record") }
      guard !drivers.isEmpty else { throw fail("'driver' must come first") }
      let i = drivers.count - 1
      if same(directive, "class") {
        guard rest.count == 1 else { throw fail("'class' takes a class") }
        drivers[i].deviceClass = rest[0]
      } else if same(directive, "describe") {
        guard !rest.isEmpty else { throw fail("'describe' takes a sentence") }
        guard drivers[i].describe.isEmpty else { throw fail("a second 'describe'") }
        drivers[i].describe = rest.joined(separator: " ")
      } else if same(directive, "fallback") {
        guard rest.isEmpty else { throw fail("'fallback' takes nothing") }
        drivers[i].fallback = true
      } else if same(directive, "dma-bits") {
        guard rest.count == 1, let bits = Self.number(Array(rest[0].utf8), radix: 10), bits >= 12, bits <= 64 else {
          throw fail("'dma-bits' takes 12 to 64")
        }
        drivers[i].addressBits = bits
      } else if same(directive, "power-write") {
        guard rest.count == 2, let a = Self.wide(rest[0]), let v = Self.wide(rest[1]), a & 3 == 0, v <= 0xFFFF_FFFF else {
          throw fail("'power-write' takes a word's address and its value")
        }
        drivers[i].powerWrites.append((a, UInt32(v)))
      } else if same(directive, "dma-window") {
        guard rest.count == 3, let base = Self.wide(rest[0]), let size = Self.wide(rest[1]), let bus = Self.wide(rest[2]),
          size > 0, bus <= base, !base.addingReportingOverflow(size).overflow
        else {
          throw fail("'dma-window' takes a CPU base, a size and a bus base at or below the CPU base")
        }
        drivers[i].dmaWindow = DMAWindow(base: base, size: size, busBase: bus)
      } else if same(directive, "sd") {
        guard rest.count == 1, rest[0].utf8.count == 1, let c = rest[0].utf8.first, c >= 0x41, c <= 0x5A else {
          throw fail("'sd' takes a capital letter")
        }
        drivers[i].sdLetter = rest[0]
      } else if same(directive, "poweroff") {
        guard rest.isEmpty else { throw fail("'poweroff' takes nothing") }
        drivers[i].powerOff = true
      } else if same(directive, "coherence") {
        guard rest.count >= 2, same(rest[0], "coherent") || same(rest[0], "noncoherent") else {
          throw fail("'coherence' takes 'coherent' or 'noncoherent' and where it was observed")
        }
        drivers[i].coherence = same(rest[0], "coherent")
        drivers[i].coherenceSource = Directives.join(rest[1...])
      } else if same(directive, "own-mmu") {
        guard rest.isEmpty else { throw fail("'own-mmu' takes nothing") }
        drivers[i].ownMMU = true
      } else if same(directive, "power-up") {
        guard rest.count == 1, same(rest[0], "graph") else { throw fail("'power-up' takes 'graph'") }
        drivers[i].powerUp = true
      } else if same(directive, "power-clocks") {
        guard !rest.isEmpty else { throw fail("'power-clocks' takes clock names") }
        drivers[i].powerClocks += rest
      } else if same(directive, "power-resets") {
        guard !rest.isEmpty else { throw fail("'power-resets' takes reset names") }
        drivers[i].powerResets += rest
      } else if same(directive, "reset-pulse") {
        guard rest.count == 1, let us = Self.number(Array(rest[0].utf8), radix: 10), us > 0, us <= 100_000 else {
          throw fail("'reset-pulse' takes microseconds, 1 to 100000")
        }
        drivers[i].resetPulse = us
      } else if same(directive, "firmware") {
        guard rest.count == 1, Self.firmwarePath(Array(rest[0].utf8)) else { throw fail("'firmware' takes a path under lib/firmware") }
        guard !drivers[i].firmware.contains(where: { same($0, rest[0]) }) else { throw fail("'firmware \(rest[0])' twice") }
        drivers[i].firmware.append(rest[0])
      } else if same(directive, "match") {
        guard rest.count == 2 else { throw fail("'match' takes a kind and an id") }
        guard let rule = Self.rule(rest[0], rest[1]) else { throw fail("bad match '\(rest[0]) \(rest[1])'") }
        switch rule {
        case .acpiPath, .iommu: throw fail("only a 'leave' record matches by 'acpi-path' or 'iommu'")
        default: break
        }
        drivers[i].rules.append(rule)
      }
    }
    for d in drivers where d.rules.isEmpty { throw IndexError("\(d.origin): driver '\(d.name)' matches nothing") }
    for l in leftAlone {
      if l.rules.isEmpty { throw IndexError("\(l.origin): 'leave \(l.name)' matches nothing") }
      if l.reason.isEmpty { throw IndexError("\(l.origin): 'leave \(l.name)' gives no reason") }
    }
  }

  /// A path under a directory, as bytes: no leading slash, no empty, `.` or `..` part.
  static func firmwarePath(_ p: [UInt8]) -> Bool {
    guard !p.isEmpty else { return false }
    var part: [UInt8] = []
    for b in p + [0x2F] {
      if b == 0x2F {
        if part.isEmpty || part == [0x2E] || part == [0x2E, 0x2E] { return false }
        part = []
      } else { part.append(b) }
    }
    return true
  }

  /// `digits` as a number in `radix` (10 or 16), if they are all digits.
  /// A 64-bit number, decimal or `0x` hexadecimal.
  public static func wide(_ word: String) -> UInt64? {
    var digits = Array(word.utf8)
    var radix: UInt64 = 10
    if digits.count > 2, digits[0] == UInt8(ascii: "0"), digits[1] == UInt8(ascii: "x") || digits[1] == UInt8(ascii: "X") {
      digits.removeFirst(2)
      radix = 16
    }
    guard !digits.isEmpty, digits.count <= 16 else { return nil }
    var v: UInt64 = 0
    for b in digits {
      let d: UInt64
      switch b {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt64(b - UInt8(ascii: "0"))
      case UInt8(ascii: "a")...UInt8(ascii: "f") where radix == 16: d = UInt64(b - UInt8(ascii: "a")) + 10
      case UInt8(ascii: "A")...UInt8(ascii: "F") where radix == 16: d = UInt64(b - UInt8(ascii: "A")) + 10
      default: return nil
      }
      let (m, o1) = v.multipliedReportingOverflow(by: radix)
      let (a, o2) = m.addingReportingOverflow(d)
      guard !o1, !o2 else { return nil }
      v = a
    }
    return v
  }

  static func number(_ digits: [UInt8], radix: UInt32) -> UInt32? {
    guard !digits.isEmpty, digits.count <= 8 else { return nil }
    var v: UInt32 = 0
    for b in digits {
      let d: UInt32
      switch b {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt32(b - UInt8(ascii: "0"))
      case UInt8(ascii: "a")...UInt8(ascii: "f") where radix == 16: d = UInt32(b - UInt8(ascii: "a")) + 10
      case UInt8(ascii: "A")...UInt8(ascii: "F") where radix == 16: d = UInt32(b - UInt8(ascii: "A")) + 10
      default: return nil
      }
      v = v * radix + d
    }
    return v
  }

  static func rule(_ kind: String, _ id: String) -> MatchRule? {
    /// `id`'s parts between `separator`s, each `digits` hexadecimal digits.
    func hex(_ separator: UInt8, _ digits: [Int]) -> [UInt32]? {
      var parts: [[UInt8]] = [[]]
      for b in id.utf8 {
        if b == separator { parts.append([]) } else { parts[parts.count - 1].append(b) }
      }
      guard parts.count == digits.count else { return nil }
      var out: [UInt32] = []
      for (p, n) in zip(parts, digits) {
        guard p.count == n, let v = number(p, radix: 16) else { return nil }
        out.append(v)
      }
      return out
    }
    if same(kind, "pci") {
      guard let v = hex(UInt8(ascii: ":"), [4, 4]) else { return nil }
      return .pci(vendor: UInt16(v[0]), device: UInt16(v[1]))
    }
    if same(kind, "pci-class") {
      if let v = hex(UInt8(ascii: "."), [2, 2, 2]) { return .pciClass(UInt8(v[0]), UInt8(v[1]), progIF: UInt8(v[2])) }
      guard let v = hex(UInt8(ascii: "."), [2, 2]) else { return nil }
      return .pciClass(UInt8(v[0]), UInt8(v[1]), progIF: nil)
    }
    if same(kind, "acpi") { return id.isEmpty ? nil : .acpi(id) }
    if same(kind, "acpi-compatible") { return id.isEmpty ? nil : .acpiCompatible(id) }
    if same(kind, "dt") { return id.isEmpty ? nil : .dt(id) }
    if same(kind, "acpi-path") { return id.utf8.first == UInt8(ascii: "\\") ? .acpiPath(id) : nil }
    if same(kind, "iommu") {
      var v: UInt64 = 0
      let digits = Array(id.utf8)
      guard !digits.isEmpty, digits.count <= 16 else { return nil }
      for b in digits {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): v = v << 4 | UInt64(b - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): v = v << 4 | UInt64(b - UInt8(ascii: "a")) + 10
        default: return nil
        }
      }
      return .iommu(v)
    }
    return nil
  }

  /// Rules two drivers share, as errors (td refuses such an index). A
  /// fallback driver may share one with a driver that isn't: that's what
  /// it falls back from.
  public var conflicts: [String] {
    var out: [String] = []
    for (i, a) in drivers.enumerated() {
      for b in drivers[(i + 1)...] where !same(a.name, b.name) && a.fallback == b.fallback {
        for r in a.rules where b.rules.contains(r) {
          out.append("\(a.origin) and \(b.origin): '\(a.name)' and '\(b.name)' both match \(r.description)")
        }
      }
    }
    return out
  }

  /// How well `rule` matches `device`, lower first; nil if it doesn't.
  static func level(_ rule: MatchRule, _ device: Device) -> Int? {
    switch (rule, device.bus) {
    case (.pci(let v, let d), .pci(let f)): return f.vendor == v && f.device == d ? 0 : nil
    case (.acpi(let id), .acpi(let a)): return a.hid.map { same($0, id) } == true ? 0 : nil
    case (.acpiCompatible(let id), .acpi(let a)):
      return a.cids.firstIndex { same($0, id) }.map { 100 + $0 }
    case (.dt(let id), .dt(let d)):
      return d.compatibles.firstIndex { same($0, id) }.map { 100 + $0 }
    case (.acpiPath(let pattern), .acpi(let a)):
      return Self.glob(Array(pattern.utf8), Array(a.path.utf8)) ? 0 : nil
    case (.pciClass(let c, let s, let p), .pci(let f)):
      guard f.classCode == c && f.subclass == s else { return nil }
      guard let p else { return 300 }
      return f.progIF == p ? 200 : nil
    default: return nil
    }
  }

  /// The `leave` record that covers `device`, if one does.
  public func leftAlone(_ device: Device) -> LeftAlone? {
    leftAlone.first { l in l.rules.contains { Self.level($0, device) != nil } }
  }

  /// Whether `text` is `pattern`, each `*` standing for any bytes.
  static func glob(_ pattern: [UInt8], _ text: [UInt8]) -> Bool {
    var p = 0, t = 0, star = -1, mark = 0
    while t < text.count {
      if p < pattern.count, pattern[p] == UInt8(ascii: "*") {
        star = p
        mark = t
        p += 1
      } else if p < pattern.count, pattern[p] == text[t] {
        p += 1
        t += 1
      } else if star >= 0 {
        p = star + 1
        mark += 1
        t = mark
      } else {
        return false
      }
    }
    while p < pattern.count, pattern[p] == UInt8(ascii: "*") { p += 1 }
    return p == pattern.count
  }

  public func match(_ device: Device) -> Binding {
    var best: Int?
    var at: [Int] = []
    for (i, d) in drivers.enumerated() {
      guard let l = d.rules.compactMap({ Self.level($0, device) }).min() else { continue }
      let level = l + (d.fallback ? 1000 : 0)
      if best == nil || level < best! {
        best = level
        at = [i]
      } else if level == best! {
        at.append(i)
      }
    }
    switch at.count {
    case 0: return .none
    case 1: return .driver(at[0])
    default: return .ambiguous(at.map { drivers[$0].name })
    }
  }
}

/// Whether two strings have the same bytes (String's == needs Unicode
/// tables tier 0 doesn't link).
public func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

extension MatchRule {
  public static func == (a: MatchRule, b: MatchRule) -> Bool {
    switch (a, b) {
    case (.pci(let v1, let d1), .pci(let v2, let d2)): v1 == v2 && d1 == d2
    case (.pciClass(let c1, let s1, let p1), .pciClass(let c2, let s2, let p2)): c1 == c2 && s1 == s2 && p1 == p2
    case (.acpi(let x), .acpi(let y)), (.acpiCompatible(let x), .acpiCompatible(let y)), (.dt(let x), .dt(let y)),
      (.acpiPath(let x), .acpiPath(let y)):
      same(x, y)
    case (.iommu(let x), .iommu(let y)): x == y
    default: false
    }
  }
}

/// A device's DMA reach without an IOMMU (D182): the physical memory
/// [base, base + size) and the bus address of its first byte.
public struct DMAWindow: Equatable, Sendable {
  public var base: UInt64
  public var size: UInt64
  public var busBase: UInt64
  public init(base: UInt64, size: UInt64, busBase: UInt64) {
    self.base = base
    self.size = size
    self.busBase = busBase
  }
  /// The BTI's bus offset: a page's device address is its physical
  /// address less it.
  public var busOffset: UInt64 { base - busBase }
}
