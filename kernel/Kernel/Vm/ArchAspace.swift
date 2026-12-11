import CKernel
import Synchronization
import PageTables

enum VmError: Error, Equatable {
    case unaligned(UInt64)
    case alreadyMapped(UInt64)
    case outOfMemory
    /// The range isn't in this address space (or crosses halves).
    case outOfRange(UInt64)
    /// No free virtual range big enough.
    case noSpace
    /// No region starts at this address.
    case notFound(UInt64)
    /// Bad size, offset or rights for the object.
    case invalidArgument
    /// An address space's limit on its mappings and regions.
    case tooMany
    /// The physical range is RAM or firmware memory (the deny list).
    case denied(UInt64)
    /// The address space was torn down (its process died).
    case dead
    /// More rights than the mapping may have (vmar_protect past its ceiling).
    case accessDenied
    /// Pages of the range are pinned for DMA (K9e).
    case pinned
    /// Not for this kind of VMO (a snapshot of a physical one; decommit
    /// of a child).
    case notSupported
    /// Not in this VMO's state (K13a: a cache policy change on a VMO with
    /// children, or on a slice).
    case badState
}

/// What a virtual address translates to.
struct Translation: Equatable {
    var physical: UInt64
    var attributes: MapAttributes
    /// Size of the page or block that maps it.
    var pageSize: UInt64
}

/// TlbLife's world (lib/tlblife): this machine's CPUs.
enum KernelTlb: TlbWorld {
    struct Range {
        var start: UInt64
        var size: UInt64
    }

    private static var bit: UInt64 { 1 << UInt64(Cpu.current) }

    static func markActive(_ space: UserAspacePointer) {
        _ = space.pointee.activeCpus.bitwiseOr(bit, ordering: .acquiringAndReleasing)
    }

    static func loadTables(_ space: UserAspacePointer?) {
        if let space {
            arch_switch_user_tables(space.pointee.arch.rootLow, space.pointee.asid, Asids.flushOnSwitch ? 1 : 0)
        } else {
            arch_switch_user_tables(kernelAspace.kernelOnlyRoot, 0, Asids.flushOnSwitch ? 1 : 0)
        }
    }

    static func unmarkActive(_ space: UserAspacePointer) {
        _ = space.pointee.activeCpus.bitwiseAnd(~bit, ordering: .acquiringAndReleasing)
    }

    /// rv64 with ASIDs. (amd64 has no PCIDs here: a CR3 load drops the
    /// non-global entries and paging-structure caches.)
    static var keepsEntriesAcrossSwitches: Bool { Asids.keepsEntriesAcrossSwitches }

    /// RISC-V's sfence.vma with an address orders leaf entries only; amd64's
    /// invlpg and arm64's `tlbi vaae1is` drop cached table entries too.
    static var addressFenceIsLeafOnly: Bool {
        #if arch(riscv64)
        true
        #else
        false
        #endif
    }

    /// More pages than a shootdown goes through one at a time.
    static var everything: Range { Range(start: 0, size: 1 << 30) }

    static func activeAfterBarrier(_ space: UserAspacePointer) -> UInt64 {
        space.pointee.activeCpus.bitwiseOr(0, ordering: .sequentiallyConsistent).oldValue
    }

    static func finishLocal() { arch_tlb_invalidate_wait() }
    static func fenceAllLocal() { arch_tlb_invalidate_all() }
    static func flushRemote(_ range: Range, cpus: UInt64) {
        TlbShootdown.flushOthers(range.start, range.size, cpus: cpus)
    }
    static func storeBarrier() { arch_store_barrier() }
    static func covering(_ a: Range, _ b: Range) -> Range {
        let start = min(a.start, b.start)
        return Range(start: start, size: max(a.start + a.size, b.start + b.size) - start)
    }
}

