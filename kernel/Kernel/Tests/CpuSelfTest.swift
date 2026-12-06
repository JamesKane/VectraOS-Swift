// SPDX-License-Identifier: BSD-3-Clause

import AcpiRoot
import CKernel
import Fmt
import PageTables
import Synchronization

/// Probes run on other CPUs by the IPI self-test (C function pointers:
/// they can't capture, so results go through these globals).
private enum IpiProbe {
    static let count = Atomic<Int>(0)
    nonisolated(unsafe) static var seen = InlineArray<64, UInt64>(repeating: 0)

    static let increment: Ipi.Function = { _ in
        count.wrappingAdd(1, ordering: .relaxed)
    }
    static let read: Ipi.Function = { address in
        seen[Int(Cpu.current)] = unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
    }
}

/// Cross-CPU calls reach every other CPU exactly once, and TLB shootdown
/// makes a remapped kernel page visible everywhere: every CPU reads it
/// (caching the translation), the page is remapped to other memory, and
/// every CPU must then see the new contents.
func ipiSelfTest(expecting others: Int, _ console: Uart) {
    // Every secondary takes IPIs by now (Ipi.waitForSecondaries).
    guard Ipi.callOthers(IpiProbe.increment, 0) == others,
          IpiProbe.count.load(ordering: .relaxed) == others
    else { panic("ipi self-test: call did not reach every CPU once") }

    let page = KernelLayout.pageSize
    guard let first = pmm.allocatePage(), let second = pmm.allocatePage() else { panic("ipi self-test: no pages") }
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(first)))!.pointee = 0xAAAA
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(second)))!.pointee = 0xBBBB
    let data = MapAttributes(writable: true, global: true)
    do throws(VmError) {
        let window = try kernelAspace.reserve(size: page, alignment: page)
        try kernelAspace.withArch { (arch) throws(VmError) in try arch.map(virt: window, phys: first, size: page, data) }
        Ipi.callOthers(IpiProbe.read, window)
        for cpu in 1..<Smp.count where IpiProbe.seen[cpu] != 0xAAAA {
            panic("ipi self-test: first mapping not seen")
        }
        try kernelAspace.withArch { (arch) throws(VmError) in
            try arch.unmap(virt: window, size: page)
            try arch.map(virt: window, phys: second, size: page, data)
        }
        Ipi.callOthers(IpiProbe.read, window)
        for cpu in 1..<Smp.count where IpiProbe.seen[cpu] != 0xBBBB {
            panic("ipi self-test: stale translation after shootdown")
        }
        try kernelAspace.free(window)
    } catch {
        panic("ipi self-test: VmError")
    }
    pmm.free(first)
    pmm.free(second)
    console.write("  ipi:    sync calls reach ")
    console.write(decimal: UInt64(others))
    console.write(" CPUs; remapped page seen everywhere after shootdown\n")
}

/// Results reported by timer callbacks (C function pointers: no captures).
private enum TimerProbe {
    nonisolated(unsafe) static var firedAt = InlineArray<4, UInt64>(repeating: 0)
    nonisolated(unsafe) static var firedInInterrupt = InlineArray<4, UInt64>(repeating: 0)
    static let cpusFired = Atomic<Int>(0)

    static let record: Timers.Callback = { probe, _ in
        firedAt[Int(probe)] = Clock.now()
        firedInInterrupt[Int(probe)] = Timers.interruptCount
    }
    static let countCpu: Timers.Callback = { _, _ in
        cpusFired.wrappingAdd(1, ordering: .relaxed)
    }
    static let armOnThisCpu: Ipi.Function = { _ in
        Timers.arm(deadline: Clock.now() + 3_000_000, countCpu, 0)
    }
}

