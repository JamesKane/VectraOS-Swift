import CKernel
import Fmt
import Synchronization

/// The scheduler's state for the stuck report and the lockup dump.
extension Scheduler {
    // MARK: Statistics and debugging

    /// One thread, as `inspect` found it, for the stuck report.
    struct Inspected {
        enum Found { case thread, end, busy }
        var state = Thread.State.ready
        var name: StaticString = ""
        var cpu = 0
        /// The thread object it runs (a reference `inspect` took: drop it
        /// with `release()`), or 0 for a kernel thread.
        var object: UInt64 = 0
        /// A blocked user thread in the kernel: the syscall it entered by
        /// with its first two arguments, or (not `inSyscall`) a trap, a
        /// page fault.
        var inUser = false
        var inSyscall = false
        var syscall: UInt64 = 0
        var argument0: UInt64 = 0
        var argument1: UInt64 = 0
        var handleTable: UInt64 = 0
        /// When its wait times out (0: never).
        var deadline: UInt64 = 0

        /// Drops the thread object's reference.
        func release() {
            if object != 0 { ObjectPointer(address: object).release() }
        }
    }

    /// The `n`th live thread of the list of all of them, for the stuck
    /// report: one thread at a time, so that the scheduler lock is never
    /// held while anything is printed. The lock is taken with a bounded
    /// wait: `.busy` if it isn't free. A user thread's object is retained
    /// under the lock (its process lives as long).
    static func inspect(nth n: Int, into found: inout Inspected) -> Inspected.Found {
        let saved = arch_interrupts_save()
        defer { arch_interrupts_restore(saved) }
        var tries = 0
        while !lock.tryLockMasked() {
            tries += 1
            if tries > 1_000_000 { return .busy }
            arch_spin_pause()
        }
        defer { lock.unlockMasked() }
        var index = 0
        var cursor = allThreads
        while let thread = cursor {
            cursor = thread.pointee.allNext
            guard thread.pointee.state != .dead, !thread.pointee.isIdle else { continue }
            if index < n {
                index += 1
                continue
            }
            found = Inspected()
            found.state = thread.pointee.state
            found.name = thread.pointee.name
            found.cpu = thread.pointee.cpu
            found.deadline = thread.pointee.timeoutArmed ? thread.pointee.timeoutDeadline : 0
            let object = thread.pointee.object
            if object != 0, ObjectPointer(address: object).tryRetain() {
                found.object = object
                found.handleTable = thread.pointee.handleTable
                if thread.pointee.state == .blocked, thread.pointee.enteredUser {
                    found.inUser = true
                    let user = unsafe UserTraps.userFrame(of: thread)
                    if unsafe ExceptionFrame.isSyscall(user.pointee) {
                        found.inSyscall = true
                        found.syscall = unsafe ExceptionFrame.syscallNumber(user.pointee)
                        found.argument0 = unsafe ExceptionFrame.syscallArgument(user.pointee, 0)
                        found.argument1 = unsafe ExceptionFrame.syscallArgument(user.pointee, 1)
                    }
                }
            }
            return .thread
        }
        return .end
    }

    /// `time` relative to now, in µs, signed.
    private static func writeOffset(_ time: UInt64, to out: some TextOutput) {
        let now = Clock.now()
        if time >= now {
            out.write(decimal: (time - now) / 1000)
        } else {
            out.write("-")
            out.write(decimal: (now - time) / 1000)
        }
    }