/// One address space's page tables and the operations of Zircon's
/// ArchVmAspace: map, unmap, protect, query.
///
/// Tables come from the PMM (state `.mmu`) and are reached through the
/// physmap; tables emptied by unmap go back to the PMM (never the roots).
/// Every entry change is followed by TLB invalidation for its address
/// (broadcast on arm64); on amd64/rv64 each operation ends with a
/// TlbShootdown of its range on the other CPUs.
/// Not locked: the owning address space serializes calls.
///
/// Splitting a large page is break-before-make on arm64, so a split must
/// not cover memory in use while it happens (e.g. the page tables
/// themselves): don't split the physmap.
struct ArchAspace {
    let rootLow: UInt64
    let rootHigh: UInt64
    /// Never free the tables the root points at (the kernel's on amd64/
    /// rv64: user roots copy those entries, so they must never change).
    var pinsTopLevel = false
    /// The UserAspaceRecord these tables belong to (0: the kernel's), whose
    /// `activeCpus` says which CPUs a shootdown must reach.
    var owner: UInt64 = 0

    init(rootLow: UInt64, rootHigh: UInt64) {
        self.rootLow = rootLow
        self.rootHigh = rootHigh
    }

    private typealias Format = PageTableFormat
    private static var entriesPerTable: Int { 512 }
    private static var lastLevel: Int { Format.levels - 1 }
    private static var smallPage: UInt64 { Format.pageSize(level: Format.levels - 1) }

    // MARK: Map

    /// Maps [virt, virt+size) to [phys, phys+size) with the largest pages
    /// that fit. Anything already mapped in the range is an error (nothing
    /// is changed for the overlapping page; earlier pages stay mapped).
    func map(virt: UInt64, phys: UInt64, size: UInt64, _ attributes: MapAttributes) throws(VmError) {
        try checkRange(virt, size)
        guard phys % Self.smallPage == 0 else { throw .unaligned(phys) }
        var linked = false
        // A failure part way still published what it linked and mapped.
        defer { published(.init(start: virt, size: size), tables: linked) }
        try mapRun(virt: virt, phys: phys, size: size, attributes, linked: &linked)
    }

    /// Maps the first `count` of `pages` (small pages, each its own physical
    /// address) at virt, virt + page, ...: one publication for them all.
    func map(virt: UInt64, pages: borrowing InlineArray<32, UInt64>, count: Int,
             _ attributes: MapAttributes) throws(VmError) {
        let size = UInt64(count) * Self.smallPage
        try checkRange(virt, size)
        var linked = false
        defer { published(.init(start: virt, size: size), tables: linked) }
        for i in 0..<count {
            guard pages[i] % Self.smallPage == 0 else { throw .unaligned(pages[i]) }
            try mapOne(virt: virt + UInt64(i) * Self.smallPage, phys: pages[i], level: Self.lastLevel,
                       attributes, linked: &linked)
        }
    }

    /// The other CPUs' half of filling holes in [range).
    private func published(_ range: KernelTlb.Range, tables: Bool) {
        #if !arch(x86_64)
        // amd64 caches no not-present entries (SDM 4.10.2.3, 4.10.3.1), so
        // filling holes needs no remote flush, and every user page fault
        // used to wait for every CPU to answer an IPI (K9f: most of spawn
        // to main). RISC-V without Svvptc may cache invalid entries.
        TlbLife<KernelTlb>.changed(space, range, tables: tables)
        #endif
    }

    private func mapRun(virt: UInt64, phys: UInt64, size: UInt64, _ attributes: MapAttributes,
                        linked: inout Bool) throws(VmError) {
        var virt = virt, phys = phys, left = size
        while left > 0 {
            var level = Self.lastLevel
            for candidate in 0..<Format.levels where Format.leafAllowed(level: candidate) {
                let page = Format.pageSize(level: candidate)
                if virt % page == 0, phys % page == 0, left >= page {
                    level = candidate
                    break
                }
            }
            try mapOne(virt: virt, phys: phys, level: level, attributes, linked: &linked)
            let page = Format.pageSize(level: level)
            virt &+= page
            phys += page
            left -= page
        }
    }

