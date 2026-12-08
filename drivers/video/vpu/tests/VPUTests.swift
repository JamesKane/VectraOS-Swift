// SPDX-License-Identifier: BSD-3-Clause

// The video engine's host-side logic (linlon-vpu 00 to 03): registers and the
// core mask, the bring-up's register sequence against a model, the firmware
// image's header and pages, the per-session tables and map, the queues, the
// boot handshake, the RPC page and the LSID sequences. Nothing here touches a
// device or a file: the images are built in memory.

import Testing

@testable import VPU

// MARK: - Models

/// A register file that records stores and answers loads from a table, with hooks for the repair block.
final class RegisterModel: VPURegisterFile {
  var values: [Int: UInt32] = [:]
  var stores: [(offset: Int, value: UInt32)] = []
  var barriers = 0
  /// Reads that answer from a function (the repair block's busy and pass words).
  var reads: [Int: (Int) -> UInt32] = [:]
  var loads: [Int: Int] = [:]

  func load32(_ offset: Int) -> UInt32 {
    loads[offset, default: 0] += 1
    if let f = reads[offset] { return f(loads[offset]!) }
    return values[offset] ?? 0
  }
  func store32(_ offset: Int, _ value: UInt32) {
    stores.append((offset, value))
    values[offset] = value
  }
  func barrier() { barriers += 1 }
}

struct StepClock: VPUClock {
  final class Box { var t: Int64 = 0 }
  let box = Box()
  func now() -> Int64 {
    box.t += 1_000
    return box.t
  }
  func pause(nanoseconds: Int64) { box.t += nanoseconds }
}

/// A page of words.
final class PageModel: VPUWordMemory {
  var words = [UInt32](repeating: 0, count: 1024)
  var barriers = 0
  func load32(_ offset: Int) -> UInt32 { words[offset / 4] }
  func store32(_ offset: Int, _ value: UInt32) { words[offset / 4] = value }
  func barrier() { barriers += 1 }
}

/// Table pages from the heap, with made-up physical addresses (a host's heap addresses can exceed 40 bits).
struct TableHeap: VPUTableMemory {
  var pages: [UnsafeMutableRawPointer] = []
  mutating func allocateTable() -> (physical: UInt64, address: UInt)? {
    let p = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
    p.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
    pages.append(p)
    return (0x4000_0000 + UInt64(pages.count - 1) * 4096, UInt(bitPattern: p))
  }
}

/// A firmware image shaped as h264dec.fwb's: protocol 3.5, text 0x62380, BSS at 0x64000 for 0x33 pages with the
/// bitmap's first words 0xf809dc0f and 0x0007ffff, the shared window 0x7f000 for 0x17594 bytes.
func sampleImage(version: String = "r0p0- sum0010", major: UInt8 = 3) -> [UInt8] {
  var f = [UInt8](repeating: 0, count: 0x62380 + 64)
  func put(_ o: Int, _ v: UInt32) { for i in 0..<4 { f[o + i] = UInt8(truncatingIfNeeded: v >> UInt32(8 * i)) } }
  put(0, 0xEB5E)
  f[4] = 5
  f[5] = major
  for (i, b) in Array("H.264 BP/MP/HP Decoder".utf8).enumerated() { f[8 + i] = b }
  for (i, b) in Array("H264DEC ".utf8).enumerated() { f[0x40 + i] = b }
  for (i, b) in Array("2abe1179".utf8).enumerated() { f[0x48 + i] = b }
  for (i, b) in Array(version.utf8).enumerated() { f[0x50 + i] = b }
  put(0x60, 0x62380)
  put(0x64, 0x64000)
  put(0x68, 0x33)
  put(0x6C, 0xF809_DC0F)
  put(0x70, 0x0007_FFFF)
  put(0xAC, 0x7F000)
  put(0xB0, 0x17594)
  return f
}

// MARK: - Registers

@Test func hardwareIDNamesItsFamily() {
  #expect(VPUHardwareID(0x5662_0100).family == "v52_v76")
  #expect(VPUHardwareID(0x5664_0000).isSupported)
  #expect(VPUHardwareID(0x5650_0000).family == "v500")
  #expect(VPUHardwareID(0x5670_0000).isSupported == false)
  let id = VPUHardwareID(0x5662_0A0B)
  #expect(id.revision == 0x0A && id.patch == 0x0B)
}

@Test func variantsComeFromTheSVNRevision() {
  #expect(VPUVariant(svnRevision: 0xE0C1_AFE1) == .softPowerOff)
  #expect(VPUVariant(svnRevision: 0x80E1_1117) == .limited4K)
  #expect(VPUVariant(svnRevision: 0) == .other)
}

@Test func usableCoresAreTheOnesNotFusedOff() {
  #expect(VPUCores.usableMask(strap2: 0, implemented: 4) == 0xF)
  #expect(VPUCores.usableMask(strap2: 0x10, implemented: 4) == 0xE)  // core 0 fused off
  #expect(VPUCores.usableMask(strap2: 0xA0, implemented: 4) == 0x5)
  #expect(VPUCores.usableMask(strap2: 0xF0, implemented: 4) == 0)
  #expect(VPUCores.usableMask(strap2: 0, implemented: 2) == 0x3)  // only the lowest NCORES bits
  #expect(VPUCores.usableMask(strap2: 0, implemented: 4, cap: 2) == 0x3)  // a cap keeps the lowest set bits
  #expect(VPUCores.usableMask(strap2: 0x10, implemented: 4, cap: 2) == 0x6)
  #expect(VPUCores.highest(0x5) == 2 && VPUCores.highest(0) == nil)
  #expect(VPUCores.count(0xB) == 3)
}

@Test func autoPowerOffStrapKeepsTheTimings() {
  // Power-up: the absent cores may power off; power-down: all of them.
  #expect(VPUCores.powerOffStrap(current: 0x0FFF_FFF5, mask: 0xE, powerDown: false) == 0x1FFF_FFF5)
  #expect(VPUCores.powerOffStrap(current: 0xA123_4567, mask: 0xF, powerDown: false) == 0x0123_4567)
  #expect(VPUCores.powerOffStrap(current: 0x0123_4567, mask: 0xF, powerDown: true) == 0xF123_4567)
}

@Test func repairGroupsFollowTheBoardsTables() {
  #expect([0, 1, 2, 3].map { VPUCores.repairGroup(core: $0) } == [2, 4, 8, 0x10])
}

