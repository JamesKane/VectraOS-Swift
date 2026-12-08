// SPDX-License-Identifier: BSD-3-Clause

// bin/vpu's hardware binding: the two register windows as the engine's
// register files, memory the engine reads (pinned, write-combining where the
// engine isn't coherent), a session's firmware in it, and the boot handshake.
//
// Everything the engine reads is pinned memory the CPU writes through a
// write-combining mapping (linlon-vpu 02 section 2.6): no cache maintenance,
// only a barrier before a store that tells the engine to look.

import CroiMMIO
import DriverHost
import Sys

/// A step that failed, and why.
struct StepFailed: Error {
  let step: String
  let text: String
}

/// One register window (the RCSU's or the engine's).
final class Window: VPURegisterFile, @unchecked Sendable {
  let regs: Registers
  init(_ regs: consuming Registers) { self.regs = regs }
  func load32(_ offset: Int) -> UInt32 { regs.load32(offset) }
  func store32(_ offset: Int, _ value: UInt32) { regs.store32(offset, value) }
  func barrier() { croi_dma_barrier() }
}

struct DeviceClock: VPUClock {
  func now() -> Int64 { Clock.monotonic() }
  func pause(nanoseconds: Int64) {
    // A short wait spins: a sleep is at least a timer's tick.
    if nanoseconds >= 200_000 { sleep(until: Clock.monotonic() + nanoseconds) }
  }
}

/// Memory the engine reads, pinned and zeroed: its CPU address and the address the engine uses.
struct Block {
  let address: UInt
  let bus: UInt64
  let size: Int

  init(_ memory: PinnedMemory, bytes: Int) throws(Status) {
    let (pointer, bus) = try unsafe memory.allocate(bytes: bytes)
    address = unsafe UInt(bitPattern: pointer)
    self.bus = bus
    size = (bytes + 4095) & ~4095
  }

  func free(_ memory: PinnedMemory) { memory.release(bus: bus) }

  /// `count` bytes of `bytes` from the start, at `offset` in the block.
  func write(_ bytes: [UInt8], count: Int, at offset: Int) {
    precondition(count >= 0 && count <= bytes.count && offset >= 0 && offset + count <= size)
    if count == 0 { return }
    bytes.withUnsafeBytes { source in
      unsafe UnsafeMutableRawPointer(bitPattern: address + UInt(offset))!.copyMemory(from: source.baseAddress!, byteCount: count)
    }
  }
}

/// A page (or more) of the queues' shared memory, a word at a time, each access one volatile load or store.
final class WordPage: VPUWordMemory, @unchecked Sendable {
  let address: UInt
  init(_ address: UInt) { self.address = address }
  func load32(_ offset: Int) -> UInt32 { croi_mmio_read32(UInt64(address) + UInt64(offset)) }
  /// Every store before is complete first: a register write is what lets the engine look at memory, and it doesn't
  /// snoop the CPU's buffers (linlon-vpu 02 section 2.6).
  func store32(_ offset: Int, _ value: UInt32) {
    croi_dma_complete()
    croi_mmio_write32(UInt64(address) + UInt64(offset), value)
  }
  func barrier() { croi_dma_barrier() }
}

/// Table pages out of one pinned block, handed out in order.
final class TableStore {
  let block: Block
  var used = 0
  init(block: Block) { self.block = block }
  var pages: Int { block.size / 4096 }
}

struct TablePool: VPUTableMemory {
  let store: TableStore
  mutating func allocateTable() -> (physical: UInt64, address: UInt)? {
    guard store.used < store.pages else { return nil }
    let i = store.used
    store.used += 1
    return (store.block.bus + UInt64(i) * 4096, store.block.address + UInt(i) * 4096)
  }
}

/// What the firmware asked the host to allocate: its backing, mapped from the start of its range.
struct Allocation {
  var address: UInt32
  var maximum: UInt32
  var region: Int
  var mapped: Int  // pages
  var blocks: [Block]
}

