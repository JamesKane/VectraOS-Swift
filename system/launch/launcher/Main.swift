// SPDX-License-Identifier: BSD-3-Clause

// bin/launcher, natively (V2's item 4): the program userboot starts. Its
// programs are bootfs's `bin/NAME`, its manifests bootfs's
// `etc/manifests/*.manifest`; it launches every service in a job and a
// process of its own, loaded from bootfs (Process.start), and supervises
// them for good, or, given `launcher.until=SERVICE` on the kernel's
// command line (userboot passes it as the environment), until that
// service ends, and exits with its return code: how a boot test runs
// a client to its end.

import Directives
import IPC
import Launch
import Node
import Sys
#if canImport(BootSlot)
import BootSlot
#endif

/// UTC's backstop: the earliest it may read (2026-01-01T00:00:00Z, in ns),
/// until the time service sets it (D48). Fuchsia's is its build's time;
/// ours is moved forward now and then.
let utcBackstop: Int64 = 1_767_225_600 * 1_000_000_000

/// Push and run, where bootfs has `etc/launcher/push` (a cpu image's):
/// its first line, `SERVICE PATH`, names a directory of that service's tree
/// (`fs volume/bin`), made once the service has answered. A program
/// there is started in place of bootfs's `bin/` one of its name: its
/// bytes, given as memory, made runnable here with the VMEX resource, so
/// no other service holds the right to make code.
final class Push: @unchecked Sendable {
  let service: String
  let path: String
  let vmex: UInt32
  let launcher: Launcher
  /// Each pushed build's VMO, the latest of each name, kept while
  /// processes start from it.
  let held = Locked<[(name: String, vmo: UInt32)]>([])

  @discardableResult
  init(_ text: String, vmex: UInt32, launcher: Launcher) {
    // Its first line with words, `#` comments dropped.
    let words = Directives.lines(Array(text.utf8)).map { Directives.words($0) }.first { !$0.isEmpty } ?? []
    service = words.first ?? "fs"
    path = words.count > 1 ? words[1] : "volume/bin"
    self.vmex = vmex
    self.launcher = launcher
    print("launcher: programs pushed to \(service)/\(path) run before bootfs's")
    launcher.readied = { [self] name in if NodeIPC.same(name, service) { made() } }
    launcher.pushed = { [self] name in program(name) }
  }

  /// The directory, made if it isn't there.
  func made() {
    guard var root = try? launcher.open(service), (try? root.walk(path)) == nil else { return }
    var names = NodeIPC.names(path)
    guard let last = names.popLast() else { return }
    _ = try? root.create(last, kind: .directory, in: names.joined(separator: "/"))
  }

  /// The pushed build of `name`, if there is one.
  func program(_ name: String) -> ProgramEntry? {
    guard NodeIPC.isValidName(name), var root = try? launcher.open(service),
      var file = try? root.open(path + "/" + name)
    else { return nil }
    // Named, so its mappings say they are a pushed build's (D102).
    guard let (image, size) = runnable(&file, vmex: vmex, label: "push:" + name) else { return nil }
    let old = held.withLock { h -> UInt32? in
      let i = h.firstIndex { NodeIPC.same($0.name, name) }
      let old = i.map { h[$0].vmo }
      if let i { h.remove(at: i) }
      h.append((name, image))
      return old
    }
    if let old { _ = Handle(raw: old) }  // closed: what started from it maps it still
    return ProgramEntry(image: image, offset: 0, length: size, name: name)
  }
}

/// Whether `name` starts with `prefix`, and the rest (bytes).
func dropping(_ prefix: StaticString, _ name: String) -> String? {
  let p = unsafe UnsafeBufferPointer(start: prefix.utf8Start, count: prefix.utf8CodeUnitCount)
  guard unsafe name.utf8.starts(with: p) else { return nil }
  return String(decoding: name.utf8.dropFirst(prefix.utf8CodeUnitCount), as: UTF8.self)
}

