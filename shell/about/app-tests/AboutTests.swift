// SPDX-License-Identifier: BSD-3-Clause


// About VectraOS (about(4), D211), hosted, over the files' texts as the board
// serves them: the processor and the compositor read, the frame rate between
// two readings, the sections shown, and the panel drawn. No timing: the
// clock is the readings'.
// VECTRAOS_ABOUT_SAMPLE=FILE draws it.

import AboutApp
import Foundation
import GlyphAtlas
import Kit
import OpenType
import Testing
import TextLayout
import UICore

let releaseText = "name=VectraOS commit=bec02e41dc date=2026-12-06 kernel=croi arch=arm64 machine='Orange Pi 6 Plus' soc='CIX Sky1'\n"

let cpusText = """
0 \\_SB_.C000.C001.CPU0 perf 2520 2520 8192 8192 mhz 800 2600 desired 0 0x659009c 32 0 domain 4 253 2
1 \\_SB_.C000.C001.CPU1 perf 2520 2520 8192 8192 mhz 800 2600 desired 0 0x659009c 32 0 domain 4 253 2
2 \\_SB_.C000.C002.CPU2 perf 992 992 2232 2232 mhz 800 1800 desired 0 0x6590094 32 0 domain 2 253 4
3 \\_SB_.C000.C002.CPU3 perf 992 992 2232 2232 mhz 800 1800 desired 0 0x6590094 32 0 domain 2 253 4

"""

let gpuText = """
firmware 307200 bytes, 8 sections, git 95a25d71030715381f33105394285e1dcc860a65
Mali-G720-Immortalis, GPU_ID 0xc8700008: architecture 12.8.7, r0p0 status 8
shader cores 10 (0x00550555), tiler 0x00000001, L2 0x00000001

"""

let npuText = "device zhouyi\ntarget X2_1204\ncores 3\nsessions 0\njobs 1 at a time\nkind vxm zhouyi X2_1204\n"

let memoryText = "total 17179869184\nfree 12884901888\nwired 5\nheap 4\nvmo 3\nmmu 2\nipc 1\nother 0\n"
let volumeText = "volume data\ndevice /dev/sdN1/taisce\nblocks 16777216 free 8388608 size 4096\nsnapshots 0\n"
let networkText = "device /net/ether0 maxtu 1514 pktin 1397\n\t192.168.0.16                             /120       192.168.0.0   86400000\n\tfe80::c274:2bff:fef9:4234                /64        fe80::\n"

let windowsText = """
theme platinum-indigo variant none
screen 1920x1080
output 0 1920x1080+0 150% auto
vblank synthetic 16666667 ns
theme switch 1 frames switches 1
renderer gpu frames 1843 last 946 us on mali scanout direct
renderer compose median 644 us most 2051 us of 120 frames, queue priority realtime

"""

let second: Int64 = 1_000_000_000

func aboutReading(uptime: Int64 = 3 * 3600 * second + 12 * 60 * second) -> AboutReading {
  AboutReading(release: releaseText, cpus: cpusText, gpu: gpuText, npu: npuText, memory: memoryText, volume: volumeText,
               network: networkText, windows: windowsText, uptime: uptime)
}

@Test func theReleaseRecordIsRead() {
  let r = AboutParse.record(releaseText)
  #expect(r["commit"] == "bec02e41dc" && r["machine"] == "Orange Pi 6 Plus" && r["soc"] == "CIX Sky1")
  #expect(r["kernel"] == "croi" && r["arch"] == "arm64" && r["date"] == "2026-12-06")
  #expect(AboutParse.record("").isEmpty)
}

@Test func theProcessorAndTheGPUAreRead() {
  let p = AboutParse.processor(cpusText)
  #expect(p?.cores == 4 && p?.maxMHz == 2600)
  #expect(AboutParse.processor("") == nil)
  let plain = AboutParse.processor("0 /cpus/cpu@0 opp clock a 1\n1 /cpus/cpu@1 opp clock a 1\n")
  #expect(plain?.cores == 2 && plain?.maxMHz == 0)
  #expect(AboutParse.speed(mhz: 2600) == "2.6 GHz" && AboutParse.speed(mhz: 800) == "800 MHz")
  #expect(AboutParse.gpu(gpuText) == "Mali-G720-Immortalis MC10")
  #expect(AboutParse.gpu("Mali-G52, GPU_ID 1\n") == "Mali-G52")
  #expect(AboutParse.gpu("") == nil)
}

@Test func theAcceleratorIsReadFromItsCaps() {
  #expect(AboutParse.npu(npuText) == "Zhouyi X2_1204 (3 cores)")
  #expect(AboutParse.npu("device zhouyi\ncores 1\n") == "Zhouyi (1 core)")
  #expect(AboutParse.npu("") == nil)
}

@Test func theCompositorIsReadFromRadharcsStatus() {
  let c = AboutParse.compositor(windowsText)
  #expect(c.theme == "platinum-indigo" && c.screen == "1920x1080" && c.scale == "150%" && c.hertz == 60)
  #expect(c.renderer == "gpu" && c.device == "mali" && c.scanout == "direct")
  let soft = AboutParse.compositor("renderer software frames 3\n")
  #expect(soft.renderer == "software" && soft.device == nil && soft.scanout == nil && soft.hertz == nil)
  #expect(AboutParse.compositor("") == AboutParse.Compositor())
}

