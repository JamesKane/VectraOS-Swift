// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// Boot self-test: what happens to tasks when their state changes under
/// them: a start that fails, a death, a debugger, a deep job tree. Each
/// check reports on its own; any failure panics once all have run. The job
/// depth check is last: without a limit it overflows the kernel stack.
enum TaskStateSelfTest {
    static func run(_ console: Uart) {
        var failed = false
        func report(_ what: StaticString, _ ok: Bool) {
            console.write("  task:   ")
            console.write(what)
            console.write(ok ? " ok\n" : " FAILED\n")
            if !ok { failed = true }
        }
        do throws(Status) {
            report("a process whose first thread can't start is terminated", try startWithoutMemory())
            report("a dead process takes no exception channel", try channelOnDeadProcess())
            report("a killed job closes its exception channel", try jobChannelCloses())
            report("a job with a child job and no process says NO_PROCESSES", try noProcessesBesideAChild())
            report("a policy condition nothing checks is refused", try unknownPolicyRefused())
            let (kept, ended) = try debugged()
            report("a register written at THREAD_STARTING is kept", kept)
            report("a thread of a process killed by a fault is marked killed at THREAD_EXITING", ended)
            report("an address raise() read for a channel is not reused before it retains it", try staleChannel(console))
            #if arch(arm64)
            report("a breakpoint set at THREAD_STARTING is armed at the first instruction", try breakpointAtStart(console))
            #endif
            report("a job says NO_JOBS and NO_PROCESSES by its own children", try jobSignals())
            report("a job tree has a depth limit, and survives its kill and release", try jobDepth())
        } catch {
            panic("task state self-test: no memory")
        }
        guard !failed else { panic("task state self-test") }
    }

    private static func startWithoutMemory() throws(Status) -> Bool {
        let made = try Processes.create(job: Processes.rootJob)
        let thread = try Processes.createThread(process: made.process)
        defer {
            thread.release()
            made.vmar.release()
            made.process.release()
        }
        HeapFaults.arm(after: 0)
        var refused = false
        do throws(Status) {
            try Processes.start(thread: thread, pc: 0x100_0000, sp: 0x200_0000, arg0: 0, arg1: 0, first: true)
        } catch {
            refused = true
        }
        guard HeapFaults.disarm(), refused else { panic("task state self-test: no failure injected") }
        return made.process.signals & Signals.taskTerminated != 0
    }

    private static func channelOnDeadProcess() throws(Status) -> Bool {
        let made = try Processes.create(job: Processes.rootJob)
        defer {
            made.vmar.release()
            made.process.release()
        }
        Processes.kill(process: made.process)
        do throws(Status) {
            let end = try Exceptions.createChannel(for: made.process)
            end.release()
            return false
        } catch {
            return true
        }
    }

    private static func jobChannelCloses() throws(Status) -> Bool {
        let job = try Processes.createJob(parent: Processes.rootJob)
        defer { job.release() }
        let end = try Exceptions.createChannel(for: job)
        defer { end.release() }
        Processes.kill(job: job)
        return end.signals & UInt32(CROI_SIGNAL_PEER_CLOSED) != 0
    }

    private static func noProcessesBesideAChild() throws(Status) -> Bool {
        let job = try Processes.createJob(parent: Processes.rootJob)
        defer { job.release() }
        let child = try Processes.createJob(parent: job)
        defer { child.release() }
        let made = try Processes.create(job: job)
        made.vmar.release()
        made.process.release()  // never started: gone with this
        return job.signals & Signals.jobNoProcesses != 0
    }

    private static func unknownPolicyRefused() throws(Status) -> Bool {
        let job = try Processes.createJob(parent: Processes.rootJob)
        defer { job.release() }
        var entries = InlineArray<16, croi_policy_basic_t>(repeating: croi_policy_basic_t())
        entries[0].condition = 1  // Zircon's WRONG_OBJECT: no call here asks for it
        entries[0].policy = UInt32(CROI_POL_ACTION_KILL)
        do throws(Status) {
            try Policy.set(job, options: 0, entries, count: 1)
            return false
        } catch {
            return true
        }
    }

    // MARK: A process under a debugger

    /// The next exception message on `end`, within two seconds.
    private static func next(_ end: ObjectPointer) -> MessagePointer? {
        let deadline = Clock.now() + 2_000_000_000
        while Clock.now() < deadline {
            if let message = (try? Channels.read(end, ifFits: (bytes: .max, handles: 8))) ?? nil { return message }
            Scheduler.sleep(until: Clock.now() + 1_000_000)
        }
        return nil
    }

