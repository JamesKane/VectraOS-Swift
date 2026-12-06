import AcpiRoot
import CHandoff
import CKernel
import Fmt
import Synchronization

/// One per CPU, heap-allocated at boot and never freed. A CPU finds its
/// own through the per-CPU register (arch_set_percpu / arch_percpu).
struct PerCpu: ~Copyable {
    /// Read by assembly at fixed offsets (stack.h): must stay first.
    var arch = croi_percpu_arch_t()
    /// Dense kernel CPU number; the boot CPU is 0.
    let number: UInt32
    /// Local APIC ID (amd64), MPIDR affinity (arm64), hart ID (rv64).
    let hardwareId: UInt64
    let stack: StackRange
    let online = Atomic<Bool>(false)
    /// What this CPU reports to the boot's SMP test (KernelTests.secondary).
    let checkedIn = Atomic<UInt32>(0)
    /// Pending IPI kinds (Ipi mailbox bits).
    let ipiPending = Atomic<UInt32>(0)
    /// This CPU's interrupt controller is set up: it can take IPIs.
    let interruptsReady = Atomic<Bool>(false)
    /// This CPU's TimerQueue (heap; other CPUs only cancel owned nodes).
    let timerQueue: UInt64
    /// Placement (filled from the PPTT by the boot CPU; coreType by itself).
    var topology = CpuTopology()
    /// This CPU's trace ring (Trace, D50): its header's address, or 0; the
    /// one ring's writer; and whether it is mid-record.
    var traceRing: UInt64 = 0
    var traceWriter: NativeRing? = nil
    /// The running thread's trace id (kept by the scheduler at each switch).
    var traceThread: UInt32 = 0
    let traceWriting = Atomic<Bool>(false)
    /// The frame of the interrupt this CPU is handling, or 0 (samplers read
    /// it; user memory isn't paged in while it is set).
    var interruptFrame: UInt64 = 0
    /// K15c: this CPU's idle-state table (an `IdleTable` on the heap), or 0.
    var idleTable: UInt64 = 0
    /// A user access that must not page memory in (futex reads under the
    /// scheduler lock): a fault goes straight to recovery.
    var noPageIn = false
    /// Generation of this CPU's live sampling timer, or 0 (Sampler).
    var samplerArmed: UInt64 = 0
    var samplerTimer: UInt32 = 0
    /// When the live sampling timer is due, and, while disarmed, the busy
    /// time left of its period (0: a whole one).
    var samplerDeadline: UInt64 = 0
    var samplerLeft: UInt64 = 0
    /// rv64: the SBI counter this CPU samples with, or ~0 (Pmu).
    var pmuSamplingCounter: UInt64 = ~0
    /// PMU overflow interrupts this CPU took (Pmu).
    var pmuOverflows: UInt64 = 0
    /// Interrupts this CPU has handled (Scheduler.dump shows it).
    var interruptCount: UInt64 = 0
    /// SpinLocks taken with `acquire` and not yet released here: a thread
    /// switch with any held is a bug (the lock stays taken in this CPU's
    /// name while its holder sleeps), caught in `switchAway`.
    var spinLocksHeld: UInt32 = 0
    /// Counters for ZX_INFO_CPU_STATS (K10f), each written only by this
    /// CPU, read racily.
    var stats = CpuStats()

    init(number: UInt32, hardwareId: UInt64, acpiUid: UInt32, stack: StackRange, timerQueue: UInt64) {
        self.number = number
        self.hardwareId = hardwareId
        self.stack = stack
        self.timerQueue = timerQueue
        topology.acpiUid = acpiUid
    }
}

