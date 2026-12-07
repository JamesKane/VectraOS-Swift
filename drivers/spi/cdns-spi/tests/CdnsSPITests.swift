// SPDX-License-Identifier: BSD-3-Clause

// The Sky1's SPI controller as bin/cdns-spi drives it: its configuration
// word and divider, what it refuses, and a transfer through a controller
// of the test's own, whose FIFOs hold what the real one's would.

import CdnsSPI
import Testing

@Test func theConfigurationWordSelectsOneLineLowAndHoldsTheMode() {
  // Host mode, software chip select, none selected, divided by 4.
  #expect(CdnsSPI.idle == 1 | 1 << 3 | 0xF << 10 | 1 << 14)
  #expect(CdnsSPI.control(mode: 0, divider: 1, select: 0) >> 10 & 0xF == 0b1110)
  #expect(CdnsSPI.control(mode: 0, divider: 1, select: 1) >> 10 & 0xF == 0b1101)
  #expect(CdnsSPI.control(mode: 0, divider: 1, select: 3) >> 10 & 0xF == 0b0111)
  #expect(CdnsSPI.control(mode: 0, divider: 1, select: 4) >> 10 & 0xF == 0xF)
  // CPHA is the mode's bit 0 and CR's bit 2; CPOL the mode's bit 1, CR's 1.
  #expect(CdnsSPI.control(mode: 1, divider: 1, select: nil) == CdnsSPI.idle | 1 << 2)
  #expect(CdnsSPI.control(mode: 2, divider: 1, select: nil) == CdnsSPI.idle | 1 << 1)
  #expect(CdnsSPI.control(mode: 0, divider: 7, select: nil) >> 3 & 7 == 7)
}

@Test func theDividerNeverRunsADeviceFasterThanItAsked() {
  #expect(CdnsSPI.clock(reference: 100_000_000, speed: 25_000_000) == CdnsSPI.Clock(divider: 1, rate: 25_000_000))
  #expect(CdnsSPI.clock(reference: 100_000_000, speed: 100_000_000) == CdnsSPI.Clock(divider: 1, rate: 25_000_000))
  #expect(CdnsSPI.clock(reference: 100_000_000, speed: 24_999_999) == CdnsSPI.Clock(divider: 2, rate: 12_500_000))
  // A quarter of a hertz over is over.
  #expect(CdnsSPI.clock(reference: 100_000_001, speed: 25_000_000)?.divider == 2)
  #expect(CdnsSPI.clock(reference: 100_000_000, speed: 500_000) == CdnsSPI.Clock(divider: 7, rate: 390_625))
  // A 200 MHz reference can't go below 781 kHz: 500 kHz is refused.
  #expect(CdnsSPI.clock(reference: 200_000_000, speed: 500_000) == nil)
  #expect(CdnsSPI.slowest(reference: 200_000_000) == 781_250)
  #expect(CdnsSPI.clock(reference: 200_000_000, speed: 781_250)?.divider == 7)
  #expect(CdnsSPI.slowest(reference: 100_000_001) == 390_626)
  #expect(CdnsSPI.clock(reference: 0, speed: 1) == nil && CdnsSPI.clock(reference: 1, speed: 0) == nil)
}

@Test func aTransferItCantMakeIsRefusedByName() {
  func why(select: UInt32? = 0, speed: UInt32 = 1_000_000, mode: UInt32 = 0, bits: UInt32 = 8,
           length: Int = 4) -> CdnsSPI.Failure? {
    do throws(CdnsSPI.Failure) {
      _ = try CdnsSPI.plan(select: select, speed: speed, mode: mode, bits: bits, length: length, selects: 2,
                           reference: 100_000_000)
      return nil
    } catch {
      return error
    }
  }
  #expect(why() == nil && why(select: 1, mode: 3, length: CdnsSPI.longest) == nil && why(select: nil) == nil)
  #expect(why(select: 2) == .noChipSelect)
  #expect(why(bits: 16) == .wordSize && why(bits: 32) == .wordSize && why(bits: 7) == .wordSize)
  #expect(why(mode: 4) == .badMode && why(mode: 8) == .badMode)
  #expect(why(length: CdnsSPI.longest + 1) == .tooLong)
  #expect(why(speed: 100_000) == .tooSlow && why(speed: 0) == .tooSlow)
}

