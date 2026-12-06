// SPDX-License-Identifier: BSD-3-Clause

// The `csf` server (Service.swift) over a model device: a fake firmware
// (SchedulerTests' FakeLink) that also decodes each job's ring words, finds
// the stream the kernel's sequence calls, and ends the group with a fatal
// fault if that address isn't mapped in its VM, which is what the GPU's
// MMU does. The tests: a stream's job raises its counter, waits are kept,
// a faulted group is lost and nothing else is, the validation of 10 and
// 07 section 7.13, binds' replacing and buffers' lifetimes, a VM that
// outlives its handle for its groups, a context's close.

import Mali
import MaliService
import Testing

private let ms: UInt64 = 1_000_000

struct FakeDevice: CSFBackend {
  var link: FakeLink
  var device = CSFDeviceInfo(
    gpuID: 0xA867_0000, asPresent: 0xFF, vaBits: 48, groupSlots: 8, queuesPerGroup: 4, workRegisters: 96,
    scoreboards: 8)
  var clock: UInt64 = 0
  var userAddressSpace: UInt64 = 0
  var nanoseconds: UInt64 { clock }

  var nextKey = 1
  var buffers: [Int: UInt64] = [:]
  var freedBuffers: [Int] = []
  /// The words stored into buffers, by key and offset.
  var words: [Int: [UInt64: UInt64]] = [:]
  var failAllocations = false
  /// Allocations that may still succeed (nil: no limit).
  var allocationsLeft: Int?
  struct Map { var va: UInt64; var size: UInt64; var buffer: Int; var flags: CSFMapFlags; var offset: UInt64 = 0 }
  var maps: [Int: [Map]] = [:]
  var vmsCreated: [Int] = []
  var vmsDestroyed: [Int] = []
  var groupVM: [Int: Int] = [:]
  var attached: [Int: [CSFQueueMemory]] = [:]
  var detached: [Int] = []
  var counters: [UInt32: UInt64] = [:]
  var closedCounters: [UInt32] = []
  /// Streams the model GPU called: group and address.
  var ran: [(group: Int, va: UInt64)] = []

  init(csgSlots: Int = 8) { link = FakeLink(csgSlots: csgSlots) }

  var csgSlotCount: Int { link.csgSlotCount }
  var queuesPerGroup: Int { link.queuesPerGroup }
  mutating func setAddressSpace(slot: Int, vm: Int) { link.setAddressSpace(slot: slot, vm: vm) }
  mutating func program(csg: Int, group: LinkGroupProgram) -> Bool { link.program(csg: csg, group: group) }
  mutating func setPriorities(_ updates: [LinkPriorityUpdate]) -> Bool { link.setPriorities(updates) }
  mutating func suspend(csg: Int) -> Bool { link.suspend(csg: csg) }
  mutating func terminate(csg: Int) -> Bool { link.terminate(csg: csg) }
  mutating func statusUpdate() -> Bool { link.statusUpdate() }
  func queueStatus(csg: Int, queue: Int) -> LinkQueueStatus { link.queueStatus(csg: csg, queue: queue) }
  mutating func storeRing(group: Int, queue: Int, byteOffset: Int, word: UInt64) {
    link.storeRing(group: group, queue: queue, byteOffset: byteOffset, word: word)
  }
  mutating func publishInsert(group: Int, queue: Int, insert: UInt64) {
    link.publishInsert(group: group, queue: queue, insert: insert)
  }
  func readSync(group: Int, queue: Int) -> SyncRecord { link.readSync(group: group, queue: queue) }
  mutating func writeSync(group: Int, queue: Int, record: SyncRecord) {
    link.writeSync(group: group, queue: queue, record: record)
  }
  mutating func ringDoorbell(csg: Int) { link.ringDoorbell(csg: csg) }
  mutating func acknowledgeFault(csg: Int, queue: Int) { link.acknowledgeFault(csg: csg, queue: queue) }
  func tilerOOMReport(csg: Int, queue: Int) -> TilerOOMReport { link.tilerOOMReport(csg: csg, queue: queue) }
  mutating func replyTilerHeap(csg: Int, queue: Int, chunk: UInt64) { link.replyTilerHeap(csg: csg, queue: queue, chunk: chunk) }
  mutating func pollEvents() -> [LinkEvent] { link.pollEvents() }
  mutating func reset(cause: String) -> Bool { link.reset(cause: cause) }

