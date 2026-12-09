// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import TaskLife
import Testing

/// Suspension and killing on the model checker (D166's pattern): the
/// kernel's logic (lib/tasklife/TaskLife.swift, the same file) over a world
/// whose threads are numbers in one checked region. Every world call
/// outside a lock is a step where the checker may switch threads; a lock's
/// body is one step, and the order the locks are taken in is checked.
///
/// The machine: up to two threads of one process, each run by a model
/// thread that does what the kernel's paths around this file do (its first
/// entry, the way out of a preemption, a restartable wait that nothing ever
/// wakes, its exit), and others that suspend, resume, start and kill. A
/// thread in user mode stays there until it is preempted: nothing else
/// brings it into the kernel, as on a CPU with no tick. What must hold is
/// judged when nothing can move.
enum TaskModel: TaskWorld {
    typealias Object = Int
    typealias Runner = Int
    typealias Group = Int

    // MARK: State, in one region (32 slots per thread, then the process)

    static let dead = 0, count = 1, linked = 2, killedFlag = 3, suspendedFlag = 4, tokens = 5, started = 6, exists = 7, heldFlag = 18, signal = 19
    static let killMark = 8, suspendMark = 9, restartState = 10, mode = 12, masked = 13, ipi = 14,
        freed = 15, kicks = 16, ran = 17
    static let alive = 0, groupCount = 1, groupTokens = 2
    static let groupBase = 96, slots = 128

    /// Where a runner is.
    static let absent: Int64 = 0, inKernel: Int64 = 1, inUser: Int64 = 2, waiting: Int64 = 3, parked: Int64 = 4,
        gone: Int64 = 5

    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int64>! = nil
    /// The locks held (process 1, object 2, scheduler 4): a body is atomic,
    /// so one mask serves every thread.
    nonisolated(unsafe) static var held = 0
    /// Counters to add to once no lock is held (an add is a step).
    nonisolated(unsafe) static var owed: [Int] = []
    nonisolated(unsafe) static var threads = [1]
    nonisolated(unsafe) static var brokenOnce = false
    nonisolated(unsafe) static var brokenEntry = false
    static var parksOnce: Bool { brokenOnce }
    static var entersUnchecked: Bool { brokenEntry }
    nonisolated(unsafe) static var brokenLate = false
    static var marksLate: Bool { brokenLate }
    nonisolated(unsafe) static var brokenWait = false
    static var waitsThroughSuspend: Bool { brokenWait }
    nonisolated(unsafe) static var brokenWalk = false
    static var countsByWalk: Bool { brokenWalk }
    nonisolated(unsafe) static var brokenSignals = false
    static var signalsLate: Bool { brokenSignals }

    // Counters: a runner's kicks, its start, and its first time running.
    static func kickCounter(_ t: Int) -> Int { t - 1 }
    static func startCounter(_ t: Int) -> Int { t + 1 }
    static func runningCounter(_ t: Int) -> Int { t + 3 }

    static func gate(_ what: String, _ t: Int = 0) {
        if held != 0 { return }
        Checker.step(t == 0 ? what : "\(what) \(t)")
    }
    static func get(_ t: Int, _ k: Int) -> Int64 {
        let value = mem[(t - 1) * 32 + k]
        Checker.observe(UInt64(bitPattern: value))
        return value
    }
    static func put(_ t: Int, _ k: Int, _ v: Int64) { mem[(t - 1) * 32 + k] = v }
    static func group(_ k: Int) -> Int64 {
        let value = mem[groupBase + k]
        Checker.observe(UInt64(bitPattern: value))
        return value
    }
    static func putGroup(_ k: Int, _ v: Int64) { mem[groupBase + k] = v }

    /// A scheduler thread's record, which is freed when it has exited.
    static func runnerGate(_ what: String, _ r: Int) {
        gate(what, r)
        Checker.expect(mem[(r - 1) * 32 + freed] == 0, "\(what): thread \(r)'s scheduler record is freed")
    }

    static func flush() {
        guard held == 0 else { return }
        let now = owed
        owed = []
        for counter in now { Checker.kernelAdd(counter) }
    }

    static func locking<R>(_ level: Int, _ what: String, _ body: () -> R) -> R {
        gate(what)
        Checker.expect(held < level, "\(what) taken out of order (held \(held))")
        let before = held
        held |= level
        let result = body()
        held = before
        flush()
        return result
    }

