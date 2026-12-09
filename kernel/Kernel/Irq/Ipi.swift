import CKernel
import Fmt
import Synchronization

/// Inter-processor interrupts: a per-CPU mailbox of pending kinds, and a
/// synchronous "run this on the other CPUs" call (Zircon's mp_sync_exec)
/// that TLB shootdown is built on.
///
/// Deadlock rules: a CPU waiting for others (for the call lock, or for
/// acknowledgements) keeps draining its own mailbox, so two CPUs calling
/// each other with interrupts masked still make progress. Only CPUs that
/// have set up their interrupt controller (`PerCpu.interruptsReady`) are
/// called.
enum Ipi {
    /// Mailbox bits.
    static var call: UInt32 { 1 << 0 }
    /// Run the scheduler when the interrupt returns.
    static var reschedule: UInt32 { 1 << 1 }
    /// Halt for good (power off and reset, K10e).
    static var stop: UInt32 { 1 << 2 }
    /// Print where this CPU was interrupted (lockup reports).
    static var report: UInt32 { 1 << 3 }

    typealias Function = @convention(c) (UInt64) -> Void

    // The one outstanding call, published before the mailbox bits are set.
    nonisolated(unsafe) private static var function: Function?
    nonisolated(unsafe) private static var argument: UInt64 = 0
    private static let remaining = Atomic<Int>(0)
    private static let busy = Atomic<UInt32>(0)  // a word: a byte has no AMO swap (Zabha)

    /// Runs `function(argument)` on every other ready CPU and waits until
    /// all have finished. Returns how many CPUs ran it. Any context.
    @discardableResult
    static func callOthers(_ function: Function, _ argument: UInt64) -> Int {
        call(cpus: ~0, function, argument)
    }

    /// Runs `function(argument)` on the other ready CPUs in `cpus` (a bit
    /// per CPU) and waits for them. Returns how many ran it.
    @discardableResult
    static func call(cpus: UInt64, _ function: Function, _ argument: UInt64) -> Int {
        let saved = arch_interrupts_save()
        defer { arch_interrupts_restore(saved) }

        return IpiLife<Mailbox>.call(cpus: cpus) { targets in
            Self.function = function
            Self.argument = argument
            remaining.store(targets, ordering: .releasing)
        }
    }

    /// IpiLife's world (lib/tlblife): the one mailbox. Interrupts masked.
    private enum Mailbox: IpiWorld {
        static var cpuCount: Int { Smp.count }
        static var current: Int { Int(Cpu.current) }
        static func isReady(_ cpu: Int) -> Bool { Ipi.isReady(cpu) }
        static func claim() {
            while busy.exchange(1, ordering: .acquiring) != 0 {  // an AMO, not LR/SC: SpinLock
                drainThisCpu()
                arch_spin_pause()
            }
        }
        static func unclaim() { busy.store(0, ordering: .releasing) }
        static func post(_ cpu: Int) { Ipi.post(Ipi.call, to: cpu) }
        static func waitForAnswers() {
            while remaining.load(ordering: .acquiring) > 0 {
                drainThisCpu()
                arch_spin_pause()
            }
        }
    }

    /// Runs `function(argument)` on CPU `cpu` (this CPU: directly) and
    /// waits for it. Returns false if that CPU can't take IPIs.
    @discardableResult
    static func call(onCpu cpu: Int, _ function: Function, _ argument: UInt64) -> Bool {
        if UInt32(cpu) == Cpu.current {
            let saved = arch_interrupts_save()
            function(argument)
            arch_interrupts_restore(saved)
            return true
        }
        return call(cpus: 1 << UInt64(cpu), function, argument) == 1
    }

    /// Sends the reschedule kind to `cpu` (no waiting).
    static func requestReschedule(_ cpu: Int) {
        post(reschedule, to: cpu)
    }

    /// Marks `kind` pending for `cpu`, then interrupts it.
    private static func post(_ kind: UInt32, to cpu: Int) {
        let record = Cpu.record(cpu)
        _ = record.pointee.ipiPending.bitwiseOr(kind, ordering: .releasing)
        Interrupts.sendIpi(record)
    }

