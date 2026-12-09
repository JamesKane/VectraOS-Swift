import CHandoff
import CKernel
import CrashLog
import Fmt
import Synchronization

/// The kernel's panic record (D191, crashlog(6)): what a panic leaves in the
/// crash-log region the loader reserved, and what the next boot does with
/// it. The record is the panic's message, the registers when it came from
/// an exception, the return addresses, and the debuglog's tail; the format
/// is lib/crashlog's, checked by a magic and a CRC-32C so that RAM left in
/// any state is never mistaken for one.
///
/// A panic writes it after the console report and before it halts or
/// resets, from any context: no lock, no allocation, and a second panic
/// inside the first is dropped (`busy`). The lines are written back to RAM
/// (cache clean) before the machine resets, since a reset loses the
/// caches. Nothing calls firmware.
///
/// The next boot (`boot`, before the PMM takes the memory) prints a record
/// it finds and marks it shown, and hands a copy to user space in the boot
/// data (BootData's CRASHLOG item). crashd publishes that to /data and asks
/// for the region to be cleared (system_powerctl CLEAR_CRASHLOG); until
/// then it stays, so a boot that dies before publishing still shows it.
enum PanicRecord {
    /// The region's physical address and size: 0 until `boot` has seen the
    /// handoff's, and so for a panic before that, which leaves no record.
    nonisolated(unsafe) private static var region: UInt64 = 0
    nonisolated(unsafe) private static var capacity = 0
    private static let busy = Atomic<UInt32>(0)  // a word: exchange on a byte is an LR/SC loop on rv64
    /// The registers of the exception that ended in the panic, if one did.
    nonisolated(unsafe) private static var frame = arch_exception_frame_t()
    nonisolated(unsafe) private static var haveFrame = false
    /// What the previous boot left, found by `boot`: its bytes (header and
    /// body), or 0.
    nonisolated(unsafe) private(set) static var previousBytes = 0

