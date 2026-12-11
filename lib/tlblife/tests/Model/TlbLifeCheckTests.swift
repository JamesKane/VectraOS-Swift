// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import Ring
import Testing
import TlbLife

/// CPU 0 changes an address space's tables while CPU 1 loads it, uses it and
/// leaves (lib/tlblife/TlbLife.swift, the file the kernel compiles). The
/// space maps one page through one table: a root entry pointing at a table
/// whose one entry maps the page. Table memory is in the checker's buffered
/// memory; CPU 1's TLB and walk cache are the hardware's, filled by its
/// accesses and emptied by fences and (without ASIDs) loads.
///
/// The limits: loads are not reordered (the checker's memory model), a
/// remote flush happens at once (IpiLife's model is its acknowledgement),
/// and arm64's broadcast invalidation is not modelled.
enum Tlb: TlbWorld {
    typealias Space = Int
    typealias Range = Bool  // everything, or the page's address

    static let table: UInt64 = 0x10, page: UInt64 = 0x20, garbage: UInt64 = 0xbad

    // Words: the root entry, the table's entry, CPU 1's active mark, its
    // loaded root (1: the space's), its cached root entry (-1: none), its
    // cached translation (0: none), whether the table and the page are freed.
    static let root = 0, entry = 1, active = 2, loaded = 3, walk = 4, tlb = 5, tableFreed = 6, pageFreed = 7, words = 8
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil

    struct Flavour {
        var keeps = false          // ASIDs: entries outlive a switch
        var leafOnly = false       // RISC-V's fence by address
        var cachesAbsent = false   // and its cached not-present entries
        var clearsFirst = false, plainMask = false, targets = false, freesFirst = false
        var byAddress = false, noBarrier = false
    }
    nonisolated(unsafe) static var flavour = Flavour()

    static var keepsEntriesAcrossSwitches: Bool { flavour.keeps }
    static var addressFenceIsLeafOnly: Bool { flavour.leafOnly }
    static var everything: Bool { true }
    static func covering(_ a: Bool, _ b: Bool) -> Bool { a || b }
    static var clearsOldFirst: Bool { flavour.clearsFirst }
    static var readsMaskPlainly: Bool { flavour.plainMask }
    static var targetsDespiteKeeping: Bool { flavour.targets }
    static var freesBeforeFlush: Bool { flavour.freesFirst }
    static var fencesTablesByAddress: Bool { flavour.byAddress }
    static var linksWithoutBarrier: Bool { flavour.noBarrier }

    static func at(_ word: Int) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(mem + word) }
    static func load(_ word: Int) -> UInt64 { CheckedMemory.load64(at(word), .relaxed) }
    static func store(_ word: Int, _ value: UInt64) { CheckedMemory.store64(at(word), value, .relaxed) }

    // The hardware's state: no buffer.
    static func hardware(_ word: Int) -> UInt64 {
        Checker.observe(mem[word])
        return mem[word]
    }

    // A locked read-modify-write: out at once, and a full barrier.
    static func markActive(_: Int) {
        store(active, 1)
        CheckedMemory.fence(.sequentiallyConsistent)
    }
    static func unmarkActive(_: Int) {
        store(active, 0)
        CheckedMemory.fence(.sequentiallyConsistent)
    }
    static func loadTables(_ space: Int?) {
        access()  // the old tables serve until the register is written
        Checker.step("load tables")
        mem[loaded] = space == nil ? 0 : 1
        if !flavour.keeps { forget(everything: true) }
    }
    static func activeAfterBarrier(_: Int) -> UInt64 {
        CheckedMemory.fence(.sequentiallyConsistent)
        return load(active) << 1
    }
    static func activePlain(_: Int) -> UInt64 { load(active) << 1 }
    static func storeBarrier() { CheckedMemory.fence(.releasing) }
    static func finishLocal() {}
    static func fenceAllLocal() {}  // CPU 0 never loads the space
    static func flushRemote(_ everything: Bool, cpus: UInt64) {
        guard cpus & 2 != 0 else { return }
        CheckedMemory.fence(.sequentiallyConsistent)  // the interrupt's own barriers
        Checker.step("flush CPU 1")
        forget(everything: everything)
    }

    /// CPU 1's fence: by address it may leave cached table pointers.
    static func forget(everything: Bool) {
        mem[tlb] = 0
        if everything || !flavour.leafOnly { mem[walk] = UInt64.max }
    }

    /// An access by CPU 1 to the page's address: the TLB, or a walk that
    /// fills the caches. One step, reading what has reached memory: a flush
    /// completes only once walks under way are done.
    static func access() {
        Checker.step("access")
        guard hardware(loaded) == 1 else { return }
        if hardware(tlb) != 0 {
            Checker.expect(hardware(pageFreed) == 0, "used a translation to a freed page")
            return
        }
        var pointer = hardware(walk)
        if pointer == UInt64.max {
            pointer = hardware(root)
            if pointer != 0 || flavour.cachesAbsent { mem[walk] = pointer }
        }
        guard pointer == table else { return }
        let leaf = hardware(entry)
        Checker.expect(leaf != garbage, "walked a table that is freed or not yet filled")
        if leaf != 0 { mem[tlb] = leaf }
    }

    /// CPU 0 unmaps the page: the entry, the table it empties, then (the
    /// caller's) the page.
    static func unmap() {
        store(entry, 0)
        store(root, 0)
        TlbLife<Tlb>.unmapped(0, false, tables: true) {
            Checker.step("free the table")
            mem[tableFreed] = 1
            store(entry, garbage)  // its next owner's
        }
        Checker.step("free the page")
        mem[pageFreed] = 1
    }

    /// CPU 0 maps it: a new table, filled and linked.
    static func map() {
        store(entry, 0)  // zeroed
        store(entry, page)
        TlbLife<Tlb>.link { store(root, table) }
        TlbLife<Tlb>.changed(0, false, tables: true)
    }

    /// CPU 1 comes, uses the page and (if `leaving`) goes.
    static func user(leaving: Bool) {
        TlbLife<Tlb>.activate(0, replacing: nil)
        access()
        access()
        guard leaving else { return }
        TlbLife<Tlb>.activate(nil, replacing: 0)
        access()
    }
}

