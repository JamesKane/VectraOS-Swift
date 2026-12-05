# Boot and early kernel

Loader, handoff, the kernel's first steps, ACPI discovery and boot budgets. Part of croi's design notes (index in CLAUDE.md).

## Loader

Loader (`boot/Loader/Main.swift`): read `\croi\kernel.elf` from the boot
volume -> load + relocate it at its link address -> optional
`\croi\bootfs.img` (own memory type, CROI_MEM_BOOTFS) and `\croi\cmdline`
(copied into the handoff pages) -> GOP framebuffer (linear only) -> RSDP
and SMBIOS (3.x, else 2.x) from the UEFI config table, early UART from
ACPI SPCR (COM1 fallback on amd64) -> boot page tables (all RAM identity
mapped RWX, UART as device, kernel segments W^X at the KASLR base; Sv39
on rv64, TTBR0/TTBR1 on arm64) ->
ExitBootServices -> memory map converted into the handoff, framebuffer
range overlaid as CROI_MEM_FRAMEBUFFER (holes in it filled: q35's is a
PCI BAR no firmware range covers) -> handoff v6 (EFI_RNG_PROTOCOL entropy since v5; since v6
the counter as the loader started, so the kernel reports firmware's time
and the loader's, boot.firmware and boot.loader; 0 from a warm boot;
since v7 the devicetree the loader made the ACPI tables from, copied
into the handoff pages for the boot data, D154) ->
`croi_arch_enter_kernel` (boot/arch/<arch>/enter.S). Loader allocations
use OS-defined memory types 0x80000001 (kernel) / 0x80000002 (handoff and
page tables) / 0x80000003 (bootfs) so they show up as CROI_MEM_KERNEL /
CROI_MEM_HANDOFF / CROI_MEM_BOOTFS. Nothing may call firmware after
ExitBootServices, including deinits: `BootVolume` (whose deinit closes the
volume) is consumed explicitly, because `bootKernel` never returns and
Swift may otherwise run the deinit at the very end.

## Boot entry (D187)

`BootEntryRequest.run` (`boot/Loader/BootEntryRequest.swift`) is called in
`bootKernel` right after the volume opens, before `\croi\cmdline` and the
kernel are read, so a request is acted on even if the rest of the boot
fails. No `\croi\bootentry`: nothing happens, nothing is printed (the
board's ordinary boot is as it was). With one, `lib/bootentry` parses it
(`place=first`, `place=last`, `list`; a second line, an unknown word or
over 256 bytes is malformed: reported, removed, nothing changed) and the
loader, before ExitBootServices:

- takes its own file's path from its loaded image: the device path of
  `DeviceHandle` plus `FilePath`, or `FilePath` alone when its first node
  isn't a file path node (edk2's BDS passes a whole path when it starts
  an image from a boot option or the removable fallback; the join is for
  firmware that doesn't). A device path's pointer has no length, so both
  are read through a 2 KiB window and the library stops at the end node;
- makes the `EFI_LOAD_OPTION` (active, `VectraOS`, that list, no optional
  data);
- reads `BootOrder` (absent: empty; odd, or over 128 numbers: refused,
  nothing written), finds the entry for that list in `BootOrder`, then in
  the numbers from `Boot0000` to the first `EFI_NOT_FOUND` (that number
  is the free one), and writes `Boot####` if it is new or its bytes
  differ;
- puts the number first or last in `BootOrder` (`BootOrder.place`: the
  rest keep their order) and writes it back only if the order changed;
- prints `boot entry: Boot0008 added, first` (or `reused, last`), then
  `boot entry: BootOrder 0008 0000 0001`;
- removes the request through `EFI_FILE_PROTOCOL.Delete` and opens it
  again to see that it is gone: `boot entry: request removed`.

`list` prints `BootOrder` and each entry (`Boot0008 active "VectraOS"
\EFI\BOOT\BOOTAA64.EFI`) and removes the request. A failed variable call
prints `boot entry: <call> failed: EFI status ...` and `request kept`,
and the loader goes on to boot.

Everything is in one 8 KiB pool block, freed at the end; there is no
`withTemporaryAllocation` and no Array, so `--why-live=swift_slowAlloc`
finds nothing. The variable and file-delete calls are `croi_efi_*` shims
in `efi.h` like the other firmware calls.

Tests: `BootEntryTests` (host: the request, device paths, the option's
layout and reading, `BootOrder`'s edits, names) and `boot-entry`
(`boot/tests/boot-entry.sh`, every arch): six boots of one writable
firmware variable store, the ESP only the loader and a request each boot.
The firmware's own entries (edk2's BDS makes `UiApp`, `UEFI Misc Device`,
the PXE and HTTP boots and the Shell before it runs the loader) are the
"other systems": the test needs them, and shows they stay in order and
the entry isn't made twice, across a `first`, a `list`, a `last`, a
`list`, a malformed request and a `first`. Found while writing it:
QEMU's `fat:rw:` drive keeps no deletion (the host directory's file is
back at the next boot), so the test rewrites its request each boot and
trusts the loader's re-open for "acts once"; a real FAT volume is tried
only on a machine.

