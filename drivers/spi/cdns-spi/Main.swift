// SPDX-License-Identifier: BSD-3-Clause

// bin/cdns-spi (cdns-spi(3)): a CIX Sky1 SPI controller (Cadence r1p6,
// ACPI CIXH2001), its bus served to the devices on it (D212). devmgr
// turns its clock on and releases its reset before this starts (its
// record's `power-up graph`), grants its registers and mounts this tree
// at /dev/provider/SERVICE in the driver of each device on the bus:
//   bus     vectraos.spi's Bus: a full-duplex transfer with the device's
//           chip select, speed and mode, one at a time, polled through
//           the controller's FIFOs (CdnsSPI.swift)
//   ctl     `loopback SELECT [HZ [MODE]]`: a pattern out and back, for a
//           board with MOSI joined to MISO; the write fails unless it
//           comes back whole
//   status  how it was brought up, the FIFO's depth, the reference clock,
//           the check made at the start with no chip selected, the last
//           loopback, the transfers done and failed
// The reference clock's rate is asked of SCMI (/dev/scmi, by CLKT's id in
// /dev/acpi/clocks); the chip selects are the device's `num-cs`.

import DriverHost
import IPC
import Node
import SPIBus
import Sys

final class Controller: SPIBusIPC.BusHandler, @unchecked Sendable {
  let regs: Registers
  /// The reference clock's rate, in Hz.
  let reference: UInt32
  /// The chip selects it has.
  let selects: UInt32
  let lock = Lock()
  /// The FIFO's depth, 0 where the registers don't answer.
  var depth = 0
  var done = 0, failed = 0
  var last = "", looped = ""
  /// Pulses the controller's reset through its provider: whether it did.
  let pulse: () -> Bool

  init(_ regs: consuming Registers, reference: UInt32, selects: UInt32, pulse: @escaping () -> Bool) {
    self.regs = regs
    self.reference = reference
    self.selects = selects
    self.pulse = pulse
  }

  func reset() {
    CdnsSPI.reset(depth: max(depth, 1), load: { regs.load32($0) }, store: { regs.store32($0, $1) })
  }

  /// Probes the FIFO's depth and checks CR holds what is written to it;
  /// the lines for the status.
  func start() -> [String] {
    regs.store32(CdnsSPI.enable, 0)
    regs.store32(CdnsSPI.threshold, 0xFFFF)
    let readBack = regs.load32(CdnsSPI.threshold)
    regs.store32(CdnsSPI.threshold, 1)
    regs.store32(CdnsSPI.cr, CdnsSPI.idle)
    let cr = regs.load32(CdnsSPI.cr)
    guard let probed = CdnsSPI.depth(readBack: readBack), cr == CdnsSPI.idle else {
      return ["NOT RESPONDING: THLD reads \(hex(readBack)) after 0xffff, CR \(hex(cr)) (wrote \(hex(CdnsSPI.idle)))"]
    }
    depth = probed
    reset()
    return ["FIFO \(probed) deep (THLD read \(hex(readBack)))"]
  }

  /// One transfer on the controller, the lock held.
  func run(select: UInt32?, mode: UInt32, clock: CdnsSPI.Clock, write: [UInt8]) throws(CdnsSPI.Failure) -> [UInt8] {
    let deadline = Clock.monotonic() + CdnsSPI.timeLimit(length: write.count, rate: clock.rate)
    do throws(CdnsSPI.Failure) {
      return try CdnsSPI.exchange(
        write: write, select: select, mode: mode, divider: clock.divider, depth: depth,
        load: { regs.load32($0) }, store: { regs.store32($0, $1) },
        pause: {
          guard Clock.monotonic() < deadline else { return false }
          sleep(until: Clock.monotonic() + 10_000)
          return true
        },
        settle: { sleep(until: Clock.monotonic() + 100_000) })
    } catch {
      // The reset empties the FIFOs whatever the bus does.
      let status = regs.load32(CdnsSPI.isr)
      let pulsed = pulse()
      reset()
      last = error.text + " (ISR \(hex(status)), CR \(hex(regs.load32(CdnsSPI.cr)))"
      last += pulsed ? ", reset pulsed)" : ", its reset NOT pulsed)"
      throw error
    }
  }

  func transfer(chipSelect: UInt32, speed: UInt32, mode: UInt32, bits: UInt32, write: [UInt8])
    throws(SPIBusIPC.SPIError) -> [UInt8]
  {
    try lock.withLock { () throws(SPIBusIPC.SPIError) -> [UInt8] in
      guard depth > 0 else {
        failed += 1
        throw .notResponding
      }
      do throws(CdnsSPI.Failure) {
        let clock = try CdnsSPI.plan(select: chipSelect, speed: speed, mode: mode, bits: bits, length: write.count,
                                     selects: selects, reference: reference)
        if write.isEmpty { return [] }
        let read = try run(select: chipSelect, mode: mode, clock: clock, write: write)
        done += 1
        return read
      } catch {
        failed += 1
        // A failure on the bus has said more of itself already (`run`).
        if error != .timedOut && error != .modeFault && error != .stuck {
          last = "chip select \(chipSelect): \(error.text)"
        }
        throw Controller.wire(error)
      }
    }
  }

  static func wire(_ f: CdnsSPI.Failure) -> SPIBusIPC.SPIError {
    switch f {
    case .noChipSelect: .noChipSelect
    case .badMode: .badMode
    case .wordSize: .wordSize
    case .tooSlow: .tooSlow
    case .tooLong: .tooLong
    case .modeFault: .modeFault
    case .timedOut, .stuck: .timedOut
    }
  }