    static func kick(_ r: Int) {
        put(r, kicks, get(r, kicks) + 1)
        owed.append(kickCounter(r))
    }

    /// Sleeps until kicked, with no lock held meanwhile.
    static func sleep(_ r: Int, _ how: Int64) {
        let seen = get(r, kicks)
        put(r, mode, how)
        let locks = held
        held = 0
        flush()
        Checker.kernelWaitAbove(kickCounter(r), seen)
        held = locks
        put(r, mode, inKernel)
    }

    // MARK: The world

    static func withObjectLock<R>(_ t: Int, _ body: () -> R) -> R { locking(2, "object lock \(t)", body) }
    static func isDead(_ t: Int) -> Bool { gate("dead?", t); return get(t, dead) != 0 }
    static func suspendCount(_ t: Int) -> Int { gate("count?", t); return Int(get(t, count)) }
    static func addSuspendCount(_ t: Int, _ delta: Int) -> Int {
        gate("count+=", t)
        put(t, count, get(t, count) + Int64(delta))
        Checker.expect(get(t, count) >= 0, "thread \(t)'s suspend count below zero")
        return Int(get(t, count))
    }
    static func heldByGroup(_ t: Int) -> Bool { gate("held?", t); return get(t, heldFlag) != 0 }
    static func setHeldByGroup(_ t: Int, _ h: Bool) { gate("held=", t); put(t, heldFlag, h ? 1 : 0) }
    static func runner(_ t: Int) -> Int? { gate("runner?", t); return get(t, linked) != 0 ? t : nil }
    static func setRunner(_ t: Int, _ r: Int?) { gate("runner=", t); put(t, linked, r == nil ? 0 : 1) }
    static func setDead(_ t: Int) { gate("dead=", t); put(t, dead, 1) }
    static func killed(_ t: Int) -> Bool { gate("killed?", t); return get(t, killedFlag) != 0 }
    static func setKilled(_ t: Int) { gate("killed=", t); put(t, killedFlag, 1) }
    static func setSuspended(_ t: Int, _ s: Bool) { gate("suspended=", t); put(t, suspendedFlag, s ? 1 : 0) }
    static func showSuspended(_ t: Int) { gate("signal suspended", t); put(t, signal, 1) }
    static func showResumed(_ t: Int, killed: Bool) { gate("signal resumed", t); put(t, signal, 0) }

    static func withSchedulerLock<R>(_ body: () -> R) -> R { locking(4, "scheduler lock", body) }
    static func killPending(_ r: Int) -> Bool { runnerGate("killPending?", r); return get(r, killMark) != 0 }
    static func setKillPending(_ r: Int) { runnerGate("killPending=", r); put(r, killMark, 1) }
    static func suspendPending(_ r: Int) -> Bool { runnerGate("suspendPending?", r); return get(r, suspendMark) != 0 }
    static func setSuspendPending(_ r: Int, _ p: Bool) { runnerGate("suspendPending=", r); put(r, suspendMark, p ? 1 : 0) }
    static func restart(_ r: Int) -> Restart {
        runnerGate("restart?", r)
        return Restart(rawValue: UInt8(get(r, restartState)))!
    }
    static func setRestart(_ r: Int, _ to: Restart) {
        runnerGate("restart=", r)
        put(r, restartState, Int64(to.rawValue))
    }
    static func inInterruptibleWait(_ r: Int) -> Bool {
        runnerGate("state?", r)
        return get(r, mode) == waiting || get(r, mode) == parked
    }
    static func runningElsewhere(_ r: Int) -> Bool {
        runnerGate("running?", r)
        return get(r, mode) == inKernel || get(r, mode) == inUser
    }
    static func endWait(_ r: Int) {
        runnerGate("end wait", r)
        put(r, mode, inKernel)
        kick(r)
    }
    /// An IPI: it brings a thread out of user mode, stays pending while
    /// interrupts are masked, and is otherwise taken at once by a kernel
    /// that does nothing for it.
    static func preempt(_ r: Int) {
        runnerGate("preempt", r)
        if get(r, mode) == inUser {
            kick(r)
        } else if get(r, masked) != 0 {
            put(r, ipi, 1)
        }
    }
    static func wakeParked(_ t: Int) {
        gate("wake parked", t)
        guard get(t, mode) == parked else { return }
        put(t, mode, inKernel)
        kick(t)
    }

