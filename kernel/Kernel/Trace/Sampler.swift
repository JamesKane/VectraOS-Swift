import CKernel
import Synchronization

/// Tick sampling (roadmap "Trace", K6): while CROI_TRACE_SAMPLE is on,
/// every CPU running a thread takes a sample each period, written as a
/// SAMPLE record and frame-pointer FRAMES records (trace.h). A CPU arms its
/// sampling timer only while it runs something: a switch to its idle
/// thread cancels it (K10f: before, the tick that found it idle lapsed,
/// one wakeup per idle stretch, and after `stop` every armed one), and the
/// next switch to a thread re-arms it, so idle CPUs stay tickless. The
/// period counts busy time: a disarm keeps what was left of it and the
/// re-arm spends that first. Before (2026-10-26), each re-arm waited a
/// whole period, so a thread that ran in bursts shorter than one between
/// idle stretches (fs serving small reads: ~84 µs a request at 4 kHz's
/// 250 µs) was hardly ever sampled.
///
/// Stacks are walked through frame pointers (kernel and user code keep
/// them): kernel frames only within the interrupted stack, user frames by
/// the fault-safe copy, which in interrupt context never pages memory in.
enum Sampler {
    static var maxHz: UInt64 { 10_000 }
    static let armFailures = Atomic<UInt64>(0)
    static let lapses = Atomic<UInt64>(0)
    private static let period = Atomic<UInt64>(0)
    /// Bumped by every start and stop: older timers lapse when they fire.
    private static let generation = Atomic<UInt64>(0)

    static func start(hz: UInt64) {
        period.store(1_000_000_000 / min(max(hz, 1), maxHz), ordering: .relaxed)
        generation.wrappingAdd(1, ordering: .releasing)
        armHere(0)
        Ipi.callOthers(armHere, 0)
    }

    static func stop() {
        period.store(0, ordering: .relaxed)
        generation.wrappingAdd(1, ordering: .releasing)
    }

    /// The scheduler switched this CPU to `next` (its lock held).
    @inline(__always)
    static func switched(to next: ThreadPointer) {
        if next.pointee.isIdle {
            disarm()
        } else if croi_trace_categories() & CROI_TRACE_SAMPLE != 0 {
            arm()
        }
    }

    /// Cancels this CPU's sampling timer, if it has one, keeping the busy
    /// time left of its period.
    private static func disarm() {
        let percpu = Cpu.here
        guard percpu.pointee.samplerArmed != 0 else { return }
        Timers.cancel(percpu.pointee.samplerTimer)
        percpu.pointee.samplerArmed = 0
        let now = Clock.now()
        let deadline = percpu.pointee.samplerDeadline
        percpu.pointee.samplerLeft = deadline > now ? deadline - now : 1
    }

    private static let armHere: Ipi.Function = { _ in
        let percpu = Cpu.here
        percpu.pointee.samplerLeft = 0
        if !Scheduler.current.pointee.isIdle { arm() }
    }

    /// Arms this CPU's sampling timer unless it has one for this generation,
    /// for what is left of the period.
    private static func arm() {
        let percpu = Cpu.here
        let current = generation.load(ordering: .acquiring)
        let interval = period.load(ordering: .relaxed)
        guard interval != 0, percpu.pointee.samplerArmed != current else { return }
        let left = percpu.pointee.samplerLeft
        percpu.pointee.samplerLeft = 0
        // What is left of a period fires when due, with no slack: a timer
        // fires at its deadline plus slack, so bursts shorter than the
        // slack cancelled it, due, every time (fs's ~13 µs bursts against
        // 31 µs at 4 kHz: a sample per ~1.2 ms of its busy time).
        let carried = left != 0 && left <= interval
        let deadline = Clock.now() + (carried ? left : interval)
        if let id = Timers.arm(deadline: deadline, slack: carried ? 0 : interval / 8, tick, current) {
            percpu.pointee.samplerArmed = current
            percpu.pointee.samplerTimer = id
            percpu.pointee.samplerDeadline = deadline
        } else {
            armFailures.wrappingAdd(1, ordering: .relaxed)
        }
    }

    private static let tick: Timers.Callback = { armedGeneration, _ in
        let percpu = Cpu.here
        guard percpu.pointee.samplerArmed == armedGeneration else { return }
        percpu.pointee.samplerArmed = 0
        guard armedGeneration == generation.load(ordering: .acquiring),
              croi_trace_categories() & CROI_TRACE_SAMPLE != 0 else { return }
        let thread = Scheduler.current
        guard !thread.pointee.isIdle, percpu.pointee.interruptFrame != 0 else {  // lapses
            lapses.wrappingAdd(1, ordering: .relaxed)
            return
        }
        unsafe sample(UnsafePointer(bitPattern: UInt(percpu.pointee.interruptFrame))!, thread, source: 0)
        arm()
    }

