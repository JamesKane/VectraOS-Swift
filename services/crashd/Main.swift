// SPDX-License-Identifier: BSD-3-Clause

// bin/crashd (D191, crash(6)): crash records. It holds the exception
// channel of the job its manifest's `jobs` grants (the launcher's: every
// service and what each starts), so a thread that faults and no one
// handled is offered to it. For each crash it
//   - suspends the process's other threads and reads what a post-mortem
//     needs: every thread's registers, the fault, the frames of the
//     faulting thread's stack, and the process's mappings;
//   - writes them to /data/crash/<n>, a text file with typed attributes
//     (Crash:Kind, Crash:Program, Crash:Pid, Crash:Time, Crash:Fault,
//     Crash:Address, Crash:Count), and posts a notice;
//   - holds the process stopped, its thread in its exception, for at most
//     the policy's 30 seconds: proc(4) shows it as Broken and serves its
//     registers; a debugger that attaches (a debugger exception channel
//     on the process) keeps it until the process ends or the debugger
//     lets go, and `ctl` (`release <pid>`) or its end releases it;
//   - then lets the exception go on, which ends the process as it would
//     have ended without crashd.
// CrashD's policy bounds all of that: crashes repeating the same cause
// merge into one record, at most four processes are held, and at most 32
// records of 4 MiB are kept.
//
// The kernel's own panic record (lib/crashlog) comes from the boot data
// (`bootdata`): the previous boot's last panic, written to the same
// directory as a record of kind `kernel`, after which the region is cleared
// (the system resource's power control). Without a volume at /data the
// crash goes to the log instead; a kernel record waits in the region until
// a boot that has one.
//
// Its tree, mounted at /crash: `status` and `ctl`. With
// croi.debug_syscalls=on, `ctl` also takes `panic`, a forced kernel panic.

import CrashD
import CrashLog
import Fs
import IPC
import Node
import Sys

/// A crashed process crashd holds.
struct Held {
  var pid: UInt64
  var program: String
  var number: Int
  /// Raw handles: the exception, the process, the suspension token.
  var exception: UInt32
  var process: UInt32
  var token: UInt32
  /// Monotonic ns; 0 once a debugger has it.
  var deadline: Int64
  var debuggerSeen: Bool
}

final class Crashd: @unchecked Sendable {
  let lock = Lock()
  let ns: Namespace?
  let job: UInt32
  let system: UInt32?
  var book = CrashBook()
  var held: [Held] = []
  var volume = false
  var crashes = 0
  var merged = 0
  var released = 0
  var kernelRecords = 0

  init(ns: Namespace?, job: UInt32, system: UInt32?) {
    self.ns = ns
    self.job = job
    self.system = system
  }

  // MARK: The volume

  /// /data/crash; made if `create` and need be. Nil without a volume, or
  /// without the directory when it isn't to be made: a volume that has had
  /// no crash has no `crash` in it.
  func folder(create: Bool = true) -> FsIPC.DirectoryClient? {
    guard let ns, let ch = try? ns.connect("/data") else { return nil }
    var data = FsIPC.DirectoryClient(channel: ch)
    if let dir = try? data.directory("crash") { return dir }
    guard create else { return nil }
    // Tracker's queries need an index on an attribute (query(6)); the first
    // record declares them, and one that exists is refused, which is fine.
    for (name, kind) in [("Crash:Kind", 1), ("Crash:Program", 1), ("Crash:Fault", 1), ("Crash:Time", 2)] {
      _ = try? data.declareIndex(name, kind: UInt8(kind), caseless: false)
    }
    _ = try? data.makeDirectory("crash")
    return try? data.directory("crash")
  }

  /// The records already there, for numbering and for the bounds.
  func load() {
    guard let ns, let probe = try? ns.connect("/data") else { return }
    _ = consume probe
    volume = true
    guard var dir = folder(create: false) else { return }
    var entries: [CrashBook.Entry] = []
    for e in (try? dir.listAll(attributes: ["Crash:Time"])) ?? [] {
      guard let n = Int(e.name) else { continue }
      let time = e.attributes.first { NodeIPC.same($0.name, "Crash:Time") }?.int64Value ?? 0
      entries.append(CrashBook.Entry(number: n, cause: nil, time: time, size: Int(e.size)))
    }
    lock.withLock { book = CrashBook(existing: entries) }
  }