@Test func theFIFOsDepthIsOneMoreThanTheThresholdReadsBack() {
  #expect(CdnsSPI.depth(readBack: 127) == 128 && CdnsSPI.depth(readBack: 255) == 256)
  #expect(CdnsSPI.depth(readBack: 0) == nil && CdnsSPI.depth(readBack: 0xFFFF) == nil)
  #expect(CdnsSPI.depth(readBack: 0xFFFF_FFFF) == nil)
  #expect(CdnsSPI.window(depth: 128) == 127 && CdnsSPI.window(depth: 1) == 1)
}

@Test func aControllersPropertiesGiveItsChipSelects() {
  #expect(CdnsSPI.selects(properties: "fifo-width 32\nnum-cs 2\n") == 2)
  #expect(CdnsSPI.selects(properties: "") == 4 && CdnsSPI.selects(properties: "num-cs 0\n") == 4)
  #expect(CdnsSPI.selects(properties: "num-cs 16\n") == 4)
  // A decoder on the board isn't driven: no chip select at all.
  #expect(CdnsSPI.selects(properties: "num-cs 2\nis-decoded-cs 1\n") == 0)
  #expect(CdnsSPI.firstNumber("250 fch_spi0_apb\n") == 250 && CdnsSPI.firstNumber("") == nil)
  let status = "clocks 3\nclock 250 rate 100000000\nclock 251 rate 0x5f5e100\n"
  #expect(CdnsSPI.clockRate(status: status, id: 250) == 100_000_000)
  #expect(CdnsSPI.clockRate(status: status, id: 251) == 100_000_000)
  #expect(CdnsSPI.clockRate(status: status, id: 249) == nil)
  #expect(CdnsSPI.clockRate(status: "clock 250 rate 0\n", id: 250) == nil)
}

/// A controller with MOSI joined to MISO: a word pushed to TXD comes back
/// in RXD at a later look, while the controller is enabled and `clocking`.
/// It counts what a driver must not do.
final class Fake {
  let depth: Int
  var clocking = true
  var fault = false
  var cr: UInt32 = 0
  var enabled = false
  var tx: [UInt8] = []
  var rx: [UInt8] = []
  /// CR at each word pushed.
  var pushedWith: [UInt32] = []
  /// Each word shifted out, and CR as it was.
  var shifted: [(word: UInt8, cr: UInt32)] = []
  var overflowed = false
  var configuredWhileEnabled = false

  init(depth: Int) { self.depth = depth }

  /// One word shifted out and back.
  func tick() {
    guard enabled, clocking, !tx.isEmpty else { return }
    if rx.count == depth { overflowed = true }
    let word = tx.removeFirst()
    shifted.append((word, cr))
    rx.append(word)
  }

  func load(_ o: Int) -> UInt32 {
    switch o {
    case CdnsSPI.isr:
      tick()
      var s: UInt32 = fault ? CdnsSPI.Interrupt.modeFault : 0
      if !rx.isEmpty { s |= CdnsSPI.Interrupt.rxNotEmpty }
      if tx.isEmpty { s |= CdnsSPI.Interrupt.txBelow }
      return s
    case CdnsSPI.rxd: return rx.isEmpty ? 0 : UInt32(rx.removeFirst())
    case CdnsSPI.cr: return cr
    default: return 0
    }
  }

  func store(_ o: Int, _ v: UInt32) {
    switch o {
    case CdnsSPI.enable: enabled = v & 1 != 0
    case CdnsSPI.cr:
      // The mode and divider change only while disabled.
      if enabled && (v ^ cr) & 0x3E != 0 { configuredWhileEnabled = true }
      cr = v
    case CdnsSPI.txd:
      if tx.count >= depth - 1 && depth > 1 { overflowed = true }
      tx.append(UInt8(truncatingIfNeeded: v))
      pushedWith.append(cr)
    default: break
    }
  }

  func exchange(_ write: [UInt8], select: UInt32? = 1, mode: UInt32 = 3, patience: Int = 1000)
    throws(CdnsSPI.Failure) -> [UInt8]
  {
    var left = patience
    return try CdnsSPI.exchange(write: write, select: select, mode: mode, divider: 5, depth: depth,
                                load: { self.load($0) }, store: { self.store($0, $1) },
                                pause: {
                                  left -= 1
                                  return left > 0
                                },
                                settle: {})
  }
}