    private func mapOne(virt: UInt64, phys: UInt64, level: Int, _ attributes: MapAttributes,
                        linked: inout Bool) throws(VmError) {
        var table = root(virt)
        for walk in 0..<level {
            let slot = unsafe entries(table) + Format.index(virt, level: walk)
            let entry = unsafe slot.pointee
            if Format.isPresent(entry) {
                guard Format.isTable(entry, level: walk) else { throw .alreadyMapped(virt) }
                table = Format.address(entry)
            } else {
                let next = try allocateTable()
                TlbLife<KernelTlb>.link { unsafe slot.pointee = Format.table(next) }
                linked = true
                table = next
            }
        }
        let slot = unsafe entries(table) + Format.index(virt, level: level)
        guard unsafe !Format.isPresent(slot.pointee) else { throw .alreadyMapped(virt) }
        unsafe slot.pointee = Format.leaf(phys, level: level, attributes)
        // Not present before: nothing to invalidate but RISC-V's (no
        // Svvptc), and no broadcast TLBI to wait for on arm64.
        arch_tlb_publish_page(virt)
    }

    // MARK: Unmap / protect

    /// Unmaps everything in [virt, virt+size), splitting large pages that
    /// are only partly covered. Holes are fine.
    func unmap(virt: UInt64, size: UInt64) throws(VmError) {
        try checkRange(virt, size)
        // Emptied tables are freed only after every CPU has flushed (review
        // fix: another CPU's walk cache could still reach a table already
        // reused as someone's page). Each cleared entry's invalidation is
        // started, and waited for once here (arm64: one `dsb ish` for the
        // range, not one a page).
        var freed: UInt64 = 0
        var tables = false
        var flush = KernelTlb.Range(start: virt, size: size)
        defer { TlbLife<KernelTlb>.unmapped(space, flush, tables: tables) { freeTables(freed) } }
        try update(table: root(virt), level: 0, start: virt, end: virt + size, .unmap, freed: &freed, tables: &tables,
                   flush: &flush)
    }

    /// Changes the attributes of everything mapped in [virt, virt+size),
    /// splitting large pages that are only partly covered. Holes are skipped.
    func protect(virt: UInt64, size: UInt64, _ attributes: MapAttributes) throws(VmError) {
        try checkRange(virt, size)
        var none: UInt64 = 0  // protect empties no table
        var tables = false  // but may split a large page
        var flush = KernelTlb.Range(start: virt, size: size)
        defer { TlbLife<KernelTlb>.changed(space, flush, tables: tables) }
        try update(table: root(virt), level: 0, start: virt, end: virt + size, .protect(attributes), freed: &none,
                   tables: &tables, flush: &flush)
    }

    /// A user address space's large page partly covered by a change, whose
    /// table to split it can't be had, is cleared whole instead (Zircon's
    /// ENLARGE): every user mapping faults its pages back in, so unmap and
    /// protect don't fail for want of memory. The kernel's own tables
    /// can't refault, so there the change fails.
    private var enlargesOnFailedSplit: Bool { owner != 0 }

    /// Whose CPUs a change must reach (nil: the kernel's tables, everyone's).
    private var space: UserAspacePointer? { owner == 0 ? nil : UserAspacePointer(address: owner) }

    private enum Operation {
        case unmap
        case protect(MapAttributes)
    }

