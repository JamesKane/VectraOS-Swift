// SPDX-License-Identifier: BSD-3-Clause

// bin/proc (V3, D79): /proc, a directory for each process under the job
// its manifest's `jobs` grants (the launcher's: every service and what each
// starts). Manifests mount its tree at /proc. It holds a handle to each
// process it has seen while it lives, to read and to kill it and to post
// its notes (D87). Given `tracing`, it serves /proc/trace (D102): the
// kernel's trace through a TraceSession, and each process's trace task
// and the mappings it may run. Given `info`, it serves /proc/cpu (D114):
// how busy the CPUs are, sampled once a second while it is open.

import CrashD
import CrashLog
import IPC
import Node
import Proc
import Sys
import TraceSession

/// The kernel's trace, under the tracing resource: one recording at a time.
final class Tracer: @unchecked Sendable {
  let resource: UInt32
  let lock = Lock()
  var session: TraceSession?

  init(resource: consuming Handle) { self.resource = resource.release() }

  func start(_ hz: UInt64, _ pages: Int, _ categories: UInt32) throws(Status) {
    try lock.withLock { () throws(Status) in
      session?.stop()
      session = nil  // its mappings of the rings go before they are made again
      session = try TraceSession(resource: resource, categories: [], kernel: categories, pagesPerCPU: pages,
                                 sampleHz: hz)
    }
  }

  func stop() -> [UInt8] {
    lock.withLock { () -> [UInt8] in
      guard let session else { return [] }
      session.stop()
      return session.kernelTrace()
    }
  }
}

/// /proc/cpu's sampler (D114): the CPUs' idle times once a second, while
/// a channel is open at the file; with none, it waits on its bell.
final class CPUSampler: @unchecked Sendable {
  let resource: UInt32
  let lock = Lock()
  var gauge = CPUGauge()
  var readers = 0
  let bell: UInt32
  /// The file and its tree, to say it may have changed.
  var changed: (@Sendable () -> Void)?

  init(resource: consuming Handle) throws(Status) {
    self.resource = resource.release()
    bell = try Counter.create().release()
  }

  var text: String { lock.withLock { gauge.text } }

  /// /proc/sysstat's text: every CPU's counts, read now.
  var sysstat: String {
    let r = Handle(raw: resource)  // borrowed: the sampler keeps it
    let stats = (try? CPUStats.read(r)) ?? []
    _ = r.release()
    return SysStat.text(stats)
  }

  /// /proc/memory's text: the kernel's memory statistics, read now.
  var memory: String {
    let r = Handle(raw: resource)  // borrowed: the sampler keeps it
    let read = try? KMemStats.read(r)
    _ = r.release()
    guard let m = read else { return "" }
    return MemoryStat.text(total: m.total, free: m.free, wired: m.wired, heap: m.heap, vmo: m.vmo, mmu: m.mmu,
                           ipc: m.ipc, other: m.other)
  }

  func opened() {
    let first = lock.withLock { () -> Bool in
      readers += 1
      return readers == 1
    }
    guard first else { return }
    let counter = Handle(raw: bell)  // borrowed: the sampler keeps it
    try? Counter.add(counter, 1)
    _ = counter.release()
  }

  func closed() {
    lock.withLock {
      readers -= 1
      if readers == 0 { gauge.reset() }
    }
  }

  func run() {
    var rung: Int64 = 0
    while true {
      guard lock.withLock({ readers > 0 }) else {
        let counter = Handle(raw: bell)
        _ = try? Counter.wait(counter, until: rung + 1)
        rung = (try? Counter.read(counter)) ?? rung + 1
        _ = counter.release()
        continue
      }
      let now = Clock.monotonic()
      let r = Handle(raw: resource)
      let stats = (try? CPUStats.read(r)) ?? []
      _ = r.release()
      let idle = stats.filter { $0.online }.map { $0.idleTime }
      if lock.withLock({ readers > 0 && gauge.sample(now: now, idle: idle) }) { changed?() }
      sleep(until: now + 1_000_000_000)
    }
  }
}