/// Owned timer nodes for the time self-test, more than a CPU's slots.
private enum OwnedTimerProbe {
    static var count: Int { 200 }
    /// Heap blocks: `count` nodes, fire times and fire counts.
    nonisolated(unsafe) static var nodes: UInt64 = 0
    nonisolated(unsafe) static var firedAt: UInt64 = 0
    nonisolated(unsafe) static var fires: UInt64 = 0
    /// 1 where a cancel won (the callback must then never run).
    nonisolated(unsafe) static var won: UInt64 = 0
    nonisolated(unsafe) static var armedOn = 0

    static func node(_ i: Int) -> TimerNodePointer {
        unsafe TimerNodePointer(UnsafeMutablePointer<TimerNode>(bitPattern: UInt(nodes))! + i)
    }

    static func slot(_ block: UInt64, _ i: Int) -> UnsafeMutablePointer<UInt64> {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(block))! + i
    }

    static let record: Timers.Callback = { i, _ in
        unsafe slot(firedAt, Int(i)).pointee = Clock.now()
        unsafe slot(fires, Int(i)).pointee += 1
    }

    /// From another CPU: cancels node `i` where it was armed.
    static let cancelRemotely: Ipi.Function = { i in
        if Timers.cancel(node(Int(i)), on: armedOn) { unsafe slot(won, Int(i)).pointee = 1 }
    }

    static func allocate(_ size: Int) -> UInt64 {
        guard let raw = unsafe heap.allocate(size: size, alignment: 16) else { panic("timer self-test: out of memory") }
        unsafe raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        return UInt64(UInt(bitPattern: raw))
    }

    static func free(_ block: UInt64) {
        unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(block))!)
    }

    /// 200 nodes on this CPU (its slots are 32) with mixed deadlines and
    /// slack; every seventh cancelled here, every eleventh from another
    /// CPU. A cancel that wins means the callback never runs; one that
    /// loses (on this CPU) means it already ran, once: which happens is
    /// timing (a loaded TCG host fires some first), so it isn't asserted.
    /// The rest fire once each, none early.
    static func run(others: Int) {
        let ms: UInt64 = 1_000_000
        nodes = allocate(count * MemoryLayout<TimerNode>.stride)
        firedAt = allocate(count * 8)
        fires = allocate(count * 8)
        won = allocate(count * 8)
        for i in 0..<count { node(i).pointee = TimerNode() }
        armedOn = Int(Cpu.current)
        let start = Clock.now()
        func deadline(_ i: Int) -> UInt64 { start + 2 * ms + UInt64((i * 37) % count) * 50_000 }
        func remote(_ i: Int) -> Bool { others > 0 && i % 11 == 0 && i % 7 != 0 }
        for i in 0..<count {
            Timers.arm(node(i), deadline: deadline(i), slack: UInt64(i % 5) * 200_000, record, UInt64(i))
        }
        for i in 0..<count {
            if i % 7 == 0 {
                let first = Timers.cancel(node(i), on: armedOn)
                guard !Timers.cancel(node(i), on: armedOn), first || (unsafe slot(fires, i).pointee) == 1 else {
                    panic("timer self-test: cancelling an owned node")
                }
                if first { unsafe slot(won, i).pointee = 1 }
            } else if remote(i) {
                Ipi.call(onCpu: armedOn == 0 ? 1 : 0, cancelRemotely, UInt64(i))
            }
        }
        // Everything not cancelled fires: wait for it (up to 5 s: a loaded
        // host can run the timer interrupt late, never early).
        while Clock.now() < start + 5_000 * ms {
            var pending = false
            for i in 0..<count where (unsafe slot(won, i).pointee) == 0 && (unsafe slot(fires, i).pointee) == 0 {
                pending = true
            }
            if !pending { break }
            arch_spin_pause()
        }
        while Clock.now() < start + 30 * ms { arch_spin_pause() }
        var wins = 0
        for i in 0..<count where (unsafe slot(won, i).pointee) == 1 { wins += 1 }
        guard wins > 0 else { panic("timer self-test: no cancel ever won") }  // all 29 losing isn't timing
        for i in 0..<count {
            let cancelled = (unsafe slot(won, i).pointee) == 1
            let fired = unsafe slot(fires, i).pointee
            guard cancelled ? fired == 0 : fired == 1 else { panic("timer self-test: an owned node fired wrongly") }
            guard cancelled || (unsafe slot(firedAt, i).pointee) >= deadline(i) else {
                panic("timer self-test: an owned node fired early")
            }
            guard Timers.pendingDeadline(node(i)) == nil else { panic("timer self-test: a node still queued") }
        }
        free(nodes)
        free(firedAt)
        free(fires)
        free(won)
    }
}

