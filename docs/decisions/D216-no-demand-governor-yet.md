# D216. No demand governor yet: CPUs stay at their highest level, and when power slows them for heat it tells the kernel (2026-12-08, accepted, V6f item 2)

V6f item 2 asks for "a CPU frequency governor and floor" (KP). D130 put
every CPU at `_CPC`'s highest level, stepped down only for heat, and left
the governor for later.

## What there was

- **One thing lowers a clock:** power(8)'s steps at a passive trip, every
  CPU together, down to the lowest level (800 MHz).
- **The kernel didn't know.** Deadline budgets are time, scaled by a CPU's
  capacity, and the capacity stayed the core type's. A reservation made
  for a CPU at 2600 MHz and run at 800 MHz did under a third of its work
  before its budget ended.
- **The reservations:** Radharc, 4 ms of each 16.7 ms (24%), and the audio
  mixer, 1 ms of each 5.8 ms (17%). Neither pins a CPU, so they land on
  different A720s.

## The decision

1. **No demand governor.** Every CPU stays at its highest level unless a
   zone is hot.
2. **power tells the kernel with each step** how fast the CPUs run, through
   D068's `cpu_set_info`, which replaces `cpu_set_idle_states` (the owner,
   2026-10-16); the syscall count doesn't change. One figure for every
   CPU, in 1024ths of its own capacity: the least of any CPU's level
   against its highest, rounded down. Before a step down is written, and
   after a step up once every write was taken, so the kernel is never told
   more than a CPU gives.
3. **The call takes the CPU range** of the system resource (as Zircon's
   `zx_system_set_performance_info` does), not the power range D068 left
   in place, which also restarts the machine, powers it off, clears the
   crash log and panics the kernel. Manifests grant it with `cpucontrol`;
   power(8)'s does.
4. **No minimum speed (floor).** The owner left it out until something
   needs it. At the lowest step Radharc's 24% becomes 77% of a CPU, within
   the kernel's 85% bound: today's reservations fit at every step. Heavier
   work wouldn't (Radharc at 144 Hz).
5. **A demand governor is looked at again when the board's power can be
   measured**, with deep idle, which waits for the same. Where it would
   live is left open. The GPU's clocks (D173) wait with it.

## Why no governor now

- Nothing can show what it saves: there is no power meter, and the units
  of firmware's per-core power words aren't confirmed (chinese-wall
  `sky1-soc` 06).
- A governor in power that samples load wakes an idle machine, against the
  budget of no idle wakeups.
- The Sky1's `_CPC` has no minimum-performance or autonomous registers, so
  firmware can't be asked to do it.
- It adds a delay at the start of every burst of work, against budgets
  measured at the highest level (D127).

## Not chosen

- **A governor now,** driven by the kernel as a CPU goes idle and busy, so
  that it adds no wakeups. The larger piece of work, and the registers are
  another process's (D167).
- **A figure for each CPU.** power knows devmgr's processors by ACPI UID,
  and nothing says which of the kernel's CPUs each is. It waits for that.

## What it doesn't cover

The idle machine's power. D068's sustained capacity and its OVERCOMMIT
report. The A520s' own heat, which nothing measures. No clock has been
lowered by heat on the board.

## The work

The kernel call, and a fix it needed: a reservation removed after its
CPU's capacity changed took away what it was charged at admission, which
left admitted work behind or took the count below zero, a kernel panic.
`CPUScale` in Sys, the `cpucontrol` grant, power's telling, and a passive
trip for its pretend zone. Checks: a kernel self-test, the syscall's
suite, host tests of the figure, and boot-power's reading that the kernel
was told. `sched.capacity_update_kernel` (D068), a change of every CPU, is
reported by the self-test and has no limit; `vx bench` boots no self-test
and doesn't record it.
