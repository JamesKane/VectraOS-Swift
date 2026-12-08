// SPDX-License-Identifier: BSD-3-Clause

// bin/power: the power service (power(8), D130). It asks every CPU with
// ACPI's CPPC for its highest performance level, writing each one's
// desired-performance register (devmgr's `cpus`) through the SCMI agent's
// ctl (scmi(3), D167: the agent owns the registers' page, this service
// maps no memory), and reads the thermal
// zones (devmgr's `thermal`) at their polling period, at most a second
// apart: a step down while one is at or above its passive trip, a step
// back up once every zone is 5 °C below its own, and the machine powered
// off (by its Shut down) when one reaches its critical trip. A
// devicetree's CPUs (D161) move through their operating points instead,
// each move written to their clocks' and supplies' drivers, the voltage
// up before a clock and down after one. A machine with neither is left
// at firmware's level; one with no thermal zones runs at its highest;
// one whose zones don't read, at its lowest. CPUs whose registers no
// driver's page holds keep firmware's level, which status says.
// The kernel is told how fast the CPUs run (cpu_set_info), so that
// deadline budgets last longer on a slowed CPU.
// Its tree: `status`, and `ctl`, which takes a pretend zone (`test-zone`).

import IPC
import Node
import Sys

/// A CPU whose level is written, and its register.
struct Target {
  let control: CPUControl
  let address: UInt64
}

/// What `status` says, kept under its lock.
final class Report: @unchecked Sendable {
  let lock = Lock()
  var cppc = "no CPPC: firmware's levels"
  /// Writes of a CPU's register the agent refused or couldn't take.
  var cppcRefused = 0
  var level = ""
  /// What the kernel was last told of the clocks, or why it wasn't.
  var kernel = "kernel told nothing"
  var thermal = "no thermal zones"
  var zones: [Zone] = []
  /// The pretend zone ctl was last given.
  var test: Zone?
  var loop = ""
  var steps = 0
  /// A tree CPU's writes its drivers refused.
  var refused = 0

  var text: String {
    lock.withLock {
      var out = cppc + "\n"
      if !level.isEmpty { out += level + "\n" }
      out += kernel + "\n"
      out += thermal + "\n"
      for z in zones {
        let t = z.temperature.map { Zone.celsius($0) + " C" } ?? "unread"
        out += "\(z.path) \(t)" + (z.passive.map { ", passive \(Zone.celsius($0)) C" } ?? "")
          + (z.critical.map { ", critical \(Zone.celsius($0)) C" } ?? "") + "\n"
      }
      if !loop.isEmpty { out += loop + "\n" }
      return out + "steps taken \(steps)" + (refused > 0 ? ", writes refused \(refused)" : "")
        + (cppcRefused > 0 ? ", CPPC writes refused \(cppcRefused)" : "") + "\n"
    }
  }
}

/// A rate in MHz, to a tenth where it has one: `614.4`, `1600`.
func megahertz(_ hz: UInt64) -> String {
  let tenths = hz / 100_000
  return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
}

/// A dependent chain of multiplies, `n` long: its time is the clock's.
/// Each squares the last (a recurrence with no closed form, from a seed
/// the compiler can't know), so it can't be folded away.
@inline(never) func chain(_ n: Int, _ seed: UInt64) -> UInt64 {
  var x = seed
  for _ in 0..<n { x = x &* x &+ 0x9E37_79B9_7F4A_7C15 }
  return x
}

/// The chain's time in microseconds, the best of three.
func loopMicroseconds() -> Int64 {
  var best = Int64.max
  for _ in 0..<3 {
    let t0 = Clock.monotonic()
    let x = chain(5_000_000, UInt64(truncatingIfNeeded: t0) | 1)
    let t = (Clock.monotonic() - t0) / 1000
    if x == 0 { print("power: the chain came to 0") }
    best = min(best, t)
  }
  return best
}

/// Writes one line to scmi's ctl (the SCMI agent's tree, devmgr's /dev/scmi):
/// whether the agent took it.
func writeSCMI(_ ns: Namespace, _ line: String) -> Bool {
  guard var ctl = try? ns.open("/dev/scmi/ctl") else { return false }
  return (try? ctl.writeText(line + "\n")) != nil
}

/// Turns the machine off: asks the launcher's Shut down (`machine`), which has fs commit and devmgr quiesce first, from
/// its own thread so that nothing there can hold this one; if the machine is still on 5 s later, writes devmgr's
/// /dev/reboot directly.
func powerOff(_ ns: Namespace) {
  _ = try? Thread.spawn {
    if var machine = try? ns.open("/svc/machine/ctl") { _ = try? machine.writeText("poweroff\n") }
  }.release()
  Sys.sleep(until: Clock.monotonic() + 5_000_000_000)
  print("power: still on 5 s after asking for Shut down: powering off directly")
  if var reboot = try? ns.open("/dev/reboot") { _ = try? reboot.writeText("poweroff") }
}

