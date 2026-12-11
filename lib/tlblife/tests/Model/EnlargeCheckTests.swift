// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import Ring
import Testing
import TlbLife

/// An enlarged unmap (lib/tlblife/TlbLife.swift's `enlarged`): CPU 0 unmaps
/// page A of a large entry that also maps page B and, with no table to split
/// it, clears the entry whole. Then it lets B go, as a later change that
/// finds B's entry already absent does: it flushes nothing for B (arm64's
/// unmap invalidates only the entries it finds present). CPU 1 runs the space
/// throughout, its TLB holding a translation per small page (an
/// implementation may cache a large entry in fragments), filled by its
/// accesses.
///
/// The limits are TlbLifeCheckTests': loads are not reordered and a remote
/// flush happens at once.
enum BlockTlb: TlbWorld {
    typealias Space = Int
    typealias Range = UInt64  // bit 0: page A, bit 1: page B

    // Words: the large entry, CPU 1's active mark, its translations for A
    // and B (0: none), whether B is freed.
    static let entry = 0, active = 1, tlbA = 2, tlbB = 3, freedB = 4, words = 5
    static let mapped: UInt64 = 0x200
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var narrow = false

    static var keepsEntriesAcrossSwitches: Bool { false }
    static var addressFenceIsLeafOnly: Bool { false }
    static var everything: UInt64 { 3 }
    static var narrowsEnlarged: Bool { narrow }
    static func covering(_ a: UInt64, _ b: UInt64) -> UInt64 { a | b }

    static func at(_ word: Int) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(mem + word) }
    static func load(_ word: Int) -> UInt64 { CheckedMemory.load64(at(word), .relaxed) }
    static func store(_ word: Int, _ value: UInt64) { CheckedMemory.store64(at(word), value, .relaxed) }
    static func hardware(_ word: Int) -> UInt64 {
        Checker.observe(mem[word])
        return mem[word]
    }

    static func markActive(_: Int) {}
    static func unmarkActive(_: Int) {}
    static func loadTables(_: Int?) {}
    static func activeAfterBarrier(_: Int) -> UInt64 {
        CheckedMemory.fence(.sequentiallyConsistent)
        return load(active) << 1
    }
    static func storeBarrier() { CheckedMemory.fence(.releasing) }
    static func finishLocal() {}
    static func fenceAllLocal() {}
    static func flushRemote(_ range: UInt64, cpus: UInt64) {
        guard cpus & 2 != 0 else { return }
        CheckedMemory.fence(.sequentiallyConsistent)
        Checker.step("flush CPU 1")
        if range & 1 != 0 { mem[tlbA] = 0 }
        if range & 2 != 0 { mem[tlbB] = 0 }
    }

    /// CPU 1 reaches page `b` (A or B): its TLB, or a walk that fills it.
    static func access(_ b: Bool) {
        Checker.step("access")
        let word = b ? tlbB : tlbA
        if hardware(word) != 0 {
            Checker.expect(!b || hardware(freedB) == 0, "used a translation to a freed page")
            return
        }
        let leaf = hardware(entry)
        if leaf != 0 { mem[word] = leaf }
    }

    /// CPU 0: page A unmapped by clearing the large entry whole, then B let go.
    static func unmapEnlarged() {
        store(entry, 0)
        var range: UInt64 = 1  // asked: page A
        TlbLife<BlockTlb>.enlarged(&range, to: 3)
        TlbLife<BlockTlb>.unmapped(0, range, tables: false) {}
        // B's entry is already gone: nothing found, nothing flushed.
        Checker.step("free page B")
        mem[freedB] = 1
    }
}

extension TlbModels {
@Suite struct Enlarged {
    static func check(narrow: Bool) -> Checker.Result {
        BlockTlb.narrow = narrow
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: BlockTlb.words * 8, alignment: 8)
        defer { region.deallocate() }
        BlockTlb.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "an enlarged unmap", regions: [region], counters: 0,
            reset: {
                for i in 0..<BlockTlb.words { BlockTlb.mem[i] = 0 }
                BlockTlb.mem[BlockTlb.entry] = BlockTlb.mapped
                BlockTlb.mem[BlockTlb.active] = 1  // CPU 1 runs the space
            },
            threads: [{ BlockTlb.unmapEnlarged() },
                      { BlockTlb.access(true); BlockTlb.access(false); BlockTlb.access(true) }],
            final: { done, _ in
                if done.contains(false) { return "an actor didn't finish" }
                if BlockTlb.mem[BlockTlb.tlbB] != 0 { return "CPU 1 still translates through the cleared entry" }
                return nil
            })
        return Checker.check(model)
    }

    @Test func theWholeEntryIsFlushed() {
        let result = Self.check(narrow: false)
        #expect(result.ok, "\(result.failure ?? "")")
    }

    @Test func flushingOnlyWhatWasAskedFails() {
        #expect(Self.check(narrow: true).failure != nil, "flushing the asked range alone: nothing found")
    }
}
}
