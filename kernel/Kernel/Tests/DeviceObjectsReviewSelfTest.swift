import CKernel
import Fmt
import PageTables
import Synchronization

/// The review of the memory and device objects (wave 1, docs/review.md):
/// one check per finding that a deterministic sequence reaches. Each check
/// records its result and says it; the test panics once at the end if any
/// failed, so the first finding doesn't hide the rest.
///
/// - revoked level fire: a level interrupt whose supply is ending (revoked,
///   not yet cleared) drops a fire without holding its line masked, so an
///   asserted line fires again at every end of interrupt until the clear.
/// - bound interrupt outlives its handles: the supply's reference keeps the
///   object registered on its number after its last handle went, so a
///   driver started again can't take the number.
/// - pager supply past the size: Pagers.supply doesn't check the VMO's size
///   under its lock, so a shrink between the syscall's range check and the
///   insert leaves pages past the end (the call is made here as it would be
///   after that shrink).
/// - msi_create over a revoked VMO: the kernel maps and programs a register
///   window whose supply ended.
enum DeviceObjectsReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        revokedLevelFire(console)
        boundInterruptOutlivesHandles(console)
        pagerSupplyPastSize(console)
        msiCreateOverRevokedVmo(console)
        btiOffsetMidPin(console)
        pagerFreedUnderVmoGone(console)
        guard failures == 0 else { panic("device objects review: checks failed") }
        console.write("  review: device objects' findings all fixed\n")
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

    /// A device interrupt object on a number nobody has, in `mode`.
    private static func freeInterrupt(mode: UInt32) -> ObjectPointer? {
        var number = DeviceIrqs.limit
        var tries = 0
        while number > 32, tries < 64 {
            number -= 1
            guard DeviceIrqs.isValid(number) else { continue }
            tries += 1
            if let object = try? InterruptObjects.create(number: number, options: mode) { return object }
        }
        return nil
    }

    // MARK: Checks

    private static func revokedLevelFire(_ console: Uart) {
        guard let object = freeInterrupt(mode: UInt32(CROI_INTERRUPT_MODE_LEVEL_HIGH)) else {
            return skip(console, "revoked level fire", "no free level number")
        }
        let interrupt = InterruptPointer(object: object)
        InterruptObjects.revoke(object)  // a supply it is bound to began its clear
        InterruptObjects.fire(object, at: 1)
        let held = object.header.lock.withLock { interrupt.pointee.held }
        result(console, held, "revoked level fire: the line is held masked")
        object.release()
    }

    private static func boundInterruptOutlivesHandles(_ console: Uart) {
        let mode = UInt32(CROI_INTERRUPT_MODE_EDGE_HIGH)
        guard let object = freeInterrupt(mode: mode), let base = ramPage() else {
            return skip(console, "bound interrupt outlives its handles", "no free edge number or page")
        }
        let number = InterruptPointer(object: object).pointee.number
        let supply = newSupply(base)
        let bound = (try? Supplies.bind(supply, object)) != nil
        object.release()  // the driver's last handle and reference
        let again = try? InterruptObjects.create(number: number, options: mode)
        result(console, bound && again != nil, "bound interrupt outlives its handles: its number free again")
        again?.release()
        supply.release()
        pmm.free(base)
    }

    private static func pagerSupplyPastSize(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(Status) {
            let table = HandleTable.forTest()  // the pager needs a handle
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let pager = try table.get(handle)
            let port = try Ports.create()
            defer { port.release() }
            let object = try Pagers.createVmo(pager.object, port: port, key: 1, size: 4 * page, vmoSize: 4 * page,
                                              trapDirty: false, resizable: true)
            let vmo = VmoPointer(object: object)
            // The shrink, after the syscall checked [2, 3) pages against 4.
            do throws(VmError) {
                try Vmo.withBorrowed(vmo) { (v: borrowing Vmo) throws(VmError) in try v.resize(page) }
            } catch {
                panic("device objects review: resize")
            }
            guard let fresh = pmm.allocatePage(.vmo) else { panic("device objects review: memory") }
            var pages = UniqueArray<UInt64>()
            pages.append(fresh)
            try? Pagers.supply(vmo, offset: 2 * page, pages: pages)
            let (committed, present) = vmo.pointee.lock.withLock {
                (vmo.pointee.committedPages, vmo.pointee.pages.lookup(2) != 0)
            }
            result(console, committed == 0 && !present, "pager supply past the size: nothing inserted")
            object.release()
            try? table.close(handle)
        } catch {
            panic("device objects review: no pager")
        }
    }

    private static func msiCreateOverRevokedVmo(_ console: Uart) {
        guard let allocation = try? Msis.allocate(count: 1) else {
            return skip(console, "msi_create over a revoked VMO", "no MSIs on this machine")
        }
        let base = devicePage
        let page = KernelLayout.pageSize
        guard !PhysicalMap.overlapsDenied(base, page) else {
            allocation.release()
            return skip(console, "msi_create over a revoked VMO", "no device page")
        }
        do throws(VmError) {
            // A device page stands for the window; the entry is put past its
            // registers (0x800: reserved, reads 0, writes ignored on QEMU),
            // since today the kernel writes it.
            let vmo = try Vmo(physical: base, size: page, cache: .device)
            let object = wrapped(vmo)
            let supply = newSupply(base)
            let bound = (try? Supplies.bind(supply, object)) != nil
            let ended = (try? Supplies.end(supply, deadline: 0)) != nil
            var status: Status? = nil
            do throws(Status) {
                let made = try MsiInterrupts.create(allocation, options: UInt32(CROI_MSI_MODE_MSI_X), id: 0,
                                                    vmo: VmoPointer(object: object), offset: 0x800)
                made.release()
            } catch {
                status = error
            }
            console.write("  review: msi_create over a revoked VMO returned ")
            if let status {
                console.write("status -")
                console.write(decimal: UInt64(-Int64(status.rawValue)))
            } else {
                console.write("OK")
            }
            console.write(bound ? " (bound" : " (not bound")
            console.write(ended ? ", ended)\n" : ", not ended)\n")
            result(console, bound && ended && status == .badState, "msi_create over a revoked VMO: BAD_STATE")
            supply.release()
            object.release()
        } catch {
            panic("device objects review: physical VMO")
        }
        allocation.release()
    }

    /// Row 1, the window forced by hand: Dma.pin's first half (the VMO
    /// pinned, its page checked against the window it read), then another
    /// thread's bti_set_properties moving the bus offset above the page
    /// (accepted: livePins is still 0), then the second half (the PMT).
    /// Dma.address would then compute phys - bus_offset and trap; it isn't
    /// called, so the boot goes on.
    private static func btiOffsetMidPin(_ console: Uart) {
        let page = KernelLayout.pageSize
        guard let iommu = Objects.allocate(IommuObject()) else { panic("device objects review: memory") }
        defer { iommu.release() }
        do throws(Status) {
            let bti = try Dma.createBti(iommu, id: 0x7E57)
            do throws(VmError) {
                let vmo = try Vmo(anonymous: page)
                let object = wrapped(vmo)
                let record = VmoPointer(object: object)
                try Vmo.withBorrowed(record) { (v: borrowing Vmo) throws(VmError) in try v.pin(offset: 0, size: page) }
                guard let phys = record.lookup(at: 0) else { panic("device objects review: no page") }
                var wanted = Dma.properties(bti)
                wanted.window_base = phys + page
                wanted.window_size = page
                wanted.bus_offset = phys + page
                let accepted = (try? Dma.setProperties(bti, wanted)) != nil
                let made = DmaLife<KernelDmaWorld>.pinned(bti) { () -> ObjectPointer? in
                    record.retain()
                    return Objects.allocate(PmtObject(bti: bti, vmo: record, offset: 0, size: page))
                }
                guard let pmt = made else { panic("device objects review: memory") }
                let offset = Dma.properties(bti).bus_offset
                console.write(accepted ? "  review: bti_set_properties mid-pin accepted, bus_offset > phys: "
                                       : "  review: bti_set_properties mid-pin refused: ")
                console.write(phys < offset ? "yes\n" : "no\n")
                result(console, !(accepted && phys < offset), "bti offset mid-pin: the PMT's address can't underflow")
                Dma.abandon(pmt)
                pmt.release()
                object.release()
            } catch {
                panic("device objects review: pin")
            }
            bti.release()
        } catch {
            panic("device objects review: bti")
        }
    }

    /// Row 2, the window forced by hand: vmoGone's read of the source's
    /// pager (under the source lock), then the pager's last handle and
    /// reference going (Pagers.destroy frees it), then a new pager made.
    /// If the heap gives it the same address, vmoGone's tryRetain succeeds
    /// on an object that isn't its pager.
    private static func pagerFreedUnderVmoGone(_ console: Uart) {
        let page = KernelLayout.pageSize
        do throws(Status) {
            let table = HandleTable.forTest()
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let port = try Ports.create()
            defer { port.release() }
            let object: ObjectPointer
            do {
                let pager = try table.get(handle)
                object = try Pagers.createVmo(pager.object, port: port, key: 1, size: page, vmoSize: page,
                                              trapDirty: false)
            }
            guard let source = VmoPointer(object: object).pointee.pager else { panic("device objects review: source") }
            let stale = source.pointee.lock.withLock { source.pointee.pager }
            try? table.close(handle)  // Pagers.destroy: the pager freed
            let after = source.pointee.lock.withLock { source.pointee.pager }
            let reused = try Pagers.create()
            let same = reused.address == stale
            let retained = same && ObjectPointer(address: stale).tryRetain()
            if retained { reused.release() }
            console.write(same ? "  review: freed pager's address reused by a new object, tryRetain "
                               : "  review: freed pager's address not reused here, tryRetain ")
            console.write(retained ? "succeeded" : "not tried")
            console.write(after == 0 ? "; source.pager now 0\n" : "; source.pager still set\n")
            result(console, !same, "pager freed under vmoGone: the stale address names no other object")
            reused.release()
            object.release()
        } catch {
            panic("device objects review: no pager")
        }
    }

    /// A physical range no RAM covers (SupplySelfTest's).
    private static var devicePage: UInt64 {
        #if arch(x86_64)
        return 0xFED0_0000
        #elseif arch(arm64)
        return 0x0900_0000
        #else
        return 0x1000_0000
        #endif
    }

    // MARK: Helpers

    private static func ramPage() -> UInt64? {
        guard let phys = pmm.allocatePage(.alloc) else { return nil }
        arch_zero_page(KernelLayout.physmap(phys))
        return phys
    }

    /// A supply over the page at `base`, from a resource made directly.
    private static func newSupply(_ base: UInt64) -> ObjectPointer {
        guard let resource = Objects.allocate(ResourceObject(kind: UInt32(CROI_RSRC_KIND_MMIO), base: base,
                                                             size: KernelLayout.pageSize, flags: 0)) else {
            panic("device objects review: memory")
        }
        defer { resource.release() }
        do throws(Status) {
            return try Supplies.create(resource: resource)
        } catch {
            panic("device objects review: supply")
        }
    }

    private static func wrapped(_ vmo: borrowing Vmo) -> ObjectPointer {
        do throws(Status) {
            return try VmoObject.wrap(vmo.record)
        } catch {
            panic("device objects review: wrap")
        }
    }
}
