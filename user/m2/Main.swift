import CroiRuntime

/// bin/m2 (K8c): Todhchai's M2 exit test, started from bootfs by userboot.
/// It checks what userboot handed on, then: creates a channel pair, passes
/// a VMO across it, waits on a port with a deadline, and prints over
/// debuglog. Then it measures the kernel and IPC budgets (Todhchai
/// performance.md §2) from croi's trace and prints each as a `budget`
/// line (kernel/Kernel/Trace/Budgets.swift's format) for vx bench.
/// Limits fail it only where timing is real (KVM or a known board) and the
/// command line says croi.enforce_budgets=1 (a quiet machine).
@main
struct M2 {
    static var budgets: (nullSyscall: UInt64, channelCall: UInt64, portWake: UInt64, wakeErrorP99: UInt64) {
        (100, 1_000, 2_000, 100_000)
    }

    /// channel_call misses its 1 µs target today (KVM: ~1.4 µs at K8c,
    /// accepted for now; the time is spread over ~11k instructions per
    /// round trip with no single hot spot). Until the IPC path is reworked,
    /// the test enforces this ceiling instead, so regressions still fail.
    static var channelCallCeiling: UInt64 { 1_600 }

    /// The limits enforced on arm64, set from the Orange Pi 6 Plus as it
    /// ships (the owner, 2026-12-10: release kernel, power(8)'s clock, the
    /// median of three boots plus ~15%), the budgets above staying their
    /// targets. amd64 and rv64 keep the budgets as limits.
    static var armLimits: (nullSyscall: UInt64, channelCall: UInt64, portWake: UInt64, counterWake: UInt64,
                           ringRoundTrip: UInt64) {
        (155, 2_450, 3_300, 2_950, 410)
    }

    static func main() {
        let entered = Sys.now()
        do throws(Failure) {
            let (resource, thread) = try startup()
            try exitTest()
            try measure(resource: resource, thread: thread, entered: entered)
        } catch {
            Sys.say("m2: ")
            Sys.say(error.what)
            print(" failed: \(error.status)")
            td_exit(1)
        }
        td_exit(0)
    }

