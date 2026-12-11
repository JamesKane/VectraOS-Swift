// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The review of the VMO and page management (Vm/Vmo.swift and its
/// neighbours, docs/review.md): one check per finding a deterministic
/// sequence reaches. Each reports on its own; any failure panics once all
/// have run.
///
/// - snapshot chains: a program chains AT_LEAST_ON_WRITE children without
///   limit (each holds its parent). Freeing the chain (`release`) and a
///   first touch reading through it (`commit` -> `withContent`) recurse
///   once per link, measured here on a painted stack: the free 4 links
///   against 24, a first touch 4 against 400 (it stays under the
///   measure's 512-byte floor for 24).
/// - past a SNAPSHOT_MODIFIED child's limit: `commit` asks the pager VMO
///   for the page without the child's `parentLimit`, so a page that reads
///   as zero waits for a pager that will never be asked (the fault path
///   retries, then NO_MEMORY).
/// - ZERO on a snapshot child: every page of the range is committed and
///   zeroed, though a page the parent doesn't have already reads as zero
///   (64 pages committed for nothing here; over a huge child, a loop of
///   2^50 commits with no kill check).
///
/// `croi.test=vmo-review` runs the checks above alone. Checks that bring
/// the kernel down run only when named alone, each in its own boot (`croi.test=` one of these; `all` doesn't run them):
/// - `vmo-review-chain`: a chain of 2,000 children freed: the release
///   recursion overflows the kernel stack.
/// - `vmo-review-offset`: a RESIZABLE child made at offset 2^63 and grown,
///   touched at 2^63: `parentOffset + offset` overflows in `commit`.
/// - `vmo-review-charge`: a contiguous VMO of nearly 2^64 bytes charged to
///   an account that holds a page: `charged + bytes` overflows in
///   `MemoryAccountPointer.charge` (vmo_create_contiguous's size isn't
///   bounded first).
/// On arm64 the overflows don't stop at their check: the kernel skips every
/// BRK at EL1 (Exceptions.swift), so the boot falls through the `brk #1`
/// into the code after it and dies on an unrelated panic ("pager: no
/// memory for page states", "spinlock: recursive acquire").
enum VmoReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        chainStack(console)
        pastModifiedLimit(console)
        zeroOnChild(console)
        guard failures == 0 else { panic("vmo review: checks failed") }
        console.write("  review: the VMO findings all fixed\n")
    }

    /// The checks that trap, each only when named alone.
    static func runTraps(_ console: Uart) {
        if !SelfTests.kernel, named("vmo-review") { run(console) }  // this test's checks alone
        if named("vmo-review-chain") { deepChain(console) }
        if named("vmo-review-offset") { highOffset(console) }
        if named("vmo-review-charge") { hugeCharge(console) }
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

    // MARK: Snapshot chains

    /// A chain of `links` VMOs, the root's first page committed (holding
    /// `mark`), each the AT_LEAST_ON_WRITE child of the one before. Only
    /// the leaf is referenced from outside: it is returned.
    private static func chain(_ links: Int, mark: UInt64) -> VmoPointer {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let root = try Vmo(anonymous: page)
            root.writeWord(at: 0, mark)
            var leaf = root.keep()
            for _ in 1..<links {
                let child = try Vmo(childOf: leaf, offset: 0, size: page).keep()
                leaf.release()  // the child holds it
                leaf = child
            }
            return leaf
        } catch {
            panic("vmo review: no memory for a chain")
        }
    }

    /// The stack `body` touched below this frame (bytes), the stack's top
    /// and this frame, with the stack below painted first (as
    /// IpcStateSelfTest measures a chain of endpoints).
    @inline(never)
    private static func measured(_ body: () -> Void) -> (depth: Int, top: UInt64, here: UInt64) {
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
        return (Int(here - at), base + size, here)
    }

    @inline(never)
    private static func commitOpaque(_ vmo: VmoPointer) -> UInt64? { vmo.commit(at: 0) }

    @inline(never)
    private static func releaseOpaque(_ vmo: VmoPointer) { vmo.release() }

    /// Stack for one first touch through a chain, and for its free.
    private static func chainDepths(_ links: Int) -> (touch: Int, free: Int, read: Bool, top: UInt64, here: UInt64) {
        let mark: UInt64 = 0xC0DE_0000 + UInt64(links)
        let leaf = chain(links, mark: mark)
        var phys: UInt64? = nil
        let touch = measured { phys = commitOpaque(leaf) }
        let read = phys.map { unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap($0)))!.pointee } == mark
        let free = measured { releaseOpaque(leaf) }
        return (touch.depth, free.depth, read, free.top, free.here)
    }

    private static func chainStack(_ console: Uart) {
        let short = 4, long = 24
        let liveBefore = Vmos.live.load(ordering: .relaxed)
        var touch = (short: 0, long: 0), free = (short: 0, long: 0)
        var read = true
        var top: UInt64 = 0, here: UInt64 = 0
        for pass in 0..<3 {  // the least of three: an interrupt only deepens one
            let a = chainDepths(short), b = chainDepths(long)
            read = read && a.read && b.read
            if pass == 0 || a.touch < touch.short { touch.short = a.touch }
            if pass == 0 || a.free < free.short { free.short = a.free }
            if pass == 0 || b.free < free.long { free.long = b.free }
            top = a.top
            here = a.here
        }
        let freePerLink = max(0, free.long - free.short) / (long - short)
        console.write("  review: chain stack: first touch ")
        console.write(decimal: UInt64(touch.short))
        console.write(" bytes for 4 links; free ")
        console.write(decimal: UInt64(free.short))
        console.write(", ")
        console.write(decimal: UInt64(free.long))
        console.write(" (")
        console.write(decimal: UInt64(freePerLink))
        console.write(" a link); the test runs ")
        console.write(decimal: top - here)
        console.write(" bytes deep of ")
        console.write(decimal: KernelStack.size)
        if freePerLink > 0 {
            console.write("; the free overflows from about ")
            console.write(decimal: (KernelStack.size - (top - here)) / UInt64(freePerLink))
            console.write(" links")
        }
        console.write("\n")
        result(console, read, "chain: the leaf's first touch reads the root's page")
        result(console, Vmos.live.load(ordering: .relaxed) == liveBefore, "chain: freed whole")
        let deep = touchDeep(400, console)
        result(console, deep <= touch.short + 64, "chain: a first touch takes no more stack for 400 links than 4")
        result(console, free.long <= free.short + 64, "chain: a free takes no more stack for 24 links than 4")
    }

    /// A first touch through `links` links; the stack it took. The chain is
    /// freed in steps of 32 links (an extra reference held every 32), so
    /// its free stays inside the stack today.
    private static func touchDeep(_ links: Int, _ console: Uart) -> Int {
        let page = KernelLayout.pageSize
        var stops = UniqueArray<UInt64>()
        var leaf: VmoPointer
        do throws(VmError) {
            let root = try Vmo(anonymous: page)
            root.writeWord(at: 0, 0xDEE9)
            leaf = root.keep()
            for i in 1..<links {
                let child = try Vmo(childOf: leaf, offset: 0, size: page).keep()
                if i % 32 == 0 { stops.append(leaf.address) } else { leaf.release() }
                leaf = child
            }
        } catch {
            panic("vmo review: no memory for a deep chain")
        }
        var best = Int.max
        for _ in 0..<3 {
            var phys: UInt64? = nil
            let m = measured { phys = commitOpaque(leaf) }
            if m.depth < best { best = m.depth }
            if phys == nil { best = Int.max }
            // Undo the touch so the next one walks the chain again.
            let touched = leaf
            let taken = touched.pointee.lock.withLock { () -> UInt64 in
                let taken = touched.pointee.pages.clear(0)
                if taken != 0 { touched.pointee.committedPages -= 1 }
                return taken
            }
            if taken != 0 { pmm.free(taken) }
        }
        releaseOpaque(leaf)
        while let stop = stops.popLast() { releaseOpaque(VmoPointer(address: stop)) }
        console.write("  review: chain stack: first touch through ")
        console.write(decimal: UInt64(links))
        console.write(" links: ")
        console.write(decimal: UInt64(best))
        console.write(" bytes\n")
        return best
    }

    /// ZERO over 64 pages of a snapshot child whose parent has none: they
    /// all read as zero already, and nothing should be committed.
    private static func zeroOnChild(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let parent = try Vmo(anonymous: 64 * page)
            let child = try Vmo(childOf: parent.record, offset: 0, size: 64 * page)
            try child.zero(offset: 0, size: 64 * page)
            let committed = child.committedPages
            console.write("  review: ZERO on a child over 64 absent pages committed ")
            console.write(decimal: committed)
            console.write("\n")
            result(console, committed == 0, "ZERO on a snapshot child commits no page that reads as zero")
        } catch {
            panic("vmo review: zero on a child")
        }
    }

    /// 2,000 links freed (traps today: the free recurses per link).
    private static func deepChain(_ console: Uart) {
        console.write("  review: freeing a chain of 2000 VMOs\n")
        releaseOpaque(chain(2000, mark: 1))
        console.write("  review: pass chain of 2000 freed\n")
    }

    // MARK: Past a SNAPSHOT_MODIFIED child's limit

    /// P, a pager VMO of two pages its pager never supplied; C, an
    /// AT_LEAST_ON_WRITE child of P's first page; M, a SNAPSHOT_MODIFIED
    /// child of C, two pages: it reads through to P only below C's end
    /// (its `parentLimit`, one page), and its second page reads as zero.
    /// `pagerGap` says so; `commit` asks P regardless and fails.
    private static func pastModifiedLimit(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(Status) {
            let table = HandleTable.forTest()
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let pager = try table.get(handle)
            let port = try Ports.create()
            defer { port.release() }
            let object = try Pagers.createVmo(pager.object, port: port, key: 1, size: 2 * page, vmoSize: 2 * page,
                                              trapDirty: false)
            let p = VmoPointer(object: object)
            do throws(VmError) {
                let c = try Vmo.snapshot(of: p, .atLeastOnWrite, offset: 0, size: page)
                let m = try Vmo.snapshot(of: c.record, .modified, offset: 0, size: 2 * page)
                let limit = m.record.pointee.parentLimit
                let gap = m.record.pagerGap(at: page) != nil
                let committed = m.record.commit(at: page) != nil
                console.write("  review: modified child: limit ")
                console.write(decimal: limit)
                console.write(gap ? ", a pager gap past it" : ", no pager gap past it")
                console.write(committed ? ", committed\n" : ", commit failed\n")
                result(console, !gap && committed, "past a SNAPSHOT_MODIFIED child's limit: the page commits as zero")
                _ = consume m
                _ = consume c
            } catch {
                panic("vmo review: snapshots")
            }
            object.release()
            try? table.close(handle)
        } catch {
            panic("vmo review: no pager")
        }
    }

    // MARK: Traps

    /// A RESIZABLE child at offset 2^63 (vmo_create_child checks only that
    /// offset + size doesn't overflow), grown to the largest size, touched
    /// at 2^63: its parent's offset is 2^63 + 2^63.
    private static func highOffset(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(VmError) {
            let root = try Vmo(anonymous: page)
            let child = try Vmo.snapshot(of: root.record, .atLeastOnWrite, offset: 1 << 63, size: page)
            child.record.pointee.resizable = true  // vmo_create_child's RESIZABLE
            try child.resize(Vmos.maxSize)
            console.write("  review: touching a resizable child at 2^63 + 2^63\n")
            _ = child.record.commit(at: 1 << 63)
            console.write("  review: pass a child at a high offset touched\n")
        } catch {
            panic("vmo review: high offset setup")
        }
    }

    /// vmo_create_contiguous(size 2^64 - 4096) charged to an account that
    /// holds a page.
    private static func hugeCharge(_ console: Uart) {
        let page = KernelLayout.pageSize
        let account = MemoryAccount.forTest(limit: 1 << 20, pressurePercent: 0)
        guard account.record.charge(page) else { panic("vmo review: charge") }
        console.write("  review: charging nearly 2^64 bytes to an account holding a page\n")
        let refused = (try? Vmo(contiguous: 0xFFFF_FFFF_FFFF_F000, account: account.record)) == nil
        account.record.uncharge(page)
        console.write(refused ? "  review: pass a huge contiguous charge refused\n"
                              : "  review: FAIL a huge contiguous charge taken\n")
    }
}
