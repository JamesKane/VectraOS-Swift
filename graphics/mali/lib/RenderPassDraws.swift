// SPDX-License-Identifier: BSD-3-Clause

// A render pass of compiled draws (D174 step 3): the pass of RenderPass.swift with a list of draws in place of its one
// triangle. Each draw has its own shaders, push constants, blend descriptor and heap handles; they run one after the
// other in the one tiler pass, so a later draw blends over an earlier one in the tile buffer (a pass that loads its
// target from memory needs frame shaders, 08, which this recipe does not make). Textures are the descriptor heap
// (Images.swift): the caller lays the heap, its texels and its plane descriptors in memory of its own and tells the
// recipe where the heap is; the recipe makes the resource table (one 64-byte block, the heap as table 1) and gives
// the fragment stage its address as `FRAGMENT_SRT`. The streams are RenderPass.build's (02 section 2.6).

/// An index buffer's width: the tiler's index type (06 section 6.4.2, flags `[10:8]`: 2 is 16 bits, 3 is 32).
public enum IndexSize: UInt32, Sendable {
  case u16 = 2
  case u32 = 3
  public var bytes: Int { self == .u16 ? 2 : 4 }
}

/// The index data of an indexed draw: where it starts (not advanced by the first index), and the bytes from there to
/// the end of the bound range (`INDEX_BUFFER_SIZE`).
public struct IndexSource: Sendable, Equatable {
  public var address: UInt64
  public var bytes: UInt32
  public var size: IndexSize
  public init(address: UInt64, bytes: UInt32, size: IndexSize) {
    self.address = address
    self.bytes = bytes
    self.size = size
  }
}

/// A draw whose counts the stream loads from memory when it runs (02 section 2.6: the stream reads argument buffers
/// itself): the words at `address` are one draw's arguments, `vertexCount, instanceCount, firstVertex,
/// firstInstance` (four words) or, with an index source, `indexCount, instanceCount, firstIndex, vertexOffset,
/// firstInstance` (five).
public struct IndirectArguments: Sendable, Equatable {
  public var address: UInt64
  public init(address: UInt64) { self.address = address }
}

/// One draw of a pass. What its pipeline and the pass's dynamic state make (the shaders, the blends, the fixed-function
/// state, the bindings) lives in one object, shared by the draws that have the same (`sharingState`) and copied when a shared
/// one is written; the counts, offsets and push constants are the draw's own. A pass copies its draws several times as it
/// is planned and laid out, and the shared part is many references: counting them for each copy was most of a draw's cost.
public struct PassDraw: Sendable {
  // The fields are written only through `own()`, which copies a shared object first: no access to one overlaps another, so
  // they are not checked at run time (`@exclusivity(unchecked)`).
  final class Shared: @unchecked Sendable {
    @exclusivity(unchecked) var vertexShader: VertexShader
    @exclusivity(unchecked) var fragmentShader: FragmentShader
    @exclusivity(unchecked) var blend: BlendDescriptor
    @exclusivity(unchecked) var images: [BindingHandle]
    @exclusivity(unchecked) var dummySampler: UInt32
    @exclusivity(unchecked) var state: DrawPipelineState = DrawPipelineState()
    @exclusivity(unchecked) var extraBlends: [BlendDescriptor] = []
    @exclusivity(unchecked) var blendShaders: [Int: [UInt64]] = [:]
    @exclusivity(unchecked) var blendConstants: [Float] = []
    init(vertexShader: VertexShader, fragmentShader: FragmentShader, blend: BlendDescriptor, images: [BindingHandle], dummySampler: UInt32) {
      unsafe self.vertexShader = vertexShader
      unsafe self.fragmentShader = fragmentShader
      unsafe self.blend = blend
      unsafe self.images = images
      unsafe self.dummySampler = dummySampler
    }
    init(copying o: Shared) {
      unsafe vertexShader = unsafe o.vertexShader
      unsafe fragmentShader = unsafe o.fragmentShader
      unsafe blend = unsafe o.blend
      unsafe images = unsafe o.images
      unsafe dummySampler = unsafe o.dummySampler
      unsafe state = unsafe o.state
      unsafe extraBlends = unsafe o.extraBlends
      unsafe blendShaders = unsafe o.blendShaders
      unsafe blendConstants = unsafe o.blendConstants
    }
  }
  var shared: Shared
  /// The shared part, made this draw's own before a write.
  mutating func own() -> Shared {
    if !isKnownUniquelyReferenced(&shared) { shared = Shared(copying: shared) }
    return shared
  }

  public var vertexShader: VertexShader {
    _read { yield unsafe shared.vertexShader }
    _modify { yield unsafe &own().vertexShader }
  }
  public var fragmentShader: FragmentShader {
    _read { yield unsafe shared.fragmentShader }
    _modify { yield unsafe &own().fragmentShader }
  }
  /// The vertices (non-indexed) and the instances.
  public var vertexCount: Int
  public var instanceCount: Int
  /// The push constants, the same words for both stages.
  public var push: [UInt32]
  /// The push constants as one 64-bit root pointer, words 0 and 1 (`push` is then empty): a draw's usual two words, with no array.
  public var root: UInt64? = nil
  /// The blend descriptor of the pass's one colour target (09: the position must equal the target).
  public var blend: BlendDescriptor {
    _read { yield unsafe shared.blend }
    _modify { yield unsafe &own().blend }
  }
  /// The heap handle of element 0 of each image and sampler binding the fragment shader names, and the dummy sampler's.
  public var images: [BindingHandle] {
    _read { yield unsafe shared.images }
    _modify { yield unsafe &own().images }
  }
  public var dummySampler: UInt32 {
    _read { yield unsafe shared.dummySampler }
    _modify { yield unsafe &own().dummySampler }
  }
  /// `RUN_IDVS2`'s vertex shading mode (01 section 1.9.3): early (false, the reference driver's) or deferred.
  public var deferredShading: Bool = false
  /// `VARY_SIZE` when it is not the vertex shader's own `varyingBytes` (06 section 6.6.2), for probes.
  public var varyingBytes: UInt32?
  /// The index data (an indexed draw), the first index and the base vertex added to each index; for a draw with no
  /// index data, `vertexOffset` is the first vertex (06 section 6.4.2).
  public var indices: IndexSource?
  public var firstIndex: UInt32 = 0
  public var vertexOffset: Int32 = 0
  public var firstInstance: UInt32 = 0
  /// Counts read from memory by the stream (then `vertexCount` and `instanceCount` are unused).
  public var indirect: IndirectArguments?
  /// The address of the 64-bit counter of the active occlusion query (06 section 6.11), or 0: the draw counts the samples
  /// that pass into it.
  public var occlusionQuery: UInt64 = 0
  /// Bits of draw flags 0 to set and to clear after the recipe has made the word, for probes.
  public var flags0Or: UInt32 = 0
  public var flags0Clear: UInt32 = 0
  /// The fixed-function state beyond the colour-only opaque triangle list (PipelineState.swift): the primitive mode, culling, the
  /// depth/stencil test, a viewport and scissor.
  public var state: DrawPipelineState {
    _read { yield unsafe shared.state }
    _modify { yield unsafe &own().state }
  }
  /// The blend descriptors of the pass's colour targets after the first, in order (each one's `renderTarget` is its index, 09 section 9.2.3).
  public var extraBlends: [BlendDescriptor] {
    _read { yield unsafe shared.extraBlends }
    _modify { yield unsafe &own().extraBlends }
  }
  /// The code of the blend shader of each colour target whose descriptor is in mode Shader (by target; 09 section 9.9). The recipe
  /// places each in the pass's block, so it lies in the fragment shader's 4 GiB region, and puts its address in the descriptor.
  public var blendShaders: [Int: [UInt64]] {
    _read { yield unsafe shared.blendShaders }
    _modify { yield unsafe &own().blendShaders }
  }
  /// The blend constants (red, green, blue, alpha) the blend shaders read from the fragment FAU (`GraphicsFauLayout.blendConstantWord`).
  public var blendConstants: [Float] {
    _read { yield unsafe shared.blendConstants }
    _modify { yield unsafe &own().blendConstants }
  }

  public init(
    vertexShader: VertexShader, fragmentShader: FragmentShader, vertexCount: Int, instanceCount: Int = 1, push: [UInt32] = [],
    blend: BlendDescriptor = BlendDescriptor(renderTarget: 0), images: [BindingHandle] = [], dummySampler: UInt32 = 0
  ) {
    shared = Shared(vertexShader: vertexShader, fragmentShader: fragmentShader, blend: blend, images: images, dummySampler: dummySampler)
    self.vertexCount = vertexCount
    self.instanceCount = instanceCount
    self.push = push
  }

  /// Whether this draw shares `other`'s shaders, blends, state and bindings (one made from the other by `init(sharingState:)`,
  /// neither changed since): what is read from those for one is the other's.
  public func sharesState(with other: PassDraw) -> Bool { shared === other.shared }