    /// Prints every CPU's and thread's scheduling state. For lockups: it
    /// takes the lock without waiting forever, and reads other CPUs' state
    /// as it finds it.
    static func dump(to out: some TextOutput) {
        var tries = 0
        while !lock.tryLockMasked() {
            tries += 1
            if tries > 10_000_000 {
                out.write("sched dump: lock held by cpu+1 = ")
                out.write(decimal: UInt64(lock.holderForDebugging))
                out.write(", reading anyway\n")
                break
            }
        }
        let pending = preemptPending.load(ordering: .relaxed)
        for cpu in 0..<Smp.count {
            out.write("cpu ")
            out.write(decimal: UInt64(cpu))
            out.write(": current ")
            out.write(hex: cpus[cpu].current?.address ?? 0)
            out.write(cpus[cpu].current == cpus[cpu].idle ? " (idle)" : "")
            out.write(", fair ")
            out.write(decimal: UInt64(cpus[cpu].fair.count))
            out.write(" deadline ")
            out.write(decimal: UInt64(cpus[cpu].deadline.count))
            out.write(" throttled ")
            out.write(decimal: UInt64(cpus[cpu].throttled.count))
            if cpus[cpu].eligibilityAt != 0 || cpus[cpu].eligibilityTimer != 0 {
                out.write(" (eligible in ")
                writeOffset(cpus[cpu].eligibilityAt, to: out)
                out.write(" us, timer ")
                out.write(decimal: UInt64(cpus[cpu].eligibilityTimer))
                out.write(")")
            }
            out.write(", slice ")
            out.write(decimal: UInt64(cpus[cpu].sliceTimer))
            out.write(pending & (1 << UInt64(cpu)) != 0 ? ", preempt pending" : "")
            out.write(", kicks to poller ")
            out.write(decimal: cpus[cpu].kicksToPoller)
            out.write(", switches ")
            out.write(decimal: cpus[cpu].switches)
            out.write(", ipi mailbox ")
            out.write(hex: UInt64(Cpu.record(cpu).pointee.ipiPending.load(ordering: .relaxed)))
            let timers = Timers.inspect(cpu: cpu, id: 0)
            out.write(", timers ")
            out.write(decimal: UInt64(timers.pending))
            out.write(" pending, hardware ")
            if timers.programmed == .max {
                out.write("disarmed")
            } else {
                out.write("due in ")
                out.write(decimal: UInt64(bitPattern: Int64(bitPattern: timers.programmed &- Clock.now()) / 1000))
                out.write(" us")
            }
            out.write(", timer irqs ")
            out.write(decimal: timers.interrupts)
            let percpu = Cpu.record(cpu)
            out.write(", all irqs ")
            out.write(decimal: percpu.pointee.interruptCount)
            #if arch(x86_64)
            if cpu == Int(Cpu.current), LocalApic.x2apic {
                out.write(", ISR ")
                for i in (0..<8).reversed() { out.write(hex: arch_rdmsr(0x810 + UInt32(i))) }
                out.write(" IRR ")
                for i in (0..<8).reversed() { out.write(hex: arch_rdmsr(0x820 + UInt32(i))) }
                out.write(" TPR ")
                out.write(hex: arch_rdmsr(0x808))
                out.write(" LVTT ")
                out.write(hex: arch_rdmsr(0x832))
                out.write(" TSCDL-now ")
                out.write(hex: arch_rdmsr(0x6E0) &- arch_counter_read())
            }
            #endif
            out.write("\n")
        }
        var cursor = allThreads
        while let thread = cursor {
            out.write("thread ")
            out.write(hex: thread.address)
            out.write(" ")
            out.write(thread.pointee.name)
            switch thread.pointee.state {
            case .ready: out.write(" ready")
            case .running: out.write(" running")
            case .blocked: out.write(" blocked")
            case .dead: out.write(" dead")
            }
            out.write(" cpu ")
            out.write(decimal: UInt64(thread.pointee.cpu))
            switch thread.pointee.effective.discipline {
            case .fair:
                out.write(" fair w ")
                out.write(decimal: thread.pointee.effective.weight)
            case .deadline:
                out.write(" deadline ")
                out.write(decimal: thread.pointee.effective.params.capacity / 1000)
                out.write("/")
                out.write(decimal: thread.pointee.effective.params.period / 1000)
                out.write(" us left ")
                out.write(decimal: UInt64(max(0, thread.pointee.budget.remaining)) / 1000)
                out.write(", period starts in ")
                writeOffset(thread.pointee.budget.periodStart, to: out)
                out.write(" us")
            }
            if thread.pointee.killPending { out.write(" killed") }
            if thread.pointee.state == .ready {
                out.write(" ready for ")
                writeOffset(thread.pointee.readySince, to: out)
                out.write(" us")
            }
            out.write(" queue ")
            out.write(hex: thread.pointee.waitQueue?.address ?? 0)
            out.write(" timer ")
            out.write(thread.pointee.timeoutArmed ? "armed" : "none")
            out.write("@")
            out.write(decimal: UInt64(thread.pointee.timeoutCpu))
            if thread.pointee.timeoutArmed {
                out.write(Timers.pendingDeadline(thread.timeoutNode) != nil ? " (pending)" : " (not in its queue)")
            }
            out.write(" deadline ")
            out.write(decimal: thread.pointee.timeoutDeadline)
            out.write(" gen ")
            out.write(decimal: thread.pointee.waitGeneration)
            out.write(" switchedOut ")
            out.write(thread.pointee.switchedOut ? "y" : "n")
            out.write("\n")
            cursor = thread.pointee.allNext
        }
        out.write("now ")
        out.write(decimal: Clock.now())
        out.write("\n")
        if lock.isHeldByCurrentCpu { lock.unlockMasked() }
    }
}
