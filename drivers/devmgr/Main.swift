// SPDX-License-Identifier: BSD-3-Clause

// bin/devmgr (M3g, architecture §9; V2 item 7c, D74): finds the machine's
// devices, binds drivers to them by their match records (bootfs's
// etc/drivers), and runs a driver host per bound device, given that
// device's resources and nothing more. Its manifest grants it MMIO, IRQ,
// I/O port (amd64) and system resources, the boot data, and `programs`:
// bootfs and a job, under which it runs the hosts with system/launch/lib,
// so they restart by policy like any service.
//
// It reads the firmware's tables from the RSDP in the boot data, loads
// ACPI's namespace with our AML interpreter, its regions over this
// machine (drivers/devmgr/lib/Firmware.swift), enumerates PCI over the
// MCFG's ECAM (each bus mapped as it is walked), names each IOMMU the
// tables describe to the kernel (IOMMUs.swift), and lists ACPI's present
// devices, its platform devices, with their _CRS. A PCI function's host
// gets its BARs, configuration space, its interrupt routed through _PRT,
// an MSI allocation and a BTI on the IOMMU that covers it; a platform
// device's, its _CRS ranges and interrupt and the stub's BTI, and
// `--noncoherent` where its _CCA says its DMA isn't (Grants.swift); the
// ranges of the devices firmware links it to, with `--bar=INDEX:ROLE`
// saying which, an SMC function where a board rule names one, its
// `platform/SERVICE` directory at /dev/acpi (its clocks, resets and
// power), and the SCMI agent's tree at /dev/scmi where it uses SCMI
// (Platform.swift). The power class's hosts start first.
//
// On a machine whose firmware gave only a devicetree, the loader made the
// tables and the boot data carries the tree (D154): devmgr reads it as a
// bus (drivers/bus/dt), its devices matched by `match dt`, each given its
// `reg` ranges, first interrupt and the stub's BTI, `--noncoherent`
// where the tree says its DMA isn't, its `platform/SERVICE` directory at
// /dev/dt (its `compatible`, its links and its node), and the tree of each provider
// its links name at /dev/provider/SERVICE, whose host starts first
// (Links.swift). Without an MCFG there is no PCI.
//
// It serves its tree at once, so the launcher sees it ready while it
// binds; `status` grows as it goes, and ends with `bound N`.
//   status             a line a device: name, ids, class, driver host, state, DMA
//   iommus             each unit and whether the kernel took it
//   enumeration        how long finding the PCI functions took, buses mapped
//   acpi               the tables, and how long loading and _STA took
//   devicetree         the tree's devices: ranges, interrupts, DMA, links, notes
//   dev/               the classes' device directories (D82), granted as /dev
//   drivers/SERVICE/   each driver host's own tree
//   platform/SERVICE/  a platform device's clocks, resets and power; a tree
//                      device's compatible, links and node

import DevMgr
import DeviceTreeBus
import Directives
import DriverHost
import IPC
import Launch
import Fdt
import Node
import PCI
import Sys
import TDACPI

/// A device and what devmgr did about it.
final class Entry: @unchecked Sendable {
  let device: Device
  /// Its driver's match record, and so its program.
  let driver: DriverManifest?
  var program: String? { driver?.name }
  var state: String
  /// Whether its host runs, as `state` says: what a provider's lookup reads.
  var running = false
  /// Its tree path or ACPI path as bytes. A provider is found by comparing
  /// these in loops, never Strings through closures: on arm64 a short
  /// String (an ACPI path, `\_SB_.I2C3`) read so came out corrupt and
  /// faulted (CLAUDE.md, toolchain pitfalls).
  let key: [UInt8]
  /// Where its BTI came from.
  var dma = "-"
  /// The device whose host serves it as a provider, where it has no
  /// driver and its registers are that device's (Links.sharedOwners).
  var servedBy: Entry?
  /// The supplies of its host's current start (Supplies.swift), under the
  /// findings' lock; nil until a host starts with windows.
  var supplySet: SupplySet?
  /// Its DMA's coherence and where that comes from (D168): its driver's
  /// record, else its _CCA or its devicetree's property, else none.
  var coherence: DMACoherence {
    if let a = device.acpi {
      return DMACoherence.choose(record: driver, firmware: a.hasCCA ? a.coherent : nil)
    }
    if let d = device.dt { return DMACoherence.choose(record: driver, firmware: d.coherent, firmwareSource: "devicetree") }
    return DMACoherence.choose(record: driver, firmware: nil)
  }
  init(device: Device, driver: DriverManifest?) {
    self.device = device
    self.driver = driver
    state = driver == nil ? "unbound" : "not started"
    key = Entry.bytes(device.dt?.path ?? device.acpi?.path ?? "")
  }

  static func bytes(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    for b in s.utf8 { out.append(b) }
    return out
  }

  static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var i = 0
    while i < a.count {
      if a[i] != b[i] { return false }
      i += 1
    }
    return true
  }

  /// The running entry whose path is `path`.
  static func running(_ entries: [Entry], _ path: String) -> Entry? {
    let key = bytes(path)
    for e in entries where !e.key.isEmpty && equal(e.key, key) {
      if e.running { return e }
      if let o = e.servedBy, o.running { return o }
    }
    return nil
  }

  /// The index in `entries` of the entry with a program that provides
  /// `path`.
  static func provider(_ entries: [Entry], _ path: String) -> Int? {
    let key = bytes(path)
    guard !key.isEmpty else { return nil }
    var i = 0
    while i < entries.count {
      if equal(entries[i].key, key) {
        if entries[i].program != nil { return i }
        // A provider with no driver whose registers are another's: that
        // one's host serves it (Links.sharedOwners).
        if let o = entries[i].servedBy { return entries.firstIndex { $0 === o } }
      }
      i += 1
    }
    return nil
  }
  var service: String? { program.map { "\($0)-" + (device.pci?.address.description ?? device.name) } }
}

/// What the tree shows, as devmgr learns it.
final class Findings: @unchecked Sendable {
  let lock = Lock()
  var entries: [Entry] = []
  var iommus = "not yet\n"
  var enumeration = "not yet\n"
  var acpi = "not yet\n"
  var devicetree = "not yet\n"
  var done = false
  /// The MMIO pages granted to each host (Pages.swift).
  let pages = PageLedger()

  /// The links `service`'s host holds supplies for (Supplies.swift), in the
  /// order to power the device up; empty where it has none.
  func supplies(of service: String) -> [SupplyLink] {
    let set = lock.withLock { entries.first { $0.service.map { same($0, service) } == true }?.supplySet }
    return set?.links ?? []
  }

  /// Ends `service`'s supplies (SupplySet.end): its host has `afterNs` to
  /// release before the kernel takes its windows and BTI. Blocks until they
  /// have ended; one result a link.
  func end(service: String, afterNs: Int64) -> [SupplyEnding] {
    let set = lock.withLock { entries.first { $0.service.map { same($0, service) } == true }?.supplySet }
    return set?.end(afterNs: afterNs) ?? []
  }

  var status: String {
    lock.withLock {
      entries.map { e in
        let cls = e.device.pci.map {
          hex(UInt32($0.classCode), digits: 2) + "." + hex(UInt32($0.subclass), digits: 2) + "."
            + hex(UInt32($0.progIF), digits: 2)
        } ?? "-"
        // A device with DMA says its coherence and where that comes from.
        let dma = same(e.dma, "-") || same(e.dma, "none") ? "" : " coherence \(e.coherence.description)"
        // A device granted windows as VMOs says how many supplies hold them.
        let supplies = e.supplySet.map { $0.windows > 0 ? " supplies \($0.count)" : "" } ?? ""
        return "\(e.device.name) \(e.device.ids) \(cls) \(e.service ?? "-") \(e.state) dma \(e.dma)\(dma)\(supplies)\n"
      }.joined() + pages.sharedText + (done ? "bound \(entries.filter { same($0.state, "running") }.count)\n" : "")
    }
  }
}

/// What carries out a power action (PowerOrder.swift, D170): the SCMI
/// agent's `ctl`, devmgr's own AML for the device's power resources, or a
/// reset controller's driver's `ctl`.
struct LauncherPower: PowerActuator, @unchecked Sendable {
  let launcher: Launcher
  /// The SCMI agent's service, once it runs.
  let agent: Locked<String?>
  /// The device's ACPI path, for its power resources.
  let path: String
  let resource: @Sendable (String, Bool) -> Bool
  /// A word written through devmgr's own mapping (`power-write`).
  var memory: @Sendable (UInt64, UInt32) -> Bool = { _, _ in false }

