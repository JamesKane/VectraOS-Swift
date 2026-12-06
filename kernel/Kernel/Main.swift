import AcpiRoot
import CHandoff
import CKernel
import Fmt
import PageTables
import Synchronization

private var archName: StaticString {
    #if arch(x86_64)
    "amd64"
    #elseif arch(arm64)
    "arm64"
    #elseif arch(riscv64)
    "rv64"
    #else
    #error("unsupported architecture")
    #endif
}

/// First Swift code in the kernel. Declared in kernel.h; called from the
/// arch start code on the boot stack, still on the loader's page tables.
@c @implementation
func kernel_main(_ handoffAddress: UInt64) -> Never {
    Clock.markEntry()  // monotonic time counts from here
    // The boot page tables identity map RAM, so the handoff is readable at
    // its physical address. Nothing to report to if it's bad: just stop.
    guard handoffAddress != 0 else { arch_halt() }
    let handoff = unsafe UnsafePointer<croi_handoff_t>(bitPattern: UInt(handoffAddress))!.pointee
    guard handoff.magic == CROI_HANDOFF_MAGIC else { arch_halt() }  // nothing in it can be trusted
    guard handoff.version == CROI_HANDOFF_VERSION, handoff.size == UInt32(MemoryLayout<croi_handoff_t>.size),
          handoff.kernel_virt == kernel_image_start()
    else {
        // The magic matched, so the UART description (unchanged since v1) is
        // probably usable: say why before stopping.
        let console = unsafe Uart(handoff.uart)
        console.write("croi kernel: handoff mismatch: version ")
        console.write(decimal: UInt64(handoff.version))
        console.write(" (want ")
        console.write(decimal: UInt64(CROI_HANDOFF_VERSION))
        console.write("), size ")
        console.write(decimal: UInt64(handoff.size))
        console.write(" (want ")
        console.write(decimal: UInt64(MemoryLayout<croi_handoff_t>.size))
        console.write("), image ")
        console.write(hex: handoff.kernel_virt)
        console.write("\n")
        arch_halt()
    }

    bootHandoff = handoff
    var console = unsafe Uart(handoff.uart)
    panicConsole = console
    guard Random.selfTest() else { panic("random: ChaCha20 known answer wrong") }
    Random.seed(&bootHandoff, console)
    // The loader's copy too (review fix: only ours was cleared, and the
    // handoff page goes back to the PMM at endHandoff). Identity mapped.
    unsafe UnsafeMutablePointer<croi_handoff_t>(bitPattern: UInt(handoffAddress))!.pointee.entropy = (0, 0, 0, 0)
    arch_init_exceptions()
    console.write("croi kernel (")
    console.write(archName)
    console.write(")\n")
    console.write("  image:  ")
    console.write(hex: handoff.kernel_phys)
    console.write(" -> ")
    console.write(hex: handoff.kernel_virt)
    console.write("; ")
    KernelLayout.describeImage(to: console)
    // A loader that put the image anywhere else broke the address layout.
    guard KernelLayout.randomized || handoff.kernel_virt == KernelLayout.linkBase else {
        panic("kaslr: image outside the KASLR window")
    }
    #if arch(arm64)
    console.write("\n  EL:     ")
    console.write(decimal: arch_current_el())
    #endif
    console.write("\n  ACPI:   RSDP at ")
    console.write(hex: handoff.acpi_rsdp)
    console.write(", SMBIOS at ")
    console.write(hex: handoff.smbios)
    if handoff.devicetree != 0 {
        console.write(", devicetree ")
        console.write(decimal: handoff.devicetree_size)
        console.write(" bytes")
    }
    console.write("\n")

    // Move off the loader's page tables onto our own.
    let tables: KernelPageTables
    do throws(MapError) {
        #if arch(arm64)
        BranchTargets.configure(handoff)  // before the tables: they map the text guarded
        #endif
        tables = try buildKernelPageTables(handoff, allocator: BootAllocator(handoff))
    } catch {
        console.write("croi kernel: building page tables failed: ")
        report(error, to: console)
        arch_halt()
    }
    arch_load_page_tables(tables.rootLow, tables.rootHigh)
    var allocator = tables.memory
    allocator.useKernelMappings()
    console = unsafe Uart(handoff.uart.inPhysmap)
    panicConsole = console

    console.write("  paging: kernel page tables, ")
    console.write(decimal: allocator.pagesAllocated)
    console.write(" pages; physmap at ")
    console.write(hex: KernelLayout.physmapBase)
    console.write("\n")

    // The handoff is now only reachable through the physmap.
    let viaPhysmap = unsafe UnsafePointer<croi_handoff_t>(
        bitPattern: UInt(KernelLayout.physmap(handoffAddress)))!.pointee
    guard viaPhysmap.magic == CROI_HANDOFF_MAGIC else {
        console.write("croi kernel: physmap does not show the handoff\n")
        arch_halt()
    }
    reportMemory(allocator, to: console)
    BootOptions.capture(handoff)  // before the handoff memory is reclaimed
    if BootOptions.has("croi.console=direct") { console.goDirect() }
    WarmBoot.capture(handoff, &allocator)  // the memory map and cmdline, for a warm boot (D101)
    LogLevels.configure()
    if LogLevels.clamped {
        console.write("  log:    croi.log= asks for debug or trace, which a release build doesn't have: info for them\n")
    }
    KernelTests.configure()
    PanicRecord.boot(handoff, console)  // the last panic, if it left a record (D191)
    BootData.build(handoff, &allocator)
    console.write("  boot:   cmdline \"")
    BootOptions.write(to: console)
    console.write("\", bootfs ")
    console.write(decimal: handoff.bootfs_size)
    console.write(" bytes at ")
    console.write(hex: handoff.bootfs)
    KernelTests.endCommandLine(console)

    // The PMM takes over all RAM; then the loader's handoff data and boot
    // page tables are released. `handoff` (a copy) stays usable.
    do throws(Pmm.InitError) {
        try pmm.initialize(from: &allocator)
    } catch {
        panic(error == .tooManyArenas ? "pmm: too many arenas" : "pmm: no memory for page arrays")
    }
    KernelTests.afterPmmInit()
    let reclaimed = pmm.endHandoff(allocator)
    console.write("  pmm:    ")
    console.write(decimal: (pmm.totalPages * KernelLayout.pageSize) >> 20)
    console.write(" MiB in ")
    console.write(decimal: UInt64(pmm.arenaCount))
    console.write(" arenas, ")
    console.write(decimal: (pmm.freePages * KernelLayout.pageSize) >> 20)
    console.write(" MiB free (")
    console.write(decimal: reclaimed)
    console.write(" handoff pages reclaimed)\n")

    KernelTests.afterPmm(console)

    // Leave the boot stack (in .bss, unguarded) for a guarded KernelStack.
    kernelAspace.adopt(rootLow: tables.rootLow, rootHigh: tables.rootHigh)
    do throws(VmError) {
        bootThreadStack = try KernelStack().keepForever()
    } catch {
        panic("no memory for the boot thread's stack")
    }
    #if arch(arm64)
    PointerAuth.configure()  // the keys; arch_continue_on_stack turns it on
    #endif
    arch_continue_on_stack(bootThreadStack.top)
}