  /// The buffers the CPU was to map cached.
  var cachedBuffers: [Int] = []
  mutating func allocateBuffer(size: UInt64, cpuCached: Bool) -> Int? {
    if failAllocations { return nil }
    if let n = allocationsLeft {
      if n == 0 { return nil }
      allocationsLeft = n - 1
    }
    let k = nextKey
    nextKey += 1
    buffers[k] = size
    if cpuCached { cachedBuffers.append(k) }
    return k
  }
  mutating func freeBuffer(_ buffer: Int) {
    buffers[buffer] = nil
    freedBuffers.append(buffer)
  }
  mutating func storeBuffer(_ buffer: Int, offset: UInt64, value: UInt64) {
    words[buffer, default: [:]][offset] = value
  }
  mutating func createVM(_ vm: Int) -> Bool {
    vmsCreated.append(vm)
    maps[vm] = []
    return true
  }
  mutating func destroyVM(_ vm: Int) {
    vmsDestroyed.append(vm)
    maps[vm] = nil
  }
  mutating func map(vm: Int, buffer: Int, offset: UInt64, size: UInt64, va: UInt64, flags: CSFMapFlags) -> Bool {
    maps[vm, default: []].append(Map(va: va, size: size, buffer: buffer, flags: flags, offset: offset))
    return true
  }
  mutating func unmap(vm: Int, va: UInt64, size: UInt64) {
    var kept: [Map] = []
    for m in maps[vm] ?? [] {
      if m.va + m.size <= va || m.va >= va + size {
        kept.append(m)
        continue
      }
      if m.va < va { kept.append(Map(va: m.va, size: va - m.va, buffer: m.buffer, flags: m.flags, offset: m.offset)) }
      if va + size < m.va + m.size {
        kept.append(Map(va: va + size, size: m.va + m.size - (va + size), buffer: m.buffer, flags: m.flags, offset: m.offset + (va + size - m.va)))
      }
    }
    maps[vm] = kept
  }
  mutating func attachGroup(group: Int, vm: Int, queues: [CSFQueueMemory]) -> Bool {
    groupVM[group] = vm
    attached[group] = queues
    return true
  }
  mutating func detachGroup(group: Int) {
    detached.append(group)
    attached[group] = nil
    groupVM[group] = nil
  }
  func counterValue(_ counter: UInt32) -> UInt64 { counters[counter] ?? 0 }
  mutating func raiseCounter(_ counter: UInt32, to value: UInt64) {
    counters[counter] = max(counters[counter] ?? 0, value)
  }
  mutating func closeCounter(_ counter: UInt32) { closedCounters.append(counter) }

  func mapped(vm: Int, va: UInt64) -> Bool {
    for m in maps[vm] ?? [] where m.va <= va && va < m.va + m.size { return true }
    return false
  }

  /// One step of the model GPU: the call each queue's job makes is read
  /// from the ring (07 section 7.4.4's sequence: MOV48 of the stream's
  /// address, then CALL), and a call to an address its VM doesn't map is a
  /// fatal fault; then the firmware's own step.
  mutating func step() {
    for csg in 0..<link.slots.count {
      guard let g = link.slots[csg], let vm = groupVM[g.group] else { continue }
      for i in 0..<g.queues.count {
        let k = FakeLink.key(g.group, i)
        guard let q = link.queues[k], q.extract < q.insert, !q.fatalNext, !q.stopped, !q.hang else { continue }
        var at = q.extract
        var address: UInt64 = 0
        var called: UInt64?
        while true {
          let w = q.words[Int(at % UInt64(g.queues[i].ringSize))] ?? 0
          at += 8
          if w >> 56 == 0x01 { address = w & 0xFFFF_FFFF_FFFF }
          if w >> 56 == 0x20 { called = address }
          if w >> 56 == 0x2F { break }
        }
        if let a = called {
          if mapped(vm: vm, va: a) {
            ran.append((g.group, a))
          } else {
            link.queues[k]!.fatalNext = true
          }
        }
      }
    }
    link.advance()
    clock += 10 * ms
  }
}

typealias Service = CSFService<FakeDevice>

private func make(csgSlots: Int = 8) -> Service { Service(backend: FakeDevice(csgSlots: csgSlots)) }

/// Step the model and the service until `done`.
private func drive(_ s: inout Service, steps: Int = 300, until done: (Service) -> Bool) {
  for _ in 0..<steps {
    s.scheduler.link.step()
    s.pump()
    if done(s) { return }
  }
}

private struct ServiceRig {
  var s = make()
  var c = 0
  var vm: UInt32 = 0
  var buffer: UInt32 = 0
  var group: UInt32 = 0
  var sync: UInt32 = 0
  static let counter: UInt32 = 100
  static let streamVA: UInt64 = 0x10000