/// The clock never goes backwards; timers fire no earlier than their
/// deadline, overlapping windows coalesce into one interrupt, cancelled
/// timers don't fire, and every CPU's timer hardware works.
func timeSelfTest(others: Int, _ console: Uart) {
    var last = Clock.now()
    for _ in 0..<10_000 {
        let now = Clock.now()
        guard now >= last else { panic("clock self-test: went backwards") }
        last = now
    }

    let ms: UInt64 = 1_000_000
    let start = Clock.now()
    // A may fire anywhere in [2 ms, 12 ms], B exactly at 5 ms: one interrupt.
    // They are armed, and the third cancelled, with this CPU's interrupts
    // masked, so no host stall decides the result: a vCPU held up past
    // 20 ms (five parallel TCG boots on a Mac) let the third fire before
    // its cancel, and one held up past 12 ms between A and B would split
    // them. Masked, all three are pending together when interrupts return.
    let masked = arch_interrupts_save()
    guard Timers.arm(deadline: start + 2 * ms, slack: 10 * ms, TimerProbe.record, 0) != nil,
          Timers.arm(deadline: start + 5 * ms, TimerProbe.record, 1) != nil,
          let cancelled = Timers.arm(deadline: start + 20 * ms, TimerProbe.record, 2),
          Timers.cancel(cancelled)
    else { panic("timer self-test: arm/cancel") }
    arch_interrupts_restore(masked)

    while Clock.now() < start + 40 * ms {
        arch_spin_pause()
    }
    let a = TimerProbe.firedAt[0], b = TimerProbe.firedAt[1]
    guard a >= start + 2 * ms, b >= start + 5 * ms else { panic("timer self-test: early or missing") }
    guard TimerProbe.firedInInterrupt[0] == TimerProbe.firedInInterrupt[1] else {
        panic("timer self-test: overlapping windows did not coalesce")
    }
    guard TimerProbe.firedAt[2] == 0 else { panic("timer self-test: cancelled timer fired") }

    // Timers already due fire at once, many times over: arming one reads
    // the counter after computing the deadline, and a second read past it
    // once wrapped the APIC one-shot count (fired 68.7 s late).
    for round in 0..<200 {
        TimerProbe.firedAt[3] = 0
        let armedAt = Clock.now()
        guard Timers.arm(deadline: armedAt &- UInt64(round % 3), TimerProbe.record, 3) != nil else {
            panic("timer self-test: arm")
        }
        while TimerProbe.firedAt[3] == 0, Clock.now() < armedAt + 50 * ms {
            arch_spin_pause()
        }
        guard TimerProbe.firedAt[3] != 0 else { panic("timer self-test: a due timer didn't fire at once") }
    }

    // A deadline 146 years out arms the hardware no further than
    // `maxDistance` (KVM wrapped a far TSC deadline: Todhchai's futex waits
    // with one were ~2000x slower).
    let saved = arch_interrupts_save()
    let far = UInt64(Int64.max >> 1)
    guard let farTimer = Timers.arm(deadline: far, TimerProbe.record, 3) else { panic("timer self-test: arm") }
    let armedTarget = Timers.hardwareTarget
    Timers.cancel(farTimer)
    arch_interrupts_restore(saved)
    guard armedTarget <= Clock.now() + Timers.maxDistance else { panic("timer self-test: hardware armed too far out") }

    OwnedTimerProbe.run(others: others)

    Ipi.callOthers(TimerProbe.armOnThisCpu, 0)
    let deadline = Clock.now() + 1_000 * ms
    while TimerProbe.cpusFired.load(ordering: .relaxed) < others, Clock.now() < deadline {
        arch_spin_pause()
    }
    guard TimerProbe.cpusFired.load(ordering: .relaxed) == others else {
        panic("timer self-test: a CPU's timer never fired")
    }

    console.write("  time:   ")
    console.write(decimal: Clock.frequency / 1_000_000)
    console.write(" MHz counter (")
    console.write(Clock.source)
    console.write("); timers coalesce, exact one ")
    console.write(decimal: (b - (start + 5 * ms)) / 1000)
    console.write(" us late; ")
    console.write(decimal: UInt64(others))
    console.write(" other CPUs' timers fire")
    #if arch(x86_64)
    console.write(Timers.alwaysRunning ? "; ARAT\n" : "; no ARAT (APIC timer stops in deep C-states)\n")
    #elseif arch(riscv64)
    console.write("; armed through ")
    console.write(Timers.riscvTimerName)
    console.write("\n")
    #else
    console.write("\n")
    #endif
}

