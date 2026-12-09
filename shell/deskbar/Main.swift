// SPDX-License-Identifier: BSD-3-Clause

// bin/deskbar (deskbar(4), D114): Deskbar on croi, in full Swift, a panel
// at the screen's top right sized to what it shows. It wakes only when
// something it shows changes: each of its threads waits in one read or
// event, for Radharc's window list (`windows`: each change, then its
// entries), whether someone is at the desktop (`/svc/windows/idle`), the
// CPU gauge (`/proc/cpu`, open only while someone is, so proc samples
// nothing for an empty desk), the GPU and memory gauges (the GPU driver's `load` and `/proc/memory`, read once a second on a timed wait while someone is at the desktop),
// and Deskbar's settings (a watch on /data/Settings). The launcher's apps
// are read again with each change of the list (/svc/launcher/apps) and
// started through its `ctl`; a window is raised, hidden, shown or closed
// through `windows`. Radharc draws the clock in the place the panel leaves
// for it, so no thread here wakes for the time.
//
// Its tree's `status` says what it shows, for its boot test: `ready`,
// `screen W H`, `panel X Y W H` (where its window is, in the screen's
// pixels), `clock X Y W H`, `apps N` (the launcher's), `menu N` (those its
// menu lists: not a `test` app, manifest(6)), `menu open X Y W H` while
// its menu is, in the screen's pixels, `running NAME N` an app, and `icon NAME own` or `cube` after it,
// `desktop idle` or `active`, `cpu open` or `closed`, the gauges'
// readings, and `wakeups N`, its loop's. With DESKBAR_TEST in its environment it logs each change.

import DeskbarApp
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Settings
import Synchronization
import Sys
import UICore
import VX
import VectraOSLibc

func fail(_ what: String) -> Never {
  print("deskbar: FAILED: \(what)")
  Process.exit(code: 1)
}

/// What the threads bring the main thread.
final class Inbox: Sendable {
  let list = Mutex<[WindowItem]?>(nil)
  let spaces = Mutex<[WorkspaceItem]?>(nil)
  let cpu = Mutex<String?>(nil)
  let gpu = Mutex<String?>(nil)
  let memory = Mutex<String?>(nil)
  let idle = Mutex<Bool?>(nil)
  let capturing = Mutex<[String]?>(nil)
  let settings = Mutex(false)
  /// What `status` says, made by the main thread.
  let status = Mutex("")
}

/// Reads a file answered on change (D114) for good on a thread of its own,
/// giving each answer to `body`; ends when the file does.
func follow(_ ns: Namespace, _ path: String, _ body: @escaping @Sendable (String) -> Void) -> Bool {
  guard var f = try? ns.open(path) else { return false }
  let raw = f.takeChannel().release()
  return (try? Thread.spawn {
    var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
    while let bytes = try? file.read(offset: 0, max: 256), !bytes.isEmpty {
      body(String(decoding: bytes, as: UTF8.self))
    }
  })?.release() != nil
}

/// /proc/cpu, open only while someone is at the desktop and the gauges are
/// on (D114). It is opened and closed here; a thread of its own reads it
/// while it is open, and never closes it: closing it here ends that read.
final class CPUFile: @unchecked Sendable {
  let ns: Namespace
  let deliver: @Sendable (String) -> Void
  let lock = Lock()
  var raw: UInt32 = 0
  var active = false
  var on = true

  init(_ ns: Namespace, deliver: @escaping @Sendable (String) -> Void) {
    self.ns = ns
    self.deliver = deliver
  }

  var isOpen: Bool { lock.withLock { raw != 0 } }

  func set(active a: Bool? = nil, on o: Bool? = nil) {
    lock.withLock {
      if let a { active = a }
      if let o { on = o }
      let want = active && on
      if !want, raw != 0 {
        _ = Handle(raw: raw)  // closed: its reader's wait ends
        raw = 0
      } else if want, raw == 0, var f = try? ns.open("/proc/cpu") {
        let r = f.takeChannel().release()
        raw = r
        let deliver = deliver
        _ = (try? Thread.spawn {
          var file = NodeIPC.NodeClient(channel: Handle(raw: r))
          while let bytes = try? file.read(offset: 0, max: 64), !bytes.isEmpty {
            deliver(String(decoding: bytes, as: UTF8.self))
          }
          _ = file.takeChannel().release()  // ours to close, not the reader's
        })?.release()
      }
    }
  }
}

