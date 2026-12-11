// SPDX-License-Identifier: BSD-3-Clause

// A process's handle table: values, lookup, and the operations that consume
// a handle, generic over a world. Swift, with no imports: the kernel
// compiles this file into its own module (kernel/CMakeLists.txt) over its
// tables and objects (Object/HandleTable.swift), and the host's HandleLife
// target compiles the same file for HandleLifeCheckTests, whose world is a
// model the checker (lib/check) explores every interleaving of (D166's
// pattern).
//
// A value is bits 31:10 slot + 1, 9:2 the slot's generation, 1:0 set
// (Zircon's fixed bits). The lowest free slot is taken first, and a slot's
// generation moves on when it is freed, so a stale value is refused until
// the generation comes round again.
//
// A slot holds one reference to its object and counts as one of its
// handles. A table's lock guards its slots; nothing else is locked under it
// (but a second table's, in `precedes` order). A process's lock, which keeps
// its table alive, comes before a table's, and no handle is closed under it:
// the handle may be the process's own, whose waits end under that lock.

/// Zircon's order where more than one applies: bad handle, wrong type,
/// access denied.
public enum HandleError: Error {
    case badHandle, wrongType, accessDenied, invalidArgs, noResources, noMemory, badState
}

/// What the logic touches.
public protocol HandleWorld {
    associatedtype Table: Equatable
    associatedtype Object
    associatedtype Kind: Equatable
    associatedtype Process

    static var maxHandles: Int { get }
    static var generationMask: UInt32 { get }
    /// Asks a duplicate or replacement for the rights the original has.
    static var sameRights: UInt32 { get }
    static var duplicateRight: UInt32 { get }

    // A table (its lock guards these).
    static func withLock<R>(_ table: Table, _ body: () throws(HandleError) -> R) throws(HandleError) -> R
    /// An order for holding two tables' locks.
    static func precedes(_ a: Table, _ b: Table) -> Bool
    static func slotCount(_ table: Table) -> Int
    /// One more slot, empty, at generation 0; false with no memory for it.
    static func addSlot(_ table: Table) -> Bool
    static func object(_ table: Table, _ slot: Int) -> Object?
    static func rights(_ table: Table, _ slot: Int) -> UInt32
    static func generation(_ table: Table, _ slot: Int) -> UInt32
    static func fill(_ table: Table, _ slot: Int, _ object: Object, _ rights: UInt32)
    static func empty(_ table: Table, _ slot: Int, generation: UInt32)
    /// No slot below this is free.
    static func firstFree(_ table: Table) -> Int
    static func setFirstFree(_ table: Table, _ slot: Int)
    static func addCount(_ table: Table, _ delta: Int)

    /// Runs `body` under `process`'s lock with its table, which stays for
    /// that long; nil if it has none any more.
    static func withTable<R>(of process: Process,
                             _ body: (Table?) throws(HandleError) -> R) throws(HandleError) -> R

    // Objects.
    static func kind(_ object: Object) -> Kind
    static func retain(_ object: Object)
    static func release(_ object: Object)
    static func addHandleCount(_ object: Object, _ delta: Int)
    /// A handle is closed: waits through it end, the object has one handle
    /// fewer, and the slot's reference is dropped. No lock held.
    static func closed(_ table: Table, _ value: UInt32, _ object: Object)
    /// A handle is taken out, its reference to the caller: waits through it
    /// end. No lock held.
    static func taken(_ table: Table, _ value: UInt32, _ object: Object)

    // The logic broken on purpose, as it was, for the checker to catch.
    // The kernel's world has the defaults.
    /// replace looks up, adds and closes in separate steps.
    static var replacesInSteps: Bool { get }
    /// move does the same.
    static var movesInSteps: Bool { get }
    /// duplicate does the same.
    static var duplicatesInSteps: Bool { get }
    /// take counts the handle gone, though it is going somewhere else.
    static var takeUncounts: Bool { get }
}

public extension HandleWorld {
    static var replacesInSteps: Bool { false }
    static var movesInSteps: Bool { false }
    static var duplicatesInSteps: Bool { false }
    static var takeUncounts: Bool { false }
}

public enum HandleLife<W: HandleWorld> {
    @inline(__always)
    public static func value(_ slot: Int, _ generation: UInt32) -> UInt32 {
        UInt32(slot + 1) << 10 | (generation & W.generationMask) << 2 | 3
    }

    /// The slot `value` names. Lock held.
    @inline(__always)
    public static func slot(_ table: W.Table, _ value: UInt32) throws(HandleError) -> Int {
        guard value & 3 == 3 else { throw .badHandle }
        let slot = Int(value >> 10) - 1
        guard slot >= 0, slot < W.slotCount(table), W.object(table, slot) != nil,
              W.generation(table, slot) == (value >> 2) & W.generationMask else { throw .badHandle }
        return slot
    }

