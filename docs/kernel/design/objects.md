# Kernel objects and syscalls

Handles, waits, ports, tasks, IPC, synchronization and the other object types, mostly Zircon's ABI. Part of croi's design notes (index in CLAUDE.md).

## Kernel objects (K5)

Kernel objects (K5, Kernel/Object/; Zircon's status codes, rights,
signals and object types, so the ABI matches):
- Every object record starts with an `ObjectHeader` (type, koid from 1024,
  signals, observers, lock, atomic refcount); `ObjectPointer` reaches it,
  `Objects.destroy` frees by type. `ObjectRef` (~Copyable) is a
  reference held by kernel code; handles hold one each.
  The `…Pointer` names for an object's own type are
  `ObjectRecord<…Object>`, and for other heap records `Record<…>`
  (KernelObject.swift): unowned views, with a record's methods in
  `extension Record where Pointee == …`. `SlotPointer`, `TimerNodePointer`
  and the IOMMU unit pointers are still their own structs.
- `HandleTable` (per process from K7): slots of (object, rights); a value
  is slot + 8-bit generation + Zircon's fixed low bits, so stale handles
  fail. get (bad handle, wrong type, access denied, in that order),
  duplicate/replace (rights subset or sameRights; replace is
  handle_duplicate with CONSUME since D34, and handle_duplicate takes an
  array since D39), close (cancels waits through the handle). `HandleTable.withBorrowed` for threads sharing one.
  The logic is `lib/handletable` (`HandleLife.swift`), generic over a
  world: the kernel's is `KernelHandles`, and `HandleLifeCheckTests`
  (`swift test`) runs the same file on the model checker. Replace and the
  move of process_start's handle are each one step (the move under both
  tables' locks, taken in address order): of calls using a handle up, one
  gets it, and one that fails has added nothing.
  A table that can't grow fails the call with NO_MEMORY (it panicked).
  Duplicate is one step too, so an object whose last handle has gone is
  never given another; a handle taken for a channel write counts until the
  message does.
- Waiting: observers on an object's list; `updateSignals` runs them under
  the object lock. Since V1 (D23) a port is the one wait: the observers
  are object_bind's bindings, dropped when the handle they were bound
  through closes. `ObjectWait.one/many` went with object_wait_one/many,
  and the thread waits (`WaitState`) with counter_wait (D25). Ports (`PortObject`):
  FIFO of `PortPacket` (zx_port_packet_t layout), `Ports.queue/wait/
  cancel`; `Observers.waitAsync` is one-shot with EDGE and TIMESTAMP,
  its packet allocated at registration. Lock order: object -> scheduler
  -> port packets (object locks may be held while taking the scheduler
  lock; nothing takes them under it).
  A memory account's lock comes before both: its PRESSURE source is fired
  under it, which queues a packet and wakes a reader. So nothing charges or
  uncharges under the scheduler lock or a port's packets lock.
- `PacketSource`: kernel events reporting to a port with one owned,
  coalescing packet (count): budget overruns (ext 3,
  `SchedContext.bindOverrunPort`, fired under the scheduler lock) and
  memory pressure (ext 6, `MemoryAccount.bindPressurePort`).