    /// Applies `operation` to [start, end) within `table` (a table at `level`).
    /// Tables an unmap empties are chained onto `freed` (through their
    /// first entry: a page address, never a present entry) for
    /// `freeTables` after the shootdown.
    private func update(table: UInt64, level: Int, start: UInt64, end: UInt64, _ operation: Operation,
                        freed: inout UInt64, tables: inout Bool, flush: inout KernelTlb.Range) throws(VmError) {
        let size = Format.pageSize(level: level)
        var virt = start
        while virt < end {
            let entryBase = virt & ~(size - 1)
            let entryEnd = entryBase &+ size  // 0 at the very top of the address space
            let chunkEnd = (entryEnd == 0 || entryEnd > end) ? end : entryEnd
            let slot = unsafe entries(table) + Format.index(virt, level: level)
            let entry = unsafe slot.pointee

            if Format.isTable(entry, level: level) {
                let child = Format.address(entry)
                try update(table: child, level: level + 1, start: virt, end: chunkEnd, operation, freed: &freed,
                           tables: &tables, flush: &flush)
                if case .unmap = operation, !(level == 0 && pinsTopLevel), unsafe isEmpty(child) {
                    unsafe slot.pointee = 0
                    arch_tlb_invalidate_page_start(entryBase)  // drops walk-cache entries too
                    unsafe entries(child).pointee = freed
                    freed = child
                    tables = true
                }
            } else if Format.isPresent(entry) {
                if virt == entryBase, chunkEnd &- entryBase == size {
                    switch operation {
                    case .unmap:
                        unsafe slot.pointee = 0
                        arch_tlb_invalidate_page_start(entryBase)
                    case .protect(let attributes):
                        let new = Format.leaf(Format.leafAddress(entry, level: level), level: level, attributes)
                        // The memory type as encoded: `uncached` reads back
                        // as the type it shares (writeCombining on arm64).
                        let retyped = Format.attributes(entry, level: level).cache != Format.attributes(new, level: level).cache
                        unsafe replace(slot, with: new, at: entryBase, breakFirst: retyped)
                    }
                } else {
                    let child: UInt64
                    do throws(VmError) {
                        child = unsafe try split(slot, level: level, at: entryBase)
                    } catch {
                        guard enlargesOnFailedSplit else { throw error }
                        unsafe slot.pointee = 0
                        arch_tlb_invalidate_page(entryBase)  // the whole block, waited for
                        TlbLife<KernelTlb>.enlarged(&flush, to: .init(start: entryBase, size: size))
                        virt = chunkEnd
                        continue
                    }
                    tables = true
                    try update(table: child, level: level + 1, start: virt, end: chunkEnd, operation, freed: &freed,
                               tables: &tables, flush: &flush)
                }
            }
            virt = chunkEnd
        }
    }

    /// Replaces the large leaf in `slot` with a table of next-level leaves
    /// mapping the same memory with the same attributes. Returns the table.
    @unsafe private func split(_ slot: UnsafeMutablePointer<UInt64>, level: Int, at base: UInt64) throws(VmError) -> UInt64 {
        let entry = unsafe slot.pointee
        let attributes = Format.attributes(entry, level: level)
        let physical = Format.leafAddress(entry, level: level)
        let childSize = Format.pageSize(level: level + 1)
        let child = try allocateTable()
        let childEntries = unsafe entries(child)
        for i in 0..<Self.entriesPerTable {
            unsafe childEntries[i] = Format.leaf(physical + UInt64(i) * childSize, level: level + 1, attributes)
        }
        // A change of block size: break-before-make on arm64.
        TlbLife<KernelTlb>.link { unsafe replace(slot, with: Format.table(child), at: base, breakFirst: true) }
        return child
    }

    /// Writes a new value over a valid entry. Arm requires break-before-make
    /// (invalid, TLBI, new) when output address, memory type or block size
    /// change; permission-only changes may be made in place.
    @unsafe private func replace(_ slot: UnsafeMutablePointer<UInt64>, with entry: UInt64, at virt: UInt64, breakFirst: Bool) {
        #if arch(arm64)
        if breakFirst {
            unsafe slot.pointee = 0
            arch_tlb_invalidate_page(virt)
        }
        #endif
        unsafe slot.pointee = entry
        arch_tlb_invalidate_page(virt)
    }

    // MARK: Query