    static func object(of r: Int) -> Int? { r }
    static func park(on t: Int) {
        // As Scheduler.block does.
        if TaskLife<TaskModel>.endsAtOnce(t, interruptible: true) { return }
        sleep(t, parked)
    }
    static func enableInterrupts(_ r: Int) {
        gate("unmask", r)
        put(r, masked, 0)
        put(r, ipi, 0)  // taken at once, and nothing looks
    }
    static func disableInterrupts(_ r: Int) {
        gate("mask", r)
        put(r, masked, 1)
    }

    static func withGroupLock<R>(_ g: Int, _ body: () -> R) -> R { locking(1, "process lock", body) }
    static func isAlive(_ g: Int) -> Bool { gate("alive?"); return group(alive) != 0 }
    static func groupSuspendCount(_ g: Int) -> Int { gate("process count?"); return Int(group(groupCount)) }
    static func setGroupSuspendCount(_ g: Int, _ n: Int) { gate("process count="); putGroup(groupCount, Int64(n)) }
    static func forEachThread(_ g: Int, if decide: () -> Bool, _ body: (Int) -> Void) {
        // The threads it has now, under the same lock.
        let walk = withGroupLock(g) { decide() ? threads.filter { get($0, exists) != 0 } : [] }
        for t in walk { body(t) }
    }
}

typealias Life = TaskLife<TaskModel>

/// The kernel's own paths around the module, one for each place it calls
/// in.
enum Paths {
    typealias M = TaskModel

    static func mask(_ r: Int, _ on: Bool) {
        if on { M.disableInterrupts(r) } else { M.enableInterrupts(r) }
    }

    /// Processes.exitThread, and the scheduler's exit and reaping.
    static func exit(_ r: Int) {
        Life.exiting(r) {}
        M.gate("exit", r)
        M.put(r, M.mode, M.gone)
        M.put(r, M.freed, 1)
    }

    /// The thread has got as far as its own code.
    static func running(_ r: Int) {
        guard M.get(r, M.ran) == 0 else { return }
        M.put(r, M.ran, 1)
        M.owed.append(M.runningCounter(r))
    }

    /// Into user mode with interrupts masked; returns when preempted out of
    /// it (never, if nothing preempts).
    static func userMode(_ r: Int) {
        M.gate("enter user mode", r)
        M.put(r, M.masked, 0)
        running(r)
        if M.get(r, M.ipi) != 0 {
            M.put(r, M.ipi, 0)
            M.flush()
        } else {
            M.sleep(r, M.inUser)  // in user mode at once, then `running` is told
        }
        M.put(r, M.mode, M.inKernel)
        M.put(r, M.masked, 1)
    }

    /// UserTraps.leaving, interrupts masked: false if the thread exited.
    static func leave(_ r: Int) -> Bool {
        let killed = Life.wayOut(r)
        if killed { exit(r) }
        return !killed
    }

    /// userThreadEntry, then UserTraps.enter.
    static func enter(_ r: Int) -> Bool {
        Checker.kernelWaitAbove(M.startCounter(r), 0)
        M.put(r, M.mode, M.inKernel)
        let killed = Life.adopt(r, by: r)
        if killed || M.killPending(r) { exit(r); return false }
        if Life.entering(r) { exit(r); return false }
        mask(r, true)  // arch_enter_user
        return true
    }

    /// A thread that computes: out of user mode only when preempted.
    static func spin(_ r: Int) {
        guard enter(r) else { return }
        while true {
            userMode(r)
            guard leave(r) else { return }
        }
    }

    /// A thread that makes a restartable system call which only a
    /// suspension or a kill ever ends (port_wait on a port nothing queues
    /// to), then computes.
    static func wait(_ r: Int) {
        guard enter(r) else { return }
        var calls = true
        while true {
            if calls {
                // The syscall: interrupts on in the kernel.
                M.gate("syscall", r)
                M.put(r, M.mode, M.inKernel)
                mask(r, false)
                running(r)
                M.flush()
                M.put(r, M.restartState, Int64(Restart.allowed.rawValue))
                M.withSchedulerLock {
                    if !Life.endsAtOnce(r, interruptible: true) { M.sleep(r, M.waiting) }
                }
                M.gate("syscall done", r)
                calls = M.get(r, M.restartState) == Int64(Restart.again.rawValue)  // made again from user mode
                M.put(r, M.restartState, Int64(Restart.never.rawValue))
                mask(r, true)
                guard leave(r) else { return }
                if calls {
                    // Back in user mode only to make the call again, unless
                    // an interrupt is already waiting.
                    if M.get(r, M.ipi) != 0 {
                        M.put(r, M.ipi, 0)
                        guard leave(r) else { return }
                    }
                    continue
                }
            }
            userMode(r)
            guard leave(r) else { return }
        }
    }
}

