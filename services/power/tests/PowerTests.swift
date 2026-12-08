// SPDX-License-Identifier: BSD-3-Clause

// The power service's policy: devmgr's lines as it reads them, the levels
// and clocks of the Orange Pi 6 Plus's CPU0, and the thermal steps, the
// critical power-off among them.

import PowerPolicy
import Testing

@Test func aCPUsLineGivesItsLevelsAndRegister() {
  let c = CPUControl.parse("0 \\_SB_.C000.C001.CPU0 perf 2520 2520 8192 8192 mhz 800 2600 desired 0 0x659009c 32 0 domain 4 253 2")
  #expect(c?.address == 0x0659_009C && c?.bitWidth == 32 && c?.domain == 4)
  #expect(c?.level(0, of: 8) == 2520 && c?.level(8, of: 8) == 8192 && c?.level(4, of: 8) == 5356)
  #expect(c?.megahertz(8192) == 2600 && c?.megahertz(2520) == 800)
  // A register in another space (PCC, FFixedHW) isn't written.
  #expect(CPUControl.parse("1 \\_SB_.CPU1 perf 10 10 100 100 mhz 0 0 desired 10 0x4 32 0")?.address == nil)
  #expect(CPUControl.parse("2 \\_SB_.CPU2 no _CPC") == nil)
}

func zone(_ celsius: Int?, passive: UInt32? = 3582, critical: UInt32? = 3712) -> Zone {
  Zone(path: "\\_SB_.TZVU", temperature: celsius.map { UInt32($0 * 10 + 2732) }, passive: passive, critical: critical,
       polling: 50)
}

@Test func theStepFollowsThePassiveTrip() {
  #expect(Zone.parse("\\_SB_.TZVU 3182 passive 3582 critical 3712 polling 50") == zone(45))
  #expect(Zone.parse("\\_SB_.TZVU - passive - critical - polling 0")?.temperature == nil)
  var p = Policy()
  #expect(p.next([zone(45)]) == .stay && p.step == Policy.steps)
  // At 85 C, its passive trip: a step down each reading while it stays.
  #expect(p.next([zone(45), zone(85)]) == .step(7))
  #expect(p.next([zone(86)]) == .step(6))
  // Below the trip but within 5 C of it: held.
  #expect(p.next([zone(82)]) == .stay)
  // Clear of it: a step back up each reading.
  #expect(p.next([zone(79)]) == .step(7))
  #expect(p.next([zone(70)]) == .step(8))
  #expect(p.next([zone(70)]) == .stay)
  // Never below lowest.
  for _ in 0..<12 { _ = p.next([zone(90)]) }
  #expect(p.step == 0)
  // Not at the highest step: read at the zones' pace however cool.
  #expect(Policy.period([zone(45)], step: p.step) == 10)
}

@Test func aCoolMachineIsReadEveryFiveSeconds() {
  // zone() has its passive trip at 85 C and its critical at 98 C.
  #expect(Policy.period([zone(45), zone(65)], step: 8) == 50)
  #expect(Policy.period([zone(45), zone(66)], step: 8) == 10)
  #expect(Policy.period([zone(45)], step: 7) == 10)
  // A zone that can't be read, and no zones: as before.
  let unread = Zone(path: "\\_SB_.TZ0", temperature: nil, passive: 3580, critical: 3710, polling: 0)
  #expect(Policy.period([zone(45), unread], step: 8) == 10)
  #expect(Policy.period([], step: 8) == 10)
  // With no passive trip the critical one is the measure.
  let crit = Zone(path: "\\_SB_.TZ1", temperature: 3330, passive: nil, critical: 3530, polling: 0)
  let near = Zone(path: "\\_SB_.TZ1", temperature: 3340, passive: nil, critical: 3530, polling: 0)
  #expect(Policy.period([crit], step: 8) == 50 && Policy.period([near], step: 8) == 10)
}

@Test func theCriticalTripPowersOffAndNoReadingIsLowest() {
  var p = Policy()
  #expect(p.next([zone(45), zone(98)]) == .powerOff("\\_SB_.TZVU"))
  #expect(p.reason == "\\_SB_.TZVU at 98.0 C, its critical trip 98.0 C")
  // Zones that can't be read: lowest, until one can.
  var q = Policy()
  #expect(q.next([zone(nil), zone(nil)]) == .step(0))
  #expect(q.next([zone(60)]) == .step(1))
  // No zones at all (QEMU, a PC whose firmware cools it): highest.
  var r = Policy()
  #expect(r.next([]) == .stay && r.step == Policy.steps)
}

