// The lifetime logic of a BTI and its PMTs (D166), generic over a world.
// Swift, with no imports: the kernel compiles this file into its own
// module (kernel/CMakeLists.txt) with its objects as the world
// (Dma.swift), and the host's DmaLife target compiles the same file for
// DmaLifeCheckTests, whose world is a model the checker (lib/check)
// explores every interleaving of.
//
// A PMT holds its VMO and, while live or unpinned, its BTI (`holdsBti`).
// A handle closed on a live PMT moves it to its BTI's quarantine list,
// which then holds it instead. Every change to a PMT's state, `holdsBti`
// or `next`, and to a BTI's `livePins`, `quarantined` and list, happens
// under the BTI's lock; a reference is dropped after the lock is.
//
// The hardware can fail to drop its translations (an invalidation that
// doesn't complete). Pages a device may still reach are never given back:
// a PMT whose unmap fails stays pinned, so closing its handle quarantines
// it, and a BTI whose device can't be blocked leaves its PMTs pinned for
// good.
//
// A BTI with a domain lets go of its device before its last reference
// (D169: a supply's or a PMT's may keep it long after its driver): once it
// has no handle, no live pin and no pin or unpin under way (`idle`), the
// device is blocked, its quarantine given back and its IOMMU let go
// (`detachIfIdle`), checked after each of those ends. An unpin counts
// itself under way across its unmap, which uses the domain.

/// A PMT's state: pinned and held by its handle, unpinned, or pinned and
/// held by its BTI's quarantine list.
public enum DmaPmtState: Equatable {
    case live, unpinned, quarantined
}

/// What the logic touches: objects named by handles (addresses in the
/// kernel), their fields, their references, and the pages behind a PMT.
/// The world's functions are the kernel's own operations, one for one.
public protocol DmaWorld {
    associatedtype Handle: Equatable

    /// Runs `body` with the BTI's lock held.
    static func withBtiLock<R>(_ bti: Handle, _ body: () -> R) -> R

    /// The BTI a PMT was made over (never changes).
    static func bti(of pmt: Handle) -> Handle
    /// Whether the BTI has an IOMMU domain: it loses it only when its
    /// device is blocked (`blockDevice`), and is then never pinned again.
    static func hasDomain(_ bti: Handle) -> Bool
    /// An unpin under way (+1 or -1), between its BTI's two locks. The
    /// BTI's lock held.
    static func addUnpinning(_ bti: Handle, _ delta: Int)
    /// No handle to the BTI, no live pin, and no pin or unpin under way.
    /// The BTI's lock held.
    static func idle(_ bti: Handle) -> Bool
    /// Its detach has begun: pins, leases and properties are refused. The
    /// BTI's lock held.
    static func detaching(_ bti: Handle) -> Bool
    static func setDetaching(_ bti: Handle)

    static func state(_ pmt: Handle) -> DmaPmtState
    static func setState(_ pmt: Handle, _ state: DmaPmtState)
    static func holdsBti(_ pmt: Handle) -> Bool
    static func setHoldsBti(_ pmt: Handle, _ holds: Bool)
    static func next(_ pmt: Handle) -> Handle?
    static func setNext(_ pmt: Handle, _ next: Handle?)

    static func quarantineHead(_ bti: Handle) -> Handle?
    static func setQuarantineHead(_ bti: Handle, _ head: Handle?)
    static func quarantined(_ bti: Handle) -> UInt64
    static func setQuarantined(_ bti: Handle, _ count: UInt64)
    /// livePins += 1 or -= 1.
    static func addLivePin(_ bti: Handle)
    static func removeLivePin(_ bti: Handle)
    /// livePins += 1 again, for an unpin that failed.
    static func restoreLivePin(_ bti: Handle)

    static func retain(_ object: Handle)
    /// Drops a reference; the last destroys the object, which calls
    /// `DmaLife.destroyPmt` or `destroyBti`.
    static func release(_ object: Handle)
    /// Gives the object's memory back (its count reached zero).
    static func freePmt(_ pmt: Handle)
    static func freeBti(_ bti: Handle)