- `VmoObject` (default rights as ZX_DEFAULT_VMO_RIGHTS; `forMapping`
  needs map plus read/write/execute per access). `ResourceObject`: root
  (made at boot) mints system resources; the tracing one (base 14, as
  Zircon) gates `TraceControl` (start, stop, rewind, mark, rings as
  read/map-only VMO handles). The GPU priority one (base 18, croi's, D198) is the right to a
  GPU group of high or realtime priority: the launcher makes it for the
  manifest that says `gpupriority`, and mali(3) asks the kernel what a
  handle is (`CROI_INFO_RESOURCE`) before it grants a context the
  priority.

## Processes (K7a)

Processes (K7a, Kernel/Object/Process.swift, include/task.h, syscalls
60-74 in User/TaskSyscalls.swift):
- Job (17), process (1), thread (2) and VMAR (18) objects, Zircon's
  rights and TERMINATED signal. A root job at boot. A process owns its
  `UserAspace` (the vDSO mapped at creation) and `HandleTable`; threads'
  syscalls use the process's table. Its first thread gets the transferred
  handle, arg2 and the vDSO base in the first three argument registers
  (`arch_enter_user` takes three); a C entry on amd64 needs a call-aligned
  stack (crt-style stub, or start sp at top - 8).
- Each user scheduler thread holds a reference to its thread object
  (`Thread.object`), which holds the process. The last running thread
  tears the process down from its own context: `setAspace(nil)`, close
  every handle (so a process holding its own handle still dies), wait
  until earlier exiters have left the address space, destroy it. A
  process whose threads never ran is torn down by its last reference.
- Kill (`task_kill`, process_exit, a fault until K7d's exceptions):
  `Scheduler.interrupt` marks the thread; interruptible waits (syscall
  waits: port, futex and interrupt waits: `block(interruptible: true)`) end
  with `.interrupted`, a running thread is preempted, and every return to
  user mode (`UserTraps.leaving`) exits a marked thread. Return codes
  -1024 (killed), -1026 (policy) and -1028 (exception), Zircon's. Kernel-only waits stay
  uninterruptible.
- A job's children and a process's threads are non-owning lists (an
  object's destroy takes it out under the parent's lock): anything that
  walks one and uses an entry after the lock drops takes a reference
  with `tryRetain` under it. kill(process:) didn't, and a job kill
  (Todhchai's shutdown, ~3 boots in 20 one afternoon) locked a thread
  object freed meanwhile: its poisoned lock word spun forever. SpinLock
  now panics on a holder that isn't a CPU.
- VMARs wrap K4 regions (`UserAspace.withView`); vmar_allocate and
  vmar_map_view pack handle | options << 32 into one register (six
  argument registers); vmar_map, vmar_unmap and vmar_protect take items
  since D42. A dead address space refuses operations under its lock
  (`VmError.dead`). User code has `croi_syscall6`.
  `vmar_unmap_handle_close_thread_exit` (75) is a syscall (Zircon's is
  vDSO code): `Syscalls.run` exits the thread after the handle-table
  borrow ends, so no frame holds a reference; a failed close raises an
  undefined-instruction exception (Zircon's vDSO traps).
- User TLS (`Thread.tls`/`gs`, switched in `switchUserTls`): amd64 FS
  and user GS bases only through object_set/get_property REGISTER_FS/GS
  (4/2; the calling thread's own handle, canonical; CR4.FSGSBASE stays
  off, so the record is the truth and a per-CPU cache skips unchanged
  WRMSRs); arm64 TPIDR_EL0 saved and restored per user thread; rv64 tp
  is in the frame. thread_read/write_state carry them.
- `vmo_create` rounds sizes up to a page (Zircon's RoundSize); size 0
  makes a zero-size VMO, as Zircon's (since K9a).
- `object_get_child` (78, K15d; Zircon's, for Todhchai's Inspector,
  `Processes.child`): a job's child job or process, or a process's
  thread, by koid. ENUMERATE on the parent, SAME_RIGHTS (exactly) for the
  parent handle's rights or a subset of them (else ACCESS_DENIED), a koid
  not a live child NOT_FOUND (dead threads and processes stay listed
  until their last reference, so they are filtered: Zircon drops them
  at exit), other parents WRONG_TYPE. Mode 17's checks 746-751.
- Lock order: job -> process -> thread object -> scheduler.

A binding ends with the handle it was made through. A close that ran
between a binding's lookup and its registration found nothing to cancel, so
the maker looks again afterwards (`lib/portlife/BindLife.swift`, which
`BindLifeCheckTests` runs on the model checker): without that, a binding
outlived its handle, and one made through an object's only handle panicked
the kernel when the object went.

A persistent binding or kernel event owns one packet, counting the events
since it was last read. Its port's packets lock guards the packet, the count
and whether it is queued (`lib/portlife/PacketLife.swift`), so an event is
in the packet a reader copies or in the next one. When a lock of the
source's own guarded the count, an event arriving as the packet was read was
counted into it and then zeroed: a doorbell rung then was never heard.

## Channels (K7b)

A pair's queues, READABLE and the delivery of replies are
`lib/channellife/ChannelLife.swift`, which `ChannelLifeCheckTests` runs on
the model checker: a reader that drained to SHOULD_WAIT is woken by any
later write, and closing an end (`close`) loses no message, refuses
writes after it and ends each waiting call once. Donating to a call's
reader stays in Channel.swift, outside the model.

Channels (K7b, Kernel/Object/Channel.swift, include/ipc.h, syscalls 80-86
in User/IpcSyscalls.swift; object_get_info's topics, 86, are in
User/InfoTopics.swift):
- Channel (4) endpoints share a `PeerShared` (lock,
  channel id = smaller koid); peers link without references and reach
  each other with `ObjectPointer.tryRetain`. Messages (bytes up to 64
  KiB, up to 64 handles) are one heap block owning a reference per
  handle. One too big for the heap's largest slab class (2 KiB, header
  and handles included) keeps its bytes in single PMM pages listed in
  that block, as Zircon's BufferChain does: the heap would take
  contiguous pages, which the PMM finds by scanning up through every
  page in use with interrupts masked, half of fs's CPU in tree_walk on
  the Orange Pi 6 Plus (D127). As in Zircon, write and call consume every listed handle
  whether or not they succeed (`build` takes each out of the table,
  closing the bad ones, first error wins: TRANSFER, not the channel
  itself, a repeat finds BAD_HANDLE), unless the list can't be read. An
  endpoint closes at its last handle (`Objects.lastHandleClosed`, as
  Zircon's on_zero_handles), though a call waiting through it holds its
  record: the peer shows PEER_CLOSED, the peer's calls waiting for this
  end's reply end PEER_CLOSED, and calls made through this end end
  CANCELED. Its record's destroy closes it if no handle did, then frees
  the unread messages outside the lock. READABLE/WRITABLE/PEER_CLOSED are
  object signals, so bindings see them. Eventpairs were cut in V1 (D23).
- `channel_call`: the kernel writes a txid (high bit set) into the first
  four bytes; a write whose txid matches a pending call on the peer goes
  straight to that caller. Ext 2 donation: the thread that reads a call
  becomes the owner of the caller's call-record queue
  (`Scheduler.setOwner`, refused if it would close a cycle) once the
  request is delivered to it (not when MAY_DISCARD drops it, or a fault
  copying it out loses it), so K3b
  inheritance lends it the caller's profile until the reply; an exiting
  thread drops what it owns (`dropOwnership`). channel_read and
  channel_write take arrays of items since D41.
- `ipc` trace: CHANNEL_WRITE/READ and DONATE records carry
  `croi_flow_id(channel id, txid)` (ipc.h, splitmix64 finalizer), which
  user space computes from `object_get_info(HANDLE_BASIC)` koids and the
  txid, so a call and its reply share one flow.
- Test-only syscall 6 (`TestHooks.profile`; NOT_SUPPORTED unless
  any `croi.test=` or `croi.debug_syscalls=on`, since review round 1: its
  hooks reboot, evict and sign with the kernel's key): bind to / report a deadline
  context a self-test provides, until profiles are objects. Since D35 it
  is the one test call, CROI_SYS_TEST: op 14 (CROI_TEST_REPORT) hands
  the kernel's self-test a value, as test_report (5) did, and is gated
  the same way.

## Futexes and timers (K7c)

Futexes and timers (K7c, Kernel/Object/Futex.swift, syscalls 90-91 in
User/SyncSyscalls.swift; timer objects were cut in V1, below):
- Futexes keyed by (address space, user address) in a 256-bucket table
  under the scheduler lock, which is the futex lock: a wait reads the
  word with `UserCopy.wordNoPageIn` (PerCpu.noPageIn: a fault goes to
  recovery; the wait drops the lock, pages it in and retries), compares
  and blocks under it. Records are allocated outside the lock and retire
  when no waiter refers to them (`users`: a woken waiter hasn't run yet
  when its waker returns), the queue is empty and nobody owns them.
  Owners use K7b's `setOwner` (a cycle leaves the futex unowned); wake
  clears the owner. `futex` trace records. V1 cut futex_requeue,
  wake_single_owner and get_owner (D22): todhchai's Lock and pthreads use
  wait and wake only, and with no requeue a waiter's record is the one
  it blocked on (`Thread.futex` went). Futexes are keyed by address
  space, so futex_wake and an ownerless futex_wait skip the handle table
  (`Syscalls.run`; V1, D26): a thread with no handles can sleep on one.
  Tests: the Swift `futex` suite
  (wait's refusals, a wake's count, an owner on a deadline waiter's
  profile); runSuites checks no record is left.
- Out-pointer checks (`Syscalls.check`) ask the address space whether
  writable mappings cover the range (`UserAspace.covers`): nothing is
  read or written, so any size works and a concurrent user write isn't
  clobbered; the copy out still recovers from faults. K14m: a thread
  caches the two mappings its last checks found, the one before kept
  (`Thread.coverStart/End` and `...Before`: a call that checks its stack and a
  buffer in turn would replace one with the other every time, and `channel_call`'s
  round trip took the address space's lock four times) with
  the address space's `mapGeneration` (bumped under its lock at every
  change to `mappings`), and a check inside it with the generation
  unchanged skips the lock.
- Timer objects (22) were cut in V1 (D25; "Sleeps, timers and counter
  waits" below). The hook their last handle's close used stays:
  `Objects.lastHandleClosed`, Zircon's on_zero_handles, run from
  `HandleTable.close`, a freed message's handles and `releaseTaken`,
  never under an object or scheduler lock;
  a CONSUME duplicate (handle_replace until D34) adds the new handle before closing the old so the count
  never passes through 0. It is one switch by type: a channel closes, a
  port cancels the bindings to it.

## Exceptions and job policy (K7d)

Exceptions and job policy (K7d, Kernel/Object/Exception.swift, task.h,
syscalls 100-107 in User/ExceptionSyscalls.swift):
- A user fault or exception (`UserTraps.offer`, typed per arch by
  `ExceptionFrame.exceptionType`) is offered to the thread's, process's,
  then each job's exception channel up the tree. The kernel keeps its
  end of each (`task_create_exception_channel`; ALREADY_BOUND while the
  user end is open); a message is croi_exception_info_t plus a handle to
  an exception object (29). The faulting thread waits (interruptibly)
  until the object's last reference goes, then: HANDLED resumes it with
  whatever `thread_write_state` put in its frame (`ThreadObject.
  exceptionFrame`, general registers only while in an exception),
  THREAD_EXIT ends it, TRY_NEXT moves on; unhandled kills the process
  (-1028). amd64 #BP's IDT gate is DPL 3 so a user int3 is a breakpoint.
- Job policy (`Policy`): an action per ZX_POL condition in each job,
  copied to child jobs at creation, settable only while the job has no
  children (ABSOLUTE refuses conflicts, RELATIVE skips them; NEW_ANY
  expands to every NEW_*). Creation syscalls check NEW_*; a BAD_HANDLE
  result checks BAD_HANDLE, and so does each item of a batched call
  (handle_duplicate, port_queue, counter_add, interrupt_ack, channel_read
  and channel_write, vmar_map, vmar_unmap and vmar_protect, object_bind)
  that names a handle the caller lacks, once for the item. KILL marks the process killed and lets the
  syscall unwind (Swift frames hold references) before the thread exits
  on its way out; *_EXCEPTION raise POLICY_ERROR first.
- Not yet: SError delivery to the faulting process. (Debugger channels
  and exception reports came in K13g.)

## Counters (K10a)

Counters, K10a (Kernel/Object/Counter.swift, User/CounterSyscalls.swift,
include/counter.h, syscalls 160-162):
- Zircon's counter (type 34; create, add, read; POSITIVE / NON_POSITIVE;
  add needs READ and WRITE, OUT_OF_RANGE on overflow) plus croi's waits
  at a value, object_bind VALUE (was `counter_wait_async(counter, port,
  key, value)` until V1; one packet of type 0x82: target, value reached,
  time), needing WAIT and READ. counter_write and counter_wait were cut
  in V1 (D25): an add of the difference, and a port.
- A value binding is an observer with a threshold (`Observer.byValue`,
  `atValue`): `Observers.notify` fires it when the counter's value
  reaches it, so registration, cancellation on handle close, port_cancel
  and port delivery are the signal bindings'.
- A counter with a deadline profile (K10c, ext 5) lends it to
  the thread each of its packets wakes: `notify` passes `lend(of:)` to
  `Ports.enqueue`, which wakes the port's first waiter with
  `Scheduler.wakeOne(lending:)`. A packet queued with no thread waiting
  lends nothing, as a counter_wait whose value was already reached did.
- Budget `counter.wake_median` (m2, as port wake): counter_add's entry on
  CPU 1 to port_wait's exit on CPU 2, through a CHANGE binding (the
  doorbell; limit 2 µs). Until D25 it was counter_wait's exit, KVM ~1.6
  µs.
- Tests: the Swift `counters` suite (Zircon's semantics, rights, VALUE
  bindings, the lent deadline), moved from boot test mode 14 and mode
  16's lending check.

## Executable VMOs (K13b)

- `vmo_replace_as_executable(vmo, vmex, out)` (49): the vmex must be the
  VMEX system resource (base 1) or root; the new handle has the old
  rights plus EXECUTE; the old handle is gone either way (Zircon's).
- The Swift `vmo` suite (`VmoSuite.executable`).

## FIFOs, sockets and streams: cut in V1 (D21)

croi had Zircon's FIFOs (K13b), sockets and streams (K13c), with their
info topics, properties, policy conditions and the MANAGE_SOCKET right.
V1 cut all fifteen calls: the one ring format replaces FIFOs and
sockets, and a mapping replaces a stream. What streams kept on the VMO
stays, as the VMO's content size (memory.md, "Content size").

## Events, signals and waits: cut in V1 (D23)

croi had Zircon's events (30), eventpairs (84), object_signal (20),
object_signal_peer (85), object_wait_one (21) and object_wait_many
(210), with the user signals (bits 24-31), the SIGNAL_PEER right, the
NEW_EVENT and NEW_EVENTPAIR policy conditions, the HANDLE_CLOSED signal
of a canceled wait and the BLOCKED_WAIT_MANY thread state. V1 cut all
six calls: a counter is the event a user drives (POSITIVE and
NON_POSITIVE are its signals, CHANGE its doorbell), a ring's peer death
is its negotiating channel's PEER_CLOSED, and a port is the one wait
(object_bind, then port_wait).
- Event objects stayed, made by the kernel only, for system_get_event's
  memory pressure events and the kernel self-tests, until D31 cut that
  call; the self-tests now signal counters.
- Tests: the Swift `objects` suite (signals through a port, handles,
  user packets) and `channel` suite (endpoints, handles in messages,
  refusals, a closed peer, messages either side of the paged size and of
  page ends), moved from usertest.c's modes 0 and 7.
  usertest.c's `wait_for` is a ONCE binding on a port of its own,
  cancelled if it times out (a pending binding holds its port).

## Sleeps, timers and counter waits: cut in V1 (D25)

croi had Zircon's nanosleep (4), timer objects (95-97; type 22, with
the center/early/late slack policies and the NEW_TIMER policy
condition), counter_write (163) and croi's counter_wait (164), with the
thread waits behind it (`WaitState`, `Observer.Kind.wait`,
`Thread.waitState`). V1 cut all six calls:
- A sleep is a `port_wait` with a deadline on a port nothing is bound
  to. A timer is the deadline an event loop passes to its `port_wait`,
  the earliest it has (principle 10: a leeway lets the wait run late,
  never early, and a deadline thread gets none).
- A value is set by adding the difference; a wait at a value is a VALUE
  binding; a counter's lent deadline reaches the thread its packet wakes
  (Counters, above).
- Tests: the `counters` suite; the bind suite's leeway check took the
  zero-slack check of mode 8, which went with its timers. usertest.c's
  sleeps go through `sleep_until` (a port of its own each time: the
  program has no writable data) and its value waits through
  `wait_value` (a VALUE binding on a port of its own, cancelled if it
  times out).

## Clocks: cut in V1 (D26)

croi had Zircon's clock objects (K13f; type 30): clock_create, read,
get_details and update (216-219), vmar_map_clock (77) with its
INFO_CLOCK_MAPPED_SIZE topic, and the PA_CLOCK_UTC startup handle,
which nothing handed out; and Zircon's clock_get_monotonic syscall (3).
V1 cut all six calls:
- Monotonic time is the vDSO's `clock_monotonic` (user.md, "vDSO"),
  which reads the counter through the time page with no syscall. The
  runtime's `croi_clock_monotonic` calls it; m2, userboot and the
  suites read the time through it.
- UTC will be the time service's: it publishes UTC in a read-only
  seqlock VMO it hands each process at start (syscall-audit.md §4). No
  UTC source exists yet, so nothing is lost.
- usertest.c reads the vDSO too. It has no writable data, so a process
  mode finds the vDSO's base in its startup block (`now_ns`), and a
  child in its start argument (`vdso_now`). Mode 2 checks the vDSO's
  clock against a futex_wait deadline, and mode 3 sleeps with
  futex_wait timeouts. Neither has handles, so a futex_wait with no
  owner and a futex_wake skip the handle table (Futexes, above). Mode 4
  spins until the kernel sets a word on its stack, since a sample in
  the vDSO would count as foreign.
- Tests: the Swift `time` suite (the vDSO clock never goes back; a
  CHANGE packet's kernel timestamp falls between two vDSO readings,
  which is mode 2's old comparison with the syscall). Mode 17's
  `clocks` went with the clock objects.

## Display timelines: cut in V1 (D27)

croi had display timelines (K10b, Todhchai ext 1; type 48, under the
display system resource, base 16): a vblank count, driven by
timeline_advance or synthesized from the time on the GOP framebuffer,
waited on with the counter calls, its vblank times on a read-only
seqlock page (timeline_get_page), and timeline_set_period. Ext 10's
ALIGN_TIMELINE option of object_set_profile started a deadline thread's
periods on its vblanks (`vblankGrid`). V1 cut all four calls (170-173)
and the option:
- A driven display's vblank is a counter its IRQ thread adds to. A
  counter with Radharc's deadline profile lends it to the thread it
  wakes, whose period starts at that wakeup (Counters, above).
- A synthetic vblank is Radharc's own: its deadline thread port_waits to
  the vblank time it computes (no leeway for a deadline thread), and its
  period starts when it wakes. m2's `timer.wake_error_p99` measures that
  path, so the `timeline.wake` budgets went with their bench.
- A counter carries a count, not a time, so the vblank time that
  present feedback reports comes from the display driver: the display
  engine's own scanout timestamp where it has one, else the vblank
  interrupt packet's timestamp (payload[0], taken when the IRQ fires).
  Never the time a counter wakes a thread, which is late by the wake
  latency the frame-timing budget is meant to catch. A synthetic vblank
  is marked as estimated.
- Tests: mode 15 went, and mode 16's alignment checks (385-388) with
  it. The counters suite's refusal of options on a counter's profile
  uses HANDOFF.

## Bring-up calls: cut in V1 (D28)

croi had two calls from before the mechanisms that replaced them:
debug_write (1, K6), a user string on the kernel console, and vmo_map
(43), a VMO mapped into the calling thread's address space "until VMARs
(K7)". V1 cut both:
- Logging is `debuglog_write`. The kernel and userboot hand every
  program a debuglog as fd 1; the runtime's stdout drops output without
  one.
- Mapping is `vmar_map`. usertest.c's process modes map thread stacks
  in their root VMAR (`map_stack`); its children, which have no VMAR
  handle, get five stacks from `make_child` and take one by index.
- The boot's assembly user test checks only that registers survive
  null syscalls (it had also printed with debug_write and timed itself
  with the clock syscall D26 cut). m2's `syscall.null` times them.
- Tests: mode 0's size and mapping checks moved to the vmo suite.

## Interrupt waits: cut in V1 (D29)

croi had Zircon's three ways past a port for interrupt objects:
interrupt_wait (143), one thread blocked on the object;
interrupt_destroy (144), which woke it CANCELED; and interrupt_trigger
(145), which fired a VIRTUAL interrupt. V1 cut all three:
- A bound port is the one way to wait. Ext 5's lent profile and
  handed-off context (K14e) now go with the packet: `sendPacket` passes
  them to `Ports.queueInterrupt`, which wakes a thread from the port
  through `Scheduler.wakeOne(lending:)` or `wakeOne(handingOff:)`. As
  before, a thread that finds the packet already queued borrows nothing.
- Closing the last handle destroys the object (it always was destroyed
  with its last reference). A port binding doesn't hold it.
- A counter is a virtual interrupt. Tests fire an object as its device
  would through test hook 13 (`TestHooks.fire`).
- Tests: usertest.c's modes 11 and 16 moved to the Swift program's
  interrupts suite, which the kernel runs on its own in their place
  (`ProgramSelfTest.runSuite`), with PCI segment 0's ECAM in its
  environment. Mode 17's idle-state check carries its deadline profile
  on the RTC's interrupt instead of a virtual one.

## thread_raise_exception: cut in V1 (D30)

thread_raise_exception (236, K14d) offered ZX_EXCP_USER, with a code
and data of the caller's, to every job debugger from its job up, each
reply ignored. Nothing raised one, so V1 cut it with
`Exceptions.raiseUser`. Job debuggers keep PROCESS_STARTING
(debugging.md).
- Tests: usertest.c's `user_exceptions` went. The objects suite's
  `jobDebuggers` keeps a job debugger delivery under test; suites get
  the root job for it (PA_JOB_DEFAULT).

## system_get_event: cut in V1 (D31)

system_get_event (235) handed out one of five kernel event objects, one
per memory level, exactly one signaled. V1 cut it and the event objects
with it (`EventObject` and the event type).
- The root account replaced it (memory.md, "Memory accounts"): a
  PRESSURE binding on it reports the memory watchdog's level, as an
  account's binding reports its own. Two levels past CRITICAL exist only
  there: IMMINENT_OUT_OF_MEMORY and OUT_OF_MEMORY.
- Userboot and the Swift suites get it as CROI_PA_ROOT_ACCOUNT; nothing
  else can reach it.
- Tests: usertest.c's checks 615–619 moved to the Swift `memory` suite.
  The kernel's object, port and resource self-tests signal counters
  where they used events.

## vmo_read and vmo_write: cut in V1 (D37)

vmo_read (41) and vmo_write (42) copied between a user buffer and a
VMO's pages through the physmap. A mapping already reaches those pages,
so V1 cut both:
- Userboot fills a misaligned segment and writes the relocations
  through a mapping of its own; m2 writes its VMO the same way.
- vmo_read's return was the only way to learn why a page couldn't be
  had. `UserAspaces.handleFault` now throws a status, and a user page
  fault's exception carries it in `synth_code` (memory.md).
- process_read_memory and process_write_memory keep the page-locked
  copy (`VmoUserCopy`, K14h).
- Tests: usertest.c's copies go through `vmo_get`/`vmo_set` (a mapping
  per copy). The checks of vmo_read's statuses, and K14h's copy race,
  moved to the vmo suite (`faultStatuses`, `copyRace`); mode 0's copies
  and the bad-pointer checks went.

## debuglog_read: cut in V1 (D38)

debuglog_read (112) copied a record out of the kernel's log for a log
object created READABLE with the debuglog resource, which kept the
reader's position and a READABLE signal. The debuglog is now the one
ring in OVERWRITE mode (user.md), so V1 cut the call, the READABLE
option and the readers list:
- Reading is holding the ring's VMO and counter. The kernel hands them
  to userboot, which passes them on with the boot data, and to the
  self-tests; the debuglog system resource (base 12) went with them.
- debuglog_create takes 0 and no options: every log object only writes.
- The kernel reads the ring with a `Ring` of its own (`DebugLog.reader`):
  the dumper, and the boot test's check of the Swift program's stdout.
- Tests: the `debuglog` suite, moved from the boot program's round trip:
  a record comes back with its sequence, koids, severity and text; a
  caught-up reader's VALUE binding at its cursor plus one fires on the
  next write; a reader lapped by 612 records resynchronises and counts
  its drops; the VMO can't be mapped writable, nor the counter added to.
  usertest.c's `log_has` reads the ring through `ring.h` (its checks need
  the stub IOMMU and VT-d), so the C ring runs on the target too.
  RingCheck covers torn slots.

## The small calls (K13e part 1)

The small calls, K13e part 1 (syscalls 210-215, since renumbered or cut;
Kernel/Object/Names.swift; ipc.h, task.h; the pinned tree's semantics):
- object_wait_many (210) was cut in V1 (D23): ports are the one wait.
- handle_close_many (211), since D33 handle_close itself (10): 0 skipped, bad values BAD_HANDLE with the rest
  still closed, 64 per chunk.
- port_cancel_key (212), since D32 port_cancel with source 0: every
  async wait to the port with the key, whatever its source, and every queued packet with it (user ones too;
  not kernel sources' or interrupts'), NOT_FOUND if none. Each port
  links the observers bound to it (`portNext`/`portPrevious`, under its
  packets lock), so a binding leaves in one step and port_cancel walks
  only its own, safe because an object loses its observers before its
  last reference.
- channel_write_etc / read_etc / call_etc (213-215) were cut in V1
  (D22): a handle's rights are narrowed with handle_duplicate before it
  is sent. What K13e added to channel_read stays: it checks the handle
  first, refuses unknown options with NOT_SUPPORTED, and
  CROI_CHANNEL_READ_MAY_DISCARD drops a message that doesn't fit. Tests:
  the Swift `channel` suite.
- ZX_PROP_NAME (3): 32-byte names (31 + NUL) on processes, threads (BAD_
  STATE once dead), jobs, BTIs and VMOs (in the VmoRecord), resources read
  only, others WRONG_TYPE; process_create and thread_create now store
  theirs.
- Tests: the Swift `objects` suite (names, handle_close of
  several, port_cancel by key), moved from mode 17's `small_calls` (D23).

## Info topics and vmar_op_range (K13e part 2)

Info topics and vmar_op_range, K13e part 2 (User/InfoTopics.swift,
TaskSyscalls `vmarOpRange`, syscall 76; task.h, vmo.h):
- object_get_info takes Zircon's actual and avail (fifth and sixth
  arguments, optional). Fixed-size topics: actual 1 (0 and BUFFER_TOO_
  SMALL when short), avail 1; lists fill what fits and give the total.
  Topics are matched on bits 27:0 with the version in 31:28.
- PROCESS (STARTED / EXITED, `ProcessObject.startTime`), THREAD (state
  from ThreadObject and the scheduler; a blocked thread's BLOCKED_* reason
  from the syscall in its user frame, a page fault's PAGER;
  `exceptionChannelType` while an exception is offered; affinity in
  mask[0]), THREAD_STATS (BAD_STATE once dead), TASK_RUNTIME (cpu and
  queue time: `Thread.totalRuntime` grows in `charge`, `queueTime` at
  switch-in from `readySince`; exiting threads add theirs to the process,
  dying processes and jobs to their job), JOB (return code -1024 after
  task_kill), JOB_CHILDREN / JOB_PROCESSES / PROCESS_THREADS (koids,
  ENUMERATE), VMO (no rights needed; koid kept on the VmoRecord, flags,
  committed/private/scaled bytes), PROCESS_VMOS (VMO
  handles then one entry per mapping; running processes only),
  PROCESS_MAPS (aspace, then regions and mappings depth first),
  HANDLE_TABLE (INSPECT | MANAGE_PROCESS | MANAGE_THREAD;
  `HandleTable.snapshot`). Not tracked: page-fault and lock-contention
  time. (Debugger attachment: K13g.)
- vmar_op_range (76): COMMIT, DECOMMIT, MAP_RANGE, ZERO, DONT_NEED and
  ALWAYS_NEED (K14a's hints), PREFETCH; rights by op on the VMAR
  handle, then per mapping; gaps BAD_STATE; mappings of sub-VMARs only
  with OP_CHILDREN (never for COMMIT/DECOMMIT/PREFETCH). Checked whole
  under the aspace lock, then done piece by piece without it (pagers may
  be waited for); `UserAspacePointer.mapPresent` maps what the VMO has.
- Mode 17's `info_topics`.

## object_bind (V1)

object_bind (V1, D20; Kernel/Object/Bind.swift, include/port.h, syscall
22): the one way an event source reports to a port. It replaced
object_wait_async (22), interrupt_bind (141), counter_wait_async (165),
thread_bind_overrun_port (122) and account_bind_pressure_port (242).
- `object_bind(port, croi_bind_item_t *items, count)`: up to 64 items
  (handle, options, key, trigger, status out), bound in order to one port
  (WRITE, looked up once). It stops at the first failure and returns how
  many succeeded; every processed item gets its status. A bad port,
  pointer or count fails the call before anything is bound.
- Kinds: SIGNALS (ONCE: the old wait_async; PERSISTENT: below), VALUE
  (ONCE: a counter's fence), CHANGE (a counter's doorbell), INTERRUPT,
  OVERRUN, PRESSURE. The last four are persistent by nature and refuse a
  trigger; VALUE refuses PERSISTENT; EDGE and TIMESTAMP are SIGNALS'.
- PERSISTENT SIGNALS and CHANGE are observers of kind `.source`, each
  owning a `PacketSource` (the reused, coalescing packet that overruns and
  pressure already had): it stays on the object, fires at every
  `Observers.notify` where one of its trigger signals rose (CHANGE: every
  `Counters.setLocked`, `notify(changed: true)`), and while its packet is
  queued further events only raise the count (payload[1] for signals, [2]
  for CHANGE). Each notify gets the signals from before the change
  (`before:`), so a rise is exact: a write that leaves a signal set (a
  second message on a channel already readable) fires nothing, and a
  reader drains until the object would block, as with EPOLLET. Until V2,
  persistent bindings fired at every notify that left a trigger set, and
  `Channels.take` set READABLE again after every read that left messages
  queued (a guard against a write between its unlock and its clear), so
  a reader got a spurious packet per read; the re-check now runs only
  after the read that emptied the queue. A write's own set comes after
  its unlock too, so it can land after the read that took its message
  had cleared READABLE: set on an empty queue, it made the next write's
  set no rise, and that message was never read by a dispatcher
  (2026-10-29: 9gate's export hung on a call to fs or net within a
  minute of bulk reads on the Orange Pi 6 Plus). A read (peek or take)
  that finds the queue empty now clears a READABLE still set, with the
  same re-check; ObjectSelfTest stages the late set. The rise rule also makes ONCE
  EDGE exact: before it, a write re-setting a signal already set fired an
  EDGE binding made while it was set.
- Unbinding: `port_cancel(port, source, key)` removes ONCE, PERSISTENT,
  INTERRUPT and (D31) PRESSURE bindings (`InterruptObjects.cancel`, which replaced
  interrupt_bind's UNBIND) and takes a queued packet back
  (`PacketSource.retire`), NOT_FOUND if it found neither, as Zircon's does (V2: croi had
  returned OK regardless, while source 0, D32, said NOT_FOUND); closing
  the handle a SIGNALS, VALUE or CHANGE binding was made through does too. OVERRUN and PRESSURE last until
  their object goes or is bound again, or PRESSURE until port_cancel.
  A new PRESSURE binding reports the level at once unless normal (D31).
- port_wait gained a leeway (fourth argument; fifth since D40): `Scheduler.block`'s
  timeout is armed with that slack (late only; none for a deadline
  thread), principle 10.
- Tests: the Embedded Swift suite `bind` (user/test/swift/BindSuite.swift,
  run by `ProgramSelfTest.runSuites`): batches and refusals, the doorbell's
  coalescing, unbinding by cancel and by close, persistent and EDGE
  signals, the leeway. A mutant whose CHANGE never fires fails it with
  "a doorbell rings". The older kinds keep their usertest.c coverage.

## handle_duplicate takes an array (V1, D39)

The first of V1's batched forms (audit §3, roadmap V1 item 3).
handle_duplicate(items, count) (11) takes croi_handle_duplicate_item_t
(ipc.h): handle, rights and options in, the new handle and a status
out. `Syscalls.duplicateHandles` (User/IpcSyscalls.swift) follows
`Bind.call`: up to 64 items, in order, stopping at the first failure,
each processed item's status written back, the count of successes
returned; a bad pointer or count fails the call before any item. CONSUME
stays per item. A new handle whose value can't be written back is closed
again, since nobody could learn it.
- `croi_handle_duplicate(handle, rights, &out, options)` in syscall.h is
  the one-item form (the suites' `Sys.duplicate`). Userboot duplicates
  the new process's process and thread handles in one call.
- Tests: the `objects` suite's `duplicateMany`: a batch of five whose
  fourth names no handle (three done, the fourth's BAD_HANDLE, the fifth
  untouched), the copies' rights, a reserved field, no items and too
  many.

## The wakes take arrays (V1, D40)

The second batched family (audit §3). port_queue(port, packets, count)
queues up to 64 user packets in order and stops at the first that fails,
returning how many it queued (or that first one's status). port_wait
(port, deadline, packets, count, leeway) waits for the first packet as
before (`Ports.wait`), then takes the rest without waiting (`Ports.poll`:
a pop under the packets lock alone) up to its count, and returns how
many. counter_add and interrupt_ack take items (counter.h, interrupt.h)
and go on past a failed item, each status written back, the count of
successes returned (`Syscalls.eachItem`).
- syscall.h's `croi_port_queue`, `croi_port_wait`, `croi_counter_add` and
  `croi_interrupt_ack` are the one-item forms.
- m2's port and counter wake budgets find their adds in the syscall trace
  by the first argument, which is now the item's address: the measured
  adds go through `Bench.measuredAdd`.
- Tests: the `objects` suite's `packetBatches` (three queued at once, a
  wait of two then of four that takes the one left, counts 0 and 65, an
  unreadable packet); the `counters` suite's `batch` (four adds, an
  overflow and a missing WRITE in the middle: two done, each status
  right); the `interrupts` suite's state machine acks a bad handle and
  a bound interrupt in one batch.

## channel_read and channel_write take arrays (V1, D41)

The third batched family (audit §3). `Syscalls.writeChannels` and
`readChannels` (User/IpcSyscalls.swift) read each item and run
`writeMessage` or `readMessage`, which are K7b's channel_write and
channel_read for one channel; both go on past a failed item, write its
status back (and a read's actual sizes), and return how many succeeded.
A write item's handles are consumed either way; a bad pointer or count
consumes nothing.
- syscall.h's `croi_channel_read` and `croi_channel_write` are the
  one-message forms; the suites use `Sys.readChannel` and
  `Sys.writeChannel`.
- Tests: the `channel` suite's `batches`.

## vmar_map, vmar_unmap and vmar_protect take arrays (V1, D42)

The last batched family (audit §3). `Syscalls.vmarMap`
(User/TaskSyscalls.swift) reads each `croi_vmar_map_item_t` and runs
`mapOne` (K7a's vmar_map for one range), stopping at the first failure;
`vmarRanges` runs `unmapOne` or `protectOne` over `croi_vmar_range_t`s,
going on past one that fails. Each writes its items' statuses back and
returns how many succeeded.
- syscall.h's `croi_vmar_map`, `croi_vmar_unmap` and `croi_vmar_protect`
  are the one-item forms. Userboot maps a program's segments in one call
  (`mapSegments`).
- Tests: the `vmo` suite's `vmarBatches`.

## Ports as rings (V1, D44)

A port made with CROI_PORT_RING (port.h) delivers its packets into the
one ring (lib/ring, architecture §3): port_create writes the port's
handle and its ring VMO's. `Ports.makeRing` (Object/Port.swift) makes a
one-page contiguous VMO, pins it (so it is never decommitted or lent,
and its cache policy stays), formats 64 slots of 48-byte packets, and
keeps a producer `Ring` in the port, writing through the physmap.
- The port's queue is the overflow. `enqueue` links the packet as
  before, then `deliverLocked` moves queued packets, interrupts first,
  into the ring while it has room; their records go back to their
  sources (`Released`, up to eight a batch) once the packets lock drops.
  Under the scheduler lock a packet only queues. `queueInterrupt`
  delivers interrupts' packets, which need no handing back, from any
  context.
- `waitRing` is port_wait with a count of 0: it delivers what fits, and
  blocks on the port's waiters until the ring isn't empty (as `wait`
  does until the queue isn't). A reader's cursor past the kernel's
  breaks the ring: port_wait then says BAD_STATE, and packets stay
  queued until the port goes. `wait` refuses a ring port.
- Coalescing, port_cancel and the observer and packet limits act on the
  queue; a delivered packet is the reader's.
- Tests: the `portring` suite.

## Notes (V3, D87)

Plan 9's notes, for `/proc/N/note` (D79). `ProcessObject` gains a queue
of five 128-byte texts, `notify` and `diedOf`; `Kernel/Object/Notes.swift`
posts, takes and reads them under the process's object lock, and sets
`CROI_SIGNAL_PROCESS_NOTE` while the queue isn't empty. Posting is
`object_set_property(CROI_PROP_NOTE)` and needs the new
`CROI_RIGHT_NOTE` (bit 13, in a process's default rights); taking is
`object_get_property(CROI_PROP_NOTE)` on the caller's own process, and
the same property on another process reads the note it died of.
`CROI_PROP_NOTIFY` is only the caller's own. A note posted to a process
without `notify` stores itself as `diedOf` and kills the process with
`CROI_TASK_RETCODE_NOTE_KILL` (`Processes.kill`, after the lock drops).
A blocked call is not interrupted. Tests: `user/test/swift/NoteSuite.swift`
(the queue, its limit and order, the signal, refusals, and the kill of a
child held at its start by a job debugger).
A job's default rights carry `CROI_RIGHT_NOTE` too, so the holder of a
job reaches its processes with it through `object_get_child` (the proc
service, by the launcher's job).

## Running out of heap in a user call

A user call that can't get kernel heap for what it makes fails NO_MEMORY
with nothing left behind. These used to panic instead:

- a handle table (`HandleTable()` throws), so process_create;
- the wait queues of ports, threads, pager sources, futex records and
  exception waits (`QueuePointer.tryAllocate`; `allocate` is now for the
  kernel's own queues);
- a memory account (account_create);
- a deadline profile's scheduling context: admission is decided first, as
  before, so a refusal still wins, and is undone if the context can't be
  made;
- thread_start's thread record and register state (as with a kernel
  stack that can't be had, the thread object is then dead);
- a thread's performance counters.

`HeapFaultSelfTest` (kernel group) fails each fallible allocation of these
in turn, and checks the status, the live objects and address spaces, and
the heap's bytes. The hook (`HeapFaults`, Tests/Stages.swift) fails only
the arming thread's `heap.allocate`; a release build has an empty form.

Not covered: growth of a `UniqueArray` or a `UniqueBox` (a job's
children, a process's threads, a channel's pending calls and so on) is the
Swift runtime's allocation, and traps when the heap is out. A handle
table's slots are the kernel heap's, and a table that can't grow fails
the call with NO_MEMORY.

## The IPC objects reviewed (V6h, wave 1)

What a program could do to the kernel through channels, ports and their
bindings (docs/review.md, wave 1). `IpcStateSelfTest` (kernel group)
checks each fix, and each check failed before it.

- Destruction is a loop, not a recursion (Zircon's DeferredDeleter). A
  destroy releases what the object held (a channel's unread messages and
  the handles in them, a process's handle table), and a program could
  nest those without limit: a chain of endpoints, each queued in the one
  before, took 256 bytes of kernel stack a link on arm64, and 63 links
  overflowed it. `ObjectPointer.release` now hands the last reference to
  `Objects.destroyDeferring`: while the running thread is destroying
  (`Thread.destroying`), an object whose last reference goes waits on the
  thread's `deferredDestroy` list, linked through its header's
  `observers` (nil by then), and the outermost release destroys them in
  turn. An interrupt on that CPU adds to the same list; with no thread
  yet (early boot) an object goes at once. Every destroy releases what it
  holds last, so none relies on a nested object going first. The checks:
  a chain of 400 endpoints with a never-started process as one link (its
  table holding the next endpoint, as process_start leaves its argument
  handle before refusing a bad pc), chains of 56 to 72 links in the stack
  a short one takes, and the stack a link takes (0 now). The job tree's
  height stays capped at 32, and `finish(job:)` stays a loop up the tree.
- The last handle (`Objects.lastHandleClosed`): a channel end closes
  there (`ChannelLife.close`), not when its record goes, so a client that
  closes its end while one of its threads waits in channel_call is seen
  by the server (PEER_CLOSED), and the call ends CANCELED (call state
  `.canceled`). A port cancels the bindings to it, so the ONCE bindings
  (which hold the port) and the persistent ones' sources let it go.
- Bindings are capped: `Observers.maxPerObject` (64) on one object and
  `Ports.maxObservers` (50000) on one port, past which object_bind fails
  NO_RESOURCES. Every signal change walks its object's bindings with
  interrupts masked, and the debuglog's counter changes at every log
  write. A desktop boot (boot-desktop, arm64) makes at most 2 on one
  object and 43 on one port.
- The debuglog's counter is added to after `debugLogLock` drops, so its
  bindings run outside the lock every writer takes; the lock is a leaf.
  Each add is one and follows its record, so the value never passes the
  records written.
- A call's request lends its caller's profile to the thread that reads it
  only once it is delivered (`Channels.takeCall`, then `lend` after the
  copy out): MAY_DISCARD dropped it, or a fault lost it, and the caller,
  which will never get a reply, lent its profile until its deadline.
- `PacketSourcePointer.make` frees its record when the packet can't be
  had (32 bytes were lost per failure).
- object_bind PRESSURE goes through `MemoryAccountPointer.bindPressurePort`,
  as the self-test does; the handle table's lookup uses the world's
  generation mask.

Not done: the fire-at-once paths of object_bind (a ONCE binding whose
signal is already up, a VALUE already reached) don't lend the binder's
profile; `UniqueArray` growth (a channel's pending calls, a job's
children) traps when the heap is out; and a handle table grows under its
lock.