    /// A thread started where nothing is mapped, so it faults with its
    /// first registers. The debugger writes one at THREAD_STARTING, reads it
    /// back at the fault, passes the fault on and keeps THREAD_EXITING.
    private static func debugged() throws(Status) -> (Bool, Bool) {
        let made = try Processes.create(job: Processes.rootJob)
        let thread = try Processes.createThread(process: made.process)
        let end = try Exceptions.createChannel(for: made.process, debugger: true)
        defer {
            end.release()
            thread.release()
            made.vmar.release()
            made.process.release()
        }
        try Processes.start(thread: thread, pc: 0x100_0000, sp: 0x200_0000, arg0: 0, arg1: 0, first: true)

        guard let starting = next(end) else { panic("task state self-test: no THREAD_STARTING") }
        var registers = try Exceptions.readState(thread)
        #if arch(arm64)
        registers.r.0 = 0x1234
        #elseif arch(x86_64)
        registers.rdi = 0x1234
        #endif
        try Exceptions.writeState(thread, registers)
        starting.free()

        guard let fault = next(end) else { panic("task state self-test: no fault offered") }
        let seen = try Exceptions.readState(thread)
        #if arch(arm64)
        let kept = seen.r.0 == 0x1234
        #elseif arch(x86_64)
        let kept = seen.rdi == 0x1234
        #else
        let kept = true
        #endif
        fault.free()  // TRY_NEXT: nothing else takes it

        // A killed thread's wait ends at once, whatever it is offered, so
        // the mark says whether it can be held here.
        let exiting = next(end)  // none is as good: nothing to wait for
        var ends = true
        if let runner = Processes.pinnedThread(thread) {
            ends = Scheduler.locked { runner.pointee.killPending }
            Scheduler.unpin(runner)
        }
        exiting?.free()  // lets it go, if it was waiting
        while !Processes.info(process: made.process).exited { Scheduler.sleep(until: Clock.now() + 1_000_000) }
        return (kept, ends)
    }

    // MARK: The channel raise() reads

    /// What `raise` does to read a channel (`Handlers.take`) holds it: a new
    /// channel replacing it, and an allocation after, don't reuse its address.
    private static func staleChannel(_ console: Uart) throws(Status) -> Bool {
        let made = try Processes.create(job: Processes.rootJob)
        defer {
            made.vmar.release()
            made.process.release()
        }
        let first = try Exceptions.createChannel(for: made.process)
        first.release()  // user space closes its end
        var handlers = Exceptions.Handlers()
        handlers.take(channelOf: made.process, UInt32(CROI_EXCEPTION_CHANNEL_TYPE_PROCESS))
        guard handlers.count == 1 else { return false }
        let held = handlers.channels[0]
        let second = try Exceptions.createChannel(for: made.process)
        defer { second.release() }
        let (a, b) = try Channels.create()
        defer {
            a.release()
            b.release()
        }
        return a.address != held && b.address != held
    }

    #if arch(arm64)
    // MARK: A breakpoint at the first instruction

    private static func breakAtStart(_ thread: ObjectPointer) throws(Status) {
        var regs = croi_thread_state_debug_regs_t()
        withUnsafeMutableBytes(of: &regs) { raw in
            unsafe raw.storeBytes(of: 1, toByteOffset: 0, as: UInt32.self)  // breakpoint 0, enabled
            unsafe raw.storeBytes(of: 0x100_0000, toByteOffset: 8, as: UInt64.self)
        }
        try unsafe Exceptions.withStopped(thread) { (_, running) throws(Status) in
            try HardwareDebug.writeRegisters(running, regs)
        }
    }

    private static func exceptionType(_ thread: ObjectPointer) -> UInt32 {
        thread.header.lock.withLock { ThreadObjectPointer(object: thread).pointee.exceptionReport.header.type }
    }