/// What a CPU has been doing (ZX_INFO_CPU_STATS, K10f). Interrupts and
/// timer interrupts are counted elsewhere (`interruptCount`, the timer
/// queue), context switches by the scheduler.
struct CpuStats {
    /// Time spent waiting in the idle loop (polling or halted), and how
    /// many times a halt ended: on an idle machine, its wakeups.
    var idleTime: UInt64 = 0
    var idleWakeups: UInt64 = 0
    /// When the idle wait now under way began (0: not idling), so a read counts the wait's time so far: a CPU that
    /// sleeps through a whole sampling interval adds nothing to `idleTime` until it wakes, and read busy.
    var idleSince: UInt64 = 0
    var rescheduleIpis: UInt64 = 0
    var genericIpis: UInt64 = 0
    var timerCallbacks: UInt64 = 0
    var syscalls: UInt64 = 0
    var yields: UInt64 = 0
}

/// object_get_info(INFO resource, CROI_INFO_CPU_STATS): a record per CPU.
enum CpuStatistics {
    static func read(_ cpu: Int) -> croi_info_cpu_stats_t {
        let record = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[cpu]))!
        let stats = unsafe record.pointee.stats
        var info = croi_info_cpu_stats_t()
        info.cpu_number = UInt32(cpu)
        info.flags = Ipi.isReady(cpu) ? CROI_INFO_CPU_STATS_FLAG_ONLINE : 0
        // `idleTime` first, then `idleSince`: the CPU clears `idleSince` before it adds the wait to `idleTime`, so a
        // wait is never counted twice, only (for an instant) not at all.
        var idle = stats.idleTime
        let since = unsafe record.pointee.stats.idleSince
        if since != 0 {
            let now = Clock.now()
            if now > since { idle += now - since }
        }
        info.idle_time = Int64(bitPattern: idle)
        info.context_switches = Scheduler.switchCount(cpu)
        info.yields = stats.yields
        let timerInterrupts = Timers.inspect(cpu: cpu, id: 0).interrupts
        let ipis = stats.rescheduleIpis + stats.genericIpis
        info.timer_ints = timerInterrupts
        info.ints = unsafe record.pointee.interruptCount &- timerInterrupts &- ipis
        info.timers = stats.timerCallbacks
        info.syscalls = stats.syscalls
        info.reschedule_ipis = stats.rescheduleIpis
        info.generic_ipis = stats.genericIpis
        return info
    }

    /// The syscall: as many records as fit, returning how many.
    static func info(_ a: InlineArray<6, UInt64>, _ table: borrowing HandleTable) throws(Status) -> Int64 {
        let size = MemoryLayout<croi_info_cpu_stats_t>.size
        try Resources.check(table, UInt32(truncatingIfNeeded: a[0]), system: UInt64(CROI_RSRC_SYSTEM_INFO_BASE))
        let count = min(Int(min(a[3], 1 << 20)) / size, Smp.count)
        guard count > 0 else { throw .bufferTooSmall }
        try Syscalls.check(a[2], count * size)
        for cpu in 0..<count { try Syscalls.put(read(cpu), a[2] + UInt64(cpu * size)) }
        return Int64(count)
    }
}

/// CPU bring-up: the boot CPU's record, then every other enabled CPU in the
/// MADT, each on its own guarded KernelStack.
enum Smp {
    static var maxCpus: Int { 64 }

    /// Physmap/heap addresses of every PerCpu, indexed by CPU number.
    nonisolated(unsafe) private(set) static var records = InlineArray<64, UInt64>(repeating: 0)
    /// How many CPUs have a record. Published with a release store after
    /// the record and its slot are written, and read with acquire: another
    /// hart (a shootdown's `Ipi.otherReadyCpus`) saw the count before the
    /// slot under RVWMO, read a 0 and trapped, on the Orange Pi RV2.
    static var count: Int { published.load(ordering: .acquiring) }
    private static let published = Atomic<Int>(0)

    /// Installs CPU 0's record. `stack` is the stack it now runs on.
    static func initializeBootCpu(hardwareId: UInt64, acpiUid: UInt32, stack: StackRange) {
        let record = makeRecord(hardwareId: hardwareId, acpiUid: acpiUid, stack: stack)
        unsafe UnsafePointer<PerCpu>(bitPattern: UInt(record))!.pointee.online.store(true, ordering: .releasing)
        arch_set_percpu(record)
    }

