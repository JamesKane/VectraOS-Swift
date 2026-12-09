// SPDX-License-Identifier: BSD-3-Clause

// Incremental rendering (valhall 02 section 2.7): a pass whose polygon lists outgrow the tiler heap's last chunk is not lost.
// When the heap has no chunk to grant (panthor 08 section 8.4.3), the firmware runs a handler the fragment queue registered
// (SET_EXCEPTION_HANDLER, type 2). The handler renders what has been tiled so far into the attachments (a fragment run of the
// pass's own framebuffer descriptors), hands the heap chunks that run read back by FINISH_FRAGMENT, zeroes the tiler context's
// polygon-list and completed words, and makes the pass's framebuffer descriptors load from the attachments (it patches the
// words that name the frame shaders), so that the next call, and the pass's own run at the end, continue from what was
// stored. The tiler goes on with an empty list and the chunks returned.
//
// The recipe is the reference's, simplified for a pass the driver lays out itself: the descriptors the handler runs are the
// pass's (the first call runs them as built, the patch makes every later run a loading one), so no scratch descriptor and no
// per-queue context are needed, and the handler is laid out in the pass's own block with the addresses it needs.

public enum IncrementalRender {
  /// SET_EXCEPTION_HANDLER's type for the tiler running out of memory (01 section 1.4.5).
  public static let tilerOutOfMemory: UInt8 = 2
  /// The registers the handler uses: the fragment run's pointer (40; the bounding box's registers 42 and 43 are the stream's
  /// and stay), the pass-end code's own pairs (72 to 77), and, from 16 up (the fragment queue stages nothing there), the
  /// patch's eight words, a zero pair, the flush's id, and the pair and length SET_EXCEPTION_HANDLER names (set afresh by the
  /// stream each time). The stream's wait on the tiling keeps 68 to 71, which the handler never touches.
  static let handlerAddressRegister = 28
  static let handlerLengthRegister = 30
  static let patchRegister = 16
  static let zeroRegister = 24
  static let flushRegister = 26
  static let framebufferRegister = 40

  /// The finest bin of any mask a draw pass names (07 section 7.6.1; RenderPassDraws): a primitive is recorded at one enabled
  /// level, so it has an entry in at most the bins of this size.
  public static let finestBinPixels = 32
  /// What a primitive's entry in a bin is taken to cost of the heap at most, and a vertex's records (its position and up to 64
  /// varying components, 07 section 7.12).
  static let entryBytes: UInt64 = 256
  static let vertexBytes: UInt64 = 512

  /// The primitives `vertices` vertices (or indices) of one instance make.
  public static func primitives(_ mode: DrawMode, vertices: Int) -> Int {
    switch mode {
    case .points: return max(vertices, 0)
    case .lines: return max(vertices, 0) / 2
    case .lineStrip: return max(vertices - 1, 0)
    case .triangles: return max(vertices, 0) / 3
    case .triangleStrip, .triangleFan: return max(vertices - 2, 0)
    }
  }

  /// Whether a pass of `primitives` primitives and `vertices` vertices, over a target of `bins` bins of the finest size, may need more
  /// of the heap than `heapBytes`: an upper bound (every primitive in every bin), so a pass that cannot outgrow the heap keeps
  /// the short pass it was, and no pass that can is left out.
  public static func mayOutgrowHeap(primitives: UInt64, vertices: UInt64, bins: UInt64, heapBytes: UInt64, draws: Int) -> Bool {
    // A pass of many draws is taken whatever its size: each draw's state and each hierarchy level's block are in the lists too.
    if draws >= 4096 { return true }
    let (entries, o1) = primitives.multipliedReportingOverflow(by: max(bins, 1))
    let (lists, o2) = entries.multipliedReportingOverflow(by: entryBytes)
    let (records, o3) = vertices.multipliedReportingOverflow(by: vertexBytes)
    let (need, o4) = lists.addingReportingOverflow(records)
    return o1 || o2 || o3 || o4 || need >= heapBytes
  }

  /// One layer of the pass: its framebuffer group's tagged pointer (the run), where the 32 bytes of header words that load from
  /// the attachments are (`source`), and where the pass's own header words are (`header`).
  public struct Layer: Equatable, Sendable {
    public var pointer: UInt64
    public var source: UInt64
    public var header: UInt64
    public init(pointer: UInt64, source: UInt64, header: UInt64) {
      self.pointer = pointer
      self.source = source
      self.header = header
    }
  }

