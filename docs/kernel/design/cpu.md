# CPUs: locking, SMP, interrupts, time, scheduling, power

Per-CPU machinery, timers, threads and scheduling policy, idle and power control. Part of croi's design notes (index in CLAUDE.md).

## Locking

Locking (`Kernel/SpinLock.swift`): `SpinLock` masks interrupts on this CPU
while held (Zircon's SpinLock + IrqSave) and spins test-and-test-and-set;
`withLock { }` is the API (releases on throw). It is taken by an
exchange (RISC-V `amoswap`, x86 `xchg`, arm64 `swp`), never a
compare-and-swap: on rv64 that is an LR/SC loop, and on the SpacemiT X60
(Orange Pi RV2) a hart looping LR/SC on a cache line kept other harts'
LR/SC on the same line from completing until it was interrupted. The
vDSO self-test's writer, taking `SharedPages.lock` in a tight loop,
starved `Syscalls.count` on the same line for 18 s (a stalled
`futex_wait`, 2026-10-31). The console lock, the timer queues' lock and
`Ipi.call`'s busy word are taken the same way, and hot counters use
`wrappingAdd` (an AMO; Swift's `add` checks overflow with LR/SC). So
does every kernel atomic now: an IPI's acknowledgement, `Ipi.remaining`'s
checked `subtract`, was an LR/SC loop on the word its caller spins on,
and on the X60 it held the acknowledging CPU in its handler, masked, for
seconds, its caller masked behind it and their timers and wakeups late
(the RV2's hang after the PMU self-test, 2026-10-31). The build refuses
a checked `add` or `subtract` on a kernel atomic
(`cmake/CheckAtomicsAreAmos.cmake`), and a flag that is exchanged is a
word (a byte has no AMO swap without Zabha). The LR/SC left is
compare-and-swap (`tryRetain`, the PMM's page states), which nothing
spins on. A second word holds the holder's CPU + 1, so a recursive acquire or a
release by a non-holder panics. `Cpu.current` comes from the per-CPU register. Lock order: vm ->
heap -> pmm (each calls the next with its own lock held). Locks are global `let`s
next to the global state they guard; public mutating methods of `Pmm` and
`Heap` take the lock and call `*Locked` internals. Restoring an
*enabled* interrupt state is untested until interrupt controllers exist.

## SMP

SMP (`Kernel/Smp.swift`, `include/smp.h`, `arch/<arch>/smp.S`):
- `PerCpu` records (heap, never freed) found through the per-CPU register
  (amd64 GS base, arm64 TPIDR_EL1, rv64 tp; zeroed at kernel entry);
  `Cpu.current` reads it. The boot CPU's record is installed on its
  guarded stack; rv64 learns its boot hart ID from the handoff (v2,
  RISCV_EFI_BOOT_PROTOCOL), since S-mode can't read it.
- Every other enabled MADT CPU gets a guarded KernelStack and a startup
  block (`croi_ap_startup_t`, read by physical address with the MMU off)
  and is started one at a time: rv64 SBI HSM hart_start; arm64 PSCI CPU_ON
  (SMC/HVC from the FADT boot flags; repeats the EL2->EL1 drop); amd64
  INIT-SIPI-SIPI with a real-mode trampoline copied to a low page the PMM
  set aside (`lowTrampolinePage`) and a temporary bootstrap PML4 below
  4 GiB. Trampolines turn the MMU on at a physical PC and let the next
  fetch fault into a vector/stvec that holds the continuation's virtual
  address (rv64, arm64); amd64 jumps via the bootstrap PML4's kernel half.
- Secondaries run `kernel_ap_main`: exception vectors (amd64: shared IDT;
  each CPU then installs its own GDT copy, TSS and guarded exception
  stack, `CpuStacks.installThisCpu`), self-test, then the scheduler's idle.
- The boot CPU waits for every secondary to take IPIs
  (`Ipi.waitForSecondaries`) right after starting them, before any
  per-CPU setup by IPI: `callOthers` reaches only ready CPUs, so the
  FP/vector enable (ExtendedState), the PMU's and JIT keys' setup missed
  a CPU still starting. Only the IPI self-test waited before, so with
  the self-tests off an arm64 CPU under TCG sometimes ran user code with
  its FP trapped, killing the first thread to use it (ESR EC 0x07; two
  boots in about ten, 2026-10-18).
- `Smp.count` is published with a release store after the new record
  and its slot in `Smp.records` are written, and read with acquire. It
  was a plain variable: on the Orange Pi RV2 (RVWMO), a running
  secondary's TLB shootdown (`Ipi.otherReadyCpus`) saw the boot CPU's
  new count before the slot, read a 0 and trapped on its unwrap, an
  illegal instruction during bring-up (seen once, 2026-11-02, a warm
  boot; QEMU's TCG has never shown it).
- Boot self-test: per-CPU identity, and all CPUs incrementing a counter
  with a non-atomic load+store under one SpinLock after a start barrier
  (verified to fail without the lock).
- Not yet: CPU hotplug. (Per-CPU TSS/IST and exception stacks, the
  calibrated INIT/SIPI delays (`Clock.delay`) and the scheduler came
  later: see Kernel stacks, Time and Threads.)

## Interrupts and TLB shootdowns (K2a)

Interrupts (`Kernel/Irq/`, K2a): `Interrupts` initializes the controllers
before secondaries start and dispatches everything `arch_exception` sees
as an interrupt. amd64: local APIC (x2APIC when CPUID says so, else xAPIC
MMIO), legacy 8259s and every IOAPIC pin masked; vectors 0xF0 IPI, 0xFE
error, 0xFF spurious. arm64: GICv3 only (QEMU runs `gic-version=3`):
distributor with all SPIs masked, per-CPU redistributor found by
affinity, SGI 0 = IPI; the ITS is found but not set up yet. A GIC-700
with Arm erratum 2941627 (variants 0-2 by GICD_IIDR, the CIX Sky1's;
D126 keys a part's errata on the part) has an SPI that an EOI deactivates
off its target CPU deactivated again through GICD_ICACTIVER, after a
`dsb sy` (`GicV3.completeEoi`, Linux's gic_eoi_irq). rv64: IPIs
are SBI `send_ipi` (supervisor software interrupt); the PLIC takes
device interrupts (K9c), IMSIC/APLIC are only counted. Device interrupts
stay masked until an interrupt object takes them (K9c). `Ipi.callOthers(fn, arg)` runs a C function on every other
ready CPU and waits (Zircon's mp_sync_exec); waiters drain their own
mailbox, so cross-calls can't deadlock. A call's targets are chosen once
(`lib/tlblife/IpiLife.swift`, model-checked): scanned twice, a CPU coming
up in between was signalled without being counted. `TlbShootdown.flushOthers` (amd64,
rv64) ends every ArchAspace unmap/protect, and map on rv64 only: amd64
caches no not-present entries, so filling a hole needs no remote flush
(K9f: the all-CPU IPI on every user page fault was most of spawn to main,
and it waits on any CPU writing the console with interrupts masked).
A user address space's unmap/protect goes only to the CPUs in its
`activeCpus` (Zircon's x86 active_cpus; `ArchAspace.owner` names the
record; set before the tables load, cleared after; the mask is read
with a locked RMW after the page-table stores, a full fence on x86):
amd64, and rv64 without ASIDs, where a CPU loading the tables later
starts with none of its entries. rv64 with ASIDs keeps entries across
switches, so it broadcasts (as Zircon's riscv64 does); arm64 broadcasts
in hardware: an unmap starts each entry's TLBI
(`arch_tlb_invalidate_page_start`) and waits for every CPU once, at the
end of the range (`arch_tlb_invalidate_wait`, one `dsb ish`), not once a
page. A new entry (not present before) is only published
(`arch_tlb_publish_page`): arm64 caches no entry that faults either, so
it orders the store (`dsb ishst; isb`) and invalidates nothing; rv64
without Svvptc drops this hart's entry.

The order of all this (loading an address space, finishing a change,
freeing emptied tables) is `lib/tlblife/TlbLife.swift`, which
`TlbLifeCheckTests` runs on the model checker beside a CPU loading, using
and leaving the space. Two rules came of it. On rv64 a fence by address
orders leaf entries only (RISC-V privileged architecture, "Supervisor
Memory-Management Fence Instruction"), so a change that adds, empties or splits a table
fences everything, here and remotely: before, an unmap could free a table
another hart's walk cache still pointed at. And a new table's contents are
ordered before the entry pointing at it (`arch_store_barrier`), which
mapOne did not do on arm64 or rv64. Neither shows in QEMU. The model does
not reorder loads, and takes arm64's broadcast invalidation as given.
Kernel tables: every CPU. `TlbShootdown.received(cpu)`
counts what each CPU took; `ShootdownSelfTest` checks a reader on
another CPU faults after unmap and protect, and (where targeted) that
an idle bystander takes none of the IPIs. SpinLock restores the
caller's interrupt state while spinning, so a CPU waiting on `vmLock`
still answers the shootdown from the holder. Secondaries idle in
`arch_idle` with interrupts on; boot ends with "boot complete, idling".
The boot test checks sync calls and that a remapped page is seen by every
CPU (verified to fail without remote flushes).

## Time (K2b)

Time (`Kernel/Time/`, K2b): `Clock` gives monotonic ns from the arch
counter (amd64 TSC calibrated by CPUID 0x15 or the HPET; arm64 CNTVCT_EL0
at CNTFRQ_EL0; rv64 `time` at the RHCT timebase). Its parameters live in
a `croi_time_page_t` (include/time.h, a PMM page) that K6 maps into user
space for the vDSO: ns = ((counter - base) * mult) >> 32, 128-bit product.
`Clock.delay` is the calibrated busy wait (INIT/SIPI use it). `Timers`:
tickless per-CPU one-shot timers, `arm(deadline:slack:callback, arg)` /
`cancel`, run on the arming CPU in interrupt context. Hardware is armed
for the earliest deadline+slack; when it fires every due timer runs, so
overlapping windows coalesce and zero slack is exact. amd64 TSC-deadline
(LAPIC one-shot fallback, tested with `-cpu max,-tsc-deadline`), arm64
virtual timer (GTDT PPI), rv64 Sstc's `stimecmp` where every hart's
ISA string lists Sstc, else SBI TIME's set_timer, else the legacy one
(EID 0: the Orange Pi RV2's OpenSBI 1.3 has no TIME); `croi.timer=sbi`
keeps SBI on an Sstc machine, and the `time:` line says which. K14b: each CPU's queue is
a list by `latest` under a leaf lock (`TimerNode`s; the head arms the
hardware; `maxSlack` bounds the interrupt's walk for due timers). Kernel
code with a fixed number of timers uses the CPU's 32 slots (`arm(deadline:
...)` -> id, `cancel(id)` on that CPU); anything whose count user space
decides owns a node in its record (thread timeouts; timer objects and
display timelines until V1 cut them, D25 and D27: `arm(node, ...)`, never fails; `cancel(node, on: cpu)` from any
CPU, false once it fired, when on another CPU its callback may still be
running). A thread whose timeout fired elsewhere as it cancelled waits
that CPU out by IPI (`timeoutStragglers`) before leaving the scheduler.
It was a 32-entry array: a 33rd thread blocking with a deadline on one CPU
panicked, a 33rd timer object was NO_RESOURCES.
QEMU TCG has no TSC-deadline mode, so amd64 TCG runs use the LAPIC
one-shot timer: its count comes from the same counter read that bounds
the deadline (a second read past it wrapped the delta and fired a due
timer 68.7 s late; the time self-test arms 200 already-due timers).
`Scheduler.dump` shows each CPU's pending timers, what the hardware is
armed for, interrupt counts, and on amd64 the dumping CPU's ISR/IRR/LVTT.
For lockups, `qemu.sh --registers-on 'ipi mailbox|PANIC'` prints every
CPU's PC and frame-pointer backtrace when the deadman dump (or a panic)
appears (`vx qemu-monitor backtrace`; symbolize with llvm-symbolizer).
Anything that frees or unmaps kernel memory may wait for TLB-shootdown
acknowledgements while holding vmLock, so it must run with interrupts on:
the idle loop reaps dead threads (freeing their stacks) with interrupts
enabled. Reaping masked deadlocked two reaping CPUs (the sched self-test
stresses it: 6 of 6 KVM boots hung before the fix).
The same holds for waiting on vmLock: a CPU that spins for it with interrupts
masked (inside a SpinLock, whose wait restores only the caller's own,
masked, state) can't acknowledge the shootdown its holder waits for. So
nothing should wait for vmLock, or for a call that takes it (`mapPhysical`,
`free`), with interrupts masked. `PanicQuiesce`'s list lock did, and
under host load (12 busy host threads beside four 4-CPU KVM boots) the first
devmgr registration deadlocked against another CPU's unmap: one CPU masked
spinning for vmLock, the other holding it waiting for an acknowledgement,
devmgr never finishing its start, the launcher's `net.manifest` giving up on
it and powering off, and the stop at power-off finding one CPU that never
answered (`2 of 3 other CPUs stopped`, no console output since devmgr's ACPI
lines). The list lock is a Mutex now. A stop that is not answered now names
each CPU and has it print its own PC, backtrace, interrupted thread and
APIC state from an NMI (amd64: the one interrupt masking holds back), which
is how this one was found: `cpu 3 NMI at ... IF=0, thread ...`, IRR holding
the stop IPI (vector 0xf0) it could not take, frames ending in
`SpinLock.acquire` under `PanicQuiesce.apply`.
`lib/rt/int128.c` supplies `__udivti3`/`__umodti3`, which
`dividingFullWidth` needs (there is no compiler-rt).

## Exceptions

Exceptions: `arch/<arch>/exceptions.S` saves an `arch_exception_frame_t`
(kernel.h) and calls Swift `arch_exception` (Kernel/Exceptions.swift);
the handler may edit the frame to resume elsewhere. Installed at the top
of kernel_main. amd64: IDT of 256 stubs, TSS with IST1 for NMI/#DF/#MC.
arm64: VBAR_EL1. rv64: stvec, S-mode traps only. Breakpoints resume (the
boot test checks one round trip); anything else prints a register dump to
`panicConsole` and halts via `panic()`. A kernel Swift trap (overflow,
bounds, unwrap, fatalError) is not a breakpoint: amd64's is `ud2` (#UD),
rv64's `unimp` (illegal instruction), and arm64's `brk #1`, so on arm64
only `arch_breakpoint`'s `brk #0` resumes, read from ESR's immediate.
Until 2026-12-11 every arm64 kernel BRK resumed, so a failed check ran on
into the code after it; finishBoot checks that a `brk #1` frame isn't
taken for the breakpoint.

## Kernel stacks

Kernel stacks (`Kernel/KernelStack.swift`, geometry in `include/stack.h`):
16 KiB from `kernelAspace`, aligned to 32 KiB, guard pages both sides;
`~Copyable`, freed on drop (`keepForever()` for permanent ones). The .bss
boot stack is only used until the VM is up: kernel_main then switches to a
guarded stack (`arch_continue_on_stack` -> `kernel_main_continue`).
Overflow is reported, not a hang: amd64 escalates to #DF on IST1; arm64
and rv64 exception entry test bit CROI_KERNEL_STACK_SHIFT of the would-be
frame address (clear on every valid stack thanks to the alignment) and
switch to a .bss emergency stack (arm64 stashes x0 in TPIDRRO_EL0, rv64
uses sscratch: both must be revisited when user mode arrives). Every stack
the CPU runs on must keep this geometry. Each CPU installs its own guarded
exception stack (`CpuStacks.installThisCpu`): amd64 gets its own GDT copy
and TSS with IST1 on it; arm64/rv64 store it in `croi_percpu_arch_t`
(stack.h), the first field of PerCpu, which exception entry reads through
TPIDR_EL1 / tp. The .bss emergency/IST stacks only cover early boot.
amd64 GDT layout is fixed for syscall/sysret: 0x08 kernel CS, 0x10 kernel
DS, 0x18 user CS32, 0x20 user DS, 0x28 user CS64, 0x30 TSS. A CPU must
have its local interrupt controller up before it maps anything (mapping
can trigger a TLB shootdown, which sends IPIs). A deliberate fault in kernel code must use a
volatile access, or LLVM may delete it (e.g. stores to const symbols).

## Threads (K3a)

Threads (K3a, Kernel/Sched/; Scheduler.swift has threads, run queues,
switching and preemption, and its extensions beside it the rest): `Scheduler.spawn` returns a `ThreadHandle`
(`~Copyable`; `join()` frees the thread, dropping it detaches). Thread
records are heap allocations reached through `ThreadPointer`; `savedSp` must
stay their first field (arch_context_switch stores through the record
address). One global scheduler lock protects all thread, run-queue and
wait-queue state. It is taken masked (`lockMasked`) and handed across the
switch: the resumed thread releases it (`finishSwitch`). Never send a
waiting IPI (`Ipi.call`) while holding it. Use `Scheduler.locked { ... }`
to check a condition and `block(on:deadline:)` without lost wakeups.
Timers belong to the CPU that armed them, so a timeout left on another CPU
is cancelled by IPI after the lock drops; a timer must never outlive its
thread. A timeout that fires while its thread is awake (woken, not yet
running) clears the thread's timer id, so a condition loop blocking again
for the same deadline arms a new one (it used to keep the fired id and
wait forever; the sched self-test forces that window). Timer ids are only unique per CPU, and a thread can resume on
another CPU after any `switchAway`: re-read `Cpu.current` after one (a
stale CPU number in the preemption loop cancelled other CPUs' timers). Preemption: the end of a slice (Policy, below), or a wakeup onto an idle CPU,
sets a per-CPU request that is acted on when an interrupt returns.
Interrupt frames don't restore the per-CPU register (rv64 `tp` is skipped),
because a preempted thread can resume on another CPU. Queues are ordered
by `Thread.queueKey` (`QueueHead`). Leaving `locked` with interrupts on
is a preemption point. Load balancing (Zircon's idle-time work stealing):
a CPU about to switch to idle, and an idle CPU each time it wakes, takes
the first waiting fair thread it may run (affinity, reservation; not one
admitted to a CPU) from the CPU with the most fair threads waiting,
the smallest capacity among equals (`Scheduler.steal`; its vruntime lag
carried over as at a wakeup; `steals` counts them, a MIGRATE trace
record each); queued threads are always switched out (the lock is held
across a switch), so any may move. The sched self-test pins two
spinners to one CPU, frees them, and has another CPU go idle: it must
take one. Fixed on the way: a ready thread `requeue` must move (its CPU
now reserved for another job, its affinity changed) kept the old CPU's
vruntime instead of its lag rebased onto the new CPU's minimum;
arriving from a CPU it had to itself it waited ~300 ms behind the new
CPU's threads (the EDF self-test's reservation part, once stealing made
it likelier). A wakeup aimed at the local CPU only sets a request bit,
so the idle loop and `preemptIfRequested` recheck after every switch
(`finishSwitch` can make a thread ready here).

Where a thread may run is one rule, `Scheduler.mayRun`, which placing,
stealing, requeueing and preemption all ask: the CPU its deadline context was
admitted on and no other, whatever its mask and tag; without one, a CPU of
its mask that takes its reservation tag. If its mask names no such CPU (they
were reserved for others), `place` runs it outside the mask, where it is if it
can. `applyProfile` refuses a mask alone that leaves out the CPU of the
thread's own deadline; a handoff's context can still be on a CPU outside it. A queued thread that is moved or has its profile changed
(`makeReadyAgain`) keeps its place by `noteLag` and `applyLag`, as a stolen or
waking one does. These were separate checks that disagreed
(PlacementSelfTest has each case): a deadline thread masked off its admitted
CPU was rescheduled in a loop under the scheduler lock until its budget ran
out; a fair thread alone on a CPU, so with no slice timer, stayed when the
CPU was reserved; one queued and pinned there panicked the kernel; and a
requeued thread took the lag it had last blocked with.

Fair placement races to completion (D68's amendment, 2026-10-26): a
waking or new fair thread goes to the least loaded CPU it may run on
(an idle one first), the biggest capacity among equally loaded ones,
its last CPU among equals (`Scheduler.place`). Both choices are
`FairPlacement`'s (Profile.swift), the one place a policy by demand
would replace. On the Orange Pi 6 Plus, placement that ignored capacity
left fs on the A520s (capacity 280) ~61% of a small-file benchmark,
where its system calls took 5-10x as long as on an A720. Equal-capacity
machines (QEMU) place as before. A thread already running on a small
CPU stays there until it blocks (a preempted one is requeued where it
ran): there is no misfit pull yet. The sched self-test checks the
policy's orders directly, as QEMU's CPUs are equal.

An idle CPU steals only from a CPU with a thread to spare, a load
(queued, plus one running) of 2 or more (`FairPlacement.mayStealFrom`,
FreeBSD ULE's `steal_thresh`; Linux's balancing pulls only from a queue
with more than one task too). Before (2026-10-26), a client's CPU going
idle after a request stole the server from the idle CPU it had just been
woken onto, ~1 µs after the wakeup: 2,635 of fs's 2,659 migrations in a
second of small reads on the Orange Pi 6 Plus. The woken CPU took its
IPI for nothing, the client, its last CPU now busy, went to yet another,
and both wandered over the eight A720s with cold caches. Zircon hands a
channel call's request to the caller's own CPU instead
(`UnblockSynchronous`); tried here and rejected (D139): with every wake
of fs on its client's CPU, small_read was no faster than with the two on
their own A720s, whose wakes buy overlap of fs's work with the client's.

## Policy (K3c)

Policy (K3c, Zircon's two disciplines; Sched/Profile.swift): a thread's
`Profile` is fair (weight; priorities 0...31 map through Zircon's table)
or deadline (`DeadlineParams`: capacity of reference-core work within
deadline, every period). Per CPU: a fair queue by virtual runtime (ns x
1024 / weight; slice = 16 ms target latency x weight share, >= 0.75 ms;
tickless when alone), a deadline queue by absolute deadline (always
first), and a throttled queue of reservations waiting for their next
period (an eligibility timer). Deadline budgets are charged in
capacity-scaled time and enforced by the slice timer; running out counts
an overrun on the context (ext 3, a port packet); `yield()` ends a deadline
thread's period. CBS rule on wakeup. Scheduling contexts
(`SchedContext`, ~Copyable owner of a `SchedContextRecord`) are separate
from threads: a fair weight, or a deadline reservation admitted by
`Scheduler.admit` on one CPU (biggest capacity that fits under 85%), with
`AdmissionRefusal` reasons and a per-user `SchedAccount` budget (ext 4);
admitted threads never migrate. CPU capacity defaults from the core type
(`CoreCapacity`, biggest = 1024); `setScale` scales a CPU from that, its
own (`cpu_set_info` CAPACITY, which power(8) says with each thermal step,
D216), and `setCapacity` under it counts the admitted contexts again at the
new one, publishes both pages and, for another CPU, kicks it. `reserve(cpu:tag:)` (ext 8). Each CPU publishes
`powerHints` (wake-latency bound, frequency floor) for KP.

## Priority inheritance (K3b)

Priority inheritance (K3b, with K3c's profiles): a `QueueHead` with an
`owner` is an owned wait queue. Its waiters lend their effective profile to
the owner and on down the chain (`updateEffectiveProfile`), by Zircon's
rules: fair weights add; deadline utilizations add with the tightest
deadline, and turn a fair owner into a deadline one. `Mutex`
(Sched/Mutex.swift, D221) is the kernel's blocking lock on one. Its fast
path is one word changed by exchange only (0 free, 1 held, 2 held and
maybe waited for), and the holder's ThreadPointer, written with
interrupts masked: taking a free lock and letting go of one nobody
waits for never touch the scheduler lock. A taker that finds it held
does exchange(2) under the scheduler lock and, in the same step, queues
itself lending to the holder; an unlock that finds 2 wakes the first
waiter (the highest priority's), which takes the lock again as any
caller does, with exchange(2), so the waiters behind it are still
marked. A thread taking it just then may go first (it was handed
straight to the waiter before D221). The protocol is
lib/mutexlife/MutexLife.swift, generic over a world: the kernel's
(`KernelMutex`) and MutexLifeCheckTests' model, which checks that no two
threads hold it, that a waiter lends to the holder (or the one letting
it go), and that nobody is left waiting, and finds the lost wakeup when
a woken waiter retakes with exchange(1). Recursion or a deadlock cycle
panics (K7's futex will refuse the owner instead, as Zircon does), and
debug builds panic if one is taken under a SpinLock or with interrupts
masked once other CPUs take IPIs (`tryLock`, which never waits, is
allowed there). A thread may not exit holding one.

A Mutex made `pinsHolder` (an address space's lock, D221) keeps its
holder on its CPU: taking it adds to the thread's `migrateDisabled`,
and while that is above 0 `mayRun` and `place` name only the thread's
CPU, before its context, reservation or mask are asked. The holder stays
preemptible; it only can't move. A reserved CPU may so run a fair holder
until it lets go.
`Scheduler.dump` prints every CPU and thread (all are on `allThreads`);
the boot self-tests arm a 20 s deadman that calls it.

## Thread pins

Thread pins (review round 1): code that reads a thread object's `thread`
under its lock and uses it after (futex owners, object_set_profile,
overrun ports) takes `Processes.pinnedThread`, which
pins the record (`Scheduler.pin`, under the object lock: exit clears
`thread` under it first); the reaper leaves a pinned zombie to the last
`unpin`. `dropOwnership` marks the thread `exiting`, and `setOwner`
refuses exiting or dead owners and (futex waits) a chain through the
waiter itself (`adding:`): two waits naming each other looped inheritance
into a panic. `Thread.enteredUser` (set just before `arch_enter_user`)
gates register access to a suspended thread: one parked in
`UserTraps.enter` has only kernel frames at its stack top (BAD_STATE).

## Extended register state (K3d)

Extended register state (K3d, Sched/ExtendedState.swift, include/xstate.h):
measured on every CPU at boot (IPI call), the shared subset kept (user
threads migrate): amd64 CPUID 0xD (standard-format XSAVE size; AMX tile
data lazy behind XFD), arm64 FP/SIMD, SVE and SME vector lengths
(rdvl/rdsvl with CPACR traps lifted only for the probe; every CPU's
ZCR_EL1/SMCR_EL1 then set to the smallest), rv64 F/D/V from the RHCT
plus `vlenb`. `eagerSize` bytes per user thread (saved each switch) +
`lazySize` on first use (AMX tiles, SME ZA/streaming state).
`spawn(extendedState: true)` allocates the area; kernel threads have
none and never touch FP. `switchAway` saves and restores it. The arm64 EL2
drop sets CPTR_EL2 from the ID registers (TZ/TSM are traps where SVE/SME
exist, RES1 otherwise: 0x33ff trapped both) and opens ZCR_EL2/SMCR_EL2.

## Deadline-carrying wakeups (K10c)

Deadline-carrying wakeups, K10c (Todhchai ext 5; profile.h):
- `object_set_profile(target, profile, options, refusal)`: on an
  interrupt or a counter (WRITE; deadline profiles only, no
  options) the object stores the profile (`lend`), and a counter's
  packet (`Observers.notify`) or an interrupt's (`Ports.queueInterrupt`)
  wakes through `Scheduler.wakeOne(queue, lending:)`:
  the woken thread's `Thread.lent` joins its effective profile as an
  inherited one (computeEffective), with a period starting at the
  wakeup, and `block` drops it. Not admitted, as channel_call donation
  isn't. A thread that sees the event before it blocks borrows nothing.
- Ext 10's `CROI_PROFILE_ALIGN_TIMELINE` (periods started on a display
  timeline's vblanks) was cut in V1 with timelines (D27): a deadline
  thread that sleeps to its vblank starts its period there. A thread's
  profile now takes no options.
- Test hooks 3/4 (syscall 6) return the running thread's period start
  and deadline. Tested by the counters suite and, for an interrupt's
  handoff, the interrupts suite (usertest.c's mode 16 until D29).
- Ext 5 proper, K14e (profile.h `CROI_PROFILE_HANDOFF`): object_set_profile
  on an interrupt with that option admits the deadline profile as a
  context the object owns (`InterruptObject.context`; refusals as for
  threads, `Profiles.admit`). Its packet wakes a thread from the port
  through `Scheduler.wakeOne(queue, handingOff:)` (the interrupt_wait
  thread until V1 cut that, D29): `borrow` makes it the woken
  thread's `context` (its own context and `Budget` kept in `home`), so placement (the context's CPU), stealing (admitted
  threads stay) and overrun counting follow it. The context keeps the
  period and budget across wakeups (`handoff`, written back by
  `giveBack`; `makeReady` applies the CBS rule), so wakeups share one
  budget; a wakeup while it is spent wakes the thread on its own. The
  borrow ends when the thread blocks, when the budget runs out (`requeue`:
  an overrun on the context, then its own profile, not throttling), at
  exit, when its own profile changes, or when the context is replaced or
  the object destroyed (`Scheduler.withdraw`, then destroyed). One
  borrower at a time (`borrower`). object_bind OVERRUN takes the
  interrupt (WRITE) for its context's overruns. A lend replaces a handoff
  and vice versa. Test hook 10 is the borrowed context's CPU or -1
  (syscall 6 sends only ops 6-9 to the reclaim hooks now).

## Kernel-only extensions reaching user space (K10d)

Kernel-only extensions reaching user space, K10d (task.h, profile.h,
log.h; Todhchai ext 3 and 8, its trace export):
- object_bind OVERRUN (was `thread_bind_overrun_port`, 122, until V1;
  MANAGE_THREAD, port WRITE): the
  thread's own deadline context (`profileContext`, from
  object_set_profile; else BAD_STATE) gets a PacketSource of type 0x80
  (payload[1] total overruns, [2] since last read), swapped under the
  scheduler lock so the context's deinit retires whichever is bound.
  Overruns count only while the thread runs on its context's own profile
  (not a lent or inherited one).
- `job_set_cpu_reservation` (108; SET_POLICY on the job, CPU system
  resource base 4 or root): `Scheduler.setReservation` reserves the
  mask's CPUs for tag = the job's koid, all or nothing (boot CPU
  INVALID_ARGS, another tag's CPU ALREADY_BOUND, other tags' deadline
  contexts admitted there NO_RESOURCES), only while the job has no
  children and no inherited tag (BAD_STATE). Child jobs and processes
  copy the tag at creation, threads get it at spawn (`Thread.reservation`;
  a context's own tag wins in `tag`), deadline contexts are admitted with
  it. Mask 0 or the job's destruction releases. `interrupt_set_affinity`
  skips CPUs reserved for another tag (`mayRoute`); interrupts routed
  before a reservation stay where they are.
- object_get_info CROI_INFO_THREAD_TRACE (0x10001, INSPECT): task << 12
  | index, as trace records name the thread. CROI_INFO_DEBUGLOG (0x10002,
  any log handle): records written, records the dumper has finished
  (`DebugLog.printed`, stored after the console write) and those of them
  it was lapped past (`dropped`, D209).
- Test hook 5 (syscall 6) returns the current CPU. Boot test mode 17
  (`ProcessSelfTest.runExtensions`; child submode 9 reports its CPUs).
- Fixed on the way (since K8c): `Syscalls.dispatch` called
  `preemptIfRequested` with interrupts on, so a thread could read its CPU,
  be preempted and moved, and take the scheduler lock in the old CPU's
  name (rv64: "released by a CPU that doesn't hold it", ~2 boots in 3
  with mode 17). It masks interrupts itself now, and `lockMasked` panics
  if called with them on. A retiring PacketSource takes its queued packet
  back out of the port (`Ports.unqueue`); it used to wait for a reader
  that might never come, keeping the port alive.

## Deadline-aware idle (K15c)

Deadline-aware idle, K15c (Kernel/Sched/Idle.swift, include/power.h,
syscall 245; Todhchai ext 11):
- `cpu_set_info(resource, CROI_CPU_INFO_IDLE_STATES, croi_idle_state_t *,
  count, cpu)` (D068, D216: it replaced `cpu_set_idle_states`, and its
  other topic is CAPACITY): the CPU system resource (base 4) or root; up
  to 8 states, exit latencies
  non-decreasing, known flags only, a method this CPU has (HALT; MWAIT
  with a hint, amd64 with CPUID MONITOR; PSCI CPU_SUSPEND with a power
  state, arm64 with PSCI), else INVALID_ARGS / NOT_SUPPORTED; count 0
  removes the table. The table (heap, `PerCpu.idleTable`) is swapped under
  `Idle.lock` and the CPU, if idle, kicked to choose again.
- `Idle.enter` (the idle loop's halt, after `Timers.settle`): the deepest
  state whose target residency is at most the time to the CPU's next
  timer (`Timers.nextLatest`) and whose exit latency is at most its
  wake-latency bound (`Scheduler.wakeLatencyBound`); states with
  TIMER_STOPS or CONTEXT_LOST are skipped (no always-on wake timer or
  context save yet), too-slow ones demoted, each counted; none fits: a
  plain halt. Entries are counted at entry, residency at exit. amd64
  MWAIT is `sti; mwait; cli` (as the halt; QEMU TCG raises #GP for ECX
  bit 0, the masked break event).
- The bound: admitted deadline contexts on the CPU, and (K15c) interrupt
  objects with a deadline profile lent or handed off, at the CPU they are
  routed to (`Scheduler.setInterruptLatency`, from
  `InterruptObjects.latencyChanged`: set_profile, set_affinity, destroy).
  A changed bound kicks an idle CPU.
- object_get_info(INFO resource or root, CROI_INFO_CPU_IDLE_STATES =
  0x10005): croi_idle_state_stats_t per CPU and state (entries,
  residency, demoted, skipped), then one with state DEFAULT for plain
  halts; actual/avail as list topics.
- Tests: the Swift `idle` suite (refusals; a deep state entered, a
  TIMER_STOPS one skipped; an interrupt's deadline profile demoting CPU 0
  until it closes; MWAIT where the CPU has it, PSCI standby on arm64).
  It was mode 17's checks 729-736 until check 731 failed twice on rv64
  (2026-10-15) as one number for four conditions. Each is a named check
  now, and the waits poll up to 2 s where they judged a fixed 50 ms.
  It runs first of the suites: their admitted deadline context (3 ms
  every 10 ms) bounds the wake latency below the 10 ms deep state.
  Making an interrupt's profile set no bound fails "CPU 0 demoted from
  the deep state".
  "And never entered it while bound" counted CPU 0's entries from before
  the profile, and failed twice under load (2026-10-17 and -18,
  boot-intremap-off): CPU 0 may rightly enter the deep state in that
  gap, woken meanwhile, or choosing with the bound `Idle.enter` read
  just before the profile came (the profile's kick then ends that idle
  at once). It counts from once a demotion is seen, when every choice
  after reads the new bound.

## An idle machine makes no wakeups (K10f)

An idle machine makes no wakeups, K10f (M4: 0 per second;
resource.h CROI_INFO_CPU_STATS, Smp.swift `CpuStats`):
- object_get_info(INFO resource or root, CROI_INFO_CPU_STATS = 16):
  Zircon's zx_info_cpu_stats_t per CPU, as many as fit, returning the
  count (no actual/avail pointers). Filled: idle_time (the wait now under
  way included, from `idleSince`: a CPU asleep through a whole sampling
  interval otherwise read busy until it woke), context_switches,
  yields, ints (other interrupts), timer_ints, timers (callbacks),
  syscalls, reschedule_ipis, generic_ipis (counted per IPI interrupt).
- m2's last measurement: wait until the dumper has printed everything
  (CROI_INFO_DEBUGLOG), fault in both stats buffers, sleep 500 ms (up
  to three windows, the quietest kept: a periodic wakeup shows in each,
  a straggler a loaded TCG host ran late in one), and
  report every interrupt any CPU took less its own wake as budget
  `idle.wakeups` (unit count, limit 1, always enforced: not a timing).
  Its line shows per-CPU counts by kind for diagnosis.
- What used to wake an idle CPU: `Timers.cancel` leaves the hardware
  armed (hot path), so `Timers.settle()` re-arms for the earliest timer
  still pending (or disarms) on idle entry, before the idle poll, which
  takes interrupts; the sampler's tick lapsed once per idle stretch (and
  after a stop), now cancelled on a switch to idle; deadline-to-counter
  conversion rounded down (rv64's 10 MHz timebase fired up to a tick
  early, then re-armed), now up; the self-test deadman stays armed 20 s
  (disarmed when the self-tests end); a page fault in the window
  broadcasts a shootdown on rv64 (m2 faults its buffers in first).
- Found on the way: a synthetic timeline's value is the clock's, so a
  vblank could pass between counter_wait's check and `watchLocked`,
  which then saw the waiter's value reached and armed nothing: the
  waiter slept until its deadline (m2 on rv64 under host load, ~1 boot
  in 5). `watchLocked` now notifies observers already satisfied.
- Late timer interrupts: one taken more than 100 ms after the hardware's
  target says so on the console (`timer: cpu N took its interrupt M ms
  late`), with the interrupted PC and, from the kernel on arm64, the
  link register and frame records (eight a boot). Interrupts held masked
  that long are a bug: the first found was `Pmm.pageCounts` (memory.md).
- Early timer interrupts (each re-arm was a second wakeup): under KVM a
  TSC deadline becomes a host timer on the host's NTP-disciplined clock,
  ~28-34 ppm ahead of our TSC time here (a 60 s sleep came ~1.7 ms
  early). On amd64 under a hypervisor the skew is measured against the
  HPET (which runs on the host's clock) when a deadline 1 s or more out
  is armed and the baseline from boot has doubled; `Timers.leadPpm`
  (shared) arms long deadlines that much later, and an interrupt that
  still comes early raises it. One that comes at most 1 ms early
  (`Timers.earlyTolerance`) waits for the deadline. Timers never run
  early; a long one may run a few ppm late. The TSC frequency comes
  from kvmclock's scale when KVM offers it (no 10 ms HPET loop at boot),
  or a hypervisor leaf 0x40000010. Settled again right before the
  halt (an idle thread switched away mid-poll resumes past the first).
- The hardware is never armed further out than `Timers.maxDistance`
  (2^40 ns, ~18 min; one wakeup per cap for a far timer): KVM converts a
  TSC deadline to host ns in 64 bits (delta x 10^6 / tsc_khz), which
  wraps past ~6000 s, and futex waits with a deadline 146 years out ran
  ~2000x slower under KVM (Todhchai's pthread test: 39 s and a hang).
  The time self-test checks the cap; the futex suite blocks on, and is
  woken from, waits with both kinds of deadline.
- Left: the SBSA watchdog's refresh, now every 20-25 s with slack
  (`croi.watchdog=off` removes it; QEMU has none). The debuglog dumper,
  timeline ticks and idle polling were already event-driven.

## Power control (K10e)

Power control, K10e (Kernel/Power.swift, include/power.h, syscall 180;
Todhchai M4's shutdown):
- `system_powerctl(resource, cmd, arg)`: Zircon's commands and
  zx_system_powerctl_arg_t, under the power system resource (base 5) or
  root. SHUTDOWN / REBOOT / ACPI_TRANSITION_S_STATE(S5) check that the
  machine can, then give the debuglog up to 2 s to reach the console (a board's
  115200-baud serial port prints about 11 KB a second, and 100 ms cut a
  boot test's verdict off),
  halt the other CPUs (`Ipi.stopOthers`, a mailbox kind that halts
  masked), print `croi kernel: powering off` / `rebooting` and budget
  `power.shutdown_kernel` / `power.reboot_kernel` (syscall entry to the
  hardware write, less the console wait: KVM ~20-180 µs, limit 10 ms)
  and `power.log_drain` (the wait itself: KVM ~25 ms of m2's last lines,
  a serial byte per VM exit), and act; failure after that halts.
  At the drain's end the dumper is made quiet (it stops at a line's end,
  so no CPU is halted holding the console), the UART is drained
  (`Uart.drain`: an emulator drops what it still holds at power off), and
  the hardware is asked twice, a second apart, before "didn't act".
  On arm64 the machine goes to the firmware as a warm boot hands it on:
  the other CPUs off through PSCI CPU_OFF (`leave(offline: true)`), then
  `Its.turnOff` and `SmmuV3.turnOff`, then a wait (200 ms at most) for
  PSCI AFFINITY_INFO to report each of them OFF (a stopped CPU counts
  before it makes its CPU_OFF call, so the reset could otherwise reach
  the firmware while it takes cores down), so no table walk or LPI pending
  write into our memory runs through the reset (FreeBSD resets the
  Orange Pi 6 Plus with its SMMUs as firmware set them). The last lines
  before the hardware is told say what is left running: other CPUs
  stopped of how many, the watchdog's WCS and the milliseconds to its
  reset (`Watchdog.describeForReset`), each SMMUv3's CR0 and unacked
  GERROR, and `croi kernel: PSCI SYSTEM_RESET (SMC|HVC)`; boot-reboot
  waits for that line (another arch: the CPUs line), the reset's last.
  On the Orange Pi 6 Plus the firmware's first line (BL2) comes 1-2 s (once 11 s)
  after a reset that works (board-run's `LOG.times`); a reset that
  hangs prints nothing more, and the SBSA watchdog, 16-30 s from its
  reset at that point, did not rescue the one such hang seen with it on
  (2026-11-26): the hang is in the reset or in firmware before BL2,
  where our watchdog either was reset with the SoC or can't act.
- `croi.kill_watch=1` (lockup reports): 1 s after a task_kill of a
  process, a kernel thread holding it prints its threads,
  `Scheduler.dump` (with eligibility timers, period starts, kill marks)
  and, from each CPU running one of its threads, where it was
  interrupted plus a frame-pointer backtrace, and for each live thread
  the syscall it entered by and (amd64) its switched-out kernel frames
  (`Ipi.requestReport`, a
  mailbox kind that doesn't wait; addresses as they are, for
  llvm-symbolizer) if it isn't dead. It holds the process that second,
  so self-tests' leak checks see it later.
- Deadlines at or past INT64_MAX (Zircon's ZX_TIME_INFINITE) arm no
  timer in `Scheduler.block`; each used to hold a timer-queue slot. Everything else
  (suspend, hotplug, PL1, bootloader/recovery) is NOT_SUPPORTED.
- amd64: no SHUTDOWN (NOT_SUPPORTED): user space passes \_S5's sleep
  types (ACPI_TRANSITION_S_STATE, target 5), written to PM1a/b control
  (SLP_TYP, then SLP_EN) or the hardware-reduced sleep control register;
  system I/O registers only. Reboot: FADT reset register, then 0xCF9,
  then the 8042. arm64: PSCI SYSTEM_OFF / SYSTEM_RESET (FADT conduit).
  rv64: SBI SRST, legacy shutdown as fallback.
- `userboot.shutdown=poweroff|reboot` (user/userboot/Power.swift): after
  its program exits, userboot powers off or resets (it keeps duplicates
  of the root resource and boot data for it; on amd64 it finds `\_S5`
  by scanning the DSDT bytes, no AML). The build's cmdline has
  `CROI_USERBOOT_SHUTDOWN` (default poweroff), so boot tests pass
  `qemu.sh --exits`: after the expected line QEMU must exit by itself
  (boot-smoke doesn't: it stops at that line).
  `boot-reboot` (lean) expects the reset; test runs use -no-reboot.
  vx bench passes --exits to trees that support it and records the budget.
- Boot test mode 17 checks the refusals (and, since K10f, kills a
  process with threads in port, counter and event waits plus a spinner
  30 times, each TERMINATED within 500 ms).

## Trace

Trace (Kernel/Trace/, include/trace.h; roadmap "Trace", K3 part):
per-CPU trace rings, written only by their own CPU with interrupts
masked, no lock. Since V2 (D50) each is a 128-byte trace header
(`croi_trace_ring_t`: frequency, session, drops, mode, CPU) then a one
ring, OVERWRITE, of 40-byte slots (`croi_trace_slot_t`: the ring's
sequence, then `croi_trace_record_t`: raw counter time, kind, CPU, thread
trace id `task << 12 | thread`, two words), written through the CPU's
`PerCpu.traceWriter` (`Ring.write(from:)`, as the debuglog), read back
through a Ring reader (`forEachRecord`, m2, user space); oneshot (the
writer stops at the slot count and counts drops) or circular.
`trace_configure`'s pages still mean 128 records each. Probes are
`Trace.event(category, kind, a, b)`, inlined: the mask
(`croi_trace_mask`, a C global in kernel/trace.c because Swift globals
initialize lazily and would add a guard) is one relaxed load and a branch;
arguments are evaluated only when on. `stop()` clears the mask and waits
for each CPU's `traceWriting` flag (seq_cst on both sides, no IPI).
Categories now: `sched` (switch, wake with the waker, block, preempt with a
reason, migrate, overrun) and `irq` (enter/exit). The self-test reports
an enabled event's cost (budget `trace.probe_enabled`, limit 30 ns,
enforced as "Timing discipline" says; `Budgets.timingIsReal` is the
CPUID check), ~21 ns under KVM (18 ns before D50: roadmap, known issues). amd64 `arch_percpu` is a %gs-relative load of the
record's `self` field (CROI_PERCPU_SELF), not rdmsr; GS points at a
zeroed dummy record until a CPU has its own.