    /// Starts every other enabled CPU the MADT lists. Returns how many the
    /// MADT describes (enabled) and how many came online.
    static func startSecondaryCpus(_ acpi: AcpiTables, bootHardwareId: UInt64, kernelDelta: UInt64)
        -> (found: Int, online: Int)
    {
        let conduit = PsciConduit(acpi)
        var found = 0
        var online = 1  // this CPU
        Madt.forEachCpu(acpi) { cpu in
            guard cpu.enabled else { return }
            found += 1
            guard cpu.hardwareId != bootHardwareId, count < maxCpus else { return }
            if start(cpu, kernelDelta: kernelDelta, conduit: conduit) {
                online += 1
            }
        }
        return (found, online)
    }

    private static func start(_ cpu: CpuDescriptor, kernelDelta: UInt64, conduit: PsciConduit) -> Bool {
        let stack: StackRange
        do throws(VmError) {
            stack = try KernelStack().keepForever()
        } catch {
            return false
        }
        let record = makeRecord(hardwareId: cpu.hardwareId, acpiUid: cpu.acpiUid, stack: stack)

        // The startup block is read by physical address with the MMU off.
        guard let raw = unsafe heap.allocate(size: Int(CROI_AP_SIZE), alignment: 64) else { return false }
        let block = unsafe raw.bindMemory(to: croi_ap_startup_t.self, capacity: 1)
        unsafe block.initialize(to: croi_ap_startup_t())
        unsafe block.pointee.stack = stack.top
        unsafe block.pointee.percpu = record
        unsafe block.pointee.delta = kernelDelta
        unsafe arch_ap_capture_mmu(block)
        let blockVirt = UInt64(UInt(bitPattern: raw))
        arch_clean_dcache(blockVirt, UInt64(CROI_AP_SIZE))
        let blockPhys = blockVirt - KernelLayout.physmapBase
        #if arch(x86_64)
        X86ApStartup.block = UInt64(UInt(bitPattern: raw))
        #endif
        let entryPhys = arch_ap_entry_address() - kernelDelta

        guard startCpu(cpu.hardwareId, entry: entryPhys, context: blockPhys, conduit: conduit) else {
            return false
        }
        let percpu = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(record))!
        for _ in 0..<50_000_000 {
            if unsafe percpu.pointee.online.load(ordering: .acquiring) {
                return true
            }
            arch_spin_pause()
        }
        return false
    }

    /// Asks firmware to start `hardwareId` at physical `entry`.
    private static func startCpu(_ hardwareId: UInt64, entry: UInt64, context: UInt64, conduit: PsciConduit) -> Bool {
        #if arch(riscv64)
        let hsm: UInt64 = 0x48_534D  // "HSM"
        return arch_sbi_call(hsm, 0, hardwareId, entry, context) == 0  // hart_start
        #elseif arch(arm64)
        guard conduit.available else { return false }
        let cpuOn: UInt64 = 0xC400_0003  // CPU_ON, SMC64 calling convention
        return arch_psci_call(cpuOn, hardwareId, entry, context, conduit.useHvc ? 1 : 0) == 0
        #elseif arch(x86_64)
        return X86ApStartup.start(apicId: hardwareId, context: context)
        #endif
    }

    private static func makeRecord(hardwareId: UInt64, acpiUid: UInt32, stack: StackRange) -> UInt64 {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<PerCpu>.size, alignment: 64) else {
            panic("smp: out of memory for a PerCpu record")
        }
        guard let queueRaw = unsafe heap.allocate(size: MemoryLayout<TimerQueue>.size, alignment: 16) else {
            panic("smp: out of memory for a timer queue")
        }
        unsafe queueRaw.bindMemory(to: TimerQueue.self, capacity: 1).initialize(to: TimerQueue())
        let record = unsafe raw.bindMemory(to: PerCpu.self, capacity: 1)
        unsafe record.initialize(to: PerCpu(number: UInt32(count), hardwareId: hardwareId, acpiUid: acpiUid,
                                            stack: stack, timerQueue: UInt64(UInt(bitPattern: queueRaw))))
        let address = UInt64(UInt(bitPattern: raw))
        records[count] = address
        published.store(count + 1, ordering: .releasing)  // one writer: the boot CPU
        return address
    }
}