## Memory types

Memory types (`CachePolicy` in lib/pagetables): cached, uncached,
writeCombining, device. amd64: the kernel programs the PAT (WB, WC, UC-,
UC) on every CPU (`arch_init_pat`); uncached = device = UC. arm64: MAIR set
by the loader (Normal WB, Device-nGnRE, Normal-NC, Device-nGnRnE); WC =
uncached = Normal-NC. rv64: Svpbmt when every RHCT ISA string lists it
(`PageTableFormat.svpbmt`, set by the kernel; NC for uncached/WC, IO for
device), else the PMAs decide. QEMU runs rv64 with `-cpu max` (Svpbmt);
the fallback has no test since the loader refuses a hart below RVA22,
which every hart without Svpbmt is (D51). The framebuffer
(CROI_MEM_FRAMEBUFFER) is in no PMM arena and not in the cached physmap;
`Framebuffer` maps it WC for the boot self-test, which draws a pattern
and unmaps it (user space owns it from then on, K9b), reading the pattern
back in the guest (`framebufferSelfTest`); arm64/rv64
get a framebuffer from `-device ramfb`.

## Kernel entry and address space

Kernel (`kernel/Kernel/Main.swift`): validates the handoff, builds its own
page tables from free RAM with `BootAllocator` (front-to-back, never frees;
reads the handoff range table in place, which is CROI_MEM_HANDOFF and so
never handed out), and switches to them. Kernel address space
(`KernelLayout`): low half empty; physmap of all RAM at 0xffff800000000000
(amd64/arm64) or 0xffffffc000000000 (rv64 Sv39), RW + NX; device registers
the kernel uses are mapped in the physmap as device memory; the image at
its KASLR base with text RX, rodata R, data RW. amd64 loads its own GDT
first thing, since firmware's sits in memory reported free.

## Entering the kernel (EL2 drop)

Kernel enters on the loader's page tables with the handoff's physical
address as its argument, at EL1 on arm64: if firmware ran at EL2, the
trampoline neutralizes EL2 (HCR_EL2 = RW, plus API and APK since K14p;
timer, PMU and GICv3 sysregs
handed to EL1) and drops to EL1 after ExitBootServices. Not yet supported:
amd64 5-level paging, CPUs where HCR_EL2.E2H is RES1 (VHE-only).

## ACPI