    /// The device loses the PMT's pages: its I/O range unmapped, IOTLB
    /// invalidated (nothing when it has none). False if the invalidation
    /// didn't complete: the device may still reach them, and the range
    /// stays the PMT's, to be tried again.
    static func unmapIo(_ pmt: Handle) -> Bool
    /// The VMO range unpinned and the PMT's reference to the VMO dropped.
    static func dropPages(_ pmt: Handle)
    /// The BTI's device is blocked: nothing can reach its pages any more,
    /// and the BTI has no domain from now on. False if the hardware didn't
    /// confirm it; the domain and its tables are then kept.
    static func blockDevice(_ bti: Handle) -> Bool
    /// Drops the BTI's reference to its IOMMU.
    static func releaseIommu(_ bti: Handle)
    /// The BTI went with `count` quarantined PMTs that nobody can release
    /// now: their pages stay pinned for good.
    static func orphaned(_ bti: Handle, count: UInt64)

    /// Broken variants for the check (D166): the world says which one it
    /// runs. The kernel's are false and compile away.
    static var dropsBtiAtUnpin: Bool { get }
    static var quarantineTakesNoReference: Bool { get }
    static var ignoresFailedInvalidation: Bool { get }
    static var detachIgnoresUnpins: Bool { get }
}

extension DmaWorld {
    public static var dropsBtiAtUnpin: Bool { false }
    public static var quarantineTakesNoReference: Bool { false }
    public static var ignoresFailedInvalidation: Bool { false }
    public static var detachIgnoresUnpins: Bool { false }
    public static func restoreLivePin(_ bti: Handle) { addLivePin(bti) }
}

public enum DmaLife<W: DmaWorld> {
    /// The last step of bti_pin: the PMT's references (`make` takes the
    /// VMO's and allocates, nil when it can't) and the BTI's count.
    public static func pinned(_ bti: W.Handle, make: () -> W.Handle?) -> W.Handle? {
        W.retain(bti)
        guard let pmt = make() else {
            W.release(bti)
            return nil
        }
        W.withBtiLock(bti) { W.addLivePin(bti) }
        return pmt
    }

    /// pmt_unpin: false if the PMT wasn't live. Its handle is closed
    /// after (`handleClosed`, which the caller of a PMT with no handle
    /// calls itself); the PMT keeps its BTI until it is destroyed
    /// (`holdsBti`). If the unmap fails the PMT is live again, pages
    /// pinned, and that close quarantines it.
    public static func unpin(_ pmt: W.Handle) -> Bool {
        let bti = W.bti(of: pmt)
        let was = W.withBtiLock(bti) { () -> Bool in
            guard W.state(pmt) == .live else { return false }
            W.setState(pmt, .unpinned)
            W.removeLivePin(bti)
            if !W.detachIgnoresUnpins { W.addUnpinning(bti, 1) }
            if W.dropsBtiAtUnpin { W.setHoldsBti(pmt, false) }
            return true
        }
        guard was else { return false }
        let released = releasePages(pmt, domained: W.hasDomain(bti))
        W.withBtiLock(bti) {
            if !released {
                W.setState(pmt, .live)
                W.restoreLivePin(bti)
            }
            if !W.detachIgnoresUnpins { W.addUnpinning(bti, -1) }
        }
        detachIfIdle(bti)  // the PMT still holds it (but in the 7c variant)
        if W.dropsBtiAtUnpin { W.release(bti) }
        return true
    }

    /// A PMT's handle was closed: if it is still pinned, the BTI takes it
    /// into quarantine (the device may still be using the pages).
    public static func handleClosed(_ pmt: W.Handle) {
        let bti = W.bti(of: pmt)
        let quarantined = W.withBtiLock(bti) { () -> Bool in
            guard W.state(pmt) == .live else { return false }
            append(pmt, to: bti)
            W.removeLivePin(bti)
            W.setHoldsBti(pmt, false)  // the BTI now holds the PMT
            if !W.quarantineTakesNoReference { W.retain(pmt) }  // the list's
            return true
        }
        guard quarantined else { return }
        detachIfIdle(bti)  // before the PMT's reference goes
        W.release(bti)  // the PMT's own: the BTI now holds it
    }

