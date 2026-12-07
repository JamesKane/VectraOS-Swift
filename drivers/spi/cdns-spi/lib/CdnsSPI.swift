// SPDX-License-Identifier: BSD-3-Clause

// The CIX Sky1's SPI controller (cdns-spi(3)), Cadence's r1p6, as
// bin/cdns-spi drives it: its registers, the divider that makes the bus's
// clock from the reference's, the configuration word of a transfer, and
// the transfer itself, over whatever loads and stores the registers (a
// host test gives it a controller of its own). Registers and sequences are
// the hardware's (chinese-wall's sky1-peripherals 03). Words are 8 bits.

public enum CdnsSPI {
  public static let cr = 0x00, isr = 0x04, ier = 0x08, idr = 0x0C, imr = 0x10, enable = 0x14
  public static let txd = 0x1C, rxd = 0x20, threshold = 0x28
  /// The registers' extent.
  public static let size = 0x2C
  /// The chip selects the controller has at most.
  public static let chipSelects: UInt32 = 4
  /// The bytes one transfer moves at most.
  public static let longest = 4096

  public enum Configuration {
    public static let host: UInt32 = 1 << 0, cpol: UInt32 = 1 << 1, cpha: UInt32 = 1 << 2
    public static let manualSelect: UInt32 = 1 << 14
    public static let dividerShift: UInt32 = 3, selectShift: UInt32 = 10
    /// The chip-select field with no line asserted.
    public static let none: UInt32 = 0xF
  }

  public enum Interrupt {
    public static let modeFault: UInt32 = 1 << 1, txBelow: UInt32 = 1 << 2, txFull: UInt32 = 1 << 3
    public static let rxNotEmpty: UInt32 = 1 << 4
    /// Every interrupt, to mask or clear.
    public static let all: UInt32 = 0x7F
  }

  /// The CR of a transfer: host mode, the chip select driven by software,
  /// `mode` (CPHA in bit 0, CPOL in bit 1), `divider` (1...7) and the
  /// line `select` asserted, low (nil: none).
  public static func control(mode: UInt32, divider: UInt32, select: UInt32?) -> UInt32 {
    var field = Configuration.none
    if let select, select < chipSelects { field &= ~(UInt32(1) << select) }
    var v = Configuration.host | Configuration.manualSelect
    if mode & 2 != 0 { v |= Configuration.cpol }
    if mode & 1 != 0 { v |= Configuration.cpha }
    return v | (divider & 7) << Configuration.dividerShift | field << Configuration.selectShift
  }

  /// CR at rest: mode 0, divided by 4, no chip selected.
  public static let idle = control(mode: 0, divider: 1, select: nil)

  /// A divider and the clock it makes from a reference of `reference` Hz.
  public struct Clock: Equatable, Sendable {
    public var divider: UInt32, rate: UInt32
    public init(divider: UInt32, rate: UInt32) {
      self.divider = divider
      self.rate = rate
    }
  }

  /// The fastest clock of reference / 2^(divider + 1), divider 1...7, that
  /// doesn't go over `speed`; nil where even the slowest does.
  public static func clock(reference: UInt32, speed: UInt32) -> Clock? {
    guard reference > 0, speed > 0 else { return nil }
    var d: UInt32 = 1
    while d <= 7 {
      if UInt64(reference) <= UInt64(speed) << (d + 1) { return Clock(divider: d, rate: reference >> (d + 1)) }
      d += 1
    }
    return nil
  }

  /// The slowest speed a transfer may ask for: the reference over 256,
  /// rounded up.
  public static func slowest(reference: UInt32) -> UInt32 { UInt32((UInt64(reference) + 255) / 256) }

  /// The FIFO's depth from what THLD reads back after 0xFFFF (one less
  /// than the depth); nil where the register doesn't answer as one.
  public static func depth(readBack: UInt32) -> Int? {
    guard readBack != 0, readBack < 0xFFFF else { return nil }
    return Int(readBack) + 1
  }

  /// Why a transfer is refused or failed.
  public enum Failure: Error, Equatable, Sendable {
    case noChipSelect, badMode, wordSize, tooSlow, tooLong, modeFault, timedOut
    /// Words of an earlier transfer won't leave the FIFO.
    case stuck

    public var text: String {
      switch self {
      case .noChipSelect: "no such chip select"
      case .badMode: "a mode it can't drive"
      case .wordSize: "a word size other than 8"
      case .tooSlow: "slower than its slowest divider"
      case .tooLong: "too long"
      case .modeFault: "mode fault"
      case .timedOut: "timed out"
      case .stuck: "words left in the FIFO won't go out"
      }
    }
  }

