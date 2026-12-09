import CHandoff
import CKernel
import Elf
import Fmt
import PageTables
import Synchronization

/// Warm boot (D101): the loader's work, done by the running kernel from
/// a kernel ELF and a bootfs held in VMOs, then its jump. The firmware is
/// long gone, so what the loader learned from it comes from the boot
/// handoff the kernel kept (`bootHandoff`) and the memory map, command
/// line and devicetree saved here at boot, whose pages the PMM never
/// sees as free.
///
/// Everything that can fail fails first, with nothing stopped: the ELF
/// is checked, then copied, loaded and relocated at a new KASLR base (never
/// where this kernel runs), the bootfs copied, and the boot page tables
/// and the handoff built, each in a physically contiguous run of its own.
/// The new memory map is the saved one with the loader's and this kernel's
/// ranges (KERNEL, HANDOFF, BOOTFS) free again and the new runs typed so.
/// Then the debuglog drains as for a reboot, the other CPUs stop, the
/// IOMMUs go off, and `arch_warmboot_enter` loads the new tables and
/// enters the new kernel as the loader would. The tables map that
/// function's page at its address here too, so the jump survives the
/// switch.
///
/// amd64 and arm64. On arm64 the other CPUs go off through PSCI (their
/// stop IPI ended first: a GICv3 SGI left active stays active), the ITS and
/// the redistributors' LPIs and the SMMUv3s go off, what the new kernel
/// reads is cleaned to PoC, and the boot tables are built without guarded
/// pages; the trampoline runs at its physical address to turn the MMU off,
/// as the loader does. On rv64 the other harts stop through SBI HSM's
/// hart_stop, each after a fence.i (the new kernel's text was written as
/// data, and a hart the next kernel starts keeps its instruction cache);
/// the caches are coherent with the page walk and with each other, and the
/// trampoline writes satp, as the loader does, from the page the new
/// tables map where it is.
enum WarmBoot {
    /// The firmware's memory map, the boot command line, then the
    /// devicetree (D154), in pages taken at boot (physical; 0: none kept).
    nonisolated(unsafe) static var saved: UInt64 = 0
    nonisolated(unsafe) static var savedRanges = 0
    nonisolated(unsafe) static var savedCmdline = 0
    nonisolated(unsafe) static var savedDevicetree = 0

    static var page: UInt64 { KernelLayout.pageSize }
    static func pages(_ bytes: UInt64) -> UInt64 { (bytes + page - 1) / page }
    static let rangeSize = MemoryLayout<croi_mem_range_t>.size

    /// Keeps the memory map, the command line and the devicetree (boot,
    /// before the PMM reclaims the handoff's pages).
    static func capture(_ handoff: croi_handoff_t, _ allocator: inout BootAllocator) {
        let count = allocator.rangeCount
        let command = Int(handoff.cmdline_size)
        let tree = handoff.devicetree != 0 ? Int(handoff.devicetree_size) : 0
        let bytes = UInt64(count * rangeSize + command + tree)
        guard bytes > 0, let phys = allocator.allocate(pages: pages(bytes)) else { return }
        let base = unsafe UnsafeMutableRawPointer(bitPattern: allocator.tableAddress(phys))!
        for i in 0..<count {
            unsafe base.storeBytes(of: allocator.range(i), toByteOffset: i * rangeSize, as: croi_mem_range_t.self)
        }
        if command > 0, handoff.cmdline != 0 {
            let from = unsafe UnsafeRawPointer(bitPattern: allocator.tableAddress(handoff.cmdline))!
            unsafe (base + count * rangeSize).copyMemory(from: from, byteCount: command)
        }
        if tree > 0 {
            let from = unsafe UnsafeRawPointer(bitPattern: allocator.tableAddress(handoff.devicetree))!
            unsafe (base + count * rangeSize + command).copyMemory(from: from, byteCount: tree)
        }
        saved = phys
        savedRanges = count
        savedCmdline = command
        savedDevicetree = tree
    }

