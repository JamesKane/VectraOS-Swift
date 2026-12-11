// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Synchronization
import Fmt

/// The boot's test stages (D209): what `croi.test=` runs, each at the point
/// of the boot it needs. A debug build links this form, a release build
/// the empty one in Release/Stages.swift; the two declare the same names.
enum KernelTests {
    /// Any test at all.
    static var enabled: Bool { SelfTests.enabled }

    /// Whether the test hooks (null's `test`, TEST_PANIC) answer: where the debugging syscalls do.
    static var hooksAllowed: Bool { Syscalls.debuggingEnabled }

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
    VmoReviewSelfTest.runAlone(console)  // named alone, without kernel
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
    SyscallStatuses.report(console)
    SelfTestDeadman.disarm()
}

private func runKernelSelfTests(_ console: Uart) {
    LogLevelsSelfTest.run(console)
    HeapFaultSelfTest.run(console)
    SchedulerSelfTest.run(console)
    ExtendedStateSelfTest.threads()
    MutexSelfTest.run(console)
    DeadlineSelfTest.run(console)
    PlacementSelfTest.run(console)
    TraceSelfTest.run(console)
    AspaceSelfTest.run(console)
    VmoSelfTest.run(console)
    RegionSelfTest.run(console)
    ShootdownSelfTest.run(console)
    PageTableAudit.run(console)
    PhysicalSelfTest.run(console)
    AccountSelfTest.run(console)
    JitSelfTest.run(console)
    ObjectSelfTest.run(console)
    PortSelfTest.run(console)
    ResourceSelfTest.run(console)
    SupplySelfTest.run(console)
    DeviceObjectsReviewSelfTest.run(console)
    VmoReviewSelfTest.run(console)
    AspaceReviewSelfTest.run(console)
    AspaceMutexSelfTest.run(console)
    UserSelfTest.run(console)
    SyscallSelfTest.run(console)
    VdsoSelfTest.run(console)
    FpSelfTest.run(console)
    SamplerSelfTest.run(console)
    PmuSelfTest.run(console)
    TaskStateSelfTest.run(console)
    IpcStateSelfTest.run(console)
    #if arch(arm64)
    SmmuV2SelfTest.run(console)
    SmmuV3SelfTest.run(console)
    #endif
}

/// A self-test's heap failures: the arming thread's next but `after`
/// fallible allocations succeed and the one after them fails. Release
/// builds have the empty form (Release/Stages.swift).
enum HeapFaults {
    private static let thread = Atomic<UInt64>(0)
    private static let left = Atomic<Int>(0)
    private static let fired = Atomic<Bool>(false)

    static func arm(after: Int) {
        left.store(after, ordering: .relaxed)
        fired.store(false, ordering: .relaxed)
        thread.store(Scheduler.current.address, ordering: .relaxed)
    }

    /// Whether an allocation failed since `arm`.
    static func disarm() -> Bool {
        thread.store(0, ordering: .relaxed)
        return fired.load(ordering: .relaxed)
    }

    static func fails() -> Bool {
        let armed = thread.load(ordering: .relaxed)
        guard armed != 0, armed == Scheduler.current.address,
              left.wrappingSubtract(1, ordering: .relaxed).oldValue == 0 else { return false }
        fired.store(true, ordering: .relaxed)
        return true
    }
}

/// A self-test's page-table allocation failures (`ArchAspace`): the arming
/// thread's next but `after` table allocations succeed and the ones after
/// them fail, until `disarm`. Memory isn't emptied, so nothing else (the
/// reclaimer's out-of-memory watch) sees it. Release builds have the empty
/// form (Release/Stages.swift).
enum TableFaults {
    private static let thread = Atomic<UInt64>(0)
    private static let left = Atomic<Int>(0)
    private static let fired = Atomic<Int>(0)

    static func arm(after: Int) {
        left.store(after, ordering: .relaxed)
        fired.store(0, ordering: .relaxed)
        thread.store(Scheduler.current.address, ordering: .relaxed)
    }

    /// How many allocations failed since `arm`.
    static func disarm() -> Int {
        thread.store(0, ordering: .relaxed)
        return fired.load(ordering: .relaxed)
    }

    static func fails() -> Bool {
        let armed = thread.load(ordering: .relaxed)
        guard armed != 0, armed == Scheduler.current.address else { return false }
        if left.load(ordering: .relaxed) > 0 {
            left.wrappingSubtract(1, ordering: .relaxed)
            return false
        }
        fired.wrappingAdd(1, ordering: .relaxed)
        return true
    }
}

extension HandleTable {
    /// A table for a self-test that can't go on without one.
    static func forTest() -> HandleTable {
        do throws(Status) {
            return try HandleTable()
        } catch {
            panic("self-test: no memory for a handle table")
        }
    }
}

extension MemoryAccount {
    /// An account for a self-test that can't go on without one.
    static func forTest(limit: UInt64, pressurePercent: UInt64) -> MemoryAccount {
        do throws(Status) {
            return try MemoryAccount(limit: limit, pressurePercent: pressurePercent)
        } catch {
            panic("self-test: no memory for a memory account")
        }
    }
}

/// Which statuses each system call has returned since boot. The user
/// suites' set is printed after them and checked against
/// tests/syscall-statuses (cmake/CheckSyscallStatuses.cmake).
enum SyscallStatuses {
    /// By call number. Bit 0: success; bit n: status -n; bit 63: any other
    /// negative result.
    private static let seen = InlineArray<256, Atomic<UInt64>> { _ in Atomic(0) }

    static func record(_ number: UInt64, _ result: Int64) {
        // 6 is the test hooks', whose results are values.
        guard number < 256, number != 6 else { return }
        var bit = 0
        if result < 0 {
            bit = result > -63 && Status(rawValue: Int32(result)) != nil ? Int(-result) : 63
        }
        seen[Int(number)].bitwiseOr(1 << UInt64(bit), ordering: .relaxed)
    }

    static func report(_ console: Uart) {
        var calls: UInt64 = 0
        for number in 0..<256 {
            let mask = seen[number].load(ordering: .relaxed)
            guard mask != 0 else { continue }
            calls += 1
            console.write("  sysst:  ")
            console.write(decimal: UInt64(number))
            for bit in 0..<64 where mask & (1 << UInt64(bit)) != 0 {
                console.write(bit == 0 ? " " : " -")
                console.write(decimal: UInt64(bit))
            }
            console.write("\n")
        }
        console.write("  sysst:  end ")
        console.write(decimal: calls)
        console.write("\n")
    }
}
