// SPDX-License-Identifier: BSD-3-Clause

// Suspending, resuming and killing threads (K13g, K7), generic over a
// world. Swift, with no imports: the kernel compiles this file into its own
// module (kernel/CMakeLists.txt) with its objects as the world
// (Object/Debug.swift), and the host's TaskLife target compiles the same
// file for TaskLifeCheckTests, whose world is a model the checker
// (lib/check) explores every interleaving of (D166's pattern).
//
// A thread object counts the suspensions asked of it. The scheduler's
// thread that runs it (the runner, while there is one) has the marks the
// running side reads: `suspendPending` and `killPending`. A runner looks at
// them on its way back to user mode (`wayOut`, which `entering` ends in
// too, before it first gets there), and parks while the count is above 0.
//
// Locks: process -> object -> scheduler. Interrupts are masked on the way
// out, so a preemption asked for after the last look is taken in user mode,
// and the way out runs again.
//
// What stays with the kernel, outside this file and so outside the model:
// allowing a restart (around port_wait, futex_wait and a user fault) and
// forbidding it once a packet is taken or an exception offered, rewinding
// the system call for `Restart.again`, futex_wait not sleeping once it is
// `again`, the waits that read `killPending` themselves (pager, supply), and
// a thread marking itself killed as it exits its process.

/// Whether the call a runner is in may be made again. The runner sets it;
/// a suspension ending one of its waits turns `allowed` to `again`, under
/// the scheduler lock, while the runner is blocked or by the runner itself.
public enum Restart: UInt8 {
    case never
    case allowed
    case again
}

/// What the logic touches. The world's functions are the kernel's own
/// operations, one for one.
public protocol TaskWorld {
    /// A thread object.
    associatedtype Object: Equatable
    /// The scheduler thread that runs one.
    associatedtype Runner: Equatable
    /// A process.
    associatedtype Group: Equatable

    // The thread object (its lock guards these; the count is also read
    // without it).
    static func withObjectLock<R>(_ object: Object, _ body: () -> R) -> R
    static func isDead(_ object: Object) -> Bool
    static func suspendCount(_ object: Object) -> Int
    /// The new count.
    static func addSuspendCount(_ object: Object, _ delta: Int) -> Int
    /// One of the count is its process's.
    static func heldByGroup(_ object: Object) -> Bool
    static func setHeldByGroup(_ object: Object, _ held: Bool)
    static func runner(_ object: Object) -> Runner?
    static func setRunner(_ object: Object, _ runner: Runner?)
    static func setDead(_ object: Object)
    static func killed(_ object: Object) -> Bool
    static func setKilled(_ object: Object)
    static func setSuspended(_ object: Object, _ suspended: Bool)
    /// The SUSPENDED signal, in RUNNING's place. The object's lock held.
    static func showSuspended(_ object: Object)
    /// SUSPENDED gone, and RUNNING back unless it is being killed. The
    /// object's lock held.
    static func showResumed(_ object: Object, killed: Bool)

    // The scheduler (its lock guards these; a runner reads its own marks
    // without it).
    static func withSchedulerLock<R>(_ body: () -> R) -> R
    static func killPending(_ runner: Runner) -> Bool
    static func setKillPending(_ runner: Runner)
    static func suspendPending(_ runner: Runner) -> Bool
    static func setSuspendPending(_ runner: Runner, _ pending: Bool)
    static func restart(_ runner: Runner) -> Restart
    static func setRestart(_ runner: Runner, _ restart: Restart)
    /// Blocked in a wait a kill may end.
    static func inInterruptibleWait(_ runner: Runner) -> Bool
    /// Running on another CPU.
    static func runningElsewhere(_ runner: Runner) -> Bool
    /// Ends the runner's wait (interrupted) and makes it ready.
    static func endWait(_ runner: Runner)
    /// Its CPU enters the kernel.
    static func preempt(_ runner: Runner)
    /// Wakes the thread parked on `object`.
    static func wakeParked(_ object: Object)

    // The calling runner.
    /// The thread object `me` runs, if any.
    static func object(of me: Runner) -> Object?
    /// Blocks on `object`'s suspend queue until woken or interrupted. The
    /// scheduler lock is held, and dropped while it waits.
    static func park(on object: Object)
    static func enableInterrupts(_ me: Runner)
    static func disableInterrupts(_ me: Runner)

    // A process (its lock guards its count and its threads).
    static func withGroupLock<R>(_ group: Group, _ body: () -> R) -> R
    /// Not dying or dead.
    static func isAlive(_ group: Group) -> Bool
    static func groupSuspendCount(_ group: Group) -> Int
    static func setGroupSuspendCount(_ group: Group, _ count: Int)
    /// Runs `decide` under the process's lock; if it says so, `body` for
    /// each thread the process then had, after the lock is dropped (each
    /// held meanwhile).
    static func forEachThread(_ group: Group, if decide: () -> Bool, _ body: (Object) -> Void)