  /// What a transfer is made with, where the controller can make it:
  /// `selects` the chip selects it has, `select` nil for none (the
  /// driver's own checks; a client's transfer always names one).
  public static func plan(select: UInt32?, speed: UInt32, mode: UInt32, bits: UInt32, length: Int, selects: UInt32,
                          reference: UInt32) throws(Failure) -> Clock {
    if let select, select >= selects { throw .noChipSelect }
    if bits != 8 { throw .wordSize }
    if mode > 3 { throw .badMode }
    if length > longest { throw .tooLong }
    guard let c = clock(reference: reference, speed: speed) else { throw .tooSlow }
    return c
  }

  /// How long `length` bytes may take at `rate` Hz: their bits' time and
  /// 100 ms, in nanoseconds.
  public static func timeLimit(length: Int, rate: UInt32) -> Int64 {
    Int64(length) * 8 * 1_000_000_000 / Int64(max(rate, 1)) + 100_000_000
  }

  /// The words in flight at most: one short of the FIFO, so it is never
  /// full (the controller can drop a word written while it is).
  public static func window(depth: Int) -> Int { max(depth - 1, 1) }

  /// RXD read while it has words, at most `limit` of them: how many.
  @discardableResult
  public static func drain(limit: Int, load: (Int) -> UInt32) -> Int {
    var n = 0
    while n < limit && load(isr) & Interrupt.rxNotEmpty != 0 {
      _ = load(rxd)
      n += 1
    }
    return n
  }

  /// The controller disabled, its interrupts masked, what it received
  /// thrown away and CR at rest; left disabled.
  public static func reset(depth: Int, load: (Int) -> UInt32, store: (Int, UInt32) -> Void) {
    store(enable, 0)
    store(idr, Interrupt.all)
    drain(limit: depth * 2, load: load)
    store(isr, Interrupt.all)
    store(cr, idle)
    store(threshold, 1)
  }

  /// Queued words clocked out and thrown away, the controller enabled with
  /// no chip selected: whether the TX FIFO came empty (THLD 1, so below it
  /// is empty) and stayed quiet for ten waits. `settle` waits about 100 us,
  /// whatever time the transfer had.
  public static func flush(depth: Int, load: (Int) -> UInt32, settle: () -> Void) -> Bool {
    var quiet = 0
    var rounds = 0
    while rounds < depth + 100 {
      settle()
      let got = drain(limit: depth, load: load)
      if got == 0 && load(isr) & Interrupt.txBelow != 0 {
        quiet += 1
        if quiet >= 10 { return true }
      } else {
        quiet = 0
      }
      rounds += 1
    }
    return false
  }

  /// `write` clocked out and as many bytes clocked in, with `select`
  /// asserted throughout (nil: no chip), then deselected and disabled
  /// again, whatever happened. No chip is selected while the FIFO still
  /// holds another transfer's words. `pause` waits a moment for the bus and
  /// says whether the transfer still has time.
  public static func exchange(write: [UInt8], select: UInt32?, mode: UInt32, divider: UInt32, depth: Int,
                              load: (Int) -> UInt32, store: (Int, UInt32) -> Void,
                              pause: () -> Bool, settle: () -> Void) throws(Failure) -> [UInt8] {
    let rest = control(mode: mode, divider: divider, select: nil)
    // The mode and rate set while disabled, and the clock at its idle
    // level before the chip is selected.
    store(enable, 0)
    store(idr, Interrupt.all)
    drain(limit: depth * 2, load: load)
    store(isr, Interrupt.all)
    store(threshold, 1)
    store(cr, rest)
    store(enable, 1)
    if load(isr) & Interrupt.txBelow == 0 && !flush(depth: depth, load: load, settle: settle) {
      store(enable, 0)
      throw .stuck
    }
    store(cr, control(mode: mode, divider: divider, select: select))
    var out: [UInt8] = []
    out.reserveCapacity(write.count)
    var sent = 0
    var failed: Failure?
    let room = window(depth: depth)
    while out.count < write.count {
      while sent < write.count && sent - out.count < room {
        store(txd, UInt32(write[sent]))
        sent += 1
      }
      let s = load(isr)
      if s & Interrupt.modeFault != 0 {
        failed = .modeFault
        break
      }
      if s & Interrupt.rxNotEmpty != 0 {
        out.append(UInt8(truncatingIfNeeded: load(rxd)))
      } else if !pause() {
        failed = .timedOut
        break
      }
    }
    store(cr, rest)
    // Words still queued go out with no chip selected, so that none is left
    // to lead the next transfer.
    if failed != nil { _ = flush(depth: depth, load: load, settle: settle) }
    store(enable, 0)
    if let failed { throw failed }
    return out
  }