  func run(_ a: PowerAction) -> Bool {
    switch a.target {
    case .memory:
      let w = a.line.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      guard w.count == 3, let address = DriverIndex.wide(w[1]), let value = DriverIndex.wide(w[2]) else { return false }
      return memory(address, UInt32(truncatingIfNeeded: value))
    case .scmi:
      guard let service = agent.withLock({ $0 }) else { return false }
      return write(service, a.line)
    case .resource: return resource(path, same(a.line, "on"))
    case .provider(let service): return write(service, a.line)
    }
  }

  func write(_ service: String, _ line: String) -> Bool {
    var ctl = try? launcher.open(service)
    return (try? ctl?.writeText(line + "\n", "ctl")) != nil
  }
}

/// The driver host of a device devmgr powers: ended for a power off, which
/// frees its pages, and started again for a power on, its tree mounted in
/// devmgr's again.
struct LauncherHost: HostControl, @unchecked Sendable {
  let launcher: Launcher
  let tree: NodeTree
  let findings: Findings
  let entries: [Entry]

  func entry(_ service: String) -> Entry? {
    for e in entries { if let s = e.service, same(s, service) { return e } }
    return nil
  }

  func endHost(_ service: String) {
    _ = try? launcher.end(service)
    findings.pages.release(host: service)
    if let e = entry(service) {
      findings.lock.withLock {
        // Its supplies and the resources they were made from go with it, so
        // its next start makes its grants anew (the kernel refuses a new
        // exclusive resource beside one still open).
        e.supplySet = nil
        e.state = "powered off"
        e.running = false
      }
    }
  }

  func startHost(_ service: String) -> Bool {
    guard let e = entry(service) else { return false }
    let wanted = e.device.acpi.map { PageLedger.claims($0) } ?? []
    if !wanted.isEmpty, let held = findings.pages.claim(host: service, wanted) {
      findings.lock.withLock { e.state = "refused: page " + Pages.hex(held.page) + " is " + held.host + "'s" }
      return false
    }
    _ = try? launcher.restart(service)
    // The host serves its tree once it has probed: up to 15 s.
    let deadline = Clock.monotonic() + 15_000_000_000
    while Clock.monotonic() < deadline {
      if let channel = try? launcher.channel(to: service) {
        _ = tree.mount("drivers/\(service)", channel)
        // A GPU's tree at dev/gpu<n> as well (D173): a device devmgr powers up
        // is started here, at boot too, not where other classes are mounted.
        // n is its place among the GPUs, so a restart mounts the same name.
        if let d = e.driver, same(d.deviceClass, "gpu"), let again = try? launcher.channel(to: service) {
          var n = 0
          for x in entries {
            if x === e { break }
            if x.service != nil, let dx = x.driver, same(dx.deviceClass, "gpu") { n += 1 }
          }
          _ = tree.mount("dev/gpu\(n)", again)
        }
        findings.lock.withLock {
          e.state = "running"
          e.running = true
        }
        return true
      }
      sleep(until: Clock.monotonic() + 100_000_000)
    }
    findings.lock.withLock { e.state = "failed" }
    return false
  }
}

/// ACPI's namespace, kept after loading for what devmgr evaluates later:
/// a platform device's power, which its driver asks for (/dev/acpi/power).
final class ACPIState<C: ConfigSpace>: @unchecked Sendable {
  let lock = Lock()
  var ns: TDACPI.Namespace
  let host: MachineHost<C>
  /// The power resources devmgr has turned on.
  var turnedOn: [Int] = []

  init(_ ns: TDACPI.Namespace, host: MachineHost<C>) {
    self.ns = ns
    self.host = host
  }

  /// Turns device `path` on (D0) or off: the power resources its _PR0
  /// names, and its _DSD power-supply's, then its _PS0; or _PS3 first, then
  /// the resources off. A resource devmgr hasn't yet turned on has its _ON
  /// run whatever its _STA says, as Linux does (firmware may have set
  /// _STA's bit and left the rest undone); one it has, not again; and off,
  /// a resource it turned on. What it ran, as a line; throws if it has no
  /// power resources or a method failed.
  func power(_ path: String, on: Bool) throws(ACPIError) -> String {
    try lock.withLock { () throws(ACPIError) -> String in
      let (d, resources) = try powerResources(path)
      var ran: [String] = []
      if !on, try ns.childValue(d, "_PS3", host: host) != nil { ran.append("_PS3") }
      for r in on ? resources : resources.reversed() where turnedOn.contains(r) != on {
        _ = try ns.setPower(r, on: on, checkStatus: false, host: host)
        if on { turnedOn.append(r) } else { turnedOn.removeAll { $0 == r } }
        ran.append(String(decoding: ns.path(r), as: UTF8.self) + (on ? "._ON" : "._OFF"))
      }
      if on, try ns.childValue(d, "_PS0", host: host) != nil { ran.append("_PS0") }
      return ran.isEmpty ? "already \(on ? "on" : "off")" : ran.joined(separator: " ")
    }
  }

  /// Whether every power resource of device `path` says it is on (_STA's
  /// bit 0), as firmware left them: a driver asks before it reads the
  /// registers of a device firmware may have left lit (linlon(3)).
  func firmwareOn(_ path: String) throws(ACPIError) -> Bool {
    try lock.withLock { () throws(ACPIError) -> Bool in
      for r in try powerResources(path).resources {
        guard let s = try ns.childValue(r, "_STA", host: host)?.integer, s & 1 != 0 else { return false }
      }
      return true
    }
  }

  /// A word written through the host's mapping (a record's `power-write`).
  func writeWord(_ address: UInt64, _ value: UInt32) -> Bool { lock.withLock { host.writeWord(address, value) } }

  /// devmgr's `cpus` and `thermal` (Performance.swift), under the lock.
  func performanceText() -> String { lock.withLock { ns.performanceText(host: host) } }
  func thermalText() -> String { lock.withLock { ns.thermalText(host: host) } }

  /// Device `path`'s node and the power resources its _PR0 names, and its
  /// _DSD power-supply's. Under the lock.
  func powerResources(_ path: String) throws(ACPIError) -> (device: Int, resources: [Int]) {
    guard let d = ns.lookup(Array(path.utf8)) else { throw ACPIError.notFound }
    var nodes = [d]
    for p in try ns.deviceProperties(d, host: host) where p.name.elementsEqual("power-supply".utf8) {
      nodes += TDACPI.Namespace.referencedNodes(p.value)
    }
    nodes += npuCoreDevices(&ns, d, host: host)
    var resources: [Int] = []
    for n in nodes {
      // The NPU's cores' _PR0 name its own resource again: once, in the order first met.
      for r in try ns.powerResources(n, host: host) where !resources.contains(r) { resources.append(r) }
    }
    guard !resources.isEmpty else { throw ACPIError.notFound }
    return (d, resources)
  }
}

/// A bootfs file's bytes, through a mapping of its pages (V1 cut vmo_read, D37).
func read(_ bootfs: borrowing Handle, _ file: ProgramEntry) -> [UInt8]? {
  let first = file.offset & ~4095
  guard let m = try? VMO.map(bootfs, offset: first, length: file.offset + file.length - first, writable: false) else {
    return nil
  }
  return m.read(at: file.offset - first, count: file.length)
}

