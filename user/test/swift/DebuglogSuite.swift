import CroiRuntime

/// The debuglog as a ring (D38): the one ring in OVERWRITE mode, read
/// through a read-only mapping of the VMO the kernel hands over, with its
/// counter for a doorbell. Moved here from the boot program's round trip
/// when V1 cut debuglog_read; RingCheck covers torn slots on the host.
enum DebuglogSuite {
    static func run() {
        let vmo = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_VMO_DEBUGLOG), 0)))
        let counter = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_DEBUGLOG_COUNTER), 0)))
        check(vmo.raw != 0 && counter.raw != 0, "the ring and its counter handed over")
        refusals(vmo, counter)
        let mapping = Mapping(vmo, length: mapped, permissions: UInt32(CROI_VM_PERM_READ))
        let base = unsafe UnsafeMutableRawPointer(bitPattern: UInt(mapping.address))!
        guard var ring = unsafe NativeRing(attaching: base, size: size, producer: false, slotSize: slotSize,
                                           format: UInt64(CROI_LOG_RING_FORMAT), flags: RingLayout.overwrite) else {
            return check(false, "a reader attached")
        }
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_DEBUGLOG_CREATE, 0, 0, Sys.address(&raw)) == 0, "a log made, with no resource")
        let log = Handle(adopting: raw)
        roundTrip(&ring, log)
        severities(&ring, log)
        levels(&ring)
        doorbell(&ring, log, counter)
        lapped(&ring, log)
        paced(log)
        _ = consume mapping
        print("swift: debuglog passed")
    }

    static var slotSize: Int { Int(CROI_LOG_RECORD_MAX) }
    static var size: Int { RingLayout.size(slotSize: slotSize, count: Int(CROI_LOG_RING_SLOTS))! }
    static var mapped: UInt64 { (UInt64(size) + pageSize - 1) & ~(pageSize - 1) }
    static var headerSize: Int { MemoryLayout<croi_log_record_t>.size }

    /// Reading is holding the handles: neither writes, and debuglog_create
    /// takes no resource and no options.
    static func refusals(_ vmo: borrowing Handle, _ counter: borrowing Handle) {
        var at: UInt64 = 0
        let rw = UInt32(CROI_VM_PERM_READ) | UInt32(CROI_VM_PERM_WRITE)
        check(unsafe croi_vmar_map(td_runtime_vmar_root, rw, 0, vmo.raw, 0, mapped, &at) == Status.accessDenied,
              "the ring can't be mapped writable")
        check(croi_counter_add(counter.raw, 1) == Status.accessDenied, "nor its counter added to")
        let resource = td_startup_take(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0))
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_DEBUGLOG_CREATE, UInt64(resource), 0, Sys.address(&out)) == Status.invalidArgs
                  && Sys.call(CROI_SYS_DEBUGLOG_CREATE, 0, 0x4000_0000, Sys.address(&out)) == Status.invalidArgs,
              "a log only writes")
        _ = croi_handle_close(resource)
    }

    static func write(_ log: borrowing Handle, _ text: StaticString, options: UInt64 = 0) -> Bool {
        Sys.call(CROI_SYS_DEBUGLOG_WRITE, log.arg, options, unsafe UInt64(UInt(bitPattern: text.utf8Start)),
                 UInt64(text.utf8CodeUnitCount)) == 0
    }

    static func read(_ ring: inout NativeRing, _ record: inout InlineArray<256, UInt8>,
                     _ dropped: inout UInt64) -> Bool {
        var span = record.mutableSpan
        return span.withUnsafeMutableBytes { unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }
    }

    /// Reads everything there is; the drops.
    static func drain(_ ring: inout NativeRing) -> UInt64 {
        var record = InlineArray<256, UInt8>(repeating: 0)
        var dropped: UInt64 = 0
        while read(&ring, &record, &dropped) {}
        return dropped
    }

    /// A record written comes back whole: its sequence, this process's
    /// koids, the severity and the text, zeros after it.
    static func roundTrip(_ ring: inout NativeRing, _ log: borrowing Handle) {
        _ = drain(&ring)
        let sequence = ring.position
        let text: StaticString = "swift: round trip"
        check(write(log, text), "a record written")
        var record = InlineArray<256, UInt8>(repeating: 0xff)
        var dropped: UInt64 = 0
        check(read(&ring, &record, &dropped) && dropped == 0, "and read back")
        let header = unsafe record.span.bytes.unsafeLoadUnaligned(as: croi_log_record_t.self)
        var basic = croi_info_handle_basic_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(td_runtime_process_self), UInt64(CROI_INFO_HANDLE_BASIC),
                       Sys.address(&basic), UInt64(MemoryLayout<croi_info_handle_basic_t>.size), 0, 0) == 0,
              "this process's koid")
        var same = header.sequence == sequence && header.datalen == UInt16(text.utf8CodeUnitCount)
            && header.severity == UInt8(CROI_LOG_INFO) && header.pid == basic.koid && header.tid != 0
        for i in 0..<text.utf8CodeUnitCount where unsafe record[headerSize + i] != text.utf8Start[i] { same = false }
        for i in (headerSize + text.utf8CodeUnitCount)..<slotSize where record[i] != 0 { same = false }
        check(same, "with its sequence, koids, severity and text")
    }

    /// Reads everything there is: for each of `texts`, the severity and flags of this process's first
    /// record with exactly that text (0 and 0 if it wrote none).
    static func scan(_ ring: inout NativeRing, _ texts: [StaticString]) -> [(severity: UInt8, flags: UInt8)] {
        var basic = croi_info_handle_basic_t()
        _ = Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(td_runtime_process_self), UInt64(CROI_INFO_HANDLE_BASIC),
                     Sys.address(&basic), UInt64(MemoryLayout<croi_info_handle_basic_t>.size), 0, 0)
        var seen = [(severity: UInt8, flags: UInt8)](repeating: (0, 0), count: texts.count)
        var record = InlineArray<256, UInt8>(repeating: 0)
        var dropped: UInt64 = 0
        while read(&ring, &record, &dropped) {
            let header = unsafe record.span.bytes.unsafeLoadUnaligned(as: croi_log_record_t.self)
            guard header.pid == basic.koid else { continue }
            for (n, text) in texts.enumerated() where seen[n].severity == 0 && Int(header.datalen) == text.utf8CodeUnitCount {
                var same = true
                for i in 0..<text.utf8CodeUnitCount where unsafe record[headerSize + i] != text.utf8Start[i] { same = false }
                if same { seen[n] = (header.severity, header.flags) }
            }
        }
        return seen
    }

    /// The severity rides in the options' bits 8-15 (0 is INFO); the flags stay in the low byte; anything
    /// else in the options, or a severity log.h doesn't have, is refused.
    static func severities(_ ring: inout NativeRing, _ log: borrowing Handle) {
        _ = drain(&ring)
        let shift = UInt64(CROI_LOG_SEVERITY_SHIFT)
        check(write(log, "swift: sev warning", options: UInt64(CROI_LOG_WARNING) << shift)
                  && write(log, "swift: sev error", options: UInt64(CROI_LOG_ERROR) << shift)
                  && write(log, "swift: sev trace local",
                           options: UInt64(CROI_LOG_TRACE) << shift | UInt64(CROI_LOG_LOCAL))
                  && write(log, "swift: sev none"), "records written at each severity")
        let seen = scan(&ring, ["swift: sev warning", "swift: sev error", "swift: sev trace local", "swift: sev none"])
        check(seen[0].severity == UInt8(CROI_LOG_WARNING), "a WARNING keeps its severity")
        check(seen[1].severity == UInt8(CROI_LOG_ERROR), "an ERROR keeps its severity")
        check(seen[2].severity == UInt8(CROI_LOG_TRACE) && seen[2].flags == UInt8(CROI_LOG_LOCAL),
              "a TRACE keeps its severity, and the flag its byte")
        check(seen[3].severity == UInt8(CROI_LOG_INFO) && seen[3].flags == 0, "none is INFO")
        check(!write(log, "x", options: 0x35 << shift) && !write(log, "x", options: 0x70 << shift)
                  && !write(log, "x", options: 1 << 16) && !write(log, "x", options: 0x01),
              "a severity log.h lacks, a stray bit and a stray flag are refused")
    }

    /// A line through the floor's `td_log_write` (what Sys's Log writes with, D209).
    static func line(_ severity: UInt8, _ text: StaticString) {
        unsafe td_log_write(severity, UnsafeRawPointer(text.utf8Start), text.utf8CodeUnitCount)
    }

    /// The floor's level (D209): LOG=debug (the kernel gives every suite) set this process's, a line below
    /// the level takes no ring slot at each level, and print is an INFO line.
    static func levels(_ ring: inout NativeRing) {
        check(td_log_level() == UInt8(CROI_LOG_DEBUG), "LOG=debug is this process's level")
        _ = drain(&ring)
        line(UInt8(CROI_LOG_TRACE), "swift: lv trace")
        line(UInt8(CROI_LOG_DEBUG), "swift: lv debug")
        line(UInt8(CROI_LOG_WARNING), "swift: lv warning")
        line(UInt8(CROI_LOG_ERROR), "swift: lv error")
        print("swift: lv print")
        let texts: [StaticString] = ["swift: lv trace", "swift: lv debug", "swift: lv warning", "swift: lv error",
                                     "swift: lv print"]
        var seen = scan(&ring, texts)
        check(seen[0].severity == 0 && seen[1].severity == UInt8(CROI_LOG_DEBUG),
              "at DEBUG: a TRACE line takes no slot, a DEBUG one does")
        check(seen[2].severity == UInt8(CROI_LOG_WARNING) && seen[3].severity == UInt8(CROI_LOG_ERROR),
              "and WARNING and ERROR lines carry theirs")
        check(seen[4].severity == UInt8(CROI_LOG_INFO), "print is INFO")
        td_log_set_level(UInt8(CROI_LOG_INFO))
        line(UInt8(CROI_LOG_DEBUG), "swift: lv debug")
        line(UInt8(CROI_LOG_INFO), "swift: lv info")
        print("swift: lv print")
        seen = scan(&ring, ["swift: lv debug", "swift: lv info", "swift: lv print"])
        check(seen[0].severity == 0 && seen[1].severity == UInt8(CROI_LOG_INFO) && seen[2].severity == UInt8(CROI_LOG_INFO),
              "at INFO: a DEBUG line takes no slot, INFO and print do")
        td_log_set_level(UInt8(CROI_LOG_WARNING))
        line(UInt8(CROI_LOG_INFO), "swift: lv info")
        print("swift: lv print")
        line(UInt8(CROI_LOG_WARNING), "swift: lv warning")
        seen = scan(&ring, ["swift: lv info", "swift: lv print", "swift: lv warning"])
        check(seen[0].severity == 0 && seen[1].severity == 0 && seen[2].severity == UInt8(CROI_LOG_WARNING),
              "at WARNING: INFO and print take no slot, a WARNING does")
        td_log_set_level(UInt8(CROI_LOG_DEBUG))
    }

    /// The counter is the producer cursor: a caught-up reader binds VALUE
    /// at its position plus one, and the next record rings it.
    static func doorbell(_ ring: inout NativeRing, _ log: borrowing Handle, _ counter: borrowing Handle) {
        _ = drain(&ring)
        let port = Port()
        check(port.bind(counter, UInt32(CROI_BIND_VALUE), key: 7, trigger: ring.position + 1) == 0,
              "a caught-up reader binds the counter")
        check(port.empty, "which waits while nothing is written")
        check(write(log, "swift: doorbell"), "a record written")
        let packet = port.next(deadline: Sys.now() + 1_000_000_000)
        check(packet != nil && packet!.key == 7 && packet!.type == UInt32(CROI_PKT_TYPE_COUNTER),
              "rings the doorbell")
        check(drain(&ring) == 0 && ring.position == packet!.payload.1,
              "whose value is the cursor")
    }

    /// A reader lapped by more than the ring holds skips to the oldest
    /// record still there and counts the rest as dropped.
    static func lapped(_ ring: inout NativeRing, _ log: borrowing Handle) {
        _ = drain(&ring)
        let start = ring.position
        let count = UInt64(CROI_LOG_RING_SLOTS) + 100
        var written = true
        for _ in 0..<count { written = written && write(log, "l") }
        check(written, "a lap of records written")
        var record = InlineArray<256, UInt8>(repeating: 0)
        var dropped: UInt64 = 0, kept: UInt64 = 0
        var ordered = true
        while read(&ring, &record, &dropped) {
            let header = unsafe record.span.bytes.unsafeLoadUnaligned(as: croi_log_record_t.self)
            ordered = ordered && header.sequence == ring.position - 1
            kept += 1
        }
        check(dropped >= 100 && kept <= UInt64(CROI_LOG_RING_SLOTS) && ordered
                  && kept + dropped == ring.position - start && ring.position - start >= count,
              "a lapped reader resynchronises and counts its drops")
    }

    static func progress(_ log: borrowing Handle) -> croi_info_debuglog_t {
        var p = croi_info_debuglog_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, log.arg, UInt64(CROI_INFO_DEBUGLOG), Sys.address(&p),
                       UInt64(MemoryLayout<croi_info_debuglog_t>.size), 0, 0), is: 0, "the debuglog's progress")
        check(p.printed <= p.written, "never more printed than written")
        return p
    }

    /// A paced process (D209) writes two rings' worth of records at once: it never gets further ahead of
    /// the console than the backlog it waits at and the records between two looks, and none is dropped.
    static func paced(_ log: borrowing Handle) {
        func caughtUp() -> croi_info_debuglog_t {
            let deadline = Sys.now() + 10_000_000_000
            var p = progress(log)
            while p.printed < p.written && Sys.now() < deadline {
                Sys.sleep(10_000_000)
                p = progress(log)
            }
            return p
        }
        let before = caughtUp()
        check(before.printed >= before.written, "the console caught up")
        td_log_pace()
        var furthest: UInt64 = 0
        for _ in 0..<(2 * Int(CROI_LOG_RING_SLOTS)) {
            print("p")
            let p = progress(log)
            furthest = max(furthest, p.written &- min(p.printed, p.written))
        }
        let after = caughtUp()
        check(after.written >= before.written + 2 * UInt64(CROI_LOG_RING_SLOTS) && after.printed >= after.written,
              "two rings' worth written and printed")
        // 383 unprinted at a look, 32 records to the next, and room for the kernel's own.
        check(furthest <= 384 + 32 + 16, "paced, never far ahead of the console")
        check(after.dropped == before.dropped, "paced, none dropped")
    }
}
