# D221. An address space's lock is a Mutex, and the kernel Mutex has a fast path (2026-12-11, decided by the owner)

Review wave 3 (`docs/review.md`) bounded most work under an address
space's lock, then a SpinLock that masks interrupts on its CPU. Four walks
were left: an unmap's and a protect's page tables, a teardown, and
`unmapEverywhere` with reclaim's harvest. The audit of the chunking that
would bound them turned up three more (an eager map of a physical or
contiguous VMO, `privatize`'s unmap, TASK_STATS over lent pages) and one
that can't be chunked under its promise (mapView's replace, "never a
hole"). The owner took Fable's recommendation instead: the lock becomes a
Mutex, so long work under it is preemptible and its waiters block.

## The decision

1. **One mechanism, upgraded.** The kernel `Mutex` gains a fast path and
   takes the address space's lock over; no second lock type is added.
   vmLock stays a SpinLock (`holderShootsDown`).
2. **The protocol** (lib/mutexlife/MutexLife.swift, generic over a world;
   the kernel's world is `KernelMutex`, the model's is in
   MutexLifeCheckTests):
   - one word, changed by exchange only (an AMO, never an LR/SC loop): 0
     free, 1 held, 2 held and maybe waited for;
   - taking it is exchange(1), with interrupts masked while the holder's
     ThreadPointer is published (and pinned, below); an exchange(1) that
     found 2 is followed at once by exchange(2);
   - a taker that found it held does exchange(2) under the scheduler lock
     and, in that step, either has it (the word was 0) or queues itself
     lending to the holder it reads; finding the word held with no
     holder published, it spins until one is (an interrupts-masked window
     on the taking CPU) or the word is free;
   - unlocking clears the holder, then exchange(0); only a 2 takes the
     scheduler lock, to stop the lends and wake the first waiter, which
     takes the lock again with exchange(2), never exchange(1).
3. **Wake and retake.** The lock is no longer handed to the woken waiter:
   a thread taking it just then may go first. Inheritance is kept: a
   waiter lends to the holder it found; a holder that took it in the slow
   path with waiters queued gets their lends.
4. **The aspace lock pins its holder** (`Mutex(pinningHolder:)`): taking
   it adds to the thread's `migrateDisabled`, and while that is above 0
   `mayRun` and `place` name only the thread's CPU, ahead of its context,
   reservation and mask. KernelTlb invalidates on `Cpu.current`, and
   arm64 starts broadcast TLBIs there and waits for them with that CPU's
   `dsb ish`. The holder stays preemptible. The ten other Mutexes don't
   pin.
5. **A fault taken with interrupts masked** (`mayBlock` false) makes one
   attempt (`tryLock`) and is SHOULD_WAIT if the lock is held. `tryLock`
   never leaves the waiters hidden: an exchange(1) that found 2 marks the
   word again.
6. **Debug builds** panic if a Mutex is taken under a SpinLock or with
   interrupts masked once other CPUs take IPIs, whether or not it would
   wait (`tryLock` excepted).
7. **Kept:** `mapPresent`'s chunks and the 16384-entry cap. A teardown
   frees its tables after the lock; every taker checks `dead` first.

## What it costs

The fast path masks interrupts for the exchange and the holder's word, as
the SpinLock did around its exchange, and adds the running thread's read
and the pin's count. The bench compares the fault path on the Orange Pi 6
Plus (`vx bench --compare`); the arm64 m2 limits are the board's own times
plus 15%.

## What was audited

What ran under the lock assuming interrupts masked: `Cpu.current` in
KernelTlb and `TlbShootdown.flushOthers` (the holder is pinned), arm64's
start-and-wait TLBI pairs (the same CPU), the SpinLocks taken inside
(they mask for themselves), `Ipi.call` (masks for itself). amd64's I/O
bitmap is written under the lock and read at a switch without it: a switch
on the writer's CPU can now come mid-update, as one on another CPU always
could, and the write is followed by a reload on every CPU. TlbLife's order
holds with a holder preempted between a change and its remote flush: the
threads that run on its CPU meanwhile walk the changed tables. See
memory.md, "The aspace lock is a Mutex".

## Checks

- MutexLifeCheckTests: every order of three threads over the protocol's
  steps (each exchange its own step, the scheduler lock a word of its own):
  never two holders, a waiter lends to a thread that holds the lock or is
  letting it go, every thread gets it; a woken waiter that retakes with
  exchange(1) loses the others (found).
- MutexSelfTest, unchanged: inheritance, handoff order by profile,
  contention.
- AspaceMutexSelfTest: under an address space's lock interrupts are on;
  a thread pinned to the holder's CPU runs when it yields, and the holder
  is still there after; `mayRun` names no other CPU until it lets go (seen
  to fail with the pin taken out of `mayRun`); a waiter blocks lending its
  weight, and gets the lock after the unlock; a masked fault gets
  SHOULD_WAIT.

## Zircon

Zircon's VmAspace lock is a CriticalMutex (the holder isn't preempted),
and its Mutex hands ownership to the woken waiter. Both differences are in
`docs/kernel/zircon-divergences.md`.
