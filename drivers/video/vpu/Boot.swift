// SPDX-License-Identifier: BSD-3-Clause

// The firmware boot handshake on LSID 0 (linlon-vpu 03 sections 3.2 to 3.8.1):
// a session's firmware put in its address space, the boot messages queued, the
// LSID attached and scheduled, then the engine's answers read until the
// firmware has started on a core, is running and has answered a ping. The
// session is then switched out, terminated and freed: this host runs no codec.

import DriverHost
import Sys

struct BootOutcome {
  var booted = false
  var core: Int?
  var milliseconds: Int64 = 0
}

/// How long the firmware has to answer (the engine's own time to start a core is microseconds).
let bootDeadline: Int64 = 2_000_000_000
let switchOutDeadline: Int64 = 300_000_000

func hex(_ v: UInt32) -> String { vpuHex(UInt64(v)) }

/// One attempt. `firstPage` is the variant that maps a zero page at each instance's base.
func bootFirmware(
  memory: PinnedMemory, engine: Window, probe: VPUProbe, file: [UInt8], image: VPUFirmwareImage, firstPage: Bool,
  lines: inout [String]
) -> BootOutcome {
  let clock = DeviceClock()
  let started = clock.now()
  let lsid = 0
  let controller = VPULSIDController(engine: engine, clock: clock)
  var outcome = BootOutcome()
  let session: Session
  do throws(StepFailed) {
    session = try Session(memory: memory, file: file, image: image, coreMask: probe.coreMask, firstPage: firstPage)
  } catch {
    lines.append("session: \(error.text)")
    return outcome
  }
  lines.append(
    "session: \(session.sizes.instances.count) instances of the firmware, \(session.sizes.textPages) text, "
      + "\(session.sizes.privatePages) private and \(session.sizes.sharedPages) shared BSS pages each, "
      + "\(session.table.mappedPages) pages mapped through \(session.table.tableCount) tables"
      + (firstPage ? ", a zero page at each instance's base" : ""))

  var boot = VPUBoot(protocolMajor: image.protocolMajor, protocolMinor: image.protocolMinor)
  var channel = session.channel
  let cores = probe.usableCores
  var queued = 0
  for m in VPUBoot.initialMessages(cores: cores, frames: 0) {
    if channel.send(m) { queued += 1 }
  }
  lines.append("queued \(queued) boot messages (debug, option 42, job for \(cores) cores, go, ping)")

  // Reads everything the firmware has said and serves its RPC; true if the host spoke (the doorbell is due).
  func pump(_ boot: inout VPUBoot, _ channel: inout VPUChannel<WordPage, WordPage>) -> Bool {
    var spoke = false
    if controller.raised() & (1 << UInt32(lsid)) != 0 { controller.acknowledge(lsid: lsid) }
    while session.serveRPC({ controller.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0) }) {
      spoke = true
      controller.ring(lsid: lsid)
    }
    while let m = channel.receive() {
      if let reply = boot.take(m), channel.send(reply) { spoke = true }
    }
    return spoke
  }

  do throws(VPULSIDError) {
    try controller.attach(lsid: lsid, coreMask: probe.coreMask, cores: cores, mmuControl: session.rootDescriptor, doorbell: 1)
    try controller.enqueue(lsid: lsid, cores: cores)
  } catch {
    lines.append("LSID: \(error)")
    session.free()
    return outcome
  }
  var snapshot = ""
  let deadline = clock.now() + bootDeadline
  while clock.now() < deadline && !boot.booted && boot.errorText == nil {
    if pump(&boot, &channel) { controller.ring(lsid: lsid) }
    clock.pause(nanoseconds: 100_000)
    if boot.core == nil && snapshot.isEmpty && clock.now() > started + 500_000_000 {
      // Half the time gone with no core started: what the registers say now, for the report.
      snapshot = "after 500 ms, no core: JOBQUEUE \(hex(engine.load32(VPURegister.jobQueue))), CORELSID "
        + "\(hex(engine.load32(VPURegister.coreLSID))), IRQVE \(hex(engine.load32(VPURegister.irqSummary))), LSID 0 "
        + "allocation \(engine.load32(LSIDRegister.base(lsid) + LSIDRegister.allocation)) schedule "
        + "\(engine.load32(LSIDRegister.base(lsid) + LSIDRegister.schedule)) interrupt "
        + "\(engine.load32(LSIDRegister.base(lsid) + LSIDRegister.engineInterrupt)) doorbell "
        + "\(engine.load32(LSIDRegister.base(lsid) + LSIDRegister.hostDoorbell))"
    }
  }
  outcome.booted = boot.booted
  outcome.core = boot.core
  outcome.milliseconds = (clock.now() - started) / 1_000_000
  if !snapshot.isEmpty { lines.append(snapshot) }

  // Switch out: the firmware leaves the cores before the session ends.
  if boot.booted && channel.send(VPUMessage(code: VPURequest.switchOut)) {
    controller.ring(lsid: lsid)
    let out = clock.now() + switchOutDeadline
    var switched = false
    while clock.now() < out && !switched {
      _ = pump(&boot, &channel)
      for s in boot.seen where s.utf8.starts(with: "SWITCHED_OUT".utf8) { switched = true }
      clock.pause(nanoseconds: 100_000)
    }
    lines.append(switched ? "switched out" : "no SWITCHED_OUT within 300 ms")
  }

  lines.append("firmware messages: " + joined(boot.seen))
  if let text = boot.errorText { lines.append("firmware error: \(text)") }
  lines.append(
    "RPC: \(session.rpcCalls) calls, \(session.rpcFailures) failed; \(session.allocations.count) allocations held; "
      + "reads unready \(channel.unready), firmware checksums " + (channel.firmwareSendsChecksums ? "seen" : "not seen"))
  var (printed, _) = VPUPrintBuffer.drain(session.printBuffer, limit: 40)
  for t in session.printLines { printed.append("rpc: " + t) }
  if !printed.isEmpty { lines.append("firmware text: " + joined(Array(printed.prefix(24)))) }

  do throws(VPULSIDError) {
    _ = try controller.terminate(lsid: lsid)
  } catch {
    lines.append("terminate: \(error)")
  }
  session.free()
  return outcome
}

func joined(_ items: [String]) -> String {
  var out = ""
  var first = true
  for s in items {
    if !first { out += "; " }
    out += s
    first = false
  }
  return out
}
