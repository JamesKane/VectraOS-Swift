// SPDX-License-Identifier: BSD-3-Clause

// bin/inspector (inspector(4), D115): the Inspector on croi, an app in
// Deskbar's menu (its manifest's `app Inspector`). A thread reads /proc
// (proc(4): each process's status line) once a second while someone is at
// the desktop and hands the lines to the window. While nobody is
// (Radharc's `idle`, D114), it waits on a counter the idle file's thread
// rings, so an empty desk wakes it for nothing.
//
// Its tree's `status` says what it shows, for its boot test: `ready`,
// `processes N`, `reads N`, `desktop idle` or `active`, a line a process
// (`process PID NAME`), `wakeups N` and `wake pending|none` (whether its loop's next wait ends at a deadline), and
// `reader parked|reading N`, the thread that reads /proc and the reads it has made. With INSPECTOR_TEST
// in its environment it logs `processes` and `desktop` as they change.

import IPC
import InspectorApp
import Kit
import KitPlatform
import Node
import Synchronization
import Sys
import VX
import VectraOSLibc

func fail(_ what: String) -> Never {
  print("inspector: FAILED: \(what)")
  Process.exit(code: 1)
}

/// What the threads bring the main thread, and what `status` says.
final class Inbox: Sendable {
  let lines = Mutex<([ProcLine], Int64, [AboutEntry])?>(nil)
  let idle = Mutex<Bool?>(nil)
  let status = Mutex("")
  /// The reader's /proc reads made, and whether it waits for the desk to be busy again.
  let performed = Atomic<Int>(0)
  let parked = Atomic<Bool>(false)
}

/// What the launcher and devmgr say each service's job is (D218): their `about` files, devmgr's only where it runs.
func readAbout(_ ns: Namespace) -> [AboutEntry] {
  var out: [AboutEntry] = []
  for path in ["/svc/launcher/about", "/svc/devmgr/about"] {
    guard var f = try? ns.open(path), let text = try? f.readText() else { continue }
    out.append(contentsOf: AboutEntry.parse(text))
  }
  return out
}

/// Every process's status line under /proc.
func readProc(_ ns: Namespace) -> [ProcLine] {
  guard let entries = try? ns.list("/proc") else { return [] }
  var out: [ProcLine] = []
  for e in entries {
    guard let pid = UInt64(e.name), var f = try? ns.open("/proc/\(pid)/status"), let text = try? f.readText(),
      var p = ProcLine.parse(pid: pid, text)
    else { continue }
    if var j = try? ns.open("/proc/\(pid)/jobs"), let jt = try? j.readText() {
      p.jobs = jt.split(whereSeparator: { $0 == " " || $0.isNewline }).compactMap { UInt64($0) }
    }
    out.append(p)
  }
  return out
}

@main struct InspectorMain {
  @MainActor static func main() async {
    let start = Startup.current
    guard let ns = processNamespace() else { fail("no namespace") }
    let testing = ns.getenv("INSPECTOR_TEST") != nil
    let inbox = Inbox()
    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: {
        inbox.status.withLock { $0 } + "reader \(inbox.parked.load(ordering: .sequentiallyConsistent) ? "parked" : "reading") \(inbox.performed.load(ordering: .sequentiallyConsistent))\n"
      })
      if (try? tree.serve(export)) != nil { _ = try? Thread.spawn { try? dispatcher.run() }.release() }
    }
    guard (try? ns.list("/proc")) != nil else { fail("no /proc (its manifest's `mount /proc proc`)") }
    guard let bell = try? Counter.create(), let bellCopy = try? bell.duplicate() else { fail("no counter") }
    let session: Session
    do { session = try Session() } catch { fail("no session: \(error)") }
    session.appName = "Inspector"
    let app = Inspector()
    app.onQuit = { session.stop() }
    do { _ = try session.open(app, width: 640, height: 420) } catch { fail("no window: \(error)") }
    let wake = session.waker
    // Whether someone is at the desktop: each change rings the reader's bell.
    let idle = Atomic(false)
    if let f = try? ns.open("/svc/windows/idle") {
      let raw = f.takeChannel().release(), bellRaw = bellCopy.release()
      _ = try? Thread.spawn {
        var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
        let bell = Handle(raw: bellRaw)
        while let bytes = try? file.read(offset: 0, max: 64), !bytes.isEmpty {
          let now = bytes.starts(with: Array("idle".utf8))
          idle.store(now, ordering: .sequentiallyConsistent)
          try? Counter.add(bell, 1)
          inbox.idle.withLock { $0 = now }
          wake()
        }
      }.release()
    }
    // /proc, once a second while someone is there.
    let bellRaw = bell.release()
    _ = try? Thread.spawn {
      let bell = Handle(raw: bellRaw)
      var seen = (try? Counter.read(bell)) ?? 0
      while true {
        if idle.load(ordering: .sequentiallyConsistent) {
          inbox.parked.store(true, ordering: .sequentiallyConsistent)
          try? Counter.wait(bell, until: seen + 1)
          inbox.parked.store(false, ordering: .sequentiallyConsistent)
        } else {
          let lines = readProc(ns)
          let about = readAbout(ns)
          inbox.performed.wrappingAdd(1, ordering: .sequentiallyConsistent)
          inbox.lines.withLock { $0 = (lines, Clock.monotonic(), about) }
          wake()
          try? Counter.wait(bell, until: seen + 1, deadline: Clock.monotonic() + 1_000_000_000)
        }
        seen = (try? Counter.read(bell)) ?? seen
      }
    }.release()
    var ready = false, reads = 0, desktopIdle = false
    var said = ""
    func report() {
      var lines: [String] = []
      if ready { lines.append("ready") }
      lines.append("processes \(app.processes.count)")
      lines.append("desktop " + (desktopIdle ? "idle" : "active"))
      let logged = lines.joined(separator: "\n")
      if testing, logged != said {
        let before = said.split(separator: "\n")
        for l in logged.split(separator: "\n") where !before.contains(l) { print("inspector: " + l) }
      }
      said = logged
      lines.append("reads \(reads)")
      for p in app.processes { lines.append("process \(p.pid) \(p.name)") }
      // Where each is listed (D218), by the launcher's and devmgr's `about`.
      for p in app.processes { lines.append("group \(p.pid) \(app.group(of: p).word)") }
      let wakeups = session.wakeups
      let wake = session.hasDeadline ? "pending" : "none"
      inbox.status.withLock { $0 = lines.joined(separator: "\n") + "\nwakeups \(wakeups)\nwake \(wake)\n" }
    }
    session.beforeFrame = { _ in
      if let i = inbox.idle.withLock({ i in defer { i = nil }; return i }) {
        desktopIdle = i
        app.paused = i
      }
      if let (lines, at, about) = inbox.lines.withLock({ x in defer { x = nil }; return x }) {
        app.update(lines, at: at, about: about)
        reads += 1
      }
    }
    session.afterFrame = { _ in
      ready = true
      report()
      return false
    }
    session.onWake = { report() }
    await session.run()
    Process.exit(code: 0)
  }
}