    /// Writes one sample of the interrupted context `frame` (this CPU, in
    /// interrupt context).
    static func sample(_ frame: UnsafePointer<arch_exception_frame_t>, _ thread: ThreadPointer, source: UInt64) {
        var frames = InlineArray<16, UInt64>(repeating: 0)
        let (pc, count) = unsafe backtrace(frame, thread, &frames, encode: true)
        Trace.write(CROI_TRACE_SAMPLE, UInt16(CROI_TK_SAMPLE), pc, UInt64(count) << 8 | source)
        var i = 0
        while i < count {
            Trace.write(CROI_TRACE_SAMPLE, UInt16(CROI_TK_FRAMES), frames[i], i + 1 < count ? frames[i + 1] : 0)
            i += 2
        }
    }

    /// The interrupted context's PC and return addresses (kernel ones as
    /// image offsets with CROI_SAMPLE_KERNEL when `encode`, else as they
    /// are: lockup reports print them for llvm-symbolizer).
    static func backtrace(_ frame: UnsafePointer<arch_exception_frame_t>, _ thread: ThreadPointer,
                          _ frames: inout InlineArray<16, UInt64>, encode: Bool) -> (pc: UInt64, count: Int) {
        let f = unsafe frame.pointee
        var count = 0
        let pc: UInt64
        if ExceptionFrame.fromUser(f) {
            pc = ExceptionFrame.programCounter(f)
            walkUser(ExceptionFrame.framePointer(f), &frames, &count)
        } else {
            pc = encode ? encodeKernel(ExceptionFrame.programCounter(f)) : ExceptionFrame.programCounter(f)
            walkKernel(ExceptionFrame.framePointer(f), stack: ExceptionFrame.stackPointer(f), &frames, &count,
                       encode: encode)
            // A user thread in a syscall: its user context is the frame at
            // the top of its kernel stack.
            if thread.pointee.aspace != nil, count < frames.count {
                let top = thread.pointee.stack.top
                let user = unsafe UnsafePointer<arch_exception_frame_t>(
                    bitPattern: UInt(top) - UInt(MemoryLayout<arch_exception_frame_t>.stride))!
                if unsafe ExceptionFrame.fromUser(user.pointee) {
                    frames[count] = unsafe ExceptionFrame.programCounter(user.pointee)
                    count += 1
                    unsafe walkUser(ExceptionFrame.framePointer(user.pointee), &frames, &count)
                }
            }
        }
        return (pc, count)
    }

    private static func encodeKernel(_ address: UInt64) -> UInt64 {
        (address &- kernel_image_start()) | CROI_SAMPLE_KERNEL
    }

    /// Frame records: amd64 and arm64 keep (caller's frame, return address)
    /// at the frame pointer; rv64 just below it.
    private static var recordOffset: Int64 {
        #if arch(riscv64)
        -16
        #else
        0
        #endif
    }

    /// Kernel frames: only within the 16 KiB stack `stack` points into (by
    /// the stack geometry, stack.h), each frame above the last.
    static func walkKernel(_ start: UInt64, stack: UInt64, _ frames: inout InlineArray<16, UInt64>,
                                   _ count: inout Int, encode: Bool) {
        let size = UInt64(CROI_KERNEL_STACK_SIZE)
        let base = stack & ~(2 * size - 1)
        var fp = start
        while count < frames.count, fp & 7 == 0 {
            let record = UInt64(bitPattern: Int64(bitPattern: fp) + recordOffset)
            guard record >= base, record + 16 <= base + size, fp >= stack else { break }
            let words = unsafe UnsafePointer<UInt64>(bitPattern: UInt(record))!
            #if arch(arm64)
            let (previous, ret) = unsafe (words[0], arch_pac_strip(words[1]))  // signed (K14p)
            #else
            let (previous, ret) = unsafe (words[0], words[1])
            #endif
            guard ret != 0 else { break }
            frames[count] = encode ? encodeKernel(ret) : ret
            count += 1
            guard previous > fp else { break }
            fp = previous
        }
    }

    /// User frames, through the fault-safe copy.
    private static func walkUser(_ start: UInt64, _ frames: inout InlineArray<16, UInt64>, _ count: inout Int) {
        var fp = start
        while count < frames.count, fp != 0, fp & 7 == 0 {
            var words: (UInt64, UInt64) = (0, 0)
            // Wrapping: the frame pointer is the user's, any value at all
            // (one near 2^63 trapped here); UserCopy refuses what isn't theirs.
            let record = UInt64(bitPattern: Int64(bitPattern: fp) &+ recordOffset)
            let copied = withUnsafeMutableBytes(of: &words) { unsafe UserCopy.from($0.baseAddress!, record, 16) }
            guard copied == 0, words.1 != 0 else { break }
            frames[count] = words.1
            count += 1
            guard words.0 > fp else { break }
            fp = words.0
        }
    }
}
