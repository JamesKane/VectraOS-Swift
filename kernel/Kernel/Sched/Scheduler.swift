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
///
/// Here: bring-up, threads, run queues, switching and preemption. Its other
/// parts are extensions beside this file: Waiting, Inheritance, Contexts,
/// Capacity, SchedulerDump and UserRegisters. What they share isn't private,
/// but is the scheduler's own: nothing outside Sched/ uses `cpus` or the
/// queues.
enum Scheduler {
    static let lock = SpinLock()
    static var targetLatency: UInt64 { 16_000_000 }      // ns (Zircon's default)
    static var minimumGranularity: UInt64 { 750_000 }    // ns
    /// Admitted deadline utilization per CPU stays below this, leaving
    /// room for fair threads and interrupts.
    static var admissionBound: UInt64 { SchedScale.one * 85 / 100 }

    nonisolated(unsafe) static var cpus = InlineArray<64, CpuScheduler>(repeating: CpuScheduler())
    static let preemptPending = Atomic<UInt64>(0)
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
    nonisolated(unsafe) static var allThreads: ThreadPointer?
    nonisolated(unsafe) private static var nextTraceId: UInt32 = 0
    /// Every scheduling context, linked through `next`.
    nonisolated(unsafe) static var contexts: SchedContextPointer?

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
        let bootstrap = unsafe makeRecord(name: "bootstrap", stack: stack, ownsStack: false, entry: nil, argument: 0,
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
        let idle = unsafe makeRecord(name: "idle", stack: idleStack, ownsStack: false, entry: idleEntry, argument: 0,
                              isIdle: true, priority: 0, affinity: 1, cpu: 0)
        idle.pointee.savedSp = arch_thread_prepare(idleStack.top, idle.address)
        let saved = arch_interrupts_save()
        lock.lockMasked()
        for cpu in 0..<Smp.count {
            cpus[cpu].capacity = max(1, estimates[cpu] * SchedScale.capacityOne / biggest)
            cpus[cpu].ownCapacity = cpus[cpu].capacity
        }
        cpus[0].current = bootstrap
        Cpu.here.pointee.traceThread = bootstrap.pointee.traceId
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
        let idle = unsafe makeRecord(name: "idle", stack: stack, ownsStack: false, entry: nil, argument: 0,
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
            let percpu = Cpu.here
            // Before polling too: it takes interrupts, and a cancelled
            // timer's stale deadline would be one.
            Timers.settle()
            let waiting = Clock.now()
            percpu.pointee.stats.idleSince = waiting
            if idlePollWindow != 0, poll(me) {
                percpu.pointee.stats.idleSince = 0
                percpu.pointee.stats.idleTime += Clock.now() - waiting
                continue
            }
            // A wakeup aimed here after the check above sends an IPI, and a
            // throttled thread's period start has a timer: either ends the
            // wait. Settled again: an idle thread switched away part way
            // through its poll comes back there, past the settle above (a
            // stale slice timer woke Todhchai's 10 s nanosleep once).
            Timers.settle()
            Idle.enter(me)  // K15c: the deepest state the next timer and the wake-latency bound allow
            percpu.pointee.stats.idleSince = 0
            percpu.pointee.stats.idleTime += Clock.now() - waiting
            percpu.pointee.stats.idleWakeups += 1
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

    /// Asks another CPU to reschedule: its request bit, and an IPI unless
    /// its idle loop is polling for that bit. Scheduler lock held.
    static func kick(_ cpu: Int) {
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
        // The record and the register state first: a start with no memory
        // fails here, with nothing running.
        guard let memory = unsafe allocateRecord() else { throw .outOfMemory }
        var area: UInt64 = 0
        if extendedState {
            guard let made = ExtendedState.tryAllocate() else {
                unsafe heap.free(memory)
                throw .outOfMemory
            }
            area = made
        }
        let stack: StackRange
        do throws(VmError) {
            stack = try KernelStack().keepForever()
        } catch {
            ExtendedState.free(area)
            unsafe heap.free(memory)
            throw error
        }
        var affinity = allCpus
        if let cpu {
            guard cpu < Smp.count else { panic("sched: spawn on a CPU that doesn't exist") }
            affinity = 1 << UInt64(cpu)
        }
        let thread = unsafe makeRecord(memory: memory, name: name, stack: stack, ownsStack: true, entry: entry,
                                       argument: argument, isIdle: false, priority: priority, affinity: affinity,
                                       cpu: Int(Cpu.current))
        thread.pointee.savedSp = arch_thread_prepare(stack.top, thread.address)
        thread.pointee.extendedState = area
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
            Cpu.here.pointee.stats.yields += 1
            let thread = cpus[me].current!
            let now = Clock.now()
            charge(thread, me, now)
            if thread.pointee.effective.discipline == .deadline {
                thread.pointee.budget.remaining = 0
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

    // MARK: Run queues (lock held)

    /// The tag a thread's context reserves CPUs for, or 0.
    static func tag(_ thread: ThreadPointer) -> UInt32 {
        let own = thread.pointee.context?.pointee.reservation ?? 0
        return own != 0 ? own : thread.pointee.reservation
    }

    /// Whether `thread` belongs on `cpu`. A thread holding a lock that pins
    /// it (`migrateDisabled`, D221) only where it is, before anything else
    /// is asked; else the CPU its reservation was admitted on and no other,
    /// whatever its mask and tag say; without one, a CPU of its mask that
    /// takes its tag. `place` finds such a CPU.
    static func mayRun(_ thread: ThreadPointer, on cpu: Int) -> Bool {
        if thread.pointee.migrateDisabled > 0 { return cpu == thread.pointee.cpu }
        if let context = thread.pointee.context, context.pointee.cpu >= 0 { return context.pointee.cpu == cpu }
        return thread.pointee.affinity & (1 << UInt64(cpu)) != 0 && takes(cpu, tag(thread))
    }

    /// Whether `cpu` runs threads of reservation `tag`.
    private static func takes(_ cpu: Int, _ tag: UInt32) -> Bool {
        cpus[cpu].ready && cpus[cpu].reservation == tag
    }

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
    static func charge(_ thread: ThreadPointer, _ cpu: Int, _ now: UInt64) {
        guard !thread.pointee.isIdle, now > thread.pointee.runStart else { return }
        let elapsed = now - thread.pointee.runStart
        thread.pointee.runStart = now
        thread.pointee.totalRuntime &+= elapsed
        switch thread.pointee.effective.discipline {
        case .fair:
            thread.pointee.vruntime &+= elapsed * SchedScale.capacityOne / max(1, thread.pointee.effective.weight)
        case .deadline:
            thread.pointee.budget.remaining -= Int64(elapsed * cpus[cpu].capacity / SchedScale.capacityOne)
        }
    }

    /// A fresh period starting now. (V1 cut ext 10's alignment to a display
    /// timeline, D27: a thread that sleeps until its vblank starts its
    /// period there.)
    static func startPeriod(_ thread: ThreadPointer, _ now: UInt64) {
        thread.pointee.budget = Budget(thread.pointee.effective.params, from: now)
    }

    /// The period after the current one (or now, if that has passed too).
    private static func nextPeriod(_ thread: ThreadPointer, _ now: UInt64) {
        let params = thread.pointee.effective.params
        let start = thread.pointee.budget.periodStart + params.period
        thread.pointee.budget = Budget(params, from: start + params.deadline <= now ? now : start)
    }

    /// The CBS wakeup rule (lib/cbs, host-tested with given times).
    private static func replenishOnWake(_ thread: ThreadPointer, _ now: UInt64) {
        let params = thread.pointee.effective.params
        switch CbsRule.onWake(remaining: thread.pointee.budget.remaining, periodStart: thread.pointee.budget.periodStart,
                              absoluteDeadline: thread.pointee.budget.deadline, period: params.period,
                              capacity: params.capacity, now: now) {
        case .keep: break
        case .startNow: startPeriod(thread, now)
        case .nextPeriod: nextPeriod(thread, now)
        }
    }

    /// Puts a ready thread on `cpu`'s run queues.
    static func enqueue(_ thread: ThreadPointer, on cpu: Int, _ now: UInt64) {
        if thread.pointee.state != .ready { thread.pointee.readySince = now }
        thread.pointee.state = .ready
        thread.pointee.cpu = cpu
        switch thread.pointee.effective.discipline {
        case .fair:
            thread.pointee.queueKey = thread.pointee.vruntime
            thread.pointee.runQueue = .fair
            cpus[cpu].fair.push(thread)
        case .deadline:
            if thread.pointee.budget.periodStart > now {
                thread.pointee.queueKey = thread.pointee.budget.periodStart
                thread.pointee.runQueue = .throttled
                cpus[cpu].throttled.push(thread)
            } else {
                thread.pointee.queueKey = thread.pointee.budget.deadline
                thread.pointee.runQueue = .deadline
                cpus[cpu].deadline.push(thread)
            }
        }
    }

    static func dequeue(_ thread: ThreadPointer, _ cpu: Int) {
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
                guard mayRun(thread, on: me) else { continue }
                source = cpu
                sourceCount = cpus[cpu].fair.count
                candidate = thread
                break
            }
        }
        guard let thread = candidate else { return nil }
        dequeue(thread, source)
        noteLag(thread, on: source)
        applyLag(thread, on: me)
        Trace.event(CROI_TRACE_SCHED, UInt16(CROI_TK_MIGRATE), UInt64(thread.pointee.traceId),
                    UInt64(source) << 32 | UInt64(me))
        steals += 1
        return thread
    }

    /// Keeps how far `thread` is ahead of `cpu`'s minimum (behind: below 0)
    /// as it leaves, for `applyLag` where it goes.
    private static func noteLag(_ thread: ThreadPointer, on cpu: Int) {
        thread.pointee.lag = Int64(bitPattern: thread.pointee.vruntime &- cpus[cpu].minVruntime)
    }

    /// Puts `thread` as far from `cpu`'s minimum as it was from the last
    /// one's, with at most half the target latency of credit: a thread long
    /// asleep or queued can lag a minimum (which never decreases) by far, and
    /// uncapped that starved everything on its new CPU (300 ms in the EDF
    /// self-test's reservation part).
    private static func applyLag(_ thread: ThreadPointer, on cpu: Int) {
        let lag = max(thread.pointee.lag, -Int64(targetLatency / 2))
        thread.pointee.vruntime = cpus[cpu].minVruntime &+ UInt64(bitPattern: lag)
    }

    private static func pop(_ cpu: Int) -> ThreadPointer? {
        let thread = cpus[cpu].deadline.pop() ?? cpus[cpu].fair.pop()
        thread?.pointee.runQueue = .none
        return thread
    }

    /// Moves throttled threads whose period has started to the deadline
    /// queue, and arms a timer for the next one. On `cpu` itself.
    private static func refreshEligibility(_ cpu: Int, _ now: UInt64) {
        while let first = cpus[cpu].throttled.head, first.pointee.budget.periodStart <= now {
            _ = cpus[cpu].throttled.pop()
            first.pointee.queueKey = first.pointee.budget.deadline
            first.pointee.runQueue = .deadline
            cpus[cpu].deadline.push(first)
        }
        let want = cpus[cpu].throttled.head?.pointee.budget.periodStart ?? 0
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
            || candidate.pointee.budget.deadline < current.pointee.budget.deadline
    }

    // MARK: Switching (lock held, interrupts masked)

    /// Queues a thread that has just become runnable (spawned, woken) on
    /// the CPU chosen for it, and makes that CPU reschedule if it should
    /// run before what is running there.
    static func makeReady(_ thread: ThreadPointer) {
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
        if thread.pointee.effective.discipline == .fair { applyLag(thread, on: cpu) }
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

    /// `makeReady` for a thread that was queued (and is off its queue now):
    /// its lag is where it stood there, not what it last blocked with.
    static func makeReadyAgain(_ thread: ThreadPointer) {
        if thread.pointee.effective.discipline == .fair { noteLag(thread, on: thread.pointee.cpu) }
        makeReady(thread)
    }

    /// Where a runnable thread should go. Deadline threads: the CPU their
    /// reservation was admitted on (inherited deadline work stays put).
    /// Fair: the CPU `FairPlacement` prefers, of those it may run on. A
    /// thread whose mask names none (its CPUs were reserved for others) runs
    /// outside it, staying where it is if it can.
    private static func place(_ thread: ThreadPointer) -> Int {
        if thread.pointee.migrateDisabled > 0 { return thread.pointee.cpu }  // pinned while it holds a lock (D221)
        if let context = thread.pointee.context, context.pointee.cpu >= 0 { return context.pointee.cpu }
        let last = thread.pointee.cpu
        if thread.pointee.effective.discipline == .deadline, mayRun(thread, on: last) { return last }
        var best: FairPlacement.Candidate? = nil
        for step in 0..<Smp.count {
            let cpu = (last + step) % Smp.count
            guard mayRun(thread, on: cpu) else { continue }
            let busy = cpus[cpu].current != cpus[cpu].idle ? 1 : 0
            let here = FairPlacement.Candidate(cpu: cpu, load: cpus[cpu].queuedCount + busy,
                                               capacity: cpus[cpu].capacity, isLast: cpu == last)
            if let b = best, !FairPlacement.prefers(here, over: b) { continue }
            best = here
        }
        if let best { return best.cpu }
        let tag = tag(thread)
        for step in 0..<Smp.count where takes((last + step) % Smp.count, tag) { return (last + step) % Smp.count }
        panic("sched: no CPU a thread may run on")
    }

    /// Switches this CPU to its best runnable thread. The caller has set
    /// the running thread's new state: `.ready` (preempted or yielding: it
    /// is charged and competes again), `.blocked`, `.dead`, or `.running`
    /// (keeps the CPU if nothing is runnable). Returns when this thread
    /// next runs, with the lock held.
    static func switchAway() {
        let me = Int(Cpu.current)
        let held = Cpu.here.pointee.spinLocksHeld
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
                if current.pointee.effective.discipline == .fair { noteLag(current, on: me) }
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
        Cpu.here.pointee.traceThread = next.pointee.traceId
        next.pointee.cpu = me
        next.pointee.cpusSeen |= 1 << UInt64(me)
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
        if thread.pointee.borrowing, thread.pointee.budget.remaining <= 0 {
            budgetSpent(thread)
            giveBack(thread, now)
        }
        if thread.pointee.effective.discipline == .deadline, thread.pointee.budget.remaining <= 0 {
            budgetSpent(thread)
            nextPeriod(thread, now)
        }
        let cpu = mayRun(thread, on: me) ? me : place(thread)
        if cpu != me {
            // It may not stay (affinity, a reservation, its context): moved
            // with its lag. It used to keep this CPU's vruntime, and arriving
            // from a CPU it had to itself it waited ~300 ms behind the new
            // CPU's threads (found with K13j's stealing).
            if thread.pointee.effective.discipline == .fair {
                noteLag(thread, on: me)
                applyLag(thread, on: cpu)
            }
            requestPreemption(on: cpu)
        }
        enqueue(thread, on: cpu, now)
    }

    /// The budget ran out: unless the thread gave up the rest of it, before
    /// the work was done (ext 3).
    private static func budgetSpent(_ thread: ThreadPointer) {
        guard !thread.pointee.budgetYielded else {
            thread.pointee.budgetYielded = false
            return
        }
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
            let remaining = UInt64(max(0, thread.pointee.budget.remaining))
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
    static func requestPreemption(on cpu: Int) {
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
    /// The test inline; the switch, which tests again, out of line.
    @inline(__always)
    static func preemptIfRequested() {
        let saved = arch_interrupts_save()
        let pending = started.load(ordering: .acquiring) &&
            preemptPending.load(ordering: .relaxed) & (1 << UInt64(Cpu.current)) != 0
        arch_interrupts_restore(saved)
        if pending { preemptRequested() }
    }

    @inline(never)
    private static func preemptRequested() {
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
            } else if current.pointee.effective.discipline == .deadline, current.pointee.budget.remaining <= 0 {
                give = true
                reason = CROI_TRACE_PREEMPT_BUDGET
            } else if let first = cpus[me].deadline.head, preempts(first, current) {
                give = true
                reason = CROI_TRACE_PREEMPT_DEADLINE
            } else if !mayRun(current, on: me), place(current) != me {
                // Before the slice: a thread alone here has none.
                give = true
                reason = CROI_TRACE_PREEMPT_RESERVED
            } else if current.pointee.effective.discipline == .fair, cpus[me].sliceTimer == 0 {
                give = !cpus[me].fair.isEmpty
                reason = CROI_TRACE_PREEMPT_SLICE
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

    private static func allocateRecord() -> UnsafeMutableRawPointer? {
        unsafe heap.allocate(size: MemoryLayout<Thread>.size, alignment: max(16, MemoryLayout<Thread>.alignment))
    }

    /// A thread record in `memory`, or in memory of its own: the boot's
    /// threads, which panic without it.
    private static func makeRecord(memory: UnsafeMutableRawPointer? = nil, name: StaticString, stack: StackRange,
                                   ownsStack: Bool, entry: Thread.Entry?, argument: UInt64, isIdle: Bool,
                                   priority: Int, affinity: UInt64, cpu: Int) -> ThreadPointer {
        guard let raw = unsafe memory ?? allocateRecord() else { panic("sched: out of memory for a thread") }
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

    /// Frees dead detached threads. Not with the lock held.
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

    /// CPUs that have an idle thread and take threads.
    static var readyCpuCount: Int {
        locked {
            var count = 0
            for i in 0..<Smp.count where cpus[i].ready { count += 1 }
            return count
        }
    }
}
