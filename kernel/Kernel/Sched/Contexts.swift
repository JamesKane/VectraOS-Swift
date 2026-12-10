import CKernel

/// Scheduling contexts: admission, binding and profiles, the handoff of an
/// interrupt's context, and CPUs reserved for a tag.
extension Scheduler {
    // MARK: Scheduling contexts (ext 2, 3, 4, 8, 10)

    static func makeContext(_ profile: Profile, cpu: Int, account: AccountPointer?, wallUtilization: UInt64,
                            reservation: UInt32) -> SchedContextPointer? {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<SchedContextRecord>.size) else { return nil }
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
    /// `replacing`: a thread whose own context this one is to take the place of
    /// (a profile applied again), which admission doesn't count.
    static func admit(_ params: DeadlineParams, affinity: UInt64, account: AccountPointer?,
                      reservation: UInt32, replacing: ThreadPointer? = nil) throws(AdmissionRefusal) -> SchedContextPointer {
        guard params.isValid else { throw .invalidParameters }
        let utilization = params.utilization
        let decision = locked { () -> (cpu: Int, wall: UInt64, refusal: AdmissionRefusal?) in
            let old = replacing?.pointee.profileContext
            let oldCpu = old?.pointee.cpu ?? -1
            let oldWall = old?.pointee.wallUtilization ?? 0
            if let account {
                var used = account.pointee.used
                if let old, old.pointee.account == account { used -= old.pointee.profile.params.utilization }
                if used + utilization > account.pointee.limit { return (-1, 0, .accountExhausted) }
            }
            var best = -1, bestWall: UInt64 = 0
            var closest = -1, closestLoad = UInt64.max
            for cpu in 0..<Smp.count {
                guard cpus[cpu].ready, affinity & (1 << UInt64(cpu)) != 0,
                      cpus[cpu].reservation == reservation else { continue }
                let wall = utilization * SchedScale.capacityOne / cpus[cpu].capacity
                let load = cpus[cpu].admitted - (cpu == oldCpu ? oldWall : 0) + wall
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
        guard let context = makeContext(.deadline(params), cpu: decision.cpu, account: account,
                                        wallUtilization: decision.wall, reservation: reservation) else {
            locked {
                cpus[decision.cpu].admitted -= decision.wall
                if let account { account.pointee.used -= utilization }
            }
            throw .noMemory
        }
        return context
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

    /// Pins the current thread to CPU 0 and waits, up to 100 ms, until it
    /// runs there (a wakeup moves it).
    static func moveToBootCpu() {
        applyProfile(current, weight: nil, context: nil, affinity: 1)
        for _ in 0..<100 where Cpu.current != 0 { sleep(until: Clock.now() + 1_000_000) }
    }

    /// Applies a profile object's settings to `thread` (K8c): a CPU mask,
    /// then either a fair weight (leaving any context) or a deadline context
    /// it will own. A context it owned before is destroyed. False, with
    /// nothing changed, for a mask alone that leaves out the CPU the thread's
    /// own deadline was admitted on.
    @discardableResult
    static func applyProfile(_ thread: ThreadPointer, weight: UInt64?, context: consuming SchedContext?,
                             affinity: UInt64?) -> Bool {
        let owned = context?.leak()
        var applied = true
        let old = locked { () -> SchedContextPointer? in
            guard thread.pointee.state != .dead else { return owned }  // exited while pinned: nothing to apply
            if weight == nil, owned == nil, let affinity, let cpu = admittedCpu(thread),
               affinity & (1 << UInt64(cpu)) == 0 {
                applied = false
                return nil
            }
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
        return applied
    }

    /// The CPU `thread`'s own deadline was admitted on, if it has one (not
    /// that of a context it borrows).
    private static func admittedCpu(_ thread: ThreadPointer) -> Int? {
        let own: SchedContextPointer?
        if let home = thread.pointee.home { own = home.context } else { own = thread.pointee.context }
        guard let own, own.pointee.cpu >= 0 else { return nil }
        return own.pointee.cpu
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

    static func attach(_ thread: ThreadPointer, _ context: SchedContextPointer) {
        context.pointee.boundThreads += 1
        thread.pointee.context = context
        setProfile(thread, computeEffective(thread), Clock.now())
    }

    static func detachContext(_ thread: ThreadPointer) {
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
            makeReadyAgain(thread)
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
        cpus[cpu].reservation = tag
        var movers = QueueHead()
        while let thread = cpus[cpu].fair.head ?? cpus[cpu].deadline.head ?? cpus[cpu].throttled.head {
            dequeue(thread, cpu)
            movers.push(thread)
        }
        while let thread = movers.pop() { makeReadyAgain(thread) }
        requestPreemption(on: cpu)
    }

    // MARK: Handoff (ext 5)

    /// `thread` (waking) runs on `context` from now, with the context's
    /// period and budget (`makeReady` then applies the CBS rule to them, as
    /// for a thread's own), unless that budget is spent until the next
    /// period: then it wakes on its own profile. Lock held.
    static func borrow(_ context: SchedContextPointer, for thread: ThreadPointer, _ now: UInt64) {
        let params = context.pointee.profile.params
        let budget = context.pointee.handoff ?? Budget(params, from: now)
        context.pointee.handoff = budget
        guard budget.remaining > 0 || now >= budget.periodStart + params.period else { return }
        thread.pointee.home = Thread.Home(context: thread.pointee.context, budget: thread.pointee.budget)
        thread.pointee.context = context
        context.pointee.boundThreads += 1
        context.pointee.borrower = thread
        thread.pointee.effective = computeEffective(thread)
        thread.pointee.budget = budget
    }

    /// Ends `thread`'s run on a borrowed context (charged first if
    /// running): what is left of the budget goes back to the context, and
    /// the thread to its own context and budget. Not its queue: the caller
    /// takes it off one first. Lock held.
    static func giveBack(_ thread: ThreadPointer, _ now: UInt64) {
        guard let home = thread.pointee.home, let context = thread.pointee.context else { return }
        if thread.pointee.state == .running { charge(thread, thread.pointee.cpu, now) }
        context.pointee.handoff = thread.pointee.budget
        context.pointee.borrower = nil
        context.pointee.boundThreads -= 1
        thread.pointee.context = home.context
        thread.pointee.home = nil
        let profile = computeEffective(thread)
        thread.pointee.effective = profile
        switch profile.discipline {
        case .deadline:
            thread.pointee.budget = home.budget
            if home.budget.deadline <= now { startPeriod(thread, now) }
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
            giveBackForChange(thread)
            reposition(thread)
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
}