/// What each CPU reports about its exception stack.
private enum StackProbe {
    nonisolated(unsafe) static var field = InlineArray<64, UInt64>(repeating: 0)
    nonisolated(unsafe) static var raw = InlineArray<64, UInt64>(repeating: 0)
    nonisolated(unsafe) static var loaded = InlineArray<64, UInt64>(repeating: 0)

    static let report: Ipi.Function = { _ in recordThisCpu() }

    static func recordThisCpu() {
        let cpu = Int(Cpu.current)
        field[cpu] = CpuStacks.thisCpu
        // What the exception entry reads: offset 0 of the PerCpu record.
        raw[cpu] = unsafe UnsafePointer<UInt64>(bitPattern: UInt(arch_percpu()))!.pointee
        #if arch(x86_64)
        loaded[cpu] = arch_ist1_top()
        #else
        loaded[cpu] = raw[cpu]
        #endif
    }
}

/// Every CPU has its own exception stack, where the entry code (and on
/// amd64 the loaded TSS) will find it.
func cpuStacksSelfTest(_ console: Uart) {
    StackProbe.recordThisCpu()
    Ipi.callOthers(StackProbe.report, 0)
    for cpu in 0..<Smp.count {
        let top = StackProbe.field[cpu]
        guard top != 0, StackProbe.raw[cpu] == top, StackProbe.loaded[cpu] == top else {
            panic("cpu stacks: exception stack not where the entry code looks")
        }
        for other in 0..<cpu where StackProbe.field[other] == top {
            panic("cpu stacks: two CPUs share an exception stack")
        }
    }
    console.write("  stacks: every CPU has its own guarded ")
    #if arch(x86_64)
    console.write("IST1 stack in its own TSS\n")
    #else
    console.write("emergency stack\n")
    #endif
}

/// The PPTT walk against a hand-built table (QEMU's PPTTs have no cache
/// nodes): one package, two cores, each with a private L1 whose next level
/// is a shared L2. Both cores must land in the package, on their own core,
/// with the L2 as their last-level cache.
func ppttSelfTest() {
    var t = InlineArray<176, UInt8>(repeating: 0)
    let package = 36, l2 = 56, l1a = 80, core0 = 104, core1 = 128, l1b = 152
    // Processor nodes: type 0, flags @4, parent @8, ACPI ID @12, resources @16/@20.
    // Cache nodes: type 1, next level @8.
    pptt(&t, package, type: 0, length: 20); put32(&t, package + 4, 1)  // physical package
    pptt(&t, l2, type: 1, length: 24)
    pptt(&t, l1a, type: 1, length: 24); put32(&t, l1a + 8, UInt32(l2))
    pptt(&t, l1b, type: 1, length: 24); put32(&t, l1b + 8, UInt32(l2))
    for (core, uid, l1) in [(core0, UInt32(0), l1a), (core1, 1, l1b)] as InlineArray<2, (Int, UInt32, Int)> {
        pptt(&t, core, type: 0, length: 24)
        put32(&t, core + 4, 0b1010)  // ACPI ID valid, leaf
        put32(&t, core + 8, UInt32(package))
        put32(&t, core + 12, uid)
        put32(&t, core + 16, 1)
        put32(&t, core + 20, UInt32(l1))
    }

    for (uid, core) in [(UInt32(0), core0), (1, core1)] as InlineArray<2, (UInt32, Int)> {
        var topology = CpuTopology()
        topology.acpiUid = uid
        let placed = Pptt.place(&topology, in: t.span.bytes)
        guard placed, topology.package == UInt32(package), topology.core == UInt32(core),
              topology.lastLevelCache == UInt32(l2), !topology.isThread
        else { panic("pptt self-test: wrong placement") }
    }
}

