import CKernel
import Synchronization

typealias PerCpuPointer = Record<PerCpu>

/// The CPUs' PerCpu records.
enum Cpu {
    /// This CPU's record. Only for after it is installed.
    @inline(__always)
    static var here: PerCpuPointer { PerCpuPointer(address: UInt64(arch_percpu())) }

    @inline(__always)
    static func record(_ cpu: Int) -> PerCpuPointer { PerCpuPointer(address: Smp.records[cpu]) }

    /// This CPU's number (0 before the boot CPU's record is installed).
    static var current: UInt32 {
        let record = arch_percpu()
        guard record != 0 else { return 0 }
        return PerCpuPointer(address: record).pointee.number
    }
}

/// Interrupt state saved by `SpinLock.acquire`, restored by `release`.
struct InterruptState {
    fileprivate let raw: UInt64
}

/// A spinlock that also masks interrupts on this CPU while held (Zircon's
/// SpinLock taken with IrqSave), so interrupt handlers may take the same
/// lock without deadlocking against the code they interrupted.
///
/// Test-and-test-and-set on an exchange (an AMO swap on RISC-V), never a
/// compare-and-swap loop: on the SpacemiT X60 (Orange Pi RV2) a hart looping
/// LR/SC on a cache line kept other harts' LR/SC on that line from
/// completing, for 18 s once (a lock taken in a tight loop starved a
/// counter beside it). A second word holds the holder's CPU number + 1,
/// which catches recursive acquisition (a guaranteed deadlock) and release
/// by a CPU that doesn't hold it; both panic.
///
/// Lock order (take left before right): vm -> heap -> pmm.
struct SpinLock: ~Copyable {
    /// 1 while held: taken by `exchange`.
    private let taken = Atomic<UInt32>(0)
    /// 0 when free, else holder CPU + 1 (written by the holder).
    private let holder = Atomic<UInt32>(0)
    /// Its holder may wait for a TLB shootdown (vmLock, an address
    /// space's), so no CPU may wait for it with interrupts masked.
    #if CROI_DEBUG
    private let holderShootsDown: Bool
    #endif

    /// Release builds, which don't check it, don't store it.
    init(holderShootsDown: Bool = false) {
        #if CROI_DEBUG
        self.holderShootsDown = holderShootsDown
        #endif
    }