@Suite(.serialized)
struct TaskLifeCheckTests {
    typealias M = TaskModel

    enum Step {
        case suspend(Int), resume(Int), suspendProcess, resumeProcess, start(Int), kill(Int)
        /// Waits until the thread has got going.
        case running(Int)
        case create(Int)
        /// thread_read_state by a task that holds a suspension and has seen
        /// SUSPENDED.
        case inspect(Int)
    }

    enum Program { case spin, wait }

    struct Machine {
        var name: String
        var programs: [Program]
        var actors: [[Step]]
        /// Started before anything else runs (else by a `start` step).
        var startsRunning = true
        /// The threads exist from the beginning (else by a `create` step).
        var created = true
        // The logic as it was (TaskWorld).
        var parksOnce = false
        var entersUnchecked = false
        var marksLate = false
        var waitsThroughSuspend = false
        var countsByWalk = false
        var signalsLate = false
    }

    static func act(_ steps: [Step]) {
        for step in steps {
            switch step {
            case .suspend(let t):
                if Life.suspend(t) { M.gate("token", t); M.put(t, M.tokens, M.get(t, M.tokens) + 1) }
            case .resume(let t):
                M.gate("token closed", t)
                M.put(t, M.tokens, M.get(t, M.tokens) - 1)
                Life.resume(t)
            case .suspendProcess:
                if Life.suspend(group: 1) { M.gate("process token"); M.putGroup(M.groupTokens, M.group(M.groupTokens) + 1) }
            case .resumeProcess:
                M.gate("process token closed")
                M.putGroup(M.groupTokens, M.group(M.groupTokens) - 1)
                Life.resume(group: 1)
            case .start(let t):
                M.withGroupLock(1) {
                    Life.starting(t, in: 1)
                    M.put(t, M.started, 1)
                }
                Checker.kernelAdd(M.startCounter(t))
            case .kill(let t):
                Life.kill(t, sparing: nil)
            case .create(let t):
                M.withGroupLock(1) { M.put(t, M.exists, 1) }
            case .inspect(let t):
                M.gate("SUSPENDED?", t)
                if M.get(t, M.signal) != 0 {
                    M.withObjectLock(t) {
                        Checker.expect(M.get(t, M.suspendedFlag) != 0 || M.get(t, M.killedFlag) != 0,
                                       "thread \(t) shows SUSPENDED and isn't stopped")
                    }
                }
            case .running(let t):
                Checker.kernelWaitAbove(M.runningCounter(t), 0)
            }
        }
    }

    /// When nothing can move.
    static func judge(_ machine: Machine, _ done: [Bool]) -> String? {
        for i in machine.programs.count..<done.count where !done[i] { return "an actor didn't finish" }
        for t in M.threads {
            let at = M.mem + (t - 1) * 32
            if at[M.dead] != 0 { continue }
            // Its tokens, and one for its process's if there are any: a
            // thread not yet started may not have been given that one.
            let want = at[M.tokens] + (M.mem[M.groupBase + M.groupTokens] > 0 ? 1 : 0)
            let counted = at[M.count] == want || (at[M.started] == 0 && at[M.count] == at[M.tokens])
            if at[M.started] == 0 {
                if !counted { return "thread \(t) is counted \(at[M.count]) times, not \(want)" }
                continue
            }
            if at[M.killedFlag] != 0 { return "thread \(t) was killed and lives (mode \(at[M.mode]))" }
            if at[M.mode] == M.parked, at[M.signal] == 0 || at[M.suspendedFlag] == 0 {
                return "thread \(t) is parked and doesn't show it"
            }
            if want > 0 {
                if at[M.mode] != M.parked {
                    let where_ = at[M.mode] == M.inUser ? "runs in user mode" : "is in its wait (mode \(at[M.mode]))"
                    return "thread \(t) is suspended and \(where_)"
                }
            } else if at[M.mode] == M.parked {
                return "thread \(t) is parked with nothing suspending it (count \(at[M.count]))"
            }
            if !counted { return "thread \(t) is counted \(at[M.count]) times, not \(want)" }
        }
        return nil
    }