    // The logic broken on purpose, as it was, for the checker to catch.
    // The kernel's world has the defaults.
    /// The way out looks at the suspend mark once.
    static var parksOnce: Bool { get }
    /// The first entry to user mode looks only at the count.
    static var entersUnchecked: Bool { get }
    /// The runner's mark changes after the object's lock is dropped.
    static var marksLate: Bool { get }
    /// A wait begins though a suspension is pending.
    static var waitsThroughSuspend: Bool { get }
    /// A process's suspension adds to and takes from each thread, and a
    /// start adds again.
    static var countsByWalk: Bool { get }
    /// The signals change after the object's lock is dropped, and a park
    /// ends without looking at the count again.
    static var signalsLate: Bool { get }
}

public extension TaskWorld {
    static var parksOnce: Bool { false }
    static var entersUnchecked: Bool { false }
    static var marksLate: Bool { false }
    static var waitsThroughSuspend: Bool { false }
    static var countsByWalk: Bool { false }
    static var signalsLate: Bool { false }
}

public enum TaskLife<W: TaskWorld> {
    // MARK: Suspending a thread

    // A thread's count and its runner's mark change together, under the
    // object's lock: one task's resume can't undo another's later suspend,
    // and the runner can't exit meanwhile (`exiting` takes that lock).

    /// One suspension more. False for a thread that is dead.
    public static func suspend(_ object: W.Object) -> Bool {
        var late: W.Runner? = nil
        let alive = W.withObjectLock(object) { () -> Bool in
            guard !W.isDead(object) else { return false }
            late = more(object)
            return true
        }
        if let late { W.withSchedulerLock { requestSuspend(late) } }
        return alive
    }

    /// One suspension fewer; the last lets the thread go on.
    public static func resume(_ object: W.Object) {
        var late: W.Runner? = nil
        W.withObjectLock(object) { late = fewer(object) }
        if let late { release(late, object) }
    }

    // Object lock held. Each gives back a runner to mark once the lock is
    // dropped, which only `marksLate` makes happen.

    private static func more(_ object: W.Object) -> W.Runner? {
        guard W.addSuspendCount(object, 1) == 1, let runner = W.runner(object) else { return nil }
        if W.marksLate { return runner }
        W.withSchedulerLock { requestSuspend(runner) }
        return nil
    }

    private static func fewer(_ object: W.Object) -> W.Runner? {
        guard W.suspendCount(object) > 0, W.addSuspendCount(object, -1) == 0, let runner = W.runner(object) else {
            return nil
        }
        if W.marksLate { return runner }
        release(runner, object)
        return nil
    }

    private static func release(_ runner: W.Runner, _ object: W.Object) {
        W.withSchedulerLock {
            W.setSuspendPending(runner, false)
            W.wakeParked(object)
        }
    }

    /// Asks `runner` to park. A restartable wait it is blocked in ends now,
    /// and one running elsewhere is preempted. Scheduler lock held.
    public static func requestSuspend(_ runner: W.Runner) {
        W.setSuspendPending(runner, true)
        if W.inInterruptibleWait(runner) {
            if W.restart(runner) != .never {
                W.setRestart(runner, .again)
                W.endWait(runner)
            }
        } else if W.runningElsewhere(runner) {
            W.preempt(runner)
        }
    }

    // MARK: Suspending a process

    // A process counts its suspensions, and while that is above 0 holds each
    // of its threads once. `hold` sets a thread to what the count now says,
    // so walks that overlap, or meet a thread created or started in between,
    // all leave it the same.

    /// One suspension more; the first suspends each of its threads. False
    /// for a process that is dying or dead.
    public static func suspend(group: W.Group) -> Bool {
        var alive = false
        W.forEachThread(group, if: { () -> Bool in
            guard W.isAlive(group) else { return false }
            alive = true
            let count = W.groupSuspendCount(group) + 1
            W.setGroupSuspendCount(group, count)
            return count == 1
        }, { object in
            if W.countsByWalk { _ = suspend(object) } else { follow(object, group) }
        })
        return alive
    }

    public static func resume(group: W.Group) {
        W.forEachThread(group, if: { () -> Bool in
            let count = W.groupSuspendCount(group)
            guard count > 0 else { return false }
            W.setGroupSuspendCount(group, count - 1)
            return count == 1 && W.isAlive(group)
        }, { object in
            if W.countsByWalk { resume(object) } else { follow(object, group) }
        })
    }

    /// A thread starting in a suspended process starts suspended. Under the
    /// process's lock.
    public static func starting(_ object: W.Object, in group: W.Group) {
        let want = W.groupSuspendCount(group) > 0
        if W.countsByWalk {
            if want { _ = W.addSuspendCount(object, 1) }
        } else {
            hold(object, want)
        }
    }

    private static func follow(_ object: W.Object, _ group: W.Group) {
        W.withGroupLock(group) { hold(object, W.groupSuspendCount(group) > 0) }
    }

    /// The process's lock held.
    private static func hold(_ object: W.Object, _ want: Bool) {
        var late: W.Runner? = nil
        W.withObjectLock(object) {
            guard !W.isDead(object), W.heldByGroup(object) != want else { return }
            W.setHeldByGroup(object, want)
            late = want ? more(object) : fewer(object)
        }
        if let late {
            if want { W.withSchedulerLock { requestSuspend(late) } } else { release(late, object) }
        }
    }