ACPI (`Kernel/Acpi/`, after Zircon's acpi_lite): `AcpiTables` (`lib/acpi`'s
`AcpiRoot`, which the loader shares for its console's tables) validates
RSDP/XSDT and finds tables by signature; `withPhysicalBytes` reads through
the physmap or a temporary mapping. `Madt.forEachCpu` yields local APIC /
x2APIC (amd64), GICC MPIDR (arm64) and RINTC hart IDs (rv64).

## Topology

Topology (`Kernel/Acpi/Pptt.swift`): `CpuTopology` in each PerCpu:
package, core, thread, last-level cache from the PPTT (by ACPI UID from
the MADT), and a core type each CPU reads itself (x86 hybrid CPUID 0x1A,
Arm MIDR). QEMU only has a PPTT on arm64 and never cache nodes, so a
boot self-test runs the walk on a hand-built table. This is the data for
the topology page (ext 9).

## Bring-up aids

Bring-up aids (K2 follow-ups from the board review in docs/kernel/roadmap.md):
- Console: the loader takes SPCR, then DBG2 (CIX Sky1 has no SPCR), then
  COM1 on PCs; `loader.console=dbg2` in `\croi\cmdline` tries DBG2 first
  (test `boot-dbg2-console`). Qualcomm GENI (type 0x13) isn't supported yet.
- Panics halt; `croi.halt_on_panic=false` resets the machine instead
  (PSCI SYSTEM_RESET, the FADT's reset register; read from the FADT as
  ACPI first arrives), so a board left alone boots its default entry
  again: the loader installed as a one-shot BootNext, a failed boot
  returns to the board's own OS.
- `Timers.alwaysRunning`: x86 ARAT (CPUID 6 EAX[2]); without it deep
  C-states stop the APIC timer.
- `Watchdog` (Kernel/Time/Watchdog.swift): the GTDT's SBSA generic
  watchdog, 30 s timeout, refreshed every 20-25 s by a timer (its boot
  line says the WCS it was found with: 0 on the Orange Pi 6 Plus, whose
  firmware and FreeBSD leave it off);
  `croi.watchdog=off` disables it, and `croi.watchdog_limit=SECONDS`
  stops its refreshes that long after it starts, so the machine resets
  one timeout later: a board run whose image can't be reached to reboot
  it (no rc, or a wedged boot) ends itself. The CIX Sky1's board rule (D126,
  `BoardRules`) refreshes it by writing WOR, its refresh frame doing
  nothing: on the Orange Pi 6 Plus a boot ran 100 s without the reset
  that had come at 30 s. QEMU has no SBSA watchdog, so the self-test
  only covers GTDT parsing and register programming on RAM stand-ins.
  At the limit a kernel thread (`StuckReport`, Kernel/Time) writes the stuck
  report to the debuglog (the dumper echoes it to the console): each live
  thread by process, with its state and, if blocked in a syscall, which and
  the object its handle names (port_wait, channel_call), a futex address, or
  a pager fault, and its timeout. It is for a context that may be wrong in
  any way: no allocation (lines are built in a stack buffer, the debuglog
  record is on the stack), no waiting on a lock the order doesn't allow.
  `Scheduler.inspect(nth:)` copies one thread at a time under the scheduler
  lock (a bounded `tryLockMasked`; busy ends the report, and says so),
  retaining the user thread's object so its process lives while printed;
  nothing is printed under that lock, and the debuglog (which ranks before
  the scheduler) can be written between threads. A blocked handle is read
  through the process's lock then its handle table's, each with
  `SpinLock.tryAcquire` (order: process -> handle table), "busy" if taken.
  Grouping by process takes a pass per thread (quadratic, tens of ms for
  hundreds of threads); the report paces itself against the dumper
  (`DebugLog.progress`) and writes to the console as well if it stalls two
  seconds. The limit is taken even with no watchdog (QEMU), so boot-stuck
  (`bin/wedge`, limit 6 s) sees the report without a reset. The one race is
  a thread ending at the moment its object is retained: `exitThread`
  clears it without the scheduler lock.
  On the SpacemiT K1 (a board rule; no table describes it) the watchdog
  is the SoC's own (`K1Watchdog`, chinese-wall's spacemit-k1 10): 30 s,
  refreshed by the same timer, its clocks turned on in the MPMU first.
  Before arming it the kernel reads what the last reset was: ARSR's
  reason 1, which its reset leaves, is a reboot through it, and a set
  WSR without it a hang; a cause other than none is also a debuglog
  record, since the board's console is often not watched. The Orange
  Pi RV2's U-Boot clears WSR as it starts the watchdog itself (60 s,
  stopped before it boots us), so there a hang reads as a power-on.
  A shutdown stops the watchdog, so one the hardware doesn't do halts
  rather than resets. `croi.watchdog=off` stops the K1's, which a kernel
  before a warm boot may have left running.