    /// What userboot hands on: the thread (the floor's), the root job and resource,
    /// bootfs, and the command line naming it.
    static func startup() throws(Failure) -> (resource: UInt32, thread: UInt32) {
        let thread = td_runtime_thread_self  // the floor keeps it
        let job = td_startup_take(croi_pa_hnd(UInt32(CROI_PA_JOB_DEFAULT), 0))
        let resource = td_startup_take(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0))
        let bootfs = td_startup_take(croi_pa_hnd(UInt32(CROI_PA_VMO_BOOTFS), 0))
        guard thread != 0, job != 0, resource != 0, bootfs != 0, td_runtime_process_self != 0,
              td_runtime_vmar_root != 0 else { throw Failure(what: "taking startup handles", status: CROI_ERR_BAD_HANDLE) }
        Sys.close(job)
        Sys.close(bootfs)
        // Bytes, not String ==: that needs Unicode normalization tables.
        let next: StaticString = "userboot.next=bin/m2"
        var named = false
        var index = 0
        while let entry = unsafe environ[index] {
            index += 1
            guard unsafe strlen(entry) == next.utf8CodeUnitCount else { continue }
            var same = true
            for j in 0..<next.utf8CodeUnitCount where unsafe UInt8(bitPattern: entry[j]) != next.utf8Start[j] {
                same = false
            }
            if same { named = true }
        }
        guard named else { throw Failure(what: "finding userboot.next in the environment", status: CROI_ERR_NOT_FOUND) }
        // userboot's loader made PT_GNU_RELRO read only once relocated.
        let relro = Image.relroReadOnly()
        guard relro == 1 else { throw Failure(what: "finding its RELRO read only", status: Int64(relro)) }
        print("m2: started from bootfs by userboot, with its handles and the command line")
        return (resource, thread)
    }

    /// The exit test proper.
    static func exitTest() throws(Failure) {
        // A VMO with something in it.
        let text: StaticString = "dia duit from a VMO"
        var vmo: UInt32 = 0
        try Sys.check("creating a VMO", Sys.call(CROI_SYS_VMO_CREATE, 4096, 0, Sys.address(&vmo)))
        // Written through a mapping of its own (V1 cut vmo_write, D37).
        let own = td_runtime_vmar_root
        var written: UInt64 = 0
        let rw = UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE)
        try Sys.check("mapping the VMO to write it", unsafe croi_vmar_map(own, rw, 0, vmo, 0, 4096, &written))
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(written))!.copyMemory(from: text.utf8Start,
                                                                             byteCount: text.utf8CodeUnitCount)
        _ = croi_vmar_unmap(own, written, 4096)

        // A channel pair, and a port watching the far end and a counter
        // (the doorbell a fence rings).
        var near: UInt32 = 0
        var far: UInt32 = 0
        var port: UInt32 = 0
        let fence = try Sys.counter()
        try Sys.check("creating a channel", Sys.call(CROI_SYS_CHANNEL_CREATE, 0, Sys.address(&near), Sys.address(&far)))
        try Sys.check("creating a port", Sys.call(CROI_SYS_PORT_CREATE, 0, Sys.address(&port)))
        // Both watches in one call (principle 12).
        var watches = InlineArray<2, croi_bind_item_t>(repeating: croi_bind_item_t())
        watches[0] = croi_bind_item_t(handle: far, options: UInt32(CROI_BIND_SIGNALS), key: 1,
                                      trigger: UInt64(CROI_SIGNAL_READABLE), status: 1, reserved: 0)
        watches[1] = croi_bind_item_t(handle: fence, options: UInt32(CROI_BIND_VALUE), key: 2, trigger: 1,
                                      status: 1, reserved: 0)
        let bound = Sys.call(CROI_SYS_OBJECT_BIND, UInt64(port), Sys.address(&watches), 2)
        try Sys.check("watching the channel and the fence",
                      bound == 2 && watches[0].status == 0 && watches[1].status == 0 ? 0 : bound < 0 ? bound : -1)
        // The VMO crosses the channel, then the fence is reached: its
        // packet comes second.
        var message: UInt64 = 0x4D32  // "M2"
        try Sys.check("sending the VMO", unsafe croi_channel_write(near, 0, &message, 8, &vmo, 1))
        Sys.signal(fence)
        var packet = croi_port_packet_t()
        try Sys.check("waiting on the port", unsafe croi_port_wait(port, Sys.now() + 1_000_000_000, &packet, 0))
        guard packet.key == 1 else { throw Failure(what: "the channel's packet coming first", status: Int64(packet.key)) }
        var received: UInt64 = 0
        var handle: UInt32 = 0
        var actualBytes: UInt32 = 0
        var actualHandles: UInt32 = 0
        try Sys.check("receiving the VMO", unsafe croi_channel_read(far, 0, &received, &handle, 8, 1, &actualBytes,
                                                                    &actualHandles))
        guard received == 0x4D32, actualBytes == 8, actualHandles == 1, handle != 0 else {
            throw Failure(what: "receiving one message with one handle",
                          status: Int64(actualBytes) | Int64(actualHandles) << 32)
        }
        var base: UInt64 = 0
        try Sys.check("mapping the VMO", unsafe croi_vmar_map(td_runtime_vmar_root, UInt32(CROI_VM_PERM_READ),
                                                  0, handle, 0, 4096, &base))
        for i in 0..<text.utf8CodeUnitCount where unsafe UnsafePointer<UInt8>(bitPattern: UInt(base))![i]
            != text.utf8Start[i] {
            throw Failure(what: "reading the VMO's contents", status: Int64(i))
        }
        print("m2: a VMO crossed a channel and reads back through its own mapping")

        // The fence's packet, then nothing more: the wait ends at its
        // deadline, not before (V1 cut timer objects, D25).
        try Sys.check("waiting for the fence", unsafe croi_port_wait(port, Sys.now() + 1_000_000_000, &packet, 0))
        guard packet.key == 2, packet.type == UInt32(CROI_PKT_TYPE_COUNTER), packet.payload.1 == 1 else {
            throw Failure(what: "the fence's packet", status: Int64(packet.key))
        }
        let deadline = Sys.now() + 5_000_000
        let timedOut = unsafe croi_port_wait(port, deadline, &packet, 0)
        let woke = Sys.now()
        guard timedOut == -21, woke >= deadline else { throw Failure(what: "a port wait timing out", status: timedOut) }
        print("m2: port wait saw the fence, then timed out \((woke - deadline) / 1000) us after its deadline")
        _ = croi_vmar_unmap(td_runtime_vmar_root, base, 4096)
        for h in [handle, near, far, port, fence] { Sys.close(h) }
        print("m2: exit test passed")
    }

    /// Spawn to main: userboot's clock reading before process_create
    /// (croi.spawn_ns=) to the first line of main. KVM: ~50 µs (it was
    /// 0.8-2 ms while every amd64 page fault waited on a TLB shootdown).
    static var spawnToMainLimit: UInt64 { 200_000 }

    static func measure(resource: UInt32, thread: UInt32, entered: UInt64) throws(Failure) {
        Bench.profileCalls = environmentHas("m2.ipc_profile=1")
        Bench.profilePortWake = environmentHas("m2.portwake_profile=1")
        if environmentHas("m2.wake_profile=1") { try Bench.wakeProfile(resource: resource) }
        let r = try Bench.run(resource: resource, thread: thread)
        print("m2: null syscall \(r.nullSyscall) ns (budget \(budgets.nullSyscall))")
        print("m2: channel_call round trip, one core, deadline donation: \(r.channelCall) ns (budget \(budgets.channelCall), ceiling \(channelCallCeiling))")
        print("m2: port wake from CPU \(Bench.bigCpus.client) to CPU \(Bench.bigCpus.waiter): median \(r.portWakeMedian) ns, p99 \(r.portWakeP99) ns (budget \(budgets.portWake))")
        print("m2: wake error, real-time intent: p99 \(r.wakeErrorP99 / 1000) us (budget \(budgets.wakeErrorP99 / 1000))")
        print("m2: ring from CPU \(Bench.bigCpus.client) to CPU \(Bench.bigCpus.waiter), 64-byte slots: \(r.ringPer1000Slots) ns per 1000 slots, round trip \(r.ringRoundTrip) ns, "
              + "\(r.ringKicks) doorbell(s) rung")
        var missed = 0
        func budget(_ name: String, _ value: UInt64, unit: String = "ns", limit: UInt64? = nil, target: UInt64? = nil) {
            var line = "m2: budget name=\(name) value=\(value) unit=\(unit)"
            if let limit { line += " limit=\(limit)" }
            if let target { line += " target=\(target)" }
            print(line)
            if let limit, value >= limit { missed += 1 }
        }
        #if arch(arm64)
            let arm: Bool = true
        #else
            let arm: Bool = false
        #endif
        let a = armLimits
        budget("syscall.null", r.nullSyscall, limit: arm ? a.nullSyscall : budgets.nullSyscall,
               target: arm ? budgets.nullSyscall : nil)
        budget("ipc.channel_call", r.channelCall, limit: arm ? a.channelCall : channelCallCeiling,
               target: budgets.channelCall)
        budget("port.wake_median", r.portWakeMedian, limit: arm ? a.portWake : budgets.portWake,
               target: arm ? budgets.portWake : nil)
        budget("port.wake_p99", r.portWakeP99)
        // K10a: a counter reaching the value a thread waits for (as port wake).
        budget("counter.wake_median", r.counterWakeMedian, limit: arm ? a.counterWake : budgets.portWake,
               target: arm ? budgets.portWake : nil)
        budget("counter.wake_p99", r.counterWakeP99)
        budget("timer.wake_error_p99", r.wakeErrorP99, limit: budgets.wakeErrorP99)
        // D43: ≥ 100 M slots/s (10 µs per 1000), submit + complete < 300 ns,
        // and no doorbell while both sides are busy (ring_kicks = 0). Under
        // a hypervisor a host's stall of one side past its spin makes it
        // sleep, and the other rings, a few times in the run: the count is
        // judged against history there, and limited only on hardware.
        budget("ring.per_1000_slots", r.ringPer1000Slots, limit: 10_000)
        budget("ring.round_trip", r.ringRoundTrip, limit: arm ? a.ringRoundTrip : 300, target: arm ? 300 : nil)
        budget("ring.kicks", r.ringKicks, unit: "count", limit: Sys.underHypervisor ? nil : 1)
        if let spawned = environmentNumber("croi.spawn_ns="), entered > spawned {
            print("m2: spawn to main \((entered - spawned) / 1000) us (budget \(spawnToMainLimit / 1000))")
            budget("process.spawn_to_main", entered - spawned, limit: spawnToMainLimit)
        }
        // K10f, M4's idle budget: 0 wakeups a second. Not a timing, so
        // always enforced.
        let (wakeups, perCpu) = try idleWakeups(resource: resource)
        print("m2: idle for \(idleWindow / 1_000_000) ms: \(wakeups) wakeup(s) besides its own (per CPU: \(perCpu))")
        budget("idle.wakeups", wakeups, unit: "count", limit: 1)
        guard wakeups == 0 else { throw Failure(what: "staying idle", status: Int64(wakeups)) }
        guard Sys.timingIsReal, environmentHas("croi.enforce_budgets=1") else {
            print(missed == 0 ? "m2: budgets met (reported, not enforced)"
                              : "m2: \(missed) budget(s) over (reported, not enforced: see vx bench)")
            return
        }
        guard missed == 0 else { throw Failure(what: "meeting the budgets", status: Int64(missed)) }
        print(r.channelCall < budgets.channelCall ? "m2: budgets met" : "m2: budgets met, channel_call above target")
    }

    static var idleWindow: UInt64 { 500_000_000 }

    /// Every CPU's interrupts (each one a wakeup on an idle machine) over
    /// `idleWindow` while m2 sleeps, less the one that ends its sleep;
    /// counted from CROI_INFO_CPU_STATS. First m2 lets the console finish
    /// its lines (the dumper writes them after m2 does) and its threads
    /// exit.
    static func idleWakeups(resource: UInt32) throws(Failure) -> (UInt64, String) {
        var log: UInt32 = 0
        try Sys.check("creating a log", Sys.call(CROI_SYS_DEBUGLOG_CREATE, 0, 0, Sys.address(&log)))
        defer { Sys.close(log) }
        let giveUp = Sys.now() + 2_000_000_000
        var progress = croi_info_debuglog_t()
        repeat {
            Sys.sleep(until: Sys.now() + 10_000_000)
            try Sys.check("reading debuglog progress",
                          Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(log), UInt64(CROI_INFO_DEBUGLOG), Sys.address(&progress),
                                   UInt64(MemoryLayout<croi_info_debuglog_t>.size)))
        } while progress.printed < progress.written && Sys.now() < giveUp
        // Both buffers in hand and faulted in first: a page fault in the
        // window would be a wakeup (rv64 broadcasts a shootdown per map).
        var before = [croi_info_cpu_stats_t](repeating: croi_info_cpu_stats_t(), count: 64)
        var after = before
        try cpuStats(resource, into: &after)
        // Up to three windows, the quietest kept: a periodic wakeup shows
        // in every one, a straggler (a thread a loaded host ran late, as
        // under TCG) in one.
        var best: (UInt64, String) = (.max, "")
        for _ in 0..<3 {
            try cpuStats(resource, into: &before)
            Sys.sleep(until: Sys.now() + idleWindow)
            try cpuStats(resource, into: &after)
            let window = count(before, after)
            if window.0 < best.0 { best = window }
            if best.0 == 0 { break }
        }
        return best
    }

    static func count(_ before: [croi_info_cpu_stats_t], _ after: [croi_info_cpu_stats_t]) -> (UInt64, String) {
        var total: UInt64 = 0
        var perCpu = ""
        for i in 0..<cpus {
            func taken(_ s: croi_info_cpu_stats_t) -> UInt64 { s.ints + s.timer_ints + s.reschedule_ipis + s.generic_ipis }
            let n = taken(after[i]) - taken(before[i])
            total += n
            perCpu += i == 0 ? "\(n)" : " \(n)"
            if n > 0 { perCpu += "(i\(after[i].ints - before[i].ints) t\(after[i].timer_ints - before[i].timer_ints) r\(after[i].reschedule_ipis - before[i].reschedule_ipis) g\(after[i].generic_ipis - before[i].generic_ipis) cb\(after[i].timers - before[i].timers) sw\(after[i].context_switches - before[i].context_switches))" }
        }
        return (total > 0 ? total - 1 : 0, perCpu)
    }

    static func cpuStats(_ resource: UInt32, into stats: inout [croi_info_cpu_stats_t]) throws(Failure) {
        let count = stats.withUnsafeMutableBytes { raw in
            Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(resource), UInt64(CROI_INFO_CPU_STATS),
                     UInt64(UInt(bitPattern: raw.baseAddress)), UInt64(raw.count))
        }
        try Sys.check("reading CPU stats", count < 0 ? count : 0)
        cpus = Int(count)
    }

    nonisolated(unsafe) static var cpus = 0

    /// Whether the environment (the kernel command line) has `word`.
    static func environmentHas(_ word: StaticString) -> Bool {
        var index = 0
        while let entry = unsafe environ[index] {
            index += 1
            guard unsafe strlen(entry) == word.utf8CodeUnitCount else { continue }
            var same = true
            for j in 0..<word.utf8CodeUnitCount where unsafe UInt8(bitPattern: entry[j]) != word.utf8Start[j] {
                same = false
            }
            if same { return true }
        }
        return false
    }

    /// The decimal number after `prefix` in an environment string.
    static func environmentNumber(_ prefix: StaticString) -> UInt64? {
        var index = 0
        while let entry = unsafe environ[index] {
            index += 1
            let length = unsafe strlen(entry)
            guard length > prefix.utf8CodeUnitCount else { continue }
            var same = true
            for j in 0..<prefix.utf8CodeUnitCount where unsafe UInt8(bitPattern: entry[j]) != prefix.utf8Start[j] {
                same = false
            }
            guard same else { continue }
            var value: UInt64 = 0
            for j in prefix.utf8CodeUnitCount..<length {
                let digit = unsafe UInt8(bitPattern: entry[j]) &- UInt8(ascii: "0")
                guard digit < 10 else { return nil }
                value = value * 10 + UInt64(digit)
            }
            return value
        }
        return nil
    }
}
