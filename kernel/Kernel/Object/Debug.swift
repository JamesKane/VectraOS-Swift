import CKernel
import PageTables
import Synchronization

/// Debugging, K13g part 1 (Zircon's task_suspend and suspend tokens,
/// process_read_memory / process_write_memory).
///
/// Suspension: a thread object counts suspensions (`suspendCount`); while
/// it is above 0 the thread parks on its way back to user mode
/// (`UserTraps.leaving`, and before its first entry), its registers in the
/// frame at its kernel stack top, so thread_read/write_state work
/// (`suspended`; ZX_THREAD_SUSPENDED / RUNNING signals). A thread blocked in
/// a syscall that can simply be made again (port_wait and futex_wait,
/// `Syscalls.restartable`) is woken,
/// and the syscall is restarted from user mode (the PC rewound over the
/// syscall instruction, its registers untouched: Zircon's vDSO retries
/// instead, croi's programs call the kernel directly); a pager wait under a
/// user page fault is left the same way and the fault taken again. Other
/// waits (channel_call, exceptions) suspend when they end. A token (type
/// 27, TRANSFER | INSPECT: one resume each) resumes its task when its
/// handle closes. A process counts too: each of its threads is suspended
/// once, threads started meanwhile start suspended.
struct SuspendTokenObject: ~Copyable {
    var header = ObjectHeader(type: .suspendToken)
    /// The task (retained): a thread or a process.
    let task: ObjectPointer

    static var defaultRights: Rights { .transfer | .inspect }
}

enum Debug {
    static var threadSuspended: UInt32 { 1 << 5 }

    /// task_suspend(_token) after the handle's WRITE check.
    static func suspend(_ task: ObjectPointer) throws(Status) -> ObjectPointer {
        let me = Scheduler.current.pointee.object
        switch task.header.type {
        case .thread:
            guard task.address != me else { throw .notSupported }
            try suspend(thread: task)
        case .process:
            if me != 0, ThreadObjectPointer(object: ObjectPointer(address: me)).pointee.process == task {
                throw .notSupported
            }
            try suspend(process: task)
        default:
            throw .wrongType
        }
        task.retain()
        guard let token = Objects.allocate(SuspendTokenObject(task: task)) else {
            resume(task)
            task.release()
            throw .noMemory
        }
        return token
    }

    /// The token's last handle went.
    static func destroyToken(_ object: ObjectPointer) {
        let task = unsafe UnsafePointer<SuspendTokenObject>(bitPattern: UInt(object.address))!.pointee.task
        resume(task)
        task.release()
        Objects.free(object, as: SuspendTokenObject.self)
    }

    private static func resume(_ task: ObjectPointer) {
        if task.header.type == .thread { resume(thread: task) } else { resume(process: task) }
    }

    static func suspend(thread object: ObjectPointer) throws(Status) {
        guard Lifecycle.suspend(object) else { throw .badState }
    }

    static func resume(thread object: ObjectPointer) {
        Lifecycle.resume(object)
    }

    static func suspend(process object: ObjectPointer) throws(Status) {
        guard Lifecycle.suspend(group: object) else { throw .badState }
    }

    static func resume(process object: ObjectPointer) {
        Lifecycle.resume(group: object)
    }

    // MARK: Memory

