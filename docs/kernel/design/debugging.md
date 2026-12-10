# Debugging user processes

Suspension, process memory, debugger exception channels, single-step and hardware breakpoints. Part of croi's design notes (index in CLAUDE.md).

## Suspension and process memory (K13g part 1)

Suspension and process memory, K13g part 1 (Kernel/Object/Debug.swift,
User/DebugSyscalls.swift, syscalls 230-232; task.h):
- task_suspend (232; Zircon's task_suspend_token too): WRITE on a thread
  or process (not the caller's own: NOT_SUPPORTED; others WRONG_TYPE),
  a token (type 27, TRANSFER | INSPECT) that resumes it when closed.
  `ThreadObject.suspendCount` (atomic); the scheduler thread's
  `suspendPending` makes `UserTraps.leaving` (and the first entry) park it
  on `suspendQueue` until the count is 0 or it is killed, `suspended` and
  the SUSPENDED / RUNNING signals (1 << 5 / 1 << 4) meanwhile; ZX_INFO_
  THREAD says SUSPENDED; thread_read/write_state work on its stack-top
  frame. A process counts once and suspends each thread; threads started
  meanwhile start suspended.
- Blocked threads: Zircon wakes interruptible waits with INTR_RETRY and the
  vDSO re-issues the call; croi's programs call the kernel directly, so
  the kernel restarts: `Syscalls.restartable` (port_wait and
  futex_wait; V1 cut the others, D21, D23, D25, D29 and D37; a fault's
  pager wait is taken again) marks
  `Thread.restart` `.allowed`;
  `TaskLife.requestSuspend` ends such a wait (`.again`), and
  dispatch leaves the result unwritten and rewinds the PC over the syscall
  (`ExceptionFrame.restartSyscall`: amd64 rip - 2, arm64 elr - 4, rv64 sepc
  not yet advanced). A pager wait under a user page fault is left the
  same way (the fault is taken again). Other waits (channel_call,
  exceptions) suspend when they end.
- process_read_memory (230; READ | WRITE) / process_write_memory (231;
  WRITE; `croi.debug_syscalls=on`, implied by any croi.test=, else
  NOT_SUPPORTED): within the one mapping at the address (NOT_FOUND
  otherwise), clamped, OUT_OF_RANGE for nothing; pager pages waited for;
  writing a mapping that isn't writable first gives it a private snapshot
  child (`UserAspacePointer.privatize`, Zircon's ForceWritable), the vDSO
  refused; executable code written is synced for instruction fetch.
- Mode 17's `debugging`.

The logic of suspending, resuming and killing is `lib/tasklife`
(`TaskLife.swift`), generic over a world: the kernel's is `KernelTasks`
(Object/Debug.swift), and `TaskLifeCheckTests` (`swift test`) runs the
same file on the model checker. It holds that:

- a thread's count and its runner's mark change together, under the
  object's lock;
- the way out reads the suspend mark again after parking, masked;
- the first entry to user mode ends in the way out;
- `suspended` and the SUSPENDED / RUNNING signals change together, under
  the object's lock, and a park ends only if the count is still 0 there;
- a suspension asked for before a restartable wait begins ends it, as one
  arriving during it does;
- a thread's count is its own tokens, and one more while its process has
  any (`ThreadObject.heldByProcess`), whether the process was suspended
  before or after the thread was created or started.

A call that has done something others can see can't be made again: a
`port_wait` that has taken a packet would lose it, and one whose exception
a handler has been offered would raise it twice.

## Debugger channels (K13g part 2)

Debugger channels, K13g part 2 (Kernel/Object/Exception.swift; task.h):
- task_create_exception_channel in Zircon's order: options (DEBUGGER 1),
  NEW_CHANNEL policy, INSPECT | DUPLICATE | TRANSFER | MANAGE_THREAD,
  a thread's debugger INVALID_ARGS, non-tasks WRONG_TYPE, a job or process
  without ENUMERATE ACCESS_DENIED; the user end TRANSFER | WAIT | READ. A
  process's debugger channel (`ProcessObject.debugChannel`, one:
  ALREADY_BOUND while open) or a job's (`debugChannels`, up to 32, closed
  ones pruned).
- Routing (`Exceptions.raise` / `deliver`, a `Handlers` list of channel
  and type): architectural and policy exceptions go to the process's
  debugger, the thread's, the process's channel, the debugger again if it
  set ZX_PROP_EXCEPTION_STRATEGY (18) to SECOND_CHANCE (debugger
  exceptions only, else BAD_STATE), then each job's. Synthetic
  (`raiseSynthetic`): PROCESS_STARTING to every job debugger up from the
  job (the initial thread, `startsProcess`), THREAD_STARTING to the process
  debugger with a frame of the entry registers it may change (read back
  before entering user mode: pc, sp, three arguments), THREAD_EXITING
  with no registers (state NOT_SUPPORTED) to each handler, the reply
  ignored.
- While an exception is offered the thread keeps its report (`inException`,
  `exceptionReport`): ZX_INFO_THREAD_EXCEPTION_REPORT (11 | 1 << 28, V1
  11), croi_exception_report_t with Zircon's arch part (amd64 vector,
  error code, cr2; arm64 ESR, FAR; rv64 scause, stval); THREAD info gives
  the channel type. ZX_INFO_PROCESS DEBUGGER_ATTACHED and ZX_INFO_JOB
  debugger_attached while a debugger channel is open.
