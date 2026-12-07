// SPDX-License-Identifier: BSD-3-Clause

// The Realtek RTS5453H USB-C power-delivery controller (rts5453(3)) as
// bin/rts5453 reads it over its I2C bus. The chip runs CC detection, power
// delivery and DisplayPort alternate mode by itself; the host reads six
// bytes of status at register 0x5F and writes nothing but the acknowledge
// at 0x50 (chinese-wall's sky1-peripherals 04 §4.3 to §4.5). Here too: its
// interrupt line, which the board's two chips share, and how long to wait
// before watching it again while it is held low.

/// The registers, and what is written and read there.
public enum RTS5453 {
  public static let statusRegister: UInt8 = 0x5F
  public static let statusLength = 6
  public static let acknowledgeRegister: UInt8 = 0x50

  /// The write that acknowledges: the register, the count of the bytes
  /// that follow, the interrupt's bit, and the HPD IRQ's where `hpdIRQ`.
  public static func acknowledge(hpdIRQ: Bool) -> [UInt8] {
    [acknowledgeRegister, 0x02, 0x04, hpdIRQ ? 0x20 : 0x00]
  }

  /// A port's index by its chip's address, where `_DSD` gives no `id`
  /// (the Orange Pi 6 Plus's wiring).
  public static func port(address: UInt32) -> Int? {
    switch address {
    case 0x30: return 0
    case 0x31: return 1
    default: return nil
    }
  }

  /// The `id` among `/dev/acpi/properties`'s `name value` lines.
  public static func id(properties: String) -> Int? {
    for line in properties.utf8.split(separator: 0x0A) {
      let w = line.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      if w.count == 2, w[0].utf8.elementsEqual("id".utf8) { return Int(w[1]) }
    }
    return nil
  }

  /// `05 32 81 01 00 00`: the bytes in hexadecimal, space apart.
  public static func dump(_ bytes: [UInt8]) -> String {
    let digits: [UInt8] = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for b in bytes {
      if !out.isEmpty { out.append(0x20) }
      out.append(digits[Int(b >> 4)])
      out.append(digits[Int(b & 0xF)])
    }
    return String(decoding: out, as: UTF8.self)
  }
}

public enum PowerRole: Equatable, Sendable {
  case source, sink

  public var name: String { self == .source ? "source" : "sink" }
}

/// The six bytes of register 0x5F.
public struct PortStatus: Equatable, Sendable {
  public let raw: [UInt8]

  /// nil unless there are six.
  public init?(_ raw: [UInt8]) {
    guard raw.count == RTS5453.statusLength else { return nil }
    self.raw = raw
  }

  public var attached: Bool { raw[1] != 0 || raw[2] != 0 }
  public var flipped: Bool { raw[1] & 1 << 1 != 0 }
  public var usb2: Bool { raw[1] & 1 << 4 != 0 }
  public var usb3: Bool { raw[1] & 1 << 5 != 0 }
  /// The port is the USB device, where it has a data connection.
  public var isDevice: Bool { raw[1] & 1 << 7 != 0 }
  public var dp: Bool { raw[2] & 1 << 0 != 0 }
  public var debugAccessory: Bool { raw[2] & 1 << 4 != 0 }
  public var hpdIRQ: Bool { raw[2] & 1 << 6 != 0 }
  /// HPD high: only with DisplayPort entered.
  public var hpd: Bool { dp && raw[2] & 1 << 7 != 0 }
  /// nil: the byte says neither, and the role is what it was.
  public var power: PowerRole? {
    switch raw[3] & 0x3 {
    case 1: return .source
    case 2: return .sink
    default: return nil
    }
  }

  /// DisplayPort's lanes: two beside USB 3, else all four.
  public var lanes: Int { dp ? (usb3 ? 2 : 4) : 0 }

  /// Which way up the plug is, where the SuperSpeed lanes are in use.
  public var orientation: String {
    guard usb3 || dp else { return "none" }
    return flipped ? "reversed" : "normal"
  }

  public var mode: String {
    if dp { return usb3 ? "usb3+dp" : "dp" }
    return usb3 ? "usb" : "safe"
  }

  public var usb: String {
    if usb2 { return usb3 ? "usb2+usb3" : "usb2" }
    return usb3 ? "usb3" : "none"
  }

  public var dataRole: String {
    guard usb2 || usb3 else { return "none" }
    return isDevice ? "device" : "host"
  }