/// A session: one codec's firmware in its own address space, its queues, its tables and what the firmware allocated.
final class Session {
  let memory: PinnedMemory
  let image: VPUFirmwareImage
  let sizes: VPUSessionSizes
  var blocks: [Block] = []
  var table: VPUPageTable<TablePool>
  var channel: VPUChannel<WordPage, WordPage>
  var inputChannel: VPUChannel<WordPage, WordPage>
  var outputChannel: VPUChannel<WordPage, WordPage>
  let rpc: WordPage
  let printBuffer: WordPage
  var regions: [VPUVARegion]
  var allocations: [Allocation] = []
  var printLines: [String] = []
  var rpcCalls = 0
  var rpcFailures = 0
  /// What the firmware asked for, in order (an allocation's region, size and maximum; resizes and frees), for the status:
  /// the first 40.
  var allocationLog: [String] = []

  /// The memory, the tables and the queues of a session of `image` on the cores in `coreMask`; `file` is the image's
  /// bytes. `firstPage` maps a zero page at each instance's base (VPUSessionMap).
  init(memory: PinnedMemory, file: [UInt8], image: VPUFirmwareImage, coreMask: UInt8, firstPage: Bool) throws(StepFailed) {
    let sizes = VPUSessionSizes(image: image, coreMask: coreMask)
    var made: [Block] = []
    do throws(StepFailed) {
      let text = try Session.block(memory, sizes.textPages * 4096, "the text", &made)
      text.write(file, count: image.textLength, at: 0)
      var privates: [UInt64] = []
      for _ in sizes.instances {
        privates.append(sizes.privatePages > 0 ? try Session.block(memory, sizes.privatePages * 4096, "private BSS", &made).bus : 0)
      }
      let shared = try Session.block(memory, max(sizes.sharedPages, 1) * 4096, "shared BSS", &made)
      let comm = try Session.block(memory, sizes.communicationPages * 4096, "the queues", &made)
      let printBlock = try Session.block(memory, sizes.printPages * 4096, "the print buffer", &made)
      let zero = try Session.block(memory, 4096, "a zero page", &made)
      let tables = try Session.block(memory, 64 * 4096, "the page tables", &made)
      let store = TableStore(block: tables)
      var built: VPUPageTable<TablePool>
      do throws(VPUMapError) {
        built = try VPUPageTable(memory: TablePool(store: store))
        try VPUSessionMap.map(
          into: &built, image: image, sizes: sizes,
          memory: VPUSessionMemory(
            text: text.bus, privateBSS: privates, shared: shared.bus, communication: comm.bus, print: printBlock.bus,
            zeroPage: zero.bus),
          firstPage: firstPage)
      } catch {
        throw StepFailed(step: "firmware", text: "the page tables: \(error)")
      }
      var pages: [WordPage] = []
      for i in 0..<sizes.communicationPages { pages.append(WordPage(comm.address + UInt(4096 * i))) }
      let region0 = VPUAddressMap.region(0, protocolMajor: image.protocolMajor)!
      let region1 = VPUAddressMap.region(1, protocolMajor: image.protocolMajor)!
      self.memory = memory
      self.image = image
      self.sizes = sizes
      self.table = built
      self.channel = VPUChannel(host: pages[0], firmware: pages[1], checksums: image.wantsChecksums)
      self.inputChannel = VPUChannel(host: pages[2], firmware: pages[3], checksums: image.wantsChecksums)
      self.outputChannel = VPUChannel(host: pages[4], firmware: pages[5], checksums: image.wantsChecksums)
      self.rpc = pages[6]
      self.printBuffer = WordPage(printBlock.address)
      self.regions = [VPUVARegion(start: region0.start, end: region0.end), VPUVARegion(start: region1.start, end: region1.end)]
      self.blocks = made
    } catch {
      for b in made { b.free(memory) }
      throw error
    }
  }

  static func block(_ memory: PinnedMemory, _ bytes: Int, _ what: String, _ made: inout [Block]) throws(StepFailed) -> Block {
    do throws(Status) {
      let b = try Block(memory, bytes: bytes)
      made.append(b)
      return b
    } catch {
      throw StepFailed(step: "firmware", text: "no memory for \(what) (\(bytes) bytes, status \(error.rawValue))")
    }
  }