  /// Writes record `number`: the text and its attributes.
  func write(_ number: Int, _ text: String, _ attributes: [FsIPC.Attribute]) -> Bool {
    guard var dir = folder(), var f = try? dir.makeFile(String(number)) else { return false }
    guard (try? f.write(Array(text.utf8))) != nil else { return false }
    for a in attributes { _ = try? f.setAttribute(a) }
    return true
  }

  func remove(_ numbers: [Int]) {
    for n in numbers {
      if var node = try? ns?.open("/data/crash/\(n)") { _ = try? node.remove() }
    }
  }

  func notice(_ title: String, _ body: String, lamp: String) {
    guard var post = try? ns?.open("/svc/notices/post") else { return }
    _ = try? post.writeText(CrashFile.noticeLine(title: title, body: body, lamp: lamp))
  }

  /// Makes sure what was written is on the disk (the directory's sync).
  func sync() {
    guard let ns, let ch = try? ns.connect("/data") else { return }
    var data = FsIPC.DirectoryClient(channel: ch)
    _ = try? data.sync()
  }

  // MARK: A user crash

  /// A policy exception's name says which limit it was, when the kernel's report does: the count a channel or a port may hold.
  static func policyName(_ code: UInt64) -> String {
    switch code {
    case 16: "policy-error-channel-full"
    case 17: "policy-error-port-packets"
    case 19: "policy-error-port-observers"
    default: "policy-error"
    }
  }

  static func exceptionName(_ type: UInt32, code: UInt64 = 0) -> String {
    switch type {
    case 0x008: "general"
    case 0x108: "fatal-page-fault"
    case 0x208: "undefined-instruction"
    case 0x308: "sw-breakpoint"
    case 0x408: "hw-breakpoint"
    case 0x508: "unaligned-access"
    case 0x8208: policyName(code)
    default: "exception-" + CrashFile.hex(UInt64(type))
    }
  }

  func handle(_ message: Channel.Message) {
    guard let raw = message.handles.first else { return }
    let exception = Handle(raw: raw)
    for extra in message.handles.dropFirst() { _ = Handle(raw: extra) }
    guard let info = Exception.Info(message.bytes), let p = try? Exception.process(exception),
      let t = try? Exception.thread(exception)
    else { return }  // the exception handle closes: the process ends as it would without us
    let ownPid = (try? Process.current().info().koid) ?? 0
    guard info.pid != ownPid else { return }

    // Stop the rest of the process, so what is read is one moment's.
    let token = try? Process.suspend(p)
    let program = (try? p.name()) ?? "?"
    var words: [UInt64] = []
    for _ in 0..<5 {
      if let w = try? Thread.registers(t) {
        words = w
        break
      }
      sleep(until: Clock.monotonic() + 5_000_000)
    }
    let report = try? Exception.report(t)
    let arch = CrashFile.hostArch
    let a = CrashFile.anchors(arch: arch)
    func word(_ i: Int) -> UInt64 { i >= 0 && i < words.count ? words[i] : 0 }
    var threads: [(tid: UInt64, registers: [(String, UInt64)])] = []
    threads.append((info.tid, CrashFile.registers(words, arch: arch)))
    for tid in (try? Process.threads(p)) ?? [] where tid != info.tid {
      guard let other = try? p.child(tid) else { continue }
      var w: [UInt64]?
      for _ in 0..<5 {
        w = try? Thread.registers(other)
        if w != nil { break }
        sleep(until: Clock.monotonic() + 5_000_000)
      }
      if let w { threads.append((tid, CrashFile.registers(w, arch: arch))) }
    }
    let pc = word(a.pc)
    let backtrace = CrashFile.backtrace(pc: pc, fp: word(a.fp), link: word(a.link), record: a.record) { address, count in
      guard let bytes = try? Process.readMemory(p, at: address, count: count), bytes.count == count else { return nil }
      return bytes
    }
    var objects: [CrashObject] = []
    for m in (try? Process.mappings(p)) ?? [] {
      objects.append(CrashObject(base: m.base, size: m.size,
                                 permissions: (m.readable ? "r" : "-") + (m.writable ? "w" : "-") + (m.executable ? "x" : "-"),
                                 offset: m.vmoOffset, name: m.name))
    }
    let now = Clock.realtime() / 1_000_000_000
    let name = Self.exceptionName(report?.type ?? info.type, code: report?.code ?? 0)
    let crash = UserCrash(program: program, pid: info.pid, tid: info.tid, time: now, exception: name,
                          address: report?.address ?? 0, pc: pc, sp: word(a.sp), threads: threads, backtrace: backtrace,
                          objects: objects)
    let text = CrashFile.render(crash)
    let cause = CrashCause(program: program, exception: name, pc: CrashFile.relative(pc, objects))

    let decision = lock.withLock { () -> CrashBook.Decision in
      crashes += 1
      return book.note(cause, time: now, size: text.utf8.count)
    }
    print("crashd: \(program) (pid \(info.pid)) \(name) at \(CrashFile.hex(pc)), address \(CrashFile.hex(crash.address))")
    for (i, address) in backtrace.enumerated() { print("crashd:   \(i) \(CrashFile.locate(address, objects))") }
    var number = 0
    var mayHold = true
    switch decision {
    case .merge(let n, let count):
      number = n
      mayHold = false  // the same crash again: recorded as a count, never held
      lock.withLock { merged += 1 }
      if var dir = folder(), var f = try? dir.file(String(n)) { _ = try? f.setAttribute(.int64("Crash:Count", Int64(count))) }
    case .new(let n, let evict):
      number = n
      remove(evict)
      let attributes: [FsIPC.Attribute] = [
        .string("Crash:Kind", "user"), .string("Crash:Program", program), .int64("Crash:Pid", Int64(info.pid)),
        .int64("Crash:Time", now), .string("Crash:Fault", name), .string("Crash:Address", CrashFile.hex(crash.address)),
        .int64("Crash:Count", 1),
      ]
      if write(n, text, attributes) {
        notice("\(program) crashed", "\(name) at \(CrashFile.hex(pc)); record \(n)", lamp: "fail")
      } else {
        print("crashd: no volume: record \(n) not kept")
      }
    }

    // Hold it, if the bounds allow.
    let policy = lock.withLock { book.policy }
    let room = lock.withLock { book.mayHold(held.count) }
    if mayHold, room, let token {
      let entry = Held(pid: info.pid, program: program, number: number, exception: exception.release(),
                       process: p.release(), token: token.release(),
                       deadline: Clock.monotonic() + policy.holdSeconds * 1_000_000_000, debuggerSeen: false)
      lock.withLock { held.append(entry) }
    }
    // Otherwise `exception` closes with this call, and the thread goes on to its end.
  }