/// How to reach PSCI on arm64 (FADT ARM boot architecture flags).
struct PsciConduit {
    var available = false
    var useHvc = false

    static var unavailable: PsciConduit { PsciConduit() }

    private init() {}

    init(_ acpi: AcpiTables) {
        #if arch(arm64)
        guard let fadt = acpi.table("FACP") else { return }
        acpi.withTable(fadt) { (table: RawSpan) in
            guard table.byteCount >= 131 else { return }
            let flags = table.load(fromByteOffset: 129, as: UInt16.self)
            available = flags & 1 != 0  // PSCI_COMPLIANT
            useHvc = flags & 2 != 0     // PSCI_USE_HVC
        }
        #endif
    }
}

/// A secondary CPU's first Swift code (smp.h), on its own stack with its
/// per-CPU register set. There is nothing to run yet: check in, take part
/// in the boot self-test, and idle.
@c @implementation
func kernel_ap_main(_ percpu: UInt64) -> Never {
    arch_ap_init_exceptions()
    let record = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(percpu))!
    unsafe record.pointee.online.store(true, ordering: .releasing)

    #if arch(riscv64)
    let hardwareOk = true  // S-mode can't read its own hart ID
    #else
    let hardwareOk = unsafe arch_cpu_hardware_id() == record.pointee.hardwareId
    #endif
    let identityOk = unsafe Cpu.current == record.pointee.number && hardwareOk
    unsafe record.pointee.checkedIn.store(KernelTests.secondary(identityOk: identityOk), ordering: .releasing)

    CpuTopologies.recordThisCpuCoreType()
    // The local interrupt controller first: mapping the stacks below can
    // trigger a TLB shootdown, which sends IPIs through it.
    Interrupts.initializeThisCpu()
    CpuStacks.installThisCpu()
    Timers.initializeThisCpu()
    unsafe record.pointee.interruptsReady.store(true, ordering: .releasing)
    unsafe Scheduler.becomeIdle(stack: record.pointee.stack)
}

#if arch(x86_64)
import PageTables

/// INIT-SIPI-SIPI through the local APIC. One CPU at a time: they share the
/// trampoline page and its bootstrap page tables.
enum X86ApStartup {
    /// The startup block for the CPU being started (heap, virtual).
    nonisolated(unsafe) static var block: UInt64 = 0

    static func start(apicId: UInt64, context: UInt64) -> Bool {
        let trampoline = pmm.lowTrampolinePage
        guard trampoline != 0, block != 0 else { return false }

        // Bootstrap PML4 below 4 GiB (CR3 is loaded in 32-bit mode): the
        // trampoline page 1:1 plus the kernel half, shared with the kernel's.
        guard let pml4 = pmm.allocatePage(.mmu), pml4 < 1 << 32 else { return false }
        let pml4Entries = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(pml4)))!
        let kernelRoot = unsafe UnsafeMutablePointer<croi_ap_startup_t>(bitPattern: UInt(block))!.pointee.root
        let kernelEntries = unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(kernelRoot)))!
        for i in 0..<512 {
            unsafe pml4Entries[i] = i >= 256 ? kernelEntries[i] : 0
        }
        let bootstrap = ArchAspace(rootLow: pml4, rootHigh: pml4)
        defer {
            try? bootstrap.unmap(virt: trampoline, size: KernelLayout.pageSize)
            pmm.free(pml4)
        }
        do throws(VmError) {
            try bootstrap.map(virt: trampoline, phys: trampoline, size: KernelLayout.pageSize,
                              MapAttributes(writable: true, executable: true))
        } catch {
            return false
        }

        let blockPointer = unsafe UnsafePointer<croi_ap_startup_t>(bitPattern: UInt(block))!
        unsafe arch_ap_prepare_trampoline(UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(trampoline)))!,
                                          trampoline, pml4, blockPointer)

        let vector = trampoline >> 12
        guard sendIpi(apicId, 0x4500) else { return false }                  // INIT, assert
        Clock.delay(nanoseconds: 10_000_000)                                  // 10 ms
        for _ in 0..<2 {
            guard sendIpi(apicId, 0x4600 | vector) else { return false }     // STARTUP
            Clock.delay(nanoseconds: 200_000)                                 // 200 us
        }
        // Wait here, while the bootstrap tables still exist.
        let percpu = unsafe blockPointer.pointee.percpu
        for _ in 0..<50_000_000 {
            if unsafe UnsafePointer<PerCpu>(bitPattern: UInt(percpu))!.pointee.online.load(ordering: .acquiring) {
                return true
            }
            arch_spin_pause()
        }
        return false
    }

    private static func sendIpi(_ apicId: UInt64, _ command: UInt64) -> Bool {
        LocalApic.sendCommand(apicId: apicId, command)
    }
}