@Test func jobQueueAddsAndRemovesInOrder() {
  var q = VPUJobQueue.empty
  #expect(VPUJobQueue.lsids(q).isEmpty)
  q = VPUJobQueue.adding(q, lsid: 2, cores: 4)!
  #expect(q == 0x0F0F_0F32)  // 4 cores: (4-1) << 4 | 2
  q = VPUJobQueue.adding(q, lsid: 1, cores: 1)!
  #expect(VPUJobQueue.lsids(q) == [2, 1])
  #expect(VPUJobQueue.adding(q, lsid: 2, cores: 4) == q)  // already there
  q = VPUJobQueue.removing(q, lsid: 2)
  #expect(q == 0x0F0F_0F01)
  #expect(VPUJobQueue.removing(q, lsid: 1) == VPUJobQueue.empty)
  var full = VPUJobQueue.empty
  for l in 0..<4 { full = VPUJobQueue.adding(full, lsid: l, cores: 1)! }
  #expect(VPUJobQueue.adding(full, lsid: 5, cores: 1) == nil)
  // An obsoleted entry is skipped, not a job.
  #expect(VPUJobQueue.lsids(0x0F0F_FF01) == [1])
}

@Test func lsidControlDisallowsAbsentCoresAndLimitsTheNumber() {
  #expect(vpuLSIDControl(coreMask: 0xF, cores: 4) == 0x4F0)
  #expect(vpuLSIDControl(coreMask: 0xE, cores: 3) == 0x3F1)
  #expect(LSIDRegister.base(3) == 0x2C0)
}

// MARK: - Bring-up

func powerUpModels(id: UInt32 = 0x5662_0100, svn: UInt32 = 0xE0C1_AFE1, strap2: UInt32 = 0)
  -> (rcsu: RegisterModel, engine: RegisterModel)
{
  let rcsu = RegisterModel()
  let engine = RegisterModel()
  rcsu.values[VPURCSU.strap2] = strap2
  rcsu.values[VPURCSU.strap0] = 0x0FF0_0FF5
  // The repair block: never busy; passed (bits 2:1 = 3) once enabled.
  rcsu.reads[VPURCSU.repairPass] = { _ in 0x6 }
  engine.values[VPURegister.hardwareID] = id
  engine.values[VPURegister.svnRevision] = svn
  engine.values[VPURegister.coreCount] = 4
  engine.values[VPURegister.lsidCount] = 4
  return (rcsu, engine)
}

@Test func powerUpTakesTheStepsInTheSpecsOrder() throws {
  let (rcsu, engine) = powerUpModels(strap2: 0x10)
  var lines: [String] = []
  let probe = try VPUPowerUp.run(rcsu: rcsu, engine: engine, clock: StepClock(), lines: &lines)
  #expect(probe.coreMask == 0xE && probe.usableCores == 3 && probe.lsidCount == 4)
  #expect(probe.variant == .softPowerOff)
  // RCSU: gating first, then a repair (enable group, then 0) for each usable core, then the straps.
  let r = rcsu.stores
  #expect(r[0].offset == VPURCSU.clockGating && r[0].value & 1 == 1)
  let enables = r.filter { $0.offset == VPURCSU.repairEnable }.map { $0.value }
  #expect(enables == [4, 0, 8, 0, 0x10, 0])
  #expect(r.last?.offset == VPURCSU.strap0 && r.last?.value == 0x1FF0_0FF5)  // core 0 absent: its bit
  // Engine: soft reset, CLKFORCE 0, then BUSCTRL 2.
  #expect(engine.stores.map { $0.offset } == [VPURegister.reset, VPURegister.clockForce, VPURegister.busControl])
  #expect(engine.stores.map { $0.value } == [1, 0, 2])
  #expect(lines.count >= 6)
}

@Test func otherVariantsTakeNoPowerOffStep() throws {
  let (rcsu, engine) = powerUpModels(svn: 0x80E1_1117)
  var lines: [String] = []
  _ = try VPUPowerUp.run(rcsu: rcsu, engine: engine, clock: StepClock(), lines: &lines)
  #expect(rcsu.stores.filter { $0.offset == VPURCSU.strap0 }.isEmpty)
  #expect(engine.stores.map { $0.offset } == [VPURegister.busControl])
}

@Test func powerUpRefusesWhatIsNotTheFamilyOrHasNoCore() {
  var lines: [String] = []
  let a = powerUpModels(id: 0xFFFF_FFFF)
  #expect(throws: VPUPowerError.unsupportedProduct(0xFFFF_FFFF)) {
    try VPUPowerUp.run(rcsu: a.rcsu, engine: a.engine, clock: StepClock(), lines: &lines)
  }
  // Nothing past the identification was written to the engine.
  #expect(a.engine.stores.isEmpty)
  let b = powerUpModels(strap2: 0xF0)
  #expect(throws: VPUPowerError.noUsableCore(strap2: 0xF0, implemented: 4)) {
    try VPUPowerUp.run(rcsu: b.rcsu, engine: b.engine, clock: StepClock(), lines: &lines)
  }
  #expect(b.engine.stores.isEmpty)
}

@Test func aRepairThatNeverPassesIsReportedNotWaitedOnForever() {
  let rcsu = RegisterModel()
  rcsu.reads[VPURCSU.repairPass] = { _ in 0 }
  #expect(VPUPowerUp.repair(rcsu, group: 2, clock: StepClock()) == false)
  #expect(rcsu.stores.last?.value == 0)  // disabled again
  let busy = RegisterModel()
  busy.reads[VPURCSU.repairBusy] = { _ in 0x0001_0000 }
  #expect(VPUPowerUp.repair(busy, group: 2, clock: StepClock()) == false)
  #expect(busy.stores.isEmpty)  // never enabled while busy
}

// MARK: - Firmware

@Test func theFirmwareHeaderIsRead() throws {
  let image = try VPUFirmwareImage.parse(sampleImage())
  #expect(image.protocolMajor == 3 && image.protocolMinor == 5)
  #expect(image.info == "H.264 BP/MP/HP Decoder" && image.version == "r0p0- sum0010")
  #expect(image.textLength == 0x62380 && image.textPages == 99)
  #expect(image.bssStart == 0x64000 && image.bssBitmapSize == 0x33)
  #expect(image.masterStart == 0x7F000 && image.masterSize == 0x17594)
  #expect(image.sharedWindowPages == 24)
}

@Test func theChecksumVariantIsTheDashSumSubstring() throws {
  // The shipped string has a space after the dash: it is not the variant the spec names.
  #expect(try VPUFirmwareImage.parse(sampleImage(version: "r0p0- sum0010")).wantsChecksums == false)
  #expect(try VPUFirmwareImage.parse(sampleImage(version: "r0p0-sum0010")).wantsChecksums == true)
}

@Test func theBSSPagesAreSharedPrivateOrNeeded() throws {
  let image = try VPUFirmwareImage.parse(sampleImage())
  // Bit 0 of 0xf809dc0f is set and the page lies below the window: private.
  #expect(image.bssPage(0) == .privatePage)
  #expect(image.bssPage(4) == .none)  // 0x...0f has bits 0..3 only
  // The window starts at page (0x7f000 - 0x64000) / 4096 = 27, and holds whatever the bitmap says.
  #expect(image.bssPage(26) != .shared && image.bssPage(27) == .shared && image.bssPage(50) == .shared)
  #expect(image.privatePages + image.sharedPages <= 0x33)
  #expect(image.sharedPages == 24)
}