@main struct Main {
  static func main() {
    let start = Startup.current
    guard let job = start.take(HandleType.info(HandleType.jobDefault)),
      let bootfs = start.take(HandleType.info(HandleType.vmoBootfs))
    else { Process.fail("started without a job or bootfs") }

    var programs: [(name: String, entry: ProgramEntry)] = []
    var manifests: [(path: String, text: String)] = []
    var push: String?
    // `etc/launcher/apps`: apps installed on the volume (D188); bootfs's
    // `lib/` files, which a tier 1 program installed there links against.
    var appsText: String?
    var libraries: [ProgramEntry] = []
    do throws(Status) {
      for file in try ProgramEntry.bootfs(bootfs) {
        // Read through a mapping of its pages (V1 cut vmo_read, D37).
        func text() throws(Status) -> String {
          let first = file.offset & ~4095
          let mapping = try VMO.map(bootfs, offset: first, length: file.offset + file.length - first, writable: false)
          return String(decoding: mapping.read(at: file.offset - first, count: file.length), as: UTF8.self)
        }
        if let name = dropping("bin/", file.name) {
          programs.append((name, file))
        } else if dropping("etc/manifests/", file.name) != nil, file.name.utf8.reversed().starts(with: ".manifest".utf8.reversed()) {
          manifests.append((file.name, try text()))
        } else if dropping("etc/launcher/push", file.name).map({ $0.isEmpty }) ?? false {
          push = try text()
        } else if dropping("etc/launcher/apps", file.name).map({ $0.isEmpty }) ?? false {
          appsText = try text()
        } else if dropping("lib/", file.name) != nil {
          libraries.append(file)
        }
      }
    } catch {
      Process.fail("can't read bootfs: \(error.rawValue)")
    }
    guard !manifests.isEmpty else { Process.fail("no manifests in bootfs (etc/manifests)") }
    print("launcher: \(programs.count) program(s), \(manifests.count) manifest(s) in bootfs")

    // The programs' entries borrow bootfs: the launcher holds it, for
    // restarts long after (its last use here was once a duplicate, after
    // which it closed, and no bootfs program could start again).
    // Named, so a process's mappings of its programs say where they are
    // from (/proc/trace's procs, D102).
    try? bootfs.setName("bootfs")
    let bootfsRaw = bootfs.raw
    let grantable = try? bootfs.duplicate()
    let launcher: Launcher
    do throws(Status) {
      launcher = try Launcher(programs: programs, image: bootfs, rootJob: job)
    } catch {
      Process.fail("can't start: \(error.rawValue)")
    }
    // What manifests may grant: userboot's ranged root resources, bootfs,
    // the boot data and the debuglog.
    var vmex: UInt32?
    for kind in [ResourceKind.mmio, .irq, .ioport, .smc, .system] {
      guard let r = start.take(HandleType.info(HandleType.resource(kind))) else { continue }
      // Push and run's: VMEX alone, to make a pushed build runnable.
      // The same right makes an app installed on the volume runnable (D188).
      if kind == .system, push != nil || appsText != nil {
        vmex = (try? Resource.create(parent: r, kind: .system, base: SystemResource.vmex, size: 1, name: "push"))?.release()
      }
      // `reload`'s, in the cpu images: hot reload (D122).
      if kind == .system, push != nil,
        let reload = try? Resource.create(parent: r, kind: .system, base: SystemResource.vmex, size: 1, name: "reload")
      {
        launcher.allow(reload: reload)
      }
      // `tracing`'s: the kernel's trace and samples alone (D102).
      if kind == .system,
        let tracing = try? Resource.create(parent: r, kind: .system, base: SystemResource.tracing, size: 1, name: "tracing")
      {
        launcher.allow(tracing: tracing)
      }
      // `info`'s: the CPUs' counts alone (D114).
      if kind == .system,
        let info = try? Resource.create(parent: r, kind: .system, base: SystemResource.info, size: 1, name: "info")
      {
        launcher.allow(info: info)
      }
      // `profile`'s: scheduling profiles alone; `gpupriority`'s: the right to the GPU's high and realtime groups (D198).
      if kind == .system,
        let profile = try? Resource.create(parent: r, kind: .system, base: SystemResource.profile, size: 1, name: "profile")
      {
        launcher.allow(profile: profile)
      }
      if kind == .system,
        let gpu = try? Resource.create(parent: r, kind: .system, base: SystemResource.gpuPriority, size: 1, name: "gpupriority")
      {
        launcher.allow(gpuPriority: gpu)
      }
      // `cpucontrol`'s: how fast the CPUs run, which power(8) says.
      if kind == .system,
        let cpu = try? Resource.create(parent: r, kind: .system, base: CPUScale.systemBase, size: 1, name: "cpucontrol")
      {
        launcher.allow(cpuControl: cpu)
      }
      // `power`'s, `iommu`'s and `msi`'s: crashd's and devmgr's own ranges, in place of the whole root.
      if kind == .system {
        if let range = try? Resource.create(parent: r, kind: .system, base: Power.systemBase, size: 1, name: "power") {
          launcher.allow(power: range)
        }
        if let range = try? Resource.create(parent: r, kind: .system, base: DMA.iommuSystemBase, size: 1, name: "iommu") {
          launcher.allow(iommu: range)
        }
        if let range = try? Resource.create(parent: r, kind: .system, base: Interrupt.msiSystemBase, size: 1, name: "msi") {
          launcher.allow(msi: range)
        }
      }
      launcher.allow(resource: kind, r)
    }
    if let push, let vmex { Push(push, vmex: vmex, launcher: launcher) }
    var volume: Volume?
    if let appsText, let vmex {
      let v = Volume(appsText, vmex: vmex, launcher: launcher, bootfs: bootfsRaw, libraries: libraries)
      launcher.volume = v.source
      volume = v
    }
    if let copy = grantable { launcher.allow(bootfs: copy) }
    if let data = start.take(HandleType.info(HandleType.vmoBootData)) { launcher.allow(bootData: data) }
    if let ring = start.take(HandleType.info(HandleType.vmoDebuglog)),
      let counter = start.take(HandleType.info(HandleType.debuglogCounter))
    {
      launcher.allow(debuglog: ring, counter: counter)
    }
    // The UTC page (D48): every process reads it, the time service (`clock`)
    // writes it; until then it reads the backstop.
    launcher.log = { line in print("launcher: \(line)") }
    launcher.detail = { line in Log.debug("launcher: \(line)") }
    // `croi.log=` (D209): the launcher's own level, and each program's, in its LOG.
    launcher.logSpecs = LogSpec.specs(in: BootOptions.strings)
    if let level = LogSpec.level(in: launcher.logSpecs, for: "launcher"), let severity = LogSpec.severity(of: level) {
      Log.level = severity
    }
    Log.pace()
    do throws(Status) {
      launcher.allow(utcPage: try UTCPage.create(backstop: utcBackstop))
    } catch {
      print("launcher: no UTC page: \(error.rawValue)")
    }
    do throws(LaunchError) {
      try launcher.start(manifests)
    } catch {
      Process.fail(error.description)
    }
    print("launcher: started")
    volume?.scan()
    commitBoot(launcher)
    // The listing is /svc/launcher/status, which `cat` reads; here it is DEBUG, and at ERROR once, on a failed exit (D209).
    if Log.enabled(Log.Severity.debug) {
      for line in Directives.lines(launcher.status) { Log.debug("launcher:   \(line)") }
    }

    guard let until = BootOptions.value("launcher.until") else {
      // Supervises for good.
      while true { sleep(until: Int64.max) }
    }
    let code: Int64
    do throws(LaunchError) {
      code = try launcher.waitForExit(until)
    } catch {
      Process.fail(error.description)
    }
    print("launcher: \(until) exited with \(code)")
    if code != 0 {
      for line in Directives.lines(launcher.status) { Log.error("launcher:   \(line)") }
    } else if Log.enabled(Log.Severity.debug) {
      for line in Directives.lines(launcher.status) { Log.debug("launcher:   \(line)") }
    }
    print("launcher: shutting down")
    launcher.stop()
    reportDrops()
    Process.exit(code: code)
  }
}

