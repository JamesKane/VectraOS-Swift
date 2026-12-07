// SPDX-License-Identifier: BSD-3-Clause

// bin/rts5453 (rts5453(3)): a Realtek RTS5453H USB-C power-delivery
// controller, on an I2C bus (ACPI CIXH200D). devmgr gives the device's
// links at /dev/acpi/links, starts its bus's controller and its GPIO
// controller first and mounts their trees at /dev/provider/SERVICE. The
// status is read at start and at each interrupt (RTS5453.swift). Its tree:
//   status  the port as last read, the raw bytes, how the interrupt is
//           watched, the wakes, acknowledges and transfers, the last
//           failure
//   events  the port as last read; a read waits until it differs from
//           what the channel read last
// Neither file touches the chip: after the read at start, one thread does.
// The only register written is the acknowledge, 0x50.

import DriverHost
import I2CBus
import IPC
import Node
import Sys

/// The chip through its bus, and what has been read from it.
final class Chip: @unchecked Sendable {
  var bus: I2CBusIPC.BusClient
  let address: UInt16
  let head: String
  let lock = Lock()
  // Under the lock: what the files show.
  var port: Port
  var watching = "no: not started"
  var wakes = 0, nothingNew = 0, acks = 0, done = 0, failed = 0
  var delay: Int64 = 0
  var last = ""
  /// The replies that were no status, and the last one.
  var invalid = 0
  var reply = ""
  var presence = Presence()

  init(bus raw: UInt32, address: UInt16, port index: Int?, head: String) {
    bus = I2CBusIPC.BusClient(channel: Handle(raw: raw))
    self.address = address
    port = Port(index: index)
    self.head = head
  }

  /// `write` sent, then `count` bytes read, counted; nil if it failed.
  func transfer(_ write: [UInt8], read count: Int, _ what: String) -> [UInt8]? {
    var out: [UInt8] = []
    var why = ""
    var noDevice = false
    do throws(IPCError<I2CBusIPC.I2CError>) {
      out = try bus.transfer(address: address, write: write, read: UInt32(count))
      if out.count != count { why = "\(out.count) bytes of \(count)" }
    } catch {
      why = "the transfer failed"
      if case .remote(let e) = error, e == .noDevice {
        why = "nothing acknowledged the address"
        noDevice = true
      }
    }
    return lock.withLock { () -> [UInt8]? in
      presence.transfer(noDevice: noDevice)
      if why.isEmpty {
        done += 1
        return out
      }
      failed += 1
      last = what + ": " + why
      return nil
    }
  }

  func acknowledge(hpdIRQ: Bool) -> Bool {
    let what = hpdIRQ ? "acknowledge with HPD IRQ" : "acknowledge"
    guard transfer(RTS5453.acknowledge(hpdIRQ: hpdIRQ), read: 0, what) != nil else { return false }
    lock.withLock { acks += 1 }
    return true
  }

  /// The status read and taken: whether it differs, and whether it has an
  /// HPD IRQ; nil if it couldn't be read.
  func read(interrupted: Bool) -> (changed: Bool, hpdIRQ: Bool)? {
    guard let bytes = transfer([RTS5453.statusRegister], read: RTS5453.statusLength, "status") else { return nil }
    guard let s = PortStatus(bytes) else {
      lock.withLock {
        invalid += 1
        reply = RTS5453.dump(bytes)
      }
      return nil
    }
    return lock.withLock { () -> (changed: Bool, hpdIRQ: Bool) in (port.take(s, interrupted: interrupted), s.hpdIRQ) }
  }

  /// An interrupt's work, in the order the chip takes it: acknowledged,
  /// which releases its line, then read, then an HPD IRQ acknowledged.
  func service() -> (changed: Bool, failed: Bool) {
    var bad = !acknowledge(hpdIRQ: false)
    let r = read(interrupted: true)
    if let r, r.hpdIRQ, !acknowledge(hpdIRQ: true) { bad = true }
    lock.withLock {
      wakes += 1
      if let r, !r.changed { nothingNew += 1 }
    }
    return (r?.changed ?? false, bad || r == nil)
  }

  /// The port's number, -1 where it isn't known.
  var number: Int { lock.withLock { port.index ?? -1 } }
  var gone: Bool { lock.withLock { presence.gone } }
  /// No read of the status has succeeded.
  var unread: Bool { lock.withLock { port.status == nil } }
  func watch(_ state: String) { lock.withLock { watching = state } }

  var events: String { lock.withLock { port.text } }

  var status: String {
    lock.withLock {
      var out = port.text + head
      if invalid > 0 { out += "no status in \(invalid) replies, the last " + reply + "\n" }
      out += "watching " + watching + "\n"
      out += "wakes \(wakes), with nothing new \(nothingNew), backoff \(delay / 1_000_000) ms\n"
      out += "acknowledges \(acks)\n"
      out += "transfers \(done), failed \(failed)\n"
      if !last.isEmpty { out += "last failure: " + last + "\n" }
      return out
    }
  }

  /// The port in a line, for the log.
  var summary: String {
    lock.withLock {
      guard let s = port.status else { return "status unread" }
      if !s.attached { return "nothing attached" }
      var out = "attached, orientation " + s.orientation + ", usb " + s.usb + " " + s.dataRole
      out += ", dp-lanes \(s.lanes), hpd " + (s.hpd ? "high" : "low")
      out += ", power " + (port.power?.name ?? "unknown")
      return out
    }
  }
}