@main struct DevMgrProgram {
  static func main() {
    let start = Startup.current
    guard let mmio = start.take(HandleType.info(HandleType.resource(.mmio))) else {
      Process.fail("no MMIO resource (its manifest's `resource mmio`)")
    }
    guard let bootfs = start.take(HandleType.info(HandleType.vmoBootfs)),
      let job = start.take(HandleType.info(HandleType.jobDefault))
    else { Process.fail("no bootfs or job (its manifest's `programs`)") }
    // Kept raw for devmgr's life: grants borrow them, and the hosts' programs
    // are loaded from bootfs.
    let mmioRaw = mmio.release()
    let bootfsRaw = bootfs.release()
    let ioRaw = start.take(HandleType.info(HandleType.resource(.ioport)))?.release() ?? 0
    let irqRaw = start.take(HandleType.info(HandleType.resource(.irq)))?.release() ?? 0
    // arm64's SMC functions, for firmware a board rule names (FirmwareCall).
    let smcRaw = start.take(HandleType.info(HandleType.resource(.smc)))?.release() ?? 0
    // The system resource: the IOMMUs, the MSI resource for the hosts'
    // allocations, and the power resource for /dev/reboot.
    var iommuResource: UInt32 = 0, msiRaw: UInt32 = 0, powerRaw: UInt32 = 0
    // Each is a range the launcher makes for its manifest's `iommu`, `msi` and `power` (D201): devmgr holds no
    // wider system resource, so it can't make another range (the GPU priority's, for one).
    iommuResource = start.take(HandleType.info(HandleType.resource(.system), 7))?.release() ?? 0
    msiRaw = start.take(HandleType.info(HandleType.resource(.system), 8))?.release() ?? 0
    powerRaw = start.take(HandleType.info(HandleType.resource(.system), 6))?.release() ?? 0

    // The tree, served at once.
    let findings = Findings()
    let dispatcher: IPCDispatcher
    do { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { findings.status })
    // What each driver host is, as the launcher's `about` says of a service, in the group `drivers` (D218).
    let aboutText = Locked<String>("")
    tree.text("about", read: { aboutText.withLock { $0 } })
    tree.text("iommus", read: { findings.lock.withLock { findings.iommus } })
    tree.text("enumeration", read: { findings.lock.withLock { findings.enumeration } })
    tree.text("acpi", read: { findings.lock.withLock { findings.acpi } })
    tree.text("devicetree", read: { findings.lock.withLock { findings.devicetree } })
    // The classes' device directories (D82), bound in as their drivers come;
    // manifests mount them at /dev and /net.
    tree.directory("dev")
    tree.directory("net")
    tree.directory("platform")
    // /dev/reboot (D79): a command a line, `reboot`, `poweroff`,
    // `warmboot` or `quiesce`, through the power resource; poweroff on amd64
    // takes \_S5's sleep types, known once ACPI's namespace has loaded.
    // Each of the first three quiesces first, and `quiesce` alone is the
    // launcher's at its shutdown (devmgr's manifest): every device devmgr
    // powers by its graph has its supplies and host ended, so its driver
    // stops it (mali(3) its MCU) before a reset that may not reset it, then
    // every PCI function's bus mastering goes off. A warm boot (D101) takes
    // the images written to /dev/warm, with every running tree device held
    // in reset too (each put back if the kernel refuses). A driver whose
    // manifest says `poweroff` (a PMIC's) takes poweroff first, through
    // its ctl, and the firmware is asked only if it can't.
    let sleepTypes = Locked<(UInt8, UInt8)?>(nil)
    let graphPower = Locked<(stop: @Sendable () -> Void, restore: @Sendable () -> Void)?>(nil)
    let busMastering = Locked<(stop: @Sendable () -> Void, restore: @Sendable () -> Void)?>(nil)
    let treeResets = Locked<(stop: @Sendable () -> Void, restore: @Sendable () -> Void)?>(nil)
    // Once: a second quiesce (the launcher's, then rc's reboot) finds the
    // devices already stopped.
    let quiesced = Locked(false)
    let quiesce: @Sendable () -> Void = {
      let first = quiesced.withLock { q -> Bool in
        if q { return false }
        q = true
        return true
      }
      guard first else { return }
      let t = Clock.monotonic()
      graphPower.withLock { $0 }?.stop()
      busMastering.withLock { $0 }?.stop()
      print("devmgr: quiesced in \((Clock.monotonic() - t) / 1_000_000) ms")
    }
    let driverPowerOff = Locked<(service: String, off: @Sendable () -> Bool)?>(nil)
    // The devicetree's thermal zones' lines (D160), once their sensors'
    // drivers can be asked, and its CPUs' (D161), once their providers'.
    let treeThermal = Locked<(@Sendable () -> String)?>(nil)
    let treeCPUs = Locked<(@Sendable () -> String)?>(nil)
    var staged: [(node: TreeNode, vmo: UInt32)] = []
    for (name, capacity) in [("kernel", UInt64(64) << 20), ("bootfs", UInt64(512) << 20), ("cmdline", UInt64(4096))] {
      do throws(Status) {
        let vmo = try VMO.create(size: Int(capacity))
        let node = try tree.memory("dev/warm/" + name, growable: try vmo.duplicate(), capacity: capacity)
        staged.append((node, vmo.release()))
      } catch {
        print("devmgr: no /dev/warm/\(name): \(error.rawValue)")
      }
    }
    let warm = staged
    tree.text("dev/reboot", read: { "" }, write: { (text: String) throws(NodeError) in
      for line in Directives.lines(text) where !line.isEmpty {
        let power = Handle(raw: powerRaw)  // borrowed: devmgr's for its life
        var failed: Status?
        if same(line, "quiesce") {
          quiesce()
        } else if same(line, "reboot") {
          print("devmgr: rebooting, as /dev/reboot asked")
          quiesce()
          do throws(Status) { try Power.reboot(power) } catch { failed = error }
        } else if same(line, "poweroff") {
          print("devmgr: powering off, as /dev/reboot asked")
          quiesce()
          if let d = driverPowerOff.withLock({ $0 }) {
            if d.off() {
              _ = power.release()
              continue
            }
            print("devmgr: \(d.service) didn't take poweroff: asking the firmware")
          }
          do throws(Status) { try Power.poweroff(power, sleepTypes: sleepTypes.withLock { $0 }) } catch { failed = error }
        } else if same(line, "warmboot") {
          let already = quiesced.withLock { $0 }
          let stops = (already ? [] : [graphPower.withLock { $0 }, busMastering.withLock { $0 }]) + [treeResets.withLock { $0 }]
          failed = warmboot(power, warm, tree, stops.compactMap { $0 })
        } else {
          _ = power.release()
          throw .invalid
        }
        _ = power.release()
        if let failed { throw failed == .invalidArgs ? .invalid : .unsupported }
      }
    })
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    do throws(Status) {
      try tree.serve(export)
      _ = try Thread.spawn { _ = try? dispatcher.run() }.release()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }

    // The firmware's tables, from the RSDP in the boot data, and the
    // devicetree the loader made them from, if it did.
    let memory = PhysicalMemory(mmioRoot: mmioRaw)
    // AML that writes a page devmgr granted a host (D167) maps it through
    // devmgr's copy of that grant.
    memory.granted = { findings.pages.resource(covering: $0) }
    let ports = ioRaw != 0 ? PortSpace(ioportRoot: ioRaw) : nil
    let t0 = Clock.monotonic()
    var tableSet: TableSet?
    var treeBytes: [UInt8]?
    if let data = start.take(HandleType.info(HandleType.vmoBootData)) {
      treeBytes = devicetree(bootData: data)
      if let at = rsdpAddress(bootData: data), let bytes = memory.bytes(at, 36), let rsdp = try? RSDP(bytes) {
        tableSet = try? TableSet(rsdp: rsdp, read: { memory.bytes($0, $1) })
      }
    }
    let tablesRead = Clock.monotonic() - t0
    guard let tableSet else { Process.fail("no ACPI tables from the boot data (its manifest's `bootdata`)") }

    // ECAM: the MCFG's windows for segment 0 (a host bridge each), each bus
    // mapped as it is walked.
    var windows: [MCFG.Window] = []
    if let t = tableSet.table(MCFG.signature), let mcfg = try? MCFG(t) {
      windows = mcfg.windows.filter { $0.segment == 0 }
    }
    if windows.isEmpty { print("devmgr: no MCFG: no PCI") }
    let ecam = ECAMWindows(mmioRoot: mmioRaw, windows: windows.map {
      ECAMWindows.Window(base: $0.base, startBus: $0.startBus, endBus: $0.endBus)
    })

    // ACPI's namespace, its regions over this machine.
    let host = MachineHost(
      readMemory: { memory.read($0, width: $1) }, writeMemory: { memory.write($0, width: $1, $2) },
      readPort: ports.map { p in { p.read($0, width: $1) } }, writePort: ports.map { p in { p.write($0, width: $1, $2) } },
      config: ecam)
    let acpi = loadNamespace(tableSet, host: host)
    sleepTypes.withLock { $0 = acpi.sleepTypes }
    let acpiState = acpi.namespace.map { ACPIState($0, host: host) }
    // The power service's (power(8), D130): each processor's _CPC and each
    // thermal zone's temperature and trips, evaluated as they are read;
    // then the devicetree's zones, each read from its sensor's driver.
    tree.text("cpus", read: { (acpiState?.performanceText() ?? "") + (treeCPUs.withLock { $0 }?() ?? "") })
    tree.text("thermal", read: { (acpiState?.thermalText() ?? "") + (treeThermal.withLock { $0 }?() ?? "") })
    let oemID = tableSet.fadt?.table.oemID ?? [], oemTableID = tableSet.fadt?.table.oemTableID ?? []
    let acpiSummary = "tables read in \(tablesRead / 1000) us\n" + acpi.summary
      + "physical pages mapped \(memory.mappedPages)\n"
    findings.lock.withLock { findings.acpi = acpiSummary }
    // The whole summary is the `acpi` file; the console has what failed.
    for line in Directives.lines(acpiSummary) { Log.debug("devmgr: acpi: \(line)") }
    for line in acpi.failures { Log.warning("devmgr: acpi: \(line)") }

    // A devicetree machine's devices (D154): the tree read as a bus.
    var treeDevices: [TreeDevice] = []
    var treeZones: [TreeZone] = []
    var treeCPUList: [TreeCPU] = []
    var treeSummary = "no devicetree\n"
    if let treeBytes {
      let span = treeBytes.span
      if let fdt = Fdt(span.bytes) {
        #if arch(arm64)
          treeDevices = DeviceTreeBus.devices(fdt, coherentByDefault: false)
        #else
          treeDevices = DeviceTreeBus.devices(fdt, coherentByDefault: true)
        #endif
        treeZones = DeviceTreeBus.thermalZones(fdt)
        treeCPUList = DeviceTreeBus.cpus(fdt, devices: treeDevices)
        treeSummary = treeDevices.map { $0.summary }.joined()
      } else {
        treeSummary = "devicetree unreadable (\(treeBytes.count) bytes)\n"
      }
    }
    let treeText = treeSummary
    findings.lock.withLock { findings.devicetree = treeText }

    // The PCI functions.
    let t1 = Clock.monotonic()
    let functions = ecam.windows.flatMap { enumerate(ecam, bus: $0.startBus) }
    // For a warm boot: each function's command register with Bus Master
    // Enable (bit 2) cleared, and put back as it was.
    let addresses = functions.map { $0.address }
    let saved = Locked<[UInt16]>([])
    busMastering.withLock {
      $0 = (stop: {
        saved.withLock { s in
          s = addresses.map { ecam.read16($0, 4) }
          for (a, command) in zip(addresses, s) { ecam.write16(a, 4, command & ~(1 << 2)) }
        }
      }, restore: {
        saved.withLock { s in for (a, command) in zip(addresses, s) { ecam.write16(a, 4, command) } }
      })
    }
    // For a panic's warm boot (D196): each function's bus mastering off, as the
    // kernel's panic replays it, which a panic can't ask us to do. Registered through
    // a resource for the register's page, made from the MMIO root devmgr holds.
    var panicList = PanicList.Outcome()
    if powerRaw != 0 {
      let power = Handle(raw: powerRaw)  // borrowed: devmgr's for its life
      let root = Handle(raw: mmioRaw)
      for f in functions {
        guard f.address.segment == 0, let w = ecam.window(f.address.bus) else { continue }
        let register = PanicList.commandRegister(base: w.base, f.address)
        do throws(Status) {
          try PanicList.register(power: power, root: root, key: PanicList.key(f.address), register: register,
                                 steps: PanicList.busMasterOff(register: register))
          panicList.registered += 1
        } catch {
          panicList.refused += 1
        }
      }
      _ = power.release()
      _ = root.release()
    }
    let busMasters = addresses.filter { ecam.read16($0, Register.command) & Command.busMaster != 0 }.count
    let enumerated = Clock.monotonic() - t1
    let enumeration = "\(functions.count) functions in \(enumerated / 1000) us, \(ecam.mappedBuses) buses mapped\n"
      + "bus mastering on at start: \(busMasters)\n"
      + "panic quiesce list: \(panicList.text)\n"
    findings.lock.withLock { findings.enumeration = enumeration }

    // The IOMMUs, each named to the kernel; the stub where none covers a device.
    var units: [(raw: UInt32, name: String)] = []
    var unitBases: [UInt64] = []  // units' registers, in order
    var iommuLines = ""
    var iommusRefused: [String] = []
    var stub: UInt32 = 0
    if iommuResource != 0 {
      let resource = Handle(raw: iommuResource)  // kept: devmgr's for its life
      for u in IOMMUs.units(tableSet, functions: functions) {
        do throws(Status) {
          units.append((try DMA.iommu(resource: resource, type: u.type, descriptor: u.descriptor).release(), u.name))
          unitBases.append(u.registerBase)
          iommuLines += "\(u.name) ok\n"
        } catch {
          let line = "\(u.name) refused \(error.rawValue)"
          iommusRefused.append(line)
          iommuLines += line + "\n"
        }
      }
      stub = (try? DMA.stubIOMMU(resource: resource))?.release() ?? 0
      _ = resource.release()
    } else {
      iommusRefused.append("no system resource: no DMA")
      iommuLines += "no system resource: no DMA\n"
    }
    if units.isEmpty {
      iommusRefused.append("no IOMMU: DMA is passthrough")
      iommuLines += "no IOMMU: DMA is passthrough\n"
    }
    // Platform devices the IORT names (D146), translated by their SMMUv3.
    let iort = tableSet.table(IORT.signature).flatMap { try? IORT($0) }
    findings.lock.withLock { findings.iommus = iommuLines }
    for line in Directives.lines(iommuLines) { Log.debug("devmgr: iommu: \(line)") }
    for line in iommusRefused { Log.warning("devmgr: iommu: \(line)") }

    // The drivers' match records, every driver.manifest in bootfs's etc/drivers.
    var programs: [(name: String, entry: ProgramEntry)] = []
    var driverText = ""
    // bootfs's lib/firmware/: each file a driver's record may name (D164).
    var firmwareCollected: [(path: String, entry: ProgramEntry)] = []
    let image = Handle(raw: bootfsRaw)  // kept
    do throws(Status) {
      for file in try ProgramEntry.bootfs(image) {
        if file.name.utf8.starts(with: "bin/".utf8) {
          programs.append((String(decoding: file.name.utf8.dropFirst(4), as: UTF8.self), file))
        } else if file.name.utf8.starts(with: "lib/firmware/".utf8) {
          firmwareCollected.append((String(decoding: file.name.utf8.dropFirst(13), as: UTF8.self), file))
        } else if file.name.utf8.elementsEqual("etc/drivers".utf8), let bytes = read(image, file) {
          driverText = String(decoding: bytes, as: UTF8.self)
        }
      }
    } catch {
      Process.fail("can't read bootfs: \(error.rawValue)")
    }
    _ = image.release()
    let index: DriverIndex
    do throws(IndexError) { index = try DriverIndex(text: driverText, file: "etc/drivers") } catch {
      Process.fail("\(error.description)")
    }
    let devices = functions.map { Device(pci: $0) } + acpi.devices.map { Device(acpi: $0) }
      + treeDevices.map { Device(dt: $0) }
    let entries = devices.map { d -> Entry in
      switch index.match(d) {
      case .driver(let i): return Entry(device: d, driver: index.drivers[i])
      case .none: return Entry(device: d, driver: nil)
      case .ambiguous(let names):
        let e = Entry(device: d, driver: nil)
        e.state = "ambiguous: " + names.joined(separator: " ")
        return e
      }
    }
    findings.lock.withLock { findings.entries = entries }
    print("devmgr: \(functions.count) PCI functions, \(acpi.devices.count) ACPI devices, \(treeDevices.count) devicetree devices, \(units.count) IOMMUs; \(entries.filter { $0.program != nil }.count) to bind")

    // A bound function decodes its BARs; bus mastering is its driver's to turn on.
    for e in entries where e.program != nil {
      guard let f = e.device.pci else { continue }
      var command = ecam.read16(f.address, Register.command)
      if f.bars.contains(where: { $0.space == .memory }) { command |= Command.memory }
      if f.bars.contains(where: { $0.space == .io }) { command |= Command.io }
      ecam.write16(f.address, Register.command, command)
    }

    // Driver hosts, each a service of devmgr's own launcher.
    let launcher: Launcher
    do throws(Status) {
      launcher = try Launcher(programs: programs, rootJob: job)
    } catch {
      Process.fail("can't make a launcher: \(error.rawValue)")
    }
    // The drivers' levels (`croi.log=`), which the launcher that started
    // devmgr handed on.
    launcher.logSpecs = LogSpec.specs(in: BootOptions.strings)
    let firstWindow = ecam.windows.first
    // A platform device's directory (Platform.swift), its host's
    // /dev/acpi: its clocks and resets, as firmware's tables name them, and
    // `power`, which runs its power resources' _ON or _OFF, AML being
    // devmgr's alone.
    var platformDirectories: [(service: String, node: TreeNode)] = []
    // A provider's host's service, by its tree path or ACPI path, once it
    // runs.
    let providerService = { (path: String) -> String? in
      findings.lock.withLock { Entry.running(entries, path)?.service }
    }
    // The devicetree's CPUs (D161), their clocks' and supplies' drivers
    // named once they run.
    let cpuList = treeCPUList
    if !cpuList.isEmpty {
      treeCPUs.withLock { $0 = { cpuList.map { $0.line(service: providerService) + "\n" }.joined() } }
    }
    // The devicetree's zones (D160): each sensor's driver's `temperatures`
    // read once for every zone it reads.
    let zones = treeZones
    if !zones.isEmpty {
      treeThermal.withLock {
        $0 = {
          var read: [(sensor: String, text: String)] = []
          var out = ""
          for z in zones {
            if !read.contains(where: { same($0.sensor, z.sensor) }) {
              var text = ""
              if let s = providerService(z.sensor), var host = try? launcher.open(s) {
                text = (try? host.readText("temperatures")) ?? ""
              }
              read.append((z.sensor, text))
            }
            let text = read.first { same($0.sensor, z.sensor) }?.text ?? ""
            out += ZoneReading(zone: z, celsius: ZoneReading.celsius(temperatures: text, sensor: z.cell)).line + "\n"
          }
          return out
        }
      }
    }
    // A tree device's, its host's /dev/dt: its node's `compatible`, a line
    // each, its links, and its node's properties and those under it.
    for e in entries {
      guard let d = e.device.dt, let service = e.service else { continue }
      let base = "platform/\(service)"
      let node = tree.directory(base)
      tree.text(base + "/compatible", read: { d.compatibles.map { $0 + "\n" }.joined() })
      tree.text(base + "/links", read: { Links.text(d.links, service: providerService) })
      tree.text(base + "/node", read: { d.properties })
      platformDirectories.append((service, node))
    }
    for e in entries {
      guard let a = e.device.acpi, let service = e.service else { continue }
      let base = "platform/\(service)"
      let node = tree.directory(base)
      tree.text(base + "/clocks", read: {
        a.links.filter { same($0.kind, "clock") }.map { "\($0.cells.first ?? 0) \($0.name)\n" }.joined()
      })
      tree.text(base + "/resets", read: {
        a.links.filter { same($0.kind, "reset") }.map { "\($0.provider) \($0.cells.first ?? 0) \($0.name)\n" }.joined()
      })
      tree.text(base + "/links", read: { Links.text(a.links, service: providerService) })
      tree.text(base + "/properties", read: { a.properties })
      if a.powered, let acpiState {
        let path = a.path
        // Until a driver sets it, what firmware left: its resources' _STA.
        let state = Locked<String?>(nil)
        tree.text(base + "/power", read: {
          if let set = state.withLock({ $0 }) { return set }
          return (try? acpiState.firmwareOn(path)) == true ? "on\n" : "off\n"
        }, write: { (text: String) throws(NodeError) in
          for line in Directives.lines(text) where !line.isEmpty {
            let on = same(line, "on")
            guard on || same(line, "off") else { throw .invalid }
            do throws(ACPIError) {
              let ran = try acpiState.power(path, on: on)
              print("devmgr: \(service): power \(line): \(ran)")
              state.withLock { $0 = line + "\n" }
            } catch {
              Log.warning("devmgr: \(service): power \(line) failed: \(error.name)")
              throw .unsupported
            }
          }
        })
      }
      platformDirectories.append((service, node))
    }
    let platform = platformDirectories
    // Each display engine's transmitter (D146): the link-class host reads
    // its engine's power at /dev/engine, and the engine's host reaches the
    // transmitter's tree at /dev/link.
    let isClass = { (e: Entry, c: String) -> Bool in e.driver.map { same($0.deviceClass, c) } == true }
    let engineEntries = entries.filter { isClass($0, "display") && $0.device.acpi != nil && $0.service != nil }
    let linkEntries = entries.filter { isClass($0, "link") && $0.device.acpi != nil && $0.service != nil }
    let unitPairs = PlatformTables.pairs(
      engines: engineEntries.map { PlatformTables.firstBase($0.device.acpi!) ?? 0 },
      links: linkEntries.map { PlatformTables.firstBase($0.device.acpi!) ?? 0 }
    ).map { (engine: engineEntries[$0.engine].service!, link: linkEntries[$0.link].service!) }
    // The SCMI agent's host (the power class), once it runs: its tree is
    // the /dev/scmi of each platform device with clocks or SCMI power
    // domains.
    let agent = Locked<String?>(nil)
    // Its namespace: kbdfs's kbin, for keyboards, and the mouse service's
    // mousein, for pointers (D83).
    let namespace = try? Namespace(start)
    // The buses PCI host drivers bring up (Hosted.swift): each host's
    // configuration pages, its functions' entries and its MSI block's
    // controller (a raw handle, devmgr's; 0 for none).
    let hosted = Locked<[(config: HostedConfig, entries: [Entry], msi: UInt32)]>([])
    // The trees that give hosts their firmware, kept for the process's life.
    let firmwareFiles = firmwareCollected
    let firmwareTrees = Locked<[NodeTree]>([])
    launcher.extraStartup = { service, startup in
      let named = { (e: Entry) -> Bool in e.service.map { s in same(s, service) } == true }
      guard let e = entries.first(where: named) ?? hosted.withLock({ $0.flatMap { $0.entries }.first(where: named) })
      else { return }
      if let node = platform.first(where: { same($0.service, service) })?.node {
        let at = e.device.dt != nil ? "/dev/dt" : "/dev/acpi"
        do throws(Status) {
          let ends = try Channel.create()
          try tree.serve(ends.a, at: node)
          startup.mount(ends.b, at: at)
        } catch {
          print("devmgr: \(service): no \(at): \(error.rawValue)")
        }
      }
      // Its providers' trees (Links.swift), each started before it.
      var mounted: [String] = []
      for l in e.device.dt?.links ?? e.device.acpi?.links ?? [] {
        guard let p = providerService(l.provider), !same(p, service), !mounted.contains(where: { same($0, p) }) else {
          continue
        }
        mounted.append(p)
        if let channel = try? launcher.channel(to: p) { startup.mount(channel, at: "/dev/provider/" + p) }
      }
      if let pair = unitPairs.first(where: { same($0.link, service) }),
        let node = platform.first(where: { same($0.service, pair.engine) })?.node
      {
        do throws(Status) {
          let ends = try Channel.create()
          try tree.serve(ends.a, at: node)
          startup.mount(ends.b, at: "/dev/engine")
        } catch {
          print("devmgr: \(service): no /dev/engine: \(error.rawValue)")
        }
      }
      if let pair = unitPairs.first(where: { same($0.engine, service) }),
        let channel = try? launcher.channel(to: pair.link)
      {
        startup.mount(channel, at: "/dev/link")
      }
      if e.device.acpi?.usesSCMI == true, let scmi = agent.withLock({ $0 }), !same(scmi, service),
        let channel = try? launcher.channel(to: scmi)
      {
        startup.mount(channel, at: "/dev/scmi")
      }
      // An input driver pushes its keys to kbdfs and its pointer's records
      // to the mouse service (D83): its own channel to each. So does a USB
      // host controller's, for the keyboards and mice on its bus.
      if let d = e.driver, same(d.deviceClass, "input") || same(d.deviceClass, "usb") {
        if let kbin = try? namespace?.connect("/dev/kbin") { startup.mount(kbin, at: "/dev/kbin") }
        if let mousein = try? namespace?.connect("/dev/mousein") { startup.mount(mousein, at: "/dev/mousein") }
      }
      // Its firmware, only the files its record names, read only at its
      // /lib/firmware (D164): a tree of its own, so it can't read another
      // device's. A file bootfs lacks is left out, and the driver says so.
      if let d = e.driver, !d.firmware.isEmpty {
        let ftree = NodeTree(dispatcher: dispatcher)
        var given = 0
        let image = Handle(raw: bootfsRaw)
        for path in d.firmware {
          guard let f = firmwareFiles.first(where: { same($0.path, path) }), let bytes = read(image, f.entry) else {
            print("devmgr: \(service): no firmware \(path)")
            continue
          }
          ftree.file(path, bytes)
          given += 1
        }
        _ = image.release()
        if given > 0, let ends = try? Channel.create(), (try? ftree.serve(ends.a)) != nil {
          startup.mount(ends.b, at: "/lib/firmware")
          firmwareTrees.withLock { $0.append(ftree) }
        }
      }
      let mmio = Handle(raw: mmioRaw)
      let io: Handle? = ioRaw != 0 ? Handle(raw: ioRaw) : nil
      let irqs: Handle? = irqRaw != 0 ? Handle(raw: irqRaw) : nil
      let msi: Handle? = msiRaw != 0 ? Handle(raw: msiRaw) : nil
      var made: [(info: UInt32, handle: UInt32)]?
      if let f = e.device.pci, f.address.segment == 0, let w = ecam.window(f.address.bus) {
        // The first root bus's slots, through _PRT (the one bridge's routes
        // devmgr reads).
        let route = f.address.bus == firstWindow?.startBus
          ? acpi.routes.first { $0.slot == f.address.device && $0.pin == f.interruptPin } : nil
        let configBase = w.base + UInt64(ECAM.offset(bus: Int(w.startBus), device: 0, function: 0))
        var dma = ""
        let bridge = acpi.bridges.first { $0.covers(bus: f.address.bus) }
        made = try? grants(for: f, ecam: configBase, startBus: w.startBus, bridge: bridge, mmio: mmio, ioports: io,
                           interrupt: route,
                           irqs: irqs, iommus: units, stub: stub, addressBits: e.driver?.addressBits ?? 64, msi: msi,
                           ownMMU: e.driver?.ownMMU ?? false, pages: findings.pages, host: service, dma: &dma)
        findings.lock.withLock { e.dma = dma }
      } else if let f = e.device.pci,
        let h = hosted.withLock({ $0.first { $0.config.bus.segment == f.address.segment } })
      {
        // A host driver's function: its page, its host's windows, an MSI
        // allocation from its host's block, and DMA as far as its host
        // reaches.
        var dma = ""
        let controller: Handle? = h.msi != 0 ? Handle(raw: h.msi) : nil
        made = try? grants(for: f, ecam: 0, startBus: f.address.bus, page: h.config.page(f.address),
                           bridge: h.config.bridge, mmio: mmio, ioports: nil, stub: stub,
                           addressBits: min(e.driver?.addressBits ?? 64, h.config.bus.dmaBits), msi: controller,
                           ownMMU: e.driver?.ownMMU ?? false, pages: findings.pages, host: service, dma: &dma)
        if let controller { _ = controller.release() }
        findings.lock.withLock { e.dma = dma }
      } else if let a = e.device.acpi {
        // A stub device id of its own, past every requester id.
        let id = UInt64(1) << 32 | UInt64(entries.firstIndex { $0 === e } ?? 0)
        var dma = "", firmware = ""
        let smc: Handle? = smcRaw != 0 ? Handle(raw: smcRaw) : nil
        var named: (raw: UInt32, name: String, id: UInt64)?
        if let n = iort?.namedComponent(path: a.path),
           let i = unitBases.firstIndex(where: { n.smmus.contains($0) }) {
          named = (units[i].raw, units[i].name, UInt64(1) << 32 | UInt64(n.offset))
        }
        do throws(Status) {
          made = try platformGrants(for: a, mmio: mmio, ioports: io, irqs: irqs, named: named, stub: stub, id: id,
                                   addressBits: e.driver?.addressBits ?? 64, window: e.driver?.dmaWindow,
                                   ownMMU: e.driver?.ownMMU ?? false,
                                   call: FirmwareCall.rule(oemID: oemID, oemTableID: oemTableID, hid: a.hid), smc: smc,
                                   pages: findings.pages, host: service, firmware: &firmware, dma: &dma)
        } catch {
          print("devmgr: \(service): its grants failed: \(error.rawValue)")
        }
        if let smc { _ = smc.release() }
        // The windows as VMOs, bound with the BTI to a supply for each
        // provider link (D170).
        if let granted = made {
          let leased = Supplies.lease(granted, links: Supplies.links(of: a), service: service)
          made = leased.grants
          findings.lock.withLock { e.supplySet = leased.set }
        }
        // A copy for the line's closure, which must not capture the `var`.
        let called = firmware
        if called.utf8.starts(with: "no ".utf8) || called.utf8.starts(with: "smc refused".utf8) {
          Log.warning("devmgr: \(service): firmware \(called)")
        } else if !called.isEmpty {
          Log.debug("devmgr: \(service): firmware \(called)")
        }
        findings.lock.withLock { e.dma = dma }
      } else if let d = e.device.dt {
        var dma = ""
        let id = UInt64(1) << 32 | UInt64(entries.firstIndex { $0 === e } ?? 0)
        made = try? treeGrants(for: d, mmio: mmio, irqs: irqs, stub: stub, id: id,
                               addressBits: min(e.driver?.addressBits ?? 64, d.dmaBits),
                               ownMMU: e.driver?.ownMMU ?? false, pages: findings.pages, host: service, dma: &dma)
        findings.lock.withLock { e.dma = dma }
      }
      if made == nil { findings.pages.release(host: service) }
      _ = mmio.release()
      if let io { _ = io.release() }
      if let irqs { _ = irqs.release() }
      if let msi { _ = msi.release() }
      for h in made ?? [] { startup.add(raw: h.handle, info: h.info) }
    }
    var ethers = 0, audios = 0, videos = 0, accels = 0, displays = 0, gpus = 0, links = 0, clocks = 0
    // Each sd(3) letter's units so far (D106): sdF0, sdF1, ...
    var disks: [(letter: String, count: Int)] = []
    // The power class first: its tree is other hosts' /dev/scmi. Then the
    // link class: its tree is display hosts' /dev/link.
    let isPower = { (e: Entry) -> Bool in isClass(e, "power") }
    let isLink = { (e: Entry) -> Bool in isClass(e, "link") }
    // Then each after the providers its links name (Links.swift).
    let classed = entries.filter(isPower) + entries.filter(isLink) + entries.filter({ !isPower($0) && !isLink($0) })
    // Providers with no driver whose registers another's driver owns.
    let owned = Links.sharedOwners(windows: entries.map { e in (e.device.acpi?.linked ?? []).map { $0.base } },
                                   served: entries.map { $0.program != nil })
    for o in owned { entries[o.device].servedBy = entries[o.owner] }
    let providers = classed.map { e in
      (e.device.dt?.links ?? e.device.acpi?.links ?? []).compactMap { l in Entry.provider(classed, l.provider) }
    }
    // Power in the graph's order (D170 §3-§5, PowerOrder.swift): a driver
    // whose record says `power-up graph` starts with its device on, and
    // `ctl` powers it off and on. The supplies devmgr holds for a device
    // (Supplies.swift) end before any provider cuts; until they are made,
    // there are none to end.
    let powers = Locked(PowerController(now: { Clock.monotonic() }))
    let supplies = FindingsSupplies(findings: findings)
    let powerHost = LauncherHost(launcher: launcher, tree: tree, findings: findings, entries: entries)
    let powerWrite: @Sendable (UInt64, UInt32) -> Bool = { address, value in
      guard let acpiState else { return false }
      return acpiState.writeWord(address, value)
    }
    let powerResource: @Sendable (String, Bool) -> Bool = { path, on in
      guard let acpiState else { return false }
      do throws(ACPIError) {
        _ = try acpiState.power(path, on: on)
        return true
      } catch {
        return false
      }
    }
    // Registers a device with a `power-up graph` record and gives its
    // index; its state is `failed` where the graph names a reset no
    // running driver serves.
    func registerPower(_ e: Entry) -> Int? {
      guard let d = e.driver, d.powerUp, let a = e.device.acpi, let service = e.service else { return nil }
      var services: [String] = []
      for l in a.links { services.append(providerService(l.provider) ?? "") }
      var device = PowerDevice(service: service, path: a.path,
                               steps: PowerOrder.steps(links: a.links, services: services, clocks: d.powerClocks, resets: d.powerResets,
                                                       powered: a.powered, writes: d.powerWrites),
                               pulse: d.resetPulse)
      let missing = PowerOrder.unserved(links: a.links, services: services)
      if !missing.isEmpty {
        device.state = "failed"
        device.detail = "no driver serves reset " + missing.joined(separator: " ")
      }
      return powers.withLock { p in
        p.devices.append(device)
        return p.devices.count - 1
      }
    }
    // Powers device `i` up before its first start; whether it is on.
    func powerUpFirst(_ i: Int, _ e: Entry) -> Bool {
      var local = PowerController(now: { Clock.monotonic() })
      local.devices = [powers.withLock { $0.devices[i] }]
      var on = false
      if !same(local.devices[0].state, "failed") {
        var actuator = LauncherPower(launcher: launcher, agent: agent, path: local.devices[0].path, resource: powerResource)
        actuator.memory = powerWrite
        on = local.powerUp(0, actuator)
      }
      let device = local.devices[0]
      powers.withLock { $0.devices[i] = device }
      let said = "devmgr: \(device.service): power \(device.state)\(device.last.isEmpty ? "" : ", " + device.last)"
        + "\(device.detail.isEmpty ? "" : ": " + device.detail)"
      if on { Log.debug(said) } else { Log.error(said) }
      if !on { findings.lock.withLock { e.state = "failed: power-up" } }
      return on
    }
    // `power DEVICE off|on` (D170 §4): one at a time, off the dispatcher's
    // thread, since the driver host's start reads devmgr's own tree.
    let powerBusy = Locked(false)
    let transition: @Sendable (Int, Bool) -> Void = { i, on in
      var local = PowerController(now: { Clock.monotonic() })
      let start = powers.withLock { p -> PowerDevice in
        p.devices[i].state = on ? "powering on" : "powering off"
        return p.devices[i]
      }
      local.devices = [start]
      var actuator = LauncherPower(launcher: launcher, agent: agent, path: start.path, resource: powerResource)
      actuator.memory = powerWrite
      if on {
        _ = local.restore(0, actuator, supplies: supplies, host: powerHost)
      } else {
        _ = local.powerDown(0, actuator, supplies: supplies, host: powerHost)
      }
      let device = local.devices[0]
      powers.withLock { $0.devices[i] = device }
      let said = "devmgr: \(device.service): power \(on ? "on" : "off"): \(device.state), \(device.last)"
        + "\(device.detail.isEmpty ? "" : ": " + device.detail)"
      if same(device.state, on ? "on" : "off") { Log.debug(said) } else { Log.warning(said) }
      powerBusy.withLock { $0 = false }
    }
    // The quiesce's part (/dev/reboot): every device that is on, its
    // supplies and host ended and nothing cut; a refused warm boot powers
    // each up again and restarts its host.
    graphPower.withLock {
      $0 = (stop: {
        // Not beside a `power` transition: wait for one to end (each is bounded).
        while !powerBusy.withLock({ b -> Bool in
          if b { return false }
          b = true
          return true
        }) { sleep(until: Clock.monotonic() + 10_000_000) }
        var local = PowerController(now: { Clock.monotonic() })
        local.devices = powers.withLock { $0.devices }
        let done = local.quiesce(supplies: supplies, host: powerHost)
        let after = local.devices
        powers.withLock { $0.devices = after }
        for i in done {
          let said = "devmgr: \(after[i].service): \(after[i].last)\(after[i].detail.isEmpty ? "" : ": " + after[i].detail)"
          if after[i].detail.isEmpty { Log.debug(said) } else { Log.warning(said) }
        }
        powerBusy.withLock { $0 = false }
      }, restore: {
        // Off the dispatcher's thread, as `ctl`'s: a host's start reads devmgr's tree.
        let indices = powers.withLock { p in p.devices.indices.filter { same(p.devices[$0].state, "quiesced") } }
        _ = try? Thread.spawn {
          for i in indices {
            powerBusy.withLock { $0 = true }
            transition(i, true)
          }
        }.release()
      })
    }
    tree.text("power", read: { powers.withLock { $0.text } })
    tree.text("ctl", read: { powers.withLock { $0.text } }, write: { (text: String) throws(NodeError) in
      for line in Directives.lines(text) where !line.isEmpty {
        guard let command = PowerCommand.parse(line) else { throw .invalid }
        let name: String, on: Bool
        switch command {
        case .on(let n): (name, on) = (n, true)
        case .off(let n): (name, on) = (n, false)
        }
        guard let i = powers.withLock({ $0.index(of: name) }) else { throw .notFound }
        let free = powerBusy.withLock { b -> Bool in
          if b { return false }
          b = true
          return true
        }
        guard free else { throw .denied }
        guard let thread = try? Thread.spawn({ transition(i, on) }) else {
          powerBusy.withLock { $0 = false }
          throw .io
        }
        _ = thread.release()
      }
    })
    func bind(_ e: Entry) {
      guard let program = e.program, let service = e.service else { return }
      // A page another host has, where either is exclusive (D167): not bound.
      let wanted = e.device.acpi.map { PageLedger.claims($0) } ?? e.device.dt.map { PageLedger.claims($0) } ?? []
      if !wanted.isEmpty, let held = findings.pages.claim(host: service, wanted) {
        let why = "page " + Pages.hex(held.page) + " is " + held.host + "'s"
        findings.lock.withLock { e.state = "refused: " + why }
        print("devmgr: \(service): refused: \(why)")
        return
      }
      // A device whose record says `power-up graph` is turned on, in its
      // graph's order, before its driver starts (D170 §3).
      if let i = registerPower(e), !powerUpFirst(i, e) { return }
      // A platform device whose DMA isn't cache coherent (_CCA 0): its
      // driver maps the memory it shares with the device uncached; one
      // given other devices' ranges or firmware's memory is told which
      // BAR each is.
      var args = ""
      if !e.coherence.coherent { args += "arg --noncoherent\n" }
      if let a = e.device.acpi {
        let call = smcRaw != 0 && FirmwareCall.rule(oemID: oemID, oemTableID: oemTableID, hid: a.hid) != nil
        for b in PlatformTables.barRoles(a, firmwareCall: call) { args += "arg --bar=\(b.index):\(b.role)\n" }
      }
      // The SCMI agent writes the CPUs' desired-performance registers for
      // power(8) (D167): those `cpus` lists, and no other.
      if isPower(e), e.device.acpi != nil, let acpiState {
        for a in CPPCGrants.arguments(cpus: acpiState.performanceText()) { args += "arg \(a)\n" }
      }
      var said = DriverManifest.about(describe: e.driver?.describe ?? "", deviceClass: e.driver?.deviceClass ?? "", ids: e.device.ids)
      said.removeAll { $0 == "#" || $0 == "\n" }
      let manifest = "service \(service)\nprogram \(program)\n\(args)describe \(said)\nexport\nrestart on-failure\n"
      do throws(LaunchError) {
        try launcher.start([(path: "devmgr/\(service)", text: manifest)])
        aboutText.withLock { $0 = DriverManifest.hostsAbout(launcher.about) }
        if let why = findings.pages.refusal(of: service) {
          findings.lock.withLock { e.state = "refused: " + why }
          print("devmgr: \(service): refused: \(why)")
          return
        }
        _ = tree.mount("drivers/\(service)", try launcher.channel(to: service))
        if isPower(e), e.device.acpi != nil {
          agent.withLock { $0 = service }
          // The SCMI agent's tree at dev/scmi: power(8)'s CPPC writes.
          _ = tree.mount("dev/scmi", try launcher.channel(to: service))
        }
        // The machine's power off, where its driver's manifest says so.
        if let d = e.driver, d.powerOff {
          driverPowerOff.withLock {
            $0 = (service, {
              var ctl = try? launcher.open(service)
              return (try? ctl?.writeText("poweroff\n", "ctl")) != nil
            })
          }
        }
        // A NIC's ether(3) directory, at net/etherN (D82).
        if let d = e.driver, same(d.deviceClass, "net") {
          var host = NodeIPC.NodeClient(channel: try launcher.channel(to: service))
          if let ether = try? host.open("ether") {
            _ = tree.mount("net/ether\(ethers)", ether.takeChannel())
            ethers += 1
          }
        }
        // A sound device's audio(3) directory, at dev/audio/<n> (D82, D179).
        if let d = e.driver, same(d.deviceClass, "audio") {
          var host = NodeIPC.NodeClient(channel: try launcher.channel(to: service))
          if let audio = try? host.open("audio") {
            _ = tree.mount("dev/audio/\(audios)", audio.takeChannel())
            audios += 1
          }
        }
        // A video engine's video(3) directory, at dev/video/<n> (D207): the driver's tree is the class's
        // directory (caps, status, clone and a directory a session).
        if let d = e.driver, same(d.deviceClass, "video") {
          _ = tree.mount("dev/video/\(videos)", try launcher.channel(to: service))
          videos += 1
        }
        // An accelerator's accel(3) directory, at dev/accel/<n> (D208): the driver's tree is the class's directory.
        if let d = e.driver, same(d.deviceClass, "accel") {
          _ = tree.mount("dev/accel/\(accels)", try launcher.channel(to: service))
          accels += 1
        }
        // A display's host tree (D120), at dev/display<n>: its `display`
        // service and its `status`.
        if let d = e.driver, same(d.deviceClass, "display") {
          _ = tree.mount("dev/display\(displays)", try launcher.channel(to: service))
          displays += 1
        }
        // A GPU's host tree (D173), at dev/gpu<n>: its `gpu` service, the
        // GPU class's Device, and its `status`.
        if let d = e.driver, same(d.deviceClass, "gpu") {
          _ = tree.mount("dev/gpu\(gpus)", try launcher.channel(to: service))
          gpus += 1
        }
        // A display link's (a transmitter's, D146), at dev/link<n>: its
        // `status`, `edid` and `link`.
        if isLink(e) {
          _ = tree.mount("dev/link\(links)", try launcher.channel(to: service))
          links += 1
        }
        // A real-time clock's host, its tree with an `rtc`, at dev/rtc<n>:
        // the time service's (time(8)).
        // Of any class.
        if e.driver != nil {
          var host = NodeIPC.NodeClient(channel: try launcher.channel(to: service))
          if (try? host.open("rtc")) != nil {
            _ = tree.mount("dev/rtc\(clocks)", try launcher.channel(to: service))
            clocks += 1
          }
        }
        // A disk's sd(3) directory, at dev/sd<letter><n>: a block driver's, or a USB host's, for its stick.
        if let d = e.driver, !d.sdLetter.isEmpty {
          var host = NodeIPC.NodeClient(channel: try launcher.channel(to: service))
          if let sd = try? host.open("sd") {
            let i = disks.firstIndex { same($0.letter, d.sdLetter) } ?? {
              disks.append((d.sdLetter, 0))
              return disks.count - 1
            }()
            _ = tree.mount("dev/sd\(d.sdLetter)\(disks[i].count)", sd.takeChannel())
            disks[i].count += 1
          }
        }
        findings.lock.withLock {
          e.state = "running"
          e.running = true
        }
      } catch {
        findings.lock.withLock { e.state = "failed" }
        print("devmgr: \(service): \(error.description)")
      }
    }
    for e in Links.order(providers).map({ classed[$0] }) { bind(e) }
    // The buses PCI host drivers brought up (D156): each running host's
    // `pci`, read once it serves its tree, and the functions it lists
    // bound as ECAM's are. A warm boot stops their DMA by resetting the
    // host, a tree device, once their drivers have ended.
    for e in classed where isClass(e, "pci") && same(e.state, "running") {
      guard let service = e.service, var host = try? launcher.open(service) else { continue }
      let bus = HostedBus(text: (try? host.readText("pci")) ?? "")
      guard !bus.functions.isEmpty else { continue }
      let config = HostedConfig(mmioRoot: mmioRaw, bus: bus)
      let functions = config.addresses.compactMap { probe(config, $0) }
      let found = functions.map { f -> Entry in
        let d = Device(pci: f)
        switch index.match(d) {
        case .driver(let i): return Entry(device: d, driver: index.drivers[i])
        case .none: return Entry(device: d, driver: nil)
        case .ambiguous(let names):
          let e = Entry(device: d, driver: nil)
          e.state = "ambiguous: " + names.joined(separator: " ")
          return e
        }
      }
      for e in found where e.program != nil {
        guard let f = e.device.pci else { continue }
        var command = config.read16(f.address, Register.command)
        if f.bars.contains(where: { $0.space == .memory }) { command |= Command.memory }
        config.write16(f.address, Register.command, command)
      }
      let controller = bus.msi.map { msiController($0, mmio: mmioRaw, irqs: irqRaw, msi: msiRaw, service: service) } ?? 0
      hosted.withLock { $0.append((config, found, controller)) }
      findings.lock.withLock { findings.entries += found }
      print("devmgr: \(service): \(functions.count) PCI functions on segment \(bus.segment)")
      for f in found { bind(f) }
    }
    // For a warm boot: each running tree device's driver ended, then its
    // resets asserted through its providers, so that nothing on a bus
    // without an IOMMU (the K1's EMACs) writes memory the next kernel
    // reuses, as Bus Master Enable is for PCI. The driver first: on the
    // K1 a read of a block held in reset stalls the hart that makes it.
    // If the kernel refuses, the resets are released and each driver
    // started again, since its device lost what the driver set.
    var bound: [(service: String, links: [DeviceLink])] = []
    findings.lock.withLock {
      for e in entries where same(e.state, "running") {
        guard let d = e.device.dt, let service = e.service else { continue }
        bound.append((service, d.links.filter { same($0.kind, "reset") }))
      }
    }
    var held: [(service: String, resets: [(provider: String, id: UInt32)])] = []
    for b in bound {
      var resets: [(provider: String, id: UInt32)] = []
      for l in b.links {
        guard let p = providerService(l.provider), let id = l.cells.first else { continue }
        resets.append((p, id))
      }
      if !resets.isEmpty { held.append((b.service, resets)) }
    }
    let resettable = held
    // Drivers of functions behind a host driver end before the host is
    // held in reset, and start again after it.
    let hostedServices = findings.lock.withLock {
      hosted.withLock { $0.flatMap { $0.entries }.filter { same($0.state, "running") }.compactMap { $0.service } }
    }
    let resetAll = { @Sendable (word: String) in
      for h in resettable {
        for r in h.resets {
          var ctl = try? launcher.open(r.provider)
          if (try? ctl?.writeText("reset \(r.id) \(word)\n", "ctl")) == nil {
            print("devmgr: \(h.service): reset \(r.id) not \(word)ed through \(r.provider)")
          }
        }
      }
    }
    if !resettable.isEmpty {
      treeResets.withLock {
        $0 = (stop: {
          for s in hostedServices { _ = try? launcher.end(s) }
          for h in resettable { _ = try? launcher.end(h.service) }
          resetAll("assert")
        }, restore: {
          resetAll("deassert")
          for h in resettable { _ = try? launcher.restart(h.service) }
          for s in hostedServices { _ = try? launcher.restart(s) }
        })
      }
    }
    findings.lock.withLock { findings.done = true }
    print("devmgr: bound \(entries.filter { same($0.state, "running") }.count)")
    while true { sleep(until: Int64.max) }
  }
}