  /// A context with a VM, a buffer bound at `streamVA`, a group of one
  /// queue and a sync on counter 100.
  init(priority: UInt32 = 1) throws {
    c = s.openContext()
    vm = try s.createVM(c, userRange: 0).id
    buffer = try s.createBuffer(c, size: 8192, flags: 0).id
    try s.bind(c, vm: vm, buffer: buffer, offset: 0, size: 8192, address: ServiceRig.streamVA, flags: 0)
    group = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: priority)
    sync = try s.addSync(c, counter: ServiceRig.counter)
  }
}

@Test func aStreamRunsAndRaisesItsCounter() throws {
  var r = try ServiceRig()
  try r.s.submit(r.c, group: r.group, jobs: [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)], waits: [],
                 signals: [CSFSync(id: r.sync, value: 1)])
  drive(&r.s) { $0.scheduler.link.counters[ServiceRig.counter] ?? 0 >= 1 }
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 1)
  #expect(r.s.scheduler.link.ran.count == 1 && r.s.scheduler.link.ran[0].va == ServiceRig.streamVA)
  let state = try r.s.groupState(r.c, r.group)
  #expect(state.state == 0 && state.fatalQueues == 0)
  #expect(!r.s.isLost(r.c))
  // The kernel's memory is in the VM's kernel region, apart from the client's.
  let q = try #require(r.s.scheduler.link.attached.values.first?.first)
  let vm = try r.s.createVM(r.c, userRange: 0)
  #expect(q.ringVA >= vm.userRange && q.syncVA >= vm.userRange)
}

@Test func theTimeJobsAreInFlightIsCountedForTheLoad() throws {
  var r = try ServiceRig()
  func number(_ s: Service, _ word: String) -> UInt64 {
    UInt64(s.loadLines.first { $0.hasPrefix(word + " ") }.map { String($0.dropFirst(word.count + 1)) } ?? "") ?? 0
  }
  r.s.pump()
  #expect(number(r.s, "busy") == 0)
  try r.s.submit(r.c, group: r.group, jobs: [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)], waits: [],
                 signals: [CSFSync(id: r.sync, value: 1)])
  drive(&r.s) { $0.scheduler.link.counters[ServiceRig.counter] ?? 0 >= 1 }
  let busy = number(r.s, "busy"), at = number(r.s, "at")
  #expect(busy > 0 && busy <= at)
  // Nothing in flight: the time passes and the count stays.
  drive(&r.s, steps: 5) { _ in false }
  #expect(number(r.s, "busy") == busy && number(r.s, "at") > at)
}

@Test func theSignalComesWhenTheLastJobOfTheCallIsDone() throws {
  var r = try ServiceRig()
  let jobs = (0..<3).map { _ in CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0) }
  try r.s.submit(r.c, group: r.group, jobs: jobs, waits: [], signals: [CSFSync(id: r.sync, value: 7)])
  #expect((r.s.scheduler.link.counters[ServiceRig.counter] ?? 0) == 0)
  drive(&r.s) { $0.scheduler.link.counters[ServiceRig.counter] ?? 0 >= 7 }
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 7)
  #expect(r.s.scheduler.link.ran.count == 3)
}

@Test func anEmptyJobIsASyncPoint() throws {
  var r = try ServiceRig()
  try r.s.submit(r.c, group: r.group, jobs: [CSFJob(queue: 0, stream: 0, size: 0, flush: 0)], waits: [],
                 signals: [CSFSync(id: r.sync, value: 1)])
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 1)
  #expect(r.s.scheduler.link.ran.isEmpty)
  // A call with no jobs at all signals once its waits are met.
  try r.s.submit(r.c, group: r.group, jobs: [], waits: [], signals: [CSFSync(id: r.sync, value: 2)])
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 2)
}

@Test func aJobWaitsForItsCounterAndTheOnesBehindItWaitToo() throws {
  var r = try ServiceRig()
  let gate = try r.s.addSync(r.c, counter: 200)
  let first = CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)
  try r.s.submit(r.c, group: r.group, jobs: [first], waits: [CSFSync(id: gate, value: 1)],
                 signals: [CSFSync(id: r.sync, value: 1)])
  // A later call on the group keeps its place behind the first.
  try r.s.submit(r.c, group: r.group, jobs: [first], waits: [], signals: [CSFSync(id: r.sync, value: 2)])
  drive(&r.s, steps: 20) { _ in false }
  #expect(r.s.scheduler.link.ran.isEmpty && (r.s.scheduler.link.counters[ServiceRig.counter] ?? 0) == 0)
  #expect(r.s.nextWake != nil)
  r.s.scheduler.link.counters[200] = 1
  drive(&r.s) { $0.scheduler.link.counters[ServiceRig.counter] ?? 0 >= 2 }
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 2 && r.s.scheduler.link.ran.count == 2)
}

