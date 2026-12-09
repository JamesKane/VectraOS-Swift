// SPDX-License-Identifier: BSD-3-Clause

// The render pass recipe's streams decoded back and checked against valhall 01
// (the run instructions and their staging registers, 1.9.3 to 1.10) and 02 (the
// queue's initial state 2.2.3, the render-pass flow 2.6, the stream tail 2.9.1);
// the records it lays out read back from its memory image.

import MaliCore
import Testing

private struct Machine {
  var r = [UInt32](repeating: 0, count: 256)
  /// The words that are not register moves, in order, and the registers as each run issued.
  var others: [UInt64] = []
  var idvsRegisters: [UInt32]?
  var fragmentRegisters: [UInt32]?

  func pair(_ n: Int) -> UInt64 { UInt64(r[n]) | UInt64(r[n + 1]) << 32 }

  mutating func step(_ w: UInt64) {
    switch w >> 56 {
    case 1:
      let d = Int(w >> 48 & 0xFF)
      r[d] = UInt32(truncatingIfNeeded: w)
      r[d + 1] = UInt32(w >> 32 & 0xFFFF)
    case 2: r[Int(w >> 48 & 0xFF)] = UInt32(truncatingIfNeeded: w)
    case 12:
      idvsRegisters = r
      others.append(w)
    case 7:
      fragmentRegisters = r
      others.append(w)
    default: others.append(w)
    }
  }
  var opcodes: [UInt64] { others.map { $0 >> 56 } }
}

private let regs = CSRegisterMap(workRegisters: 128, unpreserved: 4)
private let sbs = CSScoreboards(count: 16)
private let base: UInt64 = 0x10_0000
private let colourAddress: UInt64 = 0x20_0000
private let heapContext: UInt64 = 0x30_0000
private let chunk: UInt64 = 0x40_0000
private let geometry: UInt64 = 0x50_0000

private func request(
  _ layout: RenderQueueLayout, initialise: Bool = true, format: ColourFormat = .rgba8, vertices: Int = 3
) -> RenderPassRequest {
  var v: [WindowVertex] = [WindowVertex(x: 8, y: 6), WindowVertex(x: 58, y: 20), WindowVertex(x: 20, y: 56)]
  while v.count < vertices { v.append(WindowVertex(x: 0, y: 0)) }
  return RenderPassRequest(
    width: 64, height: 64, format: format, colourAddress: colourAddress, vertices: v, colour: [1, 0.5, 0, 1],
    heapContext: heapContext, heapChunk: chunk, heapChunkBytes: 1 << 20, geometryBuffer: geometry, layout: layout,
    initialiseQueues: initialise)
}

private func pass(_ r: RenderPassRequest, capacity: Int = 16384) throws -> RenderPassImage {
  try RenderPass.build(at: base, capacity: capacity, request: r, registers: regs, scoreboards: sbs)
}

private func run(_ stream: CSStream) -> Machine {
  var m = Machine()
  for w in stream.words { m.step(w) }
  return m
}

// MARK: The single stream

@Test func theSingleStreamIsTheRenderPassFlowOfSection26() throws {
  let img = try pass(request(.singleQueue))
  #expect(img.streams.count == 1)
  let words = img.streams[0].words
  #expect(img.streams[0].address & 63 == 0 && img.streams[0].size == words.count * 8)
  // 2.2.3 step 2: the slot state, then 2.9.3: the resources the stream uses, once: fragment, tiler, IDVS.
  #expect(Array(words[0..<5]) == [
    CSInstruction.setState(.endpointSlot, immediate: 3), CSInstruction.setState(.waitMask, immediate: 0x0008),
    CSInstruction.setState(.otherSlot, immediate: 0), CSInstruction.setState(.deferredSlot, immediate: 1),
    CSInstruction.setState(.streamMask, immediate: 0xFFF0),
  ])
  #expect(words[5] == CSInstruction.requestResources(.fragment | .tiler | .idvs))
  let m = run(img.streams[0])
  // The instructions that are not register moves, in order (01 1.9 to 1.10 and 02 2.6.1):
  #expect(m.others.dropFirst(6).map { $0 } == [
    CSInstruction.heapSet(addressPair: 66),  // 2.2.3 step 3
    CSInstruction.setState(.endpointSlot, immediate: 3),
    CSInstruction.heapOperation(.vertexTilerStarted),  // 2.6.2: after the context is in memory
    CSInstruction.runIDVS2(),
    CSInstruction.finishTiling,
    CSInstruction.heapOperation(.vertexTilerCompleted, waitMask: 0x0008, signalSlot: 1),  // 2.6.3
    CSInstruction.wait(mask: 0x000A),  // the tiling's slot and the heap operation's
    CSInstruction.setState(.endpointSlot, immediate: 4),  // the fragment pass counts on the next rotating slot
    CSInstruction.runFragment(),
    CSInstruction.loadMultiple(base: 74, address: 72, mask: 0xF),  // 2.6.4 step 6: completed top and bottom
    CSInstruction.wait(mask: 0x0001),
    CSInstruction.finishFragment(firstChunkPair: 74, lastChunkPair: 76, incrementFragmentCompleted: true, waitMask: 0x0010,
                                 signalSlot: 5),
    // 2.9.1: every slot, the flush id's zero, FLUSH_CACHE2 clean on slot 0, wait for it.
    CSInstruction.wait(mask: 0xFFFF),
    CSInstruction.flushCache2(l2: .clean, lsc: .clean, other: .none, flushIDRegister: 66, signalSlot: 0),
    CSInstruction.wait(mask: 0x0001),
  ])
  // No register the kernel clobbers (124 to 127) is named by a move.
  for w in words where w >> 56 == 1 || w >> 56 == 2 { #expect(Int(w >> 48 & 0xFF) < 124) }
}

