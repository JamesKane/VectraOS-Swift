import CKernel
import Fmt
import Synchronization

/// Boot self-test for the log levels (D209): the `croi.log=` parser reads a
/// default level and `kernel=`, ignores what isn't one, the kernel's own
/// record below its level is not written (it takes no ring slot), and the
/// dumper counts the records it is lapped past. Panics on failure.
enum LogLevelsSelfTest {
    static func run(_ console: Uart) {
        parsing()
        filtering()
        drops()
        console.write("  log:    croi.log= parsed (a default, kernel=, junk ignored); a kernel record below its level takes no slot; a lapped dumper counts its drops\n")
    }

    /// With the dumper held, a ring and 100 records more are written: it
    /// counts at least those 100 as dropped (CROI_INFO_DEBUGLOG's), and the
    /// test then takes them back.
    private static func drops() {
        caughtUp()
        let before = DebugLog.progress.dropped
        DebugLog.quiet.store(true, ordering: .releasing)
        let over: UInt64 = 100
        for _ in 0..<(UInt64(DebugLog.slots) + over) {
            KernelLog.write(UInt8(CROI_LOG_INFO)) { $0.write("l") }
        }
        DebugLog.quiet.store(false, ordering: .releasing)
        DebugLog.kick()
        caughtUp()
        let rise = DebugLog.progress.dropped &- before
        guard rise >= over, rise <= UInt64(DebugLog.slots) + over else { panic("log self-test: the dumper's drops") }
        DebugLog.forgive(rise)
    }

    /// Waits until the dumper has finished with every record written.
    private static func caughtUp() {
        let deadline = Clock.now() + 10_000_000_000
        while DebugLog.progress.printed < DebugLog.progress.written {
            guard Clock.now() < deadline else { panic("log self-test: the dumper stood still") }
            Scheduler.sleep(until: Clock.now() + 1_000_000)
        }
    }

    /// The default and the kernel's level after `items`, read in order.
    private static func read(_ items: StaticString...) -> (fallback: UInt8, kernel: UInt8?) {
        var fallback = UInt8(CROI_LOG_INFO)
        var kernel: UInt8? = nil
        for item in items {
            LogLevels.apply(unsafe Span(_unsafeStart: item.utf8Start, count: item.utf8CodeUnitCount), default: &fallback,
                            kernel: &kernel)
        }
        return (fallback, kernel)
    }

    private static func parsing() {
        let info = UInt8(CROI_LOG_INFO), debug = UInt8(CROI_LOG_DEBUG), trace = UInt8(CROI_LOG_TRACE)
        var got = read()
        guard got.fallback == info, got.kernel == nil else { panic("log self-test: nothing given") }
        got = read("debug")
        guard got.fallback == debug, got.kernel == nil else { panic("log self-test: a default level") }
        got = read("info", "vpu=debug", "kernel=trace")
        guard got.fallback == info, got.kernel == trace else { panic("log self-test: kernel= and a component") }
        got = read("warning", "error")
        guard got.fallback == UInt8(CROI_LOG_ERROR), got.kernel == nil else { panic("log self-test: the last default wins") }
        got = read("kernel=debug", "kernel=warning")
        guard got.kernel == UInt8(CROI_LOG_WARNING) else { panic("log self-test: the last kernel= wins") }
        // Neither a level nor a name=level: ignored, the rest kept.
        got = read("loud", "=debug", "kernel=", "kernel=loud", "kernel", "kernel=debug=trace", "debug")
        guard got.fallback == debug, got.kernel == nil else { panic("log self-test: junk is ignored") }
    }

    private static func filtering() {
        let was = LogLevels.kernel
        defer { LogLevels.override(was) }
        LogLevels.override(UInt8(CROI_LOG_INFO))
        KernelLog.write(UInt8(CROI_LOG_DEBUG)) { $0.write("log self-test: debug at info") }
        KernelLog.write(UInt8(CROI_LOG_INFO)) { $0.write("log self-test: info at info") }
        KernelLog.write(UInt8(CROI_LOG_WARNING)) { $0.write("log self-test: warning at info") }
        LogLevels.override(UInt8(CROI_LOG_DEBUG))
        KernelLog.write(UInt8(CROI_LOG_DEBUG)) { $0.write("log self-test: debug at debug") }
        LogLevels.override(UInt8(CROI_LOG_ERROR))
        KernelLog.write(UInt8(CROI_LOG_WARNING)) { $0.write("log self-test: warning at error") }
        LogLevels.override(was)

        // What the ring holds: each marker's severity, 0 if it isn't there.
        var seen = InlineArray<5, UInt8>(repeating: 0)
        var ring = DebugLog.reader()
        var record = InlineArray<256, UInt8>(repeating: 0)
        var dropped: UInt64 = 0
        var span = record.mutableSpan
        while true {
            let got = span.withUnsafeMutableBytes { unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }
            guard got else { break }
            span.withUnsafeMutableBytes { raw in
                let header = unsafe raw.loadUnaligned(as: croi_log_record_t.self)
                guard header.pid == 0 else { return }
                for n in 0..<5 {
                    let text = marker(n)
                    guard Int(header.datalen) == text.utf8CodeUnitCount else { continue }
                    var same = true
                    for i in 0..<text.utf8CodeUnitCount
                    where unsafe raw.load(fromByteOffset: DebugLog.headerSize + i, as: UInt8.self) != text.utf8Start[i] {
                        same = false
                    }
                    if same { seen[n] = header.severity }
                }
            }
        }
        guard seen[0] == 0, seen[1] == UInt8(CROI_LOG_INFO), seen[2] == UInt8(CROI_LOG_WARNING),
              seen[3] == UInt8(CROI_LOG_DEBUG), seen[4] == 0 else { panic("log self-test: the kernel's filter") }
    }

    private static func marker(_ n: Int) -> StaticString {
        switch n {
        case 0: "log self-test: debug at info"
        case 1: "log self-test: info at info"
        case 2: "log self-test: warning at info"
        case 3: "log self-test: debug at debug"
        default: "log self-test: warning at error"
        }
    }
}