  /// A draw with `template`'s shaders, blends, state and bindings (shared, not copied) and counts and push constants of its own:
  /// `push`, or `root` as words 0 and 1 with no array made.
  /// A draw with this one's shaders, blends, state and bindings, as `init(sharingState:)` makes, read where this draw is (an
  /// array's element) rather than from a copy of it.
  public func sharing(vertexCount: Int, instanceCount: Int = 1, root: UInt64) -> PassDraw {
    PassDraw(shared: shared, vertexCount: vertexCount, instanceCount: instanceCount, root: root)
  }

  init(shared: Shared, vertexCount: Int, instanceCount: Int, root: UInt64) {
    self.shared = shared
    self.vertexCount = vertexCount
    self.instanceCount = instanceCount
    self.push = []
    self.root = root
  }

  public init(sharingState template: PassDraw, vertexCount: Int, instanceCount: Int = 1, push: [UInt32] = [], root: UInt64? = nil) {
    shared = template.shared
    self.vertexCount = vertexCount
    self.instanceCount = instanceCount
    self.push = push
    self.root = root
  }
}

/// A colour target after the first (08 section 8.4): a pass has up to eight, each its own image of the same size.
public struct ExtraColourTarget: Sendable {
  public var format: ColourFormat
  public var address: UInt64
  public var clear: [Float]
  /// Its row stride in bytes, where it isn't `LinearLayout`'s.
  public var rowStride: Int?
  /// A multisampled target's writeback (08 section 8.3.2: 3, every sample to its surface, `surfaceStride` apart; 1, the average).
  public var msaa: UInt32 = 0
  public var surfaceStride: Int?
  /// Bytes from one layer to the next, for a pass of layers.
  public var layerStride = 0
  /// Its block format (08 section 8.4.3): 2 linear, 8 the 64 KiB interleaved layout.
  public var blockFormat: UInt32 = 2
  public init(format: ColourFormat, address: UInt64, clear: [Float], rowStride: Int? = nil) {
    self.format = format
    self.address = address
    self.clear = clear
    self.rowStride = rowStride
  }
}

/// A binding's element 0 in the heap: the handle (`DescriptorHeap.handle(index:)`).
public struct BindingHandle: Equatable, Sendable {
  public var set: Int
  public var binding: Int
  public var handle: UInt32
  public init(set: Int, binding: Int, handle: UInt32) {
    self.set = set
    self.binding = binding
    self.handle = handle
  }
}

/// A pass's first pre-frame shader (08 section 8.10): a fragment shader the hardware runs once for each tile before the
/// pass's draws, through a draw descriptor. It loads the target's colour from the image into the tile (it reads the
/// image through a heap of its own and writes the colour the opaque blend stores in the tile), so the pass draws over what
/// was there.
public struct FramePreload: Sendable {
  public var shader: FragmentShader
  /// The shader's heap in GPU memory (64-byte aligned) and its size in bytes, and the handles of its bindings' element 0.
  public var heapAddress: UInt64
  public var heapBytes: Int
  public var images: [BindingHandle]
  public var dummySampler: UInt32
  /// The shader's push words.
  public var push: [UInt32]
  /// Whether the target is an sRGB format (its blend descriptor decodes and encodes).
  public var isSRGB: Bool
  /// The target's integer format, for a raw target (its opaque blend names the format's own texel format).
  public var integer: IntegerColour?
  public var packed: PackedColour?
  /// The colour targets the shader loads (outputs 0 to n - 1: each an opaque blend of its own target, all of a float format).
  public var targets = 1

  public init(shader: FragmentShader, heapAddress: UInt64, heapBytes: Int, images: [BindingHandle], dummySampler: UInt32 = 0,
              push: [UInt32] = [], isSRGB: Bool = false, integer: IntegerColour? = nil, packed: PackedColour? = nil) {
    self.integer = integer
    self.packed = packed
    self.shader = shader
    self.heapAddress = heapAddress
    self.heapBytes = heapBytes
    self.images = images
    self.dummySampler = dummySampler
    self.push = push
    self.isSRGB = isSRGB
  }
}

/// The frame shaders that load the attachments a partial pass of an incrementally rendered pass stored (`IncrementalRender`): the
/// colour targets' (as `FramePreload` of the pass's own, for every colour target), and the depth and stencil planes' where it has them.
public struct IncrementalLoad: Sendable {
  public var colour: FramePreload
  public var zs: FramePreload?
  public init(colour: FramePreload, zs: FramePreload? = nil) {
    self.colour = colour
    self.zs = zs
  }
}

/// What to draw and where, as RenderPassRequest has it, with draws.
public struct DrawPassRequest: Sendable {
  /// The target's contents are loaded into the tile first (nil: the clear colour fills it).
  public var preload: FramePreload?
  /// The depth and stencil target's contents are loaded into the tile first by the second pre-frame shader (08 sections 8.2.1.1
  /// and 8.10), whose shader writes the depth (FragDepth) or the stencil (the stencil reference); nil: the clear values fill it.
  public var zsPreload: FramePreload?
  /// The pass may render incrementally (`IncrementalRender`): the frame shaders that load what its partial passes stored into
  /// the attachments. nil: a pass that outgrows the tiler heap's maximum is lost with the device.
  public var incremental: IncrementalLoad?
  /// Where the handler counts its runs (a 32-bit word the host reads); 0 for no count.
  public var incrementalCounter: UInt64 = 0
  public var width: Int
  public var height: Int
  public var format: ColourFormat
  public var colourAddress: UInt64
  public var clear: [Float]
  public var draws: [PassDraw]
  /// The descriptor heap in GPU memory (64-byte aligned) and its size in bytes; nil when no draw samples.
  public var heapAddress: UInt64?
  public var heapBytes: Int
  /// The storage images' descriptors (table 2) in GPU memory (64-byte aligned) and their size in bytes; nil when no
  /// draw names a storage image.
  public var storageAddress: UInt64?
  public var storageBytes: Int = 0
  public var heapContext: UInt64
  public var heapChunk: UInt64
  public var heapChunkBytes: UInt64
  public var geometryBuffer: UInt64
  /// The address of the group's one heap descriptor (07 section 7.4), written once and then the hardware's; zero: one in the pass's block, written afresh.
  public var heapDescriptor: UInt64 = 0
  public var tileBuffer: TileBuffer
  public var layout: RenderQueueLayout
  public var initialiseQueues: Bool
  /// Thread storage for the stack and spills of the draws' shaders (04 section 4.7.2): the one TSD of the pass covers the
  /// largest `stackBytes` of any shader, and `threadStorage` is `ThreadStorageSizing.tlsTotal` bytes at a 4096-byte
  /// aligned address (0 when no shader has a stack). `limits` are the GPU's thread limits.
  public var threadStorage: UInt64
  public var limits: ComputeLimits?
  /// The 64-bit reports of the pass's occlusion queries (06 section 6.11.1): the fragment queue zeroes each with a store
  /// and flushes the stores before its fragment work, so a report starts at zero in the GPU's own view of memory.
  public var queryReports: [UInt64] = []
  /// For a probe of the hardware (06 section 6.11.1's next experiment): where the fragment queue, after its clean flush,
  /// loads the first report through the GPU and stores the two 32-bit words it read (the report) at this address, to tell a lost update from a missing flush.
  public var queryReadback: UInt64?
  /// The pass's place in its submission's chain of steps (StepChain): both streams wait for the step before, and the fragment
  /// stream adds its one when the pass is done.
  public var chain: StepChain?
  /// Target 0's CRC table (08 section 8.6): the pass checks each tile's checksum and writes back only the tiles that changed. Only
  /// for a pass of one layer and one sample over the whole of a target's level 0, whose effective tile is 16 x 16 or more.
  public var crc: CRCTable?
  /// Where the sample patterns' table already is (`SamplePatterns.table`, 64-byte aligned): the device keeps one, and a pass then
  /// doesn't lay out its own.
  public var sampleTable: UInt64?
  /// The depth and stencil target; nil for a pass with none (PipelineState.swift).
  public var zs: ZSTarget?
  /// The colour targets after the first (08 section 8.4); with any, a pass can't keep its target's contents.
  public var extraTargets: [ExtraColourTarget] = []
  /// The colour target's row stride in bytes, where it isn't `LinearLayout`'s (a window's image, whose rows are packed).
  public var rowStride: Int?
  /// Samples of every attachment's pixel (08 section 8.3): 1, 2, 4, 8 or 16.
  public var samples: Int = 1
  /// Layers the pass draws (08 section 8.12): a descriptor group and a fragment run each, a tiler context for each eight (07 section
  /// 7.8), and the first colour target's bytes from one layer to the next.
  public var layers: Int = 1
  public var colourLayerStride = 0
  /// A multiview pass (07 section 7.8.2): bit i draws view i into layer i, in one tiler context, each draw's primitive flags naming
  /// the views; a group and a fragment run for each view in the mask only. 0 for a pass that isn't multiview (`layers` then counts).
  public var viewMask: UInt32 = 0
  /// A probe of the hardware: hand back only the last context's chunk list (the leak of 07 section 7.10), to see what shows it.
  public var finishLastContextOnly = false
  /// A probe of the pass's own time: eight 64-bit timestamps stored here as the streams run (`PassStamp`), or nil.
  public var stamps: UInt64?
  /// A probe of the recipe's own time: a clock, read at each phase's end into `RenderPass.phaseNanoseconds`.
  public var clock: (@Sendable () -> UInt64)? = nil
  /// Whether `RenderPass.build` gives each draw's records (the tests' and the probes'); without, the list is empty.
  public var wantsRecords = true
  /// The first colour target's writeback (08 section 8.3.2) and the distance between its sample surfaces.
  public var colourMSAA: UInt32 = 0
  /// The first colour target's block format (08 section 8.4.3): 2 linear, 8 the 64 KiB interleaved layout.
  public var colourBlockFormat: UInt32 = 2
  public var colourSurfaceStride: Int?
  /// Single-sample images the pass resolves colour targets into as it ends: a render-target descriptor each after the targets,
  /// in writeback mode Average (8.3.2), at the internal buffer offset of the target `of` (the tile's samples are written twice:
  /// to the target, and averaged to the resolve). The blend descriptors stay the shader's targets'.
  public var resolves: [(of: Int, target: ExtraColourTarget)] = []

