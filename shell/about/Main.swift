// SPDX-License-Identifier: BSD-3-Clause

// bin/about (about(4), D211): About VectraOS on croi, an app in Deskbar's menu
// (its manifest's `app About`). A thread reads the files About shows once a
// second while someone is at the desktop and hands the texts to the window;
// the ones that never change (the release, the CPUs, the GPU, the NPU) are read once. While nobody is (Radharc's `idle`, D114), it waits on a
// counter the idle file's thread rings, so an empty desk wakes it for nothing.
//
// Its tree's `status` says what it shows, for its boot test: `ready`,
// `desktop idle` or `active`, `reads N`, a line a section (`section TITLE`)
// and a line a row (`row LABEL: VALUE`).

import AboutApp
import IPC
import Kit
import KitPlatform
import Node
import Synchronization
import Sys
import VX
import VectraOSLibc

func fail(_ what: String) -> Never {
  print("about: FAILED: \(what)")
  Process.exit(code: 1)
}

/// What the threads bring the main thread, and what `status` says.
final class Inbox: Sendable {
  let reading = Mutex<AboutReading?>(nil)
  let idle = Mutex<Bool?>(nil)
  let status = Mutex("")
  let performed = Atomic<Int>(0)
}

/// A file's text; empty if it isn't served or can't be read.
func text(_ ns: Namespace, _ path: String) -> String {
  guard var f = try? ns.open(path), let t = try? f.readText() else { return "" }
  return t
}

@main struct AboutMain {
  @MainActor static func main() async {
    let start = Startup.current
    guard let ns = processNamespace() else { fail("no namespace") }
    let inbox = Inbox()
    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { inbox.status.withLock { $0 } })
      if (try? tree.serve(export)) != nil { _ = try? Thread.spawn { try? dispatcher.run() }.release() }
    }
    guard let bell = try? Counter.create(), let bellCopy = try? bell.duplicate() else { fail("no counter") }
    let session: Session
    do { session = try Session() } catch { fail("no session: \(error)") }
    session.appName = "About"
    let app = About()
    app.onQuit = { session.stop() }
    do { _ = try session.open(app, width: 540, height: 370) } catch { fail("no window: \(error)") }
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
    // The files, once a second while someone is there.
    let bellRaw = bell.release()
    _ = try? Thread.spawn {
      let bell = Handle(raw: bellRaw)
      var seen = (try? Counter.read(bell)) ?? 0
      var fixed = AboutReading()
      while true {
        if idle.load(ordering: .sequentiallyConsistent) {
          try? Counter.wait(bell, until: seen + 1)
        } else {
          if fixed.release.isEmpty { fixed.release = text(ns, "/etc/release") }
          if fixed.cpus.isEmpty { fixed.cpus = text(ns, "/mnt/devmgr/cpus") }
          if fixed.gpu.isEmpty { fixed.gpu = text(ns, "/mnt/devmgr/dev/gpu0/status") }
          if fixed.npu.isEmpty { fixed.npu = text(ns, "/mnt/devmgr/dev/accel/0/caps") }
          var r = fixed
          r.memory = text(ns, "/proc/memory")
          r.volume = text(ns, "/mnt/fs/status")
          r.network = text(ns, "/net/ipifc/0/status")
          r.windows = text(ns, "/svc/windows/status")
          r.uptime = Clock.monotonic()
          inbox.performed.wrappingAdd(1, ordering: .sequentiallyConsistent)
          inbox.reading.withLock { $0 = r }
          wake()
          try? Counter.wait(bell, until: seen + 1, deadline: Clock.monotonic() + 1_000_000_000)
        }
        seen = (try? Counter.read(bell)) ?? seen
      }
    }.release()
    var ready = false, desktopIdle = false
    func report() {
      var lines: [String] = []
      if ready { lines.append("ready") }
      lines.append("desktop " + (desktopIdle ? "idle" : "active"))
      lines.append("reads \(inbox.performed.load(ordering: .sequentiallyConsistent))")
      for s in app.sections {
        lines.append("section \(s.title)")
        for row in s.rows { lines.append("row \(row.label): \(row.value)") }
      }
      inbox.status.withLock { $0 = lines.joined(separator: "\n") + "\n" }
    }
    session.beforeFrame = { _ in
      if let i = inbox.idle.withLock({ i in defer { i = nil }; return i }) { desktopIdle = i }
      if let r = inbox.reading.withLock({ x in defer { x = nil }; return x }) { app.update(r) }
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