  /// The handler's words, for a pass whose tiler contexts are at `contexts` (07 section 7.8) and whose layers are `layers`; it
  /// runs on the fragment slot `slot`. `scoreboards` gives the slot masks.
  public static func handler(layers: [Layer], contexts: [UInt64], counter: UInt64 = 0, slot: Int, registers: CSRegisterMap,
                             scoreboards: CSScoreboards) throws(CSBuildError) -> [UInt64] {
    var b = CSBuilder(address: 0, capacityBytes: 1 << 16, registers: registers, scoreboards: scoreboards)
    let loadStore = scoreboards.slotMask(CSScoreboards.loadStoreSlot)
    // A count of the runs, in memory the device keeps and the host reads (a 32-bit word at `counter`): the running check that a
    // pass really was rendered in parts.
    if counter != 0 {
      b.move64(RenderPass.completedAddressRegister, counter)
      b.emit(CSInstruction.loadMultiple(base: patchRegister, address: RenderPass.completedAddressRegister, mask: 1))
      b.wait(mask: loadStore)
      b.emit(CSInstruction.add32(dst: patchRegister, src: patchRegister, immediate: 1))
      b.emit(CSInstruction.storeMultiple(base: patchRegister, address: RenderPass.completedAddressRegister, mask: 1))
      b.wait(mask: loadStore)
    }
    b.emit(CSInstruction.setState(.endpointSlot, immediate: UInt32(slot)))
    // Each layer's fragment run, over the pass's whole bounding box (registers 42 and 43, set by the stream before it
    // registered the handler).
    for l in layers {
      b.move64(framebufferRegister, l.pointer)
      b.emit(CSInstruction.runFragment())
    }
    // The runs finish before their chunks go back, and before the descriptors change under them.
    b.wait(mask: scoreboards.rotatingSlots)
    // 01 section 1.9.7: each context's chunk list goes back by a FINISH_FRAGMENT of its own, counting nothing (the pass's own
    // does), and its polygon-list pointer and completed words are zeroed (02 section 2.7.4 step 3) so the pass's last
    // FINISH_FRAGMENT doesn't release them again.
    b.move64(zeroRegister, 0)
    for c in contexts {
      b.move64(RenderPass.completedAddressRegister, c + UInt64(TilerContext.completedOffset))
      b.emit(CSInstruction.loadMultiple(base: RenderPass.completedTopRegister, address: RenderPass.completedAddressRegister, mask: 0xF))
      b.wait(mask: loadStore)
      b.emit(CSInstruction.finishFragment(
        firstChunkPair: RenderPass.completedTopRegister, lastChunkPair: RenderPass.completedBottomRegister,
        incrementFragmentCompleted: false))
      b.move64(RenderPass.completedAddressRegister, c)
      b.emit(CSInstruction.storeMultiple(base: zeroRegister, address: RenderPass.completedAddressRegister, offset: 0, mask: 0b11))
      b.emit(CSInstruction.storeMultiple(base: zeroRegister, address: RenderPass.completedAddressRegister,
                                         offset: Int16(TilerContext.completedOffset), mask: 0b11))
      b.emit(CSInstruction.storeMultiple(base: zeroRegister, address: RenderPass.completedAddressRegister,
                                         offset: Int16(TilerContext.completedOffset + 8), mask: 0b11))
      b.wait(mask: loadStore)
    }
    // The pass's descriptors load from the attachments from now on: the words that name the frame shaders, copied (the same
    // words every call, so no count of calls is needed).
    for l in layers {
      b.move64(RenderPass.completedAddressRegister, l.source)
      b.emit(CSInstruction.loadMultiple(base: patchRegister, address: RenderPass.completedAddressRegister, mask: 0xFF))
      b.wait(mask: loadStore)
      b.move64(RenderPass.completedAddressRegister, l.header)
      b.emit(CSInstruction.storeMultiple(base: patchRegister, address: RenderPass.completedAddressRegister, mask: 0xFF))
      b.wait(mask: loadStore)
    }
    // What the runs stored is read through the texture unit's caches by the next pass: they are invalidated (02 section 2.7.4
    // step 6).
    b.move32(flushRegister, 0)
    b.emit(CSInstruction.flushCache2(l2: .none, lsc: .none, other: .invalidate, flushIDRegister: flushRegister,
                                     signalSlot: CSScoreboards.loadStoreSlot))
    b.wait(mask: loadStore)
    return try b.finish().words
  }
}