    /// process_read_memory / process_write_memory after the handle checks:
    /// within the one mapping at `address` (NOT_FOUND if none), clamped to
    /// its end and the VMO's; OUT_OF_RANGE if nothing could move. A write
    /// to a mapping that isn't writable first gives it a private copy
    /// (a snapshot child of its range: Zircon's ForceWritable), so a
    /// breakpoint never reaches the VMO behind it; the vDSO is refused.
    /// Code written is made visible to instruction fetch.
    static func transfer(_ process: ObjectPointer, address: UInt64, buffer: UInt64, size: UInt64,
                         write: Bool) throws(Status) -> UInt64 {
        let record = ProcessPointer(object: process).pointee.aspaceRecord
        var found: Mapping? = nil
        try record.pointee.lock.withLock { () throws(Status) in
            guard !record.pointee.dead else { throw .notFound }
            found = record.mappingLocked(at: address & ~(KernelLayout.pageSize - 1))
            found?.vmo.retain()  // under the lock (review fix: an unmap could free it first)
        }
        guard var mapping = found else { throw .notFound }
        defer { mapping.vmo.release() }
        if write, Vdso.owns(mapping.vmo) { throw .accessDenied }
        if write, !mapping.rights.contains(.write), !mapping.privatized {
            // Only an anonymous VMO has a snapshot to write to; any other
            // (contiguous, physical) would take the write itself.
            guard case .anonymous = mapping.vmo.pointee.kind else { throw .accessDenied }
            let original = mapping.vmo
            mapping = try record.privatize(mapping)  // retained for us
            original.release()
        }
        let vmo = mapping.vmo
        let offset = mapping.offset + (address - mapping.base)
        let end = min(mapping.offset + mapping.size, vmo.pointee.size)
        guard offset < end else { throw .outOfRange }
        let length = min(size, end - offset)
        guard vmo.inPhysmap, vmo.pointee.cache == .cached else { throw .badState }
        var done: UInt64 = 0, faults = 0
        while done < length {
            let at = offset + done
            if write { try Pagers.ensureWritable(vmo, at, ahead: length - done) } else { try Pagers.ensure(vmo, at, readAhead: length - done) }
            // Copied under the page's owner's lock (K14h, VmoUserCopy).
            let chunk = min(length - done, KernelLayout.pageSize - at % KernelLayout.pageSize)
            switch write ? VmoUserCopy.write(vmo, at, from: buffer + done, chunk)
                         : VmoUserCopy.read(vmo, at, to: buffer + done, chunk) {
            case .copied:
                done += chunk
                faults = 0
            case .absent where !write && vmo.readsAsZero(at):  // a zero interval (K14k)
                guard VmoUserCopy.zeros(to: buffer + done, chunk) == .copied else { throw .invalidArgs }
                done += chunk
            case .absent:
                do throws(Status) {
                    try VmoUserCopy.commit(vmo, at)
                } catch {
                    throw error == .notFound || error == .outOfRange ? error : .noMemory
                }
            case .faulted:
                faults += 1
                guard faults < VmoUserCopy.attempts, VmoUserCopy.pageIn(buffer + done, chunk, write: !write) else {
                    throw .invalidArgs
                }
            }
        }
        if write, mapping.rights.contains(.execute) {
            try? Vmo.withBorrowed(vmo) { (v: borrowing Vmo) throws(VmError) in
                try v.syncInstructions(offset: offset, size: length)
            }
        }
        return length
    }
}

// MARK: The world of lib/tasklife

/// Suspension and killing (lib/tasklife/TaskLife.swift) over the kernel's
/// thread and process objects and scheduler threads.
typealias Lifecycle = TaskLife<KernelTasks>

enum KernelTasks: TaskWorld {
    typealias Object = ObjectPointer
    typealias Runner = ThreadPointer
    typealias Group = ObjectPointer

    private static func thread(_ object: ObjectPointer) -> ThreadObjectPointer { ThreadObjectPointer(object: object) }

    static func withObjectLock<R>(_ object: ObjectPointer, _ body: () -> R) -> R {
        object.header.lock.withLock { body() }
    }
    static func isDead(_ object: ObjectPointer) -> Bool { thread(object).pointee.state == .dead }
    static func suspendCount(_ object: ObjectPointer) -> Int {
        thread(object).pointee.suspendCount.load(ordering: .acquiring)
    }
    static func addSuspendCount(_ object: ObjectPointer, _ delta: Int) -> Int {
        thread(object).pointee.suspendCount.wrappingAdd(delta, ordering: .acquiringAndReleasing).newValue
    }
    static func heldByGroup(_ object: ObjectPointer) -> Bool { thread(object).pointee.heldByProcess }
    static func setHeldByGroup(_ object: ObjectPointer, _ held: Bool) { thread(object).pointee.heldByProcess = held }
    static func runner(_ object: ObjectPointer) -> ThreadPointer? {
        let address = thread(object).pointee.thread
        return address == 0 ? nil : ThreadPointer(address: address)
    }
    static func setRunner(_ object: ObjectPointer, _ runner: ThreadPointer?) {
        thread(object).pointee.thread = runner?.address ?? 0
    }
    static func setDead(_ object: ObjectPointer) { thread(object).pointee.state = .dead }
    static func killed(_ object: ObjectPointer) -> Bool { thread(object).pointee.killed }
    static func setKilled(_ object: ObjectPointer) { thread(object).pointee.killed = true }
    static func setSuspended(_ object: ObjectPointer, _ suspended: Bool) { thread(object).pointee.suspended = suspended }
    static func showSuspended(_ object: ObjectPointer) {
        object.updateSignalsLocked(clear: Signals.threadRunning, set: Debug.threadSuspended)
    }
    static func showResumed(_ object: ObjectPointer, killed: Bool) {
        object.updateSignalsLocked(clear: Debug.threadSuspended, set: killed ? 0 : Signals.threadRunning)
    }