@Test func aFaultedGroupIsLostAndOnlyItsContext() throws {
  var r = try ServiceRig()
  let c2 = r.s.openContext()
  let vm2 = try r.s.createVM(c2, userRange: 0).id
  let buf2 = try r.s.createBuffer(c2, size: 4096, flags: 0).id
  try r.s.bind(c2, vm: vm2, buffer: buf2, offset: 0, size: 4096, address: ServiceRig.streamVA, flags: 0)
  let g2 = try r.s.createGroup(c2, vm: vm2, queues: [(4096, 0)], priority: 1)
  let s2 = try r.s.addSync(c2, counter: 300)

  // A CALL to an address nothing maps.
  let bad = CSFJob(queue: 0, stream: 0x40_0000, size: 64, flush: 0)
  try r.s.submit(r.c, group: r.group, jobs: [bad], waits: [], signals: [CSFSync(id: r.sync, value: 1)])
  drive(&r.s) { $0.isLost(r.c) && ($0.scheduler.link.counters[ServiceRig.counter] ?? 0) >= 1 }
  #expect(r.s.isLost(r.c))
  // Its counter rises all the same, so a waiter isn't left.
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 1)
  let state = try r.s.groupState(r.c, r.group)
  #expect(state.state & 2 != 0 && state.fatalQueues == 1)
  let ok = CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)
  #expect(throws: CSFServiceError.lost) { try r.s.submit(r.c, group: r.group, jobs: [ok], waits: [], signals: []) }
  #expect(throws: CSFServiceError.lost) {
    _ = try r.s.createGroup(r.c, vm: r.vm, queues: [(4096, 0)], priority: 1)
  }
  // The handles still work to clean up.
  try r.s.destroyGroup(r.c, r.group)

  // The other context's stream runs.
  #expect(!r.s.isLost(c2))
  try r.s.submit(c2, group: g2, jobs: [ok], waits: [], signals: [CSFSync(id: s2, value: 1)])
  drive(&r.s) { $0.scheduler.link.counters[300] ?? 0 >= 1 }
  #expect(r.s.scheduler.link.counters[300] == 1)
  #expect(!r.s.isLost(c2))
}

@Test func theGroupOfAClosedContextIsReapedAndItsKernelMemoryReturned() throws {
  var r = try ServiceRig()
  let first = try #require(r.s.scheduler.link.attached.values.first?.first)
  try r.s.submit(r.c, group: r.group, jobs: [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)], waits: [],
                 signals: [CSFSync(id: r.sync, value: 1)])
  r.s.closeContext(r.c)
  #expect(r.s.scheduler.link.closedCounters == [ServiceRig.counter])
  drive(&r.s) { !$0.scheduler.link.detached.isEmpty && !$0.scheduler.link.vmsDestroyed.isEmpty }
  #expect(r.s.scheduler.link.detached.count == 1 && r.s.scheduler.link.vmsDestroyed.count == 1)
  #expect(r.s.scheduler.link.freedBuffers.count == 1)
  // A new context gets the same kernel addresses: they went back.
  let c = r.s.openContext()
  let vm = try r.s.createVM(c, userRange: 0).id
  _ = try r.s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 1)
  let second = try #require(r.s.scheduler.link.attached.values.first?.first)
  #expect(second.ringVA == first.ringVA)
}

@Test func aVMOutlivesItsHandleForItsGroups() throws {
  var r = try ServiceRig()
  try r.s.destroyVM(r.c, r.vm)
  #expect(r.s.scheduler.link.vmsDestroyed.isEmpty)
  // Its handle is gone at once, and so are its mappings.
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.createGroup(r.c, vm: r.vm, queues: [(4096, 0)], priority: 1) }
  #expect(r.s.scheduler.link.maps[0]?.isEmpty == true)
  try r.s.destroyGroup(r.c, r.group)
  drive(&r.s) { !$0.scheduler.link.vmsDestroyed.isEmpty }
  #expect(r.s.scheduler.link.vmsDestroyed == [0])
  // Work on a VM whose mappings went faults.
  var q = try ServiceRig()
  try q.s.submit(q.c, group: q.group, jobs: [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)], waits: [],
                 signals: [CSFSync(id: q.sync, value: 1)])
  try q.s.destroyVM(q.c, q.vm)
  drive(&q.s) { $0.scheduler.link.counters[ServiceRig.counter] ?? 0 >= 1 }
  #expect(q.s.isLost(q.c) && q.s.scheduler.link.counters[ServiceRig.counter] == 1)
}

