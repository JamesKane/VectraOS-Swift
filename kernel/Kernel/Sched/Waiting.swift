import CKernel

/// Blocking, waking and timeouts. Called with the scheduler lock
/// held, but for `locked` and the timeout's callback, which take it.
extension Scheduler {
    // MARK: Waiting (scheduler lock held, through `locked`)

    /// Runs `body` with the scheduler lock held and interrupts masked.
    /// `body` may block (`block`); the lock is held again when it resumes.
    ///
    /// Leaving it is a preemption point when the caller had interrupts on:
    /// a wakeup or profile change in `body` may have made another thread
    /// on this CPU more deserving.
    static func locked<R>(_ body: () -> R) -> R {
        let preemptible = arch_interrupts_enabled()
        let saved = arch_interrupts_save()
        lock.lockMasked()
        let result = body()
        cancelTimeout()  // unlocks
        if preemptible { preemptIfRequested() }
        arch_interrupts_restore(saved)
        return result
    }

    /// Blocks the running thread on `queue` (nil: no queue, only the
    /// deadline wakes it) until woken or until `deadline`. Lock held.
    /// `leeway`: the wait may time out up to this long after `deadline`
    /// (never before), so that timers coalesce; none for a deadline thread.
    static func block(on queue: QueuePointer?, deadline: UInt64, leeway: UInt64 = 0,
                      interruptible: Bool = false) -> Thread.WaitResult {
        let me = Int(Cpu.current)
        let thread = cpus[me].current!
        guard !thread.pointee.isIdle else { panic("sched: the idle thread blocked") }
        // A user-facing wait (syscalls) ends when its thread is killed.
        if Lifecycle.endsAtOnce(thread, interruptible: interruptible) { return .interrupted }
        // A borrowed context (ext 5, K14e) is held until the thread blocks.
        if thread.pointee.borrowing { giveBack(thread, Clock.now()) }
        // A lent profile (ext 5) lasts until the thread blocks again.
        if thread.pointee.lent != nil {
            thread.pointee.lent = nil
            let profile = computeEffective(thread)
            if profile != thread.pointee.effective {
                let now = Clock.now()
                charge(thread, me, now)
                setProfile(thread, profile, now)
            }
        }
        thread.pointee.interruptible = interruptible
        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_BLOCK), deadline)
        thread.pointee.state = .blocked
        thread.pointee.waitResult = .woken
        thread.pointee.waitQueue = queue
        if let queue {
            thread.pointee.queueKey = thread.pointee.effective.waitKey
            queue.pointee.push(thread)
            if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }  // lend it our profile
        }
        // Waiting again for the same deadline (a condition loop) keeps the
        // timer already armed, and with it the generation it checks.
        // Zircon's ZX_TIME_INFINITE is INT64_MAX: as good as never, and
        // no timer (each one held a slot in the CPU's queue for good).
        let never = deadline >= UInt64(Int64.max)
        if never || !thread.pointee.timeoutArmed || thread.pointee.timeoutDeadline != deadline {
            dropTimeout(thread)
            thread.pointee.waitGeneration &+= 1
            if !never {
                let slack = leeway == 0 || thread.pointee.effective.discipline == .deadline ? 0 : leeway
                Timers.arm(thread.timeoutNode, deadline: deadline, slack: slack, timeoutFired, thread.address,
                           context: thread.pointee.waitGeneration)
                thread.pointee.timeoutArmed = true
                thread.pointee.timeoutCpu = me
                thread.pointee.timeoutDeadline = deadline
            }
        }
        switchAway()
        return thread.pointee.waitResult
    }

    /// Takes a blocked thread off the queue it waits on, if any; the
    /// queue's owner no longer inherits from it. Lock held.
    private static func leaveWaitQueue(_ thread: ThreadPointer) {
        guard let queue = thread.pointee.waitQueue else { return }
        queue.pointee.remove(thread)
        thread.pointee.waitQueue = nil
        if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
    }

    /// Marks `thread` killed (lib/tasklife). Lock held.
    static func interrupt(_ thread: ThreadPointer) { Lifecycle.interrupt(thread) }

    /// Ends a blocked thread's interruptible wait (.interrupted). Lock held.
    static func endWait(_ thread: ThreadPointer) {
        leaveWaitQueue(thread)
        thread.pointee.waitResult = .interrupted
        makeReady(thread)
    }

    /// Takes the first thread off `queue`, has `prepare` see to it, and makes
    /// it ready. Lock held.
    @inline(__always)
    private static func wakeFirst(_ queue: QueuePointer, _ prepare: (ThreadPointer) -> Void) -> Bool {
        guard let thread = queue.pointee.pop() else { return false }
        thread.pointee.waitQueue = nil
        prepare(thread)
        makeReady(thread)
        if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
        return true
    }

    /// Wakes the first thread on `queue`. Lock held.
    @discardableResult
    static func wakeOne(_ queue: QueuePointer) -> Bool {
        wakeFirst(queue) { _ in }
    }

    /// Wakes every thread on `queue`. Lock held.
    @discardableResult
    static func wakeAll(_ queue: QueuePointer) -> Int {
        var woken = 0
        while wakeOne(queue) { woken += 1 }
        return woken
    }

    /// Wakes the first thread on `queue`, lending it `lending` (K10c, ext
    /// 5): it runs on that deadline from now until it next blocks, as a
    /// channel_call server runs on its caller's. Lock held.
    @discardableResult
    static func wakeOne(_ queue: QueuePointer, lending: Profile?) -> Bool {
        guard let lending else { return wakeOne(queue) }
        return wakeFirst(queue) { thread in
            thread.pointee.lent = lending
            let profile = computeEffective(thread)
            if profile != thread.pointee.effective { setProfile(thread, profile, Clock.now()) }  // a period from now
        }
    }

    /// Wakes the first thread on `queue` (a port's, for an interrupt
    /// packet), running on `context` at once (ext 5, K14e) if it has
    /// budget left this period and nobody holds it; otherwise on its own
    /// profile. Lock held.
    @discardableResult
    static func wakeOne(_ queue: QueuePointer, handingOff context: SchedContextPointer) -> Bool {
        wakeFirst(queue) { thread in
            if context.pointee.borrower == nil, !thread.pointee.borrowing { borrow(context, for: thread, Clock.now()) }
        }
    }

    private static let timeoutFired: Timers.Callback = { address, generation in
        let thread = ThreadPointer(address: address)
        lock.lockMasked()  // a timer callback: interrupts are masked
        // This wait's timer is gone now, whatever the thread is doing: if
        // it was woken first and blocks again for the same deadline, it
        // must arm a new one (keeping this id lost the timeout for good).
        if thread.pointee.waitGeneration == generation { thread.pointee.timeoutArmed = false }
        if thread.pointee.state == .blocked, thread.pointee.waitGeneration == generation {
            leaveWaitQueue(thread)
            thread.pointee.waitResult = .timedOut
            makeReady(thread)
        }
        lock.unlockMasked()
    }

    /// Forgets a thread's armed timeout, wherever it was armed. One that
    /// already fired on another CPU may have a callback on its way there
    /// (waiting for this lock): `cancelTimeout` waits it out. On this CPU a
    /// fired timer's callback has finished. Lock held.
    private static func dropTimeout(_ thread: ThreadPointer) {
        guard thread.pointee.timeoutArmed else { return }
        thread.pointee.timeoutArmed = false
        let cpu = thread.pointee.timeoutCpu
        if !Timers.cancel(thread.timeoutNode, on: cpu), cpu != Int(Cpu.current) {
            thread.pointee.timeoutStragglers |= 1 << UInt64(cpu)
        }
    }

    /// Cancels the running thread's timeout and drops the lock (held on
    /// entry, interrupts masked): a timer callback running after its thread
    /// is freed would touch freed memory. A callback still on its way on
    /// another CPU is waited out by IPI once the lock is dropped (it needs
    /// the lock to finish).
    private static func cancelTimeout() {
        let me = Int(Cpu.current)  // afresh: `body` may have switched CPUs
        guard let thread = cpus[me].current else {
            lock.unlockMasked()
            return
        }
        dropTimeout(thread)
        var stragglers = thread.pointee.timeoutStragglers
        thread.pointee.timeoutStragglers = 0
        lock.unlockMasked()
        while stragglers != 0 {
            let cpu = stragglers.trailingZeroBitCount
            stragglers &= stragglers - 1
            Ipi.call(onCpu: cpu, timerBarrier, 0)
        }
    }

    /// Nothing: an IPI is taken with interrupts on, so after the timer
    /// interrupt (and its callbacks) on that CPU has finished.
    private static let timerBarrier: Ipi.Function = { _ in }
}
