import CKernel
import Fmt
import Synchronization

/// One CPU's scheduling state (scheduler lock).
struct CpuScheduler {
    var current: ThreadPointer?
    var idle: ThreadPointer?
    /// The thread just switched away from, for `finishSwitch`.
    var previous: ThreadPointer?
    /// Runnable threads: fair by virtual runtime, deadline by absolute
    /// deadline, and deadline threads waiting for their next period.
    var fair = QueueHead()
    var deadline = QueueHead()
    var throttled = QueueHead()
    /// Takes threads (its idle thread exists).
    var ready = false
    /// The running thread's slice or budget timer, 0 when none is armed.
    var sliceTimer: UInt32 = 0
    /// The user address space whose tables are loaded here, if any.
    var activeAspace: UserAspacePointer?
    /// The PKRU loaded here (amd64 with PKU).
    var pkru: UInt32 = 0
    /// The user FS and GS bases loaded here (amd64; see Thread.tls).
    var tls: UInt64 = 0
    var gs: UInt64 = 0
    /// A thread's hardware debug state is loaded here (K13g).
    var debugLoaded = false
    /// Wakes the CPU when the first throttled thread's period starts.
    var eligibilityTimer: UInt32 = 0
    var eligibilityAt: UInt64 = 0
    /// Never decreases; woken fair threads start near it.
    var minVruntime: UInt64 = 0
    /// Processing rate, 1024 = the reference (biggest) core.
    var capacity: UInt64 = 1024
    /// The capacity its core type gives it, which `setScale` scales.
    var ownCapacity: UInt64 = 1024
    /// Reservation tag (ext 8): 0, or the only tag whose threads run here.
    var reservation: UInt32 = 0
    /// Admitted deadline utilization in this CPU's own time.
    var admitted: UInt64 = 0
    /// Published for the power service (KP): how long this CPU may take
    /// to wake without breaking an admitted deadline, and the fraction of
    /// its capacity admitted work needs (SchedScale.one = all of it).
    var wakeLatencyBound: UInt64 = .max
    var frequencyFloor: UInt64 = 0
    var switches: UInt64 = 0
    /// Kicks that sent no IPI because this CPU was polling (dump).
    var kicksToPoller: UInt64 = 0

    var hasRunnable: Bool { !fair.isEmpty || !deadline.isEmpty }
    var queuedCount: Int { fair.count + deadline.count + throttled.count }
}

/// Kernel threads on per-CPU run queues: fair (weighted virtual runtime)
/// plus deadline (EDF over CBS reservations), Zircon's two disciplines.
///
/// Mechanism (K3a): one scheduler lock, switching, blocking with timeouts,
/// wakeup placement and preemption. Policy (K3c):
/// - An eligible deadline thread runs before any fair one, earliest
///   absolute deadline first. Its budget is charged in capacity-scaled
///   time; when it runs out the thread waits for its next period
///   (throttled), and the context counts an overrun (ext 3).
/// - Fair threads run in order of virtual runtime (ns used x 1024 /
///   weight), each for a slice of the target latency in proportion to its
///   weight, at least the minimum granularity.
/// - Deadline reservations are admitted on one CPU, with a reason when
///   refused (ext 4), and never migrate. CPUs can be reserved for a tag
///   (ext 8).
/// - Priority inheritance carries profiles (Zircon's rules).
///
/// Locking: one global lock (Zircon's thread_lock) protects every thread
/// record, run queue, wait queue and context. It is taken with interrupts
/// masked and handed across a context switch: the thread that resumes
/// releases it (`finishSwitch`). Never hold another spinlock while taking
/// it, and never send a waiting IPI (`Ipi.call`) while holding it, since
/// the target may be spinning on it with interrupts masked.
///
/// Preemption: a request sets this CPU's bit in `preemptPending` (slice or
/// budget expiry, a period starting, a wakeup that should run first, a
/// reschedule IPI). It is acted on when an interrupt returns, or when a
/// `locked` section ends with interrupts on.
enum Scheduler {
    static let lock = SpinLock()
    static var targetLatency: UInt64 { 16_000_000 }      // ns (Zircon's default)
    static var minimumGranularity: UInt64 { 750_000 }    // ns
    /// Admitted deadline utilization per CPU stays below this, leaving
    /// room for fair threads and interrupts.
    static var admissionBound: UInt64 { SchedScale.one * 85 / 100 }

    nonisolated(unsafe) private static var cpus = InlineArray<64, CpuScheduler>(repeating: CpuScheduler())
    private static let preemptPending = Atomic<UInt64>(0)
    /// CPUs whose idle loop is polling `preemptPending` instead of halting:
    /// a wakeup there needs no IPI (Linux's polling idle; haltpoll).
    private static let pollingCpus = Atomic<UInt64>(0)
    /// How long an idle CPU polls before it halts (ns): `croi.idle_poll_us=`,
    /// by default 200 µs under a hypervisor, where an IPI to a halted vCPU
    /// costs VM exits on both sides (measured ~4 µs of a 6 µs wake under
    /// KVM without APIC virtualization), and 0 on hardware (MWAIT later).
    nonisolated(unsafe) private(set) static var idlePollWindow: UInt64 = 0
    /// Dead detached threads awaiting `reapZombies`.
    nonisolated(unsafe) private static var zombies = QueueHead()
    /// Threads waiting in `join` (woken whenever a joinable thread dies).
    nonisolated(unsafe) private static var exitWaiters = QueuePointer(address: 0)
    /// Process teardowns waiting for their exited threads to leave the
    /// address space (`waitForLeavers`); woken as each dead thread's CPU
    /// finishes switching away from it.
    nonisolated(unsafe) private static var leaverWaiters = QueuePointer(address: 0)
    private static let started = Atomic<Bool>(false)
    /// Thread records allocated and not yet freed (idle threads included).
    static let threadCount = Atomic<Int>(0)
    /// Every thread record, linked through `allNext` (scheduler lock).
    nonisolated(unsafe) private static var allThreads: ThreadPointer?
    nonisolated(unsafe) private static var nextTraceId: UInt32 = 0
    /// CPUs whose capacity or power hints changed and aren't in the shared
    /// pages yet (published once the scheduler lock is dropped).
    nonisolated(unsafe) private static var publishPending: UInt64 = 0
    /// Every scheduling context, linked through `next`.
    nonisolated(unsafe) private static var contexts: SchedContextPointer?

    // MARK: Bring-up

    /// The boot CPU: the code running now becomes the "bootstrap" thread
    /// (it may block, unlike an idle thread), and CPU 0 gets an idle thread.
    /// Every CPU's capacity starts from its core type.
    static func initializeBootCpu(stack: StackRange) {
        exitWaiters = QueuePointer.allocate()
        leaverWaiters = QueuePointer.allocate()
        idlePollWindow = (BootOptions.number(after: "croi.idle_poll_us=") ?? (underHypervisor ? 200 : 0)) * 1000
        var estimates = InlineArray<64, UInt64>(repeating: 1024)
        var biggest: UInt64 = 1
        for cpu in 0..<Smp.count {
            estimates[cpu] = CoreCapacity.estimate(coreType: CpuTopologies.topology(cpu).coreType)
            biggest = max(biggest, estimates[cpu])
        }
        let bootstrap = makeRecord(name: "bootstrap", stack: stack, ownsStack: false, entry: nil, argument: 0,
                                   isIdle: false, priority: Thread.defaultPriority, affinity: allCpus, cpu: 0)
        bootstrap.pointee.state = .running
        bootstrap.pointee.detached = true
        bootstrap.pointee.cpusSeen = 1
        let idleStack: StackRange
        do throws(VmError) {
            idleStack = try KernelStack().keepForever()
        } catch {
            panic("sched: no memory for an idle stack")
        }
        let idle = makeRecord(name: "idle", stack: idleStack, ownsStack: false, entry: idleEntry, argument: 0,
                              isIdle: true, priority: 0, affinity: 1, cpu: 0)
        idle.pointee.savedSp = arch_thread_prepare(idleStack.top, idle.address)
        let saved = arch_interrupts_save()
        lock.lockMasked()
        for cpu in 0..<Smp.count {
            cpus[cpu].capacity = max(1, estimates[cpu] * SchedScale.capacityOne / biggest)
            cpus[cpu].ownCapacity = cpus[cpu].capacity
        }
        cpus[0].current = bootstrap
        unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!.pointee.traceThread = bootstrap.pointee.traceId
        cpus[0].idle = idle
        cpus[0].ready = true
        bootstrap.pointee.runStart = Clock.now()
        lock.unlockMasked()
        arch_interrupts_restore(saved)
        started.store(true, ordering: .releasing)
    }

    /// A secondary CPU: the code running now becomes its idle thread.
    static func becomeIdle(stack: StackRange) -> Never {
        let me = Int(Cpu.current)
        let idle = makeRecord(name: "idle", stack: stack, ownsStack: false, entry: nil, argument: 0,
                              isIdle: true, priority: 0, affinity: 1 << UInt64(me), cpu: me)
        idle.pointee.state = .running
        _ = arch_interrupts_save()
        lock.lockMasked()
        cpus[me].current = idle
        cpus[me].idle = idle
        cpus[me].ready = true
        lock.unlockMasked()
        idleLoop()
    }

    private static let idleEntry: Thread.Entry = { _ in
        _ = arch_interrupts_save()
        idleLoop()
    }

    /// Runs whatever is runnable here, frees dead threads, and otherwise
    /// waits for an interrupt. Interrupts stay masked except while waiting.
    private static func idleLoop() -> Never {
        let me = Int(Cpu.current)
        while true {
            // Freeing a dead thread's stack unmaps kernel memory, which
            // waits for TLB shootdowns while holding vmLock: reap with
            // interrupts on, or two reaping CPUs deadlock (one holds the
            // lock waiting for the other's acknowledgement, the other
            // spins on the lock with interrupts masked).
            arch_interrupts_enable()
            reapZombies()
            _ = arch_interrupts_save()
            lock.lockMasked()
            refreshEligibility(me, Clock.now())
            // Idle and woken: waiting work elsewhere is ours to take.
            if !cpus[me].hasRunnable, let stolen = steal(me) { enqueue(stolen, on: me, Clock.now()) }
            // Loop: coming back here, `finishSwitch` may have just made a
            // thread ready on this CPU (a joiner woken by an exit), with
            // only a local request and no IPI to end the wait below.
            while cpus[me].hasRunnable {
                switchAway()
                refreshEligibility(me, Clock.now())
            }
            lock.unlockMasked()
            let percpu = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!
            // Before polling too: it takes interrupts, and a cancelled
            // timer's stale deadline would be one.
            Timers.settle()
            let waiting = Clock.now()
            unsafe percpu.pointee.stats.idleSince = waiting
            if idlePollWindow != 0, poll(me) {
                unsafe percpu.pointee.stats.idleSince = 0
                unsafe percpu.pointee.stats.idleTime += Clock.now() - waiting
                continue
            }
            // A wakeup aimed here after the check above sends an IPI, and a
            // throttled thread's period start has a timer: either ends the
            // wait. Settled again: an idle thread switched away part way
            // through its poll comes back there, past the settle above (a
            // stale slice timer woke Todhchai's 10 s nanosleep once).
            Timers.settle()
            Idle.enter(me)  // K15c: the deepest state the next timer and the wake-latency bound allow
            unsafe percpu.pointee.stats.idleSince = 0
            unsafe percpu.pointee.stats.idleTime += Clock.now() - waiting
            unsafe percpu.pointee.stats.idleWakeups += 1
        }
    }

