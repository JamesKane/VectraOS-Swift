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
/// - execute on device memory: a mapping with execute over device memory
///   gets a page that never executes (arm64, rv64), and an execute fault
///   there is reported resolved, so the thread faults forever.
/// - mapView refused after the old view went: a view the insert refuses
///   (a shared read-only VMO asked writable) is refused only after
///   removeMappings took the old view out.
/// - protect's key: protect over mappings with different JIT keys gives
///   every page the last mapping's key (amd64 PKU only).
/// - protect out of memory: protect sets a mapping's rights before
///   ArchAspace.protect, which can fail splitting a large page, leaving the
///   page writable under rights that say read only.
/// - unmap out of memory: removeMappings drops the mapping and its VMO's
///   mapper before ArchAspace.unmap, which can fail the same way, leaving
///   the page mapped with nothing that knows it, and the VMO reference the
///   removal took never released.
enum AspaceReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        executeOnDevice(console)
        refusedViewKeepsOld(console)
        protectKeys(console)
        largePageOutOfMemory(console)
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

    // MARK: Checks

    private static func executeOnDevice(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let vmo = try Vmo(contiguous: page, cache: .device)
            let aspace = try UserAspace()
            let at = try aspace.map(vmo, size: page, rights: .read | .execute)
            Scheduler.setAspace(aspace.record)
            var resolved = true
            do throws(Status) {
                try UserAspaces.handleFault(at: at, write: false, execute: true)
            } catch {
                resolved = false
            }
            Scheduler.setAspace(nil)
            let executable = aspace.query(at)?.attributes.executable ?? false
            // Resolved must mean the access now succeeds.
            result(console, !resolved || executable, "execute fault on device memory reported resolved")
        } catch {
            skip(console, "execute fault on device memory", "no memory")
        }
    }

    private static func refusedViewKeepsOld(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let old = try Vmo(anonymous: page)
            let shared = try Vmo(anonymous: page)
            let aspace = try UserAspace()
            let reservation = try aspace.allocateRegion(size: 4 * page, reservation: true)
            try aspace.mapView(old, size: page, at: reservation.base, in: reservation.id, rights: .read | .write)
            shared.record.pointee.sharedReadOnly = true
            var refused = false
            do throws(VmError) {
                try aspace.mapView(shared, size: page, at: reservation.base, in: reservation.id, rights: .read | .write)
            } catch {
                refused = true
            }
            shared.record.pointee.sharedReadOnly = false
            let kept = aspace.mappingCount == 1
            result(console, refused && kept, "a refused view leaves the old one")
        } catch {
            skip(console, "a refused view leaves the old one", "no memory")
        }
    }

    private static func protectKeys(_ console: Uart) {
        guard Jit.mechanism == .protectionKeys else {
            return skip(console, "protect keeps each mapping's key", "no protection keys")
        }
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let low = try Vmo(contiguous: page)
            let high = try Vmo(contiguous: page)
            let aspace = try UserAspace()
            let jit = try aspace.allocateRegion(size: 2 * page, reservation: true, jit: true)
            guard jit.jitKey != 0 else { return skip(console, "protect keeps each mapping's key", "no key left") }
            // An unkeyed RX view, then a keyed RWX one above it.
            try aspace.mapView(low, size: page, at: jit.base, in: jit.id, rights: .read | .execute)
            try aspace.mapView(high, size: page, at: jit.base + page, in: jit.id, rights: .read | .write | .execute)
            try aspace.protect(jit.base, size: 2 * page, rights: .read | .write)
            let key = aspace.query(jit.base)?.attributes.protectionKey ?? 0xFF
            result(console, key == 0, "protect keeps each mapping's key")
        } catch {
            skip(console, "protect keeps each mapping's key", "no memory")
        }
    }

    // MARK: Out of memory mid-change

    /// Takes every free page, chained through their first words. Returns
    /// the chain.
    private static func drainPmm() -> UInt64 {
        var chain: UInt64 = 0
        while let phys = pmm.allocatePage() {
            unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(phys)))!.pointee = chain
            chain = phys
        }
        return chain
    }

    private static func refill(_ chain: UInt64) {
        var at = chain
        while at != 0 {
            let next = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(at)))!.pointee
            pmm.free(at)
            at = next
        }
    }

    private static func largePageOutOfMemory(_ console: Uart) {
        let page = KernelLayout.pageSize
        let block: UInt64 = 2 << 20
        do throws(VmError) {
            let vmo = try Vmo(contiguous: block, alignLog2: 21)
            let pointer = vmo.record
            var leaked = 0
            do {
                let aspace = try UserAspace()
                let region = try aspace.allocateRegion(size: block, alignment: block)
                let base = try aspace.map(vmo, size: block, at: region.base, in: region.id, rights: .read | .write)
                guard aspace.query(base)?.pageSize == block else {
                    return skip(console, "large page out of memory", "not mapped as one block")
                }
                let middle = base + 16 * page
                // Room for the splits' pieces, so the heap needs no page.
                aspace.record.pointee.mappings.reserveCapacity(16)

                // protect: the rights change, the entry doesn't.
                var chain = drainPmm()
                var failed = false
                do throws(VmError) {
                    try aspace.protect(middle, size: page, rights: .read)
                } catch {
                    failed = true
                }
                refill(chain)
                if failed {
                    let rights = aspace.record.pointee.lock.withLock { aspace.record.mappingLocked(at: middle)?.rights }
                    let writable = aspace.query(middle)?.attributes.writable ?? false
                    result(console, !(rights == .read && writable), "a failed protect leaves rights and entries agreeing")
                } else {
                    skip(console, "a failed protect", "the split didn't fail")
                }

                // unmap: the mapping goes, the entry stays.
                chain = drainPmm()
                failed = false
                do throws(VmError) {
                    try aspace.unmap(middle, size: page)
                } catch {
                    failed = true
                }
                refill(chain)
                if failed {
                    let known = aspace.record.pointee.lock.withLock { aspace.record.mappingLocked(at: middle) != nil }
                    let present = aspace.query(middle) != nil
                    result(console, known || !present, "a failed unmap leaves no entry outside a mapping")
                    // The orphan entry goes by hand, or the teardown's audit panics on it.
                    if !known, present { try? aspace.unmap(virt: middle, size: page) }
                } else {
                    skip(console, "a failed unmap", "the split didn't fail")
                }
            }
            // The aspace is gone: only the handle's reference should be left.
            leaked = pointer.pointee.references.load(ordering: .relaxed) - 1
            result(console, leaked == 0, "a failed unmap releases the VMO references it took")
            for _ in 0..<max(leaked, 0) { pointer.release() }  // so the pool gets its pages back
        } catch {
            skip(console, "large page out of memory", "no memory")
        }
    }
}