  // MARK: Held processes

  /// Lets go of a held process: the exception goes on (the process ends),
  /// the token and handle close.
  func release(_ h: Held) {
    var exception = Handle(raw: h.exception)
    try? Exception.setState(exception, .tryNext)
    _ = consume exception
    _ = Handle(raw: h.token)
    _ = Handle(raw: h.process)
    lock.withLock { released += 1 }
  }

  /// Releases what has run out, ended or been given up, and says when to look again.
  func service() -> Int64 {
    let now = Clock.monotonic()
    var next = now + 3_600_000_000_000
    let all = lock.withLock { () -> [Held] in
      let all = held
      return all
    }
    var keep: [Held] = []
    for var h in all {
      let p = Handle(raw: h.process)
      let info = try? Process.info(p)
      _ = p.release()
      let ended = info?.exited ?? true
      let attached = info?.debuggerAttached ?? false
      if attached { h.debuggerSeen = true }
      if ended {
        _ = Handle(raw: h.exception)
        _ = Handle(raw: h.token)
        _ = Handle(raw: h.process)
        continue
      }
      if h.debuggerSeen && !attached {  // the debugger let go
        release(h)
        continue
      }
      if !h.debuggerSeen && h.deadline <= now {
        release(h)
        continue
      }
      keep.append(h)
      next = min(next, now + 250_000_000)  // looking for a debugger or an end
      if !h.debuggerSeen { next = min(next, h.deadline) }
    }
    lock.withLock { held = keep }
    return next
  }

  func release(pid: UInt64) -> Bool {
    let found = lock.withLock { () -> Held? in
      guard let i = held.firstIndex(where: { $0.pid == pid }) else { return nil }
      return held.remove(at: i)
    }
    guard let found else { return false }
    release(found)
    return true
  }

  /// The thread that reads the exception channel and watches the holds.
  func run() {
    let target = Handle(raw: job)
    guard let channel = try? Exception.channel(of: target) else {
      _ = target.release()
      print("crashd: no exception channel on the job")
      return
    }
    _ = target.release()
    var wake = Clock.monotonic() + 3_600_000_000_000
    while true {
      _ = try? channel.wait(for: Signals.readable, deadline: wake)
      while let m = try? Channel.read(channel) { handle(m) }
      wake = service()
    }
  }