/// The processes under a job, and handles to them.
final class Processes: @unchecked Sendable {
  let root: UInt32
  let lock = Lock()
  /// A handle to each process seen (raw: an Array can't hold a Handle).
  var held: [(koid: UInt64, raw: UInt32)] = []

  init(root: consuming Handle) { self.root = root.release() }

  /// Every process under the root job, its jobs' koids from the root down;
  /// handles kept to each, and closed for those gone.
  func entries() -> [ProcEntry] {
    var out: [ProcEntry] = []
    var handles: [(koid: UInt64, raw: UInt32)] = []
    func visit(_ job: borrowing Handle, _ path: [UInt64]) {
      guard let koid = try? job.info().koid else { return }
      let jobs = path + [koid]
      // An ended process stays in its job while a handle holds it, this
      // one's included: it isn't shown, nor held.
      for p in (try? Job.processes(job)) ?? [] {
        guard let h = try? job.child(p), let info = try? Process.info(h), !info.exited else { continue }
        out.append(ProcEntry(koid: p, jobs: jobs))
        handles.append((p, h.release()))
      }
      for j in (try? Job.children(job)) ?? [] {
        guard let child = try? job.child(j) else { continue }
        visit(child, jobs)
      }
    }
    let rootJob = Handle(raw: root)
    visit(rootJob, [])
    _ = rootJob.release()
    let stale = lock.withLock { () -> [UInt32] in
      defer { held = handles }
      return held.map { $0.raw }
    }
    for raw in stale { _ = Handle(raw: raw) }  // closed
    return out
  }

  /// `body` with a handle to `koid`, if it has been seen.
  func with<R>(_ koid: UInt64, _ body: (borrowing Handle) -> R?) -> R? {
    lock.withLock { () -> R? in
      guard let raw = held.first(where: { $0.koid == koid })?.raw else { return nil }
      let h = Handle(raw: raw)
      let r = body(h)
      _ = h.release()
      return r
    }
  }

  func status(_ koid: UInt64) -> ProcStatus? {
    with(koid) { p -> ProcStatus? in
      guard let info = try? Process.info(p) else { return nil }
      let state = info.exited ? "Moribund" : info.started ? (Self.broken(p) ? "Broken" : "Running") : "New"
      let cpu = (try? Process.runtime(p))?.cpuTime ?? 0
      let memory = (try? Process.stats(p)).map { ($0.privateBytes + $0.scaledShared) / 1024 } ?? 0
      return ProcStatus(name: (try? p.name()) ?? "", state: state, userMilliseconds: UInt64(max(0, cpu)) / 1_000_000,
                        realMilliseconds: 0, memoryKiB: memory)
    }
  }

  /// Whether a thread of `p` is stopped in an exception: crashd holds a crashed process so (D191).
  static func broken(_ p: borrowing Handle) -> Bool {
    for tid in (try? Process.threads(p)) ?? [] {
      if let t = try? p.child(tid), let s = try? Thread.state(t), s.rawValue == 0x0103 { return true }  // BLOCKED_EXCEPTION
    }
    return false
  }

  /// Each stopped thread's general registers (proc(4)'s `regs`), named for the architecture.
  func registers(_ koid: UInt64) -> String? {
    with(koid) { p -> String? in
      var text = ""
      for tid in (try? Process.threads(p)) ?? [] {
        guard let t = try? p.child(tid), let s = try? Thread.state(t), s.rawValue == 0x0103 || s.rawValue == 2,
          let words = try? Thread.registers(t)
        else { continue }
        text += "thread \(tid)\n"
        for (n, v) in CrashFile.registers(words, arch: CrashFile.hostArch) { text += n + " " + CrashFile.hex(v) + "\n" }
      }
      return text.isEmpty ? nil : text
    }
  }

  func kill(_ koid: UInt64) -> Bool { with(koid) { p in (try? Sys.kill(p)) != nil } ?? false }

  /// Its trace task (a thread's trace id's high bits), name and mappings
  /// that may run; nil if it has no thread, or is gone.
  func describe(_ koid: UInt64) -> TracedProcess? {
    with(koid) { p in Self.describe(p, koid) }
  }