/// A host's MSI block given to the kernel as a frame (D156), for its
/// functions' allocations to come from: a raw handle devmgr keeps, or 0
/// where the kernel refuses it (its functions then get no MSI). Made under
/// devmgr's MMIO, IRQ and MSI roots, which stay the caller's.
func msiController(_ m: HostedBus.MSIBlock, mmio: UInt32, irqs: UInt32, msi: UInt32, service: String) -> UInt32 {
  guard mmio != 0, irqs != 0, msi != 0 else { return 0 }
  let page = m.registers & ~4095
  let mmioRoot = Handle(raw: mmio), irqRoot = Handle(raw: irqs), msiRoot = Handle(raw: msi)
  var made: UInt32 = 0
  do throws(Status) {
    let window = try Sys.Resource.create(parent: mmioRoot, kind: .mmio, base: page, size: 4096, name: "\(service) msi")
    let vmo = try VMO.physical(resource: window, address: page, size: 4096)
    try VMO.setCachePolicy(vmo, .uncachedDevice)
    let irq = try Sys.Resource.create(parent: irqRoot, kind: .irq, base: UInt64(m.gsi), size: 1, name: "\(service) msi")
    made = try Interrupt.msiFrameCreate(resource: msiRoot, irq: irq, number: m.gsi, vmo: vmo,
                                        offset: m.registers - page, target: m.target).release()
  } catch {
    print("devmgr: \(service): its MSI block refused: \(error.rawValue)")
  }
  _ = mmioRoot.release()
  _ = irqRoot.release()
  _ = msiRoot.release()
  return made
}