    /// Polls for a reschedule request for up to `idlePollWindow`, with
    /// interrupts on: true if one came. Announced in `pollingCpus` so a
    /// waker skips the IPI; withdrawn, then the request rechecked, before
    /// the caller halts (with `kick`'s order, one of them sees the other).
    private static func poll(_ me: Int) -> Bool {
        let bit: UInt64 = 1 << UInt64(me)
        _ = pollingCpus.bitwiseOr(bit, ordering: .sequentiallyConsistent)
        let until = Clock.now() + idlePollWindow
        arch_interrupts_enable()
        while preemptPending.load(ordering: .relaxed) & bit == 0, Clock.now() < until {
            arch_spin_pause()
        }
        _ = arch_interrupts_save()
        _ = pollingCpus.bitwiseAnd(~bit, ordering: .sequentiallyConsistent)
        return preemptPending.load(ordering: .sequentiallyConsistent) & bit != 0
    }

    /// CPUID.1:ECX[31] on amd64. Unknown elsewhere: no polling by default.
    private static var underHypervisor: Bool {
        #if arch(x86_64)
        var regs = InlineArray<4, UInt32>(repeating: 0)
        var span = regs.mutableSpan
        span.withUnsafeMutableBufferPointer { unsafe arch_cpuid(1, 0, $0.baseAddress!) }
        return regs[2] & (1 << 31) != 0
        #else
        return false
        #endif
    }

    /// Asks another CPU to reschedule: its request bit, and an IPI unless
    /// its idle loop is polling for that bit. Scheduler lock held.
    private static func kick(_ cpu: Int) {
        let bit: UInt64 = 1 << UInt64(cpu)
        _ = preemptPending.bitwiseOr(bit, ordering: .sequentiallyConsistent)
        guard pollingCpus.load(ordering: .sequentiallyConsistent) & bit == 0 else {
            cpus[cpu].kicksToPoller += 1  // diagnostics (Scheduler.dump)
            return
        }
        Ipi.requestReschedule(cpu)
    }

    /// Blocks until no thread is in `aspace` and no CPU has it loaded (a
    /// process teardown, after its last thread). Exited threads leave as
    /// their CPUs switch away (`finishSwitch` wakes the waiters). It used to
    /// spin on `yield`, which ends a deadline thread's period each time:
    /// a period's wait per round.
    static func waitForLeavers(_ aspace: UserAspacePointer) {
        locked {
            while aspace.pointee.threads != 0 || aspace.pointee.activeCpus.load(ordering: .acquiring) != 0 {
                _ = block(on: leaverWaiters, deadline: .max)
            }
        }
    }

    /// A thread about to switch away with a SpinLock held: the lock would
    /// stay taken in this CPU's name while its holder sleeps, and the next
    /// thread here to want it spins with no recursion check to catch it
    /// (Todhchai's kill that waited a second on heapLock). Says where.
    private static func switchingHoldingSpinLocks(_ held: UInt32) -> Never {
        if let console = panicConsole {
            console.write("\ncroi kernel: switching threads with ")
            console.write(decimal: UInt64(held))
            console.write(" spin lock(s) held; heap lock cpu ")
            console.write(decimal: UInt64(bitPattern: Int64(heapLock.holderCpu)))
            console.write(", kernel frames:")
            var frames = InlineArray<16, UInt64>(repeating: 0)
            var count = 0
            let fp = croi_frame_address()
            Sampler.walkKernel(fp, stack: fp, &frames, &count, encode: false)
            for i in 0..<count {
                console.write(" ")
                console.write(hex: frames[i])
            }
            console.write("\n")
        }
        panic("sched: switching threads with a spin lock held")
    }

    /// Context switches CPU `cpu` has made (read racily; CPU stats).
    static func switchCount(_ cpu: Int) -> UInt64 { cpus[cpu].switches }

    static var allCpus: UInt64 { Smp.count >= 64 ? .max : (1 << UInt64(Smp.count)) - 1 }

    // MARK: Threads

    /// Starts a kernel thread running `entry(argument)` on a new stack. With
    /// `cpu`, it only ever runs there. With `context`, it runs on that
    /// scheduling context; otherwise fair at `priority`'s weight.
    /// `extendedState` gives it an FP/SIMD/vector save area (for user
    /// threads from K6; kernel threads don't need one).
    static func spawn(_ name: StaticString, cpu: Int? = nil, priority: Int = Thread.defaultPriority,
                      context: SchedContextPointer? = nil, extendedState: Bool = false, reservation: UInt32 = 0,
                      _ entry: Thread.Entry, _ argument: UInt64) throws(VmError) -> ThreadHandle {
        guard (0...Thread.maxPriority).contains(priority) else { panic("sched: priority out of range") }
        reapZombies()
        let stack = try KernelStack().keepForever()
        var affinity = allCpus
        if let cpu {
            guard cpu < Smp.count else { panic("sched: spawn on a CPU that doesn't exist") }
            affinity = 1 << UInt64(cpu)
        }
        let thread = makeRecord(name: name, stack: stack, ownsStack: true, entry: entry, argument: argument,
                                isIdle: false, priority: priority, affinity: affinity, cpu: Int(Cpu.current))
        thread.pointee.savedSp = arch_thread_prepare(stack.top, thread.address)
        if extendedState { thread.pointee.extendedState = ExtendedState.allocate() }
        locked {
            thread.pointee.reservation = reservation
            if let context { attach(thread, context) }
            makeReady(thread)
        }
        return ThreadHandle(thread: thread)
    }

    /// The running thread.
    static var current: ThreadPointer {
        let saved = arch_interrupts_save()
        defer { arch_interrupts_restore(saved) }
        return cpus[Int(Cpu.current)].current!
    }

    /// Ends the running thread.
    static func exit(_ code: Int) -> Never {
        _ = arch_interrupts_save()
        lock.lockMasked()
        let me = Int(Cpu.current)
        let thread = cpus[me].current!
        guard !thread.pointee.isIdle else { panic("sched: the idle thread exited") }
        guard thread.pointee.ownedQueues == nil else { panic("sched: a thread exited holding a mutex") }
        giveBack(thread, Clock.now())
        detachContext(thread)
        thread.pointee.aspace?.pointee.threads -= 1
        thread.pointee.aspace = nil  // the switch away loads whatever runs next
        thread.pointee.exitCode = code
        thread.pointee.state = .dead
        switchAway()
        panic("sched: a dead thread was resumed")
    }

    /// Fair threads: lets others on this CPU run first. Deadline threads:
    /// ends this period's work, giving up the rest of its budget.
    static func yield() {
        locked {
            let me = Int(Cpu.current)
            unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!.pointee.stats.yields += 1
            let thread = cpus[me].current!
            let now = Clock.now()
            charge(thread, me, now)
            if thread.pointee.effective.discipline == .deadline {
                thread.pointee.remaining = 0
                thread.pointee.budgetYielded = true
            } else {
                guard cpus[me].hasRunnable else { return }
                if let first = cpus[me].fair.head {
                    thread.pointee.vruntime = max(thread.pointee.vruntime, first.pointee.vruntime)
                }
            }
            thread.pointee.state = .ready
            switchAway()
        }
    }

    /// Blocks the running thread until `deadline` (monotonic ns).
    static func sleep(until deadline: UInt64) {
        locked {
            while Clock.now() < deadline {
                _ = block(on: nil, deadline: deadline)
            }
        }
    }

    static func join(_ thread: ThreadPointer) -> Int {
        let code = locked { () -> Int in
            while !thread.pointee.switchedOut {
                _ = block(on: exitWaiters, deadline: .max)
            }
            return thread.pointee.exitCode
        }
        free(thread)
        return code
    }

    static func detach(_ thread: ThreadPointer) {
        let freeNow = locked { () -> Bool in
            if thread.pointee.switchedOut { return true }
            thread.pointee.detached = true
            return false
        }
        if freeNow { free(thread) }
    }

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
        if interruptible, thread.pointee.killPending { return .interrupted }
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

    /// Marks `thread` killed: an interruptible wait it is in ends now
    /// (.interrupted), and if it is running elsewhere its CPU enters the
    /// kernel, where the way back to user mode sees the mark. Lock held.
    static func interrupt(_ thread: ThreadPointer) {
        thread.pointee.killPending = true
        switch thread.pointee.state {
        case .blocked where thread.pointee.interruptible:
            if let queue = thread.pointee.waitQueue {
                queue.pointee.remove(thread)
                thread.pointee.waitQueue = nil
                if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
            }
            thread.pointee.waitResult = .interrupted
            makeReady(thread)
        case .running where thread.pointee.cpu != Int(Cpu.current):
            requestPreemption(on: thread.pointee.cpu)
        default:
            break
        }
    }

    /// A suspension for `thread` (K13g): it parks on its way to user mode;
    /// a restartable wait it is blocked in ends now (`suspendRetry`), one
    /// running elsewhere is preempted. Lock held.
    static func requestSuspend(_ thread: ThreadPointer) {
        thread.pointee.suspendPending = true
        switch thread.pointee.state {
        case .blocked where thread.pointee.interruptible && thread.pointee.restartable:
            if let queue = thread.pointee.waitQueue {
                queue.pointee.remove(thread)
                thread.pointee.waitQueue = nil
                if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
            }
            thread.pointee.suspendRetry = true
            thread.pointee.waitResult = .interrupted
            makeReady(thread)
        case .running where thread.pointee.cpu != Int(Cpu.current):
            requestPreemption(on: thread.pointee.cpu)
        default:
            break
        }
    }