/// The GPU's share of the last second, from two readings of the driver's `load` (`/mnt/devmgr/dev/gpu0/load`) a second
/// apart, and the memory in use (`/proc/memory`), each second. A thread of its own waits on a bell for the first second after someone comes and for each second after, and
/// without a wait to end for none while nobody is at the desktop or the gauges are off, so it wakes nothing then.
final class Sampler: @unchecked Sendable {
  let ns: Namespace
  let deliver: @Sendable (_ gpu: String?, _ memory: String) -> Void
  let lock = Lock()
  let bell: UInt32
  var active = false
  var on = true

  init?(_ ns: Namespace, deliver: @escaping @Sendable (String?, String) -> Void) {
    guard let b = try? Counter.create(), let copy = try? b.duplicate() else { return nil }
    self.ns = ns
    self.deliver = deliver
    bell = copy.release()
    let raw = b.release()
    _ = try? Thread.spawn { [self] in
      let bell = Handle(raw: raw)
      var seen = (try? Counter.read(bell)) ?? 0
      var last: (busy: Int64, at: Int64)?
      while true {
        let (running, _) = lock.withLock { (active && on, 0) }
        if !running {
          last = nil
          try? Counter.wait(bell, until: seen + 1)
        } else {
          let now = Gauges.load(ns.readText("/mnt/devmgr/dev/gpu0/load") ?? "")
          var share: String?
          if let now, let was = last, let p = Gauges.share(from: was, to: now) { share = "busy \(p)\n" }
          last = now
          deliver(share, ns.readText("/proc/memory") ?? "")
          try? Counter.wait(bell, until: seen + 1, deadline: Clock.monotonic() + 1_000_000_000)
        }
        seen = (try? Counter.read(bell)) ?? seen
      }
    }.release()
  }

  func set(active a: Bool? = nil, on o: Bool? = nil) {
    lock.withLock {
      if let a { active = a }
      if let o { on = o }
    }
    let b = Handle(raw: bell)
    try? Counter.add(b, 1)
    _ = b.release()
  }
}

@MainActor final class NativeHost: DeskbarHost {
  let ns: Namespace
  let session: Session
  let bar: Deskbar
  let testing: Bool
  let inbox = Inbox()
  var windows: RadharcIPC.WindowsClient?
  var panel: KitWindow?
  var cpuFile: CPUFile?
  var sampler: Sampler?
  /// Deskbar's settings: the clock's hours, the gauges.
  var clock24 = true
  var showGauges = true
  var cpuText = "", gpuText = "", memoryText = ""
  var idle = false
  var clockAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  /// The screen, and the panel's place on it.
  var screen = (width: Int32(1280), height: Int32(800))
  var panelAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  /// The open menu's rectangle, in the screen's pixels.
  var menuAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  var ready = false
  var said = ""
  /// The icon files already said to be wrong.
  var badIcons: [String] = []

  init(ns: Namespace, session: Session, testing: Bool) {
    self.ns = ns
    self.session = session
    self.testing = testing
    bar = Deskbar(host: nil)
    bar.host = self
  }

  func say(_ line: String) { if testing { print("deskbar: " + line) } }

  func start(_ service: String) {
    guard var ctl = try? ns.open("/svc/launcher/ctl"), (try? ctl.writeText("start \(service)")) != nil else {
      say("start \(service): refused")
      return
    }
    Recent.note(Recent.apps, service, ns)
    say("started \(service)")
  }

  /// Tracker's Find: a query window, through the plumber (its `find`).
  func find() {
    let routed = (try? session.route(Route(type: "tracker/find", data: "find"))) != nil
    say(routed ? "find" : "find: nothing listens")
  }

  /// A recent item opened: a document routed by its type, a folder to
  /// Tracker (the plumber's folder rule), an app started.
  func open(recent item: String, kind: RecentKind) {
    switch kind {
    case .apps:
      start(item)
    case .folders:
      _ = try? session.route(Route(wdir: item, type: "text", data: item))
    case .documents:
      let f = item.split(separator: "\t", maxSplits: 1).map(String.init)
      guard f.count == 2 else { return }
      let folder = f[1].split(separator: "/").dropLast().joined(separator: "/")
      _ = try? session.route(Route(wdir: "/" + folder, type: f[0], data: f[1]))
    }
    say("recent \(kind.rawValue) \(item)")
  }

  func top(_ window: UInt32) { _ = try? windows?.top(id: window) }
  func hide(_ window: UInt32) { _ = try? windows?.hide(id: window) }
  func show(_ window: UInt32) { _ = try? windows?.show(id: window) }
  func close(_ window: UInt32) { _ = try? windows?.close(id: window) }
  func workspace(_ n: Int) { _ = try? windows?.workspace(UInt32(n)) }