@Test func anImageThatBreaksTheHeaderRulesIsRefused() {
  #expect(throws: VPUFirmwareError.tooShort(10)) { try VPUFirmwareImage.parse([UInt8](repeating: 0, count: 10)) }
  var f = sampleImage()
  f[5] = 4
  #expect(throws: VPUFirmwareError.unsupportedProtocol(major: 4)) { try VPUFirmwareImage.parse(f) }
  f = Array(sampleImage().prefix(0x1000))
  #expect(throws: VPUFirmwareError.textPastFile(textLength: 0x62380, fileSize: 0x1000)) { try VPUFirmwareImage.parse(f) }
  f = sampleImage()
  f[0x68] = 0xFF
  f[0x69] = 0x03
  #expect(throws: VPUFirmwareError.bssBitmapTooLong(0x3FF)) { try VPUFirmwareImage.parse(f) }
  f = sampleImage()
  f[0x64] = 0x10
  #expect(throws: VPUFirmwareError.unalignedBSS(0x64010)) { try VPUFirmwareImage.parse(f) }
}

// MARK: - MMU

@Test func entriesAreAttributeFrameAndAccess() {
  #expect(VPUPageTableEntry.make(physical: 0x12_3456_7000, attribute: .sharedReadWrite, access: .readWrite)
    == 0xC000_0000 | UInt32(0x12_3456_7000 >> 12) << 2 | 3)
  #expect(VPUPageTableEntry.make(physical: 0x1000, attribute: .privateMemory, access: .none) == 4)
  let e = VPUPageTableEntry.make(physical: 0xFF_FFFF_F000, attribute: .sharedCoherent, access: .executable)
  #expect(VPUPageTableEntry.physical(e) == 0xFF_FFFF_F000 && e >> 30 == 1 && e & 3 == 2)
  #expect(VPUPageTableEntry.rootDescriptor(root: 0x8000_0000) == (0x8000_0000 >> 12) << 2 | 3)
  #expect(VPUPageTableEntry.fits(0x100_0000_0000) == false && VPUPageTableEntry.fits(0x1234) == false)
}

@Test func theTwoLevelsSplitTheAddressTenTenTwelve() throws {
  var t = try VPUPageTable(memory: TableHeap())
  try t.map(virtual: 0x1007_9000, physical: 0xA000, attribute: .sharedCoherent, access: .readWrite)
  try t.map(virtual: 0x1007_A000, physical: 0xB000, attribute: .sharedCoherent, access: .readWrite)
  try t.map(virtual: 0x0100_1000, physical: 0xC000, attribute: .privateMemory, access: .executable)
  #expect(t.tableCount == 3 && t.mappedPages == 3)  // the root and two level-2 tables
  #expect(t.entry(virtual: 0x1007_9000) == VPUPageTableEntry.make(physical: 0xA000, attribute: .sharedCoherent, access: .readWrite))
  #expect(t.entry(virtual: 0x1007_B000) == nil && t.entry(virtual: 0x4000_0000) == nil)
  #expect(throws: VPUMapError.alreadyMapped(0x1007_9000)) {
    try t.map(virtual: 0x1007_9000, physical: 0xD000, attribute: .privateMemory, access: .none)
  }
  #expect(throws: VPUMapError.unaligned(0x1007_9010)) {
    try t.map(virtual: 0x1007_9010, physical: 0xD000, attribute: .privateMemory, access: .none)
  }
  #expect(throws: VPUMapError.physicalTooWide(0x100_0000_0000)) {
    try t.map(virtual: 0x2000_0000, physical: 0x100_0000_0000, attribute: .privateMemory, access: .none)
  }
  #expect(t.unmap(virtual: 0x1007_9000) && !t.unmap(virtual: 0x1007_9000) && t.mappedPages == 2)
}

@Test func theLevelOneEntryLinksATableReadOnlyPrivate() throws {
  var t = try VPUPageTable(memory: TableHeap())
  try t.map(virtual: 0x0040_0000, physical: 0xA000, attribute: .privateMemory, access: .readWrite)
  let root = unsafe UnsafeMutablePointer<UInt32>(bitPattern: t.rootAddress)!
  let link = unsafe root[1]
  #expect(link >> 30 == 0 && link & 3 == 1)
  #expect(VPUPageTableEntry.physical(link) == 0x4000_1000)  // the second table the heap made
}

@Test func theAddressMapFollowsTheProtocol() {
  #expect(VPUAddressMap.instanceBase(0, protocolMajor: 3) == 0)
  #expect(VPUAddressMap.instanceBase(2, protocolMajor: 3) == 0x0200_0000)
  #expect(VPUAddressMap.instanceBase(1, protocolMajor: 2) == 0x8000_0000)
  #expect(VPUAddressMap.instanceBase(3, protocolMajor: 2) == 0xA000_0000)
  #expect(VPUAddressMap.region(1, protocolMajor: 3)?.start == 0x7000_0000)
  #expect(VPUAddressMap.region(0, protocolMajor: 2)?.end == 0x4FFF_FFFF)
  #expect(VPUAddressMap.region(2, protocolMajor: 3) == nil)
  #expect(VPUAddressMap.communicationPages.count == 7 && VPUAddressMap.communicationPages.last == VPUAddressMap.rpc)
}

@Test func aSessionMapsAnInstanceForEveryCoreUpToTheHighest() throws {
  let image = try VPUFirmwareImage.parse(sampleImage())
  let sizes = VPUSessionSizes(image: image, coreMask: 0xA)  // cores 1 and 3: instances 0 to 3, 0 included
  #expect(sizes.instances == [0, 1, 2, 3])
  #expect(VPUSessionSizes(image: image, coreMask: 0x1).instances == [0])
  #expect(VPUSessionSizes(image: image, coreMask: 0x2).instances == [0, 1])
  var t = try VPUPageTable(memory: TableHeap())
  let memory = VPUSessionMemory(
    text: 0x10_0000, privateBSS: [0x20_0000, 0x30_0000, 0x40_0000, 0x50_0000], shared: 0x60_0000, communication: 0x70_0000,
    print: 0x80_0000, zeroPage: 0x1000)
  try VPUSessionMap.map(into: &t, image: image, sizes: sizes, memory: memory, firstPage: false)
  let perInstance = sizes.textPages + sizes.sharedPages + sizes.privatePages
  #expect(t.mappedPages == 4 * perInstance + 7 + 128)
  // Text at +0x1000 of each instance, executable; the same frames in all of them.
  let text0 = t.entry(virtual: 0x1000)!
  let text3 = t.entry(virtual: 0x0300_1000)!
  #expect(text0 == text3 && text0 & 3 == 2 && VPUPageTableEntry.physical(text0) == 0x10_0000)
  #expect(t.entry(virtual: 0) == nil)  // page 0 isn't mapped unless asked
  // Private BSS pages are each instance's own; the shared window the same everywhere.
  let b0 = t.entry(virtual: 0x64000)!
  let b1 = t.entry(virtual: 0x0100_0000 + 0x64000)!
  #expect(VPUPageTableEntry.physical(b0) == 0x20_0000 && VPUPageTableEntry.physical(b1) == 0x30_0000)
  #expect(t.entry(virtual: 0x7F000) == t.entry(virtual: 0x0100_0000 + 0x7F000))
  // The communication pages are shared coherent, the print buffer shared read-write.
  #expect(t.entry(virtual: VPUAddressMap.rpc)! >> 30 == 1 && t.entry(virtual: VPUAddressMap.printBuffer)! >> 30 == 3)
  #expect(t.entry(virtual: VPUAddressMap.printBuffer + 0x7F000) != nil && t.entry(virtual: VPUAddressMap.printBuffer + 0x80000) == nil)
  // With the first page asked for, each instance's page 0 is zeroes, read-write.
  var u = try VPUPageTable(memory: TableHeap())
  try VPUSessionMap.map(into: &u, image: image, sizes: sizes, memory: memory, firstPage: true)
  #expect(u.mappedPages == t.mappedPages + 4 && u.entry(virtual: 0x0200_0000)! & 3 == 3)
}

