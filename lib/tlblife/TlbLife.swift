// SPDX-License-Identifier: BSD-3-Clause

// The order of TLB maintenance: loading an address space, finishing a change
// to its page tables, and freeing what the change emptied. Generic over a
// world (D166's pattern; Swift, with no imports). The kernel compiles this
// file into its own module (kernel/CMakeLists.txt) over its CPUs
// (Vm/ArchAspace.swift), and TlbLifeCheckTests runs the same file on the
// model checker. IpiLife.swift is the cross-CPU call a remote flush uses.
//
// The rules:
// - a CPU marks itself active before it loads a space's tables, and clears
//   its old space's mark only after loading the new ones;
// - the mask of active CPUs is read after a full barrier, so a CPU missing
//   from it loads the tables after the change;
// - where entries outlive a switch (ASIDs), the mask says nothing: flush all;
// - an emptied table is freed only after every flush;
// - where a fence by address covers only leaf entries (RISC-V), a change of
//   a table pointer takes a fence of everything;
// - a new table's contents are stored before the pointer to it;
// - a large entry cleared whole, because the table to split it couldn't be
//   had, is flushed whole: the change's range grows to cover all it mapped,
//   so no translation outlives an entry (a later change flushes only what
//   it finds present).

/// What the logic touches.
public protocol TlbWorld {
    /// An address space with a mask of the CPUs that have it loaded.
    associatedtype Space
    /// What a remote flush covers.
    associatedtype Range

    // Loading, on this CPU, interrupts masked.
    static func markActive(_ space: Space)
    static func loadTables(_ space: Space?)
    static func unmarkActive(_ space: Space)

    // Finishing a change, on the CPU that made it.
    static var keepsEntriesAcrossSwitches: Bool { get }
    /// A fence by address leaves cached table pointers.
    static var addressFenceIsLeafOnly: Bool { get }
    static var everything: Range { get }
    /// The active mask, read after a full barrier.
    static func activeAfterBarrier(_ space: Space) -> UInt64
    static func finishLocal()
    static func fenceAllLocal()
    static func flushRemote(_ range: Range, cpus: UInt64)
    static func storeBarrier()
    /// The smallest range holding both.
    static func covering(_ a: Range, _ b: Range) -> Range

    // The logic broken on purpose, as it was or could be, for the checker to
    // catch. The kernel's world has the defaults, and none of what only
    // these need.
    static var clearsOldFirst: Bool { get }
    static var readsMaskPlainly: Bool { get }
    static func activePlain(_ space: Space) -> UInt64
    static var targetsDespiteKeeping: Bool { get }
    static var freesBeforeFlush: Bool { get }
    static var fencesTablesByAddress: Bool { get }
    static var linksWithoutBarrier: Bool { get }
    static var narrowsEnlarged: Bool { get }
}

public extension TlbWorld {
    static var clearsOldFirst: Bool { false }
    static var readsMaskPlainly: Bool { false }
    static func activePlain(_ space: Space) -> UInt64 { activeAfterBarrier(space) }
    static var targetsDespiteKeeping: Bool { false }
    static var freesBeforeFlush: Bool { false }
    static var fencesTablesByAddress: Bool { false }
    static var linksWithoutBarrier: Bool { false }
    static var narrowsEnlarged: Bool { false }
}

public enum TlbLife<W: TlbWorld> {
    /// This CPU leaves `old` for `space` (nil: the kernel alone).
    public static func activate(_ space: W.Space?, replacing old: W.Space?) {
        if W.clearsOldFirst, let old { W.unmarkActive(old) }
        if let space { W.markActive(space) }
        W.loadTables(space)
        if !W.clearsOldFirst, let old { W.unmarkActive(old) }
    }

    /// Stores the pointer to a table whose contents are written.
    public static func link(_ store: () -> Void) {
        if !W.linksWithoutBarrier { W.storeBarrier() }
        store()
    }

    /// A large entry was cleared whole (no table to split it): the change's
    /// flush, `range`, grows to cover `block`, everything it mapped.
    public static func enlarged(_ range: inout W.Range, to block: W.Range) {
        if !W.narrowsEnlarged { range = W.covering(range, block) }
    }

    /// After entries changed and were invalidated on this CPU: the other
    /// CPUs'. `space` nil: the kernel's tables, loaded everywhere. `tables`:
    /// a table pointer changed too.
    public static func changed(_ space: W.Space?, _ range: W.Range, tables: Bool) {
        var range = range
        if tables && W.addressFenceIsLeafOnly && !W.fencesTablesByAddress {
            W.fenceAllLocal()
            range = W.everything
        }
        guard let space, !W.keepsEntriesAcrossSwitches || W.targetsDespiteKeeping else {
            W.flushRemote(range, cpus: ~0)
            return
        }
        let cpus = W.readsMaskPlainly ? W.activePlain(space) : W.activeAfterBarrier(space)
        W.flushRemote(range, cpus: cpus)
    }

    /// Ends an unmap: `free` returns the tables it emptied.
    public static func unmapped(_ space: W.Space?, _ range: W.Range, tables: Bool, free: () -> Void) {
        W.finishLocal()
        if W.freesBeforeFlush { free() }
        changed(space, range, tables: tables)
        if !W.freesBeforeFlush { free() }
    }
}