    /// Runs `body` with the lock held and interrupts masked.
    @inline(__always)
    func withLock<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
        let saved = acquire()
        do {
            let result = try body()
            release(saved)
            return result
        } catch {
            release(saved)
            throw error
        }
    }

    /// Masks interrupts and spins until the lock is ours. Prefer `withLock`.
    ///
    /// While waiting, the caller's own interrupt state is back in force, so a
    /// CPU spinning here from an interrupts-on context still answers IPIs:
    /// the holder may be waiting on it (TLB shootdown under `vmLock`).
    func acquire() -> InterruptState {
        #if CROI_DEBUG
        // Refused whether or not it would have to wait this time.
        // A CPU not yet taking IPIs is no shootdown's target.
        if holderShootsDown, !arch_interrupts_enabled(), Ipi.otherReadyCpus > 0, Ipi.isReady(Int(Cpu.current)) {
            panic("spinlock: taken with interrupts masked, though its holder may wait for this CPU")
        }
        #endif
        let saved = InterruptState(raw: arch_interrupts_save())
        while true {
            // Read with interrupts masked: a thread waiting below with them
            // on can be preempted and moved to another CPU.
            let percpu = unsafe Self.record()
            let me = unsafe Self.number(of: percpu) &+ 1
            if take(me) {
                unsafe Self.counted(+1, percpu)
                return saved
            }
            if holder.load(ordering: .relaxed) == me {
                panic("spinlock: recursive acquire")
            }
            arch_interrupts_restore(saved.raw)
            waitWhileTaken()
            _ = arch_interrupts_save()
        }
    }

    /// One attempt at `acquire`, for reports that must not wait: the saved
    /// interrupt state if the lock was free and is ours now, else nil.
    func tryAcquire() -> InterruptState? {
        let saved = InterruptState(raw: arch_interrupts_save())
        let percpu = unsafe Self.record()
        if take(unsafe Self.number(of: percpu) &+ 1) {
            unsafe Self.counted(+1, percpu)
            return saved
        }
        arch_interrupts_restore(saved.raw)
        return nil
    }

    /// The CPU holding it, or -1 (racy: lockup reports).
    var holderCpu: Int { Int(holder.load(ordering: .relaxed)) - 1 }

    /// Releases the lock and restores the interrupt state from `acquire`.
    func release(_ saved: InterruptState) {
        let percpu = unsafe Self.record()
        guard unsafe holder.load(ordering: .relaxed) == Self.number(of: percpu) &+ 1 else {
            panic("spinlock: released by a CPU that doesn't hold it")
        }
        unsafe Self.counted(-1, percpu)
        free()
        arch_interrupts_restore(saved.raw)
    }

    /// One exchange: true if the lock was free and is now `me`'s.
    private func take(_ me: UInt32) -> Bool {
        guard taken.exchange(1, ordering: .acquiring) == 0 else { return false }
        holder.store(me, ordering: .relaxed)
        return true
    }

    private func free() {
        holder.store(0, ordering: .relaxed)
        taken.store(0, ordering: .releasing)
    }

    /// Reads only, until the lock looks free (the exchange is retried then).
    private func waitWhileTaken() {
        while taken.load(ordering: .relaxed) != 0 {
            Self.checkHolder(taken.load(ordering: .relaxed), holder.load(ordering: .relaxed))
            arch_spin_pause()
        }
    }

    /// This CPU's count of held SpinLocks (before PerCpu exists: none).
    @unsafe private static func counted(_ delta: Int32, _ percpu: UnsafeMutablePointer<PerCpu>?) {
        guard let percpu = unsafe percpu else { return }
        unsafe percpu.pointee.spinLocksHeld = percpu.pointee.spinLocksHeld &+ UInt32(bitPattern: delta)
    }

    /// This CPU's record (nil before it is installed), read once for the
    /// number and the count of held locks: with interrupts masked, or by a
    /// holder, which they are masked for.
    @inline(__always)
    @unsafe private static func record() -> UnsafeMutablePointer<PerCpu>? {
        unsafe UnsafeMutablePointer<PerCpu>(bitPattern: UInt(arch_percpu()))
    }

    /// `Cpu.current` of the record `record()` returned (0 before one exists).
    @inline(__always)
    @unsafe private static func number(of percpu: UnsafeMutablePointer<PerCpu>?) -> UInt32 {
        guard let percpu = unsafe percpu else { return 0 }
        return unsafe percpu.pointee.number
    }

    /// Locks without touching interrupts: the caller has masked them and
    /// restores them itself. For the scheduler, whose lock is handed across
    /// context switches (the thread that resumes releases it).
    func lockMasked() {
        // Masked by the caller, or the thread could move between reading its
        // CPU and taking the lock, and take it in another CPU's name.
        guard !arch_interrupts_enabled() else { panic("spinlock: lockMasked with interrupts on") }
        let me = Cpu.current + 1
        while !take(me) {
            if holder.load(ordering: .relaxed) == me {
                panic("spinlock: recursive acquire")
            }
            waitWhileTaken()
        }
    }

    /// A lock word no lock can hold is a lock in freed memory (the heap
    /// poisons with 0xA5) or a corrupt one: report it rather than spin
    /// forever (a job kill locked a freed thread object that way).
    private static func checkHolder(_ taken: UInt32, _ value: UInt32) {
        if taken > 1 || value > UInt32(Smp.maxCpus) { panic("spinlock: holder isn't a CPU (freed or corrupt lock)") }
    }

    /// One attempt at `lockMasked`.
    func tryLockMasked() -> Bool {
        take(Cpu.current + 1)
    }

    var holderForDebugging: UInt32 { holder.load(ordering: .relaxed) }

    func unlockMasked() {
        guard holder.load(ordering: .relaxed) == Cpu.current + 1 else {
            panic("spinlock: released by a CPU that doesn't hold it")
        }
        free()
    }

    var isHeldByCurrentCpu: Bool {
        holder.load(ordering: .relaxed) == Cpu.current + 1
    }
}