/// The line `cells` in the GPIO controller's `events`, read on `client`.
func watched(_ client: inout NodeIPC.NodeClient, _ cells: [UInt32]) -> (read: Bool, line: WatchedGpio?) {
  guard let bytes = try? client.read(offset: 0, max: 4096), !bytes.isEmpty else { return (false, nil) }
  return (true, WatchedGpio.find(String(decoding: bytes, as: UTF8.self), cells: cells))
}

/// The line watched and served until the chip or its GPIO controller goes;
/// why it ended. `base` is the controller's tree. `changed` tells the
/// files' readers.
func serve(_ chip: Chip, _ ns: Namespace, _ base: String, _ line: InterruptLine, changed: () -> Void) -> String {
  guard var ctl = try? ns.open(base + "/ctl") else { return "no: the GPIO controller has no ctl" }
  // Held open: a channel's first read answers at once, its later ones
  // wait for a change.
  guard var events = try? ns.open(base + "/events") else { return "no: the GPIO controller has no events" }
  let blind = chip.unread
  // A chip that didn't answer at start is asked again, a few times, and
  // left alone if it still doesn't answer its address.
  for _ in 1..<Presence.limit where chip.unread {
    sleep(until: Clock.monotonic() + Backoff.first)
    if chip.read(interrupted: false) != nil { changed() }
  }
  if chip.gone { return "no: the chip doesn't answer" }
  // Still no status: acknowledged and read once, the vendor's sequence at
  // an interrupt, in case the chip waits for it.
  if chip.unread, chip.acknowledge(hpdIRQ: false), chip.read(interrupted: false) != nil { changed() }
  // The start said "unread": said again only if that is no longer so.
  if blind && !chip.unread { Log.info("rts5453: port \(chip.number): \(chip.summary)") }
  guard (try? ctl.writeText(line.watch)) != nil else { return "no: the GPIO controller refused the watch" }
  chip.watch("yes")
  var seen = 0
  var backoff = Backoff()
  while true {
    let now = watched(&events, line.cells)
    guard now.read else { return "no: the GPIO controller's events ended" }
    // Another line's change, or this one's level alone: no interrupt.
    guard let w = now.line, w.edges != seen else { continue }
    seen = w.edges
    let before = chip.summary
    let r = chip.service()
    // Said when it changes: an HPD IRQ alone is only counted.
    let said = chip.summary
    // Compared as bytes: String's == needs Unicode tables tier 0 lacks.
    if !said.utf8.elementsEqual(before.utf8) { Log.info("rts5453: port \(chip.number): \(said)") }
    changed()
    if chip.gone { return "no: the chip no longer answers" }
    // The line's level now, which a new channel reads at once. Unknown
    // counts as low.
    var low = true
    if var fresh = try? ns.open(base + "/events"), let l = watched(&fresh, line.cells).line { low = l.active }
    let delay = backoff.next(lineActive: low, changed: r.changed, failed: r.failed)
    chip.lock.withLock { chip.delay = delay }
    if delay > 0 { sleep(until: Clock.monotonic() + delay) }
    guard (try? ctl.writeText(line.watch)) != nil else { return "no: the GPIO controller refused the watch" }
  }
}

@main struct RTS5453Host {
  static func main() {
    let start = Startup.current
    guard let ns = try? Namespace(start) else {
      Log.error("rts5453: no namespace")
      Process.exit(code: 1)
    }
    let text = ns.readText("/dev/acpi/links") ?? ""
    var i2c: ProvidedLink?, gpio: ProvidedLink?
    for l in ProvidedLink.parse(text) {
      if l.isKind("i2c") && i2c == nil { i2c = l }
      if l.isKind("gpio") && l.name.utf8.elementsEqual("int".utf8) && gpio == nil { gpio = l }
    }
    guard let i2c, !i2c.provider.isEmpty, let address = i2c.cells.first else {
      Log.error("rts5453: no I2C controller runs for it; its links: \(text)")
      Process.exit(code: 1)
    }
    let bus = i2c.provider
    guard let channel = try? ns.connect("/dev/provider/" + bus + "/bus") else {
      Log.error("rts5453: \(bus) has no bus")
      Process.exit(code: 1)
    }

    var index = RTS5453.id(properties: ns.readText("/dev/acpi/properties") ?? "")
    let source = index != nil ? "_DSD id" : "the address"
    if index == nil { index = RTS5453.port(address: address) }

    var line: InterruptLine?
    var provider = ""
    if let gpio, !gpio.provider.isEmpty {
      line = InterruptLine(cells: gpio.cells)
      provider = gpio.provider
    }
    let at = "0x" + String(address, radix: 16)
    var head = "chip at " + at + " on " + bus + ", port from " + source + "\n"
    if let line {
      head += "interrupt " + provider + " " + line.text + "\n"
    } else {
      head += "interrupt none: no gpio int link of one pin with a provider; the status is the one read at start\n"
    }
    let chip = Chip(bus: channel.release(), address: UInt16(truncatingIfNeeded: address), port: index, head: head)

    // At start the status is only read: what is pending holds the line
    // low, and the watch serves it.
    _ = chip.read(interrupted: false)
    let said = chip.summary
    print("rts5453: port \(chip.number) at \(at) on \(bus): \(said)")

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      let events = tree.changing("events", { chip.events })
      tree.text("status", read: { chip.status })
      if let line {
        let base = "/dev/provider/" + provider
        _ = try Thread.spawn {
          let why = serve(chip, ns, base, line, changed: { tree.ready(events) })
          chip.watch(why)
          Log.warning("rts5453: the interrupt is no longer served: \(why)")
        }.release()
      } else {
        chip.watch("no: no interrupt")
      }
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
  }
}
