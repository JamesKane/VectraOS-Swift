// SPDX-License-Identifier: BSD-3-Clause

// devmgr's match records (M4h), and the manifest directives that give it
// hardware and programs (M3g), and a root bridge's windows.

import DevMgr
import DeviceTreeBus
import Foundation
import Launch
import PCI
import TDACPI
import Testing

func function(_ vendor: UInt16, _ device: UInt16, at d: UInt8, class c: UInt8 = 0, subclass: UInt8 = 0, progIF: UInt8 = 0)
  -> Function
{
  Function(address: FunctionAddress(bus: 0, device: d, function: 0), vendor: vendor, device: device, classCode: c,
           subclass: subclass, progIF: progIF, revision: 0, headerType: 0, subsystemVendor: 0, subsystem: 0,
           interruptPin: 0, bars: [], capabilities: [], secondaryBus: nil)
}

func acpi(_ hid: String?, _ cids: [String] = []) -> Device {
  Device(acpi: Device.ACPIDevice(path: "\\_SB_.DEV0", hid: hid, cids: cids, status: 0xF))
}

func index(_ text: String) throws -> DriverIndex { try DriverIndex(text: text, file: "t") }

func bound(_ i: DriverIndex, _ d: Device) -> String {
  switch i.match(d) {
  case .driver(let n): i.drivers[n].name
  case .none: "-"
  case .ambiguous(let names): "ambiguous " + names.joined(separator: " ")
  }
}

@Test func matchRecordsParseWithTheirLines() throws {
  let i = try index("""
    # a comment
    driver hda
    class audio
    match pci 8086:2668   # QEMU's
    match pci-class 04.03
    driver edu
    match pci 1234:11e8
    dma-bits 28
    driver virtio-blk
    class block
    match pci 1af4:1042
    sd F
    poweroff
    driver generic
    match acpi-compatible PNP0C50
    match acpi PNP0B00
    match pci-class 01.08.02
    fallback
    """)
  #expect(i.drivers.map { $0.name } == ["hda", "edu", "virtio-blk", "generic"])
  #expect(i.drivers[2].sdLetter == "F" && i.drivers[0].sdLetter.isEmpty)
  #expect(i.drivers[0].rules == [.pci(vendor: 0x8086, device: 0x2668), .pciClass(4, 3, progIF: nil)])
  #expect(i.drivers[0].deviceClass == "audio" && i.drivers[0].origin == "t:2")
  #expect(i.drivers[1].addressBits == 28 && !i.drivers[1].fallback)
  #expect(i.drivers[2].powerOff && !i.drivers[0].powerOff)
  #expect(i.drivers[3].fallback && i.drivers[3].rules.last == .pciClass(1, 8, progIF: 2))
  func error(_ text: String) -> String {
    do throws(IndexError) {
      _ = try DriverIndex(text: text, file: "t")
      return "parsed"
    } catch {
      return error.description
    }
  }
  #expect(error("class audio\n") == "t:1: 'driver' must come first")
  #expect(error("driver a\nmatch pci 8086\n") == "t:2: bad match 'pci 8086'")
  #expect(error("driver a\nmatch usb 1:2\n") == "t:2: bad match 'usb 1:2'")
  #expect(error("driver a\nbind x\n") == "t:2: unknown directive 'bind'")
  #expect(error("driver a\ndma-bits 8\nmatch pci 1234:5678\n") == "t:2: 'dma-bits' takes 12 to 64")
  #expect(error("driver a\nclass audio\n") == "t:1: driver 'a' matches nothing")
  #expect(error("driver a\nsd f\nmatch pci 1234:5678\n") == "t:2: 'sd' takes a capital letter")
  #expect(error("driver a\npoweroff now\nmatch pci 1234:5678\n") == "t:2: 'poweroff' takes nothing")
}

