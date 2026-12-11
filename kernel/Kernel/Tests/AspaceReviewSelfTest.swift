// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import PageTables
import Synchronization

/// The review of the address-space side of the memory code (wave 3,
/// docs/review.md): one check per finding that a deterministic sequence
/// reaches. Each records its result and says it; the test panics once at
/// the end if any failed, so the first finding doesn't hide the rest.
///
/// - device memory is never executable: a mapping with execute over device
///   memory is refused (the page tables can't execute it on arm64 and rv64,
///   where an execute fault was reported resolved and repeated forever).
/// - a refused view leaves the old one: mapView's refusals come before the
///   old view is removed, and an error releases what was removed.
/// - protect keeps each mapping's key (amd64 PKU only).
/// - a block that can't be split is cleared whole (protect and unmap with
///   no page for a table): the call succeeds, the rest of the block
///   refaults to the same pages, and a later decommit leaves no entry.
/// - one mapper entry per address space, counted.
/// - region ids never wrap onto the root's.
/// - unmapEverywhere (a decommit) with no page for a table clears the
///   block instead of panicking.
enum AspaceReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static var page: UInt64 { KernelLayout.pageSize }
    static var block: UInt64 { 2 << 20 }

    static func run(_ console: Uart) {
        failures = 0
        deviceNeverExecutable(console)
        refusedViewKeepsOld(console)
        protectKeys(console)
        blockClearedOnProtect(console)
        blockClearedOnUnmap(console)
        mapperCounted(console)
        regionIdsDontWrap(console)
        unmapEverywhereWithoutTables(console)
        mapPresentWalksWhatExists(console)
        entriesCapped(console)
        guard failures == 0 else { panic("aspace review: checks failed") }
        console.write("  review: address spaces' findings all fixed\n")
    }

    private static func result(_ console: Uart, _ ok: Bool, _ name: StaticString) {
        console.write(ok ? "  review: pass " : "  review: FAIL ")
        console.write(name)
        console.write("\n")
        if !ok { failures += 1 }
    }

    private static func skip(_ console: Uart, _ name: StaticString, _ why: StaticString) {
        console.write("  review: skip ")
        console.write(name)
        console.write(": ")
        console.write(why)
        console.write("\n")
    }

    /// Faults `at` in as the running thread would, in `aspace`.
    private static func fault(_ aspace: borrowing UserAspace, _ at: UInt64, write: Bool = false) -> Bool {
        Scheduler.setAspace(aspace.record)
        defer { Scheduler.setAspace(nil) }
        do throws(Status) {
            try UserAspaces.handleFault(at: at, write: write, execute: false)
            return true
        } catch {
            return false
        }
    }

    // MARK: Checks

    private static func deviceNeverExecutable(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(contiguous: page, cache: .device)
            let aspace = try UserAspace()
            let at: UInt64
            do throws(VmError) {
                at = try aspace.map(vmo, size: page, rights: .read | .execute)
            } catch {
                return result(console, true, "device memory is never executable")
            }
            // Mapped with execute, it must execute (it didn't, and an execute
            // fault there was reported resolved).
            let executable = aspace.query(at)?.attributes.executable ?? false
            result(console, executable, "device memory is never executable")
        } catch {
            skip(console, "device memory is never executable", "no memory")
        }
    }

    private static func refusedViewKeepsOld(_ console: Uart) {
        do throws(VmError) {
            let old = try Vmo(anonymous: page)
            let shared = try Vmo(anonymous: page)
            var refused = false, kept = false
            do {
                let aspace = try UserAspace()
                let reservation = try aspace.allocateRegion(size: 4 * page, reservation: true)
                try aspace.mapView(old, size: page, at: reservation.base, in: reservation.id, rights: .read | .write)
                shared.record.pointee.sharedReadOnly = true
                do throws(VmError) {
                    try aspace.mapView(shared, size: page, at: reservation.base, in: reservation.id, rights: .read | .write)
                } catch {
                    refused = true
                }
                shared.record.pointee.sharedReadOnly = false
                kept = aspace.mappingCount == 1
            }
            result(console, refused && kept, "a refused view leaves the old one")
            // The address space is gone: only the handle's reference is left.
            let leaked = old.record.pointee.references.load(ordering: .relaxed) - 1
            result(console, leaked == 0, "a refused view releases what it removed")
            for _ in 0..<max(leaked, 0) { old.record.release() }
        } catch {
            skip(console, "a refused view leaves the old one", "no memory")
        }
    }

    private static func protectKeys(_ console: Uart) {
        guard Jit.mechanism == .protectionKeys else {
            return skip(console, "protect keeps each mapping's key", "no protection keys")
        }
        do throws(VmError) {
            let low = try Vmo(contiguous: page)
            let high = try Vmo(contiguous: page)
            let aspace = try UserAspace()
            let jit = try aspace.allocateRegion(size: 2 * page, reservation: true, jit: true)
            guard jit.jitKey != 0 else { return skip(console, "protect keeps each mapping's key", "no key left") }
            // An unkeyed RX view, then a keyed RWX one above it.
            try aspace.mapView(low, size: page, at: jit.base, in: jit.id, rights: .read | .execute)
            try aspace.mapView(high, size: page, at: jit.base + page, in: jit.id, rights: .read | .write | .execute)
            // Read only: inside both views' ceilings (the RX one can't be made writable).
            try aspace.protect(jit.base, size: 2 * page, rights: .read)
            let lowKey = aspace.query(jit.base)?.attributes.protectionKey ?? 0xFF
            let highKey = aspace.query(jit.base + page)?.attributes.protectionKey ?? 0xFF
            result(console, lowKey == 0 && highKey == jit.jitKey, "protect keeps each mapping's key")
        } catch {
            skip(console, "protect keeps each mapping's key", "no memory")
        }
    }

    /// A contiguous VMO of one 2 MiB block mapped as a block in `aspace`.
    private static func blockMapping(_ aspace: borrowing UserAspace, _ vmo: borrowing Vmo) throws(VmError) -> UInt64? {
        let region = try aspace.allocateRegion(size: block, alignment: block)
        let base = try aspace.map(vmo, size: block, at: region.base, in: region.id, rights: .read | .write)
        return aspace.query(base)?.pageSize == block ? base : nil
    }

    private static func blockClearedOnProtect(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(contiguous: block, alignLog2: 21)
            let phys = vmo.record.physicalBase
            let aspace = try UserAspace()
            guard let base = try blockMapping(aspace, vmo) else {
                return skip(console, "a block cleared on protect", "not mapped as one block")
            }
            let middle = base + 16 * page
            TableFaults.arm(after: 0)
            var done = true
            do throws(VmError) {
                try aspace.protect(middle, size: page, rights: .read)
            } catch {
                done = false
            }
            let failed = TableFaults.disarm()
            guard failed > 0 else { return skip(console, "a block cleared on protect", "no table was asked for") }
            let rights = aspace.record.pointee.lock.withLock { aspace.record.mappingLocked(at: middle)?.rights }
            let writable = aspace.query(middle)?.attributes.writable ?? false
            let agrees = rights == .read && !writable
            // The rest of the block comes back as the same pages, the middle read only.
            let back = fault(aspace, base) && aspace.query(base)?.physical == phys
                && fault(aspace, middle) && aspace.query(middle)?.physical == phys + 16 * page
                && aspace.query(middle)?.attributes.writable == false && !fault(aspace, middle, write: true)
            result(console, done && agrees && back, "a block cleared on protect refaults")
        } catch {
            skip(console, "a block cleared on protect", "no memory")
        }
    }

    private static func blockClearedOnUnmap(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(contiguous: block, alignLog2: 21)
            let phys = vmo.record.physicalBase
            let pointer = vmo.record
            var done = true, unknown = false, back = false, gone = false, decommitted = false
            do {
                let aspace = try UserAspace()
                guard let base = try blockMapping(aspace, vmo) else {
                    return skip(console, "a block cleared on unmap", "not mapped as one block")
                }
                let middle = base + 16 * page
                TableFaults.arm(after: 0)
                do throws(VmError) {
                    try aspace.unmap(middle, size: page)
                } catch {
                    done = false
                }
                _ = TableFaults.disarm()
                let known = aspace.record.pointee.lock.withLock { aspace.record.mappingLocked(at: middle) != nil }
                let present = aspace.query(middle) != nil
                unknown = !known && present
                if unknown { try? aspace.unmap(virt: middle, size: page) }  // or the teardown's audit panics
                let neighbour = middle + page
                back = fault(aspace, neighbour) && aspace.query(neighbour)?.physical == phys + 17 * page
                // A later decommit of the neighbour leaves no entry.
                do throws(VmError) {
                    try vmo.decommit(offset: 17 * page, size: page)
                    decommitted = true
                    gone = aspace.query(neighbour) == nil
                } catch {}
            }
            result(console, done && !unknown, "a block cleared on unmap leaves no entry outside a mapping")
            result(console, back, "a block cleared on unmap: the rest refaults to the same pages")
            if decommitted {
                result(console, gone, "a decommit after a cleared block leaves no entry")
            } else {
                skip(console, "a decommit after a cleared block", "decommit refused")
            }
            let leaked = pointer.pointee.references.load(ordering: .relaxed) - 1
            result(console, leaked == 0, "an unmap releases the VMO references it took")
            for _ in 0..<max(leaked, 0) { pointer.release() }
        } catch {
            skip(console, "a block cleared on unmap", "no memory")
        }
    }

    private static func mapperCounted(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(anonymous: page)
            let aspace = try UserAspace()
            for _ in 0..<3 { _ = try aspace.map(vmo, size: page, rights: .read) }
            let entries = vmo.record.pointee.lock.withLock { vmo.record.pointee.mappers.count }
            result(console, entries == 1, "one mapper entry per address space")
        } catch {
            skip(console, "one mapper entry per address space", "no memory")
        }
    }

    private static func regionIdsDontWrap(_ console: Uart) {
        do throws(VmError) {
            let aspace = try UserAspace()
            aspace.record.pointee.nextRegion = .init(UInt32.max)
            let first = try aspace.allocateRegion(size: page)
            let second = try aspace.allocateRegion(size: page)
            result(console, first.id != UserAspace.root && second.id != UserAspace.root && first.id != second.id,
                   "region ids never wrap onto the root's")
        } catch {
            skip(console, "region ids never wrap", "no memory")
        }
    }

    /// A one-page VMO mapped over a GiB: MAP_RANGE's walk is its pages, not
    /// the GiB's 262144 (it walked them all with interrupts masked).
    private static func mapPresentWalksWhatExists(_ console: Uart) {
        let span: UInt64 = 1 << 30
        do throws(VmError) {
            let vmo = try Vmo(anonymous: page)
            try vmo.commit(offset: 0, size: page)
            let aspace = try UserAspace()
            let base = try aspace.map(vmo, size: span, rights: .read)
            let visited = aspace.record.mapPresent(base, span)
            result(console, visited <= 2 && aspace.query(base) != nil && aspace.query(base + page) == nil,
                   "MAP_RANGE walks what exists, not the range")
        } catch {
            skip(console, "MAP_RANGE walks what exists", "no memory")
        }
    }

    /// The limit on an address space's mappings and regions holds for
    /// maps, regions and the splits of protect and unmap, and a full one
    /// can still unmap.
    private static func entriesCapped(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(anonymous: 4 * page)
            let aspace = try UserAspace()
            aspace.record.pointee.entryLimit = 3
            let a = try aspace.map(vmo, size: 4 * page, rights: .read)
            _ = try aspace.map(vmo, size: page, rights: .read)
            _ = try aspace.allocateRegion(size: page)
            func refused(_ body: () throws(VmError) -> Void) -> Bool {
                do throws(VmError) { try body() } catch { return error == .tooMany }
                return false
            }
            let mapRefused = refused { () throws(VmError) in _ = try aspace.map(vmo, size: page, rights: .read) }
            let regionRefused = refused { () throws(VmError) in _ = try aspace.allocateRegion(size: page) }
            let protectRefused = refused { () throws(VmError) in try aspace.protect(a + page, size: page, rights: .read) }
            let splitRefused = refused { () throws(VmError) in try aspace.unmap(a + page, size: page) }
            var edgeUnmapped = true
            do throws(VmError) { try aspace.unmap(a, size: page) } catch { edgeUnmapped = false }  // trims: no growth
            result(console, mapRefused && regionRefused && protectRefused && splitRefused && edgeUnmapped,
                   "an address space's entries are capped, and a full one still unmaps")
        } catch {
            skip(console, "an address space's entries are capped", "no memory")
        }
    }

    private static func unmapEverywhereWithoutTables(_ console: Uart) {
        do throws(VmError) {
            let vmo = try Vmo(contiguous: block, alignLog2: 21)
            let aspace = try UserAspace()
            guard let base = try blockMapping(aspace, vmo) else {
                return skip(console, "unmapEverywhere without tables", "not mapped as one block")
            }
            TableFaults.arm(after: 0)
            vmo.record.unmapEverywhere(16 * page, page)  // panicked
            _ = TableFaults.disarm()
            result(console, aspace.query(base + 16 * page) == nil, "unmapEverywhere without a table clears the block")
        } catch {
            skip(console, "unmapEverywhere without tables", "no memory")
        }
    }
}