@Test func aRegionHandsOutAlignedRangesNextFitAndWraps() {
  var r = VPUVARegion(start: 0x7000_0000, end: 0x7000_FFFF)  // 16 pages
  let a = r.allocate(length: 0x3000)!
  let b = r.allocate(length: 0x1)!
  #expect(a == 0x7000_0000 && b == 0x7000_3000)
  let c = r.allocate(length: 0x4000, alignment: 0x8000)!
  #expect(c == 0x7000_8000)
  #expect(r.allocate(length: 0x8000) == nil)  // 0x4000 left at the end, 0x3000 free at the start but not 8 pages
  #expect(r.free(a) == 0x3000 && r.free(a) == nil)
  let d = r.allocate(length: 0x3000)!  // the cursor is at the end: wraps to the start
  #expect(d == 0x7000_0000 || d == 0x7000_C000)
  r.rewind()
  #expect(r.cursor == 0x7000_0000)
}

// MARK: - Queues

func channel(checksums: Bool = false) -> (VPUChannel<PageModel, PageModel>, PageModel, PageModel) {
  let host = PageModel()
  let fw = PageModel()
  return (VPUChannel(host: host, firmware: fw, checksums: checksums), host, fw)
}

/// What the firmware writes: a message into its page, advancing its write index.
func firmwareSends(_ fw: PageModel, _ code: UInt16, _ payload: [UInt8], at index: inout Int) {
  var words: [UInt32] = [UInt32(code) | UInt32(payload.count) << 16]
  var i = 0
  while i < payload.count {
    var w: UInt32 = 0
    for j in 0..<4 where i + j < payload.count { w |= UInt32(payload[i + j]) << UInt32(8 * j) }
    words.append(w)
    i += 4
  }
  for w in words {
    fw.words[4 + index] = w
    index = (index + 1) % 1020
  }
  fw.words[0] = fw.words[0] & 0xFFFF_0000 | UInt32(index)
}