    static func check(_ machine: Machine) -> Checker.Result {
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: M.slots * 8, alignment: 8)
        defer { region.deallocate() }
        M.mem = region.baseAddress!.assumingMemoryBound(to: Int64.self)
        M.threads = Array(1...machine.programs.count)
        M.brokenOnce = machine.parksOnce
        M.brokenEntry = machine.entersUnchecked
        M.brokenLate = machine.marksLate
        M.brokenWait = machine.waitsThroughSuspend
        M.brokenWalk = machine.countsByWalk
        M.brokenSignals = machine.signalsLate
        let programs = machine.programs.enumerated().map { index, program -> () -> Void in
            { program == .spin ? Paths.spin(index + 1) : Paths.wait(index + 1) }
        }
        let actors = machine.actors.map { steps -> () -> Void in { act(steps) } }
        let starter: [() -> Void] = machine.startsRunning
            ? [{ for t in M.threads { act([.start(t)]) } }] : []
        let model = Checker.Model(
            name: machine.name, regions: [region], counters: 6,
            reset: {
                M.held = 0
                M.owed = []
                M.putGroup(M.alive, 1)
                if machine.created { for t in M.threads { M.put(t, M.exists, 1) } }
            },
            threads: programs + actors + starter,
            final: { done, _ in judge(machine, done) })
        return Checker.check(model)
    }

    static func expectHolds(_ machine: Machine) {
        let result = check(machine)
        #expect(result.ok, "\(machine.name): \(result.failure ?? "")")
    }

    static func expectFinds(_ machine: Machine, _ what: String) {
        let result = check(machine)
        #expect(!result.ok, "\(machine.name): the checker found nothing")
        #expect(result.failure?.contains(what) == true, "\(machine.name): \(result.failure ?? "")")
    }

    // MARK: What holds

    @Test func suspendThenResume() {
        Self.expectHolds(Machine(name: "suspend, resume", programs: [.spin], actors: [[.suspend(1), .resume(1)]]))
        Self.expectHolds(Machine(name: "suspend a computing thread", programs: [.spin],
                                 actors: [[.running(1), .suspend(1)]]))
    }

    @Test func killing() {
        Self.expectHolds(Machine(name: "kill a computing thread", programs: [.spin],
                                 actors: [[.running(1), .kill(1)]]))
        Self.expectHolds(Machine(name: "kill a waiting thread", programs: [.wait], actors: [[.kill(1)]]))
    }

    /// With the mark changed after the object's lock, an earlier resume
    /// cleared a later suspend's, and the runner could be gone by then.
    @Test func marksChangeWithTheCount() {
        var two = Machine(name: "two suspenders", programs: [.spin],
                          actors: [[.running(1), .suspend(1), .resume(1)], [.running(1), .suspend(1)]])
        var exit = Machine(name: "suspend and kill", programs: [.spin],
                           actors: [[.running(1), .suspend(1)], [.running(1), .kill(1)]])
        Self.expectHolds(two)
        Self.expectHolds(exit)
        two.marksLate = true
        exit.marksLate = true
        Self.expectFinds(two, "is suspended and runs in user mode")
        Self.expectFinds(exit, "scheduler record is freed")
    }

    /// A kill or a suspension that arrives during the first entry to user
    /// mode, or while the thread is parked there, is seen.
    @Test func firstEntryIsAWayOut() {
        for old in [false, true] {
            var machines = [
                Machine(name: "kill a starting thread", programs: [.spin], actors: [[.kill(1)]]),
                Machine(name: "suspend a starting thread", programs: [.spin], actors: [[.suspend(1)]]),
                Machine(name: "start suspended, kill", programs: [.spin],
                        actors: [[.suspend(1), .start(1), .kill(1)]], startsRunning: false),
            ]
            for i in machines.indices {
                machines[i].entersUnchecked = old
                if !old {
                    Self.expectHolds(machines[i])
                } else {
                    Self.expectFinds(machines[i], i == 1 ? "is suspended and runs in user mode" : "was killed and lives")
                }
            }
        }
    }

    /// A suspension that arrives as the thread leaves its park, interrupts
    /// on, is seen: the way out reads the mark again.
    @Test func suspendedAgainWhileLeaving() {
        var machine = Machine(name: "suspend, resume, suspend", programs: [.spin],
                              actors: [[.running(1), .suspend(1), .resume(1), .suspend(1)]])
        Self.expectHolds(machine)
        machine.parksOnce = true
        Self.expectFinds(machine, "is suspended and runs in user mode")
    }

    /// A suspension asked for just before a restartable wait begins ends it.
    @Test func suspensionBeforeAWait() {
        var machine = Machine(name: "suspend a thread going to wait", programs: [.wait],
                              actors: [[.running(1), .suspend(1)]])
        Self.expectHolds(machine)
        Self.expectHolds(Machine(name: "suspend a waiter, resume, suspend", programs: [.wait],
                                 actors: [[.running(1), .suspend(1), .resume(1), .suspend(1)]]))
        machine.waitsThroughSuspend = true
        Self.expectFinds(machine, "is suspended and is in its wait")
    }

    /// SUSPENDED means stopped, though a resume and another suspension came
    /// and went while the thread was waking.
    @Test func suspendedSignalMeansStopped() {
        var machine = Machine(name: "suspend, resume, suspend, read", programs: [.spin],
                              actors: [[.running(1), .suspend(1), .resume(1), .suspend(1), .inspect(1)]])
        Self.expectHolds(machine)
        Self.expectHolds(Machine(name: "suspended and killed", programs: [.spin],
                                 actors: [[.running(1), .suspend(1), .inspect(1)], [.running(1), .kill(1)]]))
        machine.signalsLate = true
        Self.expectFinds(machine, "shows SUSPENDED and isn't stopped")
    }

    // MARK: Processes

    /// What a walk that adds and takes one got wrong.
    static var processMachines: [(Machine, String)] {
        [
            // Counted by the walk and again by the start.
            (Machine(name: "suspend a process, start, resume", programs: [.spin],
                     actors: [[.suspendProcess, .start(1), .resumeProcess]], startsRunning: false),
             "parked with nothing suspending it"),
            (Machine(name: "suspend a process as it starts", programs: [.spin],
                     actors: [[.suspendProcess, .resumeProcess], [.start(1)]], startsRunning: false),
             "parked with nothing suspending it"),
            // The resume's walk meets a thread the suspend's never saw, and
            // takes the suspension asked of the thread itself.
            (Machine(name: "create in a suspended process", programs: [.spin],
                     actors: [[.suspendProcess, .create(1), .suspend(1), .resumeProcess, .start(1)]],
                     startsRunning: false, created: false),
             "is suspended and runs in user mode"),
            (Machine(name: "a thread's own and its process's, unstarted", programs: [.spin],
                     actors: [[.suspend(1), .suspendProcess, .start(1), .resumeProcess]], startsRunning: false),
             "is counted 2 times, not 1"),
        ]
    }

    @Test func processesHoldEachThreadOnce() {
        for (machine, fault) in Self.processMachines {
            var machine = machine
            Self.expectHolds(machine)
            machine.countsByWalk = true
            Self.expectFinds(machine, fault)
        }
    }

    /// A walk over two threads, beside the second one's start or exit.
    @Test func walksOverTwoThreads() {
        var starting = Machine(name: "a walk beside a start", programs: [.spin, .spin],
                               actors: [[.start(1), .running(1), .suspendProcess, .resumeProcess], [.start(2)]],
                               startsRunning: false)
        Self.expectHolds(starting)
        let exiting = Machine(name: "a walk beside a kill", programs: [.spin, .spin],
                              actors: [[.running(1), .suspendProcess], [.running(1), .kill(2)]])
        Self.expectHolds(exiting)
        starting.countsByWalk = true
        Self.expectFinds(starting, "parked with nothing suspending it")
    }

    @Test func processesAndRunningThreads() {
        Self.expectHolds(Machine(name: "two process suspenders", programs: [.spin],
                                 actors: [[.running(1), .suspendProcess, .resumeProcess], [.running(1), .suspendProcess]]))
        Self.expectHolds(Machine(name: "a process's suspension and a thread's", programs: [.spin],
                                 actors: [[.running(1), .suspendProcess, .resumeProcess], [.running(1), .suspend(1)]]))
        Self.expectHolds(Machine(name: "a suspended process, a waiting thread killed", programs: [.wait],
                                 actors: [[.running(1), .suspendProcess], [.running(1), .kill(1)]]))
    }
}
