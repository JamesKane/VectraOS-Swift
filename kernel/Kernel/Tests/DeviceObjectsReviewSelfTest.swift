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
/// - bti offset mid-pin (forced by hand): bti_set_properties moved the bus
///   offset past an in-flight pin's page, whose device address then
///   underflowed.
/// - pager freed under vmoGone (forced by hand): its pager read, then freed
///   and its address given to another object, before the retain.
/// - supply waits for a VMO's pins, a kernel handler on a number with
///   handlers, the reach on the device address.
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
        supplyWaitsForPins(console)
        kernelNumberWithHandlers(console)
        reachOnDeviceAddress(console)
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
        object.header.handleCount.wrappingAdd(1, ordering: .relaxed)  // the driver's handle
        let bound = (try? Supplies.bind(supply, object)) != nil
        object.handleGone()  // the driver's last handle closed (Objects.lastHandleClosed)
        object.release()  // and its reference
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

    /// Row 1, the window forced by hand: a pin's first step (counted in
    /// flight, the properties read), then another thread's
    /// bti_set_properties moving the bus offset above the pin's page:
    /// refused while the pin is in flight, so its PMT's device address
    /// can't underflow. Then the guard itself: an offset past a PMT's page
    /// gives no address, never a trap.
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
                guard (try? Dma.beginPin(bti)) != nil else { panic("device objects review: begin pin") }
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
                Dma.endPin(bti)
                guard let pmt = made else { panic("device objects review: memory") }
                result(console, !accepted && Dma.address(pmt, at: 0) == phys,
                       "bti offset mid-pin: refused while the pin is in flight")
                // The guard: the offset forced past the page by hand.
                let saved = BtiPointer(object: bti).pointee.properties
                BtiPointer(object: bti).pointee.properties.bus_offset = phys + page
                result(console, Dma.address(pmt, at: 0) == nil, "bti offset past a PMT's page: no address, no trap")
                BtiPointer(object: bti).pointee.properties = saved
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
    /// pager, now retained under the source's lock, then the pager's last
    /// handle closing. The pager can't be freed while vmoGone holds it, so
    /// a new pager can't be given its address.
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
            let held = Pagers.retainedPager(source)
            try? table.close(handle)  // the pager's last handle: freed only when vmoGone lets go
            let reused = try Pagers.create()
            result(console, held != nil && reused.address != held?.address,
                   "pager freed under vmoGone: held, its address names no other object")
            reused.release()
            held?.release()  // Pagers.destroy now
            object.release()
        } catch {
            panic("device objects review: no pager")
        }
    }

    /// Row 8: a supply's end waits for a bound VMO's pins (a peer device's
    /// DMA into the window), as for its mappings: with one left, its end
    /// takes the forced path.
    private static func supplyWaitsForPins(_ console: Uart) {
        let page = KernelLayout.pageSize
        let base = devicePage
        guard !PhysicalMap.overlapsDenied(base, page) else {
            return skip(console, "supply waits for a VMO's pins", "no device page")
        }
        guard let iommu = Objects.allocate(IommuObject()) else { panic("device objects review: memory") }
        defer { iommu.release() }
        do throws(Status) {
            let bti = try Dma.createBti(iommu, id: 0x7E58)
            do throws(VmError) {
                let vmo = try Vmo(physical: base, size: page, cache: .device)
                let object = wrapped(vmo)
                guard let pmt = try? Dma.pin(bti, vmo: VmoPointer(object: object), offset: 0, size: page, writable: false) else {
                    panic("device objects review: pin a window")
                }
                let supply = newSupply(base)
                let before = Supplies.forcedEnds.load(ordering: .relaxed)
                let bound = (try? Supplies.bind(supply, object)) != nil
                let ended = (try? Supplies.end(supply, deadline: 0)) != nil
                let forced = Supplies.forcedEnds.load(ordering: .relaxed) == before + 1
                result(console, bound && ended && forced, "supply waits for a VMO's pins")
                try? Dma.unpin(pmt)
                Dma.handleClosed(pmt)
                pmt.release()
                supply.release()
                object.release()
            } catch {
                panic("device objects review: physical VMO")
            }
            bti.release()
        } catch {
            panic("device objects review: pin a window")
        }
    }

    /// Row 9: the kernel can't take a number an interrupt object has.
    private static func kernelNumberWithHandlers(_ console: Uart) {
        guard let object = freeInterrupt(mode: UInt32(CROI_INTERRUPT_MODE_LEVEL_HIGH)) else {
            return skip(console, "kernel handler on a number with handlers", "no free level number")
        }
        let number = InterruptPointer(object: object).pointee.number
        let noop: DeviceIrqs.KernelHandler = { _ in }
        let taken = DeviceIrqs.setKernelHandler(number, level: true, noop, 0)
        result(console, !taken, "kernel handler on a number with handlers: refused")
        object.release()
    }

    /// Row 16: the address width bounds the device address (physical less
    /// the bus offset), not the physical one: D182's Sky1 HDA window.
    private static func reachOnDeviceAddress(_ console: Uart) {
        var p = croi_bti_properties_t()
        p.address_bits = 32
        p.window_base = 0x9000_0000
        p.window_size = 0x8000_0000
        p.bus_offset = 0x9000_0000
        let (base, end) = Dma.window(p)
        result(console, base == 0x9000_0000 && end == 0x1_1000_0000, "reach on the device address")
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