@Test func aTransferLongerThanTheFIFOIsFullDuplexAndNeverFillsIt() throws {
  let fake = Fake(depth: 8)
  let sent = CdnsSPI.pattern(100)
  // What was left in the FIFO from before isn't taken for this one's.
  fake.rx = [0xEE, 0xEE]
  let read = try fake.exchange(sent)
  #expect(read == sent)
  #expect(!fake.overflowed && !fake.configuredWhileEnabled)
  // Every word went out with chip select 1 low and mode 3; after it, none
  // is selected and the controller is off.
  let selected = CdnsSPI.control(mode: 3, divider: 5, select: 1)
  #expect(fake.pushedWith.count == 100 && fake.pushedWith.allSatisfy { $0 == selected })
  #expect(fake.cr == CdnsSPI.control(mode: 3, divider: 5, select: nil) && !fake.enabled)
  // The next one's settings are its own.
  _ = try fake.exchange([1, 2], select: 0, mode: 0)
  #expect(fake.pushedWith.last == CdnsSPI.control(mode: 0, divider: 5, select: 0))
  #expect(!fake.configuredWhileEnabled)
}

@Test func aControllerThatDoesntClockTimesOutAndDeselects() {
  let fake = Fake(depth: 8)
  fake.clocking = false
  var why: CdnsSPI.Failure?
  do throws(CdnsSPI.Failure) {
    _ = try fake.exchange([1, 2, 3], patience: 20)
  } catch {
    why = error
  }
  #expect(why == .timedOut)
  #expect(fake.cr >> 10 & 0xF == 0xF && !fake.enabled)
}

@Test func aTimedOutTransfersWordsNeverReachTheNextOnesChip() throws {
  let fake = Fake(depth: 8)
  fake.clocking = false
  #expect(throws: CdnsSPI.Failure.timedOut) { try fake.exchange([1, 2, 3], select: 0, patience: 20) }
  // Still not clocking: the words can't leave, and no chip is selected
  // behind them.
  let before = fake.pushedWith.count
  #expect(throws: CdnsSPI.Failure.stuck) { try fake.exchange([9, 9]) }
  #expect(fake.pushedWith.count == before && fake.cr >> 10 & 0xF == 0xF)
  // Clocking again: they go out with no chip selected, then the next
  // transfer reads only its own.
  fake.clocking = true
  #expect(try fake.exchange([9, 9]) == [9, 9])
  for s in fake.shifted where s.word != 9 { #expect(s.cr >> 10 & 0xF == 0xF) }
  #expect(fake.shifted.count == 5)
}

@Test func aModeFaultEndsTheTransferAndDrainsWhatWasQueuedWithNoChipSelected() {
  let fake = Fake(depth: 8)
  fake.fault = true
  var why: CdnsSPI.Failure?
  do throws(CdnsSPI.Failure) {
    _ = try fake.exchange([1, 2, 3])
  } catch {
    why = error
  }
  #expect(why == .modeFault)
  #expect(fake.tx.isEmpty && fake.rx.isEmpty)
  #expect(fake.cr >> 10 & 0xF == 0xF && !fake.enabled)
}

@Test func aResetMasksDrainsAndLeavesItDisabledAtRest() {
  let fake = Fake(depth: 4)
  fake.enabled = true
  fake.rx = [1, 2, 3]
  CdnsSPI.reset(depth: 4, load: { fake.load($0) }, store: { fake.store($0, $1) })
  #expect(fake.rx.isEmpty && !fake.enabled && fake.cr == CdnsSPI.idle)
}

@Test func theLoopbacksCommandAndItsVerdict() {
  typealias L = CdnsSPI.Loopback
  #expect(L.parse("loopback none") == L(select: nil, speed: 1_000_000, mode: 0))
  #expect(L.parse("loopback 1 5000000 3") == L(select: 1, speed: 5_000_000, mode: 3))
  #expect(L.parse("loopback") == nil && L.parse("loopback x") == nil && L.parse("loopback 0 fast") == nil)
  #expect(L.parse("loopback 0 1000000 0 8") == nil && L.parse("transfer 0") == nil)
  let sent = CdnsSPI.pattern(64)
  #expect(sent.count == 64 && sent[0] == 0x5A && sent[1] == 0x7F)
  #expect(CdnsSPI.matching(sent, sent) == 64)
  // A line stuck high or low matches almost nothing.
  #expect(CdnsSPI.matching(sent, [UInt8](repeating: 0xFF, count: 64)) <= 1)
  #expect(CdnsSPI.matching(sent, [UInt8](repeating: 0, count: 64)) <= 1)
  #expect(CdnsSPI.hexBytes([0x00, 0x5A, 0xFF]) == "00 5a ff" && CdnsSPI.hexBytes(sent, count: 2) == "5a 7f")
  #expect(CdnsSPI.timeLimit(length: 100, rate: 800_000) == 101_000_000)
}