- Board rules (D126, `BoardRules`): compiled in, chosen by the FADT's
  OEM ID and table ID (`board:` on the boot line). Tables the loader
  makes from a devicetree say `VECTRA` and name the SoC, the root's last
  compatible without its vendor (`k1`). On the SpacemiT K1, reset goes
  through the SoC's watchdog (`K1Watchdog`) before SBI SRST, which hangs
  under the Orange Pi RV2's OpenSBI 1.3; it is identified before
  `Power.initialize` maps the watchdog.
- arm64 SError policy (`SErrorPolicy`): corrected errors are counted and
  execution continues; everything else from the kernel is reported and
  panics. Recoverable kinds go to the faulting process once user mode
  exists. QEMU can't inject SErrors; the classifier is tested on synthetic
  ESR values.

## Boot budgets (K9f)

Boot budgets, K9f (Kernel/Trace/Budgets.swift, Kernel/Tests/SelfTests.swift's
`SelfTests`, vx bench):
- `boot-lean-icount` (arm64, rv64): the lean boot under QEMU
  `-icount shift=auto,sleep=off -rtc clock=vm`, guest time from
  instruction counts, so host load can't stretch it. Not amd64 (QEMU
  10.2 aborts, "Bad icount read") and not full boots: icount runs the
  CPUs in turn, a steady steal the deadline self-tests can't absorb.
- The tests are in `Kernel/Tests`, which only a debug build links (D209):
  `kernel_main` and the secondaries call `KernelTests`'s stages, whose
  release form (`Kernel/Release/Stages.swift`) is empty, and
  `cmake/CheckNoSelfTests.cmake` fails a release link with a test left
  in it.
