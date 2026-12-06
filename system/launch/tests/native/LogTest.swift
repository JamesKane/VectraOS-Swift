// SPDX-License-Identifier: BSD-3-Clause

// bin/log-test: the launcher gives a program the level `croi.log=` names for
// it (D209). The launcher starts it (manifests/log-test.manifest); the floor
// has read the level from LOG; it writes a line at each severity and one
// with print, reads the debuglog's ring (its manifest's `debuglog`) and
// checks that each line is there exactly when its severity reaches the
// level, with that severity. Then it says which level it ran at, as a
// WARNING, so the line shows at every level the boot tests give it:
// `log-test: passed at warning`. The boot tests (boot-log, boot-log-debug,
// boot-log-component) match that line. It exits 0 if every line was as it
// should be.

import CroiSyscall
import Ring
import Sys

@main struct LogTest {
  static func main() {
    let start = Startup.current
    guard let ringVMO = start.take(HandleType.info(HandleType.vmoDebuglog)) else {
      Process.fail("log-test: no debuglog (its manifest's `debuglog`)")
    }
    let slotSize = 256, slots = 512
    let ringSize = RingLayout.size(slotSize: slotSize, count: slots)!
    let mapped = (ringSize + 4095) & ~4095
    guard let mapping = try? VMO.map(ringVMO, length: mapped, writable: false),
      var ring = unsafe NativeRing(attaching: unsafe mapping.address, size: ringSize, producer: false, slotSize: slotSize,
                                   format: 0x474F_4C44, flags: RingLayout.overwrite)
    else {
      Process.fail("log-test: the debuglog isn't a ring of its kind")
    }

    Log.trace("log-test: trace line")
    Log.debug("log-test: debug line")
    print("log-test: print line")
    Log.info("log-test: info line")
    Log.warning("log-test: warning line")
    Log.error("log-test: error line")

    // The record of each line, if the ring has it: its severity, else 0.
    var seen = [UInt8](repeating: 0, count: 6)
    var slot = [UInt8](repeating: 0, count: slotSize)
    var dropped: UInt64 = 0
    while unsafe slot.withUnsafeMutableBytes({ unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }) {
      let length = Int(slot[12]) | Int(slot[13]) << 8
      let text = String(decoding: slot[40..<min(40 + length, slotSize)], as: UTF8.self)
      for (n, line) in ["trace", "debug", "print", "info", "warning", "error"].enumerated()
      where same(text, "log-test: \(line) line") { seen[n] = slot[14] }
    }
    // What each should be at the level this process runs at.
    let severities: [UInt8] = [0x10, 0x20, 0x30, 0x30, 0x40, 0x50]
    var right = true
    for n in 0..<6 { right = right && seen[n] == (severities[n] >= Log.level ? severities[n] : 0) }
    guard right else {
      Log.error("log-test: FAILED at level \(Log.level)")
      for n in 0..<6 { Log.error("log-test:   line \(n) has severity \(seen[n]), wanted \(severities[n])") }
      Process.exit(code: 1)
    }
    // A release allows the debugging syscalls as a debug build does, where the command line asks (D209);
    // these boots all do.
    guard debugWriteWorks() else { Process.fail("log-test: FAILED: the debugging memory write") }
    let name = ["trace", "debug", "info", "warning", "error"][Int(Log.level >> 4) - 1]
    Log.warning("log-test: passed at \(name)")
    withExtendedLifetime(mapping) {}
    Process.exit(code: 0)
  }
}

func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

/// Whether process_write_memory, which needs `croi.debug_syscalls=on`, writes a byte of this process's own.
func debugWriteWorks() -> Bool {
  guard let me = try? Process.current() else { return false }
  let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: 2)
  defer { unsafe bytes.deallocate() }
  unsafe bytes[0] = 0x41
  unsafe bytes[1] = 0x42
  let wrote = unsafe croi_syscall(CROI_SYS_PROCESS_WRITE_MEMORY, UInt64(me.raw), UInt64(UInt(bitPattern: bytes)),
                                  UInt64(UInt(bitPattern: bytes + 1)), 1, 0)
  return unsafe wrote == 0 && bytes[0] == 0x42
}
