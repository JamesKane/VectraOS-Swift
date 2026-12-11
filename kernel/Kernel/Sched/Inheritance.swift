import CKernel

/// Effective profiles: what a thread inherits from the waiters on the queues
/// it owns, channel calls' donation, and the kernel mutex built on it.
extension Scheduler {
    // MARK: Profiles and inheritance (lock held)

    private static func baseProfile(_ thread: ThreadPointer) -> Profile {
        thread.pointee.context?.pointee.profile ?? .fair(weight: thread.pointee.baseWeight)
    }

    /// Base profile plus what the waiters on its owned queues lend it.
    static func computeEffective(_ thread: ThreadPointer) -> Profile {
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
    static func setProfile(_ thread: ThreadPointer, _ profile: Profile, _ now: UInt64) {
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

    /// Whether the chain from `owner` (what it waits on, that queue's owner,
    /// ...) has a thread `matches` says yes to: waiting on a queue `owner`
    /// owns would then be a deadlock. A chain with no end in sight counts.
    private static func ownerChain(from owner: ThreadPointer?, has matches: (ThreadPointer) -> Bool) -> Bool {
        var cursor = owner
        for _ in 0..<1024 {
            guard let thread = cursor else { return false }
            if matches(thread) { return true }
            guard thread.pointee.state == .blocked, let next = thread.pointee.waitQueue else { return false }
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
            return (thread.pointee.budget.periodStart, thread.pointee.budget.deadline)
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
            // A blocked thread is on `queue` just when it waits on it.
            let cycle = ownerChain(from: owner) { thread in
                thread == adding || (thread.pointee.state == .blocked && thread.pointee.waitQueue == queue)
            }
            if cycle { return false }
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

    // MARK: Mutex (D221: the slow paths, under the scheduler lock)

    /// Queues `me` on a Mutex's queue, lending to `owner`, the holder it
    /// found (or the one letting it go, which then wakes a waiter), and
    /// blocks until woken.
    static func waitForMutex(_ queue: QueuePointer, _ me: ThreadPointer, lendingTo owner: ThreadPointer) {
        if owner == me { panic("mutex: recursive lock") }
        if ownerChain(from: owner, has: { $0 == me }) { panic("mutex: deadlock") }
        if queue.pointee.owner != owner {
            if let old = queue.pointee.owner {
                removeOwned(queue, from: old)
                updateEffectiveProfile(old)
            }
            addOwned(queue, to: owner)
        }
        _ = block(on: queue, deadline: .max)
    }

    /// `me` took a Mutex in its slow path: any waiters still queued lend
    /// to it.
    static func ownMutex(_ queue: QueuePointer, _ me: ThreadPointer) {
        guard !queue.pointee.isEmpty, queue.pointee.owner != me else { return }
        if let old = queue.pointee.owner {
            removeOwned(queue, from: old)
            updateEffectiveProfile(old)
        }
        addOwned(queue, to: me)
        updateEffectiveProfile(me)
    }

    /// `me` let a Mutex go with waiters marked: it stops being lent to,
    /// and the first waiter is woken to take the lock again.
    static func wakeMutexWaiter(_ queue: QueuePointer, _ me: ThreadPointer) {
        if queue.pointee.owner == me {
            removeOwned(queue, from: me)
            updateEffectiveProfile(me)
        }
        if let next = queue.pointee.pop() {
            next.pointee.waitQueue = nil
            makeReady(next)
        }
    }
}