    /// Puts `object` in the lowest free slot, which takes over one of the
    /// caller's references. Lock held.
    @inline(__always)
    private static func place(_ table: W.Table, _ object: W.Object, _ rights: UInt32) throws(HandleError) -> UInt32 {
        var slot = W.firstFree(table)
        while slot < W.slotCount(table), W.object(table, slot) != nil { slot += 1 }
        if slot == W.slotCount(table) {
            guard slot < W.maxHandles else { throw .noResources }
            guard W.addSlot(table) else { throw .noMemory }
        }
        W.setFirstFree(table, slot + 1)
        W.fill(table, slot, object, rights)
        W.addCount(table, 1)
        W.addHandleCount(object, 1)
        return value(slot, W.generation(table, slot))
    }

    /// Empties `slot`, so its value goes stale. Lock held.
    @inline(__always)
    private static func free(_ table: W.Table, _ slot: Int) {
        W.empty(table, slot, generation: (W.generation(table, slot) &+ 1) & W.generationMask)
        W.addCount(table, -1)
        if slot < W.firstFree(table) { W.setFirstFree(table, slot) }
    }

    /// A handle to `object`, taking over the caller's reference.
    public static func add(_ table: W.Table, _ object: W.Object, rights: UInt32) throws(HandleError) -> UInt32 {
        try W.withLock(table) { () throws(HandleError) -> UInt32 in try place(table, object, rights) }
    }

    /// The object (retained) and rights behind `value`, if it is of `kind`
    /// and has `need`.
    public static func get(_ table: W.Table, _ value: UInt32, kind: W.Kind?,
                           need: UInt32) throws(HandleError) -> (W.Object, UInt32) {
        try W.withLock(table) { () throws(HandleError) -> (W.Object, UInt32) in
            let slot = try slot(table, value)
            let object = W.object(table, slot)!
            let rights = W.rights(table, slot)
            if let kind, W.kind(object) != kind { throw .wrongType }
            guard rights & need == need else { throw .accessDenied }
            W.retain(object)
            return (object, rights)
        }
    }

    public static func rights(_ table: W.Table, _ value: UInt32) throws(HandleError) -> UInt32 {
        try W.withLock(table) { () throws(HandleError) -> UInt32 in W.rights(table, try slot(table, value)) }
    }

    public static func close(_ table: W.Table, _ value: UInt32) throws(HandleError) {
        let object = try W.withLock(table) { () throws(HandleError) -> W.Object in
            let slot = try slot(table, value)
            let object = W.object(table, slot)!
            free(table, slot)
            return object
        }
        W.closed(table, value, object)
    }

    /// `close`, handing the slot's reference and rights to the caller. The
    /// handle still counts: the caller gives that count up once something
    /// else counts the handle, or when it drops the reference.
    public static func take(_ table: W.Table, _ value: UInt32) throws(HandleError) -> (W.Object, UInt32) {
        let entry = try W.withLock(table) { () throws(HandleError) -> (W.Object, UInt32) in
            let slot = try slot(table, value)
            let entry = (W.object(table, slot)!, W.rights(table, slot))
            free(table, slot)
            if W.takeUncounts { W.addHandleCount(entry.0, -1) }
            return entry
        }
        W.taken(table, value, entry.0)
        return entry
    }

    /// A second handle with `rights`: a subset of the original's, or
    /// `sameRights`. Needs the duplicate right. One step, so the object
    /// can't lose its last handle and then be given another.
    public static func duplicate(_ table: W.Table, _ value: UInt32,
                                 rights: UInt32) throws(HandleError) -> UInt32 {
        if W.duplicatesInSteps { return try duplicateInSteps(table, value, rights: rights) }
        return try W.withLock(table) { () throws(HandleError) -> UInt32 in
            let slot = try slot(table, value)
            let object = W.object(table, slot)!
            let have = W.rights(table, slot)
            guard have & W.duplicateRight == W.duplicateRight else { throw .accessDenied }
            let wanted = rights & W.sameRights != 0 ? have : rights
            guard have & wanted == wanted else { throw .invalidArgs }
            W.retain(object)
            do throws(HandleError) {
                return try place(table, object, wanted)
            } catch {
                W.release(object)  // not the last: the original's stays
                throw error
            }
        }
    }

    private static func duplicateInSteps(_ table: W.Table, _ value: UInt32,
                                         rights: UInt32) throws(HandleError) -> UInt32 {
        let (object, have) = try get(table, value, kind: nil, need: W.duplicateRight)
        let wanted = rights & W.sameRights != 0 ? have : rights
        guard have & wanted == wanted else {
            W.release(object)
            throw .invalidArgs
        }
        do throws(HandleError) {
            return try add(table, object, rights: wanted)
        } catch {
            W.release(object)
            throw error
        }
    }

