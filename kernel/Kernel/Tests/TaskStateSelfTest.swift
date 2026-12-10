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
            report("a CPU mask naming no CPU is refused", maskNamingNoCpu())
            let (kept, ended) = try debugged()
            report("a register written at THREAD_STARTING is kept", kept)
            report("a thread of a process killed by a fault is marked killed at THREAD_EXITING", ended)
            report("a job tree has a depth limit", try jobDepth())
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

    /// profile_create's INVALID_ARGS: it refuses an empty mask, not one
    /// of CPUs that don't exist.
    private static func maskNamingNoCpu() -> Bool {
        guard Smp.count < 64 else { return true }
        var info = croi_profile_info_t()
        info.flags = UInt32(CROI_PROFILE_INFO_FLAG_CPU_MASK)
        info.cpu_mask.0 = 1 << 63
        do throws(Status) {
            try Profiles.create(info).release()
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
        registers.r.19 = 0x1234
        #elseif arch(x86_64)
        registers.rbx = 0x1234
        #endif
        try Exceptions.writeState(thread, registers)
        starting.free()

        guard let fault = next(end) else { panic("task state self-test: no fault offered") }
        let seen = try Exceptions.readState(thread)
        #if arch(arm64)
        let kept = seen.r.19 == 0x1234
        #elseif arch(x86_64)
        let kept = seen.rbx == 0x1234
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

    // MARK: Depth

    /// Zircon allows 32 levels below the root job. Killing a deep tree
    /// recurses once a level, on a 16 KiB stack.
    private static func jobDepth() throws(Status) -> Bool {
        let first = try Processes.createJob(parent: Processes.rootJob)
        var leaf = first
        leaf.retain()
        var refused = false
        for _ in 0..<2000 {
            do throws(Status) {
                let child = try Processes.createJob(parent: leaf)
                leaf.release()  // its child holds it
                leaf = child
            } catch {
                refused = true
                break
            }
        }
        Processes.kill(job: first)  // overflows here without a limit
        leaf.release()
        first.release()
        return refused
    }
}
