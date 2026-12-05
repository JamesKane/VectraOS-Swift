// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's segment MMU probes (zhouyi-npu 02 section 2.4.4): which chains with segment MMU TCBs behind the init TCB
// the TSM takes. Each is one job on pool 0, judged by whether its last task's interrupt comes, and ends with the pool
// aborted and destroyed. Run on `ctl`'s `probe`, in a debug build (D209).

import DriverHost
import Sys

extension Engine {
  /// The segment MMU probes.
  func probe() -> [String] {
    lock.withLock {
      var lines: [String] = []
      JobRunner.segmentMMUProbes(npu: npu, clock: clock, memory: memory, port: port, tecs: tecs, lines: &lines)
      return lines
    }
  }
}

extension JobRunner {
  static func segmentMMUProbes(
    npu: Window, clock: DeviceClock, memory: PinnedMemory, port: borrowing InterruptPort, tecs: Int, lines: inout [String]
  ) {
    guard let page = try? Page(memory) else {
      lines.append("segment MMU probes: no memory")
      return
    }
    defer { page.free() }
    var counts = JobCounts()
    var sink: [String] = []
    var cases: [(label: String, cores: Int, flag: Int?)] = [
      ("3 cores, the TCBs and flag the user-mode driver writes", 3, nil),
      ("1 core, its one TCB and flag", 1, nil),
      ("2 cores, one TCB, flag 1", 2, nil),
    ]
    for f in 0...3 { cases.append(("3 cores, 2 TCBs, flag [20:16] = \(zhouyiHex(UInt64((1 << f) - 1)))", 3, f)) }
    for c in cases {
      var variant = ZhouyiJobVariant()
      variant.segmentMMUCores = c.cores
      variant.flagCount = c.flag
      let job = ZhouyiNoopJob(address: page.bus, asid0Base: 0, gridID: 1, tasks: max(1, min(tecs, 8)), variant: variant)
      page.write(job.image(), at: 0)
      guard createPool(npu: npu, clock: clock) else {
        lines.append("segment MMU probe (\(c.label)): the pool could not be created")
        return
      }
      var outcome = "refused"
      if ZhouyiPool.dispatch(npu, pool: 0, head: job.head, tag: 9) == .done {
        sink = []
        let r = waitForJobs(npu: npu, port: port, pool: 0, lastTasks: [job.lastTaskPointer], counts: &counts, lines: &sink)
        let status = npu.load32(ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.status)
        outcome = (r.ended == 1 && r.failed == 0 ? "ended" : "no completion") + ", CMD_POOL_STATUS \(zhouyiHex(UInt64(status)))"
        if r.ended != 1 { _ = ZhouyiPool.abort(npu, pool: 0, clock: clock) }
      }
      _ = ZhouyiPool.destroy(npu, pool: 0)
      lines.append("segment MMU probe (\(c.label)): \(outcome)")
    }
  }
}