    /// The BTI may be done with its device: its last handle closed, or the
    /// last pin or unpin under way ended. If it is idle and has a domain,
    /// the device is blocked now, its quarantined pages given back and its
    /// IOMMU let go, as `destroyBti` would; a block that isn't confirmed
    /// leaves them for `destroyBti` to orphan. Once. The caller holds a
    /// reference.
    public static func detachIfIdle(_ bti: W.Handle) {
        let claimed = W.withBtiLock(bti) { () -> Bool in
            guard W.hasDomain(bti), !W.detaching(bti), W.idle(bti) else { return false }
            W.setDetaching(bti)
            return true
        }
        guard claimed, W.blockDevice(bti) || W.ignoresFailedInvalidation else { return }
        var list = W.withBtiLock(bti) { () -> W.Handle? in
            let head = W.quarantineHead(bti)
            W.setQuarantineHead(bti, nil)
            W.setQuarantined(bti, 0)
            return head
        }
        while let pmt = list {
            list = W.next(pmt)
            W.setState(pmt, .unpinned)
            _ = releasePages(pmt, domained: false)  // true: nothing to unmap
            W.release(pmt)  // the list's
        }
        W.releaseIommu(bti)
    }

    /// Puts `pmt` on the BTI's quarantine list. The BTI's lock held.
    private static func append(_ pmt: W.Handle, to bti: W.Handle) {
        W.setState(pmt, .quarantined)
        W.setNext(pmt, W.quarantineHead(bti))
        W.setQuarantineHead(bti, pmt)
        W.setQuarantined(bti, W.quarantined(bti) + 1)
    }

    /// bti_release_quarantine: unpins and frees every quarantined PMT. One
    /// whose unmap fails goes back, with the list's reference.
    public static func releaseQuarantine(_ bti: W.Handle) {
        var list = W.withBtiLock(bti) { () -> W.Handle? in
            let head = W.quarantineHead(bti)
            W.setQuarantineHead(bti, nil)
            W.setQuarantined(bti, 0)
            return head
        }
        while let pmt = list {
            list = W.next(pmt)
            W.setState(pmt, .unpinned)
            if releasePages(pmt, domained: W.hasDomain(bti)) {
                W.release(pmt)  // the list's
            } else {
                W.withBtiLock(bti) { append(pmt, to: bti) }
            }
        }
    }

    /// The PMT's last reference is gone. Live PMTs are quarantined when
    /// their handle closes, so only unpinned ones get here (false if not).
    public static func destroyPmt(_ pmt: W.Handle) -> Bool {
        guard W.state(pmt) == .unpinned else { return false }
        let bti = W.holdsBti(pmt) ? W.bti(of: pmt) : nil
        W.freePmt(pmt)
        if let bti { W.release(bti) }  // may destroy the BTI (and detach its domain)
        return true
    }

    /// The BTI's last reference is gone. With a domain the device is
    /// blocked first, so quarantined pages are safe to give back; without
    /// one, or if the block isn't confirmed, they stay pinned for good
    /// (Zircon's orphaned BTI).
    public static func destroyBti(_ bti: W.Handle) {
        // A detach that blocked the device left no domain; one whose block
        // failed left it, not to be blocked again: its PMTs are orphaned.
        if W.hasDomain(bti), !W.detaching(bti), W.blockDevice(bti) || W.ignoresFailedInvalidation {
            var list = W.quarantineHead(bti)
            while let pmt = list {
                list = W.next(pmt)
                W.setState(pmt, .unpinned)
                _ = releasePages(pmt, domained: false)  // true: nothing to unmap
                W.release(pmt)
            }
            W.releaseIommu(bti)
            W.freeBti(bti)
            return
        }
        let count = W.quarantined(bti)
        if count > 0 { W.orphaned(bti, count: count) }
        W.freeBti(bti)
    }

    /// Unpins the VMO range and drops the PMT's reference to the VMO. On
    /// an IOMMU the device loses the pages first; `domained` false when
    /// there is none or it is gone (the device blocked). False, with the
    /// pages still pinned, if the device may still reach them.
    static func releasePages(_ pmt: W.Handle, domained: Bool) -> Bool {
        if domained, !W.unmapIo(pmt), !W.ignoresFailedInvalidation { return false }
        W.dropPages(pmt)
        return true
    }
}