    static func physmap(_ phys: UInt64) -> UnsafeMutableRawPointer {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(phys)))!
    }

    /// `bytes` of `vmo` from its start into the run at `phys` (absent
    /// pages as zeros).
    static func copy(_ vmo: VmoPointer, _ bytes: UInt64, to phys: UInt64) {
        var offset: UInt64 = 0
        while offset < bytes {
            let n = Int(min(page, bytes - offset))
            let to = unsafe physmap(phys + offset)
            vmo.withContent(at: offset) { (source: UInt64?) in
                if let source {
                    unsafe to.copyMemory(from: physmap(source), byteCount: n)
                } else {
                    unsafe to.initializeMemory(as: UInt8.self, repeating: 0, count: n)
                }
            }
            offset += page
        }
    }

    /// Table pages for the boot page tables, from the handoff's run.
    struct Pool: PageTableMemory {
        var next: UInt64
        let end: UInt64

        mutating func allocateTable() -> UInt64? {
            guard next < end else { return nil }
            defer { next += WarmBoot.page }
            unsafe WarmBoot.physmap(next).initializeMemory(as: UInt8.self, repeating: 0, count: Int(WarmBoot.page))
            return next
        }

        func tableAddress(_ phys: UInt64) -> UInt { UInt(KernelLayout.physmap(phys)) }
    }

    /// Whether `type` is RAM the boot tables identity-map (the loader's
    /// MemoryMap.isRam, in croi's types).
    static func isRam(_ type: UInt32) -> Bool {
        switch type {
        case CROI_MEM_FREE, CROI_MEM_ACPI_RECLAIM, CROI_MEM_ACPI_NVS, CROI_MEM_FIRMWARE_RUNTIME, CROI_MEM_PERSISTENT,
             CROI_MEM_KERNEL, CROI_MEM_HANDOFF, CROI_MEM_BOOTFS, CROI_MEM_CRASHLOG, CROI_MEM_KERNEL_FILE:
            return true
        default:
            return false
        }
    }

    /// A new KASLR base for an image of `size` bytes, in no 2 MiB of this
    /// kernel's own (whose trampoline page the new tables map too).
    static func base(size: UInt64, randomized: Bool, link: UInt64) throws(Status) -> UInt64 {
        let align = CROI_KASLR_ALIGN
        let old = bootHandoff.kernel_virt & ~(align - 1)
        let oldEnd = (bootHandoff.kernel_virt + bootHandoff.kernel_size + align - 1) & ~(align - 1)
        func clear(_ base: UInt64) -> Bool { base + ((size + align - 1) & ~(align - 1)) <= old || base >= oldEnd }
        guard randomized else {
            guard clear(link) else { throw .notSupported }  // croi.kaslr=off, and this kernel is at the link address
            return link
        }
        let slots = (CROI_KASLR_SIZE - ((size + align - 1) & ~(align - 1))) / align + 1
        var slot = Random.word() % slots
        for _ in 0..<slots {
            let base = CROI_KASLR_BASE + slot * align
            if clear(base) { return base }
            slot = (slot + 1) % slots
        }
        throw .noMemory
    }

    /// Whether `text` holds the word `word` (bytes, space separated).
    static func has(_ text: UnsafeRawBufferPointer, _ word: StaticString) -> Bool {
        let w = unsafe UnsafeRawBufferPointer(start: word.utf8Start, count: word.utf8CodeUnitCount)
        var i = 0
        while i < text.count {
            var j = i
            while j < text.count, unsafe text[j] != 0x20, unsafe text[j] != 0 { j += 1 }
            if j - i == w.count, (0..<w.count).allSatisfy({ unsafe text[i + $0] == w[$0] }) { return true }
            i = j + 1
        }
        return false
    }

    /// The new memory map at `out` (room for `capacity`): the saved one,
    /// the loader's and this kernel's ranges free again, the new runs
    /// overlaid, sorted, adjacent same-type ranges merged. Its count.
    static func memoryMap(into out: UnsafeMutablePointer<croi_mem_range_t>, capacity: Int,
                          overlays: InlineArray<3, croi_mem_range_t>) -> Int {
        var count = 0
        func add(_ base: UInt64, _ size: UInt64, _ type: UInt32) {
            guard size > 0, count < capacity else { return }
            unsafe out[count] = croi_mem_range_t(base: base, size: size, type: type, reserved: 0)
            count += 1
        }
        let from = unsafe physmap(saved).assumingMemoryBound(to: croi_mem_range_t.self)
        for i in 0..<savedRanges {
            let r = unsafe from[i]
            let type = r.type == CROI_MEM_KERNEL || r.type == CROI_MEM_HANDOFF || r.type == CROI_MEM_BOOTFS
                ? CROI_MEM_FREE : r.type
            // What of it no overlay covers (they lie in free RAM).
            var at = r.base
            let end = r.base + r.size
            while at < end {
                var next = end
                var skip: UInt64 = 0
                for o in 0..<overlays.count where overlays[o].size > 0 {
                    let ob = overlays[o].base, oe = ob + overlays[o].size
                    if ob <= at && at < oe { skip = max(skip, oe) }
                    if ob > at && ob < next { next = ob }
                }
                if skip > 0 {
                    at = min(skip, end)
                    continue
                }
                add(at, next - at, type)
                at = next
            }
        }
        for o in 0..<overlays.count { add(overlays[o].base, overlays[o].size, overlays[o].type) }
        // Sorted by base (insertion: a few hundred at most), then merged.
        for i in 1..<max(count, 1) {
            let item = unsafe out[i]
            var j = i - 1
            while j >= 0, unsafe out[j].base > item.base {
                unsafe out[j + 1] = out[j]
                j -= 1
            }
            unsafe out[j + 1] = item
        }
        var merged = 0
        for i in 0..<count {
            let r = unsafe out[i]
            if merged > 0, unsafe out[merged - 1].type == r.type, unsafe out[merged - 1].base + out[merged - 1].size == r.base {
                unsafe out[merged - 1].size += r.size
            } else {
                unsafe out[merged] = r
                merged += 1
            }
        }
        return merged
    }

    /// What `prepare` builds: the new kernel's tables, entry and handoff,
    /// and the runs they live in.
    struct Prepared {
        var rootLow: UInt64 = 0
        var rootHigh: UInt64 = 0
        var entry: UInt64 = 0
        var handoffRun: UInt64 = 0
        var handoffBytes: UInt64 = 0
        var image: UInt64 = 0
        var imageBytes: UInt64 = 0
        var base: UInt64 = 0
    }

    /// The warm boot after a panic (D191), built ahead of it by `arm`: its
    /// `rootLow` is 0 until there is one.
    nonisolated(unsafe) private static var armed = Prepared()
    /// Set once by the first panic to try it: a second panic, or one in
    /// the warm-boot path itself, goes to the reset instead of round again.
    private static let entering = Atomic<UInt32>(0)

    /// The warm boot itself: returns only by throwing, with nothing
    /// stopped.
    static func boot(kernel: VmoPointer, bootfs: VmoPointer, cmdline: VmoPointer?, started: UInt64) throws(Status) -> Never {
        guard saved != 0 else { throw .notSupported }
        let kernelBytes = ContentSize.of(kernel), bootfsBytes = ContentSize.of(bootfs)
        let commandBytes = cmdline.map { ContentSize.of($0) } ?? 0
        guard kernelBytes > 0, kernelBytes <= 64 << 20, bootfsBytes > 0, commandBytes <= 4096 else { throw .invalidArgs }

        // The ELF, in a run of its own to parse and load from.
        guard let file = pmm.allocateContiguous(pages(kernelBytes)) else { throw .noMemory }
        copy(kernel, kernelBytes, to: file)

        // The command line: the one given, else this boot's.
        let commandRun = commandBytes > 0 ? commandBytes : UInt64(savedCmdline)
        let commandFrom = saved + UInt64(savedRanges * rangeSize)
        var commandText = InlineArray<4096, UInt8>(repeating: 0)
        if commandBytes > 0, let cmdline {
            guard let scratch = pmm.allocatePage() else { throw .noMemory }
            copy(cmdline, commandBytes, to: scratch)
            for i in 0..<Int(commandBytes) { commandText[i] = unsafe physmap(scratch).load(fromByteOffset: i, as: UInt8.self) }
            pmm.free(scratch)
        } else {
            for i in 0..<savedCmdline { commandText[i] = unsafe physmap(commandFrom).load(fromByteOffset: i, as: UInt8.self) }
        }

        let p = try prepare(file: file, kernelBytes: kernelBytes, bootfs: bootfs, bootfsRun: 0, bootfsBytes: bootfsBytes,
                            commandText: commandText, commandRun: commandRun)

        // From the boot CPU, as firmware boots: the new kernel takes the
        // CPU it starts on for its boot CPU and starts the others, which
        // must not include firmware's boot CPU (its APIC's BSP bit, CPU 0's
        // record). This thread moves there first.
        Scheduler.moveToBootCpu()
        guard Cpu.current == 0 else { throw .badState }

        // No way back from here: the other CPUs stop (arm64: off, for the
        // next kernel's CPU_ON), and what writes memory goes off.
        let (draining, drained, stopped) = Power.leave(offline: true)
        quiesce(p)
        if let console = panicConsole {
            console.write("croi kernel: warm boot, ")
            console.write(decimal: UInt64(stopped))
            console.write(" other CPUs stopped, into a new kernel at ")
            console.write(hex: p.base)
            console.write("\n")
            Budgets.report(console, "power.warmboot_kernel", (draining - started) + (Clock.now() - drained))
            console.drain(patience: 100_000_000)
        }
        jump(p)
    }

    /// What goes off before the jump: the interrupt controllers' and
    /// IOMMUs' state, and the caches' last writes of what the new kernel
    /// reads with the MMU off. Interrupts masked, the other CPUs stopped.
    private static func quiesce(_ p: Prepared) {
        #if arch(x86_64)
        LocalApic.quiesceThisCpu()
        Vtd.turnOff()
        Amdvi.turnOff()
        #elseif arch(arm64)
        arch_timer_disarm()  // its output low (the other CPUs' too, as they stop: Ipi)
        Its.turnOff()
        SmmuV3.turnOff()
        // What the new kernel reads with the MMU off, at PoC.
        arch_clean_dcache(KernelLayout.physmap(p.image), p.imageBytes)
        arch_clean_dcache(KernelLayout.physmap(p.handoffRun), p.handoffBytes)
        #endif
    }

    private static func jump(_ p: Prepared) -> Never {
        let trampoline = arch_warmboot_address()
        arch_warmboot_enter(p.rootLow, p.rootHigh, p.entry, p.handoffRun,
                            bootHandoff.kernel_phys + (trampoline - bootHandoff.kernel_virt))
    }

    /// Builds the new kernel: the ELF at `file` (kernelBytes of it) loaded
    /// and relocated at a new KASLR base, a handoff with the saved memory
    /// map (this kernel's, the loader's and the old bootfs's ranges freed,
    /// the new runs and the bootfs at `bootfsRun` overlaid), the command
    /// line, and boot page tables. Nothing stopped; throws before it
    /// changes anything but the pages it takes.
    private static func prepare(file: UInt64, kernelBytes: UInt64, bootfs: VmoPointer?, bootfsRun inPlace: UInt64, bootfsBytes: UInt64,
                                commandText: InlineArray<4096, UInt8>, commandRun: UInt64) throws(Status) -> Prepared {
        let fileSpan = unsafe RawSpan(_unsafeStart: physmap(file), byteCount: Int(kernelBytes))
        let elf: ElfImage
        do throws(ElfImage.Error) { elf = try ElfImage(parsing: fileSpan) } catch { throw .invalidArgs }
        guard elf.kind == .pie, elf.size % page == 0 else { throw .invalidArgs }
        let commandFrom = saved + UInt64(savedRanges * rangeSize)
        let kaslrOff = commandText.span.withUnsafeBytes { unsafe has(UnsafeRawBufferPointer(rebasing: $0[0..<Int(commandRun)]), "croi.kaslr=off") }

        // The image, at its new base.
        let base = try base(size: elf.size, randomized: !kaslrOff, link: elf.base)
        guard let image = pmm.allocateContiguous(elf.size / page) else { throw .noMemory }
        var imageSpan = unsafe MutableRawSpan(_unsafeStart: physmap(image), byteCount: Int(elf.size))
        do throws(ElfImage.Error) { try elf.load(from: fileSpan, into: &imageSpan, runningAt: base) } catch { throw .invalidArgs }
        let entry = base + (elf.entry - elf.base)

        // The bootfs: copied from its VMO into a run of its own, or (after a
        // panic) the pages it is in already.
        var bootfsRun = inPlace
        if let bootfs {
            guard let run = pmm.allocateContiguous(pages(bootfsBytes)) else { throw .noMemory }
            copy(bootfs, bootfsBytes, to: run)
            bootfsRun = run
        }

        // The handoff run: the block, its ranges, the command line, then
        // the table pages.
        let rangeCapacity = savedRanges + 8
        let rangesOffset = UInt64(MemoryLayout<croi_handoff_t>.size)
        let commandOffset = rangesOffset + UInt64(rangeCapacity * rangeSize)
        let treeOffset = (commandOffset + commandRun + 7) & ~7
        let dataPages = pages(treeOffset + UInt64(savedDevicetree))
        let tablePages: UInt64 = 256
        guard let handoffRun = pmm.allocateContiguous(dataPages + tablePages) else { throw .noMemory }
        unsafe physmap(handoffRun).initializeMemory(as: UInt8.self, repeating: 0, count: Int(dataPages * page))
        commandText.span.withUnsafeBytes { unsafe (physmap(handoffRun) + Int(commandOffset)).copyMemory(from: $0.baseAddress!, byteCount: Int(commandRun)) }
        unsafe (physmap(handoffRun) + Int(treeOffset)).copyMemory(from: physmap(commandFrom + UInt64(savedCmdline)),
                                                                  byteCount: savedDevicetree)

        // The memory map.
        var overlays = InlineArray<3, croi_mem_range_t>(repeating: croi_mem_range_t())
        overlays[0] = croi_mem_range_t(base: image, size: elf.size, type: CROI_MEM_KERNEL, reserved: 0)
        overlays[1] = croi_mem_range_t(base: bootfsRun, size: pages(bootfsBytes) * page, type: CROI_MEM_BOOTFS, reserved: 0)
        overlays[2] = croi_mem_range_t(base: handoffRun, size: (dataPages + tablePages) * page, type: CROI_MEM_HANDOFF,
                                       reserved: 0)
        let ranges = unsafe (physmap(handoffRun) + Int(rangesOffset)).assumingMemoryBound(to: croi_mem_range_t.self)
        let rangeCount = unsafe memoryMap(into: ranges, capacity: rangeCapacity, overlays: overlays)

        // The boot page tables: all RAM identity mapped, the image W^X at
        // its base, the UART, and this kernel's trampoline where it is.
        // As the loader builds them: no guarded (BTI) pages, which this
        // kernel's own mappings get (the new kernel's _start has no landing
        // pad, and turns BTI on itself).
        #if arch(arm64)
        let branchTargets = PageTableFormat.branchTargets
        PageTableFormat.branchTargets = false
        defer { PageTableFormat.branchTargets = branchTargets }
        #endif
        var tables: PageTableBuilder<Pool>
        do throws(MapError) {
            tables = try PageTableBuilder(memory: Pool(next: handoffRun + dataPages * page,
                                                       end: handoffRun + (dataPages + tablePages) * page))
            var runStart: UInt64 = 0, runEnd: UInt64 = 0
            for i in 0..<rangeCount {
                let r = unsafe ranges[i]
                guard isRam(r.type), r.base < PageTableFormat.identityLimit else { continue }
                let end = min(r.base + r.size, PageTableFormat.identityLimit)
                if r.base == runEnd {
                    runEnd = end
                    continue
                }
                if runEnd > runStart {
                    try tables.map(virt: runStart, phys: runStart, size: runEnd - runStart,
                                   MapAttributes(writable: true, executable: true))
                }
                runStart = r.base
                runEnd = end
            }
            if runEnd > runStart {
                try tables.map(virt: runStart, phys: runStart, size: runEnd - runStart, MapAttributes(writable: true, executable: true))
            }
            for i in 0..<elf.segmentCount {
                let s = elf.segments[i]
                try tables.map(virt: base + (s.vaddr - elf.base), phys: image + (s.vaddr - elf.base),
                               size: (s.memsz + page - 1) & ~(page - 1),
                               MapAttributes(writable: s.writable, executable: s.executable, global: true))
            }
            let uart = bootHandoff.uart
            if uart.kind == CROI_UART_NS16550_MMIO || uart.kind == CROI_UART_PL011 {
                let at = uart.base & ~(page - 1)
                try tables.map(virt: at, phys: at, size: page, MapAttributes(writable: true, cache: .device))
            }
            let trampoline = arch_warmboot_address()
            try tables.map(virt: trampoline, phys: bootHandoff.kernel_phys + (trampoline - bootHandoff.kernel_virt), size: page,
                           MapAttributes(executable: true))
        } catch {
            throw .noMemory
        }

        // The handoff: the boot's, with the new image, bootfs, map,
        // command line and entropy.
        var handoff = bootHandoff
        handoff.kernel_phys = image
        handoff.kernel_virt = base
        handoff.kernel_size = elf.size
        handoff.memory_map = handoffRun + rangesOffset
        handoff.memory_map_count = UInt64(rangeCount)
        handoff.bootfs = bootfsRun
        handoff.bootfs_size = bootfsBytes
        handoff.cmdline = commandRun > 0 ? handoffRun + commandOffset : 0
        handoff.cmdline_size = commandRun
        handoff.devicetree = savedDevicetree > 0 ? handoffRun + treeOffset : 0
        handoff.devicetree_size = UInt64(savedDevicetree)
        handoff.entropy = (Random.word(), Random.word(), Random.word(), Random.word())
        handoff.entropy_size = 32
        handoff.loader_counter = 0  // no firmware ran
        unsafe physmap(handoffRun).storeBytes(of: handoff, as: croi_handoff_t.self)
        return Prepared(rootLow: tables.rootLow, rootHigh: tables.rootHigh, entry: entry, handoffRun: handoffRun,
                        handoffBytes: (dataPages + tablePages) * page, image: image, imageBytes: elf.size, base: base)
    }

    // MARK: After a panic (D191)

    /// Whether this boot may warm boot after a panic: asked for on the
    /// command line (`croi.panic=warmboot`), a kernel file to boot from, a
    /// warm boot the architecture does, and no panic record still waiting
    /// to be published (a panic that comes before crashd has it is a reset's,
    /// so a panic that repeats can't loop). The command line's word is the
    /// opt-in: reset stays the default.
    static var wanted: Bool {
        #if arch(riscv64)
        return false
        #else
        return saved != 0 && bootHandoff.kernel_file != 0 && BootOptions.has("croi.panic=warmboot")
        #endif
    }

    /// Builds the next kernel now, while memory and locks are ordinary, so
    /// that the panic has only to stop the machine and jump: a copy of this
    /// kernel's ELF loaded at a new base, the handoff and the tables, and
    /// this boot's bootfs where it already is. Called when user space has
    /// started, and again whenever the crash-log region is cleared. A
    /// refusal leaves it unarmed, which is a reset after a panic.
    static func arm() {
        guard wanted, armed.rootLow == 0, PanicRecord.previousBytes == 0 else { return }
        let from = bootHandoff.kernel_file
        let bytes = bootHandoff.kernel_file_size
        let commandFrom = saved + UInt64(savedRanges * rangeSize)
        var commandText = InlineArray<4096, UInt8>(repeating: 0)
        for i in 0..<min(savedCmdline, 4096) { commandText[i] = unsafe physmap(commandFrom).load(fromByteOffset: i, as: UInt8.self) }
        do throws(Status) {
            armed = try prepare(file: from, kernelBytes: bytes, bootfs: nil, bootfsRun: bootHandoff.bootfs, bootfsBytes: bootHandoff.bootfs_size,
                                commandText: commandText, commandRun: UInt64(min(savedCmdline, 4096)))
        } catch {
            panicConsole?.write("croi kernel: panic warm boot not armed\n")
            return
        }
        panicConsole?.write("croi kernel: panic warm boot armed (kernel at ")
        panicConsole?.write(hex: armed.base)
        panicConsole?.write(")\n")
    }

    /// The panic's way into the next kernel; returns, to let the panic
    /// reset, when it can't be done: not armed, a second panic, a CPU that
    /// won't stop (a warm boot over a running CPU corrupts the next
    /// kernel), or amd64's other-than-boot CPU (the new kernel's boot CPU
    /// must be the firmware's). The registers and the record are written
    /// already.
    static func enterAfterPanic() {
        guard armed.rootLow != 0, entering.exchange(1, ordering: .acquiringAndReleasing) == 0 else { return }
        let console = panicConsole
        #if arch(x86_64)
        guard Cpu.current == 0 else {
            console?.write("croi kernel: panic on a CPU that isn't the boot CPU: resetting\n")
            return
        }
        #endif
        _ = arch_interrupts_save()  // masked from here on
        let targets = Ipi.otherReadyCpus
        let stopped = Ipi.stopOthers(patience: 100_000_000, offline: true)
        guard stopped >= targets else {
            console?.write("croi kernel: a CPU didn't stop: resetting\n")
            return
        }
        // What user space registered ahead (D196): the devices' stopping writes,
        // which the next kernel's start can't survive otherwise on some boards.
        PanicQuiesce.replay()
        console?.write("croi kernel: panic: warm boot into the next kernel at ")
        console?.write(hex: armed.base)
        console?.write("\n")
        quiesce(armed)
        jump(armed)
    }
}