  /// Locks the screen (D118): Radharc refuses if nothing could unlock it.
  func lock() {
    guard var ctl = try? ns.open("/svc/windows/ctl"), (try? ctl.writeText("lock")) != nil else {
      say("lock: refused")
      return
    }
    say("lock")
  }

  /// Restarts or powers off the machine: `reboot` or `poweroff` to the
  /// launcher's `machine` tree, which tells the services first.
  func restart() { power("reboot") }
  func powerOff() { power("poweroff") }
  func power(_ command: String) {
    guard var ctl = try? ns.open("/svc/machine/ctl"), (try? ctl.writeText(command)) != nil else {
      say("\(command): refused")
      return
    }
    say(command)
  }

  /// The drawer, notices' (D117), where the image has notices.
  func drawer() {
    guard var ctl = try? ns.open("/svc/notices/ctl"), (try? ctl.writeText("drawer")) != nil else {
      say("drawer: no notices")
      return
    }
    say("drawer")
  }

  func readApps() {
    guard var f = try? ns.open("/svc/launcher/apps"), let text = try? f.readText() else { return }
    bar.apps = AppEntry.parse(text)
    readIcons()
  }

  /// Each app's icon file, read again with the list (an app installed since, or whose file changed): one that
  /// can't be read or isn't an icon leaves the app its cube, and is said once in a test.
  func readIcons() {
    var wanted: [String] = []
    for a in bar.apps where !a.icon.isEmpty && !wanted.contains(a.icon) { wanted.append(a.icon) }
    for path in wanted {
      var shape: IconShape?
      var why = ""
      if var f = try? ns.open(path), let bytes = try? f.readAll() {
        do throws(IconFileError) { shape = try IconShape(file: bytes) } catch { why = "\(error)" }
      } else {
        why = "can't read it"
      }
      if shape == nil, !badIcons.contains(path) {
        badIcons.append(path)
        say("icon \(path): \(why)")
      }
      bar.setIcon(path, shape)
    }
    for old in bar.icons.map { $0.path } where !wanted.contains(old) { bar.setIcon(old, nil) }
  }

  func readSettings() {
    clock24 = Settings.value(Settings.clock24, ns).bool ?? true
    showGauges = Settings.value(Settings.gauges, ns).bool ?? true
    cpuFile?.set(on: showGauges)
    sampler?.set(on: showGauges)
    clockAt = nil  // given to Radharc again, with its hours
    say("settings clock \(clock24 ? 24 : 12) gauges \(showGauges ? "on" : "off")")
  }

  /// The Recent lists, read when the menu opens.
  var recentRead = false
  func readRecent() {
    bar.recent = [.documents: Recent.list(Recent.documents, ns), .folders: Recent.list(Recent.folders, ns),
                  .apps: Recent.list(Recent.apps, ns)]
  }

  nonisolated static func items(_ spaces: [RadharcIPC.WorkspaceInfo]) -> [WorkspaceItem] {
    spaces.map { WorkspaceItem(number: Int($0.number), tiled: $0.mode == .tile, current: $0.current) }
  }

  nonisolated static func items(_ entries: [RadharcIPC.WindowEntry], hidden: [UInt32]) -> [WindowItem] {
    entries.map {
      WindowItem(id: $0.id, title: $0.title, app: $0.app, focused: $0.focused, furniture: $0.desktop || $0.panel,
                 desktop: $0.desktop, hidden: hidden.contains($0.id))
    }
  }

  /// Before each frame: what the threads brought.
  func refresh() {
    if bar.open == .apps {
      // The apps again as the menu opens: one installed since the desk came
      // up (launcher(8)) is in it.
      if !recentRead {
        readRecent()
        readApps()
      }
      recentRead = true
    } else if bar.open == nil {
      recentRead = false
    }
    if let l = inbox.list.withLock({ l in defer { l = nil }; return l }) {
      bar.update(l)
      readApps()
    }
    if let s = inbox.spaces.withLock({ s in defer { s = nil }; return s }) { bar.workspaces = s }
    if inbox.settings.withLock({ c in defer { c = false }; return c }) { readSettings() }
    if let t = inbox.cpu.withLock({ t in defer { t = nil }; return t }) { cpuText = t }
    if let t = inbox.gpu.withLock({ t in defer { t = nil }; return t }) { gpuText = t }
    if let t = inbox.memory.withLock({ t in defer { t = nil }; return t }) { memoryText = t }
    if let i = inbox.idle.withLock({ i in defer { i = nil }; return i }) { idle = i }
    if let c = inbox.capturing.withLock({ c in defer { c = nil }; return c }) { bar.capturing = c }
    bar.gauges = showGauges ? [Gauges.cpu(cpuText), Gauges.gpu(gpuText), Gauges.memory(memoryText)] : []
    report()
  }

