// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// The boot's test stages (D209): what `croi.test=` runs, each at the point
/// of the boot it needs. A debug build links this form, a release build
/// the empty one in Release/Stages.swift; the two declare the same names.
enum KernelTests {
    /// Any test at all.
    static var enabled: Bool { SelfTests.enabled }

    /// Whether the debugging syscalls (process_write_memory) are allowed.
    static var debuggingAllowed: Bool { BootOptions.has("croi.debug_syscalls=on") || SelfTests.enabled }

    /// The command line's `croi.test=`, as soon as it is captured.
    static func configure() {
        SelfTests.configure()
        // The loader randomizes unless told not to (croi.kaslr=off).
        if SelfTests.boot, !BootOptions.has("croi.kaslr=off"), !KernelLayout.randomized {
            panic("kaslr: the image is at its link address, croi.kaslr=off not given")
        }
    }

    /// The end of the boot's command line report.
    static func endCommandLine(_ console: Uart) {
        console.write(SelfTests.enabled ? "\n" : "; no tests (croi.test= names them)\n")
    }

    /// The PMM has taken over RAM; the handoff memory isn't released yet.
    static func afterPmmInit() {
        if SelfTests.boot { pmmSelfTest() }
    }

    /// The heap and spinlocks, still on the boot stack.
    static func afterPmm(_ console: Uart) {
        guard SelfTests.boot else { return }
        heapSelfTest()
        swiftAllocationSelfTest()
        spinLockSelfTest()
        console.write("  heap:   slabs + large pages; UniqueBox and UniqueArray allocate and free\n")
        console.write("  locks:  spinlocks mask interrupts, nest, release on throw; pmm and heap locked\n")
    }

    /// On the boot thread's stack, the kernel's address space up.
    static func afterVm(_ console: Uart) {
        guard SelfTests.boot else { return }
        vmSelfTest()
        console.write("  vm:     kernel aspace at ")
        console.write(hex: KernelLayout.dynamicBase)
        console.write("; guards, protect, large-page split, table reclaim\n")
        framebufferSelfTest(console)
        kernelStackSelfTest()
        #if arch(arm64)
        guard PointerAuth.selfTest() else { panic("pac self-test: signing or the key swap") }
        guard BranchTargets.selfTest() else { panic("bti self-test: a stray branch wasn't refused") }
        console.write(BranchTargets.enabled ? "  branch: kernel text guarded (BTI), a stray indirect branch refused\n"
                                            : "  branch: BTI off (croi.bti=off, or no FEAT_BTI)\n")
        console.write(PointerAuth.enabled ? "  pac:    return addresses signed (APIA), a key per process and the kernel's apart\n"
                                          : "  pac:    off (croi.pac=off, or no address authentication)\n")
        #endif
    }

    /// A secondary CPU checking in: its identity, and its share of the
    /// contended lock. Returns the bits the boot CPU looks for.
    static func secondary(identityOk: Bool) -> UInt32 {
        let results = identityOk ? SmpSelfTest.identity : 0
        if SelfTests.boot { SmpSelfTest.contend() }
        return results | SmpSelfTest.contended
    }

    /// The secondaries are started and wait at the SMP test's barrier.
    static func cpusOnline(_ online: Int, _ console: Uart) {
        guard SelfTests.boot else { return }
        guard SmpSelfTest.run() else { panic("smp self-test: identity or lock contention") }
        console.write("  smp:    per-CPU identity ok; ")
        console.write(decimal: UInt64(online * SmpSelfTest.iterations))
        console.write(" contended lock increments, none lost\n")
    }

    /// Every CPU takes IPIs.
    static func allCpusReady(_ online: Int, _ console: Uart) {
        guard SelfTests.boot else { return }
        ipiSelfTest(expecting: online - 1, console)
        timeSelfTest(others: online - 1, console)
        cpuStacksSelfTest(console)
        ppttSelfTest()
        watchdogSelfTest()
        #if arch(arm64)
        sErrorSelfTest()
        #endif
    }

    /// The user FP and vector state is known.
    static func afterExtendedState(_ console: Uart) {
        if SelfTests.boot { ExtendedStateSelfTest.run(console) }
    }

    /// The scheduler and objects are up; user space isn't started.
    static func beforeUserboot(_ console: Uart) {
        if SelfTests.enabled { runSelfTests(console) }
    }
}

/// The self-tests that need the scheduler and objects, those `croi.test=`
/// names: the `kernel` group, the `programs` group, and the Swift suites.
private func runSelfTests(_ console: Uart) {
    SelfTestDeadman.arm()
    if SelfTests.kernel { runKernelSelfTests(console) }
    if SelfTests.programs {
        ProcessSelfTest.run(console)
        ProcessSelfTest.runIpc(console)
        ProcessSelfTest.runExceptions(console)
    }
    // Before the DMA and IOMMU modes, which leave edu claimed.
    ProcessSelfTest.runDrivers(console)     // the drivers suite, if named
    ProcessSelfTest.runInterrupts(console)  // the interrupts suite, if named
    if SelfTests.programs {
        ProcessSelfTest.runDma(console)
        ProcessSelfTest.runIommu(console)
        ProcessSelfTest.runMemoryStats(console)
        ProcessSelfTest.runExtensions(console)
        ProgramSelfTest.run(console)
    }
    ProgramSelfTest.runSuites(console)
    SelfTestDeadman.disarm()
}

private func runKernelSelfTests(_ console: Uart) {
    LogLevelsSelfTest.run(console)
    SchedulerSelfTest.run(console)
    ExtendedStateSelfTest.threads()
    MutexSelfTest.run(console)
    DeadlineSelfTest.run(console)
    TraceSelfTest.run(console)
    AspaceSelfTest.run(console)
    VmoSelfTest.run(console)
    RegionSelfTest.run(console)
    ShootdownSelfTest.run(console)
    PhysicalSelfTest.run(console)
    AccountSelfTest.run(console)
    JitSelfTest.run(console)
    ObjectSelfTest.run(console)
    PortSelfTest.run(console)
    ResourceSelfTest.run(console)
    SupplySelfTest.run(console)
    UserSelfTest.run(console)
    SyscallSelfTest.run(console)
    VdsoSelfTest.run(console)
    FpSelfTest.run(console)
    SamplerSelfTest.run(console)
    PmuSelfTest.run(console)
    #if arch(arm64)
    SmmuV2SelfTest.run(console)
    SmmuV3SelfTest.run(console)
    #endif
}