- Tests run only as `croi.test=` names them (D125, `SelfTests`); a boot
  without it is a production boot. A comma-separated list: `all`; `boot`
  (the early PMM/heap/VM/SMP tests, the framebuffer pattern, the APs'
  lock-contention run, the KASLR check); `kernel` (the in-kernel tests
  once the scheduler is up); `programs` (the test programs' modes);
  `suites`, or a Swift suite by name. Any `croi.test=` also turns on the
  test hooks and debugging syscalls. The self-test ESPs boot
  `croi.test=all` (CMake's `CROI_TESTS`); `boot-lean` and the service
  and desktop boots name none.
- Monotonic time counts from kernel entry (`Clock.markEntry`, the first
  line of kernel_main; the counter there is the clock's base), so a
  timestamp is time since entry. `Userboot.start` reports
  `boot.userboot_start` (KVM, self-tests off: ~80 ms, target 100 ms for
  Todhchai's first console frame) or `boot.userboot_start_selftests`
  (~2.1 s).
- Spawn to main: userboot reads the clock before process_create and puts
  `croi.spawn_ns=<ns>` in the next program's environment; m2 reports
  `process.spawn_to_main` from the first line of main (limit 200 µs).
  KVM: ~50 µs (userboot's create + load ~22 µs, thread spawn ~7, to the
  user entry ~7, to _start ~6, runtime init ~6). It was 0.8-2.4 ms
  while every amd64 user page fault waited for an all-CPU shootdown.
- `irq.wait_wake_median` (target 5 µs, a hardware budget; ~12 µs under
  KVM, where the wakeup IPI exits).

## Warm boot (D101)

`system_powerctl(WARMBOOT)` (`Kernel/WarmBoot.swift`) does the loader's
work from inside the kernel and then its jump. At boot, before the PMM
reclaims the handoff, `WarmBoot.capture` copies the firmware's memory map,
the command line and any devicetree into pages of their own; `bootHandoff` keeps the
rest (RSDP, SMBIOS, framebuffer, UART, the EFI system table).

The call, with three VMOs (kernel ELF, bootfs, command line, each as long
as its content size), fails before stopping anything: the ELF is copied
into a contiguous run and checked (`lib/elf`), loaded and relocated into
another at a new KASLR base (from the CPRNG, in no 2 MiB of the running
image, or the link address with `croi.kaslr=off` in the new command line);
the bootfs is copied into a third; a fourth holds the handoff, its range
table, the command line, the devicetree and the boot page tables (`lib/pagetables`'s
builder over a bump pool: RAM identity mapped RWX, the image W^X, the
UART, and the running kernel's `arch_warmboot_enter` page at its own
address). The new map is the saved one with KERNEL, HANDOFF and BOOTFS
freed and the three new runs overlaid; the handoff is the boot's with the
new image, bootfs, map, command line and 32 bytes of fresh entropy.

Then the calling thread moves to CPU 0 (its affinity set, a short sleep:
a wakeup migrates), since the new kernel's boot CPU must be firmware's
(the APIC's BSP bit, CPU 0's record; started as an AP, it corrupted the
new kernel). `Power.leave` drains the debuglog and stops the other CPUs
(each turning KVM's PV EOI off before halting, so KVM stops writing a page
the new kernel may reuse), this CPU does the same, VT-d (one enable at a
time; queued invalidation only with a wait descriptor last) and AMD-Vi go
off, and `arch_warmboot_enter` loads the new tables, toggles CR4.PGE to
drop the old kernel's global TLB entries, and jumps with the handoff in
%rdi. `power.warmboot_kernel` is reported (about 20 ms under KVM, from the
call to the jump, without the drain).

The new kernel boots as from the loader and can't tell the difference.
`ElfImage.load` zeroes the image before copying segments in, so `.bss` is
zero whichever memory it lands in (the loader had relied on QEMU's zeroed
RAM: AllocatePages doesn't zero).


arm64 differs in six places, each found the hard way:
- The stopped CPUs call PSCI CPU_OFF (`Ipi.stopOthers(offline:)`), since
  the new kernel starts them with CPU_ON, which a halted CPU refuses. Each
  first ends the stop IPI it is handling (ICC_EOIR1): a GICv3 SGI's active
  state is the redistributor's, which the CPU's reset leaves, and an SGI
  left active is never delivered again, so the new kernel's first IPI
  call waited for good.
- Each CPU turns its virtual timer off (`arch_timer_disarm`) before it goes
  (the stopped ones in `Ipi`, the calling one in `quiesce`). A timer that
  expired as a CPU was stopped leaves its output high, and QEMU's GIC keeps
  the PPI's level through the CPU's reset: the next kernel took timer
  interrupts at once with nothing asserted (ISTATUS clear), thousands a
  millisecond on that CPU, until a timer there next fired and dropped the
  level. A CPU with nothing to arm stayed in the storm, and the third kernel
  (after two panics, under host load) never started `bin/launcher`:
  boot-crash-warm hung, one run in about twelve with four boots at a time.
  Found by sampling the CPUs and the redistributors' ISPENDR0/ISACTIVER0
  (bit 27) in the hang.
- `Its.turnOff` turns the ITS off (quiescent) and clears each
  redistributor's EnableLPIs, so neither writes its tables in memory the
  new kernel owns; `SmmuV3.turnOff` clears CR0. QEMU's GIC lets
  EnableLPIs be cleared; the architecture allows a GIC that doesn't, which
  would go on using the old tables (a board will need those reserved).
- The boot tables are built with `PageTableFormat.branchTargets` off, as
  the loader builds them: the running kernel guards every executable
  page, and the new kernel's `_start` has no BTI landing pad.
- `arch_warmboot_enter` puts the new tables in TTBR0 (they identity-map
  RAM), branches to its own physical address (a `bti j` there: the
  running kernel's format guarded nothing here, but the pad costs
  nothing), turns the MMU off, loads the loader's MAIR and TCR, the new
  roots and the loader's SCTLR (its RES1 bits alone: the running kernel's
  BTI and pointer authentication are the new kernel's to turn on), turns
  the MMU back on, invalidates the I-cache and enters.
- The image and the handoff run are cleaned to PoC before (the loader's
  rule for what the kernel reads with the MMU off).

rv64 differs in two places:
- The stopped harts each run `fence.i` and then SBI HSM hart_stop
  (`Ipi.stopOthers(offline:)`): the new kernel starts them with
  hart_start, which a halted hart refuses, and a started hart fetches
  through its instruction cache as it was left, while the new kernel's
  text was written as data before the stop IPI.
- `arch_warmboot_enter` writes satp (Sv39, the one root) as the loader
  does, from its page, which the new tables map where it is; the caches
  are coherent with the page walk, so nothing is cleaned.
The K1's devices have no IOMMU, so devmgr holds each running devicetree
device in reset first (its `resets` links, through k1-syscon), as it
clears bus mastering on PCI.

Tests: boot-warmboot runs `bin/warmboot-test`, which
warm-boots into its own build's kernel (bootfs-warmboot.img holds it) and
bootfs with `warmboot.second=1`; its second boot exits 0. boot-cpu
warm-boots the node from a cpu session. Devices doing DMA are the
caller's to stop (devmgr clears bus mastering, and resets the tree's).

## The panic record (D191)

A panic leaves a record the next boot reads (`Kernel/PanicRecord.swift`,
format in `lib/crashlog`, crashlog(6)).

- **The region.** Handoff v8 adds `crashlog` and `crashlog_size`. The loader
  (`claimCrashLog`, the first thing after the watchdog is off) takes 128 KiB
  with `AllocatePages(AllocateAddress)` at 128 MiB above the lowest RAM
  descriptor's base, or the following 2 MiB steps (eight), then 64, 32 and 16
  MiB; the type is `CroiMemoryType.crashlog` (0x80000004), which the final map
  turns into `CROI_MEM_CRASHLOG`. It is identity-mapped (`isRam`), in the
  kernel's physmap (`KernelPageTables.isRam`) and in a warm boot's tables, never
  managed by the PMM, and on the PMM's deny list for user mappings. The loader
  doesn't zero it. A warm boot copies the handoff, so the region and its record
  go on.
- **Writing.** `panic()` calls `PanicRecord.write` after the console report and
  before halting or resetting. `arch_exception` first notes the frame
  (`PanicRecord.note`), so the record has the registers and the program counter;
  other panics have the frame-pointer walk from `panic`. The log tail is
  `DebugLog.tail(lines:)`: it reads the ring with a reader of its own, no lock.
  The writer stores the magic after the CRC, then `arch_cache_op` cleans the
  region to RAM.
- **Reading.** `PanicRecord.boot` runs between `WarmBoot.capture` and
  `BootData.build` (so before the PMM and the heap): it parses the region, prints
  a fresh record (message, registers, backtrace, the log's tail) with
  `THE PREVIOUS BOOT PANICKED` as its first line, marks it shown, and
  `BootData.build` copies it into a `CROI_ZBI_TYPE_CRASHLOG` item. A record
  that is already `shown` and still there prints one line, and is copied
  too, until `CLEAR_CRASHLOG` clears it: a crashd that couldn't publish it
  last boot gets it again.
- **Clearing.** `system_powerctl` `CLEAR_CRASHLOG` (11), under the power system
  resource, zeroes the magic. `TEST_PANIC` (12) is `panic` on purpose, only with
  `croi.debug_syscalls=on`.
- **What survives.** QEMU keeps guest RAM across `system_reset` (tools/qemu.sh
  `--reboot` leaves out `-no-reboot` for the test). The Orange Pi 6 Plus is
  measured in the D191 note on the board.
- Tests: CrashLogTests (host); `boot-crash` (a forced panic, the reset, the next
  boot's console and `/data/crash`).

- **After a panic: a warm boot (opt-in).** `croi.panic=warmboot` (D191): the
  loader keeps the kernel ELF (handoff v9 `kernel_file`, `CROI_MEM_KERNEL_FILE`);
  `WarmBoot.prepare` builds the next kernel, `arm` does so ahead of any panic (end
  of Userboot, and after `CLEAR_CRASHLOG`, never while a record waits), reusing the
  bootfs pages in place (Userboot holds a reference); `Panic` calls
  `WarmBoot.enterAfterPanic` after the record: stop the CPUs, `quiesce`, `jump`, or
  return to the reset. `boot-crash-warm` tests it. Before the jump the panic
  replays the quiesce list (`PanicQuiesce.replay`, D196: the writes that stop
  devices, which devmgr registered ahead; drivers.md), because the Orange Pi 6 Plus
  resets within ms of the jump with devices running (D191).