  /// The most stack any shader of the pass needs.
  public var stackBytes: UInt32 {
    var most: UInt32 = 0
    var previous: PassDraw? = nil
    for d in draws {
      if let p = previous, p.shared === d.shared { continue }
      most = max(most, d.vertexShader.stackBytes, d.fragmentShader.stackBytes)
      previous = d
    }
    if let p = preload { most = max(most, p.shader.stackBytes) }
    if let p = zsPreload { most = max(most, p.shader.stackBytes) }
    if let p = incremental?.colour { most = max(most, p.shader.stackBytes) }
    if let p = incremental?.zs { most = max(most, p.shader.stackBytes) }
    return most
  }

  public init(
    width: Int, height: Int, format: ColourFormat, colourAddress: UInt64, clear: [Float] = [0, 0, 0, 1], draws: [PassDraw],
    heapAddress: UInt64? = nil, heapBytes: Int = 0, heapContext: UInt64, heapChunk: UInt64, heapChunkBytes: UInt64,
    geometryBuffer: UInt64, tileBuffer: TileBuffer = .g720, layout: RenderQueueLayout = .splitQueues, initialiseQueues: Bool = true,
    threadStorage: UInt64 = 0, limits: ComputeLimits? = nil
  ) {
    self.threadStorage = threadStorage
    self.limits = limits
    self.width = width
    self.height = height
    self.format = format
    self.colourAddress = colourAddress
    self.clear = clear
    self.draws = draws
    self.heapAddress = heapAddress
    self.heapBytes = heapBytes
    self.heapContext = heapContext
    self.heapChunk = heapChunk
    self.heapChunkBytes = heapChunkBytes
    self.geometryBuffer = geometryBuffer
    self.tileBuffer = tileBuffer
    self.layout = layout
    self.initialiseQueues = initialiseQueues
  }
}

extension RenderPass {
  /// Where the records of a draw are, for the tests: the blend descriptor, the two FAU blocks and the shaders' SPDs.
  public struct DrawRecords: Equatable, Sendable {
    public var blend: UInt64
    public var vertexFAU: UInt64
    public var fragmentFAU: UInt64
    public var vertexSPD: UInt64
    public var fragmentSPD: UInt64
    public var state: IDVSState
  }