  // MARK: The kernel's record

  /// Publishes what the previous boot's panic left, then clears it.
  func publishKernel(_ bytes: [UInt8]) {
    let now = Clock.realtime() / 1_000_000_000
    let rendered = bytes.withUnsafeBytes { b in unsafe CrashFile.renderPanic(RawSpan(_unsafeBytes: b), time: now) }
    guard let rendered else {
      print("crashd: the previous boot's panic record didn't check")
      return
    }
    print("crashd: the previous boot panicked: \(rendered.message)")
    guard volume else {
      print("crashd: no volume: the record stays in the crash log region")
      return
    }
    let decision = lock.withLock { book.note(nil, time: now, size: rendered.text.utf8.count) }
    guard case .new(let number, let evict) = decision else { return }
    remove(evict)
    let attributes: [FsIPC.Attribute] = [
      .string("Crash:Kind", "kernel"), .string("Crash:Program", "kernel"), .int64("Crash:Time", now),
      .string("Crash:Fault", "panic"), .string("Crash:Message", rendered.message), .int64("Crash:Count", 1),
    ]
    guard write(number, rendered.text, attributes) else {
      print("crashd: couldn't write the kernel's record: it stays in the crash log region")
      return
    }
    sync()  // on the disk before the region is cleared
    lock.withLock { kernelRecords += 1 }
    if let system {
      let r = Handle(raw: system)
      do throws(Status) { try Power.clearCrashLog(r) } catch { print("crashd: couldn't clear the crash log region: \(error.rawValue)") }
      _ = r.release()
    }
    notice("The kernel panicked", "\(rendered.message); record \(number)", lamp: "fail")
    print("crashd: kernel record \(number) written")
  }

  // MARK: The tree

  var status: String {
    var s = "ready\nvolume \(volume ? "yes" : "no")\n"
    let (list, crashes, merged, released, kernel, records, bytes) = lock.withLock {
      (held, self.crashes, self.merged, self.released, kernelRecords, book.entries.count, book.bytes)
    }
    let now = Clock.monotonic()
    for h in list {
      let left = h.debuggerSeen ? "debugger" : String(max(0, (h.deadline - now) / 1_000_000_000)) + "s"
      s += "held \(h.pid) \(h.program) record \(h.number) \(left)\n"
    }
    s += "crashes \(crashes) merged \(merged) released \(released)\n"
    s += "kernel \(kernel)\nrecords \(records) bytes \(bytes)\n"
    return s
  }

  func command(_ text: String) throws(NodeError) {
    var line = Array(text.utf8)
    if line.last == 0x0A { line.removeLast() }
    let words = line.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    let verb = words.first ?? ""
    if NodeIPC.same(verb, "release"), words.count == 2 {
      if NodeIPC.same(words[1], "all") {
        for pid in lock.withLock({ held.map { $0.pid } }) { _ = release(pid: pid) }
      } else {
        guard let pid = UInt64(words[1]), release(pid: pid) else { throw .notFound }
      }
    } else if NodeIPC.same(verb, "panic"), words.count == 1 {
      guard let system else { throw .denied }
      var refused = false
      let r = Handle(raw: system)
      do throws(Status) { try Power.panicOnPurpose(r) } catch { refused = true }  // returns only if refused
      _ = r.release()
      if refused { throw .denied }
    } else {
      throw .invalid
    }
  }
}

@main struct CrashdService {
  static func main() {
    let start = Startup.current
    guard let job = start.take(HandleType.info(HandleType.jobDefault, 1)) else {
      Process.fail("no job to watch (its manifest's `jobs`)")
    }
    // The power range alone (its manifest's `power`, D201): the crash log's clearing and the test panic.
    let system = start.take(HandleType.info(HandleType.resource(.system), 6))?.release()
    let bootData = start.take(HandleType.info(HandleType.vmoBootData))
    let crashd = Crashd(ns: Namespace.process, job: job.release(), system: system)
    crashd.load()
    if let bootData, let record = BootCrashLog.read(bootData: bootData) { crashd.publishKernel(record) }
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { crashd.status })
    tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in try crashd.command(text) })
    guard (try? Thread.spawn { crashd.run() })?.release() != nil else { Process.fail("can't start the watcher") }
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    do throws(Status) {
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
