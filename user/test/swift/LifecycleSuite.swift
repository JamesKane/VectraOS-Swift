import CroiRuntime
import Synchronization

/// Suspending and killing where they raced (lib/tasklife, whose model
/// checks every order; these run the kernel's own). Run with the objects
/// suite.
enum LifecycleChecks {
    static func run() {
        twoSuspenders()
        killedWhileStarting()
        suspendedCopyingAPacket()
        suspendedAsItWaits()
        stoppedWhenItSaysSo()
    }

    /// A thread showing SUSPENDED is stopped and its registers readable,
    /// though it was resumed a moment before and may not have woken.
    static func stoppedWhenItSaysSo() {
        running.store(false, ordering: .releasing)
        let computing = Thread(computes, 0)
        // In user mode first: one parked before it gets there has no
        // registers to read.
        while !running.load(ordering: .acquiring) { Sys.sleep(100_000) }
        var registers = croi_thread_state_general_regs_t()
        let end = Sys.now() + 1_000_000_000
        var round: UInt64 = 0
        while Sys.now() < end {
            let first = suspendToken(computing.handle)
            check(Port.signals(of: computing.handle, suspended, deadline: Sys.now() + 500_000_000) & suspended != 0,
                  "suspended")
            _ = croi_handle_close(first)
            let until = Sys.now() + (round % 40) * 500
            while Sys.now() < until {}
            round += 1
            let second = suspendToken(computing.handle)
            check(Port.signals(of: computing.handle, suspended, deadline: Sys.now() + 500_000_000) & suspended != 0,
                  "suspended again")
            let read = Sys.call(CROI_SYS_THREAD_READ_STATE, computing.handle.arg, UInt64(CROI_THREAD_STATE_GENERAL_REGS),
                                Sys.address(&registers), UInt64(MemoryLayout<croi_thread_state_general_regs_t>.size))
            _ = croi_handle_close(second)
            guard read == 0 else { return check(read, is: 0, "its registers, SUSPENDED showing") }
        }
        check(Sys.call(CROI_SYS_TASK_KILL, computing.handle.arg), is: 0, "killing it")
        computing.join()
    }

    /// Those that make processes, for which the objects suite lends its job.
    static func run(processesIn job: borrowing Handle) {
        processSuspendedBeforeItStarts(in: job)
        suspendedInASuspendedProcess(in: job)
        startedSuspendedIsNotRunning(in: job)
    }

    /// A thread started into a suspended process shows SUSPENDED, not
    /// RUNNING too. The start rarely loses that race (the kernel that had
    /// the fault passed this): it checks the usual order only.
    static func startedSuspendedIsNotRunning(in job: borrowing Handle) {
        let running = UInt32(CROI_THREAD_RUNNING)
        for _ in 0..<5 {
            let it = unstarted(in: job)
            let token = suspendToken(it.process)
            check(Sys.call(CROI_SYS_PROCESS_START, it.process.arg, it.thread.arg, 0x1000, 0), is: 0, "started")
            check(Port.signals(of: it.thread, suspended, deadline: Sys.now() + 2_000_000_000) & suspended != 0,
                  "it parks")
            let both = Port.signals(of: it.thread, running) & running
            _ = croi_handle_close(token)
            check(ends(it.process, within: 2_000_000_000), "it runs once resumed")
            guard both == 0 else { return check(false, "SUSPENDED, so not RUNNING") }
        }
    }

    /// A process of one thread that faults as soon as it runs, which ends
    /// it. `between` runs after the process is made and before the thread.
    static func unstarted(in job: borrowing Handle, _ between: (borrowing Handle) -> Void = { _ in })
        -> ObjectSuite.Debuggee
    {
        let name: StaticString = "unstarted"
        var process: UInt32 = 0, vmar: UInt32 = 0, thread: UInt32 = 0
        check(unsafe Sys.call(CROI_SYS_PROCESS_CREATE, job.arg, UInt64(UInt(bitPattern: name.utf8Start)), 9, 0,
                              Sys.address(&process), Sys.address(&vmar)) == 0, "a process")
        _ = Handle(adopting: vmar)
        let made = Handle(adopting: process)
        between(made)
        check(unsafe Sys.call(CROI_SYS_THREAD_CREATE, made.arg, UInt64(UInt(bitPattern: name.utf8Start)), 9, 0,
                              Sys.address(&thread)) == 0, "its thread")
        return ObjectSuite.Debuggee(process: made, thread: Handle(adopting: thread))
    }