    private static var base: UnsafeMutableRawPointer {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(region)))!
    }

    private static var arch: UInt32 {
        #if arch(x86_64)
        CrashLog.Arch.amd64
        #elseif arch(arm64)
        CrashLog.Arch.arm64
        #else
        CrashLog.Arch.rv64
        #endif
    }

    /// The previous boot's bytes, for BootData: a pointer to the record in
    /// the physmap.
    static var previous: UnsafeRawPointer? { previousBytes > 0 ? unsafe UnsafeRawPointer(base) : nil }

    /// Writes the stored lines back to RAM.
    private static func clean(_ bytes: Int) {
        unsafe arch_cache_op(UInt64(UInt(bitPattern: base)), UInt64(bytes), UInt32(CROI_CACHE_CLEAN), arch_cache_line())
    }

    /// Reads the handoff's region and the record in it; prints a fresh
    /// one. Boot, on the kernel's own tables, before the PMM and the heap.
    static func boot(_ handoff: croi_handoff_t, _ console: borrowing Uart) {
        guard handoff.crashlog != 0, handoff.crashlog_size >= UInt64(CrashLog.headerSize * 2) else {
            console.write("  crash log: none (no region)\n")
            return
        }
        region = handoff.crashlog
        capacity = Int(handoff.crashlog_size)
        let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(base), byteCount: capacity)
        guard let info = CrashLog.parse(span) else {
            console.write("  crash log: ")
            console.write(hex: region)
            console.write(", no record\n")
            return
        }
        previousBytes = CrashLog.headerSize + info.length
        guard info.state == CrashLog.State.fresh else {
            console.write("  crash log: the record of panic ")
            console.write(decimal: info.sequence)
            console.write(" is still waiting to be published\n")
            return
        }
        console.write("\ncroi kernel: THE PREVIOUS BOOT PANICKED (record ")
        console.write(decimal: info.sequence)
        console.write(", cpu ")
        console.write(decimal: UInt64(info.cpu))
        console.write(", ")
        console.write(decimal: info.time / 1_000_000)
        console.write(" ms after boot, image ")
        console.write(hex: info.imageBase)
        console.write(", link ")
        console.write(hex: info.linkBase)
        if info.overwritten > 0 {
            console.write("; ")
            console.write(decimal: UInt64(info.overwritten))
            console.write(" earlier unread")
        }
        console.write(")\n")
        show(CrashLog.Tag.message, "message", span, info, console, tail: 1024)
        show(CrashLog.Tag.report, "registers", span, info, console, tail: 4096)
        show(CrashLog.Tag.backtrace, "backtrace", span, info, console, tail: 1024)
        show(CrashLog.Tag.log, "log, its last lines", span, info, console, tail: 3072)
        console.write("croi kernel: end of the previous boot's panic record\n\n")
        unsafe CrashLog.markShown(base)
        clean(CrashLog.headerSize)
    }

    /// Prints the last `tail` bytes of a section, from a line's start.
    private static func show(_ tag: UInt32, _ title: StaticString, _ span: RawSpan, _ info: CrashLog.Info,
                             _ console: borrowing Uart, tail: Int) {
        guard let range = CrashLog.section(tag, in: span, info), !range.isEmpty else { return }
        console.write("  [")
        console.write(title)
        console.write("]\n")
        var start = max(range.lowerBound, range.upperBound - tail)
        let bytes = unsafe UnsafePointer<UInt8>(base.assumingMemoryBound(to: UInt8.self))
        if start > range.lowerBound {
            while start < range.upperBound, unsafe bytes[start - 1] != 10 { start += 1 }
        }
        console.write(utf8: unsafe Span(_unsafeStart: bytes + start, count: range.upperBound - start))
        if range.upperBound > 0, unsafe bytes[range.upperBound - 1] != 10 { console.write("\n") }
    }

    /// system_powerctl CLEAR_CRASHLOG: forgets the record, whether or not
    /// there is one. A record that a panic wrote since boot goes too; it
    /// is the caller's to publish first (crashd does).
    static func clear() {
        guard region != 0 else { return }
        unsafe CrashLog.clear(base)
        previousBytes = 0
        clean(CrashLog.headerSize)
        WarmBoot.arm()  // with nothing waiting, the next panic may warm boot
    }

    /// The registers of the exception about to end in a panic.
    static func note(_ f: arch_exception_frame_t) {
        frame = f
        haveFrame = true
    }

    /// A panic's section: its text goes to the record a byte at a time.
    @safe private struct Section: TextOutput {
        let writer: UnsafeMutablePointer<CrashLogWriter>
        func write(utf8: Span<UInt8>) {
            for i in 0..<utf8.count { unsafe writer.pointee.append(utf8[i]) }
        }
    }

    /// Writes the record for a panic with `message`.
    static func write(_ message: StaticString) {
        guard region != 0, busy.exchange(1, ordering: .acquiringAndReleasing) == 0 else { return }
        let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(base), byteCount: capacity)
        var writer = unsafe CrashLogWriter(
            base: base, capacity: capacity, previous: CrashLog.parse(span), cpu: Cpu.current, time: Clock.now(),
            imageBase: kernel_image_start(), linkBase: KernelLayout.linkBase, arch: arch)
        withUnsafeMutablePointer(to: &writer) { w in
            let out = unsafe Section(writer: w)
            unsafe w.pointee.begin(CrashLog.Tag.message)
            out.write(message)
            unsafe w.pointee.begin(CrashLog.Tag.report)
            if haveFrame {
                ExceptionFrame.report(frame, to: out)
            } else {
                // No exception: the panicking call's own frame and stack pointers.
                var here: UInt64 = 0
                let sp = withUnsafeMutablePointer(to: &here) { UInt64(UInt(bitPattern: $0)) }
                out.write("panic called, no exception:")
                out.write(register: "fp", croi_frame_address())
                out.write(register: "sp", sp)
                out.write("\n")
            }
            unsafe w.pointee.begin(CrashLog.Tag.backtrace)
            var frames = InlineArray<16, UInt64>(repeating: 0)
            var count = 0
            var start = croi_frame_address()
            if haveFrame {
                out.write(hex: ExceptionFrame.programCounter(frame))
                out.write("\n")
                start = ExceptionFrame.framePointer(frame)
            }
            Sampler.walkKernel(start, stack: haveFrame ? ExceptionFrame.stackPointer(frame) : start, &frames, &count,
                               encode: false)
            for i in 0..<count {
                out.write(hex: frames[i])
                out.write("\n")
            }
            unsafe w.pointee.begin(CrashLog.Tag.log)
            DebugLog.tail(lines: 120) { byte in unsafe w.pointee.append(byte) }
            unsafe w.pointee.finish()
        }
        clean(CrashLog.headerSize + capacity)
    }
}