@Test func theDrawSetsEveryStagingRegisterOfSection193() throws {
  let img = try pass(request(.singleQueue))
  let m = run(img.streams[0])
  let r = try #require(m.idvsRegisters)
  func pair(_ n: Int) -> UInt64 { UInt64(r[n]) | UInt64(r[n + 1]) << 32 }
  #expect(pair(0) == 0 && pair(2) == 0)  // no resource tables
  #expect(pair(8) == img.draw.vertexFAU && img.draw.vertexFAU >> 56 == 1)  // one FAU word: the table's address
  #expect(pair(10) == 0)
  #expect(pair(16) == img.vertexSPD && pair(18) == img.fragmentSPD)
  #expect(pair(24) == img.localStorage && pair(26) == img.localStorage)
  #expect(r[32] == 0 && r[33] == 3 && r[34] == 1 && r[35] == 0 && r[36] == 0 && r[37] == 0)
  #expect(pair(40) == img.tilerContext)
  // The scissor and the viewport: the whole 64 x 64, the maximum inclusive; depth 0 to 1.
  #expect(r[42] == 0 && r[43] == 63 | 63 << 16 && r[44] == 0 && r[45] == 63 | 63 << 16)
  #expect(r[46] == 0 && r[47] == 0x3F80_0000)
  #expect(pair(48) == 0 && r[50] == 0 && r[51] == 0)  // no index buffer, no varyings
  #expect(pair(52) == img.depthStencil)
  #expect(pair(54) == img.blend | 1)
  #expect(r[56] == PrimitiveFlags().word && r[57] == DrawFlags0.colourOnly.word)
  #expect(r[58] == 0x0001_FFFF && r[59] == 1 << 12 | 1 << 24 | 1 << 25)
  #expect(r[60] == 0 && r[61] == 0 && pair(64) == 0)
}

@Test func theFragmentRunReadsTheTaggedPointerAndTheInclusiveBox() throws {
  let img = try pass(request(.singleQueue))
  let r = try #require(run(img.streams[0]).fragmentRegisters)
  // 8.1.3: the group's address with the tag 1 (no extension, one target); 8.11: (0, 0) to (63, 63), x low, y high.
  #expect(UInt64(r[40]) | UInt64(r[41]) << 32 == img.framebuffer | 1 && img.fragmentPointer == img.framebuffer | 1)
  #expect(r[42] == 0 && r[43] == 63 | 63 << 16)
}

@Test func theCompletedWordsAreLoadedFromByteFortyOfTheTilerContext() throws {
  let img = try pass(request(.singleQueue))
  var m = Machine()
  for w in img.streams[0].words {
    m.step(w)
    if w >> 56 == 20 { break }  // LOAD_MULTIPLE
  }
  #expect(m.pair(72) == img.tilerContext + 40)
  #expect(m.pair(66) == heapContext)
}

@Test func laterPassesLeaveOutTheQueueSetup() throws {
  let img = try pass(request(.singleQueue, initialise: false))
  let m = run(img.streams[0])
  #expect(!m.opcodes.contains(0x22) && m.opcodes.first == 48)
  #expect(m.others.first == CSInstruction.heapSet(addressPair: 66))
  // The endpoint slot is still set by the stream itself, so a state left by another job doesn't matter.
  #expect(m.others.filter { $0 == CSInstruction.setState(.endpointSlot, immediate: 3) }.count == 1)
}

// MARK: The two queues

@Test func theSplitLayoutIsTheVertexTilerQueueAndTheFragmentQueue() throws {
  let img = try pass(request(.splitQueues))
  #expect(img.streams.count == 2 && img.syncObject != 0 && img.syncObject & 63 == 0)
  #expect(img.streams[0].address & 63 == 0 && img.streams[1].address & 63 == 0)
  #expect(img.streams[1].address >= img.streams[0].address + UInt64(img.streams[0].size))
  // Queue 0: the tiling, then the sync signal on the tiling's slot (02 2.6.3: SYNC_ADD64 of 1, CSG scope).
  let q0 = run(img.streams[0])
  #expect(q0.others.dropFirst(6).map { $0 } == [
    CSInstruction.heapSet(addressPair: 66),
    CSInstruction.setState(.endpointSlot, immediate: 3),
    CSInstruction.heapOperation(.vertexTilerStarted),
    CSInstruction.runIDVS2(),
    CSInstruction.finishTiling,
    CSInstruction.heapOperation(.vertexTilerCompleted, waitMask: 0x0008, signalSlot: 1),
    CSInstruction.syncAdd64(address: 68, value: 70, waitMask: 0x0008, signalSlot: 1, scope: .group),
    CSInstruction.wait(mask: 0xFFFF),
    CSInstruction.flushCache2(l2: .clean, lsc: .clean, other: .none, flushIDRegister: 66, signalSlot: 0),
    CSInstruction.wait(mask: 0x0001),
  ])
  // The sync instruction's registers hold the object's address and the value 1.
  #expect(q0.pair(68) == img.syncObject && q0.pair(70) == 1)
  // Queue 0 asks for the tiler and IDVS, queue 1 for the fragment resource only (2.9.3).
  #expect(img.streams[0].words[5] == CSInstruction.requestResources(.tiler | .idvs))
  #expect(img.streams[1].words[5] == CSInstruction.requestResources(.fragment))
  // Queue 1: heap set, the wait for the signal (SYNC_WAIT64, Greater than 1), the fragment pass on the first slot.
  let q1 = run(img.streams[1])
  #expect(q1.others.dropFirst(6).map { $0 } == [
    CSInstruction.heapSet(addressPair: 66),
    CSInstruction.syncWait64(address: 68, reference: 70, condition: .greater),
    CSInstruction.setState(.endpointSlot, immediate: 3),
    CSInstruction.runFragment(),
    CSInstruction.loadMultiple(base: 74, address: 72, mask: 0xF),
    CSInstruction.wait(mask: 0x0001),
    CSInstruction.finishFragment(firstChunkPair: 74, lastChunkPair: 76, incrementFragmentCompleted: true, waitMask: 0x0008,
                                 signalSlot: 5),
    CSInstruction.wait(mask: 0xFFFF),
    CSInstruction.flushCache2(l2: .clean, lsc: .clean, other: .none, flushIDRegister: 66, signalSlot: 0),
    CSInstruction.wait(mask: 0x0001),
  ])
  // The sync object starts at sequence 1, status 0: one signal is a target of 1 (02 2.4.2).
  #expect(img.memory.load64(at: Int(img.syncObject - base)) == 1 && img.memory.load64(at: Int(img.syncObject - base) + 8) == 0)
}