    // MARK: Killing

    /// Marks the thread killed, and interrupts it unless it is `spared`.
    public static func kill(_ object: W.Object, sparing spared: W.Runner?) {
        W.withObjectLock(object) {
            W.setKilled(object)
            guard let runner = W.runner(object), runner != spared else { return }
            W.withSchedulerLock { interrupt(runner) }
        }
    }

    /// Marks `runner` killed: an interruptible wait it is in ends now, and
    /// one running elsewhere enters the kernel, where the way out sees the
    /// mark. Scheduler lock held.
    public static func interrupt(_ runner: W.Runner) {
        W.setKillPending(runner)
        if W.inInterruptibleWait(runner) {
            W.endWait(runner)
        } else if W.runningElsewhere(runner) {
            W.preempt(runner)
        }
    }

    /// Whether a wait ends before it begins: the thread is killed, or a
    /// suspension was asked for before it could end the wait
    /// (`requestSuspend` found it running). Only the first wait, as for one
    /// that arrives during it: the call is then made again, and until it is,
    /// a loop that sleeps must still sleep. Scheduler lock held.
    public static func endsAtOnce(_ me: W.Runner, interruptible: Bool) -> Bool {
        guard interruptible else { return false }
        if W.killPending(me) { return true }
        guard !W.waitsThroughSuspend, W.suspendPending(me), W.restart(me) == .allowed else { return false }
        W.setRestart(me, .again)
        return true
    }

    // MARK: The running side

    /// `me` takes up `object`. True if it was killed before it got going.
    public static func adopt(_ object: W.Object, by me: W.Runner) -> Bool {
        let killed = W.withObjectLock(object) { () -> Bool in
            W.setRunner(object, me)
            return W.killed(object)
        }
        if killed { W.withSchedulerLock { W.setKillPending(me) } }
        return killed
    }

    /// The thread is over: nothing reaches its runner through it again.
    /// `record` writes down what it leaves, under the same lock.
    public static func exiting(_ object: W.Object, _ record: () -> Void) {
        W.withObjectLock(object) {
            record()
            W.setDead(object)
            W.setRunner(object, nil)
        }
    }

    /// Before a thread first enters user mode: the way out, and one started
    /// suspended (no runner was there to mark) parks. Returns with
    /// interrupts masked, which they must stay until user mode. True if it
    /// was killed and must exit instead.
    public static func entering(_ me: W.Runner) -> Bool {
        if W.entersUnchecked {
            if let object = W.object(of: me), W.suspendCount(object) > 0 {
                W.disableInterrupts(me)
                park(me, object)
                W.enableInterrupts(me)
            }
            return false
        }
        W.disableInterrupts(me)
        if let object = W.object(of: me), W.suspendCount(object) > 0 { park(me, object) }
        return wayOut(me)
    }

    /// On every way back to user mode, interrupts masked: a suspended
    /// thread parks. True if it was killed and must exit instead.
    public static func wayOut(_ me: W.Runner) -> Bool {
        // Parking runs with interrupts on, so a preemption for a later
        // suspension is spent there: the mark is read again, masked.
        while W.suspendPending(me), let object = W.object(of: me) {
            park(me, object)
            if W.parksOnce { break }
        }
        return W.killPending(me)
    }

    // `suspended` and the signals change together, under the object's lock,
    // where the count says so: a task that sees SUSPENDED and holds a
    // suspension of its own finds the thread stopped.

    /// Parks while suspended, or until killed. Called, and returns, with
    /// interrupts masked.
    private static func park(_ me: W.Runner, _ object: W.Object) {
        W.enableInterrupts(me)
        var parked = W.withObjectLock(object) { () -> Bool in
            guard W.suspendCount(object) > 0 else {
                // Resumed already: the mark goes, unless a new suspension
                // has come, which this lock keeps out.
                if !W.marksLate { W.withSchedulerLock { W.setSuspendPending(me, false) } }
                return false
            }
            W.setSuspended(object, true)
            if !W.signalsLate { W.showSuspended(object) }
            return true
        }
        if !parked, W.marksLate { W.withSchedulerLock { W.setSuspendPending(me, false) } }
        if parked, W.signalsLate { W.showSuspended(object) }
        while parked {
            W.withSchedulerLock {
                while W.suspendCount(object) > 0, !W.killPending(me) { W.park(on: object) }
                W.setSuspendPending(me, false)
            }
            parked = W.withObjectLock(object) { () -> Bool in
                // Suspended again before it got here: it stays.
                if !W.signalsLate, W.suspendCount(object) > 0, !W.killPending(me) { return true }
                W.setSuspended(object, false)
                if !W.signalsLate { W.showResumed(object, killed: W.killPending(me)) }
                return false
            }
            if !parked, W.signalsLate { W.showResumed(object, killed: W.killPending(me)) }
        }
        W.disableInterrupts(me)
    }
}