@Test func exactIdsBeatCompatibleIdsBeatClassesBeatFallbacks() throws {
  let i = try index("""
    driver by-id
    match pci 8086:2668
    driver by-class
    match pci-class 04.03
    driver by-progif
    match pci-class 01.06.01
    driver by-subclass
    match pci-class 01.06
    driver touchpad
    match acpi-compatible PNP0C50
    driver elan
    match acpi ELAN0000
    driver hid-generic
    match acpi-compatible PNP0C51
    driver any-hda
    match pci-class 04.03
    fallback
    """)
  #expect(bound(i, Device(pci: function(0x8086, 0x2668, at: 1, class: 4, subclass: 3))) == "by-id")
  #expect(bound(i, Device(pci: function(0x10DE, 0x0001, at: 2, class: 4, subclass: 3))) == "by-class")
  #expect(bound(i, Device(pci: function(0x1B21, 0x0612, at: 3, class: 1, subclass: 6, progIF: 1))) == "by-progif")
  #expect(bound(i, Device(pci: function(0x1B21, 0x0612, at: 3, class: 1, subclass: 6, progIF: 0))) == "by-subclass")
  #expect(bound(i, Device(pci: function(0x1AF4, 0x1044, at: 4))) == "-")
  #expect(bound(i, acpi("ELAN0000", ["PNP0C50"])) == "elan")
  // Compatible ids in the device's order.
  #expect(bound(i, acpi("XYZ0001", ["PNP0C51", "PNP0C50"])) == "hid-generic")
  #expect(bound(i, acpi("XYZ0001", ["PNP0C50", "PNP0C51"])) == "touchpad")
  #expect(bound(i, acpi(nil)) == "-")
  // Two at the deciding level: neither.
  let tie = try index("driver a\nmatch pci-class 04.03\ndriver b\nmatch pci-class 04.03\n")
  #expect(bound(tie, Device(pci: function(1, 2, at: 1, class: 4, subclass: 3))) == "ambiguous a b")
  #expect(tie.conflicts == ["t:1 and t:3: 'a' and 'b' both match pci-class 04.03"])
  #expect(i.conflicts == [])
}

@Test func devicetreeCompatiblesMatchInTheNodesOrder() throws {
  let i = try index("""
    driver k1-emac
    match dt spacemit,k1-emac
    driver sdhci
    match dt snps,sdhci
    driver k1-sdhci
    match dt spacemit,k1-sdhci
    driver uart
    match acpi-compatible spacemit,k1-uart
    """)
  #expect(i.drivers[0].rules == [.dt("spacemit,k1-emac")])
  #expect(i.drivers[0].rules[0].description == "dt spacemit,k1-emac")
  func dt(_ compatibles: [String]) -> Device {
    Device(dt: TreeDevice(path: "/soc/x@0", name: "x@0", compatibles: compatibles))
  }
  #expect(bound(i, dt(["spacemit,k1-emac"])) == "k1-emac")
  #expect(bound(i, dt(["spacemit,k1-sdhci", "snps,sdhci"])) == "k1-sdhci")
  #expect(bound(i, dt(["vendor,other", "snps,sdhci"])) == "sdhci")
  // An ACPI rule never matches a tree's node, nor a tree's an ACPI device.
  #expect(bound(i, dt(["spacemit,k1-uart"])) == "-")
  #expect(bound(i, acpi(nil, ["spacemit,k1-emac"])) == "-")
  #expect(dt(["spacemit,k1-emac"]).name == "dt-x@0" && dt(["spacemit,k1-emac"]).ids == "spacemit,k1-emac")
  let tie = try index("driver a\nmatch dt x,y\ndriver b\nmatch dt x,y\n")
  #expect(tie.conflicts == ["t:1 and t:3: 'a' and 'b' both match dt x,y"])
}

