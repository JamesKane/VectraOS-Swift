// SPDX-License-Identifier: BSD-3-Clause

// bin/sky1-audss (sky1-audss(3)): the CIX Sky1's audio clock and reset unit
// (sky1-audio 01), bound to its clock half (CIXH6061), and the one owner
// of the CRU's page (D167): devmgr grants it the window its `_DSD`
// `audss_cru` names (0x07110000), and serves the reset half's links
// (CIXH6062, no driver of its own) through this host. devmgr powers the
// audio domain up first, in its graph's order (`power-up graph`): its six
// SCMI parent clocks, `PPRS._ON`, then the audio NoC's reset pulsed. This
// host then sets the parents' rates (01 §1.2.1) through the SCMI agent
// and serves, at /dev/provider/SERVICE in its consumers' drivers:
//   ctl      a command a line: `clock N on|off` (output N, 0 to 40), or
//            `reset N assert|deassert`, `reset N pulse US` (block N, 0
//            to 15); a write fails on one it can't parse or doesn't have
//   status   the window, the rates set, the gate and reset words, the
//            outputs wanted, the commands done and the last failure
// Written with no Linux or BSD source.

import DriverHost
import IPC
import Node
import Sys

/// The window, a word at a time.
final class CRUWindow: AudssWindow, @unchecked Sendable {
  let regs: Registers
  init(_ regs: consuming Registers) { self.regs = regs }
  func load32(_ offset: Int) -> UInt32 { regs.load32(offset) }
  func store32(_ offset: Int, _ value: UInt32) { regs.store32(offset, value) }
}

/// The unit, a command at a time.
final class Host: @unchecked Sendable {
  let unit: Audss
  let lock = Lock()
  var done = 0, failed = 0
  var last = ""
  let lines: [String]

  init(_ unit: Audss, lines: [String]) {
    self.unit = unit
    self.lines = lines
  }

  func run(_ line: String) throws(NodeError) {
    try lock.withLock { () throws(NodeError) in
      guard let c = AudssCommand.parse(line) else {
        failed += 1
        last = line + ": not a command"
        throw .invalid
      }
      do throws(AudssError) {
        try unit.run(c)
        done += 1
      } catch {
        failed += 1
        last = line + (error == .noSuchClock ? ": no such clock" : ": no such reset")
        throw .invalid
      }
    }
  }

  var status: String {
    lock.withLock {
      var s = ""
      for l in lines { s += l + "\n" }
      s += unit.registers + unit.wantedLine + "commands \(done), failed \(failed)\n"
      if !last.isEmpty { s += "last failure: " + last + "\n" }
      return s
    }
  }
}

/// The parents' rates (sky1-audio 01 §1.2.1): SCMI clock and Hz.
let parentRates: [(clock: Int, hz: Int)] = [
  (76, 294_912_000), (77, 344_064_000), (78, 270_950_400), (79, 316_108_800), (70, 800_000_000), (71, 48_000_000),
]

@main struct Sky1AudssHost {
  static func main() {
    let start = Startup.current
    let resources = DeviceResources(take: { start.take($0)?.release() })
    // The CRU's window: the first range linked to it (it has none of its own).
    guard let regs = try? resources.map(bar: 0) else {
      print("sky1-audss: no registers (no `audss_cru` window granted)")
      Process.exit(code: 1)
    }
    guard regs.physical == 0x0711_0000, regs.size >= 0x80 else {
      print("sky1-audss: not the audio CRU: registers at 0x\(String(regs.physical, radix: 16)), \(regs.size) bytes")
      Process.exit(code: 1)
    }
    var lines = ["audio CRU at 0x7110000"]
    // The parents' rates, through the SCMI agent devmgr mounted for it.
    if let ns = try? Namespace(start) {
      var set = 0
      for p in parentRates where ns.writeText("/dev/scmi/ctl", "clock \(p.clock) rate \(p.hz)\n") { set += 1 }
      lines.append("parent rates set \(set) of \(parentRates.count)")
    } else {
      lines.append("no namespace: parent rates left as they are")
    }
    // The block's first words as they read before any write.
    var dump = "words before"
    for o in stride(from: 0, to: 0x80, by: 4) { dump += " " + String(regs.load32(o), radix: 16) }
    let said = lines.joined(separator: "; ")
    lines.append(dump)
    let unit = Audss(CRUWindow(regs))
    unit.wait = { us in sleep(until: Clock.monotonic() + Int64(us) * 1000) }
    let host = Host(unit, lines: lines)
    print("sky1-audss: " + said)
    let words = dump
    Log.debug("sky1-audss: " + words)

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { host.status })
      tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
        for line in text.utf8.split(separator: 0x0A).map({ String(decoding: $0, as: UTF8.self) }) {
          try host.run(line)
        }
      })
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}