@Test func bothStreamsUseOnlyRegistersTheKernelLeavesAlone() throws {
  let img = try pass(request(.splitQueues))
  for s in img.streams {
    for w in s.words where w >> 56 == 1 || w >> 56 == 2 { #expect(Int(w >> 48 & 0xFF) < 124) }
  }
}

// MARK: The records in the image

@Test func theRenderRecordsAreInTheImageWhereTheRegistersPoint() throws {
  let img = try pass(request(.singleQueue))
  func off(_ a: UInt64) -> Int { Int(a - base) }
  func words(_ a: UInt64, _ n: Int) -> [UInt32] { (0..<n).map { img.memory.load32(at: off(a) + 4 * $0) } }
  #expect(img.vertexSPD & 31 == 0 && img.fragmentSPD & 31 == 0 && img.localStorage & 63 == 0)
  #expect(img.tilerContext & 63 == 0 && img.heapDescriptor & 31 == 0 && img.framebuffer & 63 == 0)
  #expect(img.blend & 15 == 0 && img.depthStencil & 31 == 0 && img.vertexShader & 127 == 0 && img.fragmentShader & 127 == 0)
  // Vertex SPD: stage vertex (3), class 64, r59 and r60 preloaded, the position shader's address.
  #expect(words(img.vertexSPD, 4) == [8 | 3 << 4, 0x1800, UInt32(truncatingIfNeeded: img.vertexShader), UInt32(img.vertexShader >> 32)])
  // Fragment SPD: stage fragment (2), the coverage bitmask type 1 (Vulkan), r60 preloaded.
  #expect(words(img.fragmentSPD, 2) == [8 | 2 << 4 | 1 << 8, 0x1000])
  #expect(img.memory.load64(at: off(img.fragmentSPD) + 8) == img.fragmentShader)
  // No thread storage and no workgroup memory.
  #expect(words(img.localStorage, 8) == [0, 31, 0, 0, 0, 0, 0, 0])
  // The shaders.
  for (i, w) in TriangleShaders.positionWords.enumerated() { #expect(img.memory.load64(at: off(img.vertexShader) + 8 * i) == w) }
  let fw = TriangleShaders.fragmentWords(colour: [0x3F80_0000, 0x3F00_0000, 0, 0x3F80_0000])
  for (i, w) in fw.enumerated() { #expect(img.memory.load64(at: off(img.fragmentShader) + 8 * i) == w) }
  // The FAU word holds the position table's address; the table holds the three vertices, then zeros.
  let fauAddress = img.draw.vertexFAU & 0x00FF_FFFF_FFFF_FFFF
  #expect(img.memory.load64(at: off(fauAddress)) == img.vertexTable)
  #expect(img.memory.load32(at: off(img.vertexTable)) == Float(8).bitPattern)
  #expect(img.memory.load32(at: off(img.vertexTable) + 20) == Float(20).bitPattern)  // vertex 1 y
  #expect(img.memory.load32(at: off(img.vertexTable) + 12) == Float(1).bitPattern)  // 1/w
  #expect(img.memory.load64(at: off(img.vertexTable) + 48) == 0)
  // Tiler context, heap descriptor, the group and its render target are TilerDescriptors' and FramebufferDescriptors'.
  let tiler = TilerContext(hierarchyMask: img.hierarchyMask, effectiveTileLog2: 12, width: 64, height: 64,
                           heap: img.heapDescriptor, geometryBuffer: geometry)
  #expect(words(img.tilerContext, 32) == (try tiler.words()))
  #expect(words(img.heapDescriptor, 8) == (try TilerHeapDescriptor(chunkBytes: 1 << 20, firstChunk: chunk).words()))
  #expect(img.plan.tileLog2 == 12 && img.plan.allocationField == 16 && img.hierarchyMask == 0)
  #expect(img.renderTarget == img.framebuffer + 128)
  let rt = RenderTargetDescriptor(format: .rgba8, address: colourAddress, rowStride: 256, surfaceStride: 16384,
                                  clearWord: 0xFF00_0000)
  #expect(words(img.renderTarget, 16) == (try rt.words()))
  let fb = FramebufferParameters(width: 64, height: 64, sampleLocations: img.sampleTable, effectiveTileLog2: 12,
                                 colourAllocationKiB: 16, tiler: img.tilerContext)
  #expect(words(img.framebuffer, 32) == (try fb.words()))
  #expect(words(img.blend, 4) == BlendDescriptor().words)
  #expect(words(img.depthStencil, 8) == DepthStencilDescriptor.disabled)
  // The sample table is the one of 7.9.
  #expect(img.memory.load32(at: off(img.sampleTable)) == 128 | 128 << 16)
  // Every record of the group is inside the image and the streams are the last things in it.
  #expect(img.memory.count >= off(img.streams[0].address) + img.streams[0].size)
  for (i, w) in img.streams[0].words.enumerated() { #expect(img.memory.load64(at: off(img.streams[0].address) + 8 * i) == w) }
}

@Test func aBgraTargetDiffersOnlyInTheSwizzle() throws {
  let a = try pass(request(.singleQueue, format: .rgba8))
  let b = try pass(request(.singleQueue, format: .bgra8))
  let off = Int(a.renderTarget - base)
  #expect(a.renderTarget == b.renderTarget)
  for i in 0..<16 {
    let x = a.memory.load32(at: off + 4 * i)
    let y = b.memory.load32(at: off + 4 * i)
    if i == 1 { #expect(x & ~(0xFFF << 16) == y & ~(0xFFF << 16) && x >> 16 & 0xFFF == 0x688 && y >> 16 & 0xFFF == 0x60A) } else { #expect(x == y) }
  }
}

@Test func theSixteenVertexTableIsTheMostThePositionShaderReads() throws {
  _ = try pass(request(.singleQueue, vertices: 16))
  #expect(throws: RenderError.badRequest) { try pass(request(.singleQueue, vertices: 17)) }
  var two = request(.singleQueue)
  two.vertices.removeLast()
  #expect(throws: RenderError.badRequest) { try pass(two) }
  var colour = request(.singleQueue)
  colour.colour = [1, 0, 0]
  #expect(throws: RenderError.badRequest) { try pass(colour) }
}

@Test func theBuilderRefusesAnArchWithoutRunIDVS2AndAMisalignedOrCrampedBlock() throws {
  #expect(throws: RenderError.arch(11)) {
    try RenderPass.build(at: base, capacity: 16384, request: request(.singleQueue), registers: regs, scoreboards: sbs, arch: 11)
  }
  #expect(throws: RenderError.descriptor(.misaligned)) {
    try RenderPass.build(at: base + 8, capacity: 16384, request: request(.singleQueue), registers: regs, scoreboards: sbs)
  }
  #expect(throws: RenderError.self) { try pass(request(.singleQueue), capacity: 512) }
  // The smallest chunk (one page) still holds a 64 x 64 target's 128 bytes of bin pointers: the automatic mask.
  var small = request(.singleQueue)
  small.heapChunkBytes = 4096
  #expect(try pass(small).hierarchyMask == 0)
}

// MARK: Compiled shaders

private func withShaders(_ varying: UInt32 = 0, fragmentPush: Int = 0) -> RenderPassRequest {
  var layout = GraphicsFauLayout()
  layout.viewportWord = 0
  layout.pushWord = 6
  layout.pushWords = 2
  layout.words = 8
  var flayout = GraphicsFauLayout()
  flayout.pushWord = 0
  flayout.pushWords = fragmentPush
  flayout.words = (fragmentPush + 1) / 2 * 2
  var r = request(.singleQueue)
  r.vertexShader = VertexShader(
    code: [1, 2, 3], registerClass: .r64, preloadMask: 0x3800, layout: layout, varyingBytes: varying, outputLocations: [],
    attributeLocations: [], storesPointSize: false)
  r.fragmentShader = FragmentShader(
    code: [4, 5], registerClass: .r64, preloadMask: 0x1000, layout: flayout, colourTargets: [0], inputLocations: [],
    nonPerspectiveMask: 0, discards: false, earlyFragmentTests: false)
  return r
}

@Test func compiledShadersReplaceTheHandAssembledOnes() throws {
  let img = try pass(withShaders(32, fragmentPush: 2))
  // The code is theirs, at the addresses the SPDs name.
  let vcode = Int(img.vertexShader - base)
  let fcode = Int(img.fragmentShader - base)
  #expect(img.memory.load64(at: vcode) == 1 && img.memory.load64(at: vcode + 16) == 3)
  #expect(img.memory.load64(at: fcode) == 4 && img.memory.load64(at: fcode + 8) == 5)
  let vspd = Int(img.vertexSPD - base)
  #expect(img.memory.load32(at: vspd + 4) & 0xFFFF == 0x3800)
  let fspd = Int(img.fragmentSPD - base)
  #expect(img.memory.load32(at: fspd + 4) & 0xFFFF == 0x1000)
  // The vertex FAU: four slots, the viewport of a 64 x 64 target and the root pointer to the table of clip positions.
  #expect(img.draw.vertexFAU >> 56 == 4)
  let fau = Int(img.draw.vertexFAU & ((1 << 56) - 1) - base)
  let scale: Float = 32
  #expect(img.memory.load32(at: fau) == scale.bitPattern && img.memory.load32(at: fau + 4) == scale.bitPattern)
  #expect(img.memory.load32(at: fau + 8) == scale.bitPattern && img.memory.load32(at: fau + 12) == scale.bitPattern)
  #expect(img.memory.load32(at: fau + 16) == Float(1).bitPattern && img.memory.load32(at: fau + 20) == 0)
  #expect(img.memory.load64(at: fau + 24) == img.vertexTable)
  // The table holds the corners as clip positions: x = (8 - 32) / 32, w = 1.
  let t = Int(img.vertexTable - base)
  #expect(img.memory.load32(at: t) == Float(-0.75).bitPattern && img.memory.load32(at: t + 12) == Float(1).bitPattern)
  // The fragment shader has a FAU block of its own (one slot of push constants), and the draw has the varying size.
  #expect(img.draw.fragmentFAU >> 56 == 1)
  #expect(img.draw.varySize == 32)
}

@Test func aFragmentShaderWithNoPushConstantsHasNoFAU() throws {
  let img = try pass(withShaders())
  #expect(img.draw.fragmentFAU == 0 && img.draw.varySize == 0)
}

// MARK: Draws with textures and blend

private func texturedDraws(second: BlendState = BlendState(enabled: true, equation: .alpha), stack: UInt32 = 0, storage: UInt64 = 0)
  throws -> DrawPassRequest
{
  var vlayout = GraphicsFauLayout()
  vlayout.viewportWord = 0
  vlayout.pushWord = 6
  vlayout.pushWords = 2
  vlayout.words = 8
  var flayout = GraphicsFauLayout()
  flayout.imageBindings = [ImageBinding(set: 0, binding: 0, word: 0), ImageBinding(set: 0, binding: 1, word: 1)]
  flayout.pushWord = 2
  flayout.pushWords = 2
  flayout.words = 4
  let vs = VertexShader(
    code: [1, 2, 3], registerClass: .r64, preloadMask: 0x3800, layout: vlayout, varyingBytes: 32, outputLocations: [0, 1],
    attributeLocations: [], storesPointSize: false, stackBytes: stack)
  let fs = FragmentShader(
    code: [4, 5], registerClass: .r64, preloadMask: 0x1000, layout: flayout, colourTargets: [0], inputLocations: [0, 1],
    nonPerspectiveMask: 0, discards: false, earlyFragmentTests: false)
  let images = [BindingHandle(set: 0, binding: 0, handle: DescriptorHeap.handle(index: 0)),
                BindingHandle(set: 0, binding: 1, handle: DescriptorHeap.handle(index: 8))]
  let one = PassDraw(vertexShader: vs, fragmentShader: fs, vertexCount: 6, push: [0xAAAA_0000, 0xBBBB], blend: BlendDescriptor(renderTarget: 0), images: images)
  let two = PassDraw(
    vertexShader: vs, fragmentShader: fs, vertexCount: 6, push: [0xCCCC_0000, 0xDDDD],
    blend: try BlendDescriptor(state: second), images: images)
  return DrawPassRequest(
    width: 64, height: 64, format: .rgba8, colourAddress: colourAddress, draws: [one, two], heapAddress: 0x60_0000,
    heapBytes: 1024, heapContext: heapContext, heapChunk: chunk, heapChunkBytes: 1 << 20, geometryBuffer: geometry,
    layout: .singleQueue, threadStorage: storage,
    limits: ComputeLimits(maxThreadsPerCore: 2048, maxThreadsPerWorkgroup: 1024, registersPerCore: 65536, tasksPerCore: 8, shaderPresent: 0xFF))
}

@Test func twoDrawsAreTwoRunsInOneTilerPass() throws {
  let (img, records, table) = try RenderPass.build(
    at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  #expect(records.count == 2)
  var runs = 0
  var tilingEnds = 0
  for w in img.streams[0].words {
    if w >> 56 == 12 { runs += 1 }
    if w == CSInstruction.finishTiling { tilingEnds += 1 }
  }
  #expect(runs == 2 && tilingEnds == 1)
  // Each run sees its own registers: the blend array, the FAU blocks, six vertices, the resource table.
  var m = Machine()
  var seen: [[UInt32]] = []
  for w in img.streams[0].words {
    m.step(w)
    if w >> 56 == 12, let r = m.idvsRegisters { seen.append(r) }
  }
  #expect(seen.count == 2)
  for (n, r) in seen.enumerated() {
    func pair(_ i: Int) -> UInt64 { UInt64(r[i]) | UInt64(r[i + 1]) << 32 }
    #expect(pair(2) == table && table & 63 == 4, "the fragment SRT is the table with four entries")
    #expect(pair(0) == 0, "the vertex stage has no resources")
    #expect(r[33] == 6 && r[34] == 1)
    #expect(pair(54) == records[n].blend | 1)
    #expect(pair(8) == records[n].state.vertexFAU && pair(10) == records[n].state.fragmentFAU)
    #expect(r[51] == 32)
  }
  #expect(records[0].blend != records[1].blend)
}

@Test func theResourceTableNamesTheHeapAsTableOne() throws {
  let (img, _, table) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  let at = Int(table & ~63 - base)
  // Entry 0 unused; entry 1: the heap's address, the descriptors flag, its size.
  #expect(img.memory.load64(at: at) == 0 && img.memory.load64(at: at + 8) == 0)
  #expect(img.memory.load32(at: at + 16) == 0x60_0000 && img.memory.load32(at: at + 20) == 1 << 24)
  #expect(img.memory.load32(at: at + 24) == 1024)
}

@Test func eachDrawHasItsOwnPushConstantsAndImageHandles() throws {
  let (img, records, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  for (n, r) in records.enumerated() {
    // The vertex stage's push constants follow the viewport; the fragment stage's follow the two handle words.
    let v = Int(r.vertexFAU & ((1 << 56) - 1) - base)
    let f = Int(r.fragmentFAU & ((1 << 56) - 1) - base)
    let word: UInt32 = n == 0 ? 0xAAAA_0000 : 0xCCCC_0000
    #expect(img.memory.load32(at: v + 24) == word)
    #expect(img.memory.load32(at: f) == 0x0100_0000, "the textures' element 0 is heap index 0")
    #expect(img.memory.load32(at: f + 4) == 0x0100_0008, "the sampler is heap index 8")
    #expect(img.memory.load32(at: f + 8) == word)
  }
}

@Test func theBlendDescriptorsAreLaidOutOneToADraw() throws {
  let (img, records, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  let a = Int(records[0].blend - base)
  let b = Int(records[1].blend - base)
  #expect(img.memory.load32(at: a + 8) & 3 == 1, "the first draw is opaque")
  #expect(img.memory.load32(at: b + 8) & 3 == 2, "the second is fixed-function")
  #expect(img.memory.load32(at: b + 4) == 0xF0D3_2503)
  #expect(img.memory.load32(at: b) & 1 == 1, "and reads the destination")
}

@Test func aDrawThatReadsTheDestinationMayNotKillEarlierFragments() throws {
  let (_, records, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  // 6.10.3: allow-to-kill is clear for the blended draw, set for the opaque one; allow-to-be-killed stays set.
  #expect(records[0].state.flags0 & 1 == 1)
  #expect(records[1].state.flags0 & 1 == 0)
  #expect(records[1].state.flags0 & 2 == 2)
}

@Test func aShaderThatMayDiscardSaysItModifiesCoverage() throws {
  // 6.9.1 `[20]`: set for the draw whose fragment shader can discard, clear for the other.
  var request = try texturedDraws()
  var fs = request.draws[1].fragmentShader
  fs.discards = true
  request.draws[1].fragmentShader = fs
  let (_, records, _) = try RenderPass.build(at: base, capacity: 16384, request: request, registers: regs, scoreboards: sbs)
  #expect(records[0].state.flags0 >> 20 & 1 == 0)
  #expect(records[1].state.flags0 >> 20 & 1 == 1)
  // A discarding draw may not kill earlier fragments either.
  #expect(records[1].state.flags0 & 1 == 0)
}

@Test func theProvokingVertexBitIsTheSameInTheTilerContextAndTheFramebuffer() throws {
  // 07 word 2 bit 18 and 08 word 11 bit 14 name the one vertex a flat varying comes from: they must agree.
  let (img, _, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  let tiler = img.memory.load32(at: Int(img.tilerContext - base) + 8) >> 18 & 1
  let framebuffer = img.memory.load32(at: Int(img.framebuffer - base) + 44) >> 14 & 1
  #expect(tiler == 1 && framebuffer == 1)
}

@Test func aTexturedPassWithACRCTableNeverReadsEmptyTiles() throws {
  // vkmark's texture scene: a pass that samples, of one colour target with a CRC table. With empty tile read (08 word 12 bit 28)
  // its fragment run stopped for good on the Orange Pi 6 Plus within 30 seconds; CRC read and write and empty tile write stay.
  var request = try texturedDraws()
  request.crc = CRCTable(address: 0x70_0000, rowStride: 64, counter: 1)
  let (img, _, _) = try RenderPass.build(at: base, capacity: 16384, request: request, registers: regs, scoreboards: sbs)
  let w12 = img.memory.load32(at: Int(img.framebuffer - base) + 48)
  #expect(w12 >> 21 & 1 == 1 && w12 >> 29 == 7, "the extension, empty tile write, CRC read and write")
  #expect(w12 >> 28 & 1 == 0, "no empty tile read")
}

@Test func sharedShadersAreLaidOutOnce() throws {
  let (img, records, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  #expect(records[0].vertexSPD == records[1].vertexSPD && records[0].fragmentSPD == records[1].fragmentSPD)
  let vspd = Int(records[0].vertexSPD - base)
  let fspd = Int(records[0].fragmentSPD - base)
  #expect(img.memory.load32(at: vspd) >> 4 & 15 == 3 && img.memory.load32(at: fspd) >> 4 & 15 == 2)
}

@Test func aShaderWithAStackNeedsThreadStorageInThePassTSD() throws {
  // 48 bytes of stack: field ceil(log2(3)) = 2, 64 bytes a thread, packed addressing (04 sections 4.5.2 and 4.7.2).
  let (img, records, _) = try RenderPass.build(
    at: base, capacity: 16384, request: texturedDraws(stack: 48, storage: 0x1000_0000), registers: regs, scoreboards: sbs)
  let tsd = Int(img.localStorage - base)
  #expect(img.memory.load32(at: tsd) == 2)
  #expect(img.memory.load32(at: tsd + 8) == 0x0010_0000 && img.memory.load32(at: tsd + 12) == 0x1000_0000)
  #expect(records[0].state.vertexTSD == img.localStorage && records[0].state.fragmentTSD == img.localStorage)
  #expect(throws: RenderError.needsThreadStorage) {
    try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(stack: 48), registers: regs, scoreboards: sbs)
  }
  #expect(throws: RenderError.descriptor(.misaligned)) {
    try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(stack: 48, storage: 0x1000_0100), registers: regs, scoreboards: sbs)
  }
  // No stack: the empty record, as the triangle's.
  let (plain, _, _) = try RenderPass.build(at: base, capacity: 16384, request: texturedDraws(), registers: regs, scoreboards: sbs)
  #expect(plain.memory.load32(at: Int(plain.localStorage - base)) == 0)
}

// MARK: What a draw that writes varyings needs (06 section 6.6.3)

@Test func theVaryingChecklistHoldsForTheRecipe() throws {
  var r = try texturedDraws()
  r.layout = .splitQueues
  r.draws[1].deferredShading = true
  r.draws[1].varyingBytes = 128
  let (img, records, _) = try RenderPass.build(at: base, capacity: 16384, request: r, registers: regs, scoreboards: sbs)
  #expect(img.streams.count == 2)
  // HEAP_SET on the vertex/tiler queue and on the fragment queue, before anything runs.
  for s in img.streams {
    let heapSets = s.words.filter { $0 == CSInstruction.heapSet(addressPair: 66) }
    #expect(heapSets.count == 1)
    if let at = s.words.firstIndex(of: CSInstruction.heapSet(addressPair: 66)) {
      for w in s.words[..<at] { #expect(w >> 56 != 12 && w >> 56 != 7, "no run before HEAP_SET") }
    }
  }
  // Malloc enable (bit 33) on every RUN_IDVS2, the shading mode (bits 36:35) as the draw says.
  var runs: [UInt64] = []
  for w in img.streams[0].words where w >> 56 == 12 { runs.append(w) }
  #expect(runs.count == 2)
  #expect((runs[0] >> 33) & 1 == 1 && (runs[0] >> 35) & 3 == 0)
  #expect((runs[1] >> 33) & 1 == 1 && (runs[1] >> 35) & 3 == 1)
  // VARY_SIZE: the shader's own block, or the draw's override.
  #expect(records[0].state.varySize == 32 && records[1].state.varySize == 128)
  // The heap descriptor: size the chunk, base the first chunk, bottom base + 64, top base + size; the context points at it.
  let heap = Int(img.heapDescriptor - base)
  #expect(img.memory.load32(at: heap) == 0x29)
  #expect(img.memory.load32(at: heap + 4) == 1 << 20)
  #expect(img.memory.load64(at: heap + 8) == chunk)
  #expect(img.memory.load64(at: heap + 16) == chunk + 64)
  #expect(img.memory.load64(at: heap + 24) == chunk + (1 << 20))
  let ctx = Int(img.tilerContext - base)
  #expect(img.memory.load64(at: ctx + 24) == img.heapDescriptor)
  #expect(img.memory.load64(at: ctx + 32) & ~UInt64(0xFFF) == geometry)
  // The context's polygon list, completed pointers and private words start at zero.
  for off in [0, 40, 48, 96, 104, 112, 120] { #expect(img.memory.load64(at: ctx + off) == 0) }
}

@Test func aPassGivenTheGroupsHeapDescriptorWritesNoneOfItsOwn() throws {
  func heapDescriptors(_ request: DrawPassRequest) throws -> (own: Int, named: Int) {
    let (img, _, _) = try RenderPass.build(at: base, capacity: 16384, request: request, registers: regs, scoreboards: sbs)
    let words = try TilerHeapDescriptor(chunkBytes: request.heapChunkBytes, firstChunk: request.heapChunk).words()
    var own = 0, named = 0
    var at = 0
    while at + 32 <= img.memory.count {
      if (0..<8).allSatisfy({ img.memory.load32(at: at + 4 * $0) == words[$0] }) { own += 1 }
      if at + 8 <= img.memory.count, img.memory.load64(at: at) == 0x7F_0000_0000, at >= 24 { named += 1 }
      at += 8
    }
    return (own, named)
  }
  var request = try texturedDraws()
  #expect(try heapDescriptors(request).own == 1, "a pass with no shared descriptor writes its own")
  request.heapDescriptor = 0x7F_0000_0000
  let shared = try heapDescriptors(request)
  #expect(shared.own == 0, "a pass with the group's descriptor leaves what the hardware keeps in it alone")
  #expect(shared.named >= 1, "the tiler context names the group's descriptor")
}

// MARK: Incremental rendering

/// A pass of the textured draws on two queues that may render incrementally: one frame shader loads what its parts stored.
private func incrementalDraws(layers: Int = 1) throws -> DrawPassRequest {
  var request = try texturedDraws()
  request.layout = .splitQueues
  var layout = GraphicsFauLayout()
  layout.imageBindings = [ImageBinding(set: 0, binding: 0, word: 0), ImageBinding(set: 0, binding: 1, word: 1)]
  layout.pushWord = 2
  layout.pushWords = 2
  layout.words = 4
  let shader = FragmentShader(
    code: [7, 8, 9], registerClass: .r64, preloadMask: 0x1000, layout: layout, colourTargets: [0], inputLocations: [],
    nonPerspectiveMask: 0, discards: false, earlyFragmentTests: false)
  let load = FramePreload(
    shader: shader, heapAddress: 0x68_0000, heapBytes: 64,
    images: [BindingHandle(set: 0, binding: 0, handle: DescriptorHeap.handle(index: 1)),
             BindingHandle(set: 0, binding: 1, handle: DescriptorHeap.handle(index: 0))], dummySampler: DescriptorHeap.handle(index: 0))
  request.incremental = IncrementalLoad(colour: load)
  request.layers = layers
  request.colourLayerStride = 64 * 64 * 4
  return request
}

private func fragmentStreamOps(_ img: RenderPassImage) -> [(index: Int, word: UInt64, registers: [UInt32])] {
  var m = Machine()
  var seen: [(Int, UInt64, [UInt32])] = []
  for (i, w) in img.streams[1].words.enumerated() {
    m.step(w)
    if w >> 56 == 25 || w >> 56 == 53 { seen.append((i, w, m.r)) }
  }
  return seen
}

@Test func anIncrementalPassRegistersItsHandlerAroundTheWaitForTheTiling() throws {
  let (img, _, _) = try RenderPass.build(at: base, capacity: 32768, request: incrementalDraws(), registers: regs, scoreboards: sbs)
  #expect(img.incrementalHandler != 0 && img.incrementalHandler & 63 == 0 && img.incrementalHandlerBytes > 0)
  let ops = fragmentStreamOps(img)
  // SET_EXCEPTION_HANDLER type 2 with the handler, the wait on the sync object, then the same with a zero address and length.
  #expect(ops.map { $0.word >> 56 } == [25, 53, 25])
  #expect(ops[0].word & 0xFF == 2 && ops[2].word & 0xFF == 2)
  let (address, length) = (Int(ops[0].word >> 40 & 0xFF), Int(ops[0].word >> 32 & 0xFF))
  #expect(UInt64(ops[0].registers[address]) | UInt64(ops[0].registers[address + 1]) << 32 == img.incrementalHandler)
  #expect(Int(ops[0].registers[length]) == img.incrementalHandlerBytes)
  let (zeroAddress, zeroLength) = (Int(ops[2].word >> 40 & 0xFF), Int(ops[2].word >> 32 & 0xFF))
  #expect(ops[2].registers[zeroAddress] == 0 && ops[2].registers[zeroAddress + 1] == 0 && ops[2].registers[zeroLength] == 0)
  // The bounding box is set before the handler can run: the handler leaves registers 42 and 43 alone.
  #expect(ops[0].registers[42] == 0 && ops[0].registers[43] == UInt32(63) | UInt32(63) << 16)
  // The handler is a range inside the pass's block, and the pass is two streams.
  #expect(img.incrementalHandler >= base && Int(img.incrementalHandler - base) + img.incrementalHandlerBytes <= 32768)
  #expect(img.streams.count == 2)
}

@Test func theHandlerRunsTheLayersHandsBackTheChunksAndMakesTheDescriptorsLoad() throws {
  let (img, _, _) = try RenderPass.build(at: base, capacity: 32768, request: incrementalDraws(), registers: regs, scoreboards: sbs)
  let at = Int(img.incrementalHandler - base)
  var m = Machine()
  var stored: [UInt64] = []
  var loaded: [UInt64] = []
  for i in 0..<(img.incrementalHandlerBytes / 8) {
    let w = img.memory.load64(at: at + 8 * i)
    if w >> 56 == 21 { stored.append(m.pair(Int(w >> 40 & 0xFF))) }
    if w >> 56 == 20 { loaded.append(m.pair(Int(w >> 40 & 0xFF))) }
    m.step(w)
  }
  let ops = m.others
  // One fragment run of the pass's own descriptor, then the chunks of the one context back, counting nothing (the pass's own
  // FINISH_FRAGMENT does), then the caches the texture unit reads through are invalidated.
  #expect(ops.filter { $0 >> 56 == 7 }.count == 1)
  #expect(ops.filter { $0 == CSInstruction.finishFragment(firstChunkPair: 74, lastChunkPair: 76, incrementFragmentCompleted: false) }.count == 1)
  #expect(ops.contains(CSInstruction.flushCache2(l2: .none, lsc: .none, other: .invalidate, flushIDRegister: 26, signalSlot: 0)))
  #expect(m.fragmentRegisters.map { UInt64($0[40]) | UInt64($0[41]) << 32 } == img.fragmentPointer)
  // It zeroes the polygon-list pointer and the completed words of the context, and copies the patch over the descriptor's header.
  #expect(stored.filter { $0 == img.tilerContext }.count == 3, "the polygon-list word and the two completed words")
  #expect(loaded.contains(img.tilerContext + 40) && loaded.contains(img.incrementalPatch))
  #expect(stored.contains(img.framebuffer))
}

@Test func thePatchNamesTheLoadingFrameShadersAndTheDescriptorStartsWithNone() throws {
  let (img, _, _) = try RenderPass.build(at: base, capacity: 32768, request: incrementalDraws(), registers: regs, scoreboards: sbs)
  let patch = Int(img.incrementalPatch - base)
  let header = Int(img.framebuffer - base)
  // Word 0: the first pre-frame shader's mode (always); the second's is zero (no depth). Words 6 and 7: its draw descriptors, which
  // are in the block and 64-byte aligned. The pass's own descriptor names no frame shader.
  #expect(img.memory.load32(at: patch) & 0x3F == 1)
  let dcds = UInt64(img.memory.load32(at: patch + 24)) | UInt64(img.memory.load32(at: patch + 28)) << 32
  #expect(dcds >= base && dcds & 63 == 0 && Int(dcds - base) < img.memory.count)
  #expect(img.memory.load32(at: header) & 0x3F == 0 && img.memory.load32(at: header + 24) == 0 && img.memory.load32(at: header + 28) == 0)
  // The other words of the first eight are the pass's own (the frame argument, the sample locations).
  for w in [1, 2, 3, 4, 5] { #expect(img.memory.load32(at: patch + 4 * w) == img.memory.load32(at: header + 4 * w)) }
  // The frame shader's draw descriptor is stored where the patch points.
  #expect(img.memory.load32(at: Int(dcds - base)) & (1 << 9) != 0)
}

@Test func aPassThatKeepsItsContentsLoadsFromItsOwnFrameShadersAtFirst() throws {
  var request = try incrementalDraws()
  request.preload = request.incremental!.colour
  let (img, _, _) = try RenderPass.build(at: base, capacity: 49152, request: request, registers: regs, scoreboards: sbs)
  let patch = Int(img.incrementalPatch - base)
  let header = Int(img.framebuffer - base)
  let own = UInt64(img.memory.load32(at: header + 24)) | UInt64(img.memory.load32(at: header + 28)) << 32
  let spill = UInt64(img.memory.load32(at: patch + 24)) | UInt64(img.memory.load32(at: patch + 28)) << 32
  #expect(own != 0 && spill != 0 && own != spill, "each set of frame shaders has its own descriptors")
}

@Test func onlyAPassOnTwoQueuesWithNoResolveOrChecksumsRendersIncrementally() throws {
  func handler(_ request: DrawPassRequest) throws -> UInt64 {
    try RenderPass.build(at: base, capacity: 65536, request: request, registers: regs, scoreboards: sbs).image.incrementalHandler
  }
  var single = try incrementalDraws()
  single.layout = .singleQueue
  #expect(try handler(single) == 0)
  var checksums = try incrementalDraws()
  checksums.crc = CRCTable(address: 0x70_0000, rowStride: 64, counter: 1)
  #expect(try handler(checksums) == 0)
  var resolving = try incrementalDraws()
  resolving.samples = 4
  resolving.resolves = [(of: 0, target: ExtraColourTarget(format: .rgba8, address: 0x90_0000, clear: [0, 0, 0, 1]))]
  #expect(try handler(resolving) == 0)
  #expect(try handler(incrementalDraws(layers: 9)) == 0, "past one tiler context")
  #expect(try handler(incrementalDraws(layers: 3)) != 0)
  var none = try incrementalDraws()
  none.incremental = nil
  let (img, _, _) = try RenderPass.build(at: base, capacity: 65536, request: none, registers: regs, scoreboards: sbs)
  #expect(img.incrementalHandler == 0 && img.streams[1].words.allSatisfy { $0 >> 56 != 25 })
}

@Test func aPassMayOutgrowTheHeapWhenItsPrimitivesTimesItsBinsAreMany() {
  let heap: UInt64 = 128 * (8 << 20)
  func may(_ primitives: UInt64, _ bins: UInt64, vertices: UInt64? = nil, draws: Int = 1) -> Bool {
    IncrementalRender.mayOutgrowHeap(primitives: primitives, vertices: vertices ?? primitives &* 3, bins: bins, heapBytes: heap, draws: draws)
  }
  // 800 by 600 is 25 by 19 bins of 32 pixels; 1920 by 1080 is 60 by 34.
  #expect(!may(2, 100))
  #expect(!may(2048, 475), "a grid of 32 by 32 cells at 800 by 600")
  #expect(!may(7172, 475), "a model of 7172 triangles at 800 by 600")
  #expect(!may(1000, 2040, vertices: 3000), "500 instanced quads at 1080p")
  #expect(may(14348, 475), "a model of 14348 triangles at 800 by 600")
  #expect(may(600_000, 2040, draws: 100))
  #expect(may(3, 4, draws: 131072), "the draws of a pass alone")
  #expect(may(UInt64.max, 2), "an overflow is a yes")
  #expect(may(1, 1, vertices: 3_000_000), "the vertices' records alone")
}

@Test func aDrawsPrimitivesFollowItsMode() {
  #expect(IncrementalRender.primitives(.points, vertices: 7) == 7)
  #expect(IncrementalRender.primitives(.lines, vertices: 7) == 3)
  #expect(IncrementalRender.primitives(.lineStrip, vertices: 7) == 6)
  #expect(IncrementalRender.primitives(.triangles, vertices: 7) == 2)
  #expect(IncrementalRender.primitives(.triangleStrip, vertices: 7) == 5)
  #expect(IncrementalRender.primitives(.triangleFan, vertices: 7) == 5)
  #expect(IncrementalRender.primitives(.triangleStrip, vertices: 1) == 0)
}