    /// What `virt` translates to, if it is mapped.
    func query(_ virt: UInt64) -> Translation? {
        var table = root(virt)
        for level in 0..<Format.levels {
            let entry = unsafe entries(table)[Format.index(virt, level: level)]
            guard Format.isPresent(entry) else { return nil }
            if Format.isTable(entry, level: level) {
                table = Format.address(entry)
                continue
            }
            let size = Format.pageSize(level: level)
            return Translation(physical: Format.leafAddress(entry, level: level) + (virt & (size - 1)),
                               attributes: Format.attributes(entry, level: level), pageSize: size)
        }
        return nil
    }

    // MARK: Accessed bits (K14a: page aging)

    /// The leaf entry mapping `virt`, if anything is mapped there.
    @unsafe private func leafSlot(_ virt: UInt64) -> UnsafeMutablePointer<UInt64>? {
        var table = root(virt)
        for level in 0..<Format.levels {
            let slot = unsafe entries(table) + Format.index(virt, level: level)
            let entry = unsafe slot.pointee
            guard Format.isPresent(entry) else { return nil }
            if Format.isTable(entry, level: level) {
                table = Format.address(entry)
                continue
            }
            return unsafe slot
        }
        return nil
    }

    /// Clears the accessed bit of the leaf mapping `virt` and says whether
    /// it was set; nil if nothing is mapped there. The entry's invalidation
    /// is only started (amd64, rv64: this CPU's; arm64: the broadcast, not
    /// waited for): the caller finishes it on every CPU once it has harvested
    /// a range (`flushAccessed`), so an access after that sets the bit again
    /// (or, where the hardware doesn't, faults to `markAccessed`). A store,
    /// not an atomic: the hardware only ever sets A (and D, which croi's
    /// leaves start with), so a race loses at most an access just made.
    func harvestAccessed(_ virt: UInt64) -> Bool? {
        guard let slot = unsafe leafSlot(virt) else { return nil }
        let entry = unsafe slot.pointee
        guard entry & Format.accessedBit != 0 else { return false }
        unsafe slot.pointee = entry & ~Format.accessedBit
        arch_tlb_invalidate_page_start(virt & ~(Self.smallPage - 1))
        return true
    }

    /// Sets the accessed bit of the leaf mapping `virt` (an access-flag
    /// fault on arm64, a Svade fault on rv64). False if nothing is mapped.
    func markAccessed(_ virt: UInt64) -> Bool {
        guard let slot = unsafe leafSlot(virt) else { return false }
        let entry = unsafe slot.pointee
        if entry & Format.accessedBit == 0 {
            unsafe slot.pointee = entry | Format.accessedBit
            arch_tlb_invalidate_page(virt & ~(Self.smallPage - 1))
        }
        return true
    }

    /// Finishes harvesting [start, start+size): the started invalidations
    /// waited for (arm64: one `dsb ish`), then the other CPUs'.
    func flushAccessed(_ start: UInt64, _ size: UInt64) {
        arch_tlb_invalidate_wait()
        TlbLife<KernelTlb>.changed(space, .init(start: start, size: size), tables: false)
    }

    // MARK: User address spaces

    /// Top-level slots of the kernel half, in the root that holds it.
    static var kernelHalf: Range<Int> { 256..<512 }

    /// Gives every kernel-half top-level slot a table, once, so that user
    /// roots can copy the kernel half and stay current (amd64, rv64; on
    /// arm64 the kernel half is TTBR1's and nothing is copied).
    mutating func populateKernelHalf() throws(VmError) {
        #if arch(x86_64) || arch(riscv64)
        let slots = unsafe entries(rootHigh)
        for i in Self.kernelHalf where unsafe slots[i] == 0 {
            unsafe slots[i] = Format.table(try allocateTable())
        }
        #endif
        pinsTopLevel = true
    }