#if arch(arm64)
/// Branch target identification (K14q): the kernel is built with
/// -mbranch-protection=pac-ret+bti, so the compiler puts a landing pad (BTI,
/// or the PACIASP already there) wherever its code is reached by an
/// indirect branch, and assembly jump tables carry `bti j`; with FEAT_BTI
/// the kernel's text is mapped guarded (GP), so an indirect branch anywhere
/// else (a corrupted function pointer, a jump into the middle of a
/// function) is a branch target exception. SCTLR_EL1.BT1: PACIASP counts as
/// BTI c only. User pages aren't guarded (no ELF opt-in yet). `croi.bti=off`.
enum BranchTargets {
    nonisolated(unsafe) private(set) static var enabled = false

    static func configure(_ handoff: croi_handoff_t) {
        BootOptions.capture(handoff, identity: true)
        guard arch_bti_supported() != 0, !BootOptions.has("croi.bti=off") else { return }
        PageTableFormat.branchTargets = true
        arch_bti_enable()
        enabled = true
    }
}

/// Pointer authentication (K14p): the kernel is built with
/// -mbranch-protection=pac-ret, so every non-leaf function signs its return
/// address with the APIA key on entry and authenticates it before
/// returning; a return address overwritten on the stack fails (a fault with
/// FEAT_FPAC, else a non-canonical address). One random kernel key per boot
/// on every CPU (threads migrate), and one per process (K14s: in its
/// address space, copied to the CPU at each switch to its threads), swapped
/// at each entry from and return to EL0 (cpu.S), so user code can sign with
/// neither the kernel's key nor another process's. `croi.pac=off`, or no address authentication: unsigned (the
/// hint-space instructions are NOPs).
enum PointerAuth {
    nonisolated(unsafe) private(set) static var enabled = false