#endif

/// This CPU's own stacks for faults that can't use the current one: amd64
/// IST1 (NMI, #DF, #MC) in its own TSS and GDT, arm64/rv64 the emergency
/// stack the exception entry switches to on overflow. Guarded, permanent.
enum CpuStacks {
    static func installThisCpu() {
        let stack: StackRange
        do throws(VmError) {
            stack = try KernelStack().keepForever()
        } catch {
            panic("cpu: no memory for an exception stack")
        }
        let record = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!
        unsafe record.pointee.arch.emergency_stack_top = stack.top
        // Every CPU the same way (they are alike: a mixed system would turn
        // it off for all).
        croi_user_protection = arch_user_protection_enable() != 0 ? 1 : 0
        arch_user_counter_enable()
        arch_debug_cpu_init()  // arm64: the OS lock off (K13g)
        #if arch(x86_64)
        // GDT (8 entries) and TSS (104 bytes plus the I/O bitmap and its
        // terminating byte: IoPorts), never freed.
        guard let gdt = unsafe heap.allocate(size: 64, alignment: 16),
              let tss = unsafe heap.allocate(size: 104 + 8192 + 1, alignment: 16)
        else { panic("cpu: no memory for GDT/TSS") }
        unsafe arch_install_cpu_descriptors(gdt, tss, stack.top)
        unsafe record.pointee.arch.tss = UInt64(UInt(bitPattern: tss))
        arch_syscall_init()
        #endif
    }

    /// The stack installed for this CPU (0 before `installThisCpu`).
    static var thisCpu: UInt64 {
        unsafe UnsafePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!.pointee.arch.emergency_stack_top
    }
}

/// CPU placement from the PPTT, plus each CPU's own core type.
enum CpuTopologies {
    /// Fills every record's placement. False if there is no PPTT.
    static func placeAll(_ acpi: AcpiTables) -> Bool {
        var placed = false
        for i in 0..<Smp.count {
            let record = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(Smp.records[i]))!
            if unsafe Pptt.place(&record.pointee.topology, acpi) { placed = true }
        }
        return placed
    }

    /// Runs on each CPU (it must read its own ID registers).
    static func recordThisCpuCoreType() {
        let record = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!
        unsafe record.pointee.topology.coreType = arch_cpu_core_type()
    }

    /// How many distinct values `key` takes across all CPUs.
    static func distinct(_ key: (CpuTopology) -> UInt32) -> Int {
        var count = 0
        for i in 0..<Smp.count {
            let value = key(topology(i))
            var seen = false
            for j in 0..<i where key(topology(j)) == value { seen = true }
            if !seen { count += 1 }
        }
        return count
    }

    static func topology(_ cpu: Int) -> CpuTopology {
        unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[cpu]))!.pointee.topology
    }
}