/// `text`'s lines (bytes: String's split needs Unicode tables).
/// /dev/reboot's `warmboot` (D101): the images in /dev/warm (kernel and
/// bootfs, and the command line if one was written), each VMO's content
/// size its file's length, with what writes memory stopped first
/// (`stops`: bus mastering off on every PCI function, once enumerated, and
/// the tree's devices held in reset, once bound), and started again, in
/// the reverse order, if the kernel refuses. Why it failed, if it returned.
func warmboot(_ power: borrowing Handle, _ warm: [(node: TreeNode, vmo: UInt32)], _ tree: NodeTree,
              _ stops: [(stop: @Sendable () -> Void, restore: @Sendable () -> Void)]) -> Status? {
  guard warm.count == 3 else { return .notSupported }
  let lengths = warm.map { tree.length($0.node) ?? 0 }
  guard lengths[0] > 0, lengths[1] > 0 else { return .invalidArgs }  // nothing staged
  for (i, w) in warm.enumerated() where lengths[i] > 0 {
    let vmo = Handle(raw: w.vmo)  // borrowed: devmgr's
    let set = refusal { () throws(Status) in try VMO.setContentSize(vmo, lengths[i]) }
    _ = vmo.release()
    if let set { return set }
  }
  print("devmgr: warm boot, as /dev/reboot asked: kernel \(lengths[0]) bytes, bootfs \(lengths[1]) bytes")
  for s in stops { s.stop() }
  let kernel = Handle(raw: warm[0].vmo), bootfs = Handle(raw: warm[1].vmo), cmdline = Handle(raw: warm[2].vmo)
  let failed = refusal { () throws(Status) in
    if lengths[2] > 0 {
      try Power.warmboot(power, kernel: kernel, bootfs: bootfs, cmdline: cmdline)
    } else {
      try Power.warmboot(power, kernel: kernel, bootfs: bootfs)
    }
  }
  _ = kernel.release()
  _ = bootfs.release()
  _ = cmdline.release()
  for s in stops.reversed() { s.restore() }
  print("devmgr: the kernel refused the warm boot: \(failed?.rawValue ?? 0)")
  return failed ?? .internal
}

/// What `body` threw, if it did.
func refusal(_ body: () throws(Status) -> Void) -> Status? {
  do throws(Status) { try body() } catch { return error }
  return nil
}


/// The supplies devmgr holds for each device (Supplies.swift), as the power
/// order ends them: every one ended, or taken at the deadline (D170 §4).
/// Renewal is the host's next start, which makes new windows and supplies.
struct FindingsSupplies: SupplyHolder {
  let findings: Findings
  func end(_ service: String, deadlineNs: Int64) -> Bool {
    let endings = findings.end(service: service, afterNs: deadlineNs)
    return endings.allSatisfy { $0.ended && $0.status == nil }
  }
  func renew(_ service: String) {}
}
