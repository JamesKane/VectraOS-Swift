import CKernel
import Fmt
import Synchronization

/// Boot self-test: where a thread may run, changed while it runs or waits
/// for its CPU. Each part reports state, not timing; any failure panics
/// once all have run.
enum PlacementSelfTest {
    static var ms: UInt64 { 1_000_000 }
    static let stop = Atomic<Bool>(false)
    /// The CPU `spin` last saw itself on, or -1.
    static let seenOn = Atomic<Int>(-1)

    static func run(_ console: Uart) {
        guard Smp.count > 1 else { return }
        let cpu = Smp.count - 1
        let pinned = pinnedThreadsLeaveReservedCpu(cpu)
        let masked = maskOffAdmittedCpu(cpu)
        let left = loneThreadLeavesReservedCpu(cpu)
        let kept = queuedThreadKeepsItsPlace(cpu)
        console.write("  place:  a mask off the admitted CPU ")
        console.write(masked ? "ok" : "FAILED (the budget went on rescheduling)")
        console.write(", a lone thread leaves a reserved CPU ")
        console.write(left ? "ok" : "FAILED (it stayed)")
        console.write(", a queued thread keeps its virtual runtime ")
        console.write(kept ? "ok\n" : "FAILED (it moved)\n")
        console.write("  place:  threads pinned to a CPU reserved for others ")
        console.write(pinned ? "ok\n" : "FAILED (they stayed)\n")
        guard masked, left, kept, pinned else { panic("placement self-test") }
    }

    // MARK: A mask that leaves out the admitted CPU

    /// A deadline thread admitted on `cpu` is refused a mask without it. Given
    /// one all the same (as a thread pinned elsewhere has when an interrupt
    /// hands it a context), it stays where it was admitted, and returns with budget left: the
    /// CPU once rescheduled it in a loop, the scheduler lock held, until
    /// the budget (half a second here) was gone.
    private static func maskOffAdmittedCpu(_ cpu: Int) -> Bool {
        let context: SchedContext
        do throws(AdmissionRefusal) {
            context = try SchedContext(deadline: DeadlineParams(capacity: 500 * ms, period: 1000 * ms),
                                       affinity: 1 << UInt64(cpu))
        } catch {
            panic("placement self-test: reservation refused")
        }
        let thread = spawnOrPanic("placement self-test: spawn failed", "masked", context: context.record, maskSelf,
                                  UInt64(cpu))
        let result = thread.join()
        let overruns = context.overruns
        return result == 0 && overruns == 0
    }

    private static let maskSelf: Thread.Entry = { cpu in
        let me = Scheduler.current
        let before = Scheduler.locked { me.pointee.affinity }
        guard !Scheduler.applyProfile(me, weight: nil, context: nil, affinity: 1),
              Scheduler.locked({ me.pointee.affinity }) == before else { return 2 }
        Scheduler.locked {
            me.pointee.affinity = 1
            Scheduler.requestPreemption()
        }
        return Int(Cpu.current) == Int(cpu) ? 0 : 1
    }

    // MARK: A CPU reserved under a thread that has it to itself

    /// A fair thread alone on `cpu` has no slice timer. The CPU is reserved
    /// for a tag it doesn't have: it must go elsewhere without blocking.
    private static func loneThreadLeavesReservedCpu(_ cpu: Int) -> Bool {
        stop.store(false, ordering: .relaxed)
        seenOn.store(-1, ordering: .relaxed)
        let thread = spawnOrPanic("placement self-test: spawn failed", "lone", cpu: cpu, spin, 1)
        waitUntil { seenOn.load(ordering: .relaxed) == cpu }
        Scheduler.locked { thread.thread.pointee.affinity = Scheduler.allCpus }
        guard Scheduler.reserve(cpu: cpu, tag: 9) else { panic("placement self-test: CPU not reserved") }
        let left = waitUntil { seenOn.load(ordering: .relaxed) != cpu }
        stop.store(true, ordering: .relaxed)
        _ = thread.join()
        Scheduler.reserve(cpu: cpu, tag: 0)
        return left
    }

    /// Two threads pinned to `cpu`, one running and one queued, when it is
    /// reserved: their mask then names no CPU they may use, and they run on
    /// one it doesn't name (the queued one once panicked the kernel).
    private static func pinnedThreadsLeaveReservedCpu(_ cpu: Int) -> Bool {
        stop.store(false, ordering: .relaxed)
        let a = spawnOrPanic("placement self-test: spawn failed", "pinned-a", cpu: cpu, spin, 0)
        let b = spawnOrPanic("placement self-test: spawn failed", "pinned-b", cpu: cpu, spin, 0)
        waitUntil { Scheduler.locked { a.thread.pointee.totalRuntime > 0 && b.thread.pointee.totalRuntime > 0 } }
        guard Scheduler.reserve(cpu: cpu, tag: 9) else { panic("placement self-test: CPU not reserved") }
        let left = waitUntil { Scheduler.locked { a.thread.pointee.cpu != cpu && b.thread.pointee.cpu != cpu } }
        stop.store(true, ordering: .relaxed)
        _ = a.join()
        _ = b.join()
        Scheduler.reserve(cpu: cpu, tag: 0)
        return left
    }

    // MARK: A queued thread whose profile is applied again

    /// Two spinners share `cpu`, so one is always queued. Its `lag` is left
    /// from when it last blocked; set far off here, it must not show in its
    /// virtual runtime when the thread is queued again.
    private static func queuedThreadKeepsItsPlace(_ cpu: Int) -> Bool {
        stop.store(false, ordering: .relaxed)
        let a = spawnOrPanic("placement self-test: spawn failed", "queued-a", cpu: cpu, spin, 0)
        let b = spawnOrPanic("placement self-test: spawn failed", "queued-b", cpu: cpu, spin, 0)
        let far: Int64 = 1 << 50
        var queued = false
        var kept = true
        _ = waitUntil {
            for thread in [a.thread, b.thread] as InlineArray<2, ThreadPointer> {
                let before = Scheduler.locked { () -> UInt64? in
                    guard thread.pointee.state == .ready, thread.pointee.runQueue == .fair,
                          thread.pointee.totalRuntime > 0 else { return nil }
                    thread.pointee.lag = far
                    return thread.pointee.vruntime
                }
                guard let before else { continue }
                Scheduler.applyProfile(thread, weight: nil, context: nil, affinity: 1 << UInt64(cpu))
                let after = Scheduler.locked { () -> UInt64 in
                    thread.pointee.lag = 0
                    return thread.pointee.vruntime
                }
                queued = true
                if after &- before >= UInt64(far / 2), after > before { kept = false }
            }
            return queued
        }
        stop.store(true, ordering: .relaxed)
        _ = a.join()
        _ = b.join()
        guard queued else { panic("placement self-test: neither spinner was ever queued") }
        return kept
    }

    // MARK: Helpers

    /// Spins until `stop`; with a nonzero argument, says where.
    private static let spin: Thread.Entry = { report in
        while !stop.load(ordering: .relaxed) {
            if report != 0 { seenOn.store(Int(Cpu.current), ordering: .relaxed) }
            arch_spin_pause()
        }
        return 0
    }

    /// Whether `done` came true, looked at every millisecond for a second.
    @discardableResult
    private static func waitUntil(_ done: () -> Bool) -> Bool {
        let giveUp = Clock.now() + 1000 * ms
        while !done() {
            guard Clock.now() < giveUp else { return false }
            Scheduler.sleep(until: Clock.now() + ms)
        }
        return true
    }
}