@Test func bindsReplaceAndSplitAndABufferGoesWhenNothingMapsIt() throws {
  var s = make()
  let c = s.openContext()
  let vm = try s.createVM(c, userRange: 0).id
  let a = try s.createBuffer(c, size: 16384, flags: 0)
  let b = try s.createBuffer(c, size: 4096, flags: 0)
  #expect(a.size == 16384)
  try s.bind(c, vm: vm, buffer: a.id, offset: 0, size: 16384, address: 0x10000, flags: 0)
  // B over the middle of A's range: A is cut in two.
  try s.bind(c, vm: vm, buffer: b.id, offset: 0, size: 4096, address: 0x12000, flags: 0b101)
  let maps = s.scheduler.link.maps[0] ?? []
  #expect(maps.contains { $0.buffer == b.key && $0.va == 0x12000 && $0.flags.readOnly && $0.flags.uncached && !$0.flags.noExec })
  #expect(s.scheduler.link.mapped(vm: 0, va: 0x11000) && s.scheduler.link.mapped(vm: 0, va: 0x13000))
  // Flag 8 maps cacheable for the GPU, unless the range is also uncached.
  let cached = try s.createBuffer(c, size: 4096, flags: 0)
  try s.bind(c, vm: vm, buffer: cached.id, offset: 0, size: 4096, address: 0x30000, flags: 0b1000)
  let both = try s.createBuffer(c, size: 4096, flags: 0)
  try s.bind(c, vm: vm, buffer: both.id, offset: 0, size: 4096, address: 0x32000, flags: 0b1100)
  let after = s.scheduler.link.maps[0] ?? []
  #expect(after.contains { $0.buffer == cached.key && $0.flags.cacheable && !$0.flags.uncached })
  #expect(after.contains { $0.buffer == both.key && !$0.flags.cacheable && $0.flags.uncached })
  try s.destroyBuffer(c, a.id)
  #expect(s.scheduler.link.freedBuffers.isEmpty)  // two pieces still map it
  try s.unbind(c, vm: vm, address: 0x10000, size: 0x2000)
  #expect(s.scheduler.link.freedBuffers.isEmpty)  // one piece
  try s.unbind(c, vm: vm, address: 0x13000, size: 0x1000)
  #expect(s.scheduler.link.freedBuffers == [a.key])
  #expect(throws: CSFServiceError.notFound) { try s.destroyBuffer(c, a.id) }
  // A closed buffer can't be bound.
  #expect(throws: CSFServiceError.invalid) { try s.bind(c, vm: vm, buffer: a.id, offset: 0, size: 4096, address: 0x20000, flags: 0) }
  // Whatever is in the range goes; unmapping nothing is fine.
  try s.unbind(c, vm: vm, address: 0x100000, size: 0x1000)
  try s.destroyBuffer(c, b.id)
  #expect(s.scheduler.link.freedBuffers.count == 1)  // B is still mapped
  try s.destroyVM(c, vm)
  #expect(s.scheduler.link.freedBuffers.count == 2)
}

@Test func aSparseBindMapsTheClientsDummyRepeatedEvery2MiB() throws {
  var s = make()
  let c = s.openContext()
  let vm = try s.createVM(c, userRange: 0).id
  // 3 MiB from 1 MiB: two mappings of the one dummy, at VA mod 2 MiB, never executable.
  try s.bind(c, vm: vm, buffer: 0, offset: 0, size: 3 << 20, address: 1 << 20, flags: CSFBindFlags.sparse | CSFBindFlags.cacheable)
  let maps = s.scheduler.link.maps[0] ?? []
  let dummy = maps.filter { $0.va >= 1 << 20 && $0.va < 4 << 20 }
  #expect(dummy.count == 2)
  #expect(dummy.contains { $0.va == 1 << 20 && $0.offset == 1 << 20 && $0.size == 1 << 20 && $0.flags.noExec && $0.flags.cacheable })
  #expect(dummy.contains { $0.va == 2 << 20 && $0.offset == 0 && $0.size == 2 << 20 })
  #expect(dummy.allSatisfy { $0.buffer == dummy[0].buffer })
  // A second range of the client takes the same dummy; a buffer bound over part of one replaces it there.
  try s.bind(c, vm: vm, buffer: 0, offset: 0, size: 4096, address: 0x7000_0000, flags: CSFBindFlags.sparse)
  #expect((s.scheduler.link.maps[0] ?? []).contains { $0.va == 0x7000_0000 && $0.buffer == dummy[0].buffer && $0.offset == 0 })
  let b = try s.createBuffer(c, size: 4096, flags: 0)
  try s.bind(c, vm: vm, buffer: b.id, offset: 0, size: 4096, address: 2 << 20, flags: 0)
  #expect(s.scheduler.link.mapped(vm: 0, va: 2 << 20))
  // An unbind back to the dummy lets the buffer go once its handle has.
  try s.destroyBuffer(c, b.id)
  #expect(s.scheduler.link.freedBuffers.isEmpty)
  try s.bind(c, vm: vm, buffer: 0, offset: 0, size: 4096, address: 2 << 20, flags: CSFBindFlags.sparse)
  #expect(s.scheduler.link.freedBuffers == [b.key])
  // A sparse bind names no buffer and no offset.
  #expect(throws: CSFServiceError.invalid) { try s.bind(c, vm: vm, buffer: 1, offset: 0, size: 4096, address: 0x10000, flags: CSFBindFlags.sparse) }
  #expect(throws: CSFServiceError.invalid) { try s.bind(c, vm: vm, buffer: 0, offset: 4096, size: 4096, address: 0x10000, flags: CSFBindFlags.sparse) }
  #expect(throws: CSFServiceError.invalid) { try s.bind(c, vm: vm, buffer: 0, offset: 0, size: 4096, address: 0x10000, flags: 32) }
  // The dummy goes with the context.
  s.closeContext(c)
  #expect(s.scheduler.link.freedBuffers.contains(dummy[0].buffer))
}