  /// `status`, and in a test each line that changed.
  func report() {
    var lines: [String] = []
    if ready { lines.append("ready") }
    if let c = clockAt { lines.append("clock \(c.x) \(c.y) \(c.width) \(c.height) \(clock24 ? 24 : 12)") }
    lines.append("screen \(screen.width) \(screen.height)")
    if let p = panelAt { lines.append("panel \(p.x) \(p.y) \(p.width) \(p.height)") }
    lines.append("apps \(bar.apps.count)")
    lines.append("menu \(bar.ordinaryApps.count + bar.preferenceApps.count)")
    if let m = menuAt { lines.append("menu open \(m.x) \(m.y) \(m.width) \(m.height)") }
    if !bar.workspaces.isEmpty {
      lines.append("workspaces " + bar.workspaces.map { ($0.tiled ? "T" : "S") + ($0.current ? "*" : "") }.joined(separator: " "))
    }
    for a in bar.running {
      lines.append("running \(a.name) \(a.windows.count)")
      lines.append("icon \(a.name) " + (bar.hasIcon(forApp: a.name) ? "own" : "cube"))
    }
    lines.append("desktop " + (idle ? "idle" : "active"))
    if !bar.capturing.isEmpty { lines.append("capturing " + bar.capturing.joined(separator: " ")) }
    lines.append("gauges " + (showGauges ? "on" : "off"))
    lines.append("cpu " + (cpuFile?.isOpen == true ? "open" : "closed"))
    for g in bar.gauges { lines.append("gauge \(g.name) \(g.reading)") }
    let text = lines.joined(separator: "\n") + "\n"
    if testing, text != said {
      let before = said.split(separator: "\n")
      for l in text.split(separator: "\n") where !before.contains(l) { say(String(l)) }
    }
    said = text
    let wakeups = session.wakeups
    inbox.status.withLock { $0 = text + "wakeups \(wakeups)\n" }
  }