@Test func aMessageIsAHeaderAndItsPayloadInWholeWords() {
  var (c, host, _) = channel()
  do { let sent = c.send(VPUMessages.go); #expect(sent) }
  #expect(host.words[4] == 1001 && host.words[0] == 1 << 16)  // in_wpos 1 in the high half
  do { let sent = c.send(VPUMessages.setOption(42, 0)); #expect(sent) }
  #expect(host.words[5] == 1010 | 8 << 16 && host.words[6] == 42 && host.words[7] == 0)
  #expect(host.words[0] >> 16 == 4)
  // 5 payload bytes take 2 words.
  #expect(VPUQueue.words(payload: 5) == 3 && VPUQueue.words(payload: 0) == 1)
}

@Test func theRingWrapsAtTenTwenty() {
  var (c, host, fw) = channel()
  // The firmware has read everything so far: its in_rpos follows the host's index.
  var sent = 0
  while sent < 340 {
    do { let sent = c.send(VPUMessages.setOption(1, 2)); #expect(sent) }  // 3 words each
    fw.words[0] = fw.words[0] & 0xFFFF | UInt32(c.writeIndex) << 16
    sent += 1
  }
  #expect(c.writeIndex == (340 * 3) % 1020)  // wrapped exactly once
  #expect(host.words[4 + 0] == 1010 | 8 << 16)
}

@Test func aFullRingRefusesAndKeepsAWordFree() {
  var (c, _, _) = channel()
  var n = 0
  while c.send(VPUMessages.setOption(1, 2)) { n += 1 }  // the firmware reads nothing
  #expect(n == (1020 - 1) / 3)
  #expect(c.pending == n * 3)
}

@Test func theHostReadsWhatTheFirmwareWrote() {
  var (c, host, fw) = channel()
  var at = 0
  firmwareSends(fw, 2001, [3, 0, 0, 0], at: &at)
  firmwareSends(fw, 2009, [], at: &at)
  firmwareSends(fw, 2010, [1, 0, 0, 0] + Array("out of memory".utf8), at: &at)
  let a = c.receive()!
  #expect(a.code == 2001 && a.u32(0) == 3)
  let r = c.receive(); #expect(r?.code == 2009)
  let e = c.receive()!
  #expect(e.code == 2010 && VPUMessages.describe(e) == "ERROR 1 out of memory")
  let none = c.receive(); #expect(none == nil)
  // The host's read index is published in its page's first word, low half.
  #expect(host.words[0] & 0xFFFF == UInt32(c.readIndex) && c.readIndex == at)
}

@Test func whatDoesNotReadAsAMessageIsLeftToBeReadAgain() {
  var (c, _, fw) = channel()
  var at = 0
  // The index moved, the words not yet there to be seen: zeroes, a code the firmware never sends.
  fw.words[0] = fw.words[0] & 0xFFFF_0000 | 1
  let early = c.receive(); #expect(early == nil && c.unready == 1 && c.readIndex == 0)
  firmwareSends(fw, 2009, [], at: &at)
  let then = c.receive(); #expect(then?.code == 2009 && c.readIndex == 1)
  // A header whose size is past what is written waits for the rest.
  fw.words[4 + at] = 2013 | 400 << 16
  fw.words[0] = fw.words[0] & 0xFFFF_0000 | UInt32(at + 1)
  let short = c.receive(); #expect(short == nil && c.unready == 2 && c.readIndex == at)
}

@Test func aMessageThatWrapsIsReadWhole() {
  var (c, _, fw) = channel()
  var at = 0
  // 339 messages of 3 words bring both indices to 1017.
  for _ in 0..<339 {
    firmwareSends(fw, 2003, [1, 0, 0, 0, 2, 0, 0, 0], at: &at)
    let r = c.receive(); #expect(r?.code == 2003)
  }
  #expect(c.readIndex == 1017)
  // Four words from 1017: the last two are at 0 and 1... one at 1019, one at 0.
  firmwareSends(fw, 2002, [1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0], at: &at)
  #expect(at == 1)
  let m = c.receive()!
  #expect(m.code == 2002 && m.u32(0) == 1 && m.u32(4) == 2 && m.u32(8) == 3 && c.readIndex == 1)
}

@Test func checksumModeAddsTheRunningSumAfterTheHeader() {
  var (c, host, _) = channel(checksums: true)
  do { let sent = c.send(VPUMessages.go); #expect(sent) }
  // Header word, then the sum of the header words so far, then (no payload).
  let header: UInt32 = 1001
  #expect(host.words[4] == header && host.words[5] == header)
  #expect(host.words[0] >> 16 == 2)  // the header's size doesn't count the extra word, the index does
  do { let sent = c.send(VPUMessages.ping); #expect(sent) }
  #expect(host.words[6] == 1006 && host.words[7] == header &+ 1006)
  // The reserved words shift: oldest out.
  #expect(host.words[1] == 0 && host.words[2] == header && host.words[3] == header &+ 1006)
}

@Test func theFirmwareSendingChecksumsIsSeenInItsReservedWords() {
  let (c, _, fw) = channel()
  #expect(c.firmwareSendsChecksums == false)
  fw.words[2] = 7
  #expect(c.firmwareSendsChecksums)
}

// MARK: - Messages and the boot handshake

@Test func theBootMessagesGoInTheSpecsOrder() {
  let m = VPUBoot.initialMessages(cores: 3, frames: 1)
  #expect(m.map { $0.code } == [1013, 1010, 1009, 1001, 1006])
  #expect(m[0].payload == [5, 0, 0, 0])
  #expect(m[1].payload == [42, 0, 0, 0, 0, 0, 0, 0])
  #expect(m[2].payload == [3, 0, 1, 0, 0, 0, 0, 0])
}

@Test func theSessionHasBootedWhenItRanAndAnsweredAPing() {
  var b = VPUBoot(protocolMajor: 3, protocolMinor: 5)
  #expect(!b.booted)
  _ = b.take(VPUMessage(code: 2001, payload: [0, 0, 0, 0]))
  #expect(b.core == 0 && !b.booted)
  _ = b.take(VPUMessage(code: 2011, payload: [2, 0, 0, 0]))
  _ = b.take(VPUMessage(code: 2019))
  #expect(!b.booted)
  _ = b.take(VPUMessage(code: 2009))
  #expect(b.booted)
  // A stopped state change isn't running; an error ends it.
  var c = VPUBoot(protocolMajor: 3, protocolMinor: 5)
  _ = c.take(VPUMessage(code: 2011, payload: [0, 0, 0, 0]))
  #expect(!c.running)
  _ = c.take(VPUMessage(code: 2010, payload: [2, 0, 0, 0] + Array("no memory".utf8)))
  #expect(c.errorText == "no memory" && !c.booted)
}

@Test func idleIsAnsweredFromProtocolsThatNeedIt() {
  var new = VPUBoot(protocolMajor: 3, protocolMinor: 1)
  let r = new.take(VPUMessage(code: 2013)); #expect(r?.code == 1012)
  var old = VPUBoot(protocolMajor: 3, protocolMinor: 0)
  let none = old.take(VPUMessage(code: 2013)); #expect(none == nil)
  #expect(VPUBoot(protocolMajor: 2, protocolMinor: 4).acknowledgesIdle && !VPUBoot(protocolMajor: 2, protocolMinor: 3).acknowledgesIdle)
}

// MARK: - RPC and the print buffer

@Test func anAllocationRequestIsReadFromTheRPCPage() {
  let page = PageModel()
  #expect(VPURPC.read(page) == nil)
  page.words[0] = 1
  page.words[1] = 2
  page.words[2] = 10
  page.words[3] = 0x10000  // size
  page.words[4] = 0x40000  // maximum size
  page.words[5] = 1 | 14 << 8  // region 1, log2 alignment 14
  let r = VPURPC.read(page)!
  #expect(r.call == .allocate && r.size == 0x10000 && r.maximumSize == 0x40000 && r.region == 1 && r.alignment == 0x4000)
  VPURPC.reply(page, value: 0x7000_0000)
  #expect(page.words[3] == 0x7000_0000 && page.words[2] == 4 && page.words[0] == 2)
  #expect(VPURPC.read(page) == nil)  // replied, not pending
}

@Test func anAlignmentBelowAPageIsAPage() {
  let page = PageModel()
  page.words[0] = 1
  page.words[1] = 2
  page.words[2] = 10
  page.words[5] = 0x0000_0003
  #expect(VPURPC.read(page)!.alignment == 4096)
}

@Test func aPrintRequestIsItsText() {
  let page = PageModel()
  page.words[0] = 1
  page.words[1] = 1
  page.words[2] = 6
  page.words[3] = 0x6C6C_6568  // "hell"
  page.words[4] = 0x0000_006F  // "o\0"
  #expect(VPURPC.read(page)!.text == "hello")
  VPURPC.reply(page, value: nil)
  #expect(page.words[2] == 0 && page.words[0] == 2)
}

@Test func anUnknownCallIsReportedNotRead() {
  let page = PageModel()
  page.words[0] = 1
  page.words[1] = 9
  #expect(VPURPC.read(page) == nil && VPURPC.unknownPending(page) == 9)
}

@Test func thePrintBufferIsReadFromItsReadCount() {
  // A real buffer is 512 KiB; a page's worth holds a few entries.
  let page = PageModel()
  page.words[16] = VPUPrintBuffer.magic  // offset 64
  page.words[18] = 2  // write count at 72
  let a = Array("boot".utf8)
  for (i, b) in a.enumerated() { page.words[32 + i / 4] |= UInt32(b) << UInt32(8 * (i % 4)) }  // entry 0 at 128
  let b = Array("ready".utf8)
  for (i, c) in b.enumerated() { page.words[64 + i / 4] |= UInt32(c) << UInt32(8 * (i % 4)) }  // entry 1 at 256
  let (lines, read) = VPUPrintBuffer.drain(page)
  #expect(lines == ["boot", "ready"] && read == 2)
  // Without the magic, nothing is read.
  page.words[16] = 0
  #expect(VPUPrintBuffer.drain(page).lines.isEmpty)
}

// MARK: - LSIDs

@Test func attachingASessionFollowsTheSequence() throws {
  let engine = RegisterModel()
  engine.reads[LSIDRegister.base(1) + LSIDRegister.terminate] = { _ in 0 }  // the termination ends at once
  let c = VPULSIDController(engine: engine, clock: StepClock())
  try c.attach(lsid: 1, coreMask: 0xF, cores: 4, mmuControl: 0xABCD_0003)
  let base = LSIDRegister.base(1)
  let order = engine.stores.map { $0.offset - base }
  #expect(order.first == LSIDRegister.allocation && engine.stores.first?.value == 1)
  #expect(order[1] == LSIDRegister.terminate)
  #expect(order.last == LSIDRegister.schedule && engine.stores.last?.value == 1)
  func value(_ o: Int) -> UInt32? { engine.stores.last(where: { $0.offset == base + o })?.value }
  #expect(value(LSIDRegister.control) == 0x4F0 && value(LSIDRegister.mmuControl) == 0xABCD_0003)
  #expect(value(LSIDRegister.busAttribute + 4) == 0x22 && value(LSIDRegister.engineInterrupt) == 0)
  // The table is written before the cache flush, and every store before the barrier that precedes SCHED.
  let mmu = order.firstIndex(of: LSIDRegister.mmuControl)!
  #expect(mmu < order.firstIndex(of: LSIDRegister.flushAll)!)
  #expect(engine.barriers == 1)
}

@Test func anAllocatedSlotIsNotAttached() {
  let engine = RegisterModel()
  engine.values[LSIDRegister.base(2) + LSIDRegister.allocation] = 1
  let c = VPULSIDController(engine: engine, clock: StepClock())
  #expect(throws: VPULSIDError.inUse(lsid: 2, allocation: 1)) { try c.attach(lsid: 2, coreMask: 1, cores: 1, mmuControl: 0) }
  #expect(engine.stores.isEmpty)
}

@Test func aTerminationThatNeverEndsTimesOut() {
  let engine = RegisterModel()
  engine.reads[LSIDRegister.base(0) + LSIDRegister.terminate] = { _ in 1 }
  let c = VPULSIDController(engine: engine, clock: StepClock())
  #expect(throws: VPULSIDError.terminateTimedOut(lsid: 0)) { try c.attach(lsid: 0, coreMask: 1, cores: 1, mmuControl: 0) }
}

@Test func theQueueChangesWithTheSchedulerOff() throws {
  let engine = RegisterModel()
  engine.values[VPURegister.jobQueue] = VPUJobQueue.empty
  let c = VPULSIDController(engine: engine, clock: StepClock())
  try c.enqueue(lsid: 0, cores: 3)
  #expect(engine.stores.map { $0.offset } == [VPURegister.enable, VPURegister.jobQueue, VPURegister.enable])
  #expect(engine.stores.map { $0.value } == [0, 0x0F0F_0F20, 1])
  c.dequeue(lsid: 0)
  #expect(engine.values[VPURegister.jobQueue] == VPUJobQueue.empty && engine.values[VPURegister.enable] == 1)
}

@Test func detachingSavesTheWordsAReattachNeeds() {
  let engine = RegisterModel()
  let base = LSIDRegister.base(3)
  engine.values[base + LSIDRegister.allocation] = 1
  engine.values[base + LSIDRegister.control] = 0x4F0
  engine.values[base + LSIDRegister.mmuControl] = 0x77
  engine.values[base + LSIDRegister.hostDoorbell] = 1
  let c = VPULSIDController(engine: engine, clock: StepClock())
  let saved = c.detach(lsid: 3)
  #expect(saved == VPUSavedLSID(control: 0x4F0, mmuControl: 0x77, doorbell: 1, nonProtected: 0))
  #expect(engine.stores.map { $0.offset - base } == [LSIDRegister.schedule, LSIDRegister.allocation])
  #expect(c.detach(lsid: 3) == nil)
}

// MARK: - The decoder's conversation

final class LinkModel {
  var link: VPUDecoderLink<PageModel>
  let messageHost: PageModel, messageFirmware: PageModel
  let inputHost: PageModel, inputFirmware: PageModel
  let outputHost: PageModel, outputFirmware: PageModel
  var messageIndex = 0, inputIndex = 0, outputIndex = 0

  init(major: Int = 3, minor: Int = 5) {
    messageHost = PageModel()
    messageFirmware = PageModel()
    inputHost = PageModel()
    inputFirmware = PageModel()
    outputHost = PageModel()
    outputFirmware = PageModel()
    link = VPUDecoderLink(
      messages: VPUChannel(host: messageHost, firmware: messageFirmware),
      inputs: VPUChannel(host: inputHost, firmware: inputFirmware),
      outputs: VPUChannel(host: outputHost, firmware: outputFirmware), protocolMajor: major, protocolMinor: minor, cores: 4)
  }

  func say(_ code: UInt16, _ payload: [UInt8] = []) { firmwareSends(messageFirmware, code, payload, at: &messageIndex) }
  func returnInput(_ d: VPUBitstreamDescriptor) {
    firmwareSends(inputFirmware, VPUBuffers.bitstreamCode, VPUBuffers.bitstream(d).payload, at: &inputIndex)
    say(2005)
  }
  func returnFrame(_ payload: [UInt8]) {
    firmwareSends(outputFirmware, VPUBuffers.frameCode, payload, at: &outputIndex)
    say(2006)
  }
}

func le16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(8 * $0)) } }

/// A returned frame descriptor's bytes: a picture of `w` by `h` in the planes given.
func returnedFrame(handle: UInt64, tag: UInt64, flags: UInt32, w: Int, h: Int, planes: [UInt32], strides: [UInt32]) -> [UInt8] {
  var b = [UInt8](repeating: 0, count: 72)
  VPUBuffers.put64(&b, 0, handle)
  VPUBuffers.put64(&b, 8, tag)
  VPUBuffers.put32(&b, 16, flags)
  VPUBuffers.put16(&b, 20, UInt16(h))
  VPUBuffers.put16(&b, 22, UInt16(w))
  VPUBuffers.put16(&b, 24, VPUBuffers.formatNV12)
  for i in 0..<3 {
    VPUBuffers.put32(&b, 28 + 4 * i, planes[i])
    VPUBuffers.put32(&b, 52 + 4 * i, strides[i])
  }
  return b
}

@Test func aBitstreamDescriptorIsFortyBytesInTheSpecsOrder() {
  let m = VPUBuffers.bitstream(
    VPUBitstreamDescriptor(
      handle: 0x0102_0304_0506_0708, tag: 0x1112_1314_1516_1718, flags: 0x10 | 0x10_0000, allocated: 0x1000, offset: 0, length: 0x234,
      address: 0x2000_1000))
  #expect(m.code == 3002 && m.payload.count == 40)
  #expect(Array(m.payload[0..<8]) == [8, 7, 6, 5, 4, 3, 2, 1])
  #expect(Array(m.payload[8..<16]) == [0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11])
  #expect(Array(m.payload[16..<20]) == le32(0x10_0010))
  #expect(Array(m.payload[20..<24]) == le32(0x1000))
  #expect(Array(m.payload[24..<28]) == le32(0))
  #expect(Array(m.payload[28..<32]) == le32(0x234))
  #expect(Array(m.payload[32..<36]) == le32(0x2000_1000))
  #expect(VPUBuffers.parseBitstream(m)?.length == 0x234)
  #expect(VPUBuffers.parseBitstream(m)?.address == 0x2000_1000)
}

@Test func anEmptyFrameIsSeventyTwoBytesPlanarWithItsStridesAndCapacity() {
  let m = VPUBuffers.emptyFrame(
    handle: 5, format: VPUBuffers.formatNV12, planes: [0x7000_0000, 0x7000_5A00, 0], strides: [160, 160, 0], maxWidth: 160,
    maxHeight: 144)
  #expect(m.code == 3001 && m.payload.count == 72)
  #expect(Array(m.payload[0..<8]) == [5, 0, 0, 0, 0, 0, 0, 0])
  #expect(Array(m.payload[24..<26]) == [0x01, 0x02])
  #expect(Array(m.payload[28..<32]) == le32(0x7000_0000))
  #expect(Array(m.payload[32..<36]) == le32(0x7000_5A00))
  #expect(Array(m.payload[36..<40]) == le32(0))
  #expect(Array(m.payload[52..<56]) == le32(160))
  #expect(Array(m.payload[56..<60]) == le32(160))
  #expect(Array(m.payload[64..<66]) == le16(160) && Array(m.payload[66..<68]) == le16(144))
  // The planes' VAs are where a returned frame's are read from.
  let f = VPUBuffers.parseFrame(m)
  #expect(f?.planes == [0x7000_0000, 0x7000_5A00, 0] && f?.strides == [160, 160, 0] && f?.hasPicture == false)
}

@Test func aReturnedFrameHasAPictureOnlyWithAPresentFlagAndASize() {
  let planes: [UInt32] = [0x7000_0000, 0x7000_5A00, 0], strides: [UInt32] = [160, 160, 0]
  func parsed(_ flags: UInt32, w: Int = 160, h: Int = 144) -> VPUFrameDescriptor? {
    VPUBuffers.parseFrame(
      VPUMessage(code: 3001, payload: returnedFrame(handle: 3, tag: 9, flags: flags, w: w, h: h, planes: planes, strides: strides)))
  }
  #expect(parsed(0x4)?.hasPicture == true)
  #expect(parsed(0x8)?.hasPicture == true)
  #expect(parsed(0)?.hasPicture == false)
  #expect(parsed(0x4, w: 0)?.hasPicture == false)
  #expect(parsed(0x4 | 0x1_0000)?.endOfStream == true)
  #expect(parsed(0x1000)?.rejected == true && parsed(0x2000 | 0x4)?.corrupt == true)
  #expect(parsed(0x4)?.tag == 9 && parsed(0x4)?.handle == 3 && parsed(0x4)?.visibleWidth == 160)
  #expect(VPUBuffers.parseFrame(VPUMessage(code: 3001, payload: [0, 0])) == nil)
}

@Test func aDecoderSessionStartsWithItsOptionsBetweenTheJobAndGo() {
  let plain = VPUDecoderOptions().startMessages(cores: 4, frames: 0)
  #expect(plain.map { $0.code } == [1013, 1010, 1009, 1010, 1001, 1006])
  #expect(plain[3].payload == [1, 0, 0, 0, 1, 0, 0, 0])  // option 1, start codes
  let both = VPUDecoderOptions(nalFormat: 4, frameReorder: false).startMessages(cores: 2, frames: 1)
  #expect(both.map { $0.code } == [1013, 1010, 1009, 1010, 1010, 1001, 1006])
  #expect(both[3].payload == [8, 0, 0, 0, 0, 0, 0, 0])  // option 8, no reordering
  #expect(both[4].payload == [1, 0, 0, 0, 4, 0, 0, 0])
  #expect(both[2].payload == [2, 0, 1, 0, 0, 0, 0, 0])
  let vp9 = VPUDecoderOptions(nalFormat: nil).startMessages(cores: 4, frames: 0)
  #expect(vp9.map { $0.code } == [1013, 1010, 1009, 1001, 1006])  // no option 1
}

@Test func theAllocationAndTheSequenceTogetherAreTheDecodersSequence() {
  let m = LinkModel()
  m.say(2014, le16(160) + le16(144) + le32(0x1000) + [UInt8](repeating: 0, count: 24))
  m.say(2015, [0, 1, 8, 8, 6, 0, 0, 0])
  let (events, spoke) = m.link.receive()
  #expect(!spoke)
  #expect(events.count == 1)
  guard case .sequence(let s) = events[0] else {
    Issue.record("not a sequence")
    return
  }
  #expect(s.allocation.planarWidth == 160 && s.allocation.planarHeight == 144 && s.isEightBit420)
  #expect(s.buffers == 6 && s.stride == 160 && s.chromaOffset == 160 * 144 && s.frameBytes == 160 * 144 * 3 / 2)
  #expect(VPUSequence(allocation: s.allocation, planarBuffers: 2).buffers == 4)  // at least 4 (04 section 4.3)
  #expect(!VPUSequence(allocation: s.allocation, chroma: 2).isEightBit420)
  #expect(!VPUSequence(allocation: s.allocation, lumaDepth: 10, chromaDepth: 10).isEightBit420)
}

@Test func aSequenceWithNoAllocationBeforeItIsNotReported() {
  let m = LinkModel()
  m.say(2015, [0, 1, 8, 8, 6, 0, 0, 0])
  #expect(m.link.receive().events.isEmpty)
  #expect(m.link.seen.last?.hasPrefix("SEQUENCE_PARAMETERS without") == true)
}

@Test func anInputMessageReadsOneDescriptorOfTheInputReturnRing() {
  let m = LinkModel()
  m.returnInput(VPUBitstreamDescriptor(handle: 2, tag: 7, flags: 0x1, allocated: 4096, offset: 0, length: 0, address: 0x2000_0000))
  m.returnInput(VPUBitstreamDescriptor(handle: 1, tag: 6, flags: 0, allocated: 4096, offset: 0, length: 900, address: 0x2000_2000))
  let events = m.link.receive().events
  #expect(events.count == 2)
  if case .input(let a) = events[0] { #expect(a.handle == 2 && a.tag == 7 && a.flags == 1) } else { Issue.record("first") }
  if case .input(let b) = events[1] { #expect(b.handle == 1 && b.length == 900) } else { Issue.record("second") }
}

@Test func anOutputMessageReadsOneFrameDescriptorOfTheOutputReturnRing() {
  let m = LinkModel()
  m.returnFrame(returnedFrame(handle: 4, tag: 3, flags: 0x4 | 0x1_0000, w: 160, h: 144, planes: [0x7000_0000, 0x7000_5A00, 0], strides: [160, 160, 0]))
  let events = m.link.receive().events
  #expect(events.count == 1)
  if case .frame(let f) = events[0] {
    #expect(f.hasPicture && f.endOfStream && f.handle == 4 && f.tag == 3 && f.planes[1] == 0x7000_5A00)
  } else {
    Issue.record("not a frame")
  }
}

@Test func theSecondIdleInARowIsAnsweredWithAnAcknowledgeAndASwitch() {
  let m = LinkModel(major: 3, minor: 5)
  m.say(2013)
  var (events, spoke) = m.link.receive()
  #expect(events.isEmpty && spoke && m.link.idles == 1 && !m.link.switchSent)
  m.say(2013)
  (events, spoke) = m.link.receive()
  #expect(spoke && m.link.idles == 2 && m.link.switchSent)
  // The host page holds an IDLE_ACK, an IDLE_ACK and a SWITCH, a word each (no payload).
  #expect(m.messageHost.words[4] & 0xFFFF == 1012)
  #expect(m.messageHost.words[5] & 0xFFFF == 1012)
  #expect(m.messageHost.words[6] & 0xFFFF == 1005)
  // A third idle before SWITCHED_OUT doesn't send another switch; the switch-out clears it.
  m.say(2013)
  _ = m.link.receive()
  #expect(m.messageHost.words[7] & 0xFFFF == 1012)
  #expect(m.messageHost.words[8] == 0)
  m.say(2002, le32(1000) + le32(0) + le32(0))
  #expect(m.link.receive().events == [.switchedOut])
  #expect(!m.link.switchSent)
}

@Test func anOtherMessageBetweenIdlesStartsTheirCountOver() {
  let m = LinkModel()
  m.say(2013)
  m.say(2009)
  m.say(2013)
  let (events, _) = m.link.receive()
  #expect(events == [.ponged])
  #expect(m.link.idles == 1 && !m.link.switchSent)
}

@Test func anOldProtocolIsNotAnsweredWithAnAcknowledge() {
  let m = LinkModel(major: 3, minor: 0)
  m.say(2013)
  let (_, spoke) = m.link.receive()
  #expect(!spoke)
}

@Test func theFlushesAndTheFirmwaresErrorsAreEvents() {
  let m = LinkModel()
  m.say(2007)
  m.say(2008)
  m.say(2010, le32(2) + Array("out of memory".utf8) + [0])
  m.say(2016, le32(2) + Array("not supported".utf8) + [0])
  m.say(2016, le32(3) + [0, 0, 0, 0])
  m.say(2004, [1, 0, 0, 0])
  m.say(2001, le32(1000))
  m.say(2011, le32(2))
  let events = m.link.receive().events
  #expect(
    events == [
      .inputFlushed, .outputFlushed, .error(code: 2, text: "out of memory"), .streamEvent(code: 2, text: "not supported"),
      .jobDequeued, .switchedIn, .running(true),
    ])
}

/// `JOB_DEQUEUED` is answered with a new `JOB` on the message ring, and the answer owes the doorbell (03 sections 3.3.3
/// and 3.7.3): a firmware still on its cores reads nothing it isn't told of.
@Test func aDequeuedJobIsReplacedAndTheDoorbellOwed() {
  let m = LinkModel()
  m.say(2004, [1, 0, 0, 0])
  let (events, spoke) = m.link.receive()
  #expect(events == [.jobDequeued] && spoke)
  #expect(m.messageHost.load32(0x10) == 1009 | 8 << 16 && m.messageHost.load32(0x14) == 4 && m.messageHost.load32(0x18) == 0)
  #expect(m.link.messages.pending == 3)
}

@Test func theFirmwaresSumsHoldBackWhatIsNotYetThere() {
  var (c, _, fw) = channel()
  c.verifies = true
  var at = 0
  // One message of two words, the firmware's sum of them in its third reserved word.
  firmwareSends(fw, 2001, [3, 0, 0, 0], at: &at)
  let first = fw.words[4] &+ fw.words[5]
  fw.words[3] = first &+ 1  // a sum that doesn't fit: the words aren't all to be seen yet
  let early = c.receive(); #expect(early == nil && c.unready == 1 && c.readIndex == 0)
  fw.words[3] = first
  let a = c.receive(); #expect(a?.code == 2001 && c.readIndex == 2)
  // The sum runs on over what was consumed.
  firmwareSends(fw, 2009, [], at: &at)
  fw.words[3] = first &+ fw.words[6]
  let b = c.receive(); #expect(b?.code == 2009 && c.unready == 1)
}

@Test func aDescriptorThatFollowsItsNoticeIsTakenLater() {
  let m = LinkModel()
  m.say(2006)  // OUTPUT, nothing on the return ring yet
  let early = m.link.receive()
  #expect(early.events.isEmpty && m.link.owedOutputs == 1)
  firmwareSends(m.outputFirmware, VPUBuffers.frameCode, VPUBuffers.emptyFrame(
    handle: 3, format: VPUBuffers.formatNV12, planes: [0x2000, 0x3000, 0], strides: [160, 160, 0], maxWidth: 160, maxHeight: 144).payload,
    at: &m.outputIndex)
  let then = m.link.receive()
  #expect(then.events.count == 1 && m.link.owedOutputs == 0)
}

@Test func silenceIsNudgedLongerEachTimeAndGivenUp() {
  var s = VPUSilence()
  let ms: Int64 = 1_000_000
  #expect(s.due(at: 500 * ms) == .wait)  // not started
  s.start(at: 0)
  #expect(s.due(at: 99 * ms) == .wait)
  #expect(s.due(at: 100 * ms) == .nudge && s.count == 1)
  s.heard(at: 150 * ms)  // the count stands; the wait is 100 ms times it
  #expect(s.due(at: 249 * ms) == .wait && s.due(at: 250 * ms) == .nudge && s.count == 2)
  var now = 250 * ms
  for k in 3...15 {
    now += Int64(k - 1) * 100 * ms
    #expect(s.due(at: now) == .nudge && s.count == k)
  }
  #expect(s.due(at: now + 1500 * ms) == .giveUp)
  #expect(s.due(at: now + 100_000 * ms) == .wait)
  // Off the cores, it stops; the next switch-in counts afresh.
  s.start(at: 0)
  #expect(s.count == 0)
  s.stop()
  #expect(s.due(at: 1000 * ms) == .wait)
}

@Test func sumsThatNeverAgreeDoNotHoldAMessageForever() {
  var (c, _, fw) = channel()
  c.verifies = true
  var at = 0
  firmwareSends(fw, 2009, [], at: &at)
  fw.words[3] = 12345
  for _ in 0..<10 {
    let held = c.receive(); #expect(held == nil)
  }
  let taken = c.receive(); #expect(taken?.code == 2009 && c.mismatched == 1 && !c.verifies)
}