/// The Orange Pi RV2's CPU `hart` as devmgr gives it (D161): its
/// cluster's core clock, 2 or 6, and BUCK1.
func rv2CPU(_ hart: Int) -> String {
  "\(hart) /cpus/cpu@\(hart) opp clock k1-syscon-dt-system-controller@d4282800 \(hart < 4 ? 2 : 6) supply "
    + "p1-dt-pmic@41 buck1 points 614400000/950000 819200000/950000 1228800000/950000 1600000000/1050000"
}
let rv2CPU4 = rv2CPU(4)

@Test func aTreeCPUsLineGivesItsClockSupplyAndPoints() throws {
  let c = try #require(TreeCPUControl.parse(rv2CPU4))
  #expect(c.hart == 4 && c.clockService == "k1-syscon-dt-system-controller@d4282800" && c.clockID == 6)
  #expect(c.supply == TreeCPUControl.Supply(service: "p1-dt-pmic@41", regulator: "buck1"))
  #expect(c.points.map { $0.hz } == [614_400_000, 819_200_000, 1_228_800_000, 1_600_000_000])
  #expect(c.points.map { $0.microvolts } == [950_000, 950_000, 950_000, 1_050_000])
  #expect(TreeCPUControl.isTree(rv2CPU4) && !TreeCPUControl.isTree("0 \\_SB_.CPU0 no _CPC"))
  // No clock driver, or a supply whose driver doesn't run, or no points:
  // nothing to set. No supply at all: clocks alone.
  #expect(TreeCPUControl.parse("0 /cpus/cpu@0 opp clock - - supply - - points") == nil)
  #expect(TreeCPUControl.parse("0 /cpus/cpu@0 opp clock k 2 supply - buck1 points 1/1") == nil)
  #expect(TreeCPUControl.parse("0 /cpus/cpu@0 opp clock k 2 supply - - points") == nil)
  #expect(TreeCPUControl.parse("0 /cpus/cpu@0 opp clock k 2 supply - - points 1000/0")?.supply == nil)
  // Its supply's voltage, from p1's status.
  #expect(c.supply?.microvolts(status: "version 0x2\nbuck1 on 1050000 uV always-on\nbuck2 on 1000000 uV\n") == 1_050_000)
  #expect(c.supply?.microvolts(status: "buck1 unread\n") == nil)
}

@Test func aClocksCPUsMoveTogetherThroughItsPoints() throws {
  let cpus = (0..<8).compactMap { TreeCPUControl.parse(rv2CPU($0)) }
  #expect(cpus.count == 8)
  let domains = ClockDomain.group(cpus)
  #expect(domains.map { $0.harts } == [[0, 1, 2, 3], [4, 5, 6, 7]])
  #expect(domains.map { $0.cpu.clockID } == [2, 6])
  // A step's rate is as far from 614.4 MHz toward 1.6 GHz as the step is
  // toward 8, and the point the fastest at or below it.
  #expect((0...8).map { domains[0].point($0, of: Policy.steps).hz / 100_000 }
    == [6144, 6144, 8192, 8192, 8192, 12288, 12288, 12288, 16000])
}

@Test func aMoveRaisesTheVoltageFirstAndLowersItLast() throws {
  let cpus = [
    try #require(TreeCPUControl.parse(rv2CPU(0))),
    try #require(TreeCPUControl.parse(rv2CPU4)),
  ]
  let domains = ClockDomain.group(cpus)
  let k1 = "k1-syscon-dt-system-controller@d4282800", p1 = "p1-dt-pmic@41"
  // Down from 1.6 GHz: both clocks slowed, then BUCK1 to 0.95 V.
  #expect(ClockDomain.plan(domains, from: 8, to: 7, steps: 8) == [
    DriverWrite(k1, "clock 2 rate 1228800000"), DriverWrite(k1, "clock 6 rate 1228800000"),
    DriverWrite(p1, "voltage buck1 950000"),
  ])
  // Up to it: BUCK1 to 1.05 V first.
  #expect(ClockDomain.plan(domains, from: 7, to: 8, steps: 8) == [
    DriverWrite(p1, "voltage buck1 1050000"),
    DriverWrite(k1, "clock 2 rate 1600000000"), DriverWrite(k1, "clock 6 rate 1600000000"),
  ])
  // Between points at one voltage, clocks alone; a step that keeps the
  // point, nothing.
  #expect(ClockDomain.plan(domains, from: 7, to: 4, steps: 8) == [
    DriverWrite(k1, "clock 2 rate 819200000"), DriverWrite(k1, "clock 6 rate 819200000"),
  ])
  #expect(ClockDomain.plan(domains, from: 7, to: 6, steps: 8).isEmpty)
  // From firmware's, unknown: the most any point needs first, then the
  // clocks, then the step's; not lowered first where it reads higher.
  #expect(ClockDomain.plan(domains, from: nil, to: 3, steps: 8) == [
    DriverWrite(p1, "voltage buck1 1050000"),
    DriverWrite(k1, "clock 2 rate 819200000"), DriverWrite(k1, "clock 6 rate 819200000"),
    DriverWrite(p1, "voltage buck1 950000"),
  ])
  #expect(ClockDomain.plan(domains, from: nil, to: 8, steps: 8, present: { _ in 1_100_000 }) == [
    DriverWrite(k1, "clock 2 rate 1600000000"), DriverWrite(k1, "clock 6 rate 1600000000"),
    DriverWrite(p1, "voltage buck1 1050000"),
  ])
}