@Test func theVMsRangesAndTheClientsSizeFollowPanthor10() throws {
  var s = make()
  let c = s.openContext()
  // The client's range is the first half of 48 bits by default; the kernel's a power of two above it.
  let d = try s.createVM(c, userRange: 0)
  #expect(d.userRange == 1 << 47)
  let small = try s.createVM(c, userRange: 1 << 32)
  // Asked for less, the client still gets the kernel region's power-of-two start.
  #expect(small.userRange == 1 << 47)
  #expect(throws: CSFServiceError.invalid) { _ = try s.createVM(c, userRange: (1 << 48) - (255 << 20)) }
  let max = try s.createVM(c, userRange: (1 << 48) - (256 << 20))
  #expect(max.userRange == (1 << 48) - (256 << 20))
  #expect(d.id == 1 && small.id == 2 && max.id == 3)
}

@Test func validationFollowsPanthor10And7_13() throws {
  var r = try ServiceRig()
  func group(_ queues: [(ringSize: UInt32, priority: UInt32)], _ priority: UInt32 = 1, vm: UInt32? = nil) throws -> UInt32 {
    try r.s.createGroup(r.c, vm: vm ?? r.vm, queues: queues, priority: priority)
  }
  #expect(throws: CSFServiceError.invalid) { _ = try group([]) }
  #expect(throws: CSFServiceError.invalid) { _ = try group([(4096, 0), (4096, 0), (4096, 0), (4096, 0), (4096, 0)]) }
  #expect(throws: CSFServiceError.invalid) { _ = try group([(4096, 0)], 4) }
  // High and realtime need the right (D198), which this context hasn't shown.
  #expect(throws: CSFServiceError.notPermitted) { _ = try group([(4096, 0)], 3) }
  #expect(throws: CSFServiceError.notPermitted) { _ = try group([(4096, 0)], 2) }
  for size: UInt32 in [0, 2048, 3000, 4097, 8191, 131072] {
    #expect(throws: CSFServiceError.invalid) { _ = try group([(size, 0)]) }
  }
  #expect(throws: CSFServiceError.invalid) { _ = try group([(4096, 16)]) }
  #expect(throws: CSFServiceError.invalid) { _ = try group([(4096, 0)], vm: 9) }
  #expect(throws: CSFServiceError.invalid) { _ = try group([(4096, 0)], vm: 0) }
  for size: UInt32 in [4096, 8192, 65536] { _ = try group([(size, 15)]) }

  // Binds.
  let big = try r.s.createBuffer(r.c, size: 8192, flags: 0).id
  let range = try r.s.createVM(r.c, userRange: 1 << 30)
  func bind(_ off: UInt64, _ size: UInt64, _ at: UInt64, _ flags: UInt32 = 0, buffer: UInt32? = nil) throws {
    try r.s.bind(r.c, vm: range.id, buffer: buffer ?? big, offset: off, size: size, address: at, flags: flags)
  }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4096, 0x1001) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4095, 0x1000) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 0, 0x1000) }
  #expect(throws: CSFServiceError.invalid) { try bind(1, 4096, 0x1000) }
  #expect(throws: CSFServiceError.invalid) { try bind(4096, 8192, 0x1000) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 12288, 0x1000) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4096, range.userRange) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4096, UInt64.max - 4095) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4096, 0x1000, 0b1_0000) }
  #expect(throws: CSFServiceError.invalid) { try bind(0, 4096, 0x1000, buffer: 77) }
  try bind(0, 4096, range.userRange - 4096)  // the last page
  #expect(throws: CSFServiceError.invalid) { try r.s.unbind(r.c, vm: range.id, address: 0x1001, size: 4096) }
  #expect(throws: CSFServiceError.invalid) { try r.s.unbind(r.c, vm: 12, address: 0x1000, size: 4096) }
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.createBuffer(r.c, size: 0, flags: 0) }
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.createBuffer(r.c, size: 4096, flags: 2) }
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.createBuffer(r.c, size: (1 << 32) + 1, flags: 0) }
  // Flag 1 is the CPU-cached buffer (a readback's), and only the buffer asked for is.
  let plain = try r.s.createBuffer(r.c, size: 4096, flags: 0)
  let cached = try r.s.createBuffer(r.c, size: 4096, flags: 1)
  #expect(r.s.scheduler.link.cachedBuffers == [cached.key] && plain.key != cached.key)
  r.s.scheduler.link.failAllocations = true
  #expect(throws: CSFServiceError.noMemory) { _ = try r.s.createBuffer(r.c, size: 4096, flags: 0) }
  r.s.scheduler.link.failAllocations = false

  // Submissions.
  let ok = CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)
  func submit(_ jobs: [CSFJob], waits: [CSFSync] = [], signals: [CSFSync] = [], group: UInt32? = nil) throws {
    try r.s.submit(r.c, group: group ?? r.group, jobs: jobs, waits: waits, signals: signals)
  }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 1, stream: ServiceRig.streamVA, size: 64, flush: 0)]) }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 0, stream: ServiceRig.streamVA + 4, size: 64, flush: 0)]) }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 60, flush: 0)]) }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 0, flush: 0)]) }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 0, stream: 0, size: 64, flush: 0)]) }
  #expect(throws: CSFServiceError.invalid) { try submit([CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 1 << 24)]) }
  try submit([CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 1 << 31)])  // bit 31 is allowed
  #expect(throws: CSFServiceError.invalid) { try submit([ok], group: 99) }
  #expect(throws: CSFServiceError.invalid) { try submit([ok], group: 0) }
  #expect(throws: CSFServiceError.notFound) { try submit([ok], waits: [CSFSync(id: 99, value: 1)]) }
  #expect(throws: CSFServiceError.notFound) { try submit([ok], signals: [CSFSync(id: 99, value: 1)]) }
  #expect(throws: CSFServiceError.invalid) { try submit(Array(repeating: ok, count: 257)) }
  try submit([])  // a no-op
  // Nothing that failed was queued: only the flush-bit-31 job and the no-op.
  drive(&r.s) { $0.scheduler.link.ran.count >= 1 }
  #expect(r.s.scheduler.link.ran.count == 1)
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.groupState(r.c, 99) }
  #expect(throws: CSFServiceError.invalid) { _ = try r.s.groupState(r.c + 5, r.group) }
}