  /// After a frame: the panel sized to what it shows, and the clock's
  /// place given to Radharc.
  func fit(_ w: KitWindow) {
    guard w === panel else { return }
    let h = Int32(bar.height(w.runner.ui.painter).rounded(.up))
    // The window list and the screen are in device pixels; the panel is laid out in logical ones (D203).
    let k = Float(w.configuration?.scale ?? 120) / 120
    if Int32(w.runner.ui.height) != h, let me = try? windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel }) {
      _ = try? windows?.resize(id: me.id, width: UInt32((Theme.cqw(15) * k).rounded()), height: UInt32((Float(h) * k).rounded()))
    }
    // Where the panel is, for its menu's room, and where the menu is.
    if let me = try? windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel }) {
      let a = me.area
      panelAt = (Int32(a.x), Int32(a.y), Int32(a.width), Int32(a.height))
      bar.place = (Float(a.x) / k, Float(a.y) / k, Float(a.width) / k, Float(a.height) / k, Float(screen.width) / k,
                   Float(screen.height) / k)
    }
    var menu: (x: Int32, y: Int32, width: Int32, height: Int32)?
    if let p = panelAt, bar.open != nil,
      let n = w.runner.ui.access.first(where: { $0.role == .menu && $0.label != "VectraOS" }), n.width > 0
    {
      menu = (p.x + Int32((n.x * k).rounded()), p.y + Int32((n.y * k).rounded()), Int32((n.width * k).rounded()),
              Int32((n.height * k).rounded()))
    }
    if menu.map({ $0 != menuAt ?? (0, 0, 0, 0) }) ?? (menuAt != nil) {
      menuAt = menu
      report()
    }
    if let n = w.runner.ui.access.first(where: { $0.label == "Clock" }) {
      let at = (x: Int32(n.x.rounded()), y: Int32(n.y.rounded()), width: Int32(n.width.rounded()),
                height: Int32(n.height.rounded()))
      if clockAt.map({ $0 != at }) ?? true {
        clockAt = at
        session.showClock(w, x: at.x, y: at.y, width: at.width, height: at.height, hours24: clock24)
      }
    }
    if !ready {
      ready = true
      report()
    }
  }

  func run() throws {
    guard let cch = try? ns.connect("/svc/windows/compositor"), let wch = try? ns.connect("/svc/windows/windows"),
      let feed = try? ns.connect("/svc/windows/windows")
    else { throw Status.notFound }
    var compositor = RadharcIPC.CompositorClient(channel: cch)
    if let info = try? compositor.screen() { screen = (Int32(info.width), Int32(info.height)) }
    windows = RadharcIPC.WindowsClient(channel: wch)
    readApps()
    // Flush in the corner (Fitts's law: a corner is the easiest place to hit).
    let width = Int32(Theme.cqw(15))
    let corner = Deskbar.corner(screenWidth: screen.width, width: width)
    bar.place = (Float(corner.x), Float(corner.y), Float(width), 80, Float(screen.width), Float(screen.height))
    panel = try session.open(bar, width: width, height: 80, at: Deskbar.corner(screenWidth: screen.width, width: width),
                             panel: true)
    let wake = session.waker, inbox = self.inbox
    // The window list, as it changes.
    let feedRaw = feed.release()
    _ = try Thread.spawn {
      var w = RadharcIPC.WindowsClient(channel: Handle(raw: feedRaw))
      // Asked before the list is read, and again before each reading, so no change is missed.
      try? w.watch()
      if let e = try? w.entries() { inbox.list.withLock { $0 = NativeHost.items(e, hidden: (try? w.hidden()) ?? []) } }
      if let s = try? w.workspaces() { inbox.spaces.withLock { $0 = NativeHost.items(s) } }
      wake()
      while let event = try? w.nextEvent() {
        guard case .changed = event else { continue }
        try? w.watch()
        guard let e = try? w.entries() else { continue }
        let hidden = (try? w.hidden()) ?? []
        inbox.list.withLock { $0 = NativeHost.items(e, hidden: hidden) }
        if let s = try? w.workspaces() { inbox.spaces.withLock { $0 = NativeHost.items(s) } }
        wake()
      }
    }.release()
    // The gauges, while someone is at the desktop: the CPU's, and the GPU's share and the memory in use, sampled once a second.
    let cpu = CPUFile(ns) { text in
      inbox.cpu.withLock { $0 = text }
      wake()
    }
    cpuFile = cpu
    let sampler = Sampler(ns) { gpu, memory in
      if let gpu { inbox.gpu.withLock { $0 = gpu } }
      inbox.memory.withLock { $0 = memory }
      wake()
    }
    self.sampler = sampler
    _ = follow(ns, "/svc/windows/idle") { text in
      let idle = text.hasPrefix("idle")
      cpu.set(active: !idle)
      sampler?.set(active: !idle)
      inbox.idle.withLock { $0 = idle }
      wake()
    }
    // Who holds `capture`, as it changes: the lamp (D175).
    _ = follow(ns, "/svc/windows/capturing") { text in
      inbox.capturing.withLock { $0 = Deskbar.holders(text) }
      wake()
    }
    // Deskbar's settings, at start and as they change.
    readSettings()
    if let watch = Settings.watch(ns) {
      let raw = watch.takeChannel().release()
      _ = try Thread.spawn {
        var w = NodeIPC.NodeClient(channel: Handle(raw: raw))
        while let e = try? w.nextEvent() {
          guard case .changed(let c) = e, Settings.touches(c, "Deskbar") else { continue }
          inbox.settings.withLock { $0 = true }
          wake()
        }
      }.release()
    }
  }
}

@main struct DeskbarMain {
  @MainActor static func main() async {
    let start = Startup.current
    guard let ns = processNamespace() else { fail("no namespace") }
    let session: Session
    do { session = try Session() } catch { fail("no session: \(error)") }
    session.appName = "Deskbar"
    let host = NativeHost(ns: ns, session: session, testing: ns.getenv("DESKBAR_TEST") != nil)
    // Its tree: `status`, for its test and for rc.
    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      let inbox = host.inbox
      tree.text("status", read: { inbox.status.withLock { $0 } })
      if (try? tree.serve(export)) != nil { _ = try? Thread.spawn { try? dispatcher.run() }.release() }
    }
    session.beforeFrame = { _ in host.refresh() }
    // (A wake that draws nothing still counts in `status`.)
    session.onWake = { host.report() }
    session.afterFrame = { w in
      host.fit(w)
      return false
    }
    do { try host.run() } catch { fail("can't start: \(error)") }
    await session.run()
    print("deskbar: ended")
    Process.exit(code: 0)
  }
}