/// The checker's state is global: its suites take turns.
@Suite(.serialized)
enum TlbModels {}

extension TlbModels {
@Suite struct Tables {
    static func check(_ flavour: Tlb.Flavour, mapping: Bool, running: Bool = false,
                      leaving: Bool = true) -> Checker.Result {
        Tlb.flavour = flavour
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Tlb.words * 8, alignment: 8)
        defer { region.deallocate() }
        Tlb.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a shootdown", regions: [region], counters: 0,
            reset: {
                for i in 0..<Tlb.words { Tlb.mem[i] = 0 }
                Tlb.mem[Tlb.walk] = UInt64.max
                if mapping {
                    Tlb.mem[Tlb.entry] = Tlb.garbage  // the free page about to be a table
                } else {
                    Tlb.mem[Tlb.root] = Tlb.table
                    Tlb.mem[Tlb.entry] = Tlb.page
                }
                if running {  // CPU 1 already has the space loaded and cached
                    Tlb.mem[Tlb.active] = 1
                    Tlb.mem[Tlb.loaded] = 1
                }
            },
            threads: [mapping ? { Tlb.map() } : { Tlb.unmap() }, { Tlb.user(leaving: leaving) }],
            final: { done, _ in
                if done.contains(false) { return "an actor didn't finish" }
                if Tlb.mem[Tlb.walk] != UInt64.max, Tlb.mem[Tlb.walk] != Tlb.mem[Tlb.root] {
                    return "CPU 1 still caches the old table pointer"
                }
                if Tlb.mem[Tlb.tlb] != 0, Tlb.mem[Tlb.pageFreed] != 0 { return "CPU 1 still maps the freed page" }
                return nil
            })
        return Checker.check(model)
    }

    /// x86's and arm64's shape, rv64 without ASIDs, and rv64 with them.
    static let flavours: [Tlb.Flavour] = [
        Tlb.Flavour(),
        Tlb.Flavour(leafOnly: true, cachesAbsent: true),
        Tlb.Flavour(keeps: true, leafOnly: true, cachesAbsent: true),
    ]

    /// CPU 1 arriving or already there, then leaving or staying.
    static let ways = [(false, true), (false, false), (true, true), (true, false)]

    @Test(arguments: [false, true]) func nothingStaleSurvives(mapping: Bool) {
        for flavour in Self.flavours {
            for (running, leaving) in Self.ways {
                let result = Self.check(flavour, mapping: mapping, running: running, leaving: leaving)
                #expect(result.ok, "\(result.failure ?? "")")
            }
        }
    }

    @Test func eachRuleIsNeeded() {
        func found(_ name: String, _ from: Int, mapping: Bool = false, _ change: (inout Tlb.Flavour) -> Void) {
            var flavour = Self.flavours[from]
            change(&flavour)
            let results = Self.ways.map { Self.check(flavour, mapping: mapping, running: $0.0, leaving: $0.1) }
            #expect(results.contains { $0.failure != nil }, "\(name): nothing found")
        }
        found("clearing the old mark first", 0) { $0.clearsFirst = true }
        found("reading the mask without a barrier", 0) { $0.plainMask = true }
        found("trusting the mask with ASIDs", 2) { $0.targets = true }
        found("freeing the table before the flush", 0) { $0.freesFirst = true }
        found("fencing an emptied table by address", 1) { $0.byAddress = true }
        found("fencing a new table by address", 1, mapping: true) { $0.byAddress = true }
        found("linking a table without a barrier", 0, mapping: true) { $0.noBarrier = true }
    }
}
}