@Test func aTreeDevicesLineSaysWhatItIsGiven() {
  let d = TreeDevice(path: "/soc/network-bus/ethernet@cac80000", name: "ethernet@cac80000",
                     compatibles: ["spacemit,k1-emac"], ranges: [TreeDevice.Range(base: 0xcac8_0000, size: 0x420)],
                     interrupts: [TreeDevice.Interrupt(gsi: 131, trigger: .levelHigh)], coherent: false,
                     links: [DeviceLink(kind: "clock", provider: "/soc/system-controller@d4282800", cells: [37]),
                             DeviceLink(kind: "pinctrl", name: "default", provider: "/soc/pinctrl@d401e000",
                                        target: "/soc/pinctrl@d401e000/gmac0-cfg")],
                     notes: ["reg 1 not translated"])
  #expect(d.summary == "/soc/network-bus/ethernet@cac80000 spacemit,k1-emac mmio 0xcac80000+0x420 irq 131 level-high"
    + " noncoherent\n  clock - /soc/system-controller@d4282800 37\n"
    + "  pinctrl default /soc/pinctrl@d401e000 /soc/pinctrl@d401e000/gmac0-cfg\n  reg 1 not translated\n")
  #expect(TreeDevice.Interrupt(gsi: 1, trigger: .edgeFalling).mode == .edgeLow)
}

/// Every drivers/**/driver.manifest, sorted (td's order).
func driverManifests() -> [String] {
  let all = (try? FileManager.default.subpathsOfDirectory(atPath: "drivers")) ?? []
  return all.filter { $0.hasSuffix("/driver.manifest") }.sorted().map { "drivers/" + $0 }
}

@Test func theTreesDriversFormAConsistentIndex() throws {
  // Every drivers/**/driver.manifest, as td collects them.
  let text = try driverManifests().map { try String(contentsOfFile: $0, encoding: .utf8) }.joined(separator: "\n")
  let i = try index(text)
  #expect(i.conflicts == [])
  #expect(bound(i, Device(pci: function(0x1234, 0x11E8, at: 4))) == "edu")
  #expect(i.drivers.first { $0.name == "edu" }?.addressBits == 28)
  #expect(bound(i, Device(pci: function(0x8086, 0x29C0, at: 0, class: 6))) == "-")  // q35's host bridge
}

@Test func resourceAndProgramsDirectives() throws {
  let m = try Manifest(file: "devmgr.manifest", text: """
    service devmgr
    program devmgr
    resource mmio
    resource ioport
    programs
    export
    """)
  #expect(m.resources.map { $0.kind } == [.mmio, .ioport])
  #expect(m.resources.map { $0.line } == [3, 4])
  #expect(m.programsLine == 5)
  for (text, message) in [
    ("resource dma", "devmgr.manifest:3: 'resource' takes mmio, irq, ioport, smc or system"),
    ("resource mmio\nresource mmio", "devmgr.manifest:4: a second 'resource mmio'"),
    ("programs bin", "devmgr.manifest:3: 'programs' takes 0 arguments"),
  ] {
    #expect(throws: LaunchError(message)) { try Manifest(file: "devmgr.manifest", text: "service devmgr\nprogram devmgr\n\(text)") }
  }
}

/// A root bridge's _CRS as the CIX Sky1's are built: a bus range, and a
/// memory window whose bus addresses sit at a CPU window of their own.
@Test func aRootBridgesWindowTranslatesItsBARs() throws {
  func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
  let buses: [UInt8] = [0x88, 13, 0, 2, 0x0C, 0] + le(0, 2) + le(96, 2) + le(127, 2) + le(0, 2) + le(32, 2)
  let memory: [UInt8] = [0x8A, 43, 0, 0, 0x0C, 0] + le(0, 8) + le(0x4000_0000, 8) + le(0x4FFF_FFFF, 8)
    + le(0x60_0000_0000, 8) + le(0x1000_0000, 8)
  let bridge = RootBridge(resources: try Resources.decode(buses + memory + [0x79, 0]))
  #expect(bridge.firstBus == 96 && bridge.lastBus == 127)
  #expect(bridge.covers(bus: 97) && !bridge.covers(bus: 49))
  #expect(bridge.cpuAddress(0x4000_0000, size: 0x10000) == 0x60_4000_0000)
  #expect(bridge.cpuAddress(0x3FFF_0000, size: 0x10000) == nil)
  #expect(bridge.cpuAddress(0x4FFF_F000, size: 0x2000) == nil)
  #expect(bridge.summary == "buses 96-127 0x40000000-0x4fffffff +0x6000000000")
  // No bus range: every bus.
  #expect(RootBridge(resources: try Resources.decode(memory + [0x79, 0])).covers(bus: 200))
}