  /// What byte 0 is, held against the guess that it counts the bytes after
  /// it. It is never used to decode.
  public var lengthByte: String {
    let after = RTS5453.statusLength - 1
    return "byte0 \(raw[0])" + (Int(raw[0]) == after ? ", the count of the \(after) after it" : ", not the count of the \(after) after it")
  }
}

/// A port as it was last read.
public struct Port: Equatable, Sendable {
  public let index: Int?
  public private(set) var status: PortStatus?
  public private(set) var power: PowerRole?
  /// The reads under an interrupt that found an HPD IRQ.
  public private(set) var hpdIRQs = 0

  public init(index: Int?) { self.index = index }

  /// Takes a status read; whether its bytes differ from the last.
  /// `interrupted`: read after an interrupt, whose HPD IRQ is counted.
  public mutating func take(_ s: PortStatus, interrupted: Bool) -> Bool {
    let changed = status != s
    status = s
    if let p = s.power { power = p }
    if !s.attached { power = nil }
    if interrupted && s.hpdIRQ { hpdIRQs += 1 }
    return changed
  }

  /// `events`, and the head of `status`: a `name value` line each.
  public var text: String {
    var out = "port unknown\n"
    if let index { out = "port \(index)\n" }
    guard let s = status else { return out + "unread\n" }
    out += "attached " + (s.attached ? "yes" : "no") + "\n"
    out += "orientation " + s.orientation + "\n"
    out += "usb " + s.usb + "\n"
    out += "data-role " + s.dataRole + "\n"
    out += "dp " + (s.dp ? "yes" : "no") + "\n"
    out += "dp-lanes \(s.lanes)\n"
    out += "mode " + s.mode + "\n"
    out += "hpd " + (s.hpd ? "high" : "low") + "\n"
    out += "hpd-irqs \(hpdIRQs)\n"
    out += "power-role " + (power?.name ?? "unknown") + "\n"
    out += "debug-accessory " + (s.debugAccessory ? "yes" : "no") + "\n"
    out += "raw " + RTS5453.dump(s.raw) + "\n"
    return out
  }
}

/// The chip's interrupt line, from its `gpio int` link: one pin, then the
/// `GpioInt` descriptor's flags word (bit 0 edge, bits 1-2 polarity, 0
/// high, 1 low, 2 both; bit 3 shared, bit 4 wake). The chip holds its line
/// low until it is acknowledged, so it is watched as a low level whatever
/// the word says. cdns-gpio's own flags cell is not that word: its bit 0
/// is active low.
public struct InterruptLine: Equatable, Sendable {
  public let pin: UInt32
  public let flags: UInt32

  public init?(cells: [UInt32]) {
    guard cells.count == 2 else { return nil }
    pin = cells[0]
    flags = cells[1]
  }

  /// The cells cdns-gpio's `events` names the line by: active low.
  public var cells: [UInt32] { [pin, 1] }

  /// The command to its provider's `ctl`.
  public var watch: String { "gpio \(pin) 1 watch low\n" }

  /// Whether the descriptor says level, active low, too.
  public var describedAsLevelLow: Bool { flags & 0x7 == 0x2 }

  public var text: String {
    "gpio \(pin), watched level low; the connection's flags \(flags)"
      + (describedAsLevelLow ? " (level, active low)" : " (not level, active low)")
  }
}

/// How long to wait before watching the line again. Both chips of a board
/// pull one line low, so it can stay low for the other's sake (or for a
/// driver that isn't serving it), and a level watch of a low line fires at
/// once. While it is still low after a service, the wait doubles from
/// `first` to `longest`; a change of this chip's status starts it again,
/// and a line seen high ends it.
public struct Backoff: Equatable, Sendable {
  public static let first: Int64 = 10_000_000
  public static let longest: Int64 = 1_000_000_000

  /// Nanoseconds.
  public private(set) var delay: Int64 = 0

  public init() {}

  public mutating func next(lineActive: Bool, changed: Bool, failed: Bool) -> Int64 {
    if !lineActive && !failed {
      delay = 0
    } else if changed || delay == 0 {
      delay = Backoff.first
    } else {
      delay = min(delay * 2, Backoff.longest)
    }
    return delay
  }
}

/// A chip that no longer answers its address is left alone: after `limit`
/// transfers in a row that nothing acknowledged, its line isn't watched.
public struct Presence: Equatable, Sendable {
  public static let limit = 8
  public private(set) var unanswered = 0

  public init() {}

  public var gone: Bool { unanswered >= Presence.limit }

  /// A transfer's end: `noDevice` if nothing acknowledged the address.
  public mutating func transfer(noDevice: Bool) {
    unanswered = noDevice ? unanswered + 1 : 0
  }
}