    static func ends(_ process: borrowing Handle, within time: UInt64) -> Bool {
        let terminated = UInt32(CROI_SIGNAL_TASK_TERMINATED)
        return Port.signals(of: process, terminated, deadline: Sys.now() + time) & terminated != 0
    }

    static func suspendToken(_ task: borrowing Handle) -> UInt32 {
        var token: UInt32 = 0
        check(Sys.call(CROI_SYS_TASK_SUSPEND, task.arg, Sys.address(&token)), is: 0, "a suspension")
        return token
    }

    /// A process suspended before it starts runs once resumed.
    static func processSuspendedBeforeItStarts(in job: borrowing Handle) {
        let it = unstarted(in: job)
        let token = suspendToken(it.process)
        check(Sys.call(CROI_SYS_PROCESS_START, it.process.arg, it.thread.arg, 0x1000, 0), is: 0, "started")
        check(!ends(it.process, within: 50_000_000), "it doesn't run while suspended")
        _ = croi_handle_close(token)
        check(ends(it.process, within: 2_000_000_000), "it runs once resumed")
    }

    /// A thread's own suspension outlasts its process's, though the thread
    /// was made while the process was suspended.
    static func suspendedInASuspendedProcess(in job: borrowing Handle) {
        var processToken: UInt32 = 0
        let it = unstarted(in: job) { processToken = suspendToken($0) }
        let threadToken = suspendToken(it.thread)
        _ = croi_handle_close(processToken)
        check(Sys.call(CROI_SYS_PROCESS_START, it.process.arg, it.thread.arg, 0x1000, 0), is: 0, "started")
        check(!ends(it.process, within: 50_000_000), "the thread's own suspension holds")
        _ = croi_handle_close(threadToken)
        check(ends(it.process, within: 2_000_000_000), "it runs once that is gone")
    }

    /// A suspension arriving just before a wait begins ends it too. Each
    /// resume makes the waiter's port_wait again, so the next suspension
    /// can land anywhere on its way in.
    static func suspendedAsItWaits() {
        let port = Port()
        waitPort = port.handle.raw
        let waiter = Thread(waitsForEver, 0)
        let end = Sys.now() + 1_000_000_000
        var round: UInt64 = 0
        while Sys.now() < end {
            let until = Sys.now() + (round % 40) * 500
            while Sys.now() < until {}
            round += 1
            var token: UInt32 = 0
            check(Sys.call(CROI_SYS_TASK_SUSPEND, waiter.handle.arg, Sys.address(&token)), is: 0, "suspending a waiter")
            let seen = Port.signals(of: waiter.handle, suspended, deadline: Sys.now() + 500_000_000) & suspended
            _ = croi_handle_close(token)
            guard seen != 0 else { return check(false, "a suspension ends a wait about to begin") }
        }
        check(Sys.call(CROI_SYS_TASK_KILL, waiter.handle.arg), is: 0, "killing the waiter")
        waiter.join()
    }