private func pptt(_ t: inout InlineArray<176, UInt8>, _ at: Int, type: UInt8, length: UInt8) {
    t[at] = type
    t[at + 1] = length
}

private func put32(_ t: inout InlineArray<176, UInt8>, _ at: Int, _ value: UInt32) {
    for i in 0..<4 { t[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
}

/// The SBSA watchdog: GTDT parsing on a hand-built table, and the register
/// programming on two RAM pages standing in for its frames (QEMU's virt
/// machine has no watchdog).
func watchdogSelfTest() {
    var t = InlineArray<124, UInt8>(repeating: 0)
    put32(&t, 88, 1)                  // platform timer count
    put32(&t, 92, 96)                 // platform timer offset
    t[96] = 1                         // SBSA generic watchdog
    t[97] = 28                        // length
    put32(&t, 100, 0x2A44_0000)       // refresh frame
    put32(&t, 108, 0x2A45_0000)       // control frame
    put32(&t, 116, 48)                // GSIV
    guard SbsaWatchdog.find(in: t.span.bytes)
            == SbsaWatchdog.Description(refreshFrame: 0x2A44_0000, controlFrame: 0x2A45_0000, interrupt: 48)
    else { panic("watchdog self-test: GTDT parse") }

    for method in [.refreshFrame, .offsetRegister] as InlineArray<2, SbsaWatchdog.RefreshMethod> {
        let control: UInt64, refresh: UInt64
        do throws(VmError) {
            control = try kernelAspace.allocate(pages: 1)
            refresh = try kernelAspace.allocate(pages: 1)
        } catch {
            panic("watchdog self-test: no memory")
        }
        let wcs = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(control))!
        let worLow = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(control + 0x8))!
        let worHigh = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(control + 0xC))!
        let wrr = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(refresh))!
        unsafe wrr.pointee = 0xFFFF_FFFF

        var watchdog = SbsaWatchdog(control: control, refresh: refresh, method: method)
        watchdog.enable(timeoutTicks: 0x3_0000_0002)  // offset = half
        guard unsafe wcs.pointee == 1, unsafe worLow.pointee == 0x8000_0001, unsafe worHigh.pointee == 1 else {
            panic("watchdog self-test: enable")
        }
        unsafe worLow.pointee = 0
        watchdog.kick()
        switch method {
        case .refreshFrame:
            guard unsafe wrr.pointee == 0, unsafe worLow.pointee == 0 else { panic("watchdog self-test: refresh frame") }
        case .offsetRegister:
            guard unsafe wrr.pointee == 0xFFFF_FFFF, unsafe worLow.pointee == 0x8000_0001 else {
                panic("watchdog self-test: refresh by offset")
            }
        }
        watchdog.disable()
        guard unsafe wcs.pointee == 0 else { panic("watchdog self-test: disable") }
        try? kernelAspace.free(control)
        try? kernelAspace.free(refresh)
    }
    #if arch(riscv64)
    k1WatchdogSelfTest()
    #endif
}