- process_exit kills every thread, the caller too (as Zircon does): the
  interrupt sets the caller's killPending, so its THREAD_EXITING doesn't
  wait for a debugger (a process that was its own debugger hung there).
  Nothing spares a caller any more.
- A thread's debug state written at THREAD_STARTING is loaded at its first
  switch-in: HardwareDebug.switchTo loads it for any user thread, not
  only one already in its address space. A single-step set there isn't
  armed (the entry frame carries no SPSR.SS/TF): known gap.
- Exception channels are taken under the task's lock (`Handlers.take(channelOf:)`)
  so a channel replaced meanwhile isn't freed under raise.
- thread_raise_exception (236, K14d) offered ZX_EXCP_USER to every job
  debugger up the tree; V1 cut it (D30, objects.md). Walking a job's
  debugger list (PROCESS_STARTING, an attach) prunes closed channels.
- The objects suite's `jobDebuggers`: two job debuggers see a new
  process's PROCESS_STARTING in turn (its thread waits in the
  exception, then is killed there), and closed ones no longer count as
  attached.
- Mode 17's `debugger`: our own process's debugger sees a thread start
  (registers) and exit, a breakpoint with a second chance.
- Post-mortem freeze (Todhchai requirement 19) is user space's, as on
  Fuchsia (its crash service's "Limbo"): a crashed thread stays in its
  exception while a handler holds the exception handle; its registers,
  exception report and the process's memory can be read, the handle can
  move over a channel to a debugger, and the thread stays frozen until
  its holder resumes or ends it. Mode 17's `postmortem` checks the flow.

## Single-step and hardware breakpoints (K13g part 3)

Single-step and hardware breakpoints, K13g part 3 (Kernel/Object/HardwareDebug.swift,
cpu.S `arch_debug_*`; task.h):
- thread_read/write_state kinds DEBUG_REGS (4, croi_thread_state_debug_
  regs_t per arch) and SINGLE_STEP (5, u32 0/1), on a stopped thread
  (suspended or in an exception); writes need debugging syscalls (Zircon's
  bit test gates both). A thread's state is `Thread.debugState` (heap
  DebugState from its first write), loaded at a switch to it and cleared
  at a switch to one without (`cpus[].debugLoaded`).
- amd64: TF in the frame's RFLAGS (stays until cleared); DR0-3 (0 or user
  addresses), DR6 (user bits B0-3, BD, BS, BT) and DR7 (L/G0-3, RW/LEN;
  LE/GE/bit 10 forced). A user #DB is HW_BREAKPOINT with DR6 saved for the
  debugger and reset; a kernel #DB (a user watchpoint hit by a user copy)
  is ignored.
- arm64: MDSCR_EL1.SS per thread plus SPSR.SS in the frame (one
  instruction per write, Zircon's); breakpoint and watchpoint pairs up to
  ID_AA64DFR0_EL1's counts, EL0 only (control registers rebuilt from
  their E bit), MDSCR_EL1.MDE while any is enabled; EC 0x30/0x32/0x34 from
  EL0 are HW_BREAKPOINT, a watchpoint's FAR/ESR saved. The OS lock (set at
  reset, it disables debug exceptions) is cleared on every CPU.
- rv64: single-step NOT_SUPPORTED, debug registers a u32 written and
  ignored (Zircon's).
- Mode 17's `stepping`: from a software breakpoint, one stepped
  instruction and a hardware breakpoint on a function (QEMU TCG delivers
  both on amd64 and arm64).

## Crash records (D191)

The post-mortem freeze above is user space's, and crashd (`services/crashd`)
is the user space that does it: it holds the exception channel of the
launcher's job, so a thread's unhandled exception is offered to it after
every nearer handler. For each it suspends the process's other threads
(`task_suspend`), reads every thread's registers (`thread_read_state`),
the report (`CROI_INFO_THREAD_EXCEPTION_REPORT`), the frame chain
(`process_read_memory` along the frame pointers, plus the link register for
a leaf function) and the mappings, writes `/data/crash/<n>`, and keeps the
exception handle for 30 seconds. No kernel mechanism was added for it.

- Exercised paths: the exception channel on a job with no option (`Exception.
  channel`), `exception_get_thread`, setting `CROI_PROP_EXCEPTION_STATE` to
  TRY_NEXT before the handle closes, `task_suspend` on a process with a thread
  in an exception, `thread_read_state` on a suspended thread, which fails
  `BAD_STATE` until the suspension has taken (crashd retries 5 times, 5 ms
  apart), and `ZX_INFO_PROCESS`'s DEBUGGER_ATTACHED, which it polls (250 ms,
  only while it holds a process) to tell a debugger from a hold's end.
- A crashed thread in the exception reads `BLOCKED_EXCEPTION`
  (`0x0103`); proc(4) shows a process with one as `Broken`.
- The bounds (merge window, at most 4 holds, 32 records and 4 MiB) are
  `CrashPolicy`'s, pure and host-tested.
- A crash inside crashd isn't held (its own thread is the one that
  faulted), and one while crashd isn't running is killed as it always was.
- Tests: `boot-crash` (services/crashd/tests/boot-crash.sh) crashes
  `bin/crash-victim` through the cpu image and reads the record, `/proc` and
  `/crash/status`.