  /// The check made at the start: eight bytes at the slowest clock with no
  /// chip selected, so no device hears them.
  func selfCheck() -> String {
    lock.withLock {
      guard depth > 0 else { return "check not made" }
      let clock = CdnsSPI.Clock(divider: 7, rate: reference >> 8)
      do throws(CdnsSPI.Failure) {
        let read = try run(select: nil, mode: 0, clock: clock, write: CdnsSPI.pattern(8))
        return "check: 8 bytes with no chip selected at \(clock.rate) Hz completed, read " + CdnsSPI.hexBytes(read)
      } catch {
        return "CHECK FAILED: 8 bytes with no chip selected at \(clock.rate) Hz: \(error.text)"
      }
    }
  }

  /// `loopback`: 64 bytes out, which a jumper from MOSI to MISO brings
  /// back; whether they all did.
  func loopback(_ c: CdnsSPI.Loopback) -> Bool {
    lock.withLock {
      var named = "no chip select"
      if let s = c.select { named = "chip select \(s)" }
      let head = "loopback, \(named), mode \(c.mode): "
      guard depth > 0 else {
        looped = head + "failed: not responding"
        return false
      }
      let sent = CdnsSPI.pattern(64)
      do throws(CdnsSPI.Failure) {
        let clock = try CdnsSPI.plan(select: c.select, speed: c.speed, mode: c.mode, bits: 8, length: sent.count,
                                     selects: selects, reference: reference)
        let read = try run(select: c.select, mode: c.mode, clock: clock, write: sent)
        let same = CdnsSPI.matching(sent, read)
        let ok = same == sent.count
        looped = head + (ok ? "passed" : "failed") + ": \(same) of \(sent.count) bytes came back at \(clock.rate) Hz"
        if !ok { looped += ", read " + CdnsSPI.hexBytes(read) + " for " + CdnsSPI.hexBytes(sent) }
        return ok
      } catch {
        looped = head + "failed: " + error.text
        return false
      }
    }
  }

  func statusText(_ head: [String]) -> String {
    lock.withLock {
      var out = ""
      for line in head {
        out += line
        out += "\n"
      }
      out += "chip selects \(selects), speeds from \(CdnsSPI.slowest(reference: reference)) to \(reference / 4) Hz\n"
      out += "transfers \(done), failed \(failed)\n"
      if !looped.isEmpty { out += looped + "\n" }
      if !last.isEmpty { out += "last failure: " + last + "\n" }
      return out
    }
  }
}

func hex(_ v: UInt32) -> String { "0x" + String(v, radix: 16) }

@main struct CdnsSPIHost {
  /// The reference clock's rate assumed where SCMI gives none: the rate
  /// the same domain's I2C controllers have. A faster one than the real
  /// runs the bus slower than asked, never faster.
  static let assumedReference: UInt32 = 200_000_000

  static func main() {
    let start = Startup.current
    let resources = DeviceResources(take: { start.take($0)?.release() })
    let ns = try? Namespace(start)
    var head: [String] = []
    var reference = assumedReference
    var clockLine = "reference clock \(reference) Hz ASSUMED: no SCMI clock"
    if let ns, let id = CdnsSPI.firstNumber(ns.readText("/dev/acpi/clocks") ?? "") {
      var rate: UInt32?
      if ns.writeText("/dev/scmi/ctl", "clock \(id) rate\n") {
        rate = CdnsSPI.clockRate(status: ns.readText("/dev/scmi/status") ?? "", id: id)
      }
      if let rate {
        reference = rate
        clockLine = "reference clock \(id) at \(rate) Hz"
      } else {
        clockLine = "reference clock \(id) rate not read: \(reference) Hz ASSUMED"
      }
    }
    head.append(clockLine)
    guard let regs = try? resources.map(bar: 0, extent: CdnsSPI.size) else {
      Log.error("cdns-spi: no registers")
      Process.exit(code: 1)
    }
    let properties = ns?.readText("/dev/acpi/properties") ?? ""
    let selects = CdnsSPI.selects(properties: properties)
    if selects == 0 { head.append("an external chip-select decoder (is-decoded-cs), which isn't driven") }
    // Its reset, from its link, for the recovery after a failure.
    var resetService = "", resetCommand = ""
    for l in ProvidedLink.parse(ns?.readText("/dev/acpi/links") ?? "") {
      if let c = l.pulsing(microseconds: 10), !l.provider.isEmpty {
        resetService = l.provider
        resetCommand = c
      }
    }
    let resetPath = "/dev/provider/" + resetService + "/ctl"
    let command = resetCommand + "\n"
    let known = !resetService.isEmpty
    if !known { head.append("no reset to pulse after a failure") }
    let controller = Controller(regs, reference: reference, selects: selects, pulse: {
      known && ns?.writeText(resetPath, command) == true
    })
    for line in controller.start() { head.append(line) }
    head.append(controller.selfCheck())
    var said = "cdns-spi:"
    for line in head {
      said += " "
      said += line
      said += ";"
    }
    if controller.depth == 0 { Log.warning(said) } else { print(said) }
    let bringUp = head

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { controller.statusText(bringUp) })
      tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
        guard let c = CdnsSPI.Loopback.parse(text) else { throw .invalid }
        guard controller.loopback(c) else { throw .invalid }
      })
      tree.service("bus") { (channel: consuming Handle) throws(Status) in
        try dispatcher.add(SPIBusIPC.BusServer(channel: channel, impl: controller))
      }
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}