    private static let stopped = Atomic<Int>(0)
    /// A bit per CPU that has taken the stop (so a failed stop can say which did not).
    private static let stoppedMask = Atomic<UInt64>(0)
    /// A bit per CPU asked to report where it is, by NMI (`reportUnstopped`).
    private static let nmiRequested = Atomic<UInt64>(0)
    private static let nmiReported = Atomic<UInt64>(0)
    /// Stopped CPUs power off (arm64's PSCI CPU_OFF) rather than halt: a
    /// warm boot's (D101). Set before the IPIs go, read after they come.
    nonisolated(unsafe) private static var offline = false

    /// Halts every other ready CPU (interrupts masked, for good), or with
    /// `offline` turns it off where it can be, and waits up to `patience`
    /// ns for them to stop. Returns how many did; a CPU running masked for
    /// longer is left running. No coming back.
    static func stopOthers(patience: UInt64, offline: Bool = false) -> Int {
        let saved = arch_interrupts_save()
        defer { arch_interrupts_restore(saved) }
        Self.offline = offline
        let me = Cpu.current
        var targets = 0
        for i in 0..<Smp.count where UInt32(i) != me && isReady(i) {
            post(stop, to: i)
            targets += 1
        }
        let deadline = Clock.now() + patience
        while stopped.load(ordering: .acquiring) < targets && Clock.now() < deadline {
            arch_spin_pause()
        }
        let count = stopped.load(ordering: .acquiring)
        if count < targets { reportUnstopped() }
        return count
    }

    /// A CPU that never took the stop is running with interrupts masked (or
    /// stuck in an interrupt/NMI): say which, and on amd64 where, with an NMI
    /// (the one interrupt masking doesn't hold back).
    private static func reportUnstopped() {
        guard let console = panicConsole else { return }
        let me = Cpu.current
        var asked: UInt64 = 0
        for i in 0..<Smp.count where UInt32(i) != me && isReady(i) && stoppedMask.load(ordering: .acquiring) & (1 << UInt64(i)) == 0 {
            let record = Cpu.record(i)
            console.write("croi kernel: cpu ")
            console.write(decimal: UInt64(i))
            console.write(" did not stop: irqs ")
            console.write(decimal: record.pointee.interruptCount)
            console.write(", spinlocks held ")
            console.write(decimal: UInt64(record.pointee.spinLocksHeld))
            console.write(", mailbox ")
            console.write(hex: UInt64(record.pointee.ipiPending.load(ordering: .relaxed)))
            console.write(", in interrupt ")
            console.write(record.pointee.interruptFrame != 0 ? "yes" : "no")
            console.write("\n")
            #if arch(x86_64)
            asked |= 1 << UInt64(i)
            #endif
        }
        #if arch(x86_64)
        guard asked != 0 else { return }
        nmiRequested.bitwiseOr(asked, ordering: .releasing)
        for i in 0..<Smp.count where asked & (1 << UInt64(i)) != 0 {
            let record = Cpu.record(i)
            _ = LocalApic.sendCommand(apicId: record.pointee.hardwareId, 4 << 8 | 1 << 14)  // NMI
        }
        let giveUp = Clock.now() + 50_000_000
        while nmiReported.load(ordering: .acquiring) & asked != asked && Clock.now() < giveUp {
            arch_spin_pause()
        }
        #endif
    }