    /// A port_wait that has taken its packet isn't made again for a
    /// suspension, though its copy out waits for a pager: the packet would
    /// be lost.
    static func suspendedCopyingAPacket() {
        let page: UInt64 = 4096
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let requests = Port()
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, requests.handle.arg, 1, page, Sys.address(&raw)),
              is: 0, "a pager VMO")
        let paged = Handle(adopting: raw)
        let buffer = Mapping(paged, length: page)
        let port = Port()
        var packet = croi_port_packet_t()
        packet.key = 77
        check(Sys.call(CROI_SYS_PORT_QUEUE, port.handle.arg, Sys.address(&packet), 1), is: 1, "a packet queued")
        waitPort = port.handle.raw
        waitResult = 0
        let waiter = Thread(waitsInto, buffer.address)
        check(requests.next(deadline: Sys.now() + 5_000_000_000) != nil, "the copy out asks the pager")
        var token: UInt32 = 0
        check(Sys.call(CROI_SYS_TASK_SUSPEND, waiter.handle.arg, Sys.address(&token)), is: 0, "suspending the waiter")
        // Not until the call is over.
        _ = Port.signals(of: waiter.handle, suspended, deadline: Sys.now() + 100_000_000)
        let aux = Handle(vmo: page)
        check(Sys.call(CROI_SYS_PAGER_SUPPLY_PAGES, pager.arg, paged.arg, 0, page, aux.arg, 0), is: 0, "the pager answers")
        check(Port.signals(of: waiter.handle, suspended, deadline: Sys.now() + 2_000_000_000) & suspended != 0,
              "suspended once the call is over")
        _ = croi_handle_close(token)
        waiter.join()
        let key = unsafe UnsafePointer<croi_port_packet_t>(bitPattern: UInt(buffer.address))!.pointee.key
        check(waitResult == 1 && key == 77, "the packet arrives")
    }

    static var suspended: UInt32 { UInt32(CROI_THREAD_SUSPENDED) }

    /// A suspension takes effect though another task suspends and resumes
    /// the same thread all the while.
    static func twoSuspenders() {
        let computing = Thread(computes, 0)
        otherDone = false
        let other = Thread(suspendsAndResumes, computing.handle.arg)
        // For a time, not a count: it takes some hundreds of rounds, and the
        // deadline is short, or a later timer tick makes up for a lost one.
        let end = Sys.now() + 3_000_000_000
        while Sys.now() < end {
            var token: UInt32 = 0
            check(Sys.call(CROI_SYS_TASK_SUSPEND, computing.handle.arg, Sys.address(&token)), is: 0, "a suspension")
            check(Port.signals(of: computing.handle, suspended, deadline: Sys.now() + 500_000_000) & suspended != 0,
                  "a suspension takes effect beside another task's")
            _ = croi_handle_close(token)
        }
        otherDone = true
        other.join()
        check(Sys.call(CROI_SYS_TASK_KILL, computing.handle.arg), is: 0, "killing the computing thread")
        computing.join()
    }

    /// A thread killed as it starts ends, though it computes for ever. The
    /// window is too small to be sure of hitting (the kernel that had the
    /// fault passed this): lib/tasklife's model is what holds the order.
    static func killedWhileStarting() {
        for round in 0..<200 {
            let thread = Thread(computes, 0)
            let until = Sys.now() + UInt64(round % 20) * 1000
            while Sys.now() < until {}
            check(Sys.call(CROI_SYS_TASK_KILL, thread.handle.arg), is: 0, "killing a starting thread")
            check(thread.ended(by: Sys.now() + 2_000_000_000), "a thread killed as it starts ends")
            thread.join()
        }
    }
}

private nonisolated(unsafe) var otherDone = false
private nonisolated(unsafe) var computed: UInt64 = 0

private nonisolated(unsafe) var waitPort: UInt32 = 0
private nonisolated(unsafe) var waitResult: Int64 = 0

private func waitsInto(_ buffer: UInt64) {
    waitResult = Sys.call(CROI_SYS_PORT_WAIT, UInt64(waitPort), Sys.now() + 2_000_000_000, buffer, 1, 0)
    Thread.exit()
}

private func waitsForEver(_: UInt64) {
    var packet = croi_port_packet_t()
    _ = Sys.call(CROI_SYS_PORT_WAIT, UInt64(waitPort), UInt64(Int64.max), Sys.address(&packet), 1, 0)
    Thread.exit()
}

private let running = Atomic<Bool>(false)

private func computes(_: UInt64) {
    running.store(true, ordering: .releasing)
    while true { computed &+= 1 }
}

private func suspendsAndResumes(_ target: UInt64) {
    while !otherDone {
        var token: UInt32 = 0
        if Sys.call(CROI_SYS_TASK_SUSPEND, target, Sys.address(&token)) == 0 { _ = croi_handle_close(token) }
    }
    Thread.exit()
}