    /// The code is `brk #0`. With the breakpoint armed the first stop is
    /// HW_BREAKPOINT; unarmed it is the brk's SW_BREAKPOINT. The control:
    /// at that stop (the thread has switched out and in since) the same
    /// registers are written again and the brk run again.
    private static func breakpointAtStart(_ console: Uart) throws(Status) -> Bool {
        let made = try Processes.create(job: Processes.rootJob)
        let thread = try Processes.createThread(process: made.process)
        let end = try Exceptions.createChannel(for: made.process, debugger: true)
        defer {
            end.release()
            thread.release()
            made.vmar.release()
            made.process.release()
        }
        let code = try vmStatus { () throws(VmError) -> Vmo in try Vmo(anonymous: KernelLayout.pageSize) }
        var words: (UInt32, UInt32) = (0xD420_0000, 0x1400_0000)  // brk #0; b .
        withUnsafeBytes(of: &words) { raw in
            code.writeBytes(at: 0, from: UInt64(UInt(bitPattern: raw.baseAddress!)), count: 8)
        }
        try vmStatus { () throws(VmError) in try code.syncInstructions(offset: 0, size: 8) }
        let record = VmarPointer(object: made.vmar).info.aspace
        try vmStatus { () throws(VmError) in
            try UserAspace.withView(record) { (aspace: borrowing UserAspace) throws(VmError) in
                _ = try aspace.map(code, size: KernelLayout.pageSize, at: 0x100_0000, rights: .read | .execute)
            }
        }
        try Processes.start(thread: thread, pc: 0x100_0000, sp: 0x200_0000, arg0: 0, arg1: 0, first: true)
        guard let starting = next(end) else { panic("task state self-test: no THREAD_STARTING") }
        try breakAtStart(thread)
        starting.free()
        guard let stop = next(end) else { panic("task state self-test: no stop") }
        let first = exceptionType(thread)
        try breakAtStart(thread)
        try Exceptions.setState(ObjectPointer(address: stop.handle(0).object), UInt32(CROI_EXCEPTION_STATE_HANDLED))
        stop.free()
        guard let again = next(end) else { panic("task state self-test: no second stop") }
        let second = exceptionType(thread)
        Processes.kill(process: made.process)
        again.free()
        while !Processes.info(process: made.process).exited { Scheduler.sleep(until: Clock.now() + 1_000_000) }
        console.write("  task:     first stop ")
        console.write(hex: UInt64(first))
        console.write(", after a switch ")
        console.write(hex: UInt64(second))
        console.write("\n")
        guard second == UInt32(CROI_EXCP_HW_BREAKPOINT) else { panic("task state self-test: breakpoint control") }
        return first == UInt32(CROI_EXCP_HW_BREAKPOINT)
    }
    #endif

    // MARK: Depth

    /// Zircon allows 32 levels of jobs below the root job. Killing a deeper
    /// tree, releasing it and summing its runtime recurse once a level, on a
    /// 16 KiB stack: the limit bounds them all.
    private static func jobDepth() throws(Status) -> Bool {
        let first = try Processes.createJob(parent: Processes.rootJob)
        var leaf = first
        leaf.retain()
        var levels = 1
        var refused = false
        for _ in 0..<2000 {
            do throws(Status) {
                let child = try Processes.createJob(parent: leaf)
                leaf.release()  // its child holds it
                leaf = child
                levels += 1
            } catch {
                refused = (error == .outOfRange)
                break
            }
        }
        Processes.kill(job: first)  // overflowed here without a limit
        let terminated = leaf.signals & Signals.taskTerminated != 0 && first.signals & Signals.taskTerminated != 0
        first.release()
        leaf.release()  // the last: the whole chain goes
        return refused && levels == Int(Processes.rootHeight) && terminated
    }

    /// A job's NO_JOBS and NO_PROCESSES each follow its own kind of child, and
    /// TERMINATED waits for the last of them.
    private static func jobSignals() throws(Status) -> Bool {
        let job = try Processes.createJob(parent: Processes.rootJob)
        defer { job.release() }
        let both = Signals.jobNoJobs | Signals.jobNoProcesses
        guard job.signals & both == both else { return false }
        let child = try Processes.createJob(parent: job)
        guard job.signals & both == Signals.jobNoProcesses else { return false }
        let made = try Processes.create(job: job)
        guard job.signals & both == 0 else { return false }
        Processes.kill(job: job)
        // Killed with every child: terminated, and no new child.
        var refusedNew = false
        do throws(Status) { try Processes.createJob(parent: job).release() } catch { refusedNew = true }
        let ended = job.signals & Signals.taskTerminated != 0 && child.signals & Signals.taskTerminated != 0
        made.vmar.release()
        made.process.release()
        child.release()
        return refusedNew && ended
    }
}
