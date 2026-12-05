// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's hardware binding: the NPU's register window as the register
// file, and the monotonic clock.

import CroiMMIO
import DriverHost
import Sys

/// A step that failed, and why.
struct StepFailed: Error {
  let step: String
  let text: String
}

final class Window: ZhouyiRegisterFile, @unchecked Sendable {
  let regs: Registers
  init(_ regs: consuming Registers) { self.regs = regs }
  func load32(_ offset: Int) -> UInt32 { regs.load32(offset) }
  func store32(_ offset: Int, _ value: UInt32) { regs.store32(offset, value) }
  func barrier() { croi_dma_barrier() }
}

struct DeviceClock: ZhouyiClock {
  func now() -> Int64 { Clock.monotonic() }
  func pause(nanoseconds: Int64) {
    // A short wait spins: a sleep is at least a timer's tick.
    if nanoseconds >= 200_000 { sleep(until: Clock.monotonic() + nanoseconds) }
  }
}

/// What the jobs are run with, at bring-up and again by a debug build's `ctl`: the window, the memory the unit reads and its interrupt. One
/// run at a time.
final class Engine: @unchecked Sendable {
  let npu: Window
  let clock = DeviceClock()
  let memory: PinnedMemory
  let port: InterruptPort
  let tecs: Int
  let cores: Int
  let lock = Lock()

  init(npu: Window, memory: PinnedMemory, port: consuming InterruptPort, tecs: Int, cores: Int) {
    self.npu = npu
    self.memory = memory
    self.port = port
    self.tecs = tecs
    self.cores = cores
  }

  /// The jobs once more: what they did, and `jobs ok` last if they all ran.
  func run() -> (lines: [String], microseconds: Int64) {
    lock.withLock {
      var lines: [String] = []
      var counts = JobCounts()
      JobRunner.run(npu: npu, clock: clock, memory: memory, port: port, tecs: tecs, cores: cores, counts: &counts, lines: &lines)
      lines.append("jobs run \(counts.jobsRun), interrupts \(counts.interrupts), events found by polling \(counts.polled), errors \(counts.errors)")
      if counts.errors == 0 && counts.jobsRun == 3 { lines.append("jobs ok") }
      return (lines, counts.firstJobMicroseconds)
    }
  }
}

/// The worker's doorbell: a counter a session's queued job rings, so the thread that runs the jobs sleeps while there
/// are none.
final class WorkWake: @unchecked Sendable {
  let counter: Handle

  init() throws(Status) { counter = try Counter.create() }

  func ring() { try? Counter.add(counter, 1) }

  /// Waits for a ring, and clears it.
  func wait() {
    try? Counter.wait(counter, until: 1)
    if let n = try? Counter.read(counter), n > 0 { try? Counter.add(counter, -n) }
  }
}