@Test func providersStartBeforeTheirConsumers() {
  // 0 uses 2's clocks, 2 uses 3's; 1 has none, and 4 names itself and a
  // host past the list.
  #expect(Links.order([[2], [], [3], [], [4, 9]]) == [1, 3, 2, 0, 4])
  // A cycle starts in the order given.
  #expect(Links.order([[1], [0], []]) == [2, 0, 1])
  #expect(Links.order([]) == [])
}

@Test func aConsumersLinksNameItsProvidersHosts() {
  let apmu = "/soc/system-controller@d4282800"
  let links = [DeviceLink(kind: "clock", name: "core", provider: apmu, cells: [10]),
               DeviceLink(kind: "reset", name: "axi", provider: apmu, cells: [2]),
               DeviceLink(kind: "supply", name: "vmmc", provider: "/soc/i2c@d401d800",
                          target: "/soc/i2c@d401d800/pmic@41/regulators/buck4"),
               DeviceLink(kind: "clock", provider: "", target: "/clocks/clock-24m")]
  let text = Links.text(links) { same($0, apmu) ? "k1-syscon-dt-system-controller@d4282800" : nil }
  #expect(text == """
    clock core k1-syscon-dt-system-controller@d4282800 10
    reset axi k1-syscon-dt-system-controller@d4282800 2
    supply vmmc - /soc/i2c@d401d800/pmic@41/regulators/buck4
    clock - - /clocks/clock-24m

    """)
}

@Test func aDMAWindowIsReadWithItsBusBase() throws {
  let i = try index("driver hda\nclass audio\nmatch acpi CIXH6020\ndma-window 0x90000000 0x80000000 0\n")
  #expect(i.drivers[0].dmaWindow == DMAWindow(base: 0x9000_0000, size: 0x8000_0000, busBase: 0))
  #expect(i.drivers[0].dmaWindow?.busOffset == 0x9000_0000)
  for bad in ["dma-window 0x1000 0x1000", "dma-window 0x1000 0 0", "dma-window 0x1000 0x1000 0x2000",
              "dma-window 0xffffffffffffffff 2 0", "dma-window x 1 0"] {
    #expect(throws: (any Error).self) { _ = try index("driver x\nclass test\n" + bad + "\n") }
  }
}

// MARK: What a driver host is (D218)

@Test func aDriverRecordsDescribeIsOneSentenceAndAHostIsExplainedFromIt() throws {
  let index = try DriverIndex(text: "driver rge\nclass net\ndescribe Network driver: Realtek RTL8126 5 GbE\nmatch pci 10ec:8126\ndriver plain\nclass audio\nmatch pci 0001:0002\n", file: "d")
  #expect(index.drivers[0].describe == "Network driver: Realtek RTL8126 5 GbE" && index.drivers[1].describe.isEmpty)
  #expect(throws: IndexError.self) { try DriverIndex(text: "driver a\ndescribe A.\ndescribe B.\n", file: "d") }
  #expect(throws: IndexError.self) { try DriverIndex(text: "driver a\ndescribe\n", file: "d") }
  // Its own sentence, else its class and the device's ids, else its class: no table of vendors and devices.
  #expect(DriverManifest.about(describe: "Says it.", deviceClass: "net", ids: "10ec:8126") == "Says it.")
  #expect(DriverManifest.about(describe: "", deviceClass: "audio", ids: "8086:2668") == "audio driver for 8086:2668")
  #expect(DriverManifest.about(describe: "", deviceClass: "audio", ids: "-") == "audio driver")
  #expect(DriverManifest.about(describe: "", deviceClass: "", ids: "") == "Device driver")
  // The launcher's lines for the hosts, in the group `drivers`.
  let hosts = DriverManifest.hostsAbout("7\tsystem\tpci-0:1.0\tNetwork.\t\n8\tsystem\tpci-0:2.0\tSound.\tdevmgr\nshort\n")
  #expect(hosts == "7\tdrivers\tpci-0:1.0\tNetwork.\t\n8\tdrivers\tpci-0:2.0\tSound.\tdevmgr\n")
}