    /// Wakes the first thread on `queue`. Lock held.
    @discardableResult
    static func wakeOne(_ queue: QueuePointer) -> Bool {
        guard let thread = queue.pointee.pop() else { return false }
        thread.pointee.waitQueue = nil
        makeReady(thread)
        if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
        return true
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
        guard let thread = queue.pointee.pop() else { return false }
        thread.pointee.waitQueue = nil
        thread.pointee.lent = lending
        let profile = computeEffective(thread)
        if profile != thread.pointee.effective { setProfile(thread, profile, Clock.now()) }  // a period from now
        makeReady(thread)
        if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
        return true
    }

    /// Wakes every thread on `queue`, lending each `lending`. Lock held.
    @discardableResult
    static func wakeAll(_ queue: QueuePointer, lending: Profile?) -> Int {
        var woken = 0
        while wakeOne(queue, lending: lending) { woken += 1 }
        return woken
    }

    /// Wakes the first thread on `queue` (a port's, for an interrupt
    /// packet), running on `context` at once (ext 5, K14e) if it has
    /// budget left this period and nobody holds it; otherwise on its own
    /// profile. Lock held.
    @discardableResult
    static func wakeOne(_ queue: QueuePointer, handingOff context: SchedContextPointer) -> Bool {
        guard let thread = queue.pointee.pop() else { return false }
        thread.pointee.waitQueue = nil
        if context.pointee.borrower == nil, !thread.pointee.borrowing { borrow(context, for: thread, Clock.now()) }
        makeReady(thread)
        if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
        return true
    }

    /// `thread` (waking) runs on `context` from now, with the context's
    /// period and budget (`makeReady` then applies the CBS rule to them, as
    /// for a thread's own), unless that budget is spent until the next
    /// period: then it wakes on its own profile. Lock held.
    private static func borrow(_ context: SchedContextPointer, for thread: ThreadPointer, _ now: UInt64) {
        let params = context.pointee.profile.params
        if !context.pointee.handoffStarted {
            context.pointee.handoffStarted = true
            context.pointee.handoffPeriodStart = now
            context.pointee.handoffDeadline = now + params.deadline
            context.pointee.handoffRemaining = Int64(params.capacity)
        } else if context.pointee.handoffRemaining <= 0, now < context.pointee.handoffPeriodStart + params.period {
            return
        }
        thread.pointee.homeContext = thread.pointee.context
        thread.pointee.homePeriodStart = thread.pointee.periodStart
        thread.pointee.homeDeadline = thread.pointee.absoluteDeadline
        thread.pointee.homeRemaining = thread.pointee.remaining
        thread.pointee.borrowing = true
        thread.pointee.context = context
        context.pointee.boundThreads += 1
        context.pointee.borrower = thread
        thread.pointee.effective = computeEffective(thread)
        thread.pointee.periodStart = context.pointee.handoffPeriodStart
        thread.pointee.absoluteDeadline = context.pointee.handoffDeadline
        thread.pointee.remaining = context.pointee.handoffRemaining
    }

    /// Ends `thread`'s run on a borrowed context (charged first if
    /// running): what is left of the budget goes back to the context, and
    /// the thread to its own context and budget. Not its queue: the caller
    /// takes it off one first. Lock held.
    private static func giveBack(_ thread: ThreadPointer, _ now: UInt64) {
        guard thread.pointee.borrowing, let context = thread.pointee.context else { return }
        if thread.pointee.state == .running { charge(thread, thread.pointee.cpu, now) }
        context.pointee.handoffPeriodStart = thread.pointee.periodStart
        context.pointee.handoffDeadline = thread.pointee.absoluteDeadline
        context.pointee.handoffRemaining = thread.pointee.remaining
        context.pointee.borrower = nil
        context.pointee.boundThreads -= 1
        thread.pointee.context = thread.pointee.homeContext
        thread.pointee.homeContext = nil
        thread.pointee.borrowing = false
        let profile = computeEffective(thread)
        thread.pointee.effective = profile
        switch profile.discipline {
        case .deadline:
            thread.pointee.periodStart = thread.pointee.homePeriodStart
            thread.pointee.absoluteDeadline = thread.pointee.homeDeadline
            thread.pointee.remaining = thread.pointee.homeRemaining
            if thread.pointee.absoluteDeadline <= now { startPeriod(thread, now) }
        case .fair:
            thread.pointee.vruntime = cpus[thread.pointee.cpu].minVruntime
        }
    }

    /// The context an interrupt object handed off is going (replaced, or
    /// the object destroyed): a thread running on it goes back to its own
    /// now, so the context can be destroyed.
    static func withdraw(_ context: SchedContextPointer) {
        locked {
            guard let thread = context.pointee.borrower else { return }
            let now = Clock.now()
            switch thread.pointee.state {
            case .ready:
                dequeue(thread, thread.pointee.cpu)
                giveBack(thread, now)
                makeReady(thread)
            case .running:
                giveBack(thread, now)
                requestPreemption(on: thread.pointee.cpu)  // re-evaluate, re-arm its slice
            case .blocked, .dead:
                giveBack(thread, now)  // not reached: blocking and exiting give it back
            }
        }
    }