@Test func theTablesHaveTheirLimits() throws {
  var s = make()
  let c = s.openContext()
  var vms: [UInt32] = []
  for _ in 0..<32 { vms.append(try s.createVM(c, userRange: 1 << 30).id) }
  #expect(vms == Array(1...32))
  #expect(throws: CSFServiceError.unavailable) { _ = try s.createVM(c, userRange: 1 << 30) }
  // A handle goes back to its table when it is let go of.
  try s.destroyVM(c, 5)
  #expect(try s.createVM(c, userRange: 1 << 30).id == 5)

  var groups = 0
  for _ in 0..<128 {
    _ = try s.createGroup(c, vm: 1, queues: [(4096, 0)], priority: 0)
    groups += 1
  }
  #expect(groups == 128)
  #expect(throws: CSFServiceError.unavailable) { _ = try s.createGroup(c, vm: 1, queues: [(4096, 0)], priority: 0) }
  // The 129th group of another context is fine: the limit is the client's.
  let c2 = s.openContext()
  let v = try s.createVM(c2, userRange: 0).id
  _ = try s.createGroup(c2, vm: v, queues: [(4096, 0)], priority: 0)
  #expect(throws: CSFServiceError.invalid) { _ = try s.createVM(c2 + 9, userRange: 0) }
}

@Test func moreGroupsThanSlotsAllRunTheirJobs() throws {
  var r = try ServiceRig()
  var groups: [UInt32] = [r.group]
  for _ in 0..<19 { groups.append(try r.s.createGroup(r.c, vm: r.vm, queues: [(4096, 0)], priority: 1)) }
  for g in groups {
    try r.s.submit(r.c, group: g, jobs: [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)], waits: [],
                   signals: [CSFSync(id: r.sync, value: UInt64(g))])
  }
  drive(&r.s, steps: 3000) { $0.scheduler.link.ran.count == 20 }
  #expect(r.s.scheduler.link.ran.count == 20)
  #expect(r.s.scheduler.link.counters[ServiceRig.counter] == 20)  // raised to the greatest, never lowered
  #expect(!r.s.isLost(r.c))
}