  /// The pass's draws, laid out in GPU memory at `base`; `image.draw` is the last draw's state and `records` each.
  public static func build(
    at base: UInt64, capacity: Int, request r: DrawPassRequest, registers: CSRegisterMap, scoreboards: CSScoreboards, arch: Int = 12
  ) throws(RenderError) -> (image: RenderPassImage, records: [DrawRecords], resourceTable: UInt64) {
    guard arch >= 12, arch <= 13 else { throw .arch(arch) }
    var phaseAt = r.clock?() ?? 0
    func phase(_ k: Int) {
      guard let c = r.clock else { return }
      let now = c()
      unsafe RenderPass.phaseNanoseconds[k] &+= now &- phaseAt
      phaseAt = now
    }
    guard !r.draws.isEmpty, r.clear.count == 4, r.width >= 1, r.height >= 1, r.width <= 4096,
      r.height <= 4096, r.layers >= 1, r.layers <= 256
    else { throw .badRequest }
    guard base & 63 == 0 else { throw .descriptor(.misaligned) }
    let targetCount = 1 + r.extraTargets.count
    guard targetCount <= 8, r.preload == nil || targetCount == r.preload!.targets else { throw .badRequest }
    guard r.zsPreload == nil || r.zs != nil else { throw .badRequest }
    // A draw that shares the draw before's state (`PassDraw(sharingState:)`, the same object) shares what is made from it: its
    // depth/stencil and blend descriptors, its shader slots, and the state of its run but for its own counts and FAU blocks
    // (`sameRun`: and the inputs of its run's flags, so the draw before's run state is this one's but for its own counts and
    // blocks). Each draw is read once here; what is made from its shared state is made once for each run of draws that share it.
    var same = [Bool](repeating: false, count: r.draws.count)
    var sameRun = same
    // (The draws are read in place through a span: a copy of a draw, as an array's subscript gives, counts each of its references.)
    let ds = r.draws.span
    for n in r.draws.indices {
      let indirect = ds[n].indirect
      guard indirect != nil || (ds[n].vertexCount >= ds[n].state.minimumVertices && ds[n].instanceCount >= 1)
      else { throw .badRequest }
      guard ds[n].occlusionQuery & 7 == 0 else { throw .badRequest }
      if let i = indirect { guard i.address & 3 == 0 else { throw .badRequest } }
      if n > 0, ds[n - 1].shared === ds[n].shared {
        same[n] = true
        sameRun[n] = ds[n].occlusionQuery == ds[n - 1].occlusionQuery && ds[n].flags0Or == ds[n - 1].flags0Or
          && ds[n].flags0Clear == ds[n - 1].flags0Clear && ds[n].indices?.size == ds[n - 1].indices?.size
          && ds[n].varyingBytes == ds[n - 1].varyingBytes
      } else {
        let d = r.draws[n]
        guard d.blend.renderTarget == 0, d.extraBlends.count == targetCount - 1 else { throw .badRequest }
        // A target in mode Shader has its shader (and a draw with a shader has the constants' words in its FAU).
        func check(_ i: Int, _ b: BlendDescriptor) throws(RenderError) {
          guard b.mode == .shader else { return }
          guard let code = d.blendShaders[i], !code.isEmpty, d.fragmentShader.layout.blendConstantWord >= 0 else { throw .badRequest }
        }
        try check(0, d.blend)
        for (i, b) in d.extraBlends.enumerated() { try check(i + 1, b) }
      }
    }
    for t in r.extraTargets { guard t.clear.count == 4, t.address & 63 == 0 else { throw .badRequest } }
    guard let pattern = SamplePatterns.pattern(samples: r.samples) else { throw .badRequest }
    for v in r.resolves { guard v.of >= 0 && v.of < targetCount && v.target.address & 63 == 0 else { throw .badRequest } }
    let descriptorCount = targetCount + r.resolves.count
    guard descriptorCount <= 8 else { throw .badRequest }
    guard let plan = TilePlan.make(r.tileBuffer, bytesPerSample: [r.format.tileBytes] + r.extraTargets.map { $0.format.tileBytes }, samples: r.samples) else {
      throw .badRequest
    }
    guard let selected = HierarchyMask.select(width: r.width, height: r.height, tilePixels: plan.tilePixels, maxLevels: 4,
                                             chunkBytes: Int(r.heapChunkBytes), arch: arch)
    else { throw .badRequest }
    // The levels are named, not left to the hardware (07 section 7.6.1: 0 lets it choose): the finest is then 32 pixels, which
    // bounds what a primitive takes of the heap (IncrementalRender.mayOutgrowHeap). Those named are the ones it is taken to pick.
    let mask = selected == 0 ? HierarchyMask.estimateMask(0, tilePixels: plan.tilePixels, arch: arch) : selected
    // The thread storage descriptor of the pass: no stack, or the one the largest shader needs, packed (04 section 4.5.2).
    var tsd = LocalStorageDescriptor.none
    if r.stackBytes != 0 {
      guard r.limits != nil, r.threadStorage != 0 else { throw .needsThreadStorage }
      guard r.threadStorage & 4095 == 0 else { throw .descriptor(.misaligned) }
      tsd.tlsSize = ThreadStorageSizing.tlsField(stackBytes: r.stackBytes)
      tsd.tlsBase = r.threadStorage
      tsd.addressMode = .packed
    }

    var offset = 0
    func place(_ size: Int, _ align: Int) -> Int {
      offset = alignUp(offset, align)
      let at = offset
      offset += size
      return at
    }
    // The shared records, then each distinct shader's SPD and code, then each draw's blend and FAU blocks.
    let tsdAt = place(LocalStorageDescriptor.size, LocalStorageDescriptor.alignment)
    let zsdAt = place(DepthStencilDescriptor.size, DepthStencilDescriptor.alignment)
    // A tiler context for each eight layers, in one array (07 section 7.8), and a descriptor group for each layer (08 section 8.12).
    // The layers that have a group: every layer, or the views of the mask (at most eight on arch 10 to 13, one context).
    var layerList: [Int] = []
    if r.viewMask != 0 {
      guard r.viewMask < 1 << 8 else { throw .badRequest }
      for v in 0..<8 where r.viewMask >> UInt32(v) & 1 == 1 { layerList.append(v) }
    } else {
      layerList = Array(0..<r.layers)
    }
    let contexts = r.viewMask != 0 ? 1 : (r.layers + 7) / 8
    let tilerAt = place(TilerContext.size * contexts, TilerContext.alignment)
    let sharedHeapDescriptor = r.heapDescriptor != 0
    let heapAt = sharedHeapDescriptor ? 0 : place(TilerHeapDescriptor.size, TilerHeapDescriptor.alignment)
    let zsExtension = r.zs != nil || r.crc != nil
    let groupSize = alignUp(groupBytes + (zsExtension ? ZSTarget.size : 0) + 64 * (descriptorCount - 1), 64)
    let fbdAt = place(groupSize * layerList.count, 64)
    // A draw whose state has a depth/stencil test has a descriptor of its own.
    var drawZSDAt: [Int] = []
    func zsState(_ d: PassDraw) -> ZSDescriptorState? {
      // A shader that writes the depth takes the depth source from the shader (6.8.3), whatever the state.
      var z = d.state.depthStencil
      if r.zs != nil && d.fragmentShader.writesDepth {
        z = z ?? ZSDescriptorState()
        z!.depthFromShader = true
      }
      // A shader that writes the stencil reference gives it to the stencil test, where the test is on (6.8, word 0 `[30]`).
      if d.fragmentShader.writesStencil && z?.stencilTest == true { z!.stencilFromShader = true }
      return z
    }
    // Each draw's state, made once (a pass may have hundreds of draws).
    var zsStates: [ZSDescriptorState?] = []
    for n in r.draws.indices {
      if same[n] {
        zsStates.append(zsStates[n - 1])
        drawZSDAt.append(drawZSDAt[n - 1])
      } else {
        let z = zsState(r.draws[n])  // (one copy of the draw for each state, not each draw)
        zsStates.append(z)
        drawZSDAt.append(z != nil ? place(DepthStencilDescriptor.size, DepthStencilDescriptor.alignment) : -1)
      }
    }
    let samplesAt = r.sampleTable == nil ? place(SamplePatterns.tableBytes, 64) : -1
    let tableAt = r.heapAddress == nil && r.storageAddress == nil ? -1 : place(DescriptorHeap.tableEntries * ResourceTable.entrySize, ResourceTable.alignment)
    var shaders: [(code: [UInt64], spd: Int, at: Int)] = []
    func shaderSlot(_ code: [UInt64]) -> Int {
      for (n, s) in shaders.enumerated() where s.code == code { return n }
      let spd = place(ShaderProgramDescriptor.size, ShaderProgramDescriptor.alignment)
      shaders.append((code, spd, 0))
      return shaders.count - 1
    }
    var vslot: [Int] = []
    var fslot: [Int] = []
    for n in r.draws.indices {
      if same[n] {
        vslot.append(vslot[n - 1])
        fslot.append(fslot[n - 1])
      } else {
        vslot.append(shaderSlot(r.draws[n].vertexShader.code))
        fslot.append(shaderSlot(r.draws[n].fragmentShader.code))
      }
    }
    for n in 0..<shaders.count { shaders[n].at = place(shaders[n].code.count * 8, 128) }
    // The blend shaders (09 section 9.9): each distinct program once, 16-byte aligned, in this block.
    var blendCodes: [(code: [UInt64], at: Int)] = []
    var blendCodeAt: [[Int: Int]] = []
    for n in r.draws.indices {
      if same[n] {
        blendCodeAt.append(blendCodeAt[n - 1])
        continue
      }
      let d = r.draws[n]
      var at: [Int: Int] = [:]
      for (target, code) in d.blendShaders.sorted(by: { $0.key < $1.key }) {
        if let k = blendCodes.firstIndex(where: { $0.code == code }) {
          at[target] = blendCodes[k].at
        } else {
          let p = place(code.count * 8, 64)
          blendCodes.append((code, p))
          at[target] = p
        }
      }
      blendCodeAt.append(at)
    }
    var blendAt: [Int] = []
    var vfauAt: [Int] = []
    var ffauAt: [Int] = []
    // A draw whose vertex shader writes ViewportIndex: its viewports' transforms (ViewportTable) and its scissor array (06 section 6.2),
    // 256 boxes, so whatever byte the shader writes names one in memory.
    var viewportsAt: [Int] = []
    var scissorsAt: [Int] = []
    // (What a draw's blocks take comes from its shared state: read again only where that changes.)
    var vertexSlots = 0, fragmentSlots = 0, viewportTable = false, scissorArray = 0
    for n in r.draws.indices {
      if !same[n] {
        let d = r.draws[n]
        vertexSlots = d.vertexShader.layout.slots
        fragmentSlots = d.fragmentShader.layout.slots
        viewportTable = d.vertexShader.layout.viewportTableWord >= 0
        scissorArray = d.vertexShader.storesViewportIndex && d.state.scissorProbe >= 2 && d.state.scissorProbe <= 5 ? d.state.scissorProbe : 0
      }
      blendAt.append(same[n] ? blendAt[n - 1] : place(BlendDescriptor.size * targetCount, 64))
      vfauAt.append(place(8 * max(vertexSlots, 1), 8))
      ffauAt.append(place(8 * fragmentSlots, 8))
      viewportsAt.append(viewportTable ? place(ViewportTable.bytes, 16) : -1)
      scissorsAt.append(scissorArray != 0 ? place(ScissorArray.entries * (scissorArray == 3 ? 16 : 8), scissorArray == 4 ? 4096 : 64) : -1)
    }
    // The pre-frame shaders (08 section 8.10): the pass's own loads, and those of a partial pass's stores.
    var frame = FrameShaderBlocks(colour: r.preload, zs: r.zsPreload)
    frame.place(place)
    // Incremental rendering (IncrementalRender): on the split layout (the handler runs on the fragment queue), for a pass with no
    // resolve and no checksum table, of one tiler context.
    let incremental = r.layout == .splitQueues && r.resolves.isEmpty && r.crc == nil && r.viewMask == 0 && r.layers <= 8
      && r.incremental?.colour.targets == targetCount ? r.incremental : nil
    var spill = FrameShaderBlocks(colour: incremental?.colour, zs: incremental?.zs)
    spill.place(place)
    var patchAt = 0, handlerAt = 0
    var handlerWords: [UInt64] = []
    if incremental != nil {
      // The words of each layer's framebuffer descriptor that name the frame shaders, as they are to be once the handler has
      // run (32 bytes a layer), and the handler.
      patchAt = place(32 * layerList.count, 64)
      var layers: [IncrementalRender.Layer] = []
      for gi in 0..<layerList.count {
        layers.append(IncrementalRender.Layer(
          pointer: FramebufferParameters.taggedPointer(address: base + UInt64(fbdAt + gi * groupSize), extensionPresent: zsExtension, renderTargetCount: descriptorCount),
          source: base + UInt64(patchAt + 32 * gi), header: base + UInt64(fbdAt + gi * groupSize)))
      }
      var contextAddresses: [UInt64] = []
      for k in 0..<contexts { contextAddresses.append(base + UInt64(tilerAt + k * TilerContext.size)) }
      do throws(CSBuildError) {
        handlerWords = try IncrementalRender.handler(layers: layers, contexts: contextAddresses, counter: r.incrementalCounter, slot: tilingSlot,
                                                     registers: registers, scoreboards: scoreboards)
      } catch { throw .stream(error) }
      handlerAt = place(handlerWords.count * 8, 64)
    }
    let syncAt = r.layout == .splitQueues ? place(16, 64) : 0
    let stream0At = place(0, 64)

    func va(_ at: Int) -> UInt64 { base + UInt64(at) }

    let tiler = TilerContext(
      hierarchyMask: mask, samplePattern: pattern, firstProvokingVertex: true,
      effectiveTileLog2: plan.tileLog2, width: r.width, height: r.height, heap: sharedHeapDescriptor ? r.heapDescriptor : va(heapAt),
      geometryBuffer: r.geometryBuffer)
    let heap = TilerHeapDescriptor(chunkBytes: r.heapChunkBytes, firstChunk: r.heapChunk)
    // A target's strides: LinearLayout's of its own pixel, or its own row stride (a multiple of the pixel's bytes, 05 section 5.5.4).
    let height = r.height
    func layout(_ f: ColourFormat) -> LinearLayout { LinearLayout(width: r.width, height: r.height, bytesPerPixel: f.memoryBytes) }
    var renderTarget = RenderTargetDescriptor(
      format: r.format, internalBufferOffset: plan.offsets[0], address: r.colourAddress, rowStride: r.rowStride ?? layout(r.format).rowStride,
      surfaceStride: r.colourSurfaceStride ?? r.rowStride.map { alignUp($0 * height, 64) } ?? layout(r.format).surfaceStride,
      clearWord: 0)
    renderTarget.clear = r.format.clearWords(red: r.clear[0], green: r.clear[1], blue: r.clear[2], alpha: r.clear[3])
    renderTarget.msaa = r.colourMSAA
    renderTarget.blockFormat = r.colourBlockFormat
    // An AFBC target (08 sections 8.4.6 and 8.9): a four-byte colour, so mode R8G8B8A8 with the colour transform; a superblock
    // larger than the tile needs the clean tile write and the reverse issue order.
    let smallTile = plan.tileWidth < 16 || plan.tileHeight < 16
    func afbc(_ t: inout RenderTargetDescriptor) {
      guard t.blockFormat == 12 else { return }
      t.afbcMode = 10
      t.afbcYTR = true
      if smallTile {
        t.reverseIssueOrder = true
        t.cleanTileWrite = true
      }
    }
    afbc(&renderTarget)
    let rtAt = fbdAt + FramebufferParameters.size + (zsExtension ? ZSTarget.size : 0)
    var framebuffer = FramebufferParameters(
      width: r.width, height: r.height, sampleCountLog2: UInt32(log2Floor(UInt64(r.samples))), samplePattern: pattern,
      sampleLocations: (r.sampleTable ?? va(samplesAt)) + UInt64(SamplePatterns.blockBytes) * UInt64(pattern),
      effectiveTileLog2: plan.tileLog2, colourAllocationKiB: plan.allocationField, tiler: va(tilerAt))
    framebuffer.zs = r.zs
    let crcUsed = r.crc != nil && plan.tilePixels >= 256 && r.layers == 1 && r.viewMask == 0 && r.samples == 1
    framebuffer.crc = crcUsed
    if smallTile, framebuffer.zs?.depthAFBC == true { framebuffer.zs!.reverseIssueOrder = true }
    framebuffer.renderTargetCount = descriptorCount
    if frame.colour != nil {
      framebuffer.preFrame0Mode = frame.preFrame0Mode
      framebuffer.frameShaderDCDs = va(frame.dcdAt)
    }
    if frame.zs != nil {
      // 8.10.1: depth and stencil loads use Early ZS Always on arch 10 to 12.
      framebuffer.preFrame1Mode = frame.preFrame1Mode
      framebuffer.frameShaderDCDs = va(frame.dcdAt)
    }

    phase(0)
    var states: [IDVSState] = []
    states.reserveCapacity(r.draws.count)
    var records: [DrawRecords] = []
    var fbdPointer: UInt64 = 0
    var resourcePointer: UInt64 = 0
    do throws(DescriptorError) {
      fbdPointer = FramebufferParameters.taggedPointer(address: va(fbdAt), extensionPresent: zsExtension, renderTargetCount: descriptorCount)
      if tableAt >= 0 { resourcePointer = try ResourceTable.pointer(address: va(tableAt), entryCount: DescriptorHeap.tableEntries) }
      try frame.make(samples: r.samples, zsdAt: zsdAt, tsdAt: tsdAt, va: va)
      try spill.make(samples: r.samples, zsdAt: zsdAt, tsdAt: tsdAt, va: va)
      phase(1)
      var vertexWords = 1, fragmentWords = 0
      let ds = r.draws.span
      for n in r.draws.indices {
        // The draw before's run state, where this draw shares its state and its flags' inputs: its own FAU blocks, counts,
        // offsets and index data (read in place: the shaders' sizes are the run's, and nothing of the draw is copied).
        if sameRun[n] {
          var s = states[n - 1]
          s.vertexFAU = try FAUPointer.value(address: va(vfauAt[n]), words: vertexWords)
          if fragmentWords > 0 {
            s.fragmentFAU = try FAUPointer.value(address: va(ffauAt[n]), words: fragmentWords)
          }
          s.indexCount = UInt32(max(ds[n].vertexCount, 0))
          s.instanceCount = UInt32(max(ds[n].instanceCount, 0))
          s.indexOffset = ds[n].firstIndex
          s.vertexOffset = UInt32(bitPattern: ds[n].vertexOffset)
          s.instanceOffset = ds[n].firstInstance
          let indices = ds[n].indices
          s.indexBuffer = indices?.address ?? IDVSState().indexBuffer
          s.indexBufferSize = indices?.bytes ?? IDVSState().indexBufferSize
          states.append(s)
          if r.wantsRecords { records.append(
            DrawRecords(
              blend: va(blendAt[n]), vertexFAU: va(vfauAt[n]), fragmentFAU: va(ffauAt[n]), vertexSPD: s.vertexSPD,
              fragmentSPD: s.fragmentSPD, state: s)) }
          continue
        }
        let d = r.draws[n]
        vertexWords = max(d.vertexShader.layout.slots, 1)
        fragmentWords = d.fragmentShader.layout.slots
        var s = IDVSState()
        s.vertexFAU = try FAUPointer.value(address: va(vfauAt[n]), words: vertexWords)
        if fragmentWords > 0 {
          s.fragmentFAU = try FAUPointer.value(address: va(ffauAt[n]), words: fragmentWords)
        }
        s.blend = try BlendDescriptor.register(address: va(blendAt[n]), count: targetCount)
        s.tilerContext = va(tilerAt)
        s.fragmentSRT = resourcePointer
        // A vertex shader that samples reads the same resource table (the heap as table 1).
        if !d.vertexShader.layout.imageBindings.isEmpty || d.vertexShader.layout.dummySamplerWord >= 0 { s.vertexSRT = resourcePointer }
        s.vertexSPD = va(shaders[vslot[n]].spd)
        s.fragmentSPD = va(shaders[fslot[n]].spd)
        s.vertexTSD = va(tsdAt)
        s.fragmentTSD = va(tsdAt)
        s.indexCount = UInt32(max(d.vertexCount, 0))
        s.instanceCount = UInt32(max(d.instanceCount, 0))
        s.indexOffset = d.firstIndex
        s.vertexOffset = UInt32(bitPattern: d.vertexOffset)
        s.instanceOffset = d.firstInstance
        if let ix = d.indices {
          s.indexBuffer = ix.address
          s.indexBufferSize = ix.bytes
        }
        s.occlusionQuery = d.occlusionQuery
        s.varySize = d.varyingBytes ?? d.vertexShader.varyingBytes
        let whole = ScissorBox(width: r.width, height: r.height)
        s.scissor = d.state.scissor ?? whole
        let vp = d.state.viewport
        s.viewport = Viewport(
          rectangle: vp?.box(width: r.width, height: r.height) ?? whole, minDepth: vp?.minDepth ?? 0, maxDepth: vp?.maxDepth ?? 1)
        if scissorsAt[n] >= 0 {
          // A probe of the scissor array: the register names it; the viewport registers hold every viewport's rectangle and depth range.
          let a = ScissorArray(state: d.state, width: r.width, height: r.height)
          s.scissorArray = va(scissorsAt[n]) | UInt64(a.lengthField & 0xFF) << 56
          s.viewport = a.viewport
        } else if d.vertexShader.storesViewportIndex && d.state.scissorProbe == 6, let at = d.state.scissorArrayAddress {
          // The array somewhere of the caller's (an address whose bits 31:0 are zero: the register is also a box from (0, 0)).
          let a = ScissorArray(state: d.state, width: r.width, height: r.height)
          s.scissorArray = at | UInt64(a.lengthField & 0xFF) << 56
          s.viewport = a.viewport
        } else if d.vertexShader.storesViewportIndex && d.state.scissorProbe == 7 {
          // The first scissor's box itself (the probe makes its maximum y 256 or more: read as an array, a length byte of 1 or more).
        }
        s.depthStencil = va(zsStates[n] != nil ? drawZSDAt[n] : zsdAt)
        s.tilerFlags = PrimitiveFlags(
          mode: d.state.mode, indexType: d.indices?.size.rawValue ?? 0, lowDepthCull: d.state.depthStencil?.depthClip ?? true,
          highDepthCull: d.state.depthStencil?.depthClip ?? true, primitiveRestart: d.state.primitiveRestart,
          positionFIFOFormat: d.vertexShader.extendedRecord ? 2 : 1, viewMask: r.viewMask, secondaryShader: s.varySize > 0,
          layerIndex: d.vertexShader.writesLayer, scissorArray: d.vertexShader.storesViewportIndex && d.state.scissorProbe >= 1 && d.state.scissorProbe != 5).word
        s.primitiveSize = d.state.primitiveSize.bitPattern
        // 6.10.3: a fragment of this draw may kill an earlier one only if the draw neither reads the destination nor can
        // discard.
        var flags = DrawFlags0.colourOnly
        var readsDestination = d.blend.blend.loadDestination
        for b in d.extraBlends where b.blend.loadDestination { readsDestination = true }
        flags.allowForwardPixelToKill = !readsDestination && !d.fragmentShader.discards
        // 6.9.1 `[20]`: the shader writes the sample mask or may discard, or alpha to coverage (6.9.4).
        flags.shaderModifiesCoverage = d.fragmentShader.discards || d.fragmentShader.writesSampleMask || d.state.alphaToCoverage
        if d.state.alphaToCoverage { flags.allowForwardPixelToKill = false }
        // 6.9.1 `[19]`: rasterise at the samples of a multisampled pass.
        flags.multisample = r.samples > 1
        let triangles = d.state.mode == .triangles || d.state.mode == .triangleStrip || d.state.mode == .triangleFan
        flags.frontFaceCCW = d.state.frontFaceCCW
        flags.cullFront = triangles && d.state.cullFront
        flags.cullBack = triangles && d.state.cullBack
        if r.zs != nil {
          // 6.10.2: early or late, from the shader and the state.
          let zsd = zsStates[n]
          var storage = false
          for b in d.fragmentShader.layout.imageBindings where b.binding == 2 { storage = true }
          let ops = PixelOperations.derive(
            sw: d.fragmentShader.writesDepth || d.fragmentShader.writesStencil, wzo: (zsd?.writes ?? false) || d.occlusionQuery != 0,
            ac: d.state.alphaToCoverage, lc: d.fragmentShader.discards || d.fragmentShader.writesSampleMask || d.state.alphaToCoverage, se: storage,
            eft: d.fragmentShader.earlyFragmentTests, pass: zsd == nil || (zsd!.depthAlwaysPasses && zsd!.stencilAlwaysPasses))
          flags.pixelKill = ops.kill
          flags.zsUpdate = ops.update
          if d.fragmentShader.writesDepth || d.fragmentShader.writesStencil { flags.allowForwardPixelToKill = false }
        }
        if d.occlusionQuery != 0 {
          // 6.10.2: an active query is a write (WZO), so a shader that can alter coverage updates late. A fragment that
          // a later one kills would not be counted, so the draw is not one that kills (a count is of samples that pass).
          if d.fragmentShader.discards { flags.zsUpdate = .forceLate }
          flags.allowForwardPixelToKill = false
        }
        // 6.9.1 `[11]`: per sample where the state or the shader asks, or a blend shader runs, in a pass of more than one sample;
        // `[22]`: alpha to coverage.
        let perSample = r.samples > 1 && (d.state.perSample || d.fragmentShader.perSampleShading || !d.blendShaders.isEmpty)
        let extra: UInt32 = (perSample ? 1 << 11 : 0) | (d.state.alphaToCoverage ? 1 << 22 : 0)
        s.flags0 = (flags.word | extra | (d.occlusionQuery != 0 ? 3 << 14 : 0) | d.flags0Or) & ~d.flags0Clear
        // The render targets the fragment shader writes (06 section 6.9.2): one target, the colour output; several, the outputs' locations.
        var written: UInt32 = 1
        if targetCount > 1 {
          written = 0
          for l in d.fragmentShader.colourTargets where l >= 0 && l < targetCount { written |= 1 << UInt32(l) }
        }
        s.flags1 = DrawFlags1.word(sampleMask: d.state.sampleMask, renderTargetMask: written)
        s.flags2 = DrawFlags2.word(writeMask: written)
        states.append(s)
        if r.wantsRecords { records.append(
          DrawRecords(
            blend: va(blendAt[n]), vertexFAU: va(vfauAt[n]), fragmentFAU: va(ffauAt[n]), vertexSPD: s.vertexSPD,
            fragmentSPD: s.fragmentSPD, state: s)) }
      }
    } catch { throw .descriptor(error) }

    // The streams (02 section 2.6): the tiling phase, the draws one after the other, and the fragment phase.
    let tilingMask = UInt16(1) << UInt16(tilingSlot)
    let dataSlot = CSScoreboards.loadStoreSlot
    let syncVA = r.layout == .splitQueues ? va(syncAt) : 0
    let resourcesTiling: CSResources = .tiler | .idvs
    let fragmentSlot = r.layout == .singleQueue ? singleFragmentSlot : tilingSlot
    let fragmentMask = UInt16(1) << UInt16(fragmentSlot)

    // The probe's timestamps (`stamps`): the slot's work waited for first, where a mask is given, then the store waited for.
    func stamp(_ b: inout CSBuilder, _ k: PassStamp, after mask: UInt16 = 0) {
      guard let at = r.stamps else { return }
      if mask != 0 { b.wait(mask: mask) }
      b.move64(CSRegisterMap.firstScratch, at + UInt64(8 * k.rawValue))
      b.emit(CSInstruction.storeState(address: CSRegisterMap.firstScratch, state: .timestamp))
      b.wait(mask: b.scoreboards.slotMask(dataSlot))
    }
    func prologue(_ b: inout CSBuilder, resources: CSResources, fragment: Bool = false) {
      if r.initialiseQueues {
        b.initialiseSlotState()
        b.requestResources(resources)
      }
      if !fragment || r.chain?.fragmentWaits != false { b.startStep(r.chain) }
      b.move64(heapContextRegister, r.heapContext)
      b.emit(CSInstruction.heapSet(addressPair: heapContextRegister))
    }
    func tiling(_ b: inout CSBuilder) {
      b.emit(CSInstruction.setState(.endpointSlot, immediate: UInt32(tilingSlot)))
      b.emit(CSInstruction.heapOperation(.vertexTilerStarted))
      // Each run's registers are those the last run read but for what differs (a draw of the same pipeline: its counts and FAU).
      var last: IDVSState? = nil
      for k in 0..<contexts {
      // (Each draw's fields read in place, through a span.)
      let ds = r.draws.span
      for n in r.draws.indices {
        if k > 0 && !ds[n].vertexShader.writesLayer { continue }
        var s = states[n]
        s.tilerContext = va(tilerAt) + UInt64(k * TilerContext.size)
        s.load(into: &b, after: last)
        // An indirect draw's counts come from memory into the registers: the next draw sets them all again.
        let indirect = ds[n].indirect
        last = indirect == nil ? s : nil
        if let a = indirect {
          // The counts come from memory when the stream runs: the words land in the count registers (33 to 37) and the
          // run waits for the load (01 section 1.4.2, a load signals the load/store slot).
          b.move64(heapContextRegister, a.address)
          if ds[n].indices != nil {
            b.emit(CSInstruction.loadMultiple(base: IDVSState.Register.indexCount, address: heapContextRegister, mask: 0b11111))
          } else {
            // vertexCount, instanceCount, firstVertex, firstInstance: registers 33, 34, 36 and 37.
            b.emit(CSInstruction.loadMultiple(base: IDVSState.Register.indexCount, address: heapContextRegister, mask: 0b11011))
          }
          b.wait(mask: b.scoreboards.slotMask(dataSlot))
        }
        if indirect != nil {
          // 06 section 6.4.7: what the hardware does for a zero count is no source's to say, so the stream does not issue
          // the run for one: it branches over it when the count of vertices or indices, or of instances, is zero.
          b.emit(CSInstruction.branch(.equal, register: IDVSState.Register.indexCount, offset: 2))
          b.emit(CSInstruction.branch(.equal, register: IDVSState.Register.instanceCount, offset: 1))
        }
        b.emit(CSInstruction.runIDVS2(deferredShading: ds[n].deferredShading))
      }
      }
      b.emit(CSInstruction.finishTiling)
      b.emit(CSInstruction.heapOperation(.vertexTilerCompleted, waitMask: tilingMask, signalSlot: CSScoreboards.deferredSyncSlot))
    }
    func fragment(_ b: inout CSBuilder) {
      b.emit(CSInstruction.setState(.endpointSlot, immediate: UInt32(fragmentSlot)))
      let box = framebuffer.boundingBoxRegisters
      // A fragment run for each layer, its group's tagged pointer (08 section 8.12).
      for g in 0..<layerList.count {
        b.move64(40, fbdPointer + UInt64(g * groupSize))
        b.move32(42, box.min)
        b.move32(43, box.max)
        b.emit(CSInstruction.runFragment())
      }
      // 01 section 1.9.7, 07 section 7.10: each context's chunk list goes back by a FINISH_FRAGMENT of its own, from context 0 up,
      // with that context's completed top and bottom. One context: its FINISH_FRAGMENT bumps the fragment-completed counter; several:
      // none does, and one HEAP_OPERATION after them does. Every one waits only for the pass's runs and signals the finish slot:
      // none may wait on the slot it signals (01 section 1.11; a chain that did stalled the queue for 5 s on the board).
      let only = r.finishLastContextOnly ? [contexts - 1] : Array(0..<contexts)
      for k in only {
        b.move64(completedAddressRegister, va(tilerAt) + UInt64(k * TilerContext.size + TilerContext.completedOffset))
        b.emit(CSInstruction.loadMultiple(base: completedTopRegister, address: completedAddressRegister, mask: 0xF))
        b.wait(mask: b.scoreboards.slotMask(dataSlot))
        b.emit(CSInstruction.finishFragment(
          firstChunkPair: completedTopRegister, lastChunkPair: completedBottomRegister, incrementFragmentCompleted: only.count == 1,
          waitMask: fragmentMask, signalSlot: finishSlot))
      }
      if only.count > 1 {
        b.emit(CSInstruction.heapOperation(.fragmentCompleted, waitMask: fragmentMask, signalSlot: finishSlot))
      }
    }
    func tail(_ b: inout CSBuilder) { b.stepTail(r.chain) }
    // 06 section 6.11.1 item 3: a query's report is zeroed by a store on the fragment queue, followed by a flush of
    // stores, before the pass's fragment work; the clean flush of the tail after it hands the count to the CPU.
    func zeroReports(_ b: inout CSBuilder) {
      guard !r.queryReports.isEmpty else { return }
      let address = 72  // the completed-chunk registers (72 to 77), which the fragment run loads after this
      b.move32(address + 2, 0)
      b.move32(address + 3, 0)
      for report in r.queryReports {
        b.move64(address, report)
        b.emit(CSInstruction.storeMultiple(base: address + 2, address: address, mask: 0b11))
        b.wait(mask: b.scoreboards.slotMask(dataSlot))
      }
      b.cleanCachesForHost()
    }

    func readbackReport(_ b: inout CSBuilder) {
      guard let into = r.queryReadback, let report = r.queryReports.first else { return }
      let address = 72  // the completed-chunk registers (72 to 77), which the fragment run loads after this
      b.move64(address, report)
      b.emit(CSInstruction.loadMultiple(base: address + 4, address: address, mask: 0b11))
      b.wait(mask: b.scoreboards.slotMask(dataSlot))
      b.move64(address + 2, into)
      b.emit(CSInstruction.storeMultiple(base: address + 4, address: address + 2, mask: 0b11))
      b.wait(mask: b.scoreboards.slotMask(dataSlot))
      b.cleanCachesForHost()
    }

    phase(2)
    var streams: [CSStream] = []
    var b0 = CSBuilder(address: va(stream0At), capacityBytes: max(capacity - stream0At, 0), registers: registers,
                       scoreboards: scoreboards)
    if r.layout == .singleQueue {
      stamp(&b0, .tilingStream)
      prologue(&b0, resources: resourcesTiling | .fragment)
      stamp(&b0, .tilingStart)
      tiling(&b0)
      b0.wait(mask: tilingMask | b0.scoreboards.slotMask(CSScoreboards.deferredSyncSlot))
      stamp(&b0, .tiled)
      stamp(&b0, .fragmentStart)
      zeroReports(&b0)
      fragment(&b0)
      stamp(&b0, .finished, after: b0.scoreboards.slotMask(finishSlot))
      tail(&b0)
      stamp(&b0, .cleaned)
      readbackReport(&b0)
      b0.endStep(r.chain)
      let s0: CSStream
      do throws(CSBuildError) { s0 = try b0.finish() } catch { throw .stream(error) }
      streams = [s0]
    } else {
      stamp(&b0, .tilingStream)
      prologue(&b0, resources: resourcesTiling)
      stamp(&b0, .tilingStart)
      tiling(&b0)
      stamp(&b0, .tiled, after: tilingMask | b0.scoreboards.slotMask(CSScoreboards.deferredSyncSlot))
      b0.move64(syncAddressRegister, syncVA)
      b0.move64(syncValueRegister, 1)
      b0.emit(CSInstruction.syncAdd64(address: syncAddressRegister, value: syncValueRegister, waitMask: tilingMask,
                                      signalSlot: CSScoreboards.deferredSyncSlot, scope: .group))
      // The tiling stream writes nothing the host reads (the polygon lists are the fragment work's, through the L2): it drains,
      // and the fragment stream's tail cleans for both.
      b0.waitAll()
      let s0: CSStream
      do throws(CSBuildError) { s0 = try b0.finish() } catch { throw .stream(error) }
      let stream1At = alignUp(stream0At + s0.size, 64)
      var b1 = CSBuilder(address: va(stream1At), capacityBytes: max(capacity - stream1At, 0), registers: registers,
                         scoreboards: scoreboards)
      stamp(&b1, .fragmentStream)
      prologue(&b1, resources: .fragment, fragment: true)
      b1.move64(syncAddressRegister, syncVA)
      b1.move64(syncValueRegister, 1)
      zeroReports(&b1)
      if incremental != nil {
        // The handler (02 section 2.7.3): its run's bounding box set first, then registered for the wait on the tiling (the
        // vertex/tiler queue may start the next pass and raise another out-of-memory before this queue has laid out its pass:
        // an exception raised with no handler registered stays pending), and unregistered after it.
        let box = framebuffer.boundingBoxRegisters
        b1.move32(42, box.min)
        b1.move32(43, box.max)
        b1.move64(IncrementalRender.handlerAddressRegister, va(handlerAt))
        b1.move32(IncrementalRender.handlerLengthRegister, UInt32(handlerWords.count * 8))
        b1.emit(CSInstruction.setExceptionHandler(type: IncrementalRender.tilerOutOfMemory, address: IncrementalRender.handlerAddressRegister,
                                                  size: IncrementalRender.handlerLengthRegister))
      }
      b1.emit(CSInstruction.syncWait64(address: syncAddressRegister, reference: syncValueRegister, condition: .greater))
      if incremental != nil {
        b1.move64(IncrementalRender.handlerAddressRegister, 0)
        b1.move32(IncrementalRender.handlerLengthRegister, 0)
        b1.emit(CSInstruction.setExceptionHandler(type: IncrementalRender.tilerOutOfMemory, address: IncrementalRender.handlerAddressRegister,
                                                  size: IncrementalRender.handlerLengthRegister))
      }
      stamp(&b1, .fragmentStart)
      fragment(&b1)
      stamp(&b1, .finished, after: b1.scoreboards.slotMask(finishSlot))
      tail(&b1)
      stamp(&b1, .cleaned)
      readbackReport(&b1)
      b1.endStep(r.chain)
      let s1: CSStream
      do throws(CSBuildError) { s1 = try b1.finish() } catch { throw .stream(error) }
      streams = [s0, s1]
    }

    let total = (streams.count == 2 ? Int(streams[1].address - base) : stream0At) + (streams.last?.size ?? 0)
    guard total <= capacity else { throw .noRoom(needed: total, capacity: capacity) }

    phase(3)
    // The block's bytes.
    var m = MemoryImage()
    m.extend(to: total)
    do throws(DescriptorError) {
      m.store(words: tsd.words, at: tsdAt)
      m.store(words: DepthStencilDescriptor.disabled, at: zsdAt)
      for k in 0..<contexts {
        var t = tiler
        t.layerCount = r.viewMask != 0 ? (layerList.last ?? 0) + 1 : min(8, r.layers - 8 * k)
        t.layerOffset = -8 * k
        m.store(words: try t.words(), at: tilerAt + k * TilerContext.size)
      }
      if !sharedHeapDescriptor { m.store(words: try heap.words(), at: heapAt) }
      for (gi, l) in layerList.enumerated() {
      let g = gi * groupSize
      var layerFramebuffer = framebuffer
      layerFramebuffer.internalLayerIndex = UInt32(l % 8)
      layerFramebuffer.frameArgument = UInt64(l)
      layerFramebuffer.tiler = va(tilerAt) + UInt64((l / 8) * TilerContext.size)
      m.store(words: try layerFramebuffer.words(), at: fbdAt + g)
      if incremental != nil {
        var loading = layerFramebuffer
        loading.preFrame0Mode = spill.preFrame0Mode
        loading.preFrame1Mode = spill.preFrame1Mode
        loading.frameShaderDCDs = va(spill.dcdAt)
        m.store(words: Array(try loading.words()[0..<8]), at: patchAt + 32 * gi)
      }
      if zsExtension {
        var ext = try r.zs?.words(layer: l) ?? [UInt32](repeating: 0, count: 16)
        if crcUsed, let c = r.crc {
          let clears = [renderTarget.clear] + r.extraTargets.map { t in
            t.format.clearWords(red: t.clear[0], green: t.clear[1], blue: t.clear[2], alpha: t.clear[3])
          }
          for (i, w) in c.words(emptyWord: CRCTable.emptyWord(clears: clears, counter: c.counter)).enumerated() { ext[i] |= w }
        }
        m.store(words: ext, at: fbdAt + g + FramebufferParameters.size)
      }
      var layerTarget = renderTarget
      layerTarget.address += UInt64(l * r.colourLayerStride)
      m.store(words: try layerTarget.words(), at: rtAt + g)
      for (i, t) in r.extraTargets.enumerated() {
        var extra = RenderTargetDescriptor(
          format: t.format, internalBufferOffset: plan.offsets[i + 1], address: t.address, rowStride: t.rowStride ?? layout(t.format).rowStride,
          surfaceStride: t.surfaceStride ?? t.rowStride.map { alignUp($0 * height, 64) } ?? layout(t.format).surfaceStride, clearWord: 0)
        extra.clear = t.format.clearWords(red: t.clear[0], green: t.clear[1], blue: t.clear[2], alpha: t.clear[3])
        extra.msaa = t.msaa
        extra.blockFormat = t.blockFormat
        afbc(&extra)
        extra.address += UInt64(l * t.layerStride)
        m.store(words: try extra.words(), at: rtAt + g + 64 * (i + 1))
      }
      // The resolves: the tile of target `of`, averaged into a single-sample image (8.3.2).
      for (k, v) in r.resolves.enumerated() {
        let t = v.target
        let clear = v.of == 0 ? r.clear : r.extraTargets[v.of - 1].clear
        var resolve = RenderTargetDescriptor(
          format: t.format, internalBufferOffset: plan.offsets[v.of], address: t.address, rowStride: t.rowStride ?? layout(t.format).rowStride,
          surfaceStride: t.surfaceStride ?? t.rowStride.map { alignUp($0 * height, 64) } ?? layout(t.format).surfaceStride, clearWord: 0)
        resolve.clear = t.format.clearWords(red: clear[0], green: clear[1], blue: clear[2], alpha: clear[3])
        resolve.msaa = 1
        resolve.blockFormat = t.blockFormat
        resolve.address += UInt64(l * t.layerStride)
        m.store(words: try resolve.words(), at: rtAt + g + 64 * (targetCount + k))
      }
      }
      for n in r.draws.indices where !same[n] { if let z = zsStates[n] { m.store(words: z.words, at: drawZSDAt[n]) } }
      if tableAt >= 0 {
        m.store(
          bytes: try DescriptorHeap.resourceTable(
            textures: r.heapAddress.map { ($0, r.heapBytes) }, storage: r.storageAddress.map { ($0, r.storageBytes) }),
          at: tableAt)
      }
    } catch { throw .descriptor(error) }
    if samplesAt >= 0 { m.store(bytes: SamplePatterns.table(), at: samplesAt) }
    frame.store(into: &m)
    spill.store(into: &m)
    for s in shaders { m.store(words: s.code, at: s.at) }
    for b in blendCodes { m.store(words: b.code, at: b.at) }
    for n in r.draws.indices {
      // (Read in place through the span, but for a draw whose blends are its own.)
      let vp = ds[n].state.viewport ?? DrawViewport(x: 0, y: 0, width: Float(r.width), height: Float(r.height))
      let viewport = ViewportTransform(x: vp.x, y: vp.y, width: vp.width, height: vp.height, minDepth: vp.minDepth, maxDepth: vp.maxDepth)
      // The blocks are stored in place (the vertex shader's nonPerspective, base vertex and base instance words are zero, as
      // `block` leaves them for a draw that gives none).
      ds[n].vertexShader.layout.store(into: &m, at: vfauAt[n], viewport: viewport, push: ds[n].push, root: ds[n].root, images: ds[n].images, dummySampler: ds[n].dummySampler,
                      viewportTable: viewportsAt[n] >= 0 ? va(viewportsAt[n]) : 0)
      if viewportsAt[n] >= 0 {
        var transforms: [ViewportTransform] = []
        for k in 0..<max(ds[n].state.viewports.count, 1) {
          let v = (k < ds[n].state.viewports.count ? ds[n].state.viewports[k] : nil) ?? DrawViewport(x: 0, y: 0, width: Float(r.width), height: Float(r.height))
          transforms.append(ViewportTransform(x: v.x, y: v.y, width: v.width, height: v.height, minDepth: v.minDepth, maxDepth: v.maxDepth))
        }
        m.store(words: ViewportTable.words(transforms), at: viewportsAt[n])
      }
      if scissorsAt[n] >= 0 { m.store(words: ScissorArray(state: ds[n].state, width: r.width, height: r.height).words(stride: ds[n].state.scissorProbe == 3 ? 16 : 8), at: scissorsAt[n]) }
      ds[n].fragmentShader.layout.store(into: &m, at: ffauAt[n], push: ds[n].push, root: ds[n].root, images: ds[n].images, dummySampler: ds[n].dummySampler,
                                    blendConstants: ds[n].blendConstants)
      // Its blend descriptors are the draw before's (`same`).
      if same[n] { continue }
      let d = r.draws[n]
      func withShader(_ b: BlendDescriptor, _ target: Int) -> [UInt32] {
        var b = b
        if b.mode == .shader, let p = blendCodeAt[n][target] { b.shaderAddress = UInt32(truncatingIfNeeded: va(p)) }
        return b.words
      }
      m.store(words: withShader(d.blend, 0), at: blendAt[n])
      // A target the shader doesn't write has a descriptor that is off (09 section 9.3).
      for (i, b) in d.extraBlends.enumerated() {
        var written = false
        for l in d.fragmentShader.colourTargets where l == i + 1 { written = true }
        m.store(words: written ? withShader(b, i + 1) : [0, 0, 3, 0], at: blendAt[n] + BlendDescriptor.size * (i + 1))
      }
    }
    for (n, s) in shaders.enumerated() {
      // Each shader's program descriptor: the stage of the draws that use it.
      // (The last draw that uses it says, as each draw of a shader has the same; found from the end, not by a walk of every draw.)
      var stage = ShaderProgramDescriptor.Stage.vertex
      var cls = RegisterClass.r64
      var preload: UInt16 = 0
      var helpers = false
      var k = r.draws.count - 1
      while k >= 0 {
        if fslot[k] == n {
          stage = .fragment
          cls = r.draws[k].fragmentShader.registerClass
          preload = r.draws[k].fragmentShader.preloadMask
          helpers = r.draws[k].fragmentShader.requiresHelpers
          break
        }
        if vslot[k] == n {
          stage = .vertex
          cls = r.draws[k].vertexShader.registerClass
          preload = r.draws[k].vertexShader.preloadMask
          break
        }
        k -= 1
      }
      let spd = ShaderProgramDescriptor(
        stage: stage, registerClass: cls, preloadMask: preload, binary: va(s.at), coverageBitmaskType: stage == .fragment ? 1 : 0,
        requiresHelperThreads: helpers)
      m.store(words: spd.words, at: s.spd)
    }
    if r.layout == .splitQueues { m.store(UInt64(1), at: syncAt) }
    if incremental != nil { m.store(words: handlerWords, at: handlerAt) }
    for s in streams { m.store(words: s.words, at: Int(s.address - base)) }

    phase(4)
    let last = states[states.count - 1]
    var image = RenderPassImage(
      memory: m, base: base, streams: streams, plan: plan, hierarchyMask: mask, tilerContext: va(tilerAt),
      heapDescriptor: sharedHeapDescriptor ? r.heapDescriptor : va(heapAt), framebuffer: va(fbdAt), renderTarget: va(rtAt),
      sampleTable: r.sampleTable ?? va(samplesAt), blend: va(blendAt[0]), depthStencil: va(zsdAt), vertexTable: 0,
      vertexShader: va(shaders[vslot[vslot.count - 1]].at), fragmentShader: va(shaders[fslot[fslot.count - 1]].at),
      vertexSPD: last.vertexSPD, fragmentSPD: last.fragmentSPD, localStorage: va(tsdAt), syncObject: syncVA, draw: last,
      fragmentPointer: fbdPointer)
    if incremental != nil {
      image.incrementalHandler = va(handlerAt)
      image.incrementalHandlerBytes = handlerWords.count * 8
      image.incrementalPatch = va(patchAt)
    }
    return (image, records, resourcePointer)
  }
}

/// The probe's timestamps of a pass (`DrawPassRequest.stamps`), by index: when each stream began, when its chain wait (and
/// the tiling stream's resources) let it start, the tiling's end, the fragment stream's start after its wait for the tiling,
/// the fragment work's end with its chunks handed back, and the tail's clean.
extension RenderPass {
  /// The probe's phases (`DrawPassRequest.clock`): validation and placement, the pre-frame shaders' records, the draws' run
  /// states, the streams, the block's bytes.
  nonisolated(unsafe) public static var phaseNanoseconds: [UInt64] = [0, 0, 0, 0, 0]
}

public enum PassStamp: Int, CaseIterable, Sendable {
  case tilingStream, tilingStart, tiled, fragmentStream, fragmentStart, finished, cleaned
}
