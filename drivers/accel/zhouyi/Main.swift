// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi (zhouyi(3)): the NPU of the CIX Sky1 (CIXH4000, an Arm China
// Zhouyi X2, ISA v3; zhouyi-npu 00 to 02). devmgr starts it with the NPU and
// its three cores powered (the record's `power-up graph`: the power resource
// of the NPU and of each CIXH4010 core device). What is left to the driver, in
// order:
//
//   the identification: TSM_REVISION, TSM_BUILD_INFO and each cluster's
//   configuration (reads only);
//   the global soft reset, and the partition's initialisation;
//   no-op jobs on a command pool: a job's chain, its completion interrupt
//   matched to it, the pool destroyed.
//
// A step that fails stops it there. Its tree is the accelerator class's
// (accel(3), drivers/accel/lib): `caps`, `status` (a line for each step and
// what it read, then the class's lines), `clone` and a directory for each
// session; and `ctl`, which runs the no-op jobs and the probes again. The
// sessions' models and jobs run on a thread of this program, one at a time.

import DriverHost
import IPC
import Node
import Sys

@main struct ZhouyiDriver {
  /// How far the bring-up goes: 2 identifies, 3 resets and initialises the partition, 4 runs the no-op jobs.
  static let stage = 4

  static func main() {
    let startup = Startup.current
    var resources = DeviceResources(take: { startup.take($0)?.release() })
    var status: [String] = []
    var headline = ""
    var step = "probe"
    var engine: Engine?
    let started = Clock.monotonic()

    do throws(StepFailed) {
      guard let registers = try? resources.map(bar: 0) else { throw StepFailed(step: step, text: "no register window") }
      // Before any register is read: every power resource of the unit and its cores says it is on (their _STA, as
      // devmgr reads it). A read of an unpowered unit may stop the machine.
      let files = try? Namespace(startup)
      let power = files?.readText("/dev/acpi/power") ?? "unreadable"
      // The device's _DSD properties as devmgr read them (_INI patches one from firmware).
      for l in (files?.readText("/dev/acpi/properties") ?? "").utf8.split(whereSeparator: { $0 == 0x0A }) {
        status.append("property " + String(decoding: l, as: UTF8.self))
      }
      var powerWord = ""
      for l in power.utf8.split(whereSeparator: { $0 == 0x0A }) { powerWord = String(decoding: l, as: UTF8.self) }
      status.append("power resources: " + powerWord)
      guard powerWord.utf8.elementsEqual("on".utf8) else {
        throw StepFailed(step: step, text: "the unit's power resources don't say on")
      }
      let npu = Window(registers)
      let clock = DeviceClock()

      // The device's own resources: what devmgr gave it besides the window.
      if let irq = try? resources.interruptNumber() {
        status.append("interrupt \(irq)")
      } else {
        status.append("no interrupt granted")
      }
      let bti = resources.takeBTI()
      status.append(bti != nil ? "BTI granted (the device's stream behind its IOMMU)" : "no BTI granted")

      let probe: ZhouyiProbe
      do throws(ZhouyiError) { probe = try ZhouyiBringUp.identify(npu) } catch { throw StepFailed(step: step, text: error.description) }
      let r = probe.revision
      status.append(
        "TSM_REVISION \(zhouyiHex(UInt64(r.raw))): Zhouyi v3 (ISA version \(r.isaVersion)), implementation \(r.implementation), "
          + "part \(r.primaryPart).\(r.secondaryPart), r\(r.major)p\(r.minor)")
      status.append(
        "TSM_BUILD_INFO \(zhouyiHex(UInt64(probe.buildInfo.raw))): \(probe.buildInfo.commandPools) command pools, up to "
          + "\(probe.buildInfo.maxPartitions) partitions; TSM_STATUS \(zhouyiHex(UInt64(probe.status)))")
      var clusterLine = ""
      for c in probe.presentClusters {
        let cfg = probe.clusters[c]
        clusterLine = "cluster \(c) CLUSTER_CONFIG \(zhouyiHex(UInt64(cfg.raw))): \(cfg.cores) cores, \(cfg.aiffsPerCore) AIFFs and "
          + "\(cfg.tecsPerCore) TECs a core"
        status.append(clusterLine)
      }
      headline = "Zhouyi v3 \(zhouyiHex(UInt64(r.raw))), \(probe.presentClusters.count) cluster(s), \(probe.totalCores) cores, "
        + "\(probe.buildInfo.commandPools) command pools"
      status.append("probed")

      if stage >= 3 {
        step = "reset"
        do throws(ZhouyiError) {
          try ZhouyiBringUp.softReset(npu, clock: clock)
          status.append("soft reset: TSM_SOFT_RESET read back 0x2")
          step = "partition"
          try ZhouyiBringUp.initializePartition(npu, partition: 0, clusters: [0])
        } catch {
          throw StepFailed(step: step, text: error.description)
        }
        let control = ZhouyiClusterConfig(npu.load32(ZhouyiClusterRegister.base(0) + ZhouyiClusterRegister.control))
        status.append(
          "partition 0 initialised: CLUSTER_CONTROL \(zhouyiHex(UInt64(control.raw))), pool 0 secure \(npu.load32(ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.secure)), "
            + "interrupts \(zhouyiHex(UInt64(npu.load32(ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.interruptControl))))")
        status.append("TSM_STATUS \(zhouyiHex(UInt64(npu.load32(ZhouyiRegister.status))))")
        status.append("initialised")
      }

      if stage >= 4 {
        step = "jobs"
        guard let bti else { throw StepFailed(step: step, text: "no BTI for the TCBs' memory") }
        guard let irq = try? resources.interrupt(), let port = try? InterruptPort(irq) else {
          throw StepFailed(step: step, text: "no interrupt object")
        }
        let noncoherent = startup.args.contains { $0.utf8.elementsEqual("--noncoherent".utf8) }
        let memory = PinnedMemory(bti: bti, coherent: !noncoherent)
        let made = Engine(npu: npu, memory: memory, port: port, tecs: probe.clusters[0].tecsPerCore, cores: probe.clusters[0].cores)
        let ran = made.run()
        status += ran.lines
        // The first job's time is the budget (limit 100 ms: it ran in tens of microseconds on the board).
        status.append("budget name=accel.zhouyi.noop_job_us value=\(ran.microseconds) unit=us limit=100000")
        engine = made
      }
    } catch {
      status.append("FAILED at \(error.step): \(error.text)")
    }
    let elapsedMs = (Clock.monotonic() - started) / 1_000_000
    status.append("budget name=accel.zhouyi.bringup_ms value=\(elapsedMs) unit=ms limit=200")
    var text = ""
    for l in status { text += l + "\n" }
    print("zhouyi: " + (headline.isEmpty ? status.joined(separator: "; ") : headline))
    print(status[status.count - 1])

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      let shown = Locked<String>(text)
      let backend = ZhouyiBackend(engine: engine)
      // The class's files: `caps`, `status`, `clone` and the sessions. What the unit's memory holds is bounded by one
      // budget for the device (512 MiB of the 2 GiB the unit reaches).
      let device = AccelDevice(tree: tree, backend: backend, budget: 512 << 20, status: { shown.withLock { $0 } + backend.log.text })
      device.install()
      DebugVerbs.install(tree, engine: engine, status: shown)
      // The jobs run on a thread of their own, one at a time, woken when a session queues one.
      let wake = try WorkWake()
      device.wake = { wake.ring() }
      _ = try? Thread.spawn {
        while true {
          wake.wait()
          while device.runNext() {}
        }
      }.release()
      guard let export = startup.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}