    static func withSchedulerLock<R>(_ body: () -> R) -> R { Scheduler.locked { body() } }
    static func killPending(_ runner: ThreadPointer) -> Bool { runner.pointee.killPending }
    static func setKillPending(_ runner: ThreadPointer) { runner.pointee.killPending = true }
    static func suspendPending(_ runner: ThreadPointer) -> Bool { runner.pointee.suspendPending }
    static func setSuspendPending(_ runner: ThreadPointer, _ pending: Bool) { runner.pointee.suspendPending = pending }
    static func restart(_ runner: ThreadPointer) -> Restart { runner.pointee.restart }
    static func setRestart(_ runner: ThreadPointer, _ restart: Restart) { runner.pointee.restart = restart }
    static func inInterruptibleWait(_ runner: ThreadPointer) -> Bool {
        runner.pointee.state == .blocked && runner.pointee.interruptible
    }
    static func runningElsewhere(_ runner: ThreadPointer) -> Bool {
        runner.pointee.state == .running && runner.pointee.cpu != Int(Cpu.current)
    }
    static func endWait(_ runner: ThreadPointer) { Scheduler.endWait(runner) }
    static func preempt(_ runner: ThreadPointer) { Scheduler.requestPreemption(on: runner.pointee.cpu) }
    static func wakeParked(_ object: ObjectPointer) { _ = Scheduler.wakeAll(thread(object).pointee.suspendQueue) }

    static func object(of me: ThreadPointer) -> ObjectPointer? {
        me.pointee.object == 0 ? nil : ObjectPointer(address: me.pointee.object)
    }
    static func park(on object: ObjectPointer) {
        _ = Scheduler.block(on: thread(object).pointee.suspendQueue, deadline: UInt64(Int64.max), interruptible: true)
    }
    static func enableInterrupts(_ me: ThreadPointer) { arch_interrupts_enable() }
    static func disableInterrupts(_ me: ThreadPointer) { _ = arch_interrupts_save() }

    static func withGroupLock<R>(_ group: ObjectPointer, _ body: () -> R) -> R { group.header.lock.withLock { body() } }
    static func isAlive(_ group: ObjectPointer) -> Bool {
        let state = ProcessPointer(object: group).pointee.state
        return state == .initial || state == .running
    }
    static func groupSuspendCount(_ group: ObjectPointer) -> Int { ProcessPointer(object: group).pointee.suspendCount }
    static func setGroupSuspendCount(_ group: ObjectPointer, _ count: Int) {
        ProcessPointer(object: group).pointee.suspendCount = count
    }
    static func forEachThread(_ group: ObjectPointer, if decide: () -> Bool, _ body: (ObjectPointer) -> Void) {
        let process = ProcessPointer(object: group)
        var threads = UniqueArray<UInt64>()
        group.header.lock.withLock {
            guard decide() else { return }
            for i in 0..<process.pointee.threads.count {
                let t = ObjectPointer(address: process.pointee.threads[i])
                if t.tryRetain() { threads.append(t.address) }
            }
        }
        for i in 0..<threads.count {
            let t = ObjectPointer(address: threads[i])
            body(t)
            t.release()
        }
    }
}