// D198: who may ask for a high priority is a right, shown to the driver per context.

@Test func aContextWithoutTheRightMayAskOnlyForLowAndMedium() throws {
  var s = make()
  let c = s.openContext()
  #expect(s.priorities(of: c) == 0b0011)
  let vm = try s.createVM(c, userRange: 0).id
  _ = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 0)
  _ = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 1)
  #expect(throws: CSFServiceError.notPermitted) { _ = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 2) }
  #expect(throws: CSFServiceError.notPermitted) { _ = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 3) }
  // Above the range is still the argument's fault.
  #expect(throws: CSFServiceError.invalid) { _ = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 4) }
}

@Test func theRightIsOneContextsAndItsGroupsHaveTheSlotPriorityAsked() throws {
  var r = try ServiceRig()
  let busy = r.group
  let other = r.s.openContext()
  let otherVM = try r.s.createVM(other, userRange: 0).id
  // The right is shown on one context: the grant says what it may ask for now.
  let compositor = r.s.openContext()
  #expect(try r.s.grantPriorities(compositor) == 0b1111)
  #expect(r.s.priorities(of: compositor) == 0b1111)
  #expect(r.s.priorities(of: r.c) == 0b0011 && r.s.priorities(of: other) == 0b0011)
  #expect(throws: CSFServiceError.notPermitted) { _ = try r.s.createGroup(other, vm: otherVM, queues: [(4096, 0)], priority: 3) }

  let vm = try r.s.createVM(compositor, userRange: 0).id
  let buffer = try r.s.createBuffer(compositor, size: 8192, flags: 0).id
  try r.s.bind(compositor, vm: vm, buffer: buffer, offset: 0, size: 8192, address: ServiceRig.streamVA, flags: 0)
  let sync = try r.s.addSync(compositor, counter: 101)
  let group = try r.s.createGroup(compositor, vm: vm, queues: [(4096, 0)], priority: 3)
  // Both have work; both are resident, the compositor's slot above the busy application's.
  let job = [CSFJob(queue: 0, stream: ServiceRig.streamVA, size: 64, flush: 0)]
  try r.s.submit(r.c, group: busy, jobs: job, waits: [], signals: [CSFSync(id: r.sync, value: 1)])
  try r.s.submit(compositor, group: group, jobs: job, waits: [], signals: [CSFSync(id: sync, value: 1)])
  r.s.pump()
  let app = try r.s.groupPriority(r.c, busy)
  let comp = try r.s.groupPriority(compositor, group)
  #expect(app.priority == 1 && comp.priority == 3)
  let appSlot = try #require(app.slot)
  let compSlot = try #require(comp.slot)
  #expect(compSlot > appSlot && compSlot == 15)
  // A closed context's grant goes with it: the next context to take the slot has none.
  r.s.closeContext(compositor)
  let next = r.s.openContext()
  #expect(r.s.priorities(of: next) == 0b0011)
}

@Test func aGrantNeedsAnOpenContext() throws {
  var s = make()
  #expect(throws: CSFServiceError.invalid) { _ = try s.grantPriorities(3) }
}

@Test func onlyTheGPUPriorityRangeOfTheSystemResourceIsTheRight() {
  // Kind 5 (system), range 18 (the GPU priority range): the constants the host passes from the kernel's headers.
  func holds(_ kind: UInt32, _ base: UInt64, _ size: UInt64) -> Bool {
    PriorityRight.holds(kind: kind, base: base, size: size, systemKind: 5, gpuBase: 18)
  }
  // Radharc's manifest says `gpupriority`: its resource is accepted.
  #expect(holds(5, 18, 1))
  // The audio service's says `profile` and nothing else: its resource, the profile range (10), is refused, and so is
  // every other range, the ranged root, and another kind that happens to start at 18.
  #expect(!holds(5, 10, 1))
  #expect(!holds(5, 14, 1))
  #expect(!holds(5, 18, 0))
  #expect(!holds(0, 18, 1))
}

@Test func statusSaysWhoHoldsTheRightAndWhereTheHighGroupsAre() throws {
  var r = try ServiceRig()
  let c = r.s.openContext()
  _ = try r.s.grantPriorities(c)
  let vm = try r.s.createVM(c, userRange: 0).id
  _ = try r.s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 3)
  let lines = r.s.priorityStatusLines
  #expect(lines[0] == "priorities: contexts with the right 1; groups low 0, medium 1, high 0, realtime 1")
  #expect(lines[1].hasSuffix("realtime: no slot"))
}