#if arch(riscv64)
/// The K1's watchdog programmed on RAM stand-ins: its registers' page and
/// the MPMU's two.
private func k1WatchdogSelfTest() {
    let base: UInt64, mpmu: UInt64
    do throws(VmError) {
        base = try kernelAspace.allocate(pages: 1)
        mpmu = try kernelAspace.allocate(pages: 2)
    } catch {
        panic("K1 watchdog self-test: no memory")
    }
    func word(_ address: UInt64) -> UnsafeMutablePointer<UInt32> {
        unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address))!
    }
    let wfar = unsafe word(base + 0xB0), wsar = unsafe word(base + 0xB4), wmer = unsafe word(base + 0xB8)
    let wmr = unsafe word(base + 0xBC), wsr = unsafe word(base + 0xC0), wcr = unsafe word(base + 0xC8)
    let wdtpcr = unsafe word(mpmu + 0x200), aprr = unsafe word(mpmu + 0x1020), arsr = unsafe word(mpmu + 0x1028)
    let watchdog = K1Watchdog(base: base, mpmu: mpmu)

    // Firmware's state: the clock gated and held in reset, and a match
    // left by a reboot through it.
    unsafe wdtpcr.pointee = 0x4
    unsafe wsr.pointee = 1
    unsafe arsr.pointee = 0x1AB
    unsafe aprr.pointee = 0x1
    guard watchdog.start(timeoutSeconds: 30) == .reboot else { panic("K1 watchdog self-test: a reboot's cause") }
    guard unsafe wdtpcr.pointee == 0x3, unsafe arsr.pointee == 0xAB, unsafe aprr.pointee == 0x11,
          unsafe wmr.pointee == 30 * 256, unsafe wmer.pointee == 3, unsafe wcr.pointee == 1, unsafe wsr.pointee == 0,
          unsafe wfar.pointee == 0xBABA, unsafe wsar.pointee == 0xEB10
    else { panic("K1 watchdog self-test: start") }
    unsafe wcr.pointee = 0
    watchdog.kick()
    guard unsafe wcr.pointee == 1 else { panic("K1 watchdog self-test: kick") }
    unsafe wsr.pointee = 1  // a match with no reason left: a hang
    guard watchdog.start(timeoutSeconds: 1000) == .expired, unsafe wmr.pointee == 255 * 256 else {
        panic("K1 watchdog self-test: a hang's cause")
    }
    guard watchdog.start(timeoutSeconds: 30) == .other else { panic("K1 watchdog self-test: no cause") }
    unsafe arsr.pointee = 0x10C  // a reboot's reason, WSR cleared (the RV2's U-Boot clears it)
    guard watchdog.start(timeoutSeconds: 30) == .reboot, unsafe arsr.pointee == 0xC else {
        panic("K1 watchdog self-test: a reboot's cause without WSR")
    }
    watchdog.stop()
    guard unsafe wmer.pointee == 0 else { panic("K1 watchdog self-test: stop") }
    try? kernelAspace.free(base)
    try? kernelAspace.free(mpmu)
}
#endif

private func put32(_ t: inout InlineArray<124, UInt8>, _ at: Int, _ value: UInt32) {
    for i in 0..<4 { t[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
}

#if arch(arm64)
/// The SError classifier on synthetic syndromes (QEMU can't inject them).
func sErrorSelfTest() {
    let serror: UInt64 = 0x2F << 26 | 1 << 25 | 0x11  // EC, IL, DFSC = asynchronous SError
    let cases = [
        (serror | 0b110 << 10, SErrorPolicy.Kind.corrected),
        (serror | 0b011 << 10, .recoverable),
        (serror | 0b010 << 10, .restartable),
        (serror | 0b001 << 10, .unrecoverable),
        (serror | 0b000 << 10, .uncontainable),
        (serror | 1 << 24, .unclassified),           // implementation-defined syndrome
        (0x25 << 26 | 1 << 25, .unclassified),       // a data abort, not an SError
    ] as InlineArray<7, (UInt64, SErrorPolicy.Kind)>
    for i in 0..<cases.count where SErrorPolicy.classify(esr: cases[i].0) != cases[i].1 {
        panic("serror self-test: misclassified")
    }
}
#endif
