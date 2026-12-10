# User mode, programs and boot-time user space

Entering and leaving user mode, the vDSO, user FP/SIMD, sampling and the PMU, program loading, userboot and m2. Part of croi's design notes (index in CLAUDE.md).

## User mode (K6)

User mode (K6a, Kernel/User/, include/user.h): a user thread's registers
are an arch_exception_frame_t at the top of its kernel stack while it is in
the kernel; `UserTraps.enter` (setAspace, `Scheduler.setKernelStack`,
`arch_enter_user`) drops to user mode, and traps/syscalls/interrupts come
back through `arch_exception` (`ExceptionFrame.fromUser`) to
`UserTraps.handle`: interrupts preempt as usual, syscalls go to
`Syscalls.dispatch` (interrupts on), user page faults resolve through the
VM or kill the thread, anything else kills it (exit codes
`killedByFault`/`killedByException` until K7's exception channels).
switchAway keeps PerCpu `kernel_sp` (and the amd64 TSS RSP0) at the next
thread's stack top.
- amd64: swapgs on every user entry/exit (in the kernel GS_BASE is the
  PerCpu, KERNEL_GS_BASE the user's); SYSCALL (LSTAR `syscall_entry`,
  number in rax, args rdi rsi rdx r10 r8 r9) builds the same frame
  (vector 0x100) and returns with sysretq (the rip is SYSCALL's, so
  canonical); STAR/FMASK in `arch_syscall_init`, per CPU.
  `arch_syscall` runs `UserTraps.leaving()` after the dispatch, as every
  other way back to user mode does (it didn't: a killed thread retrying
  failing syscalls ran on until an interrupt caught it in user mode).
- arm64: EL0 vectors (slots 8-15) skip the overflow check and save/restore
  SP_EL0; SP_EL1 is the stack top because user frames sit there; svc #0
  with the number in x16 (Zircon's); TPIDRRO_EL0 is kernel scratch and 0
  for user mode. IRQs from EL0 are slot 9.
- rv64: sscratch is 0 in S-mode (set in arch_init_exceptions: firmware
  leaves anything) and the PerCpu in U-mode; the entry swaps it with tp
  to tell the origins apart; ecall with the number in a7.
- `arch_copy_from_user`/`to_user`: byte loops listed in .croi_fixups
  (arm64 ldtrb/sttrb; rv64 with SUM).
- K6b: user-access protection on every CPU (`arch_user_protection_enable`,
  `croi_user_protection`): amd64 SMEP + SMAP (stac/clac in the accessors
  and `arch_user_access_begin/end`), arm64 PAN set on every kernel entry
  (SPAN clear; accessors use ldtr/sttr, which PAN doesn't block), rv64 SUM
  only inside the accessors. A fault the protection caused
  (`ExceptionFrame.userAccessBlocked`) goes straight to recovery.
  Syscalls touch user memory only through `UserCopy`, which checks the
  user range first: the arch copies don't, and on amd64/rv64 would write
  kernel pages through a pointer user space chose (a test caught it).
  `Syscalls.get` and `put` copy one value in or out (INVALID_ARGS on a
  fault; a `length` given to `get` must already be bounded by the value's
  size, or it traps), and `answer` is a fixed-size query: size, then
  pointer, then the look-up.
  The object syscalls (user/include/croi/syscall.h: handles, signals,
  waits, events, ports, VMOs, trace_configure) use
  the thread's `handleTable` (K7: the process's). `syscall` trace
  category (enter/exit). The object calls are tested by the Swift suites;
  SyscallSelfTest keeps user marks, the trace category and the user
  access protection. User programs: `user/` is built with user flags
  (CMake custom command, static at the address the kernel maps it) and
  included with `.incbin` (kernel/userprogram.S).
- K6c: shared read-only pages (include/shared.h, Kernel/User/Vdso.swift):
  the time page, a topology page and a power page (ext 9), each with a
  seqlock sequence (`SharedPages.write` bumps it odd/even); the scheduler
  republishes a CPU's capacity and power hints when they change
  (`publishPowerHints`, outside its lock). The vDSO (user/vdso: header
  with function offsets at byte 0, code, then the three pages, all
  reached PC-relatively) is mapped by `Vdso.map` into a region of its
  own: code read/execute, pages read only (`Vmo(sharedKernelPage:)`, the
  only RAM a physical VMO may cover, never writable). User counter
  access per CPU (`arch_user_counter_enable`: arm64 CNTKCTL_EL1.EL0VCTEN,
  rv64 scounteren.TM). arm64 EL0 also runs `wfe` rather than
  trapping (SCTLR_EL1.nTWE; `wfi` still traps), with the event stream on (CNTKCTL_EL1.EVNTEN)
  so a `wfe` nobody signals still ends: Swift's Synchronization `Mutex`
  spins with `wfe`, and a trap there was a fatal "general" exception (EC 1,
  seen as terminal's crash under contention). The vDSO's clock is user space's only monotonic
  clock since V1 cut the syscall (D26): the runtime's
  `croi_clock_monotonic` calls it. VdsoSelfTest (mode 2) checks it never
  behind a futex_wait deadline; the Swift `time` suite checks a kernel
  packet timestamp between two readings. User binaries come from `croi_user_binary`
  (cmake/CroiUser.cmake) with `CROI_USER_CFLAGS` (cmake/arch).
- K6d: user FP/SIMD. Every user thread gets an ExtendedState area at
  `UserTraps.enter`; `Scheduler` saves the outgoing and restores the
  incoming thread's state at each switch (`arch_xstate_save/restore`,
  arch cpu.S; kernel threads have none, and the kernel never uses FP, so
  traps and syscalls don't save it). `croi_xstate_config` picks the
  format: amd64 XSAVE with XCR0 = the shared features less PKRU (the
  scheduler switches it) and AMX tiles; arm64 Neon, or SVE Z/P/FFR at the
  boot vector length; rv64 F/D, plus V at vlenb (sstatus FS/VS on for
  user threads). Not yet: lazy AMX via XFD, SME/streaming mode (trapped),
  per-thread SVE vector length. User code is built for the arch's
  baseline (`CROI_USER_CFLAGS`: `-march=ivybridge`, with AVX;
  `armv8.2-a+fp16+dotprod+rcpc`; `rva22u64`; D51-D53), which the loader
  checks before it loads the kernel (boot/Loader/Baseline.swift: CPUID,
  the ID registers, the RHCT's ISA strings), refusing a CPU below it and
  naming the first feature missing; boot-baseline boots QEMU's model at
  it, boot-below-baseline one below. AVX2, AVX-512, SVE, the crypto
  instructions and V are run-time options (D128): `measure` reads each
  CPU's (`options`, CPUID or the ID registers), `common` keeps what all
  share, and `userFeatures` drops those whose state the kernel didn't
  enable (XCR0's YMM and ZMM state on amd64) and names the tier they
  make. The topology page (version 3) carries the tier, the
  CROI_FEATURE_* bits and the vector length; boot prints them
  (`tier:`). amd64 `_start` realigns its stack. Version 4 adds the RAM
  the PMM manages (`memory_bytes`, Zircon's `zx_system_get_physmem` as
  data, sysconf's `_SC_PHYS_PAGES`), so a service sizes a cache as a
  share of it without the INFO resource KMEM_STATS needs. Version 5
  adds `timing_real`, the kernel's `Budgets.timingIsReal` (amd64: not
  TCG, by CPUID; arm64 and rv64: a board BoardRules knows, not QEMU's
  firmware), which Sys's `Clock.timingIsReal` and m2 read, so m2's
  limits are enforced on the boards with `croi.enforce_budgets=1`.
- K6e, sampling (Kernel/Trace/Sampler.swift): with CROI_TRACE_SAMPLE on,
  each CPU running a thread samples it every 1/sample_hz (trace_configure
  start's sixth argument, default 1 kHz): a SAMPLE record (PC, frame
  count, source) and FRAMES records (two return addresses each, up to
  16), consecutive in the ring. Kernel addresses are image offsets with
  CROI_SAMPLE_KERNEL set. Frame-pointer walks: kernel frames only inside
  the interrupted 32 KiB stack block; user frames via `UserCopy`, and a
  thread sampled in a syscall continues into its user frames (the frame
  at its kernel stack top). Any fixup fault in interrupt context goes
  straight to recovery (`PerCpu.interruptFrame`, set by
  `Interrupts.handle`), so nothing pages in from an interrupt. The
  sampling timer is armed at a switch to a thread and lapses on a tick
  that finds the CPU idle, so idle CPUs stay tickless. Its period counts
  busy time: a switch to idle cancels the timer keeping what was left of
  the period (`PerCpu.samplerLeft`), and the next switch to a thread arms
  that much. Until 2026-10-26 every re-arm waited a whole period, so a
  thread running in bursts shorter than one between idle stretches went
  almost unsampled: fs serving D127's small_read (~84 µs a request, a
  250 µs period at 4 kHz) gave 51 samples in 4 s while saturated. The
  self-test's burst thread (160 spins of 50 µs, each followed by a
  200 µs sleep, at 1 kHz: about 8 samples) must take at least 3. A
  carried remainder is armed with no slack: a timer fires at its
  deadline plus slack, and bursts shorter than the slack (an eighth of
  the period) cancelled it, due, each time. The first fix still gave fs
  (~13 µs bursts, 31 µs of slack at 4 kHz) one sample per ~1.2 ms of
  busy time. The self-test
  runs a 3 ms thread on a third CPU, waits 5 ms, then asks each other
  CPU through an IPI, while the spinner runs, whether it is idle with
  its sampling timer armed, as the PMU test does (fixed 2026-10-15 after
  D34's run). It used to count every sample and armed timer off the
  spinner's CPU, so a background thread running in the window failed
  it: three rv64 boots that day. And no idle CPU had run anything while
  sampling was on, so none was ever armed: re-arming on a lapse without
  disarming at idle passed it. With the bystander, that mutation fails
  every amd64 boot. Kernel and user
  code keep frame pointers; amd64 user `_start` is a crt-style stub that
  calls C (a C entry with a 16-aligned stack misaligns rbp).
- K6e, PMU (Kernel/Trace/Pmu.swift, include/pmu.h, syscall 51
  pmu_configure): per-thread counters (up to 4 generic or raw events;
  `Thread.pmu`, stopped and accumulated at switch-out, restarted at
  switch-in) and overflow sampling into the same SAMPLE records (source
  1 + generic event) with the tracing resource. The sampling counter is
  stopped while a CPU idles. amd64: Intel architectural PerfMon (CPUID
  0xA, full-width writes) or AMD core counters (PerfCtrExtCore, PerfMonV2
  global control), LVTPC vector 0xF8 (not NMI: masked code isn't
  sampled); arm64 PMUv3 (overflow PPI from the GICC's performance GSIV,
  offset 20; PMCR_EL0 set to E alone on each CPU, since the CIX Sky1's
  firmware leaves LP set and 64-bit event counters never overflow from
  a 32-bit reload); rv64 SBI PMU (counters chosen per event by the SBI) with
  Sscofpmf's LCOFI (interrupt 13) when the RHCT lists it, sampling on
  an hpmcounter alone: `cycle` and `instret` have no mhpmevent, so no OF
  bit. The Orange Pi RV2's OpenSBI 1.3 gives the cycles and instructions
  events `cycle` and `instret` whatever the counter mask, so sampling
  takes the counter it's given only if the mask holds it, and refuses
  the event otherwise; the self-test then samples SBI branch
  instructions (2026-10-31). QEMU TCG amd64
  has no PMU; KVM on this AMD host covers the AMD backend; the Intel
  backend is unverified until it runs on an Intel machine. QEMU arm64
  counts instructions only with icount, so its tests use cycles.
- The sampler self-tests judge state, not how much happens in a fixed
  time (2026-11-29). The kernel and user spinners and the PMU test run
  in rounds, each with a fresh oneshot trace (32 pages, about a second
  of samples), counts summed, until the mechanism is seen: 20 samples
  (user: also one taken in a syscall) for the tick sampler, 5 and a
  bystander's one for overflow sampling. A malformed or foreign sample
  fails at once; otherwise only a 10 s guard (a dead sampler, far past
  any host load) fails. Under load four boots at a time, fewer samples
  landed in one 80 ms round and none in a syscall, with no bug. The
  pass line reports the rounds taken.
- The self-test's overflow check (fixed 2026-10-15, VectraOS V0) asks
  every other CPU, through an IPI and while sampling is still on, whether
  it is idle with the counter running (`Pmu.samplingArmedHere`). That is
  the property: the counter stops when a CPU idles. A busy bystander thread
  on a third CPU must be sampled too.

  The old check counted any sample off the spinner's CPU as "on an idle
  CPU", and summed overflows over CPUs picked by `Cpu.current`, which
  moves because the bootstrap thread isn't pinned. So a background thread
  (`dlog-dumper`, `reclaim`) that ran past one period failed it. That
  happened about 1 boot in 6 on rv64 under TCG, whose cycle counter
  follows host time.

  Verified three ways:
  - the bystander made the old check fail every time;
  - a mutant that leaves the counter armed on idle is caught;
  - the new check passed 6 of 6 rv64 boots.
- User threads killed by a fault or exception are logged (cause and PC)
  until K7's exception channels report them; on arm64 with FAR, LR and
  up to eight return addresses from the frame records, read through
  UserCopy, which symbolize against the program's ELF once its base
  (PC less the faulting function's offset) is known.
- The boot test runs `usertest.S` (per arch) from a VMO: registers kept
  across 1000 null syscalls, a fault and a privileged instruction killed,
  preemption of user code. It timed the null syscalls and wrote a message
  with debug_write until V1 cut that and the clock syscall (D26, D28):
  m2's `syscall.null` times them (KVM: ~40 ns).

## Debuglog and user programs (K8a)

Debuglog and user programs (K8a, Kernel/Object/DebugLog.swift,
Kernel/User/ProgramLoader.swift, include/log.h, include/processargs.h,
syscalls 110-111):
- `DebugLog`: since D38, the one ring (lib/ring, architecture §3) in
  OVERWRITE mode: 512 slots of 256 bytes, each a croi_log_record_t
  (Zircon's layout; its sequence is the ring's), in a contiguous VMO the
  kernel maps to write. Writers (`debuglog_write`, `KernelLog`) are
  serialised by the debuglog lock into the ring's one producer, which
  then adds one to the ring's counter, so its value is the producer
  cursor. Readers hold the VMO (READ | MAP, CROI_PA_VMO_DEBUGLOG) and the
  counter (READ, CROI_PA_DEBUGLOG_COUNTER), from userboot or the kernel's
  self-tests: each maps the ring read only, keeps its own cursor, and
  binds VALUE at its cursor plus one when caught up. Log objects (type
  12) only write and need no resource. A `dlog-dumper` thread is a
  reader like any other (`DebugLog.reader()`) and prints every record as
  `[sssss.mmm] pid:tid> text`, and a `[dlog: n records dropped]` line
  for any it was lapped past, adding them to a count that
  `CROI_INFO_DEBUGLOG` reports (`dropped`). Lock order: debuglog -> object ->
  scheduler (the counter's observers run under the debuglog lock).
- Pacing (D209): the kernel never waits, so a burst past the ring is
  lost on a slow console. A paced process's floor (`LogPace`,
  system/sys/floor/Log.swift; `log.pace=on`, which the launcher gives
  what it starts) reads `CROI_INFO_DEBUGLOG` every 32 records and waits
  while 384 or more are unprinted, giving up after 1 s without progress.
  The launcher prints the boot's `log.dropped` budget at its end, and
  tools/qemu.sh and board-run fail a run where it isn't 0. Tests:
  `LogLevelsSelfTest` laps a held dumper and checks the count;
  the `debuglog` suite writes two rings' worth paced and loses none.
- Severity and levels (D209): a record's `severity` is the writer's.
  `debuglog_write`'s `options` carries the flags in its low byte and the
  severity in bits 8-15 (0 is INFO; a value log.h lacks is
  INVALID_ARGS). The dumper prints WARNING and above as `pid:tid W> text`
  (`E>` for ERROR and FATAL), the rest as `pid:tid> text`. Filtering is
  at the writer, so a filtered record takes no slot: the kernel's own
  (`KernelLog.write`, which doesn't even build the line) by `kernel=` in
  the command line's `croi.log=` (`LogLevels`, BootOptions.swift; INFO
  without one), a program's by its floor, from `LOG` in its processargs
  environment (system/sys/floor/Log.swift): the launcher sets it from
  `croi.log=` by the service's name (`LogSpec`, system/launch/lib), and a
  process nobody set it for runs at INFO, as the kernel's self-test
  programs do, except that every suite gets `LOG=debug` for its own
  checks. `print` is an INFO record, so a level above INFO drops it too
  (Stdout.flushLocked). The syscall never filters: the floor does, so a
  program's own level can differ from the kernel's. Tests: the
  `debuglog` suite (severity round trip, refusals, the floor's level at
  three levels), `LogLevelsSelfTest` (the parser and the kernel's
  filter), boot-log, boot-log-debug and boot-log-component (bin/log-test:
  the launcher's `LOG` from three command lines, read back from the ring).
  The line-format readers audited for the letter: vx bench, vx hardware's
  budget and exit parsing, `vx install`'s log filter, vk-cts's report
  and the board-run script match on the text after `> ` or on substrings,
  so none changed but vk-cts's report.sh (a prefix strip).
- Console: `ConsoleLock` serializes `Uart.write` calls between CPUs
  (recursive holders pass, waiters give up after 10^8 spins so a panic
  can't hang); the dumper's `writeLines` waits up to 50 ms for another
  CPU to finish a line it is writing in pieces.
- Buffered console (V6, boot.console): `Uart.write` puts the kernel's
  bytes in `ConsoleBuffer` (16 KiB, include/console.h, in C because a
  large Swift global is initialized lazily) from kernel entry, and the
  dumper prints them, and while buffering each record's line joins the
  buffer too: 16 bytes at a time, taken under the console lock once the
  transmitter is empty, printed outside it, the dumper sleeping a
  millisecond at a time while the port is busy. It never spins on the
  port or masks interrupts for long: pinned to the last CPU and spinning,
  it held that CPU with interrupts masked, and the scheduler's
  preemption self-test, whose spinner runs there, never ran (the native
  suite on the Orange Pi, vx remote test). On the Orange Pi 6 Plus the
  banner had cost 119 of 200 ms to userboot at 115200 baud; userboot
  then started at 81 ms. A writer wakes the dumper at
  a line's end only holding no spin lock with interrupts on (`kick`
  takes the scheduler lock); otherwise it prints what waits and itself
  at once, as does a writer that finds the buffer full (nothing is lost;
  it waits on the port). `goDirect` ends the buffering for good after
  printing what waits: `panic`, a fatal exception, `Power.leave` (once
  the dumper has caught up), and `croi.console=direct` for a board that
  hangs before the dumper runs, whose buffered lines are never printed.
- `ProgramLoader.start`: an ET_EXEC from kernel memory into a new process
  (each PT_LOAD copied into its own VMO, stack of PT_GNU_STACK's size or
  256 KiB) and a bootstrap channel whose first message is Zircon's
  processargs: PROC_SELF, THREAD_SELF, VMAR_ROOT, then the caller's
  handles (PA_FD 1 = stdout debuglog, PA_RESOURCE, ...), argv[0], the
  environment. PT_GNU_RELRO's pages are read only once relocated (K14c).
  Static PIEs load at a random base (K11b).
- User programs (`croi_user_program` in cmake/CroiUser.cmake): C and/or
  Embedded Swift, linked at 0x1000000 with separate page-aligned
  segments, against the floor (system/sys/floor, todhchai's, the one user
  runtime since D49: `_start` reads the bootstrap message,
  `td_startup_take`, stdout line-buffered into debuglog records, a
  size-class heap over 1 MiB VMO chunks in the root VMAR, threads' blocks
  and ELF TLS, a port per thread for its waits and sleeps; plus lib/rt's
  stack guard and 128-bit division) and the libc (libc.a, below).
  Swift user code imports `CroiRuntime` (user/include/module.modulemap:
  syscall.h, the floor's td_floor.h and td_native.h, and the libc's
  headers); the floor
  imports `CroiSyscall`; the ABI headers it reaches are module
  `CroiAbi` in kernel/include (which CKernel re-exports through abi.h), so
  user code never builds the kernel's private headers. The headers are the
  ABI's one source (D45): statuses, rights and object types are object.h's
  (the kernel's Swift enums need literals, so `swift test`'s AbiTests
  checks them against it), and `vx loc --check` refuses device code that
  makes a call by number, or through todhchai's `td_syscall6`. User Swift isn't
  bound by the kernel's no-ARC rule (low-half addresses). The boot test
  runs user/test/swift: stdout (read back through the ring), heap,
  environment; the `debuglog` suite checks the ring (D38).
- Sys (system/sys, todhchai's, V2): the typed API services use
  (`Handle`, `Channel`, `Port`, `Counter`, `VMO`, `Thread`...), its
  values SysABI's from the headers. Natively (`croi_user_sys`:
  modules SysABI and Sys, `libsys.a`; a program built with `SYS`
  imports them) its backend makes V1's calls through syscall.h, the
  array calls with arrays, and reaches the floor through td_floor.h: a
  handle's wait and a counter's wait for a value are `td_wait_bind`'s
  ONCE binding on the thread's port, and `Thread.start` is
  `td_thread_start` (a floor stack that the thread unmaps as it exits).
  SwiftPM builds it over the hosted kernel (SysHost), which follows the
  same model: `swift test`'s SysTests, and natively `bin/sys-test` in
  bootfs (the boot-sys test, `userboot.next=bin/sys-test`). Not yet
  natively: `Process.start` (the loader comes with the launcher, V2's
  item 4).
- The libc (system/libc, todhchai's, V2): ISO C and POSIX in Swift
  (string, stdlib, stdio's printf family, strtod, ctype, libm), its C
  side for what Swift can't be (variadics, va_list, struct and long
  double returns, errno's `_Thread_local`), and its pthreads over the
  floor's threads and futexes. `croi_user_floor` builds three runtime-free
  Embedded modules in import order, LibC, Floor (getenv is LibC's) and
  PThread, into libfloor.a and libc.a, which every user program links:
  `mem*` and `strlen` are the libc's (lib/rt's stay the kernel's and
  the loader's). Its headers are user code's (`runtime.h` includes them).
  SwiftPM builds it hosted: `swift test`'s LibCTests and PThreadTests
  compare it with glibc. Natively the `libc` suite (LibcSuite.swift, its
  C side LibcSuite.c: printf's family can't be called from Embedded
  Swift, which has no `withVaList`) checks the exports, each arch's long
  double (x87's on amd64, binary128's elsewhere), the pthreads and ELF
  TLS. It found the floor copying a static PIE's TLS image from its
  unrelocated p_vaddr (`findTLS` now adds the load bias): no program had
  initialized TLS before. libm's constants are `vx mathgen`'s.
- dlopen (system/ld, todhchai's, V2): `Ld`, the dynamic linker's core
  (`Dynamic.swift`, pure: dynamic tags, GNU and SysV hash lookup, RELA
  relocations bound at load; no TLS, IFUNCs or copy relocations), and
  natively `dlopen`/`dlsym`/`dlclose`/`dlerror` (`<dlfcn.h>`), built as
  module Ld in `croi_user_sys` (libsys.a). A library is bootfs's
  `lib/NAME` (`croi_user_library`: PIC, linked with only its own code):
  its segments mapped as userboot maps a program's (`user/lib/loader`'s
  Segments and Bootfs, shared since V2, over lib/elf's ElfImage, which
  gained a machine parameter, PT_TLS and a public PT_DYNAMIC), relocated
  against the program's exports and the libraries before it, RELRO
  protected, initializers run; never unloaded. A host is an
  EXPORT_DYNAMIC program: the floor and the libc linked whole and
  exported (one heap), Sys and Ld kept out of its exports
  (`--exclude-libs=libsys.a`): a library compiles in what it uses of Sys,
  and exported they would keep code needing the Unicode tables (String's
  `==`; only amd64's Embedded toolchain has them) or the hasher's seed,
  which is also why Ld compares names as bytes. todhchai's ELF and bootfs
  readers were dropped for croi's (`docs/provenance.md`). `swift test`'s
  LdTests link a shared object for each machine and relocate it hosted;
  `bin/dl-test` (boot-dl) loads a C library and a Swift one natively.
- The trace (system/trace, todhchai's, V2, D50): `Trace`, the writer (a
  region a process is given as PA_TRACE_REGION; each thread claims a trace
  ring in it, a header and a one ring it writes through Ring.swift, its
  pointer in the floor's thread block slot 8), and `TraceSession`, which
  starts the kernel's trace, makes regions, and exports every ring
  compacted over the console (td-trace lines) for `vx trace collect`.
  Natively they are modules of libsys.a (Ring, TraceFormat, Trace,
  TraceSession); hosted, `swift test`'s TraceTests record into files and
  reassemble an export. `bin/trace-test` (boot-trace) records the kernel's
  IPC category and itself, checks that its FLOW steps and the kernel's
  CHANNEL_WRITE and CHANNEL_READ share a flow id, and exports; the
  trace-collect test reassembles that from the console qemu.sh keeps.
- Tier 1 (D47): programs in C, C++ and full Swift, built by the
  `*-vectraos` toolchain (`tools/toolchain`: the series renamed from
  todhchai's, its sources and builds in `.cache/toolchain`, outside the
  tree) against `build/<arch>/sysroot` (`cmake/Tier1.cmake`; amd64 and arm64
  so far, rv64 waiting for Swift's calling conventions in its LLVM): the
  floor as libsys.a and the libc as
  libc.a with their `swift_*` symbols made local, the libc's headers and
  module map (SwiftVectraOSLibc), the floor's td_floor.h and td_native.h, and the ABI
  headers they include (croi/syscall.h and the CroiAbi module's, which are
  why those spell their layout checks `_Static_assert`: the runtime's C
  shims are gnu11), with the floor's modules (CroiAbi, CroiSyscall,
  TDFloor, TDNative) in the sysroot's own module map, so a program
  builds against the sysroot alone (the tree's `kernel/include` on a
  search path puts croi's time.h before the libc's); compiler-rt's
  builtins (`build_builtins.sh`, freestanding); then libc++, libc++abi and libunwind
  (`cmake/cxx.cmake`) and the Swift runtime and standard library
  (`build_stdlib.sh`). The tree builds as before without the toolchain.
  Tier 1 programs link `ET_EXEC` at 0x1000000 (the clang driver's croi
  link line, patch llvm 0003) and start at the floor's `_start`. The
  boot tests: floor-hello, cxx-hello, swift-hello, swift-start,
  swift-async and foundation-test (`user/tier1`). FoundationEssentials
  (`build_foundation.sh`) links before fdio because the libc's file calls
  are weak and fail (`system/libc/native/files.c`); fdio's strong ones
  will win.

## bootfs and userboot (K8b)

bootfs and userboot (K8b, Kernel/User/Userboot.swift, user/userboot,
vx mkbootfs):
- bootfs.img is Zircon's bootfs format (no ZBI around it), built by
  `vx mkbootfs` from the `bootfs` target (today `bin/m2`). The
  kernel adopts the loader's CROI_MEM_BOOTFS pages into an anonymous VMO
  (`Vmo(adopting:)`, `Pmm.adopt`: wired -> vmo; freed when the VMO goes).
- After "boot complete" the kernel starts userboot (an ELF in the kernel
  image, Embedded Swift, compiling lib/elf's source in) with
  `ProgramLoader`: root job, root resource, the root account (D31),
  bootfs VMO (with EXECUTE), the debuglog ring and its counter (D38),
  a stdout debuglog, and the command line's words as its environment
  (`BootOptions.withEnvironment`).
- userboot maps bootfs, finds `userboot.next=` (default bin/launcher;
  the build appends `userboot.next=${CROI_USERBOOT_NEXT}`, default
  bin/m2, to the ESP cmdline), loads its ELF into a new process
  (segments that are all file mapped straight from the bootfs VMO, others
  copied; stack from PT_GNU_STACK), passes on every handle it got plus a
  new stdout in a processargs message, starts it, waits, and prints
  `userboot: <name> exited with <code>`. Boot tests wait for that line
  with code 0 (`CROI_BOOT_DONE`).
- Syscalls added for it: `vmo_get_size` (44; since D36 the VMO info
  topic, through `croi_vmo_size`) and object_get_info CROI_INFO_VMAR
  (base, length). Embedded Swift `String ==` needs the
  Unicode tables (not linked): compare bytes.

## The M2 exit test and budgets (K8c)

The M2 exit test and budgets (K8c, user/m2, Kernel/Object/ProfileObject.swift,
include/profile.h):
- `bin/m2` is userboot.next (CROI_USERBOOT_NEXT): channel pair, a VMO
  passed across, a port wait for a counter's value then to a deadline
  (V1 cut timer objects, D25), debuglog output; then
  it measures the budgets from the trace (user marks via TRACE_OP_RINGS, 4:
  each CPU's ring as a read/map-only VMO) and reports them as `budget`
  lines (K9f: enforced only with `croi.enforce_budgets=1` where
  `Sys.timingIsReal`, CPUID's hypervisor leaf through the floor's
  `td_cpuid`; see "Timing discipline"). KVM: null 32-36 ns,
  channel_call ~1.4 µs (target 1 µs, enforced against 1.6 µs for now),
  port wake median ~1.75 µs (p99 noisy, not enforced), wake error p99
  27-46 µs. On arm64 the limits are the Orange Pi 6 Plus's as it ships
  (`M2.armLimits`, the owner, 2026-12-10): null 155 ns, channel_call
  2.45 µs, port wake 3.3 µs, counter wake 2.95 µs, ring round trip 410
  ns, each budget printed as its `target=`. Measure wake error with `Sys.now()` directly: converting trace
  counter time from an anchor mark was off by up to 170 µs. Since V1 cut
  events and the thread waits (D23), the port wake binds ONCE to a
  counter's POSITIVE signal and the waker adds to it, handshakes are
  counters, joins wait on ports, and the channel_call server drains a
  PERSISTENT binding of its channel. The call, wake and ring benches run
  on the two CPUs of most capacity but CPU 0 (the topology page's;
  `Bench.bigCpus`), which m2 names beside the figures: pinned to CPUs 1 and
  2 they measured a small core on the Sky1. m2's own images run no power(8),
  so a cold boot of one measures at the clock firmware leaves (there 1.8 GHz,
  not 2.3); a warm boot from a system that runs it, as `vx remote test`
  makes, keeps the highest level.
- Profile objects (25): `profile_create` (120, profile system resource
  base 10 or root; zx_profile_info_t), `object_set_profile` (121: MANAGE_THREAD on
  the thread, APPLY_PROFILE on the profile), refusal reasons (ext 4) in an out-parameter.
  Test-only syscall 6 is still used by the kernel self-test.
- Under a hypervisor an idle CPU polls for `croi.idle_poll_us` (default
  200, 0 on hardware) before halting, announced in `pollingCpus`, so a
  cross-core wake skips the IPI (and its VM exits).
- `m2.ipc_profile=1` on the command line (K14l): after the channel_call
  batches m2 traces 200 more with syscall, scheduler and IPC records (and
  any kernel `CROI_TK_MARK` probes added while chasing something) and
  prints a call's events with the median gap before each, then samples PCs
  at 10 kHz over 300,000 calls and prints the top ones (kernel ones as
  image offsets with bit 63 set; samples land where interrupts come back
  on, so masked stretches show at their end).
- `m2.wake_profile=1` (K14n): one fair thread, then four, timing out on a
  port every 5 ms (Todhchai's executor), printed as lateness (deadline to
  user space by the vDSO clock) split into the timer interrupt arriving
  late and the kernel's interrupt-to-user path, plus a few wakes' records.
- `m2.portwake_profile=1` (K14o): the port wake bench again, traced,
  each wake's records from both CPUs merged in time (counter_add entry
  to port_wait exit), median gap before each.
- Timed wakes under KVM (K14n): every VM exit cost ~4-5 us on this host.
  `LocalApic.endOfInterrupt` uses KVM's PV EOI where offered (per-CPU
  words in one page, MSR 0x4B564D04; `croi.pv_eoi=off`), testing and
  clearing the bit in one instruction (`arch_test_and_clear_bit0`, btr):
  KVM may clear it at the exit it takes for a newly pending interrupt, and
  a separate test and clear skipped the needed EOI write, leaving the
  vector in service (half the full KVM boots hung). An x86 timer interrupt
  no longer disarms the spent TSC deadline. Under a hypervisor the timer
  hardware is armed early by `Timers.wakeLead` (a running average of how
  late interrupts came after the armed time, capped at 50 us;
  `croi.timer_lead=off`) and the interrupt waits out the rest, so timers
  still never run early. A fair thread's 5 ms port_wait timeout: ~3-6 us
  late (median), from 15-40.
- Hot-path notes from the budget work: `Scheduler.locked` drops the lock
  through `cancelTimeout` (one round trip); `Timers.arm` writes the
  hardware only for a sooner timer and `cancel` leaves it armed (the
  invariant: armed no later than the earliest pending `latest`; the
  interrupt re-arms via `program`); amd64 saves with XSAVEOPT; the heap's
  double-free walk runs only for an object still poisoned;
  `UserAspace.covers` binary-searches; `ObjectWait.one` returns at once
  if the signals are already set. Channel and port default rights are
  Zircon's (no DUPLICATE; ports no WAIT). -O was worse than -Osize.

## Instructions per operation (`vx icount`)

Timing is judged on the board (`vx bench`); to judge a change to the
kernel's code before and after, with no board and on any host, `vx icount`
counts instructions under QEMU's TCG (vx-icount(1), icount(8)).

- **What runs.** `esp-icount` (arm64; the release tree's, and the debug
  tree's for `boot-icount`) is the loader, the kernel and a bootfs holding
  `bin/icount` alone (`user/icount`, Embedded Swift over the floor), started
  as `userboot.next`. The kernel runs no self-tests and the command line has
  no `croi.debug_syscalls=`, so the paths counted are production's. The
  release kernel is the one measured: a debug one counts its own checks.
- **Marks.** Swift has no inline assembly, so `user/icount/mark.c` (C, its
  header says why) is the one function the program calls just outside each
  timed loop. It runs `hint #0x7f`, an unallocated hint that executes as a
  NOP. `tools/icount/insn.c`, a TCG plugin built with the host's `cc`
  (QEMU's plugin API is C; Homebrew's QEMU has the header and no plugins),
  counts every instruction by address (top bit set: the kernel, EL1; clear:
  user space, EL0) and prints `CROIINSN <vcpu> <user> <kernel>` to QEMU's log
  at each mark executed in user space. A loop is the difference of two marks
  over its operations. The program prints `ICOUNT <id> <rep> <n>` for each
  loop afterwards, outside the marks, and the parse in
  `tools/bench/lib/Icount.swift` pairs the two streams in order, failing if
  the numbers of marks and loops disagree.
- **Workloads**: A1 the null call, A2 a call number nothing answers, A3
  `object_get_info`, A4 handle duplicate and close, A10 to A13 the same for 8
  and 64 handles in one close call or one each, A5 and A6 `counter_add` of 1
  and 64, all in one process; then the IPC rows, which need a second one: A9
  `channel_call` round trip (the server does `port_wait`, `channel_read`,
  `channel_write`: 4 calls, 2 switches), A14 a counter doorbell round trip,
  A14r a ring doorbell round trip. The server is `icount server`: the same
  program started again from bootfs (`user/icount/Spawn.swift`, with
  userboot's loader, `user/lib/loader`), its handles `PA_USER0` entries in the
  processargs message, one port and one binding for each row. The plugin
  counts the whole CPU, so these rows include the server's user and kernel
  instructions. Each runs five repetitions per boot, after one checked run.
- **Statistic.** The lowest repetition over all boots. TCG without `-icount`
  delivers the timer's interrupt by the host's clock, so a loop may count its
  handler: that only adds, so the lowest is the operation's own cost, and
  the table's spread (highest less lowest) says how far the others went.
  The longer loops (A12, A13) catch an interrupt most often.
- **Limits.** A count is not time: every instruction counts once, a cache
  miss or a TLB walk counts nothing, and TCG doesn't model either. Two
  trees' counts are comparable (`--compare REF`, whose kernel and loader
  come from REF's `esp-release` with this tree's bench on top), but a
  change that trades instructions for memory traffic will look better here
  than on the board. User counts include the loop and the code the program
  inlines of the floor, so they differ from a C bench's; the kernel column is
  what is comparable across benches. The marks are arm64's (-smp 1, vCPU
  0): amd64 and rv64 have no plugin run, and nothing that needs a second
  process (channel calls, doorbells, rings) or a profile by function is
  measured yet. A history of figures is `bench/history/icount-arm64.tsv`
  (`--record`, counts); no budget judges them.
- **Attribution** (`vx icount --attribute ID`). A second plugin,
  `tools/icount/profile.c`, counts each kernel instruction executed inside
  one workload's loops, by address, in a table in the plugin (a line for each
  distinct address, a column for each repetition; the loops are named by
  position, `icountLoopRange`, so the bench's order and the table of workloads
  must agree, which the command checks against the console). A callback runs
  for every kernel instruction, so the boot takes 15 to 30 seconds. The host
  (`tools/bench/lib/IcountAttribution.swift`) takes the repetition with the
  fewest instructions, subtracts the slide the kernel logs on its
  `kaslr: image ..., link ...` line, and maps each address to the last text
  symbol below it in `kernel.elf` (`llvm-nm`, names through `swift-demangle`,
  both from the toolchain in the build's cache). Machine-outlined fragments
  (`OUTLINED_FUNCTION_<n>`, one name in many files) are one row. The
  count at a function's first address is its calls per operation, and at
  `exception_common_user` and at the dispatcher the kernel entries and system
  calls per operation. The total equals the table's kernel figure for the
  workload, but for the interrupts of the other boot. A symbol covers the
  bytes up to the next one, so a function that lacks a symbol of its own is
  counted under the one before it. A9, A14 and A14r move with preemption (A14r
  the most, 5.7k to 6.2k kernel instructions a round trip between boots: how
  often the server is asleep when the doorbell rings).

## What each call has been seen to return

A debug kernel notes, per system call, which results it has returned
(`SyscallStatuses`, Tests/Stages.swift) and prints the set after the user
suites. The ctest `syscall-statuses` compares boot-smoke's report with
`tests/syscall-statuses/<arch>.txt` and fails on a result not listed
there; its output (`ctest -V`) also lists the calls the suites don't
reach. After a meant change, run `cmake/CheckSyscallStatuses.cmake` with
`-DUPDATE=1`.

The lists are what was observed at the time, so they catch a change of
behaviour, not behaviour that was already wrong. What they don't see:

- a different one of a call's listed statuses coming back (the user
  suites' own assertions are the check for that);
- the per-item statuses batch calls write to user memory (handle_close,
  handle_duplicate, object_bind, port_queue and the like);
- calls that don't return (thread_exit, process_exit), and test (6),
  whose results are values;
- calls made after the report (userboot's and bin/m2's).

Which of two errors wins, and how far a batch goes, are checked by
`PrecedenceChecks` (user/test/swift/PrecedenceSuite.swift, run with the
objects suite) for handles, ports and binding, channels and tasks. Other
calls' orderings aren't pinned.

## The frozen ABI facts

`kernel/tests/Abi/facts-<arch>.txt` lists every constant, structure size,
alignment, field offset and field size of the headers user space sees
(syscall.h, the CroiAbi module and lib/ring/ring.h). `theAbiOnlyGrows`
(`swift test`) has clang compute them again and fails on a line that no
longer holds, and on a declaration not listed; `CROI_ABI_ADD=1` appends
the new ones, and never changes or removes one.

Not in the headers, so not frozen there: which argument of a call means
what (and the packing, such as vmar_map's handle | options << 32), how a
handle value is made up, the numbers the vDSO's header.S writes, and the
signedness of a field.

The freeze pins the C side only. Several handlers read items with their
own sizes and offsets rather than the imported types (object_bind,
handle_duplicate, channel_read and _write, vmar_map and the vmar ranges,
the counter_add items, port packets): a change there passes this test, and
only the user suites can catch it. A rewrite of one should decode through
the C type, or check its numbers against the header in AbiTests.