  var rootDescriptor: UInt32 { VPUPageTableEntry.rootDescriptor(root: table.rootPhysical) }

  /// Gives everything back; the engine no longer reaches it.
  func free() {
    for a in allocations { for b in a.blocks { b.free(memory) } }
    allocations = []
    for b in blocks { b.free(memory) }
    blocks = []
  }

  /// Serves the firmware's pending RPC, if there is one (03 section 3.6.1); true if it did. `flush` invalidates the
  /// engine's translations for this session: a call that changes the map does it before the reply, which tells the
  /// firmware it may use the memory at once.
  func serveRPC(_ flush: () -> Void) -> Bool {
    guard let request = VPURPC.read(rpc) else {
      if let call = VPURPC.unknownPending(rpc) {
        rpcFailures += 1
        printLines.append("RPC call \(call) unknown: answered 0")
        VPURPC.reply(rpc, value: 0)
        return true
      }
      return false
    }
    rpcCalls += 1
    switch request.call {
    case .print:
      if printLines.count < 64 { printLines.append(request.text) }
      VPURPC.reply(rpc, value: nil)
    case .allocate:
      note("alloc r\(request.region) \(request.size)/\(max(request.size, request.maximumSize))")
      let address = allocate(request, flush)
      if address == 0 { rpcFailures += 1 }
      changed(flush)
      VPURPC.reply(rpc, value: address)
    case .resize:
      note("resize \(request.newSize)")
      let address = resize(request.address, to: request.newSize)
      if address == 0 { rpcFailures += 1 }
      changed(flush)
      VPURPC.reply(rpc, value: address)
    case .free:
      note("free")
      release(request.address, flush)
      VPURPC.reply(rpc, value: nil)
    }
    return true
  }

  func note(_ text: String) {
    if allocationLog.count < 40 { allocationLog.append(text) }
  }

  /// The table's changes made visible to the engine, then its translations flushed.
  func changed(_ flush: () -> Void) {
    croi_dma_barrier()
    flush()
  }

  func allocate(_ r: VPURPCRequest, _ flush: () -> Void) -> UInt32 {
    guard r.region == 0 || r.region == 1, r.size > 0 else { return 0 }
    let maximum = max(r.size, r.maximumSize)
    guard let address = regions[r.region].allocate(length: maximum, alignment: r.alignment) else { return 0 }
    allocations.append(Allocation(address: address, maximum: maximum, region: r.region, mapped: 0, blocks: []))
    if resize(address, to: r.size) == 0 {
      release(address, flush)
      return 0
    }
    return address
  }

  /// Backs `address`'s range up to `size` bytes, or unmaps its tail; the address, or 0.
  func resize(_ address: UInt32, to size: UInt32) -> UInt32 {
    guard let i = allocations.firstIndex(where: { $0.address == address }), size <= allocations[i].maximum else { return 0 }
    let want = Int((size + 4095) / 4096)
    var a = allocations[i]
    if want > a.mapped {
      guard let block = try? Block(memory, bytes: (want - a.mapped) * 4096) else { return 0 }
      do throws(VPUMapError) {
        try table.map(
          virtual: address + UInt32(a.mapped) * 4096, physical: block.bus, pages: want - a.mapped, attribute: .sharedReadWrite,
          access: .readWrite)
      } catch {
        block.free(memory)
        return 0
      }
      a.blocks.append(block)
      a.mapped = want
    } else {
      while a.mapped > want {
        a.mapped -= 1
        _ = table.unmap(virtual: address + UInt32(a.mapped) * 4096)
      }
    }
    allocations[i] = a
    return address
  }

  func release(_ address: UInt32, _ flush: () -> Void) {
    guard let i = allocations.firstIndex(where: { $0.address == address }) else { return }
    let a = allocations.remove(at: i)
    for p in 0..<a.mapped { _ = table.unmap(virtual: address + UInt32(p) * 4096) }
    // Before the pages go back: nothing of the engine's may still translate to them.
    changed(flush)
    for b in a.blocks { b.free(memory) }
    _ = regions[a.region].free(address)
  }
}