    static func configure() {
        guard arch_pac_supported() != 0, !BootOptions.has("croi.pac=off") else { return }
        unsafe croi_pac_keys.kernel_lo = Random.word()
        unsafe croi_pac_keys.kernel_hi = Random.word()
        unsafe croi_pac_keys.enabled = 1
        enabled = true
    }
}
#endif

/// A copy of the loader's handoff (the original is reclaimed by the PMM).
nonisolated(unsafe) var bootHandoff = croi_handoff_t()

/// The boot thread's stack once the VM is up. Lives forever.
nonisolated(unsafe) var bootThreadStack = StackRange()

/// The rest of boot, on `bootThreadStack`. Declared in kernel.h; entered
/// from arch_continue_on_stack.
@c @implementation
func kernel_main_continue() -> Never {
    guard let console = panicConsole else { arch_halt() }
    let acpi = AcpiTables(rsdp: bootHandoff.acpi_rsdp)
    #if arch(riscv64)
    // Memory-type bits in page tables, before mapping anything uncached.
    if let acpi, RiscvIsa.everyHartHas("svpbmt", acpi) {
        PageTableFormat.svpbmt = true
    }
    console.write("  isa:    ")
    if let acpi { RiscvIsa.writeBootIsa(acpi, to: console) }
    console.write(PageTableFormat.svpbmt ? " (Svpbmt in use)\n" : " (no Svpbmt: PMAs decide memory types)\n")
    #endif
    KernelTests.afterVm(console)
    console.write("  stacks: boot thread on a guarded stack at ")
    console.write(hex: bootThreadStack.base)
    console.write("\n")

    // CPUs: this one's PerCpu record, then everyone else in the MADT.
    #if arch(riscv64)
    let bootHardwareId = bootHandoff.boot_hart_id
    #else
    let bootHardwareId = arch_cpu_hardware_id()
    #endif
    var bootAcpiUid: UInt32 = 0
    if let acpi {
        Madt.forEachCpu(acpi) { cpu in
            if cpu.hardwareId == bootHardwareId { bootAcpiUid = cpu.acpiUid }
        }
    }
    Smp.initializeBootCpu(hardwareId: bootHardwareId, acpiUid: bootAcpiUid, stack: bootThreadStack)
    guard Cpu.current == 0 else { panic("per-CPU register does not identify the boot CPU") }
    CpuTopologies.recordThisCpuCoreType()
    CpuStacks.installThisCpu()
    VmoCache.findLine(acpi)  // before the first cache clean (the ITS's tables)
    if let acpi {
        BoardRules.identify(acpi)  // before Power: a board's reset can be a rule
        Power.initialize(acpi)  // a panic from here on can reset (croi.halt_on_panic=false)
        console.write("  board:  ")
        BoardRules.describe(to: console)
        console.write("\n")
        // Interrupt controllers before anyone else starts.
        guard Interrupts.initializeBootCpu(acpi) else { panic("no usable interrupt controller") }
        guard Clock.initialize(acpi) else { panic("no usable clock") }  // interrupts still masked
        Timers.initialize(acpi)
        Mcfg.initialize(acpi)
        #if arch(x86_64)
        Dmar.initialize(acpi)
        Vtd.boot(console)
        Ivrs.initialize(acpi)
        Amdvi.boot(acpi, console)
        #elseif arch(arm64)
        Iort.initialize(acpi)
        console.write("  iort:   ")
        Iort.describe(to: console)
        console.write("\n")
        #elseif arch(riscv64)
        Rimt.initialize(acpi)
        RiscvIommus.boot(console)
        #endif
        unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[0]))!.pointee.interruptsReady
            .store(true, ordering: .releasing)
        arch_interrupts_enable()
        console.write("  irq:    ")
        console.write(Interrupts.summary)
        console.write(" ")
        console.write(hex: Interrupts.detail)
        #if arch(arm64)
        if GicV3.eoiNeedsDeactivate { console.write("; erratum 2941627 (SPIs off target deactivated twice)") }
        #endif
        console.write("\n")

        let kernelDelta = bootHandoff.kernel_virt &- bootHandoff.kernel_phys
        let (found, online) = Smp.startSecondaryCpus(acpi, bootHardwareId: bootHardwareId, kernelDelta: kernelDelta)
        console.write("  cpus:   ")
        console.write(decimal: UInt64(online))
        console.write(" of ")
        console.write(decimal: UInt64(found))
        console.write(" online (boot cpu ")
        console.write(hex: bootHardwareId)
        console.write(")\n")
        KernelTests.cpusOnline(online, console)
        // Before any per-CPU setup by IPI, which reaches only ready CPUs;
        // after the SMP self-test, whose barrier the secondaries wait at
        // before they are ready.
        Ipi.waitForSecondaries()
        KernelTests.allCpusReady(online, console)
        console.write("  wdog:   ")
        if BootOptions.has("croi.watchdog=off") {
            Watchdog.leaveOff()
            console.write("off (croi.watchdog=off)\n")
        } else {
            switch Watchdog.start(acpi) {
            case .none:
                console.write("none in the GTDT\n")
                if let limit = Watchdog.takeLimit() {
                    console.write("  wdog:   the stuck report after ")
                    console.write(decimal: limit)
                    console.write(" s (croi.watchdog_limit=); nothing to reset the machine\n")
                }
            case .sbsa:
                console.write("SBSA generic watchdog on, 30 s timeout, refreshed every 20-25 s; found with WCS ")
                console.write(hex: UInt64(Watchdog.foundWcs))
                console.write("\n")
                if let limit = Watchdog.takeLimit() {
                    console.write("  wdog:   refreshes stop after ")
                    console.write(decimal: limit)
                    console.write(" s (croi.watchdog_limit=), with the stuck report; the machine resets one timeout later\n")
                }
            #if arch(riscv64)
            case .k1(let cause):
                console.write("the K1's watchdog on, 30 s timeout, refreshed every 20-25 s; the last reset ")
                switch cause {
                case .other: console.write("isn't known to be the watchdog's\n")
                case .reboot: console.write("was a reboot through it\n")
                case .expired: console.write("was the watchdog's, unasked (a hang)\n")
                }
                if let limit = Watchdog.takeLimit() {
                    console.write("  wdog:   refreshes stop after ")
                    console.write(decimal: limit)
                    console.write(" s (croi.watchdog_limit=), with the stuck report; the machine resets one timeout later\n")
                }
            #endif
            }
        }
        Pmu.initialize(acpi)
        console.write("  topo:   ")
        if CpuTopologies.placeAll(acpi) {
            console.write(decimal: UInt64(CpuTopologies.distinct { $0.package }))
            console.write(" package(s), ")
            console.write(decimal: UInt64(CpuTopologies.distinct { $0.core }))
            console.write(" core(s), ")
            console.write(decimal: UInt64(CpuTopologies.distinct { $0.lastLevelCache }))
            console.write(" LLC domain(s), ")
        } else {
            console.write("no PPTT; ")
        }
        console.write(decimal: UInt64(CpuTopologies.distinct { $0.coreType }))
        console.write(" core type(s)\n")

        UserAspaces.initialize()
        Resources.initialize()
        Loans.initialize()  // K14f: before the pool, which lends its free pages
        ContiguousPool.initialize()
        Jit.initialize()
        VmoCache.initialize()
        ExtendedState.initialize(acpi)
        let user = ExtendedState.userFeatures
        console.write("  tier:   ")
        console.write(decimal: UInt64(user.tier))
        console.write(" (features ")
        console.write(hex: user.features)
        console.write(", vector ")
        console.write(decimal: UInt64(user.vectorBytes))
        console.write(" bytes)\n")
        KernelTests.afterExtendedState(console)

        // From here on the boot code is the "bootstrap" thread.
        unsafe Scheduler.initializeBootCpu(stack: UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[0]))!.pointee.stack)
        Processes.initialize()
        BootData.makeObject()
        DebugLog.initialize()
        Watchdog.logCause()
        Watchdog.startReport()
        Reclaim.initialize()  // K14a: aging, eviction, the memory watchdog
        SharedPages.initialize()
        Vdso.initialize()
        KernelTests.beforeUserboot(console)
    } else {
        console.write("  cpus:   no ACPI tables; boot cpu only\n")
    }
    finishBoot(console)
}