    /// Test hook 10: the CPU of the context the running thread borrowed,
    /// or -1.
    static func borrowedCpu() -> Int {
        locked {
            let thread = cpus[Int(Cpu.current)].current!
            guard thread.pointee.borrowing, let context = thread.pointee.context else { return -1 }
            return context.pointee.cpu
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
            if let queue = thread.pointee.waitQueue {
                queue.pointee.remove(thread)
                thread.pointee.waitQueue = nil
                if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
            }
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

    // MARK: Profiles and inheritance (lock held)

    private static func baseProfile(_ thread: ThreadPointer) -> Profile {
        thread.pointee.context?.pointee.profile ?? .fair(weight: thread.pointee.baseWeight)
    }

    /// Base profile plus what the waiters on its owned queues lend it.
    private static func computeEffective(_ thread: ThreadPointer) -> Profile {
        var inherited = InheritedProfile()
        if let lent = thread.pointee.lent { inherited.add(lent) }  // ext 5: the waking event's
        var owned = thread.pointee.ownedQueues
        while let queue = owned {
            var waiter = queue.pointee.head
            while let current = waiter {
                inherited.add(current.pointee.effective)
                waiter = current.pointee.next
            }
            owned = queue.pointee.nextOwned
        }
        return inherited.applied(to: baseProfile(thread))
    }

    /// Recomputes `thread`'s effective profile and carries a change along
    /// the chain: its place in the queue it is on, and the owner of the
    /// owned queue it waits on, and so on.
    static func updateEffectiveProfile(_ start: ThreadPointer) {
        var thread = start
        let now = Clock.now()
        for _ in 0..<1024 {
            let profile = computeEffective(thread)
            let old = thread.pointee.effective
            guard profile != old else { return }
            switch thread.pointee.state {
            case .ready:
                let cpu = thread.pointee.cpu
                dequeue(thread, cpu)
                setProfile(thread, profile, now)
                enqueue(thread, on: cpu, now)
                requestPreemption(on: cpu)
                return
            case .running:
                if thread.pointee.isIdle { return }
                charge(thread, thread.pointee.cpu, now)
                setProfile(thread, profile, now)
                requestPreemption(on: thread.pointee.cpu)  // re-evaluate, re-arm its slice
                return
            case .blocked:
                setProfile(thread, profile, now)
                guard let queue = thread.pointee.waitQueue else { return }
                queue.pointee.remove(thread)
                thread.pointee.queueKey = profile.waitKey
                queue.pointee.push(thread)
                guard let owner = queue.pointee.owner else { return }
                thread = owner
            case .dead:
                return
            }
        }
        panic("sched: priority inheritance chain too long")
    }

    /// Switches a thread to a new effective profile, starting the runtime
    /// state of a discipline it wasn't using.
    private static func setProfile(_ thread: ThreadPointer, _ profile: Profile, _ now: UInt64) {
        let old = thread.pointee.effective
        thread.pointee.effective = profile
        if profile.discipline == .deadline, old.discipline != .deadline || old.params != profile.params {
            startPeriod(thread, now)
        } else if profile.discipline == .fair, old.discipline != .fair {
            thread.pointee.vruntime = cpus[thread.pointee.cpu].minVruntime
        }
    }

    private static func addOwned(_ queue: QueuePointer, to owner: ThreadPointer) {
        queue.pointee.owner = owner
        queue.pointee.nextOwned = owner.pointee.ownedQueues
        owner.pointee.ownedQueues = queue
    }

    private static func removeOwned(_ queue: QueuePointer, from owner: ThreadPointer) {
        var previous: QueuePointer? = nil
        var cursor = owner.pointee.ownedQueues
        while let current = cursor {
            if current == queue {
                if let previous {
                    previous.pointee.nextOwned = current.pointee.nextOwned
                } else {
                    owner.pointee.ownedQueues = current.pointee.nextOwned
                }
                break
            }
            previous = current
            cursor = current.pointee.nextOwned
        }
        queue.pointee.owner = nil
        queue.pointee.nextOwned = nil
    }

    /// Whether `queue`'s owner chain (owner, what it waits on, its owner,
    /// ...) reaches `thread`: blocking there would be a deadlock.
    static func ownerChainReaches(_ queue: QueuePointer, _ thread: ThreadPointer) -> Bool {
        var cursor = queue.pointee.owner
        for _ in 0..<1024 {
            guard let owner = cursor else { return false }
            if owner == thread { return true }
            guard owner.pointee.state == .blocked, let next = owner.pointee.waitQueue else { return false }
            cursor = next.pointee.owner
        }
        return true
    }

    /// The running deadline thread's current period: when it started and
    /// its absolute deadline (both 0 for a fair thread).
    static func currentPeriod() -> (start: UInt64, deadline: UInt64) {
        locked {
            let thread = cpus[Int(Cpu.current)].current!
            guard thread.pointee.effective.discipline == .deadline else { return (0, 0) }
            return (thread.pointee.periodStart, thread.pointee.absoluteDeadline)
        }
    }

    static func effectiveProfile(of thread: ThreadPointer) -> Profile {
        locked { thread.pointee.effective }
    }

    // MARK: Donation (ext 2)

    /// Makes `owner` (nil: nobody) the owner of `queue`, whose waiters then
    /// lend it their profiles, as a mutex holder's do: a channel call's
    /// caller waits on such a queue, owned by the server that received
    /// the call until it replies. Refused (false) if it would close a
    /// cycle. Lock held.
    /// `adding` is a thread about to wait on `queue` (a futex waiter, not
    /// yet on it): a chain through it is a cycle too (review fix: two
    /// futex waits naming each other looped inheritance until a panic).
    /// An exiting or dead owner is refused.
    @discardableResult
    static func setOwner(_ queue: QueuePointer, _ owner: ThreadPointer?, adding: ThreadPointer? = nil) -> Bool {
        if let owner {
            guard !owner.pointee.exiting, owner.pointee.state != .dead else { return false }
            var cursor: ThreadPointer? = owner
            for _ in 0..<1024 {
                guard let thread = cursor else { break }
                if thread == adding { return false }
                var waiter = queue.pointee.head
                while let w = waiter {
                    if w == thread { return false }
                    waiter = w.pointee.next
                }
                guard thread.pointee.state == .blocked, let next = thread.pointee.waitQueue else { break }
                cursor = next.pointee.owner
            }
        }
        if let old = queue.pointee.owner {
            removeOwned(queue, from: old)
            updateEffectiveProfile(old)
        }
        if let owner {
            addOwned(queue, to: owner)
            updateEffectiveProfile(owner)
        }
        return true
    }

    /// Gives up every queue the running thread owns (a user thread exiting
    /// mid-call: its callers keep waiting, without lending to it).
    static func dropOwnership() {
        locked {
            let me = cpus[Int(Cpu.current)].current!
            me.pointee.exiting = true
            while let queue = me.pointee.ownedQueues {
                removeOwned(queue, from: me)
            }
            updateEffectiveProfile(me)
        }
    }

    // MARK: Mutex

    static func lockMutex(_ queue: QueuePointer) {
        locked {
            let me = cpus[Int(Cpu.current)].current!
            guard let owner = queue.pointee.owner else {
                addOwned(queue, to: me)
                return
            }
            if owner == me { panic("mutex: recursive lock") }
            if ownerChainReaches(queue, me) { panic("mutex: deadlock") }
            // Unlock hands the mutex over, so one wakeup means we own it.
            _ = block(on: queue, deadline: .max)
            guard queue.pointee.owner == me else { panic("mutex: woken without ownership") }
        }
    }

    static func unlockMutex(_ queue: QueuePointer) {
        locked {
            let me = cpus[Int(Cpu.current)].current!
            guard queue.pointee.owner == me else { panic("mutex: unlocked by a thread that doesn't hold it") }
            removeOwned(queue, from: me)
            if let next = queue.pointee.pop() {
                next.pointee.waitQueue = nil
                addOwned(queue, to: next)
                updateEffectiveProfile(next)  // it inherits the remaining waiters
                makeReady(next)
            }
            updateEffectiveProfile(me)  // drop what we inherited through it
        }
    }

    // MARK: Scheduling contexts (ext 2, 3, 4, 8, 10)

    static func makeContext(_ profile: Profile, cpu: Int, account: AccountPointer?, wallUtilization: UInt64,
                            reservation: UInt32) -> SchedContextPointer {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<SchedContextRecord>.size) else {
            panic("sched: out of memory for a scheduling context")
        }
        unsafe raw.bindMemory(to: SchedContextRecord.self, capacity: 1).initialize(
            to: SchedContextRecord(profile: profile, cpu: cpu, account: account, wallUtilization: wallUtilization,
                                   reservation: reservation))
        let context = SchedContextPointer(address: UInt64(UInt(bitPattern: raw)))
        locked {
            context.pointee.next = contexts
            contexts = context
            if cpu >= 0 { recomputePowerHints(cpu) }
        }
        return context
    }

    /// Admission control: the CPU the reservation fits on, biggest first
    /// (so deadline work lands on fast cores and stays there), or why none
    /// will take it.
    static func admit(_ params: DeadlineParams, affinity: UInt64, account: AccountPointer?,
                      reservation: UInt32) throws(AdmissionRefusal) -> SchedContextPointer {
        guard params.isValid else { throw .invalidParameters }
        let utilization = params.utilization
        let decision = locked { () -> (cpu: Int, wall: UInt64, refusal: AdmissionRefusal?) in
            if let account, account.pointee.used + utilization > account.pointee.limit {
                return (-1, 0, .accountExhausted)
            }
            var best = -1, bestWall: UInt64 = 0
            var closest = -1, closestLoad = UInt64.max
            for cpu in 0..<Smp.count {
                guard cpus[cpu].ready, affinity & (1 << UInt64(cpu)) != 0,
                      cpus[cpu].reservation == reservation else { continue }
                let wall = utilization * SchedScale.capacityOne / cpus[cpu].capacity
                let load = cpus[cpu].admitted + wall
                if load < closestLoad {
                    closest = cpu
                    closestLoad = load
                }
                guard load <= admissionBound else { continue }
                if best < 0 || cpus[cpu].capacity > cpus[best].capacity
                    || (cpus[cpu].capacity == cpus[best].capacity && cpus[cpu].admitted < cpus[best].admitted) {
                    best = cpu
                    bestWall = wall
                }
            }
            if best < 0 { return (-1, 0, closest < 0 ? .noEligibleCpu : .cpuOverloaded(cpu: closest)) }
            cpus[best].admitted += bestWall
            if let account { account.pointee.used += utilization }
            return (best, bestWall, nil)
        }
        if let refusal = decision.refusal { throw refusal }
        return makeContext(.deadline(params), cpu: decision.cpu, account: account,
                           wallUtilization: decision.wall, reservation: reservation)
    }

    static func destroyContext(_ context: SchedContextPointer) {
        locked {
            guard context.pointee.boundThreads == 0 else { panic("sched: context destroyed while threads use it") }
            let cpu = context.pointee.cpu
            if cpu >= 0 {
                cpus[cpu].admitted -= context.pointee.wallUtilization
                if let account = context.pointee.account {
                    account.pointee.used -= context.pointee.profile.params.utilization
                }
            }
            if contexts == context {
                contexts = context.pointee.next
            } else {
                var cursor = contexts
                while let current = cursor {
                    if current.pointee.next == context {
                        current.pointee.next = context.pointee.next
                        break
                    }
                    cursor = current.pointee.next
                }
            }
            if cpu >= 0 { recomputePowerHints(cpu) }
        }
        unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(context.address))!)
    }

    /// Runs `thread` on `context` from now on (nil: back to its own
    /// weight). A deadline context moves it to the admitted CPU.
    static func bind(_ thread: ThreadPointer, _ context: SchedContextPointer?) {
        locked {
            giveBackForChange(thread)
            detachContext(thread)
            if let context { attach(thread, context) }
            reposition(thread)
        }
    }

    /// Applies a profile object's settings to `thread` (K8c): a CPU mask,
    /// then either a fair weight (leaving any context) or a deadline context
    /// it will own. A context it owned before is destroyed.
    static func applyProfile(_ thread: ThreadPointer, weight: UInt64?, context: consuming SchedContext?,
                             affinity: UInt64?) {
        let owned = context?.leak()
        let old = locked { () -> SchedContextPointer? in
            guard thread.pointee.state != .dead else { return owned }  // exited while pinned: nothing to apply
            if let affinity, affinity & allCpus != 0 { thread.pointee.affinity = affinity & allCpus }
            if weight != nil || owned != nil {
                giveBackForChange(thread)
                detachContext(thread)
            }
            if let weight { thread.pointee.baseWeight = weight }
            if let owned { attach(thread, owned) }
            if weight != nil, owned == nil { setProfile(thread, computeEffective(thread), Clock.now()) }
            reposition(thread)
            guard weight != nil || owned != nil else { return nil }
            let old = thread.pointee.profileContext
            thread.pointee.profileContext = owned
            return old
        }
        if let old { _ = SchedContext(owning: old) }  // unbound now: destroyed
    }

    /// Its own profile is about to change: a borrowed context goes back
    /// first (a ready thread off its queue meanwhile; `reposition` queues
    /// it again).
    private static func giveBackForChange(_ thread: ThreadPointer) {
        guard thread.pointee.borrowing else { return }
        if thread.pointee.state == .ready {
            dequeue(thread, thread.pointee.cpu)
            giveBack(thread, Clock.now())
            enqueue(thread, on: thread.pointee.cpu, Clock.now())
        } else {
            giveBack(thread, Clock.now())
        }
    }

    private static func attach(_ thread: ThreadPointer, _ context: SchedContextPointer) {
        context.pointee.boundThreads += 1
        thread.pointee.context = context
        setProfile(thread, computeEffective(thread), Clock.now())
    }

    private static func detachContext(_ thread: ThreadPointer) {
        guard let context = thread.pointee.context else { return }
        context.pointee.boundThreads -= 1
        thread.pointee.context = nil
        if thread.pointee.state != .dead {
            setProfile(thread, computeEffective(thread), Clock.now())
        }
    }

    /// After a profile or placement rule changed: queue it again where it
    /// now belongs, or make its CPU re-evaluate it.
    private static func reposition(_ thread: ThreadPointer) {
        switch thread.pointee.state {
        case .ready:
            dequeue(thread, thread.pointee.cpu)
            makeReady(thread)
        case .running:
            requestPreemption(on: thread.pointee.cpu)
        case .blocked:
            if let queue = thread.pointee.waitQueue {
                queue.pointee.remove(thread)
                thread.pointee.queueKey = thread.pointee.effective.waitKey
                queue.pointee.push(thread)
                if let owner = queue.pointee.owner { updateEffectiveProfile(owner) }
            }
        case .dead:
            break
        }
    }

    /// Reserves `cpu` for threads whose context carries `tag` (ext 8);
    /// everything else leaves it. Refused while reservations of another
    /// tag are admitted there.
    @discardableResult
    static func reserve(cpu: Int, tag: UInt32) -> Bool {
        locked { () -> Bool in
            guard !othersAdmitted(cpu, tag) else { return false }
            reserveLocked(cpu, tag)
            return true
        }
    }

    /// Whether deadline reservations of a tag other than `tag` are admitted
    /// on `cpu`. Lock held.
    private static func othersAdmitted(_ cpu: Int, _ tag: UInt32) -> Bool {
        var cursor = contexts
        while let context = cursor {
            if context.pointee.cpu == cpu, context.pointee.reservation != tag { return true }
            cursor = context.pointee.next
        }
        return false
    }

    /// A job's CPU reservation (K10d, ext 8): the CPUs of `mask` for `tag`,
    /// releasing those of `previous` not in it. All or nothing. The boot
    /// CPU stays everyone's.
    static func setReservation(mask: UInt64, previous: UInt64, tag: UInt32) throws(Status) {
        guard tag != 0, mask & ~allCpus == 0, mask & 1 == 0 else { throw .invalidArgs }
        let refused = locked { () -> Status? in
            for cpu in 0..<Smp.count where mask & (1 << UInt64(cpu)) != 0 {
                guard cpus[cpu].ready else { return .invalidArgs }
                guard cpus[cpu].reservation == 0 || cpus[cpu].reservation == tag else { return .alreadyBound }
                guard !othersAdmitted(cpu, tag) else { return .noResources }
            }
            for cpu in 0..<Smp.count {
                let bit: UInt64 = 1 << UInt64(cpu)
                if mask & bit != 0 {
                    if cpus[cpu].reservation != tag { reserveLocked(cpu, tag) }
                } else if previous & bit != 0, cpus[cpu].reservation == tag {
                    reserveLocked(cpu, 0)
                }
            }
            return nil
        }
        if let refused { throw refused }
    }

    /// Whether a device interrupt may be routed to `cpu` by a thread of
    /// reservation `tag` (none to a CPU reserved for someone else).
    static func mayRoute(cpu: Int, tag: UInt32) -> Bool {
        locked { cpus[cpu].reservation == 0 || cpus[cpu].reservation == tag }
    }

    /// The running thread's reservation tag.
    static var currentReservation: UInt32 {
        locked { tag(cpus[Int(Cpu.current)].current!) }
    }

    /// `thread`'s reservation tag.
    static func reservation(of thread: ThreadPointer) -> UInt32 {
        locked { tag(thread) }
    }

    /// Ext 3 (K10d): reports the overruns of `thread`'s own deadline context
    /// (a profile object's) through `source`. Returns the source it
    /// replaced (0 if none); nil if the thread has no such context.
    static func bindOverrunSource(_ thread: ThreadPointer, _ source: UInt64) -> UInt64? {
        locked { () -> UInt64? in
            guard thread.pointee.state != .dead, let context = thread.pointee.profileContext,
                  context.pointee.profile.discipline == .deadline else {
                return nil
            }
            let old = context.pointee.overrunSource
            context.pointee.overrunSource = source
            return old
        }
    }

    /// Moves `cpu` to `tag`: whatever no longer belongs there leaves.
    private static func reserveLocked(_ cpu: Int, _ tag: UInt32) {
        do {
            cpus[cpu].reservation = tag
            // Move whatever no longer belongs here.
            var movers = QueueHead()
            for queueIndex in 0..<3 {
                while true {
                    let candidate: ThreadPointer?
                    switch queueIndex {
                    case 0: candidate = cpus[cpu].fair.head
                    case 1: candidate = cpus[cpu].deadline.head
                    default: candidate = cpus[cpu].throttled.head
                    }
                    guard let thread = candidate else { break }
                    dequeue(thread, cpu)
                    movers.push(thread)
                }
            }
            while let thread = movers.pop() { makeReady(thread) }
            requestPreemption(on: cpu)
        }
    }

    /// The tag a thread's context reserves CPUs for, or 0.
    private static func tag(_ thread: ThreadPointer) -> UInt32 {
        let own = thread.pointee.context?.pointee.reservation ?? 0
        return own != 0 ? own : thread.pointee.reservation
    }

    private static func allowed(_ thread: ThreadPointer, on cpu: Int) -> Bool {
        cpus[cpu].ready && thread.pointee.affinity & (1 << UInt64(cpu)) != 0 && cpus[cpu].reservation == tag(thread)
    }

    /// Sets a CPU's capacity (the user-space power service's privileged
    /// call, from `_CPC`). Returns whether its admitted reservations still
    /// fit under the bound; they are not revoked if not.
    @discardableResult
    static func setCapacity(cpu: Int, _ capacity: UInt64) -> Bool {
        locked { () -> Bool in
            cpus[cpu].capacity = max(1, min(capacity, SchedScale.capacityOne))
            var admitted: UInt64 = 0
            var cursor = contexts
            while let context = cursor {
                if context.pointee.cpu == cpu {
                    context.pointee.wallUtilization = context.pointee.profile.params.utilization * SchedScale.capacityOne
                        / cpus[cpu].capacity
                    admitted += context.pointee.wallUtilization
                }
                cursor = context.pointee.next
            }
            cpus[cpu].admitted = admitted
            recomputePowerHints(cpu)
            return admitted <= admissionBound
        }
    }

    /// cpu_set_info CAPACITY (D216): `cpu` runs at `scale`/1024 of its own
    /// capacity now. Nothing is done where that is what it already is. The
    /// CPU is kicked, so that a deadline thread there has its slice set again.
    static func setScale(cpu: Int, _ scale: UInt64) {
        let wanted = locked { () -> UInt64? in
            let wanted = max(1, cpus[cpu].ownCapacity * scale / SchedScale.capacityOne)
            return wanted == cpus[cpu].capacity ? nil : wanted
        }
        guard let wanted else { return }
        setCapacity(cpu: cpu, wanted)
        locked {
            if cpu != Int(Cpu.current), cpus[cpu].ready { kick(cpu) }
        }
    }

    /// Writes the shared pages for CPUs whose hints changed (outside the
    /// scheduler lock: SharedPages reads through it).
    static func publishPowerHints() {
        let pending = locked { () -> UInt64 in
            let pending = publishPending
            publishPending = 0
            return pending
        }
        for cpu in 0..<Smp.count where pending & (1 << UInt64(cpu)) != 0 { SharedPages.publish(cpu: cpu) }
    }

    static func capacity(cpu: Int) -> UInt64 { locked { cpus[cpu].capacity } }

    /// The wake-latency bound and frequency floor `cpu` publishes for the
    /// power service (KP enforces them; these are the hooks).
    /// K15c: an idle `cpu` wakes to choose its idle state again (a new
    /// table, or a new bound, takes effect at once).
    static func reevaluateIdle(cpu: Int) {
        locked {
            guard cpu != Int(Cpu.current), cpus[cpu].ready, let running = cpus[cpu].current,
                  running.pointee.isIdle else { return }
            kick(cpu)
        }
    }

    /// `cpu`'s wake-latency bound, unlocked (the idle governor's read: a
    /// stale value lasts one idle).
    static func wakeLatencyBound(cpu: Int) -> UInt64 { cpus[cpu].wakeLatencyBound }

    static func powerHints(cpu: Int) -> (wakeLatency: UInt64, frequencyFloor: UInt64) {
        locked { (cpus[cpu].wakeLatencyBound, cpus[cpu].frequencyFloor) }
    }

    /// K15c: interrupts routed to a CPU with a deadline profile: (object
    /// address, CPU, the profile's parameters). Lock held.
    nonisolated(unsafe) private static var interruptLatency = UniqueArray<(UInt64, Int, DeadlineParams)>()

    /// An interrupt object's deadline demand on `cpu` (nil: none, or gone).
    static func setInterruptLatency(_ object: UInt64, cpu: Int, _ params: DeadlineParams?) {
        locked {
            var touched = InlineArray<2, Int>(repeating: -1)
            var i = 0
            while i < interruptLatency.count {
                if interruptLatency[i].0 == object {
                    touched[0] = interruptLatency[i].1
                    _ = interruptLatency.remove(at: i)
                } else {
                    i += 1
                }
            }
            if let params {
                interruptLatency.append((object, cpu, params))
                touched[1] = cpu
            }
            for j in 0..<2 where touched[j] >= 0 && touched[j] < Smp.count { recomputePowerHints(touched[j]) }
        }
    }

    /// Wake latency: the least slack (deadline minus the wall time its
    /// budget needs here) among the reservations admitted on `cpu`, and
    /// (K15c) the interrupts routed there with a deadline profile.
    private static func recomputePowerHints(_ cpu: Int) {
        var latency = UInt64.max
        func demand(_ params: DeadlineParams) {
            let wall = params.capacity * SchedScale.capacityOne / cpus[cpu].capacity
            latency = min(latency, params.deadline > wall ? params.deadline - wall : 0)
        }
        var cursor = contexts
        while let context = cursor {
            if context.pointee.cpu == cpu { demand(context.pointee.profile.params) }
            cursor = context.pointee.next
        }
        for i in 0..<interruptLatency.count where interruptLatency[i].1 == cpu { demand(interruptLatency[i].2) }
        // An idle CPU chose its state for the old bound: woken, it chooses
        // again (K15c: a deep state must not outlast a new real-time
        // demand; Linux does the same when latency constraints change).
        if latency != cpus[cpu].wakeLatencyBound, cpu != Int(Cpu.current), cpus[cpu].ready,
           let running = cpus[cpu].current, running.pointee.isIdle {
            kick(cpu)
        }
        cpus[cpu].wakeLatencyBound = latency
        cpus[cpu].frequencyFloor = cpus[cpu].admitted
        publishPending |= 1 << UInt64(cpu)
    }

    // MARK: Run queues (lock held)

    /// A thread's time run (including the stretch running now) and time
    /// queued (K13e). Racy for another CPU's thread: a diagnostic.
    static func runtime(_ thread: ThreadPointer) -> (cpu: UInt64, queue: UInt64) {
        locked { () -> (UInt64, UInt64) in
            var cpu = thread.pointee.totalRuntime
            if thread.pointee.state == .running {
                let now = Clock.now()
                if now > thread.pointee.runStart { cpu &+= now - thread.pointee.runStart }
            }
            return (cpu, thread.pointee.queueTime)
        }
    }

    /// Charges the running thread for the time since `runStart`: virtual
    /// runtime for fair threads, capacity-scaled budget for deadline ones.
    private static func charge(_ thread: ThreadPointer, _ cpu: Int, _ now: UInt64) {
        guard !thread.pointee.isIdle, now > thread.pointee.runStart else { return }
        let elapsed = now - thread.pointee.runStart
        thread.pointee.runStart = now
        thread.pointee.totalRuntime &+= elapsed
        switch thread.pointee.effective.discipline {
        case .fair:
            thread.pointee.vruntime &+= elapsed * SchedScale.capacityOne / max(1, thread.pointee.effective.weight)
        case .deadline:
            thread.pointee.remaining -= Int64(elapsed * cpus[cpu].capacity / SchedScale.capacityOne)
        }
    }

    /// A fresh period starting now. (V1 cut ext 10's alignment to a display
    /// timeline, D27: a thread that sleeps until its vblank starts its
    /// period there.)
    private static func startPeriod(_ thread: ThreadPointer, _ now: UInt64) {
        let params = thread.pointee.effective.params
        thread.pointee.periodStart = now
        thread.pointee.absoluteDeadline = now + params.deadline
        thread.pointee.remaining = Int64(params.capacity)
    }

    /// The period after the current one (or now, if that has passed too).
    private static func nextPeriod(_ thread: ThreadPointer, _ now: UInt64) {
        let params = thread.pointee.effective.params
        var start = thread.pointee.periodStart + params.period
        if start + params.deadline <= now { start = now }
        thread.pointee.periodStart = start
        thread.pointee.absoluteDeadline = start + params.deadline
        thread.pointee.remaining = Int64(params.capacity)
    }

    /// The CBS wakeup rule (lib/cbs, host-tested with given times).
    private static func replenishOnWake(_ thread: ThreadPointer, _ now: UInt64) {
        let params = thread.pointee.effective.params
        switch CbsRule.onWake(remaining: thread.pointee.remaining, periodStart: thread.pointee.periodStart,
                              absoluteDeadline: thread.pointee.absoluteDeadline, period: params.period,
                              capacity: params.capacity, now: now) {
        case .keep: break
        case .startNow: startPeriod(thread, now)
        case .nextPeriod: nextPeriod(thread, now)
        }
    }

    /// Puts a ready thread on `cpu`'s run queues.
    private static func enqueue(_ thread: ThreadPointer, on cpu: Int, _ now: UInt64) {
        if thread.pointee.state != .ready { thread.pointee.readySince = now }
        thread.pointee.state = .ready
        thread.pointee.cpu = cpu
        switch thread.pointee.effective.discipline {
        case .fair:
            thread.pointee.queueKey = thread.pointee.vruntime
            thread.pointee.runQueue = .fair
            cpus[cpu].fair.push(thread)
        case .deadline:
            if thread.pointee.periodStart > now {
                thread.pointee.queueKey = thread.pointee.periodStart
                thread.pointee.runQueue = .throttled
                cpus[cpu].throttled.push(thread)
            } else {
                thread.pointee.queueKey = thread.pointee.absoluteDeadline
                thread.pointee.runQueue = .deadline
                cpus[cpu].deadline.push(thread)
            }
        }
    }

    private static func dequeue(_ thread: ThreadPointer, _ cpu: Int) {
        switch thread.pointee.runQueue {
        case .fair: cpus[cpu].fair.remove(thread)
        case .deadline: cpus[cpu].deadline.remove(thread)
        case .throttled: cpus[cpu].throttled.remove(thread)
        case .none: break
        }
        thread.pointee.runQueue = .none
    }

    /// Fair threads moved by `steal` (the self-test's evidence).
    nonisolated(unsafe) static var steals = 0

    /// Load balancing (Zircon's idle-time work stealing): `me` has nothing
    /// to run, so it takes the first waiting fair thread it may run (affinity
    /// and reservation; not one admitted to a CPU) from the CPU
    /// `FairPlacement` prefers to take from, of those with a thread to spare
    /// (`mayStealFrom`), its lag carried over as at a
    /// wakeup. Queued threads are always switched out (the lock is held
    /// across a switch), so any of them may move. Lock held.
    private static func steal(_ me: Int) -> ThreadPointer? {
        guard cpus[me].ready else { return nil }
        var source = -1, sourceCount = 0
        var candidate: ThreadPointer? = nil
        for cpu in 0..<Smp.count where cpu != me && cpus[cpu].fair.count > 0 {
            let busy = cpus[cpu].current != cpus[cpu].idle ? 1 : 0
            guard FairPlacement.mayStealFrom(load: cpus[cpu].queuedCount + busy) else { continue }
            if source >= 0, !FairPlacement.prefersSource(count: cpus[cpu].fair.count, capacity: cpus[cpu].capacity,
                                                         over: sourceCount, capacity: cpus[source].capacity) {
                continue
            }
            var cursor = cpus[cpu].fair.head
            while let thread = cursor {
                cursor = thread.pointee.next
                guard allowed(thread, on: me) else { continue }
                if let context = thread.pointee.context, context.pointee.cpu >= 0 { continue }
                source = cpu
                sourceCount = cpus[cpu].fair.count
                candidate = thread
                break
            }
        }
        guard let thread = candidate else { return nil }
        dequeue(thread, source)
        // Its lag, capped as at a wakeup: a thread long queued can lag its
        // CPU's minimum (which never decreases) by far, and uncapped that
        // credit starved everything on its new CPU (300 ms in the EDF
        // self-test's reservation part).
        let lag = max(Int64(bitPattern: thread.pointee.vruntime &- cpus[source].minVruntime), -Int64(targetLatency / 2))
        thread.pointee.vruntime = lag < 0 ? cpus[me].minVruntime &- UInt64(-lag) : cpus[me].minVruntime &+ UInt64(lag)
        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_MIGRATE), UInt64(thread.pointee.traceId),
                    UInt64(source) << 32 | UInt64(me))
        steals += 1
        return thread
    }

    private static func pop(_ cpu: Int) -> ThreadPointer? {
        let thread = cpus[cpu].deadline.pop() ?? cpus[cpu].fair.pop()
        thread?.pointee.runQueue = .none
        return thread
    }

    /// Moves throttled threads whose period has started to the deadline
    /// queue, and arms a timer for the next one. On `cpu` itself.
    private static func refreshEligibility(_ cpu: Int, _ now: UInt64) {
        while let first = cpus[cpu].throttled.head, first.pointee.periodStart <= now {
            _ = cpus[cpu].throttled.pop()
            first.pointee.queueKey = first.pointee.absoluteDeadline
            first.pointee.runQueue = .deadline
            cpus[cpu].deadline.push(first)
        }
        let want = cpus[cpu].throttled.head?.pointee.periodStart ?? 0
        guard want != cpus[cpu].eligibilityAt else { return }
        if cpus[cpu].eligibilityTimer != 0 {
            Timers.cancel(cpus[cpu].eligibilityTimer)
            cpus[cpu].eligibilityTimer = 0
        }
        cpus[cpu].eligibilityAt = want
        if want != 0 {
            cpus[cpu].eligibilityTimer = Timers.arm(deadline: want, eligibilityReached, 0) ?? 0
        }
    }

    private static let eligibilityReached: Timers.Callback = { _, _ in
        lock.lockMasked()
        let me = Int(Cpu.current)
        cpus[me].eligibilityTimer = 0
        cpus[me].eligibilityAt = 0
        lock.unlockMasked()
        requestPreemption()
    }

    /// Whether `candidate` (ready on this CPU) should replace `current`.
    private static func preempts(_ candidate: ThreadPointer, _ current: ThreadPointer) -> Bool {
        if current.pointee.isIdle { return true }
        guard candidate.pointee.runQueue == .deadline else { return false }  // fair waits for the slice
        return current.pointee.effective.discipline == .fair
            || candidate.pointee.absoluteDeadline < current.pointee.absoluteDeadline
    }

    // MARK: Switching (lock held, interrupts masked)

    /// Queues a thread that has just become runnable (spawned, woken) on
    /// the CPU chosen for it, and makes that CPU reschedule if it should
    /// run before what is running there.
    private static func makeReady(_ thread: ThreadPointer) {
        let now = Clock.now()
        if thread.pointee.effective.discipline == .deadline {
            replenishOnWake(thread, now)
        }
        let from = thread.pointee.cpu
        let cpu = place(thread)
        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_WAKE), UInt64(thread.pointee.traceId), UInt64(cpu))
        if cpu != from {
            Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_MIGRATE), UInt64(thread.pointee.traceId),
                        UInt64(from) << 32 | UInt64(cpu))
        }
        if thread.pointee.effective.discipline == .fair {
            // Its lag, carried to this CPU; a sleeper gets at most half the
            // target latency of credit.
            let floor = cpus[cpu].minVruntime
            let lag = max(thread.pointee.lag, -Int64(targetLatency / 2))
            thread.pointee.vruntime = lag < 0 ? floor &- UInt64(-lag) : floor &+ UInt64(lag)
        }
        enqueue(thread, on: cpu, now)
        let me = Int(Cpu.current)
        let current = cpus[cpu].current!
        if thread.pointee.runQueue == .throttled {
            if cpu == me { refreshEligibility(me, now) } else { kick(cpu) }
        } else if preempts(thread, current)
                    || (current.pointee.effective.discipline == .fair && cpus[cpu].sliceTimer == 0) {
            requestPreemption(on: cpu)
        }
    }

    /// Where a runnable thread should go. Deadline threads: the CPU their
    /// reservation was admitted on (inherited deadline work stays put).
    /// Fair: the CPU `FairPlacement` prefers, of those it may run on.
    private static func place(_ thread: ThreadPointer) -> Int {
        if let context = thread.pointee.context, context.pointee.cpu >= 0 { return context.pointee.cpu }
        let last = thread.pointee.cpu
        if thread.pointee.effective.discipline == .deadline, allowed(thread, on: last) { return last }
        var best: FairPlacement.Candidate? = nil
        for step in 0..<Smp.count {
            let cpu = (last + step) % Smp.count
            guard allowed(thread, on: cpu) else { continue }
            let busy = cpus[cpu].current != cpus[cpu].idle ? 1 : 0
            let here = FairPlacement.Candidate(cpu: cpu, load: cpus[cpu].queuedCount + busy,
                                               capacity: cpus[cpu].capacity, isLast: cpu == last)
            if let b = best, !FairPlacement.prefers(here, over: b) { continue }
            best = here
        }
        guard let best else { panic("sched: no CPU a thread may run on") }
        return best.cpu
    }

    /// Switches this CPU to its best runnable thread. The caller has set
    /// the running thread's new state: `.ready` (preempted or yielding: it
    /// is charged and competes again), `.blocked`, `.dead`, or `.running`
    /// (keeps the CPU if nothing is runnable). Returns when this thread
    /// next runs, with the lock held.
    private static func switchAway() {
        let me = Int(Cpu.current)
        let held = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!.pointee.spinLocksHeld
        if held != 0 { switchingHoldingSpinLocks(held) }
        _ = preemptPending.bitwiseAnd(~(1 << UInt64(me)), ordering: .relaxed)
        let now = Clock.now()
        let current = cpus[me].current!
        charge(current, me, now)
        if !current.pointee.isIdle {
            switch current.pointee.state {
            case .ready:
                requeue(current, me, now)
            case .blocked, .dead:
                if current.pointee.effective.discipline == .fair {
                    current.pointee.lag = Int64(bitPattern: current.pointee.vruntime &- cpus[me].minVruntime)
                }
            case .running:
                break
            }
        }
        refreshEligibility(me, now)
        // About to idle: take waiting work from a busier CPU first.
        if !cpus[me].hasRunnable, current.pointee.state != .running || current.pointee.isIdle,
           let stolen = steal(me) {
            enqueue(stolen, on: me, now)
        }
        let next = pop(me) ?? (current.pointee.state == .running ? current : cpus[me].idle!)
        // Leaving the idle thread (an interrupt can switch away mid-poll):
        // this CPU no longer polls, so wakers must send IPIs again. Under
        // the lock, as `kick` is: a waker sees the bit cleared or enqueued
        // before this switch chose.
        if current.pointee.isIdle, next != current {
            _ = pollingCpus.bitwiseAnd(~(1 << UInt64(me)), ordering: .sequentiallyConsistent)
        }
        if next != current, next.pointee.readySince != 0, now > next.pointee.readySince {
            next.pointee.queueTime &+= now - next.pointee.readySince
        }
        next.pointee.state = .running
        next.pointee.runStart = now
        advanceMinVruntime(me, next)
        armSlice(for: next, on: me, now)
        guard next != current else { return }

        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_SWITCH), UInt64(next.pointee.traceId),
                    UInt64(stateCode(current.pointee.state)))
        unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!.pointee.traceThread = next.pointee.traceId
        next.pointee.cpu = me
        next.pointee.cpusSeen |= 1 << UInt64(me)
        next.pointee.switchesIn += 1
        if current.pointee.isIdle { current.pointee.state = .ready }
        cpus[me].switches += 1
        cpus[me].previous = current
        cpus[me].current = next
        // Kernel threads run on the kernel's tables alone, so a user
        // address space is loaded only where its threads run.
        if next.pointee.aspace != cpus[me].activeAspace {
            UserAspaces.activate(next.pointee.aspace, replacing: cpus[me].activeAspace)
            cpus[me].activeAspace = next.pointee.aspace
        }
        // Ext 7 (K15b): user code changes its own PKRU (WRPKRU opens a JIT
        // key's writes), so the outgoing thread's is read back first; the
        // per-CPU cache then matches the hardware for the next load.
        #if arch(x86_64)
        if Jit.mechanism == .protectionKeys, current.pointee.aspace != nil {
            current.pointee.pkru = arch_read_pkru()
            cpus[me].pkru = current.pointee.pkru
        }
        #endif
        loadPkru(next.pointee.pkru, me)
        switchUserTls(from: current, to: next, me)
        if next.pointee.debugState != 0 || cpus[me].debugLoaded { HardwareDebug.switchTo(next, loaded: &cpus[me].debugLoaded) }
        if let aspace = next.pointee.aspace {
            IoPorts.switched(to: aspace, me)
            loadPacKey(aspace)
        }
        setKernelStack(next.pointee.stack.top)
        Sampler.switched(to: next)
        Pmu.switched(from: current, to: next)
        // User FP/SIMD state (K6d): out of the registers for the thread
        // leaving, in for the one arriving. Nothing in between uses FP.
        if current.pointee.extendedState != 0 {
            unsafe arch_xstate_save(UnsafeMutableRawPointer(bitPattern: UInt(current.pointee.extendedState))!)
        }
        if next.pointee.extendedState != 0 {
            unsafe arch_xstate_restore(UnsafeRawPointer(bitPattern: UInt(next.pointee.extendedState))!)
        }
        unsafe arch_context_switch(UnsafeMutablePointer<UInt64>(bitPattern: UInt(current.address))!,
                                   next.pointee.savedSp)
        finishSwitch()
    }

    /// A preempted or yielding thread competes again: on this CPU, or
    /// wherever it may run now if this CPU no longer takes it. A deadline
    /// thread out of budget waits for its next period.
    private static func requeue(_ thread: ThreadPointer, _ me: Int, _ now: UInt64) {
        // A borrowed context's budget ran out (ext 5, K14e): an overrun on
        // that context, and the thread carries on on its own profile (the
        // context's next wakeup gets a budget again at its next period).
        if thread.pointee.borrowing, thread.pointee.remaining <= 0 {
            if !thread.pointee.budgetYielded { overrun(thread) }
            thread.pointee.budgetYielded = false
            giveBack(thread, now)
        }
        if thread.pointee.effective.discipline == .deadline, thread.pointee.remaining <= 0 {
            if !thread.pointee.budgetYielded { overrun(thread) }
            thread.pointee.budgetYielded = false
            nextPeriod(thread, now)
        }
        if allowed(thread, on: me), thread.pointee.context.map({ $0.pointee.cpu < 0 || $0.pointee.cpu == me }) ?? true {
            enqueue(thread, on: me, now)
        } else {
            // It may not stay (affinity, a reservation, its context): moved
            // with its lag rebased onto the new CPU's minimum, capped as at a
            // wakeup. It used to keep this CPU's vruntime, and arriving from
            // a CPU it had to itself it waited ~300 ms behind the new CPU's
            // threads (found with K13j's stealing).
            let lag = max(Int64(bitPattern: thread.pointee.vruntime &- cpus[me].minVruntime), -Int64(targetLatency / 2))
            thread.pointee.lag = lag
            let cpu = place(thread)
            if thread.pointee.effective.discipline == .fair {
                let floor = cpus[cpu].minVruntime
                thread.pointee.vruntime = lag < 0 ? floor &- UInt64(-lag) : floor &+ UInt64(lag)
            }
            enqueue(thread, on: cpu, now)
            requestPreemption(on: cpu)
        }
    }

    /// The budget ran out before the work was done (ext 3).
    private static func overrun(_ thread: ThreadPointer) {
        // Its own context's budget only, not one lent or inherited.
        guard let context = thread.pointee.context, thread.pointee.effective == context.pointee.profile else { return }
        context.pointee.overruns += 1
        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_OVERRUN), context.pointee.overruns)
        if context.pointee.overrunSource != 0 {
            PacketSourcePointer(address: context.pointee.overrunSource)
                .fire(value: context.pointee.overruns, schedulerLocked: true)
        }
    }

    private static func advanceMinVruntime(_ cpu: Int, _ running: ThreadPointer) {
        var floor = UInt64.max
        if !running.pointee.isIdle, running.pointee.effective.discipline == .fair {
            floor = running.pointee.vruntime
        }
        if let first = cpus[cpu].fair.head { floor = min(floor, first.pointee.vruntime) }
        if floor != .max, floor > cpus[cpu].minVruntime { cpus[cpu].minVruntime = floor }
    }

    /// The first thing a thread does after being switched to, on the CPU
    /// that switched to it: deal with the thread that was switched away
    /// from, now that its stack is no longer in use.
    static func finishSwitch() {
        let me = Int(Cpu.current)
        guard let previous = cpus[me].previous else { return }
        cpus[me].previous = nil
        if previous.pointee.state == .dead {
            previous.pointee.switchedOut = true
            if !leaverWaiters.pointee.isEmpty { wakeAll(leaverWaiters) }
            if previous.pointee.detached {
                zombies.push(previous)
            } else {
                wakeAll(exitWaiters)
            }
        }
    }

    /// The running thread's timer: a deadline thread's remaining budget
    /// (enforcement), or a fair thread's share of the target latency when
    /// others are waiting (none when it is alone: tickless).
    private static func armSlice(for thread: ThreadPointer, on me: Int, _ now: UInt64) {
        if cpus[me].sliceTimer != 0 {
            Timers.cancel(cpus[me].sliceTimer)
            cpus[me].sliceTimer = 0
        }
        guard !thread.pointee.isIdle else { return }
        var length: UInt64
        switch thread.pointee.effective.discipline {
        case .deadline:
            let remaining = UInt64(max(0, thread.pointee.remaining))
            length = remaining * SchedScale.capacityOne / cpus[me].capacity
        case .fair:
            guard cpus[me].hasRunnable else { return }
            var total = thread.pointee.effective.weight
            var cursor = cpus[me].fair.head
            while let waiting = cursor {
                total += waiting.pointee.effective.weight
                cursor = waiting.pointee.next
            }
            length = max(minimumGranularity, targetLatency * thread.pointee.effective.weight / max(1, total))
        }
        cpus[me].sliceTimer = Timers.arm(deadline: now + max(1, length), sliceExpired, 0) ?? 0
    }

    private static let sliceExpired: Timers.Callback = { _, _ in
        lock.lockMasked()
        cpus[Int(Cpu.current)].sliceTimer = 0
        lock.unlockMasked()
        requestPreemption()
    }

    // MARK: Preemption

    /// Asks `cpu` to reschedule: this one at its next preemption point,
    /// another by IPI.
    private static func requestPreemption(on cpu: Int) {
        if cpu == Int(Cpu.current) { requestPreemption() } else { kick(cpu) }
    }

    /// Asks this CPU to reschedule when the current interrupt returns.
    /// Interrupts masked (IPI and timer handlers).
    static func requestPreemption() {
        _ = preemptPending.bitwiseOr(1 << UInt64(Cpu.current), ordering: .relaxed)
    }

    /// Called as an interrupt returns (and at `locked`'s exit): switches
    /// threads if asked to and the running one should give way: its budget
    /// or slice is used up, or an eligible deadline thread comes first.
    static func preemptIfRequested() {
        // Masked from here: the syscall path calls this with interrupts on,
        // and a thread preempted between reading its CPU and taking the lock
        // took it in another CPU's name (rv64 caught it: "released by a CPU
        // that doesn't hold it").
        let saved = arch_interrupts_save()
        defer { arch_interrupts_restore(saved) }
        guard started.load(ordering: .acquiring),
              preemptPending.load(ordering: .relaxed) & (1 << UInt64(Cpu.current)) != 0 else { return }
        lock.lockMasked()
        // Loop: the thread switched to may raise a new request in
        // `finishSwitch` (a wakeup onto this CPU). `me` is read afresh each
        // time round: after switchAway this thread may be running on
        // another CPU, and a stale `me` would cancel that CPU's timers by
        // ids from another CPU's numbering (it cancelled a sleeper's
        // timeout).
        while true {
            let me = Int(Cpu.current)
            guard preemptPending.load(ordering: .relaxed) & (1 << UInt64(me)) != 0 else { break }
            _ = preemptPending.bitwiseAnd(~(1 << UInt64(me)), ordering: .relaxed)
            guard cpus[me].ready else { break }
            let now = Clock.now()
            refreshEligibility(me, now)
            let current = cpus[me].current!
            charge(current, me, now)
            var give = false
            var reason: UInt64 = 0
            if current.pointee.isIdle {
                give = cpus[me].hasRunnable
            } else if current.pointee.effective.discipline == .deadline, current.pointee.remaining <= 0 {
                give = true
                reason = CROI_TRACE_PREEMPT_BUDGET
            } else if let first = cpus[me].deadline.head, preempts(first, current) {
                give = true
                reason = CROI_TRACE_PREEMPT_DEADLINE
            } else if current.pointee.effective.discipline == .fair, cpus[me].sliceTimer == 0 {
                give = !cpus[me].fair.isEmpty
                reason = CROI_TRACE_PREEMPT_SLICE
            } else if !allowed(current, on: me) {
                give = true  // reserved away from it
                reason = CROI_TRACE_PREEMPT_RESERVED
            }
            if give, reason != 0 {
                Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_PREEMPT), reason)
            }
            if give {
                if !current.pointee.isIdle { current.pointee.state = .ready }
                switchAway()
            } else if !current.pointee.isIdle, cpus[me].sliceTimer == 0 {
                // Competition or its profile changed; an armed slice is left
                // alone, or requests could keep extending it.
                armSlice(for: current, on: me, now)
            }
        }
        lock.unlockMasked()
    }

    // MARK: Records

    private static func makeRecord(name: StaticString, stack: StackRange, ownsStack: Bool, entry: Thread.Entry?,
                                   argument: UInt64, isIdle: Bool, priority: Int, affinity: UInt64,
                                   cpu: Int) -> ThreadPointer {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<Thread>.size,
                                             alignment: max(16, MemoryLayout<Thread>.alignment)) else {
            panic("sched: out of memory for a thread")
        }
        unsafe raw.bindMemory(to: Thread.self, capacity: 1).initialize(
            to: Thread(name: name, stack: stack, ownsStack: ownsStack, entry: entry, argument: argument,
                       isIdle: isIdle, priority: priority, affinity: affinity, cpu: cpu))
        threadCount.wrappingAdd(1, ordering: .relaxed)
        let thread = ThreadPointer(address: UInt64(UInt(bitPattern: raw)))
        locked {
            if !isIdle {
                nextTraceId = nextTraceId % 0xFFF + 1  // 1...4095, task 0
                thread.pointee.traceId = nextTraceId
            }
            thread.pointee.allNext = allThreads
            allThreads = thread
        }
        return thread
    }

    /// Frees a thread that is dead and off its stack.
    private static func free(_ thread: ThreadPointer) {
        if let owned = thread.pointee.profileContext {
            thread.pointee.profileContext = nil
            _ = SchedContext(owning: owned)  // unbound at exit: destroyed
        }
        locked {
            if allThreads == thread {
                allThreads = thread.pointee.allNext
            } else {
                var cursor = allThreads
                while let current = cursor {
                    if current.pointee.allNext == thread {
                        current.pointee.allNext = thread.pointee.allNext
                        break
                    }
                    cursor = current.pointee.allNext
                }
            }
        }
        if thread.pointee.ownsStack {
            do throws(VmError) {
                try kernelAspace.free(thread.pointee.stack.base)
            } catch {
                panic("sched: freeing an unknown thread stack")
            }
        }
        ExtendedState.free(thread.pointee.extendedState)
        HardwareDebug.free(thread)
        Pmu.release(thread)
        let raw = unsafe UnsafeMutablePointer<Thread>(bitPattern: UInt(thread.address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
        threadCount.wrappingSubtract(1, ordering: .relaxed)
    }

    /// Frees dead detached threads. Not with the lock held.
    /// Keeps `thread`'s record from being freed until `unpin` (review fix).
    /// Its holder must know it is alive: its thread object's lock held,
    /// with the object's `thread` still set (exit clears it under that lock).
    static func pin(_ thread: ThreadPointer) {
        locked { thread.pointee.pins += 1 }
    }

    static func unpin(_ thread: ThreadPointer) {
        locked {
            thread.pointee.pins -= 1
            if thread.pointee.pins == 0, thread.pointee.reapPending {
                thread.pointee.reapPending = false
                zombies.push(thread)
            }
        }
    }

    static func reapZombies() {
        while true {
            let saved = arch_interrupts_save()
            lock.lockMasked()
            var zombie = zombies.pop()
            while let pinned = zombie, pinned.pointee.pins > 0 {  // the last unpin queues it again
                pinned.pointee.reapPending = true
                zombie = zombies.pop()
            }
            lock.unlockMasked()
            arch_interrupts_restore(saved)
            guard let zombie else { return }
            free(zombie)
        }
    }

    private static func stateCode(_ state: Thread.State) -> Int {
        switch state {
        case .ready: 0
        case .running: 1
        case .blocked: 2
        case .dead: 3
        }
    }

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

    /// Prints every CPU's and thread's scheduling state. For lockups: it
    /// takes the lock without waiting forever, and reads other CPUs' state
    /// as it finds it.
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
            out.write(hex: UInt64(unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[cpu]))!.pointee.ipiPending.load(ordering: .relaxed)))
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
            let percpu = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[cpu]))!
            out.write(", all irqs ")
            out.write(decimal: unsafe percpu.pointee.interruptCount)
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
                out.write(decimal: UInt64(max(0, thread.pointee.remaining)) / 1000)
                out.write(", period starts in ")
                writeOffset(thread.pointee.periodStart, to: out)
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

    /// Runs the calling thread in `aspace` from now on (nil: kernel only).
    /// A user address space starts it with JIT writes closed.
    static func setAspace(_ aspace: UserAspacePointer?) {
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            thread.pointee.aspace?.pointee.threads -= 1
            thread.pointee.aspace = aspace
            aspace?.pointee.threads += 1
            if aspace != cpus[me].activeAspace {
                UserAspaces.activate(aspace, replacing: cpus[me].activeAspace)
                cpus[me].activeAspace = aspace
            }
            thread.pointee.pkru = aspace == nil ? 0 : Jit.defaultUserPkru
            loadPkru(thread.pointee.pkru, me)
            if let aspace { loadPacKey(aspace) }  // a new thread's first entry
            if aspace != nil {
                // Its own TLS (review fix: the switch to a new thread, which has
                // no address space yet, loaded none, so it started with the
                // last user thread's on this CPU).
                #if arch(x86_64)
                loadUserTls(fs: thread.pointee.tls, gs: thread.pointee.gs, me)
                #elseif arch(arm64)
                arch_user_tls_write(thread.pointee.tls)
                #endif
            }
        }
    }

    /// arm64 (K14s): `aspace`'s pointer authentication key, for this CPU's
    /// next return to EL0 (cpu.S `arch_pac_load_user_key`). At each switch
    /// to a user thread and when a thread takes its address space.
    private static func loadPacKey(_ aspace: UserAspacePointer) {
        #if arch(arm64)
        let percpu = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!
        unsafe percpu.pointee.arch.pac_user_lo = aspace.pointee.pacKeyLo
        unsafe percpu.pointee.arch.pac_user_hi = aspace.pointee.pacKeyHi
        #endif
    }

    /// Opens or closes writes to JIT key `key` for the running thread only
    /// (PKU; what user space will do with WRPKRU).
    static func setJitWritable(_ key: UInt8, _ writable: Bool) {
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            let bit: UInt32 = 1 << UInt32(2 * Int(key) + 1)  // WD
            if writable { thread.pointee.pkru &= ~bit } else { thread.pointee.pkru |= bit }
            loadPkru(thread.pointee.pkru, me)
        }
    }

    /// Where this CPU enters the kernel from user mode: the running
    /// thread's kernel stack top (per-CPU; amd64 also the TSS's RSP0).
    static func setKernelStack(_ top: UInt64) {
        let percpu = unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))!
        unsafe percpu.pointee.arch.kernel_sp = top
        #if arch(x86_64)
        if unsafe percpu.pointee.arch.tss != 0 {
            unsafe UnsafeMutableRawPointer(bitPattern: UInt(percpu.pointee.arch.tss + 4))!.storeBytes(of: top, as: UInt64.self)
        }
        #endif
    }

    /// User TLS registers at a switch (see Thread.tls). Kernel threads
    /// never use them, so they leave whatever is loaded alone.
    private static func switchUserTls(from current: ThreadPointer, to next: ThreadPointer, _ me: Int) {
        #if arch(x86_64)
        guard next.pointee.aspace != nil else { return }
        loadUserTls(fs: next.pointee.tls, gs: next.pointee.gs, me)
        #elseif arch(arm64)
        if current.pointee.aspace != nil { current.pointee.tls = arch_user_tls_read() }
        if next.pointee.aspace != nil { arch_user_tls_write(next.pointee.tls) }
        #endif
    }

    #if arch(x86_64)
    private static func loadUserTls(fs: UInt64, gs: UInt64, _ me: Int) {
        if cpus[me].tls != fs {
            arch_wrmsr(0xC000_0100, fs)  // FS_BASE
            cpus[me].tls = fs
        }
        if cpus[me].gs != gs {
            arch_wrmsr(0xC000_0102, gs)  // KERNEL_GS_BASE: the user's GS while in the kernel
            cpus[me].gs = gs
        }
    }
    #endif

    /// Sets the running thread's user FS or GS base (amd64,
    /// object_set_property's REGISTER_FS/GS), loaded at once.
    static func setUserTls(fs: UInt64? = nil, gs: UInt64? = nil) {
        #if arch(x86_64)
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            if let fs { thread.pointee.tls = fs }
            if let gs { thread.pointee.gs = gs }
            loadUserTls(fs: thread.pointee.tls, gs: thread.pointee.gs, me)
        }
        #endif
    }

    private static func loadPkru(_ value: UInt32, _ me: Int) {
        #if arch(x86_64)
        guard Jit.mechanism == .protectionKeys, cpus[me].pkru != value else { return }
        arch_write_pkru(value)
        cpus[me].pkru = value
        #endif
    }

    /// CPUs that have an idle thread and take threads.
    static var readyCpuCount: Int {
        locked {
            var count = 0
            for i in 0..<Smp.count where cpus[i].ready { count += 1 }
            return count
        }
    }

    static func switches(onCpu cpu: Int) -> UInt64 {
        locked { cpus[cpu].switches }
    }
}