    #if arch(x86_64)
    /// The NMI a failed stop sent: prints where this CPU was. False for any
    /// other NMI.
    static func handleNmi(_ frame: UnsafeMutablePointer<arch_exception_frame_t>) -> Bool {
        let me = UInt64(Cpu.current)
        guard nmiRequested.load(ordering: .acquiring) & (1 << me) != 0, let console = panicConsole else { return false }
        console.write("croi kernel: cpu ")
        console.write(decimal: me)
        console.write(" NMI at ")
        var frames = InlineArray<16, UInt64>(repeating: 0)
        let (pc, count) = unsafe Sampler.backtrace(frame, Scheduler.current, &frames, encode: false)
        console.write(hex: pc)
        console.write(unsafe ExceptionFrame.fromUser(frame.pointee) ? " (user)" : " (kernel)")
        console.write(unsafe ExceptionFrame.interruptsWereEnabled(frame.pointee) ? " IF=1" : " IF=0")
        console.write(", thread ")
        console.write(Scheduler.current.pointee.name)
        console.write(", frames:")
        for i in 0..<count {
            console.write(" ")
            console.write(hex: frames[i])
        }
        if LocalApic.x2apic {
            console.write("\n  ISR ")
            for i in (0..<8).reversed() { console.write(hex: arch_rdmsr(0x810 + UInt32(i))) }
            console.write(" IRR ")
            for i in (0..<8).reversed() { console.write(hex: arch_rdmsr(0x820 + UInt32(i))) }
            console.write(" TPR ")
            console.write(hex: arch_rdmsr(0x808))
            console.write(" LVTT ")
            console.write(hex: arch_rdmsr(0x832))
            console.write(" TSCDL-now ")
            console.write(hex: arch_rdmsr(0x6E0) &- arch_counter_read())
        }
        console.write("\n")
        nmiReported.bitwiseOr(1 << me, ordering: .releasing)
        return true
    }
    #endif

    /// Asks `cpu` to print the context its IPI interrupts and a backtrace
    /// (no waiting: a CPU running masked never answers).
    static func requestReport(_ cpu: Int) {
        post(report, to: cpu)
    }

    private static func reportHere(_ percpu: PerCpuPointer) {
        guard let console = panicConsole else { return }
        ConsoleLock.withLock { report(percpu, console) }  // one line, whole
    }

    private static func report(_ percpu: PerCpuPointer, _ console: Uart) {
        let frameAddress = percpu.pointee.interruptFrame
        console.write("cpu ")
        console.write(decimal: UInt64(Cpu.current))
        guard frameAddress != 0 else {
            console.write(": no interrupted context (drained outside an interrupt)\n")
            return
        }
        let frame = unsafe UnsafePointer<arch_exception_frame_t>(bitPattern: UInt(frameAddress))!
        var frames = InlineArray<16, UInt64>(repeating: 0)
        let (pc, count) = unsafe Sampler.backtrace(frame, Scheduler.current, &frames, encode: false)
        console.write(unsafe ExceptionFrame.fromUser(frame.pointee) ? " interrupted in user mode at " : " interrupted in the kernel at ")
        console.write(hex: pc)
        console.write(", frames:")
        for i in 0..<count {
            console.write(" ")
            console.write(hex: frames[i])
        }
        console.write("\n")
    }