/// The end of boot: a last check, then user space.
private func finishBoot(_ console: Uart) -> Never {
    // Exception round trip: take a breakpoint and resume after it.
    arch_breakpoint()
    guard breakpointsHandled == 1 else { panic("breakpoint did not round-trip") }
    console.write("  traps:  vectors installed, breakpoint resumed\n")

    console.write("  irq:    ")
    console.write(decimal: UInt64(Interrupts.unexpectedCount))
    console.write(" unexpected interrupts\n")
    console.write("croi kernel: boot complete, idling\n")
    if Scheduler.readyCpuCount > 0 { Userboot.start(console) }
    if Scheduler.readyCpuCount > 0 {
        Scheduler.exit(0)  // CPU 0 goes on with its idle thread
    }
    arch_idle()
}

private func report(_ error: MapError, to console: some TextOutput) {
    switch error {
    case .unaligned(let virt):
        console.write("unaligned mapping at ")
        console.write(hex: virt)
    case .overlap(let virt):
        console.write("overlapping mapping at ")
        console.write(hex: virt)
    case .outOfMemory:
        console.write("out of memory")
    }
    console.write("\n")
}

/// Summarizes the loader's memory map.
private func reportMemory(_ allocator: BootAllocator, to console: some TextOutput) {
    var free: UInt64 = 0
    var reclaimable: UInt64 = 0
    for i in 0..<allocator.rangeCount {
        let range = allocator.range(i)
        switch range.type {
        case CROI_MEM_FREE: free += range.size
        case CROI_MEM_HANDOFF: reclaimable += range.size
        default: ()
        }
    }
    console.write("  memory: ")
    console.write(decimal: UInt64(allocator.rangeCount))
    console.write(" ranges, ")
    console.write(decimal: free >> 20)
    console.write(" MiB free, ")
    console.write(decimal: reclaimable >> 10)
    console.write(" KiB reclaimable\n")
    // Every range and its type (handoff.h's CROI_MEM_*), on asking
    // (`croi.show_memory=1`): what firmware reserved, for a device whose
    // DMA reaches only its own carve-out.
    guard BootOptions.has("croi.show_memory=1") else { return }
    for i in 0..<allocator.rangeCount {
        let range = allocator.range(i)
        console.write("  memory: ")
        console.write(hex: range.base)
        console.write(" + ")
        console.write(hex: range.size)
        console.write(" type ")
        console.write(decimal: UInt64(range.type))
        console.write("\n")
    }
}
