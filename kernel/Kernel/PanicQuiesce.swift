import _Volatile
import CHandoff
import CKernel
import Fmt
import PageTables
import Quiesce

/// The panic quiesce list (D196): the writes that stop each device, which
/// devmgr registers ahead of time through system_powerctl(QUIESCE_SET) and a
/// panic with `croi.panic=warmboot` replays before it jumps into the next
/// kernel, needing nothing from user space (a panic has none).
///
/// A registration is checked here, in ordinary context: every address must
/// lie in an MMIO resource the caller holds (its handle is in the call), which
/// is all the kernel needs to know to write there. The page of each register
/// is mapped then (device memory, shared with the driver that owns the
/// device), so that the replay maps nothing and allocates nothing. The format,
/// the checks and the replay are lib/quiesce's, which the host tests run.
///
/// Lock order: `lock` -> aspace -> heap -> pmm. The replay takes none.
///
/// `lock` is a Mutex, not a SpinLock: registering maps pages, which takes the
/// kernel aspace's vmLock, whose holder may wait for TLB shootdown
/// acknowledgements from every CPU. A CPU spinning for vmLock with interrupts
/// masked (inside a SpinLock) never acknowledges, and the two wait for each
/// other for good (found on brimstone under host load: devmgr's
/// registration against another CPU's unmap; D196).
enum PanicQuiesce {
    private static let lock = Mutex()
    /// The list's memory (physical pages from the PMM, taken at the first
    /// registration), or 0.
    nonisolated(unsafe) private static var storage: UInt64 = 0
    nonisolated(unsafe) static var registrations: UInt64 = 0
    nonisolated(unsafe) static var refusals: UInt64 = 0

    /// What the library needs of this machine. `resource` is the caller's,
    /// held for the call; the replay's has none.
    struct World: QuiesceWorld {
        let resource: ObjectPointer?

        func grants(_ address: UInt64, _ size: UInt64) -> Bool {
            guard let resource else { return false }
            do throws(Status) {
                try Resources.validate(resource, kind: UInt32(CROI_RSRC_KIND_MMIO), base: address, size: size)
                return true
            } catch {
                return false
            }
        }

        mutating func map(page: UInt64) -> UInt? {
            // Never waited for with interrupts masked: vmLock's holder may be waiting for this CPU to
            // acknowledge a shootdown (see `PanicQuiesce`).
            guard arch_interrupts_enabled() else { panic("panic quiesce: mapping a register page with interrupts masked") }
            do throws(VmError) {
                // The driver that owns the device maps it too: shared.
                let virtual = try kernelAspace.mapPhysical(page, size: KernelLayout.pageSize,
                                                           .device, shared: true)
                return UInt(virtual)
            } catch {
                return nil
            }
        }

        mutating func unmap(_ virtual: UInt) { try? kernelAspace.free(UInt64(virtual)) }

        func load(_ virtual: UInt, width: Int) -> UInt64 {
            switch width {
            case 1: return UInt64(unsafe VolatileMappedRegister<UInt8>(unsafeBitPattern: virtual).load())
            case 2: return UInt64(unsafe VolatileMappedRegister<UInt16>(unsafeBitPattern: virtual).load())
            case 4: return UInt64(unsafe VolatileMappedRegister<UInt32>(unsafeBitPattern: virtual).load())
            default: return unsafe VolatileMappedRegister<UInt64>(unsafeBitPattern: virtual).load()
            }
        }

        func store(_ virtual: UInt, width: Int, _ value: UInt64) {
            switch width {
            case 1: unsafe VolatileMappedRegister<UInt8>(unsafeBitPattern: virtual).store(UInt8(truncatingIfNeeded: value))
            case 2: unsafe VolatileMappedRegister<UInt16>(unsafeBitPattern: virtual).store(UInt16(truncatingIfNeeded: value))
            case 4: unsafe VolatileMappedRegister<UInt32>(unsafeBitPattern: virtual).store(UInt32(truncatingIfNeeded: value))
            default: unsafe VolatileMappedRegister<UInt64>(unsafeBitPattern: virtual).store(value)
            }
        }