@Test func sizesAndUptimesAreToldInHumanUnits() {
  #expect(AboutParse.size(900 << 10) == "900 KiB" && AboutParse.size(812 << 20) == "812 MiB")
  #expect(AboutParse.size(8 << 30) == "8.0 GiB" && AboutParse.size((76 << 30) / 10) == "7.6 GiB")
  #expect(AboutParse.size(3 << 40) == "3.0 TiB")
  #expect(AboutParse.uptime(nanoseconds: 40 * second) == "40 seconds")
  #expect(AboutParse.uptime(nanoseconds: 1 * second) == "1 second")
  #expect(AboutParse.uptime(nanoseconds: 7 * 60 * second) == "7 minutes")
  #expect(AboutParse.uptime(nanoseconds: (5 * 3600 + 12 * 60) * second) == "5 hours, 12 minutes")
  #expect(AboutParse.uptime(nanoseconds: (86400 + 3600) * second) == "1 day, 1 hour")
  #expect(AboutParse.uptime(nanoseconds: -5) == "0 seconds")
}

@Test func anInterfacesFirstIPv4AddressIsRead() {
  #expect(AboutParse.address(networkText) == "192.168.0.16")
  #expect(AboutParse.address("\tfe80::1  /64\n") == nil)
  #expect(AboutParse.address("") == nil)
}

@MainActor @Test func theSectionsHoldWhatWasRead() {
  let a = About()
  #expect(a.sections.isEmpty)
  a.update(aboutReading())
  var names: [String] = []
  for s in a.sections { names.append(s.title) }
  #expect(names == ["System", "Processor", "Memory", "Storage", "Graphics", "Display", "Network", "Desktop"])
  var rows: [String: AboutRow] = [:]
  for s in a.sections { for r in s.rows { rows[s.title + "/" + r.label] = r } }
  #expect(rows["System/Host"]?.value == "Orange Pi 6 Plus" && rows["System/Build"]?.value == "bec02e41dc (2026-12-06)"
          && rows["System/Kernel"]?.value == "croi (arm64)")
  #expect(rows["System/Uptime"]?.value == "3 hours, 12 minutes")
  #expect(rows["Processor/Chip"]?.value == "CIX Sky1" && rows["Processor/Cores"]?.value == "4")
  #expect(rows["Processor/Up to"]?.value == "2.6 GHz")
  #expect(rows["Memory/In use"]?.value == "4.0 GiB of 16.0 GiB" && rows["Memory/In use"]?.fraction == 0.25)
  #expect(rows["Storage/Data"]?.value == "32.0 GiB of 64.0 GiB" && rows["Storage/Data"]?.fraction == 0.5)
  #expect(rows["Graphics/GPU"]?.value == "Mali-G720-Immortalis MC10" && rows["Graphics/Renderer"]?.value == "GPU")
  #expect(rows["Graphics/Scan-out"]?.value == "Direct")
  #expect(rows["Graphics/NPU"]?.value == "Zhouyi X2_1204 (3 cores)")
  let noNPU = About()
  var reading = aboutReading()
  reading.npu = ""
  noNPU.update(reading)
  #expect(!noNPU.sections.contains { $0.rows.contains { $0.label == "NPU" } }, "no device, no row")
  #expect(rows["Display/Screen"]?.value == "1920x1080 at 60 Hz" && rows["Display/Scale"]?.value == "150%")
  #expect(rows["Network/Address"]?.value == "192.168.0.16" && rows["Desktop/Theme"]?.value == "platinum-indigo")
  #expect(rows["Desktop/Frame rate"] == nil, "the frame rate is an overlay on the window, not a row")
  // A reading with nothing of the machine's files shows what it has.
  let bare = About()
  bare.update(AboutReading(uptime: 90 * second))
  #expect(bare.sections.map { $0.title } == ["System"])
}

@MainActor @Test func thePanelIsDrawnWithItsLabels() throws {
  let a = About()
  a.update(aboutReading())
  for theme in ["neon-tab", "platinum-indigo"] {
    let r = Runner(app: a, painter: Painter(theme: try shipped(theme), fonts: try fonts(), scale: 2,
                                            cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                   width: 540, height: 370)
    r.frame(FrameInput())
    for (label, value) in [("Host", "Orange Pi 6 Plus"), ("Cores", "4"), ("In use", "4.0 GiB of 16.0 GiB"),
                           ("GPU", "Mali-G720-Immortalis MC10"), ("Address", "192.168.0.16")] {
      #expect(r.ui.access.contains { $0.label == label && $0.value == value }, "\(theme): \(label)")
    }
    guard theme == "neon-tab", let path = ProcessInfo.processInfo.environment["VECTRAOS_ABOUT_SAMPLE"] else { continue }
    var canvas = Canvas(width: 1080, height: 740, color: 0x0A0A12)
    r.ui.painter.render(into: &canvas)
    var ppm = Array("P6\n\(canvas.width) \(canvas.height)\n255\n".utf8)
    for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
    try Data(ppm).write(to: URL(filePath: path))
  }
}

let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().path

func shipped(_ name: String) throws -> Theme {
  try Theme.resolve(ThemeStack(theme: name, variant: nil)) { n in
    (try? Data(contentsOf: URL(filePath: "\(repository)/ui/theme/themes/\(n)"))).map { [UInt8]($0) }
  }
}

func fonts() throws -> Fonts {
  var f = Fonts()
  for (path, role, weight) in [("barlow-condensed/BarlowCondensed-Medium.ttf", FontRole.ui, 500),
                               ("ibm-plex-sans/IBMPlexSans-Regular.ttf", .body, 400),
                               ("ibm-plex-mono/IBMPlexMono-Regular.ttf", .mono, 400)] {
    let data = try #require(try? Data(contentsOf: URL(filePath: "\(repository)/data/fonts/\(path)")))
    f.add(try Font([UInt8](data)), role: role, weight: weight)
  }
  return f
}