/// The run's `log.dropped` budget (D209): the records the console never
/// printed since the boot, once it has caught up with what was written.
func reportDrops() {
  Debuglog.waitForConsole(deadline: Clock.monotonic() + 2_000_000_000)
  guard let dropped = Debuglog.dropped() else { return }
  print("  budget name=log.dropped value=\(dropped) unit=count limit=0")
}

/// The boot is good (D204): every service of the manifests started, which is what `launcher.start` returns
/// for. If the ESP holds a slot record whose trial is this boot, the trial is committed: it becomes the
/// good slot and the system it replaced the spare, through the esp service, which the launcher starts and
/// reaches as no one else does. `update.commit=manual` on the command line leaves it to `update --commit`.
/// An image with no esp service, or a machine with no installed system, or an ESP with no record, has
/// nothing to commit, and this says nothing.
func commitBoot(_ launcher: Launcher) {
  guard var root = try? launcher.open("esp"), let slot = try? root.open("volume/croi/slot") else { return }
  var file = NodeFile(slot)
  guard let bytes = try? file.read(offset: 0, max: BootSlot.Record.size), let record = BootSlot.Record.decode(bytes.span.bytes),
    record.state == .trial
  else { return }
  if let manual = BootOptions.value("update.commit"), NodeIPC.same(manual, "manual") {
    print("launcher: update.commit=manual: slot \(record.active.name) stays on trial until update --commit")
    return
  }
  guard case .success(let committed) = BootSlot.commit(record) else { return }
  let raw = committed.encode()
  var out: [UInt8] = []
  for i in 0..<BootSlot.Record.size { out.append(raw[i]) }
  do throws(NodeFile.Failure) {
    try file.write(offset: 0, out)
    try file.finish()
    print("launcher: slot \(committed.active.name) committed: the boot is good")
  } catch {
    print("launcher: slot \(record.active.name) not committed: \(error)")
  }
}