  /// The bytes of a loopback check: every value of a byte's bits somewhere,
  /// none the same as its neighbour, so a line stuck high or low or a bit
  /// slipped shows.
  public static func pattern(_ count: Int) -> [UInt8] {
    var out: [UInt8] = []
    var i = 0
    while i < count {
      out.append(UInt8(truncatingIfNeeded: i &* 37 &+ 0x5A))
      i += 1
    }
    return out
  }

  /// How many of `read` are what `sent` had in the same place.
  public static func matching(_ sent: [UInt8], _ read: [UInt8]) -> Int {
    var n = 0
    var i = 0
    while i < sent.count && i < read.count {
      if sent[i] == read[i] { n += 1 }
      i += 1
    }
    return n
  }

  /// The first `count` of `bytes` in hex, a space apart.
  public static func hexBytes(_ bytes: [UInt8], count: Int = 8) -> String {
    var out: [UInt8] = []
    let digits: [UInt8] = [48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 97, 98, 99, 100, 101, 102]
    var i = 0
    while i < bytes.count && i < count {
      if i > 0 { out.append(0x20) }
      out.append(digits[Int(bytes[i] >> 4)])
      out.append(digits[Int(bytes[i] & 15)])
      i += 1
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// A `ctl` command: `loopback SELECT [HZ [MODE]]`, SELECT a chip select
  /// or `none`.
  public struct Loopback: Equatable, Sendable {
    public var select: UInt32?
    public var speed: UInt32
    public var mode: UInt32
    public init(select: UInt32?, speed: UInt32 = 1_000_000, mode: UInt32 = 0) {
      self.select = select
      self.speed = speed
      self.mode = mode
    }

    public static func parse(_ line: String) -> Loopback? {
      let words = CdnsSPI.words(line)
      guard words.count >= 2, words.count <= 4, words[0].utf8.elementsEqual("loopback".utf8) else { return nil }
      var out = Loopback(select: nil)
      if !words[1].utf8.elementsEqual("none".utf8) {
        guard let s = UInt32(words[1]) else { return nil }
        out.select = s
      }
      if words.count > 2 {
        guard let s = UInt32(words[2]) else { return nil }
        out.speed = s
      }
      if words.count > 3 {
        guard let m = UInt32(words[3]) else { return nil }
        out.mode = m
      }
      return out
    }
  }

  /// The words of a line, split at spaces and the line's end.
  static func words(_ line: String) -> [String] {
    var out: [String] = []
    var word: [UInt8] = []
    for c in line.utf8 {
      if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
        if !word.isEmpty { out.append(String(decoding: word, as: UTF8.self)) }
        word = []
      } else {
        word.append(c)
      }
    }
    if !word.isEmpty { out.append(String(decoding: word, as: UTF8.self)) }
    return out
  }

  /// The number after `name` on a line of its own in a device's
  /// `properties`, decimal; nil where there is none.
  public static func property(_ name: String, in properties: String) -> UInt32? {
    for line in properties.utf8.split(separator: 0x0A) {
      let w = line.split(separator: 0x20)
      if w.count == 2 && w[0].elementsEqual(name.utf8) { return UInt32(String(decoding: w[1], as: UTF8.self)) }
    }
    return nil
  }

  /// The chip selects a controller's `properties` give it: `num-cs`, 1 to
  /// 4, else 4; none where it has an external decoder (`is-decoded-cs`),
  /// which isn't driven.
  public static func selects(properties: String) -> UInt32 {
    if let d = property("is-decoded-cs", in: properties), d != 0 { return 0 }
    guard let n = property("num-cs", in: properties), n >= 1 else { return chipSelects }
    return min(n, chipSelects)
  }

  /// The first number in `text` (the first clock's id in `clocks`).
  public static func firstNumber(_ text: String) -> UInt32? {
    let all = words(text)
    return all.isEmpty ? nil : UInt32(all[0])
  }

  /// The rate scmi(3)'s status gives clock `id`, from its `clock ID rate
  /// HZ` line (HZ in decimal or `0x` hex); nil where it has none.
  public static func clockRate(status: String, id: UInt32) -> UInt32? {
    for line in status.utf8.split(separator: 0x0A) {
      let w = words(String(decoding: line, as: UTF8.self))
      guard w.count >= 4, w[0].utf8.elementsEqual("clock".utf8), w[2].utf8.elementsEqual("rate".utf8),
        UInt32(w[1]) == id
      else { continue }
      let hex = w[3].utf8.starts(with: "0x".utf8)
      let rate = hex ? UInt32(String(decoding: w[3].utf8.dropFirst(2), as: UTF8.self), radix: 16) : UInt32(w[3])
      return rate == 0 ? nil : rate
    }
    return nil
  }
}