@main struct PowerService {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    let report = Report()

    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { report.text })
      tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
        for line in lines(text) {
          guard let zone = TestZone.parse(line) else { throw .invalid }
          report.lock.withLock { report.test = zone }
          print("power: ctl: \(line)")
        }
      })
      if (try? tree.serve(export)) != nil {
        _ = try? Thread.spawn { try? dispatcher.run() }.release()
      }
    }

    // devmgr's processors, once it has loaded ACPI's namespace, or none
    // once it has bound its drivers (a devicetree machine, whose zones
    // are its sensors' drivers', D160).
    // A tree's CPUs (D161) are taken once it has bound, when their
    // clocks' and supplies' drivers run.
    var cpus = ""
    let until = Clock.monotonic() + 30_000_000_000
    while Clock.monotonic() < until {
      let t = ns.readText("/svc/devmgr/cpus") ?? ""
      if !t.isEmpty, !lines(t).contains(where: { TreeCPUControl.isTree($0) }) {
        cpus = t
        break
      }
      if lines(ns.readText("/svc/devmgr/status") ?? "").contains(where: { $0.utf8.starts(with: "bound ".utf8) }) {
        cpus = t
        break
      }
      Sys.sleep(until: Clock.monotonic() + 100_000_000)
    }
    // The CPPC registers are written through the SCMI agent, whose tree
    // devmgr mounts once it has bound its drivers.
    if lines(cpus).contains(where: { CPUControl.parse($0)?.address != nil }) {
      while Clock.monotonic() < until,
        !lines(ns.readText("/svc/devmgr/status") ?? "").contains(where: { $0.utf8.starts(with: "bound ".utf8) })
      {
        Sys.sleep(until: Clock.monotonic() + 100_000_000)
      }
    }
    let controls = lines(cpus).compactMap { CPUControl.parse($0) }
    let treeCPUs = lines(cpus).filter { TreeCPUControl.isTree($0) }
    let clockDomains = ClockDomain.group(treeCPUs.compactMap { TreeCPUControl.parse($0) })

    // Their registers, written through the SCMI agent's ctl once devmgr has
    // bound its drivers (the agent's tree is at /dev/scmi from then).
    var found: [Target] = []
    for c in controls {
      guard let address = c.address else { continue }
      found.append(Target(control: c, address: address))
    }
    let targets = found

    // A tree's CPUs (D161): each move's writes to their clocks' and
    // supplies' drivers, in order, stopping at one that fails; the step
    // they are at, nil until one is set or after a write failed.
    var treeStep: Int? = nil
    func applyTree(_ step: Int) -> Bool {
      guard !clockDomains.isEmpty else { return true }
      let writes = ClockDomain.plan(clockDomains, from: treeStep, to: step, steps: Policy.steps) { s in
        s.microvolts(status: ns.readText("/svc/devmgr/drivers/\(s.service)/status") ?? "")
      }
      for w in writes {
        var done = false
        if var ctl = try? ns.open("/svc/devmgr/drivers/\(w.service)/ctl") { done = (try? ctl.writeText(w.command + "\n")) != nil }
        guard done else {
          treeStep = nil
          print("power: \(w.service): \(w.command): refused")
          report.lock.withLock {
            report.level = "step \(step) of \(Policy.steps): \(w.service) refused \(w.command)"
            report.refused += 1
          }
          return false
        }
      }
      treeStep = step
      let points = clockDomains.map { $0.point(step, of: Policy.steps) }
      let low = points.map { $0.hz }.min() ?? 0, high = points.map { $0.hz }.max() ?? 0
      let uv = clockDomains.filter { $0.cpu.supply != nil }.map { $0.point(step, of: Policy.steps).microvolts }.max()
      report.lock.withLock {
        report.level = "step \(step) of \(Policy.steps): every CPU "
          + (low == high ? megahertz(low) : megahertz(low) + "-" + megahertz(high)) + " MHz"
          + (uv.map { ", its supply at \($0) uV" } ?? "")
      }
      return true
    }
    // The kernel is told how fast the CPUs run, never more than they do: before a step down is written, and after a
    // step up only once every write was taken. Unknown at first (a restarted service finds what the last one said).
    let cpuControl = start.take(HandleType.info(HandleType.resource(.system), 9))
    var told: UInt32? = nil
    func tell(_ scale: UInt32) {
      switch cpuControl {
      case .none:
        report.lock.withLock { report.kernel = "kernel told nothing: no CPU resource" }
      case .some(let resource):
        do throws(Status) {
          try CPUScale.set(resource, scale)
          told = scale
          report.lock.withLock { report.kernel = "kernel told the CPUs run at \(scale)/1024 of their speed" }
        } catch {
          print("power: the kernel wasn't told the CPUs' speed: \(error.rawValue)")
          report.lock.withLock { report.kernel = "kernel told nothing: \(error.rawValue)" }
        }
      }
    }
    func apply(_ step: Int) {
      let scale = KernelScale.at(step, of: Policy.steps, controls: targets.map { $0.control }, domains: clockDomains)
      if KernelScale.before(scale, told: told) { tell(scale) }
      var refused = 0
      for t in targets {
        guard let line = t.control.cppcCommand(step, of: Policy.steps), writeSCMI(ns, line) else {
          refused += 1
          continue
        }
      }
      report.lock.withLock { report.cppcRefused = refused }
      if refused < targets.count { describe(step) }
      let treeDone = applyTree(step)
      if KernelScale.after(scale, told: told, allTaken: refused == 0 && treeDone) { tell(scale) }
    }
    func describe(_ step: Int) {
      guard let first = targets.first else { return }
      let mhz = targets.map { $0.control.megahertz($0.control.level(step, of: Policy.steps)) }
      let range = "\(mhz.min() ?? 0)-\(mhz.max() ?? 0) MHz"
      report.lock.withLock {
        report.level = "step \(step) of \(Policy.steps): CPU \(first.control.uid) at level "
          + "\(first.control.level(step, of: Policy.steps)) of \(first.control.lowest)-\(first.control.highest), "
          + "every CPU \(range)"
      }
    }

    var policy = Policy()
    var seen: [UInt32] = []
    for d in targets.compactMap({ $0.control.domain }) where !seen.contains(d) { seen.append(d) }
    let domains = seen.count
    var pageList: [UInt64] = []
    for t in targets where !pageList.contains(t.address & ~4095) { pageList.append(t.address & ~4095) }
    let pages = pageList.count
    let treeCount = clockDomains.map { $0.harts.count }.reduce(0, +)
    if !targets.isEmpty || !clockDomains.isEmpty {
      let before = loopMicroseconds()
      apply(policy.step)
      Sys.sleep(until: Clock.monotonic() + 50_000_000)
      let after = loopMicroseconds()
      let line = "a chain of 5M multiplies: \(before / 1000).\(before % 1000 / 100) ms at firmware's level, "
        + "\(after / 1000).\(after % 1000 / 100) ms after"
      var supplies: [TreeCPUControl.Supply] = []
      for s in clockDomains.compactMap({ $0.cpu.supply }) where !supplies.contains(where: { $0.isSame(s) }) {
        supplies.append(s)
      }
      let unwritten = targets.isEmpty ? 0 : report.lock.withLock { report.cppcRefused }
      let summary = !targets.isEmpty && unwritten == targets.count
        ? "cppc \(controls.count) CPUs, registers not written: no driver owns their page or the SCMI agent refused them; firmware's levels"
        : targets.isEmpty
        ? "opp \(treeCount) of \(treeCPUs.count) CPUs, \(clockDomains.count) clocks, \(supplies.count) supplies"
        : "cppc \(targets.count - unwritten) of \(controls.count) CPUs, \(domains) domains, \(pages) register pages"
      report.lock.withLock {
        report.cppc = summary
        report.loop = line
      }
      print("power: \(targets.isEmpty ? treeCount : targets.count - unwritten) CPUs asked for their highest level; \(line)")
      if unwritten > 0 { print("power: \(unwritten) CPUs' registers not written: firmware's level") }
    } else if !controls.isEmpty {
      report.lock.withLock { report.cppc = "cppc \(controls.count) CPUs, none with a register this service writes" }
    } else if !treeCPUs.isEmpty {
      report.lock.withLock {
        report.cppc = "opp \(treeCPUs.count) CPUs, none whose clock's and supply's drivers run, or with points"
      }
    }

    // With no clock to set, the CPUs are at their own speed: said once, which also tries the resource.
    if targets.isEmpty && clockDomains.isEmpty { apply(policy.step) }

    // The zones, at their period, for good.
    while true {
      var zones = lines(ns.readText("/svc/devmgr/thermal") ?? "").compactMap { Zone.parse($0) }
      if let test = report.lock.withLock({ report.test }) { zones.append(test) }
      let action = policy.next(zones)
      report.lock.withLock {
        report.zones = zones
        report.thermal = zones.isEmpty
          ? "no thermal zones" : "\(zones.count) thermal zones, read every \(Policy.period(zones, step: policy.step) * 100) ms: \(policy.reason)"
      }
      switch action {
      case .stay: break
      case .step(let s):
        print("power: step \(s) of \(Policy.steps): \(policy.reason)")
        report.lock.withLock { report.steps += 1 }
        apply(s)
      case .powerOff:
        print("power: powering off: \(policy.reason)")
        powerOff(ns)
        Process.fail("still running after asking for power-off")
      }
      Sys.sleep(until: Clock.monotonic() + Int64(Policy.period(zones, step: policy.step)) * 100_000_000)
    }
  }
}