  static func describe(_ p: borrowing Handle, _ koid: UInt64) -> TracedProcess? {
    guard let threads = try? Process.threads(p), let first = threads.first, let t = try? p.child(first),
      let id = try? Thread.traceID(t)
    else { return nil }
    let mappings = ((try? Process.mappings(p)) ?? []).filter { $0.executable }
    return TracedProcess(koid: koid, task: id >> 12, name: (try? p.name()) ?? "", mappings: mappings)
  }

  /// Each process starting under the root job, described as its first
  /// thread starts (a job debugger's PROCESS_STARTING), until the function
  /// given back is called; a thread of its own reads them, looking 10
  /// times a second whether to end.
  func watch(_ seen: @escaping @Sendable (TracedProcess) -> Void) -> () -> Void {
    let job = Handle(raw: root)  // borrowed
    let made = try? Job.debugChannel(job)
    _ = job.release()
    guard let channel = made?.release() else { return {} }
    let ending = Ending()
    let thread = try? Thread.spawn {
      let c = Handle(raw: channel)
      while !ending.now {
        guard (try? c.wait(for: Signals.readable, deadline: Clock.monotonic() + 100_000_000)) != nil else { continue }
        while let m = try? Channel.read(c) {
          for raw in m.handles {
            let exception = Handle(raw: raw)  // closed at the end of the turn: the process goes on
            if let p = try? Exception.process(exception), let koid = try? p.info().koid,
              let d = Self.describe(p, koid)
            {
              seen(d)
            }
            _ = consume exception
          }
        }
      }
      _ = consume c
    }
    guard thread?.release() != nil else {
      _ = Handle(raw: channel)  // closed
      return {}
    }
    return { ending.now = true }
  }

  func post(_ koid: UInt64, _ text: String) throws(Status) {
    var failure: Status? = .badState
    _ = with(koid) { p -> Bool? in
      do throws(Status) {
        try Note.post(text, to: p)
        failure = nil
      } catch {
        failure = error
      }
      return true
    }
    if let failure { throw failure }
  }
}

/// A flag one thread sets for another.
final class Ending: @unchecked Sendable {
  let lock = Lock()
  var flag = false
  var now: Bool {
    get { lock.withLock { flag } }
    set { lock.withLock { flag = newValue } }
  }
}

@main struct ProcService {
  static func main() {
    let start = Startup.current
    guard let job = start.take(HandleType.info(HandleType.jobDefault, 1)) else {
      Process.fail("no job to show (its manifest's `jobs`)")
    }
    let processes = Processes(root: job)
    // `tracing`: argument 1 of the system resource's type.
    var tracer: Tracer?
    if let resource = start.take(HandleType.info(HandleType.resource(.system), 1)) { tracer = Tracer(resource: resource) }
    // `info`: argument 2.
    var sampler: CPUSampler?
    if let resource = start.take(HandleType.info(HandleType.resource(.system), 2)) {
      sampler = try? CPUSampler(resource: resource)
    }
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    let files = ProcFiles(tree: tree, host: ProcHost(
      processes: { processes.entries() },
      status: { processes.status($0) },
      kill: { processes.kill($0) },
      post: { (koid: UInt64, text: String) throws(Status) in try processes.post(koid, text) },
      registers: { processes.registers($0) },
      trace: tracer.map { t in
        TraceHost(start: { (hz: UInt64, pages: Int, categories: UInt32) throws(Status) in try t.start(hz, pages, categories) },
                  stop: { t.stop() }, describe: { processes.describe($0) }, watch: { processes.watch($0) })
      }))
    files.refresh()
    if let sampler {
      _ = tree.text("sysstat", read: { sampler.sysstat })
      _ = tree.text("memory", read: { sampler.memory })
      let node = tree.changing("cpu", { sampler.text }, opened: { sampler.opened() }, closed: { sampler.closed() })
      sampler.changed = { tree.ready(node) }
      guard (try? Thread.spawn { sampler.run() })?.release() != nil else { Process.fail("can't start the CPU sampler") }
    }
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    do throws(Status) {
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