    /// The IPI interrupt handler.
    static func handle() {
        // One count per IPI interrupt (CPU stats), by what it carries: a
        // reschedule alone, or anything else.
        if let percpu = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu())) {
            if unsafe percpu.pointee.ipiPending.load(ordering: .relaxed) == reschedule {
                unsafe percpu.pointee.stats.rescheduleIpis += 1
            } else {
                unsafe percpu.pointee.stats.genericIpis += 1
            }
        }
        drainThisCpu()
    }

    /// Handles whatever is pending in this CPU's mailbox.
    static func drainThisCpu() {
        let record = arch_percpu()
        guard record != 0 else { return }
        let percpu = PerCpuPointer(address: record)
        let pending = percpu.pointee.ipiPending.exchange(0, ordering: .acquiring)
        if pending & call != 0, let function {
            function(argument)
            remaining.wrappingSubtract(1, ordering: .releasing)  // an AMO: an LR/SC loop starved here (X60)
        }
        if pending & report != 0 { reportHere(percpu) }
        if pending & stop != 0 {
            // Nothing of this CPU's keeps writing memory once it stops:
            // a warm boot's next kernel takes it all (D101).
            #if arch(x86_64)
            LocalApic.quiesceThisCpu()
            #endif
            stoppedMask.bitwiseOr(1 << UInt64(Cpu.current), ordering: .releasing)
            stopped.wrappingAdd(1, ordering: .releasing)
            #if arch(arm64)
            // For a warm boot, off through PSCI, so the next kernel's
            // CPU_ON can start it again (a halted CPU is still on).
            if offline, Power.psci.available {
                // The virtual timer off first, so its output is low when the
                // CPU goes: a GIC that holds the PPI's level (QEMU's does)
                // would otherwise go on raising it, through the next kernel,
                // for a CPU whose timer asserted as it was stopped.
                arch_timer_disarm()
                // This IPI ended first: an SGI's active state is the
                // redistributor's, which a CPU's reset leaves, and one left
                // active is never delivered again (the next kernel's IPIs).
                arch_gicv3_eoi(GicV3.ipiSgi)
                _ = Power.psci.call(0x8400_0002)  // CPU_OFF: no return
            }
            #elseif arch(riscv64)
            // For a warm boot, stopped through SBI HSM, so the next kernel's
            // hart_start can start it again; its instruction cache first
            // made to see the next kernel's text, written before this IPI,
            // which a started hart runs as it was left.
            if offline {
                arch_sync_icache(0, 0, 0, 0)  // fence.i
                _ = arch_sbi_call(0x48_534D, 1, 0, 0, 0)  // HSM hart_stop: no return
            }
            #endif
            arch_halt()
        }
        if pending & reschedule != 0 {
            Scheduler.requestPreemption()
        }
    }

    /// Waits until every secondary takes IPIs. A call reaches only the
    /// CPUs ready for it (`callOthers`), and the boot's per-CPU setup
    /// (FP and vector state, the PMU, JIT keys) is such calls: one still
    /// starting missed it, and ran user code with its FP trapped, which
    /// killed the first thread to use it (arm64 under TCG, self-tests off,
    /// 2026-10-18). Panics if one never does.
    static func waitForSecondaries() {
        for i in 1..<Smp.count {
            // Until it is ready, not for the whole bound: a `for ... where
            // !ready` ran all 200M rounds whatever, some 55 ms a CPU.
            var rounds = 0
            while !isReady(i) {
                rounds += 1
                guard rounds < 200_000_000 else { panic("ipi: a CPU never enabled interrupts") }
                arch_spin_pause()
            }
        }
    }

    static func isReady(_ cpu: Int) -> Bool {
        let record = Cpu.record(cpu)
        return record.pointee.interruptsReady.load(ordering: .acquiring)
    }

    /// Ready CPUs other than this one.
    static var otherReadyCpus: Int {
        let me = Cpu.current
        var count = 0
        for i in 0..<Smp.count where UInt32(i) != me && isReady(i) {
            count += 1
        }
        return count
    }
}

/// Cross-CPU TLB invalidation after a page-table change. arm64's TLBI is
/// broadcast in hardware, so only amd64 and rv64 need IPIs.
enum TlbShootdown {
    /// Above this many pages, remote CPUs flush everything instead.
    private static var pageLimit: UInt64 { 32 }

    private struct Range {
        var start: UInt64
        var pages: UInt64
    }

    /// Invalidates [start, start+size) on the other ready CPUs in `cpus`
    /// (default: all). The caller has already invalidated it locally.
    static func flushOthers(_ start: UInt64, _ size: UInt64, cpus: UInt64 = ~0) {
        #if arch(x86_64) || arch(riscv64)
        let others = cpus & ~(1 << UInt64(Cpu.current))
        guard others != 0, Ipi.otherReadyCpus > 0 else { return }
        var range = Range(start: start, pages: (size + KernelLayout.pageSize - 1) / KernelLayout.pageSize)
        // The call stays within the closure: the targets read `range`
        // through the pointer, which is good only there.
        withUnsafeMutablePointer(to: &range) { pointer in
            _ = Ipi.call(cpus: others, invalidate, UInt64(UInt(bitPattern: pointer)))
        }
        #endif
    }

    /// Shootdowns each CPU has taken (written only by that CPU; for the
    /// self-test and dumps).
    nonisolated(unsafe) private static var receivedCounts = InlineArray<64, UInt64>(repeating: 0)

    static func received(_ cpu: Int) -> UInt64 { receivedCounts[cpu] }

    private static let invalidate: Ipi.Function = { address in
        receivedCounts[Int(Cpu.current)] &+= 1
        let range = unsafe UnsafePointer<Range>(bitPattern: UInt(address))!.pointee
        if range.pages > pageLimit {
            arch_tlb_invalidate_all()
            return
        }
        for i in 0..<range.pages {
            arch_tlb_invalidate_page(range.start + i * KernelLayout.pageSize)
        }
    }
}
