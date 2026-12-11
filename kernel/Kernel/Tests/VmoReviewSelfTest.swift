// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The review of the VMO and page management (Vm/Vmo.swift and its
/// neighbours, docs/review.md): one check per finding a deterministic
/// sequence reaches, each forcing the window it is about. Each reports on
/// its own; any failure panics once all have run.
///
/// - chains: a VMO is at most `Vmos.maxDepth` below its root, so freeing a
///   chain (`release`, once per link) has a bounded stack; the link past
///   it is refused (OUT_OF_RANGE); a first touch through it (`withContent`,
///   a loop) takes as much stack as through 4 links.
/// - offsets: a child's parent limit is clamped to its parent's end, isn't
///   raised by a resize, and a child at offset 2^63 grown to the largest
///   size and touched at 2^63 commits zeros (`parentOffset + offset`
///   overflowed, a trap).
/// - a contiguous VMO of nearly 2^64 bytes charged to an account holding a
///   page is refused (`charged + bytes` overflowed, a trap).
/// - past a SNAPSHOT_MODIFIED child's limit, a page commits as zero (it
///   waited for a pager that is never asked).
/// - a pager page evicted between commit's look and its copy is waited
///   for, not copied in as zeros.
/// - a VMO's object found for ZERO_CHILDREN is held from under the VMO's
///   lock: its handle closing meanwhile doesn't free it (another object at
///   its address had its signal set).
/// - ZERO on a child whose pages can't be committed fails with NO_MEMORY
///   (it went on to the range's end and returned OK).
enum VmoReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        chainDepth(console)
        parentLimits(console)
        hugeCharge(console)
        pastModifiedLimit(console)
        evictWindow(console)
        signalWindow(console)
        zeroWithoutRoom(console)
        guard failures == 0 else { panic("vmo review: checks failed") }
        console.write("  review: the VMO findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=vmo-review`.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("vmo-review") { run(console) }
    }

    private static func named(_ name: StaticString) -> Bool {
        let wanted = unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount)
        return BootOptions.listed(in: "croi.test=") { item in
            guard item.count == wanted.count else { return false }
            for i in 0..<item.count where item[i] != wanted[i] { return false }
            return true
        }
    }

    private static func result(_ console: Uart, _ ok: Bool, _ name: StaticString) {
        console.write(ok ? "  review: pass " : "  review: FAIL ")
        console.write(name)
        console.write("\n")
        if !ok { failures += 1 }
    }

    private static func word(_ phys: UInt64?) -> UInt64? {
        guard let phys else { return nil }
        return unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(phys)))!.pointee
    }

    // MARK: Chains

    /// A chain of `links` VMOs, the root's first page holding `mark`, each
    /// the AT_LEAST_ON_WRITE child of the one before; only the leaf is
    /// held from outside. nil if a link was refused (the rest freed).
    private static func chain(_ links: Int, mark: UInt64) -> VmoPointer? {
        let page = KernelLayout.pageSize
        var leaf: VmoPointer
        do throws(VmError) {
            let root = try Vmo(anonymous: page)
            root.writeWord(at: 0, mark)
            leaf = root.keep()
        } catch {
            panic("vmo review: no memory for a chain")
        }
        for _ in 1..<links {
            do throws(VmError) {
                let child = try Vmo(childOf: leaf, offset: 0, size: page).keep()
                leaf.release()  // the child holds it
                leaf = child
            } catch {
                releaseOpaque(leaf)
                return nil
            }
        }
        return leaf
    }

    /// The stack `body` touched below this frame (bytes), with the stack
    /// below painted first (as IpcStateSelfTest measures a chain of
    /// endpoints).
    @inline(never)
    private static func measured(_ body: () -> Void) -> Int {
        var marker: UInt64 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt64(UInt(bitPattern: $0)) }
        let size = KernelStack.size
        let base = here & ~(2 * size - 1)
        let pattern: UInt64 = 0x5A5A_C3C3_5A5A_C3C3
        let from = base + 64, to = here - 512
        var at = from
        while at < to {
            unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!.pointee = pattern
            at += 8
        }
        body()
        at = from
        while at < to, unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!.pointee == pattern { at += 8 }
        _ = marker
        return Int(here - at)
    }

    @inline(never)
    private static func commitOpaque(_ vmo: VmoPointer) -> UInt64? { vmo.commit(at: 0) }

    @inline(never)
    private static func releaseOpaque(_ vmo: VmoPointer) { vmo.release() }

    /// The first touch's stack through `links` links, the least of three
    /// (an interrupt only deepens one), and whether it read the root's mark.
    private static func touchDepth(_ leaf: VmoPointer, mark: UInt64) -> (depth: Int, read: Bool) {
        var best = Int.max
        var read = true
        for _ in 0..<3 {
            var phys: UInt64? = nil
            let depth = measured { phys = commitOpaque(leaf) }
            best = min(best, depth)
            read = read && word(phys) == mark
            // Undone, so the next touch walks the chain again.
            let taken = leaf.pointee.lock.withLock { () -> UInt64 in
                let taken = leaf.pointee.pages.clear(0)
                if taken != 0 { leaf.pointee.committedPages -= 1 }
                return taken
            }
            if taken != 0 { pmm.free(taken) }
        }
        return (best, read)
    }

    private static func chainDepth(_ console: Uart) {
        let deepest = Vmos.maxDepth + 1  // the root and maxDepth below it
        let liveBefore = Vmos.live.load(ordering: .relaxed)
        // One past the cap is refused, and nothing of it is left.
        let past = chain(deepest + 1, mark: 1)
        result(console, past == nil, "chain: a link past the depth cap refused")
        if let past { releaseOpaque(past) }
        result(console, Vmos.live.load(ordering: .relaxed) == liveBefore, "chain: a refused chain freed whole")
        guard let short = chain(4, mark: 0xC0DE_0004), let long = chain(deepest, mark: 0xC0DE_0021) else {
            result(console, false, "chain: a chain as deep as the cap made")
            return
        }
        let a = touchDepth(short, mark: 0xC0DE_0004), b = touchDepth(long, mark: 0xC0DE_0021)
        let free = measured { releaseOpaque(long) }
        releaseOpaque(short)
        console.write("  review: chain stack: first touch ")
        console.write(decimal: UInt64(a.depth))
        console.write(" bytes through 4 links, ")
        console.write(decimal: UInt64(b.depth))
        console.write(" through ")
        console.write(decimal: UInt64(deepest))
        console.write("; freeing ")
        console.write(decimal: UInt64(deepest))
        console.write(" links ")
        console.write(decimal: UInt64(free))
        console.write(" bytes of ")
        console.write(decimal: KernelStack.size)
        console.write("\n")
        result(console, a.read && b.read, "chain: the leaf's first touch reads the root's page")
        result(console, b.depth <= a.depth + 64, "chain: a first touch through the deepest chain takes no more stack than 4 links")
        result(console, UInt64(free) <= KernelStack.size / 4, "chain: freeing the deepest chain takes under a quarter of the stack")
        result(console, Vmos.live.load(ordering: .relaxed) == liveBefore, "chain: freed whole")
    }

    // MARK: Parent limits and offsets

    private static func parentLimits(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let parent = try Vmo(anonymous: page)
            parent.writeWord(at: 0, 0x11AA)
            // Four pages over a one-page parent: it reads through the first.
            let child = try Vmo.snapshot(of: parent.record, .atLeastOnWrite, offset: 0, size: 4 * page)
            result(console, child.record.pointee.parentLimit == page, "limit: a child's parent limit stops at its parent's end")
            // Shrunk to nothing and grown again, it reads through nowhere.
            child.record.pointee.resizable = true  // vmo_create_child's RESIZABLE
            try child.resize(0)
            try child.resize(page)
            let read = word(child.record.commit(at: 0))
            result(console, read == 0, "limit: a resize doesn't raise a child's parent limit")
            // At 2^63, grown to the largest size, touched at 2^63.
            let high = try Vmo.snapshot(of: parent.record, .atLeastOnWrite, offset: 1 << 63, size: page)
            high.record.pointee.resizable = true
            try high.resize(Vmos.maxSize)
            let touched = word(high.record.commit(at: 1 << 63))
            result(console, touched == 0, "limit: a child at offset 2^63 touched at 2^63 commits zeros")
        } catch {
            panic("vmo review: parent limits")
        }
    }

    /// vmo_create_contiguous(size 2^64 - 4096) charged to an account that
    /// holds a page.
    private static func hugeCharge(_ console: Uart) {
        let page = KernelLayout.pageSize
        let account = MemoryAccount.forTest(limit: 1 << 20, pressurePercent: 0)
        guard account.record.charge(page) else { panic("vmo review: charge") }
        let refused = (try? Vmo(contiguous: 0xFFFF_FFFF_FFFF_F000, account: account.record)) == nil
        let full = account.record.isFull(0xFFFF_FFFF_FFFF_F000)
        let charged = account.charged
        account.record.uncharge(page)
        result(console, refused && full && charged == page, "account: a charge of nearly 2^64 bytes refused")
    }

    // MARK: Pager children

    /// A pager VMO of `pages` pages its pager never supplied.
    private static func withPagerVmo(_ pages: UInt64, _ body: (VmoPointer) -> Void) {
        let page = KernelLayout.pageSize
        do throws(Status) {
            let table = HandleTable.forTest()
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let pager = try table.get(handle)
            let port = try Ports.create()
            defer { port.release() }
            let object = try Pagers.createVmo(pager.object, port: port, key: 1, size: pages * page,
                                              vmoSize: pages * page, trapDirty: false)
            body(VmoPointer(object: object))
            object.release()
            try? table.close(handle)
        } catch {
            panic("vmo review: no pager")
        }
    }

    /// P, a pager VMO of two pages; C, an AT_LEAST_ON_WRITE child of P's
    /// first page; M, a SNAPSHOT_MODIFIED child of C, two pages: it reads
    /// through to P only below C's end (its `parentLimit`, one page), and
    /// its second page commits as zero.
    private static func pastModifiedLimit(_ console: Uart) {
        let page = KernelLayout.pageSize
        withPagerVmo(2) { p in
            do throws(VmError) {
                let c = try Vmo.snapshot(of: p, .atLeastOnWrite, offset: 0, size: page)
                let m = try Vmo.snapshot(of: c.record, .modified, offset: 0, size: 2 * page)
                let gap = m.record.pagerGap(at: page) != nil
                let committed = m.record.commit(at: page) != nil
                result(console, !gap && committed, "pager: past a SNAPSHOT_MODIFIED child's limit, the page commits as zero")
                _ = consume m
                _ = consume c
            } catch {
                panic("vmo review: snapshots")
            }
        }
    }

    private static func supply(_ p: VmoPointer, _ mark: UInt64) {
        guard let data = pmm.allocatePage(.vmo) else { panic("vmo review: no page") }
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(data)))!.pointee = mark
        p.pointee.lock.withLock {
            _ = p.pointee.pages.set(0, data)
            p.pointee.committedPages += 1
        }
    }

    /// The pager page evicted after a look found it: the child's commit,
    /// past any look (`readsFromPager` off), still sees the page owed and
    /// commits nothing; supplied again, it copies the file's page.
    private static func evictWindow(_ console: Uart) {
        let page = KernelLayout.pageSize
        let mark: UInt64 = 0xF11E_DA7A
        withPagerVmo(1) { p in
            supply(p, mark)
            do throws(VmError) {
                let c = try Vmo.snapshot(of: p, .atLeastOnWrite, offset: 0, size: page)
                // Eviction takes the clean page (Reclaim.evict(from:)'s steps).
                let taken = p.pointee.lock.withLock { () -> UInt64 in
                    let taken = p.pointee.pages.clear(0)
                    if taken != 0 { p.pointee.committedPages -= 1 }
                    return taken
                }
                if taken != 0 { pmm.free(taken) }
                c.record.pointee.readsFromPager = false
                let forced = c.record.commit(at: 0)
                c.record.pointee.readsFromPager = true
                supply(p, mark)
                let after = word(c.record.commit(at: 0))
                result(console, forced == nil && after == mark, "pager: a page evicted under a child's commit is waited for, not zeroed")
                _ = consume c
            } catch {
                panic("vmo review: snapshot")
            }
        }
    }

    // MARK: ZERO_CHILDREN

    /// The last child goes (`childGoneObject`), then the parent's handle
    /// closes before the signal is set: the object found is still the one
    /// set, alive, and another VMO's object made meanwhile isn't at its
    /// address.
    private static func signalWindow(_ console: Uart) {
        let page = KernelLayout.pageSize
        let bit = UInt32(CROI_VMO_ZERO_CHILDREN)
        do throws(VmError) {
            let p = try Vmo(anonymous: page).keep()
            let x: ObjectPointer
            do throws(Status) { x = try VmoObject.wrap(p) } catch { panic("vmo review: wrap") }
            let child = try Vmo(childOf: p, offset: 0, size: page)
            let held = p.childGoneObject()  // the child's last reference going
            x.release()                     // meanwhile, the handle closes
            // Held, it isn't destroyed yet (a destroy clears `object`).
            let alive = p.pointee.lock.withLock { p.pointee.object } == x.address
            let q = try Vmo(anonymous: page).keep()
            let y: ObjectPointer
            do throws(Status) { y = try VmoObject.wrap(q) } catch { panic("vmo review: wrap") }
            let qChild = try Vmo(childOf: q, offset: 0, size: page)
            let reused = held.map { $0.address == y.address } ?? false
            p.signalChildren(held)  // sets it on `held`, then frees it
            let yClear = y.signals & bit == 0
            result(console, held != nil && alive && !reused && yClear,
                   "ZERO_CHILDREN: the object found under the VMO's lock stays alive until signalled")
            p.pointee.lock.withLock { p.pointee.children += 1 }  // the child's own release counts it down
            _ = consume child
            _ = consume qChild
            y.release()
            q.release()
            p.release()
        } catch {
            panic("vmo review: no memory")
        }
    }

    // MARK: ZERO

    /// ZERO over 64 pages of a child whose account holds 4: NO_MEMORY, with
    /// no more than the account's pages committed.
    private static func zeroWithoutRoom(_ console: Uart) {
        let page = KernelLayout.pageSize
        let account = MemoryAccount.forTest(limit: 4 * page, pressurePercent: 0)
        do throws(VmError) {
            let parent = try Vmo(anonymous: 64 * page)
            let child = try Vmo(childOf: parent.record, offset: 0, size: 64 * page, account: account.record)
            var failed = false
            do throws(VmError) {
                try child.zero(offset: 0, size: 64 * page)
            } catch {
                failed = error == .outOfMemory
            }
            result(console, failed && child.committedPages <= 4, "ZERO: a child that can't commit its pages gets NO_MEMORY")
        } catch {
            panic("vmo review: zero on a child")
        }
    }
}