    /// Replaces `value` with a new handle with `rights` (a subset); the old
    /// one is gone even if this fails. One step: of calls using a handle up,
    /// one gets it.
    public static func replace(_ table: W.Table, _ value: UInt32,
                               rights: UInt32) throws(HandleError) -> UInt32 {
        if W.replacesInSteps { return try replaceInSteps(table, value, rights: rights) }
        let (object, added, failure) = try W.withLock(table) {
            () throws(HandleError) -> (W.Object, UInt32, HandleError?) in
            let slot = try slot(table, value)
            let object = W.object(table, slot)!
            let have = W.rights(table, slot)
            let wanted = rights & W.sameRights != 0 ? have : rights
            var added: UInt32 = 0
            var failure: HandleError? = have & wanted == wanted ? nil : .invalidArgs
            if failure == nil {
                // The new handle first, in another slot.
                W.retain(object)
                do throws(HandleError) {
                    added = try place(table, object, wanted)
                } catch {
                    W.release(object)  // not the last: the old slot's stays
                    failure = error
                }
            }
            free(table, slot)
            return (object, added, failure)
        }
        W.closed(table, value, object)
        if let failure { throw failure }
        return added
    }

    private static func replaceInSteps(_ table: W.Table, _ value: UInt32,
                                       rights: UInt32) throws(HandleError) -> UInt32 {
        let (object, have) = try get(table, value, kind: nil, need: 0)
        let wanted = rights & W.sameRights != 0 ? have : rights
        guard have & wanted == wanted else {
            try close(table, value)
            W.release(object)
            throw .invalidArgs
        }
        // The new handle first: the count never passes through zero.
        let added: UInt32
        do throws(HandleError) {
            added = try add(table, object, rights: wanted)
        } catch {
            W.release(object)
            try close(table, value)
            throw error
        }
        do throws(HandleError) { try close(table, value) } catch {}  // closed meanwhile: gone either way
        return added
    }

    /// Moves `value` (needs `need`) from `source` into `process`'s table;
    /// its value there. The handle's errors come before BAD_STATE. One step,
    /// under both tables' locks: of calls using a handle up, one gets it,
    /// and one that fails has added nothing.
    public static func move(_ value: UInt32, from source: W.Table, into process: W.Process,
                            need: UInt32) throws(HandleError) -> UInt32 {
        if W.movesInSteps { return try moveInSteps(value, from: source, into: process, need: need) }
        let (object, added) = try W.withTable(of: process) {
            (target: W.Table?) throws(HandleError) -> (W.Object, UInt32) in
            guard let target else {
                try W.withLock(source) { () throws(HandleError) -> Void in _ = try movable(source, value, need) }
                throw .badState
            }
            return try withBoth(source, target) { () throws(HandleError) -> (W.Object, UInt32) in
                let slot = try movable(source, value, need)
                let object = W.object(source, slot)!
                W.retain(object)
                let added: UInt32
                do throws(HandleError) {
                    added = try place(target, object, W.rights(source, slot))
                } catch {
                    W.release(object)  // not the last: the source's stays
                    throw error
                }
                free(source, slot)
                return (object, added)
            }
        }
        W.closed(source, value, object)  // the process's lock dropped
        return added
    }

    /// The slot of a handle that may be moved. Lock held.
    private static func movable(_ table: W.Table, _ value: UInt32, _ need: UInt32) throws(HandleError) -> Int {
        let slot = try slot(table, value)
        guard W.rights(table, slot) & need == need else { throw .accessDenied }
        return slot
    }

    private static func withBoth<R>(_ a: W.Table, _ b: W.Table,
                                    _ body: () throws(HandleError) -> R) throws(HandleError) -> R {
        if a == b { return try W.withLock(a, body) }
        let first = W.precedes(a, b) ? a : b
        let second = first == a ? b : a
        return try W.withLock(first) { () throws(HandleError) -> R in try W.withLock(second, body) }
    }

    private static func moveInSteps(_ value: UInt32, from source: W.Table, into process: W.Process,
                                    need: UInt32) throws(HandleError) -> UInt32 {
        let (object, rights) = try get(source, value, kind: nil, need: need)
        let added: UInt32
        do throws(HandleError) {
            added = try W.withTable(of: process) { (target: W.Table?) throws(HandleError) -> UInt32 in
                guard let target else { throw .badState }
                return try add(target, object, rights: rights)
            }
        } catch {
            W.release(object)
            throw error
        }
        try close(source, value)
        return added
    }
}