    /// A new user address space's tables: an empty user half, sharing the
    /// kernel half of `kernel` (amd64/rv64: a root of its own whose kernel
    /// slots copy the kernel's; arm64: a TTBR0 root).
    static func makeUser(sharing kernel: borrowing ArchAspace) throws(VmError) -> ArchAspace {
        guard let root = pmm.allocatePage(.mmu) else { throw .outOfMemory }
        let slots = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(root)))!
        arch_zero_page(KernelLayout.physmap(root))
        #if arch(x86_64) || arch(riscv64)
        let kernelSlots = unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(kernel.rootHigh)))!
        for i in kernelHalf { unsafe slots[i] = kernelSlots[i] }
        return ArchAspace(rootLow: root, rootHigh: root)
        #else
        return ArchAspace(rootLow: root, rootHigh: kernel.rootHigh)
        #endif
    }

    /// Frees a user address space's tables: everything below the user half
    /// of the root, then the root (the pages they map are their owners').
    /// Nothing may be using it.
    func destroyUser() {
        let slots = unsafe entries(rootLow)
        for i in 0..<Self.kernelHalf.lowerBound where Format.isTable(unsafe slots[i], level: 0) {
            freeTables(Format.address(unsafe slots[i]), level: 1)
        }
        pmm.free(rootLow)
    }

    #if CROI_DEBUG
    /// Every present leaf of the user half, for PageTableAudit.
    func forEachUserLeaf(_ body: (_ virt: UInt64, _ phys: UInt64, _ size: UInt64, _ attributes: MapAttributes) -> Void) {
        leaves(rootLow, level: 0, base: 0, entries: Self.kernelHalf.lowerBound, body)
    }

    private func leaves(_ table: UInt64, level: Int, base: UInt64, entries count: Int,
                        _ body: (UInt64, UInt64, UInt64, MapAttributes) -> Void) {
        let slots = unsafe entries(table)
        let size = Format.pageSize(level: level)
        for i in 0..<count {
            let entry = unsafe slots[i]
            guard Format.isPresent(entry) else { continue }
            let virt = base + UInt64(i) * size
            if Format.isTable(entry, level: level) {
                leaves(Format.address(entry), level: level + 1, base: virt, entries: Self.entriesPerTable, body)
            } else {
                body(virt, Format.leafAddress(entry, level: level), size, Format.attributes(entry, level: level))
            }
        }
    }
    #endif

    private func freeTables(_ table: UInt64, level: Int) {
        let slots = unsafe entries(table)
        for i in 0..<Self.entriesPerTable where Format.isTable(unsafe slots[i], level: level) {
            freeTables(Format.address(unsafe slots[i]), level: level + 1)
        }
        pmm.free(table)
    }

    // MARK: Helpers

    private func root(_ virt: UInt64) -> UInt64 { virt >> 63 != 0 ? rootHigh : rootLow }

    /// Page aligned, non-empty, no wrap, within one half (one root on arm64).
    private func checkRange(_ virt: UInt64, _ size: UInt64) throws(VmError) {
        guard virt % Self.smallPage == 0, size % Self.smallPage == 0, size > 0 else { throw .unaligned(virt) }
        let (last, overflow) = virt.addingReportingOverflow(size - 1)
        guard !overflow, virt >> 63 == last >> 63 else { throw .outOfRange(virt) }
    }

    private func allocateTable() throws(VmError) -> UInt64 {
        if TableFaults.fails() { throw .outOfMemory }  // a debug build's self-test
        guard let phys = pmm.allocatePage(.mmu) else { throw .outOfMemory }
        arch_zero_page(KernelLayout.physmap(phys))
        return phys
    }

    private func freeTables(_ chain: UInt64) {
        var table = chain
        while table != 0 {
            let next = unsafe entries(table).pointee
            unsafe entries(table).pointee = 0
            pmm.free(table)
            table = next
        }
    }

    private func entries(_ table: UInt64) -> UnsafeMutablePointer<UInt64> {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(table)))!
    }

    @unsafe private func isEmpty(_ table: UInt64) -> Bool {
        let e = unsafe entries(table)
        for i in 0..<Self.entriesPerTable where unsafe e[i] != 0 {
            return false
        }
        return true
    }
}
