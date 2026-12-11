import CKernel
import Synchronization

/// D221: an address space's lock is a Mutex. Mechanisms, no timing. While a
/// thread holds it:
/// - interrupts are on;
/// - another thread runs on the holder's CPU (it yields to one pinned
///   there), and the holder is still on that CPU after;
/// - the scheduler may run the holder nowhere else (`mayRun`), and
///   anywhere again once it lets go;
/// - a second thread waits for the lock, lending its weight to the holder,
///   and gets it only after the unlock;
/// - a fault taken with interrupts masked gets SHOULD_WAIT, not the lock.
enum AspaceMutexSelfTest {
    nonisolated(unsafe) private static var aspace: UInt64 = 0
    private static let ran = Atomic<Bool>(false)
    private static let got = Atomic<Bool>(false)
    private static let faulted = Atomic<Int>(0)

    static var ms: UInt64 { 1_000_000 }

    static func run(_ console: Uart) {
        let owner: UserAspace
        do throws(VmError) {
            owner = try UserAspace()
        } catch {
            panic("aspace mutex self-test: no address space")
        }
        aspace = owner.record.address
        ran.store(false, ordering: .relaxed)
        got.store(false, ordering: .relaxed)
        let holder = spawnOrPanic("aspace mutex self-test: spawn", "holder", priority: Thread.defaultPriority, holderEntry, 0)
        let code = holder.join()
        aspace = 0
        guard code == 0 else {
            console.write("  amutex: failed check ")
            console.write(decimal: UInt64(code))
            console.write("\n")
            panic("aspace mutex self-test: a check failed")
        }
        _ = consume owner
        console.write("  amutex: an address space's lock is a Mutex: held with interrupts on, preemptible, ")
        console.write("kept on its CPU, waited for with a lend, SHOULD_WAIT to a masked fault\n")
    }

    /// Each failed check returns its number.
    private static let holderEntry: Thread.Entry = { _ in
        let lock = UserAspacePointer(address: aspace)
        let me = Scheduler.current
        var failed = 0
        lock.pointee.lock.withLock {
            guard arch_interrupts_enabled() else { failed = 1; return }
            // Preemptible on its CPU, and kept there.
            let cpu = Int(Cpu.current)
            let other = spawnOrPanic("aspace mutex self-test: spawn", "same-cpu", cpu: cpu, sameCpuEntry, 0)
            let giveUp = Clock.now() + 2000 * ms
            while !ran.load(ordering: .acquiring), Clock.now() < giveUp { Scheduler.yield() }
            _ = other.join()
            guard ran.load(ordering: .relaxed) else { failed = 2; return }
            guard Int(Cpu.current) == cpu else { failed = 3; return }
            if Smp.count > 1 {
                let elsewhere = (cpu + 1) % Smp.count
                let pinned = Scheduler.locked { !Scheduler.mayRun(me, on: elsewhere) && Scheduler.mayRun(me, on: cpu) }
                guard pinned else { failed = 4; return }
            }
            // A waiter blocks, lending to the holder.
            let waiter = spawnOrPanic("aspace mutex self-test: spawn", "waiter", priority: 24, waiterEntry, 0)
            while lock.pointee.lock.waiters == 0, Clock.now() < giveUp + 2000 * ms {
                Scheduler.sleep(until: Clock.now() + ms / 4)
            }
            guard lock.pointee.lock.waiters == 1, !got.load(ordering: .relaxed) else { failed = 5; return }
            let lent = Profile.fair(weight: Profile.weight(priority: Thread.defaultPriority) + Profile.weight(priority: 24))
            guard Scheduler.effectiveProfile(of: me) == lent else { failed = 6; return }
            // A masked fault doesn't wait for it.
            let fault = spawnOrPanic("aspace mutex self-test: spawn", "masked-fault", faultEntry, 0)
            _ = fault.join()
            guard faulted.load(ordering: .relaxed) == 1 else { failed = 7; return }
            _ = consume waiter  // detached: it gets the lock once this lets go
        }
        guard failed == 0 else { return failed }
        // Let go: the waiter got it, and the holder may move again.
        let giveUp = Clock.now() + 2000 * ms
        while !got.load(ordering: .acquiring), Clock.now() < giveUp { Scheduler.sleep(until: Clock.now() + ms / 4) }
        guard got.load(ordering: .relaxed) else { return 8 }
        guard me.pointee.migrateDisabled == 0 else { return 9 }
        guard Scheduler.effectiveProfile(of: me) == .fair(weight: Profile.weight(priority: Thread.defaultPriority)) else {
            return 10
        }
        return 0
    }

    private static let sameCpuEntry: Thread.Entry = { _ in
        ran.store(true, ordering: .releasing)
        return 0
    }

    private static let waiterEntry: Thread.Entry = { _ in
        UserAspacePointer(address: aspace).pointee.lock.withLock { got.store(true, ordering: .releasing) }
        return 0
    }

    /// As a fault from code with interrupts masked (`mayBlock` false).
    private static let faultEntry: Thread.Entry = { _ in
        Scheduler.setAspace(UserAspacePointer(address: aspace))
        defer { Scheduler.setAspace(nil) }
        do throws(Status) {
            try UserAspaces.handleFault(at: UserLayout.base + 16 * KernelLayout.pageSize, write: false, execute: false,
                                        mayBlock: false)
            faulted.store(2, ordering: .relaxed)
        } catch {
            faulted.store(error == .shouldWait ? 1 : 3, ordering: .relaxed)
        }
        return 0
    }
}