@Test func aCPUsLevelIsWrittenAsACppcLineToScmi() {
  let c = CPUControl.parse("0 \\_SB_.C000.C001.CPU0 perf 2520 2520 8192 8192 mhz 800 2600 desired 0 0x659009c 32 0 domain 4 253 2")
  #expect(c?.cppcCommand(8, of: 8) == "cppc 0x659009c 8192 32")
  #expect(c?.cppcCommand(0, of: 8) == "cppc 0x659009c 2520 32")
  #expect(c?.cppcCommand(4, of: 8) == "cppc 0x659009c 5356 32")
  let narrow = CPUControl.parse("1 \\_SB_.CPU1 perf 10 10 100 100 mhz 0 0 desired 0 0x4000 8 0")
  #expect(narrow?.cppcCommand(8, of: 8) == "cppc 0x4000 100 8")
  // No register in memory: no line.
  #expect(CPUControl.parse("1 \\_SB_.CPU1 perf 10 10 100 100 mhz 0 0 desired 10 0x4 32 0")?.cppcCommand(8, of: 8) == nil)
}

@Test func aPretendZoneIsParsedAndPowersOffWhenHot() {
  var p = Policy()
  guard case .some(.some(let hot)) = TestZone.parse("test-zone 99 98") else { Issue.record("not a zone"); return }
  #expect(p.next([zone(45), hot]) == .powerOff("test"))
  guard case .some(.none) = TestZone.parse("test-zone off") else { Issue.record("not off"); return }
  // With a passive trip too, a step down at each reading while it is past it.
  guard case .some(.some(let warm)) = TestZone.parse("test-zone 70 98 65") else { Issue.record("not a zone"); return }
  var q = Policy()
  #expect(q.next([warm]) == .step(7))
  for bad in ["test-zone 99", "test-zone 99 hot", "zone 99 98", "test-zone 999 98", "test-zone 99 98 hot", ""] {
    let refused: Bool = TestZone.parse(bad) == nil
    #expect(refused)
  }
}

@Test func theKernelIsToldNoMoreThanAnyCPUGives() throws {
  // Two core types as the Sky1's: 800 MHz the lowest of each, the big one's highest 2600, the little one's 1800.
  func control(_ highest: UInt32) throws -> CPUControl {
    try #require(CPUControl.parse(
      "0 \\_SB_.CPU0 perf 800 800 \(highest) \(highest) mhz 800 \(highest) desired memory 0x1000 32 0"))
  }
  let both = [try control(2600), try control(1800)]
  // The highest step: their own speed. The lowest: the big core's 800 of 2600, rounded down.
  #expect(KernelScale.at(8, of: 8, controls: both, domains: []) == 1024)
  #expect(KernelScale.at(0, of: 8, controls: both, domains: []) == 315)
  #expect(KernelScale.at(4, of: 8, controls: both, domains: []) == 669)
  // A tree's clocks by their rates: the RV2's 614.4 MHz of 1600.
  let domains = ClockDomain.group([try #require(TreeCPUControl.parse(rv2CPU4))])
  #expect(KernelScale.at(0, of: 8, controls: [], domains: domains) == 393)
  // No CPU whose clock is set.
  #expect(KernelScale.at(0, of: 8, controls: [], domains: []) == 1024)
}

@Test func aSlowingIsSaidBeforeItsWritesAndASpeedingOnlyOnceTheyAreTaken() {
  // Nothing said yet (a refused write at the start): a step down is still said, before it.
  #expect(KernelScale.before(315, told: nil))
  #expect(!KernelScale.before(1024, told: nil))
  #expect(!KernelScale.after(1024, told: nil, allTaken: false))
  #expect(KernelScale.after(1024, told: nil, allTaken: true))
  // Down: before, and not again after.
  #expect(KernelScale.before(669, told: 1024))
  #expect(!KernelScale.after(669, told: 669, allTaken: true))
  // Up: not before; after only with every write taken, or the lower figure stands.
  #expect(!KernelScale.before(1024, told: 669))
  #expect(!KernelScale.after(1024, told: 669, allTaken: false))
  #expect(KernelScale.after(1024, told: 669, allTaken: true))
}