        func now() -> UInt64 { Clock.now() }
        func barrier() { arch_device_write_barrier() }
    }

    /// system_powerctl(QUIESCE_SET): `a[2]` is a `croi_quiesce_set_t`.
    static func call(_ a: InlineArray<6, UInt64>, _ table: borrowing HandleTable) throws(Status) {
        var arg = croi_quiesce_set_t()
        try Syscalls.get(&arg, a[2])
        guard arg.reserved == 0, arg.count <= UInt32(QuiesceLimits.opsPerSet) else { throw .invalidArgs }
        var wire = InlineArray<8, croi_quiesce_op_t>(repeating: croi_quiesce_op_t())
        try Syscalls.get(&wire, arg.ops, length: UInt64(arg.count) * UInt64(MemoryLayout<croi_quiesce_op_t>.size))
        var ops = InlineArray<8, QuiesceOp>(repeating: QuiesceOp())
        for i in 0..<Int(arg.count) {
            let w = wire[i]
            ops[i] = QuiesceOp(kind: w.kind, width: w.width, reserved: w.reserved, timeoutMicros: w.timeout_us,
                               address: w.address, mask: w.mask, value: w.value)
        }
        if arg.count > 0 {
            // The reference keeps the resource alive for the call.
            let held = try table.get(arg.resource, type: .resource)
            try apply(arg.key, ops, Int(arg.count), resource: held.object)
            _ = consume held
        } else {
            try apply(arg.key, ops, 0, resource: nil)
        }
    }

    private static func apply(_ key: UInt32, _ ops: InlineArray<8, QuiesceOp>, _ count: Int, resource: ObjectPointer?) throws(Status) {
        var world = World(resource: resource)
        let failure = lock.withLock { () -> QuiesceError? in
            if storage == 0 {
                let pages = (UInt64(QuiesceList.bytes) + KernelLayout.pageSize - 1) / KernelLayout.pageSize
                guard let phys = pmm.allocateContiguous(pages) else { return .noMapping }
                unsafe WarmBoot.physmap(phys).initializeMemory(as: UInt8.self, repeating: 0, count: Int(pages * KernelLayout.pageSize))
                storage = phys
            }
            var list = unsafe QuiesceList(storage: WarmBoot.physmap(storage))
            do throws(QuiesceError) {
                try list.set(key: key, ops: ops.span.extracting(0..<count), world: &world)
                return nil
            } catch {
                return error
            }
        }
        if let failure {
            refusals += 1
            switch failure {
            case .badOp, .badAccess, .badValue, .tooManyOps: throw .invalidArgs
            case .notGranted: throw .accessDenied
            case .full, .pollBudget: throw .noResources
            case .noMapping: throw .noMemory
            }
        }
        registrations += 1
    }

    /// The panic's replay, before the jump (the other CPUs stopped): every set's
    /// writes and polls. Says what it did on the console. A fault in it is a
    /// second panic, which resets.
    static func replay() {
        let console = panicConsole
        guard storage != 0 else {
            console?.write("croi kernel: panic quiesce: no list registered\n")
            return
        }
        let list = unsafe QuiesceList(storage: WarmBoot.physmap(storage))
        let started = Clock.now()
        let report = list.replay(world: World(resource: nil))
        console?.write("croi kernel: panic quiesce: ")
        console?.write(decimal: UInt64(report.sets))
        console?.write(" sets, ")
        console?.write(decimal: UInt64(report.writes))
        console?.write(" writes, ")
        console?.write(decimal: UInt64(report.polls))
        console?.write(" polls, ")
        console?.write(decimal: UInt64(report.timedOut))
        console?.write(" timed out, ")
        console?.write(decimal: (Clock.now() - started) / 1000)
        console?.write(" us\n")
    }
}
