# Component review: correctness, efficiency, comprehension

A plan for going over the tree component by component. Drafted 2026-12-10
from the first pass, on the scheduler (branch `sched-cleanup`, in progress).

About 330,000 lines are in scope (not counting tests, generated files,
Khronos headers and the 9front oracles), all in this repository since
2026-10-15, some of it imported (`IMPORTS.tsv`). The
tests show that features work. The scheduler pass shows they say much less
about what happens when state changes under a running thread.

## 1. What a review looks for

In this order. A bug outranks a slow path, which outranks an ugly one.

### Correctness: the classes the scheduler had

| Class | In the scheduler | Ask of every component |
|---|---|---|
| One rule, several spellings | `allowed` here, `allowed` plus a context check there | Is each predicate written once? Do the callers agree? |
| Copied arithmetic | the lag rebase, written out in several places | Same sum in two places: which is right? |
| A field read on a path it wasn't set for | `lag` from the last block, used on a requeue | For each field: who writes it, and on which paths is it stale? |
| A branch that hides a later one | a lone thread has no slice, so never reached the reservation check | In each `else if` chain, can an earlier arm starve a later one? |
| `panic` on a reachable state | pinned threads whose CPU was reserved away | For each panic and `!`: which sequence of calls gets there? |
| An input taken and ignored | a CPU mask that left out the admitted CPU | Is every argument, bit and combination honoured or refused with a status? |
| A check that passed because of the bug | m2's ring figure, from the ignored mask | After a fix: what depended on the old behaviour? |

Wave 1 (the syscall layer and the task objects) added:

| Class | Found | Ask of every component |
|---|---|---|
| Recursion over what a program builds | job chains and nested VMARs overflowed the 16 KiB kernel stack, from 20 levels | Is every walk over a user-built tree or chain a loop, or its depth capped? |
| A pointer read under a lock, used after it | `raise` retained an exception channel that `createChannel` had freed | Is each reference taken before the lock that found it drops? |
| An error path past a side effect | `channel_call`'s reply, `vmar_allocate`'s region, a handle added before the second failed | After each `try`, what has already been done that nothing undoes? |

Waves 2 and 3 (objects, devices, memory) added:

| Class | Found | Ask of every component |
|---|---|---|
| Work a program sizes, under a SpinLock | a one-page VMO mapped over 2^47 bytes, then a prefetch; N mappings of one VMO made task stats N³ | Is each walk with interrupts masked bounded by a constant or a hard cap, over what exists rather than a range? |
| A safety net that isn't there | arm64's kernel resumed after every BRK, so Swift's checks (`brk #1`) ran on into the next function | Does the failure a claim relies on ("this traps", "this panics") happen on every arch? Make it happen once and see. |

Then the usual ones for this tree: lifetimes ending at last use, lock
order (`docs/kernel/rules.md`), checked arithmetic on values from user
space or a device, error paths that leave a handle or a charge behind.

The question behind most of these: **what if this changes while the thing
is running, queued or waiting?** Affinity, reservation, profile, close,
kill, unmap, hot-unplug.

### Efficiency

- Duplicate work on a hot path (a lock taken twice, a lookup repeated).
- Copies: pixel or buffer copies, and `rep movsb` of large globals.
- Allocation on a hot path.
- Atomics or counters nothing reads.

Measure with `vx icount` and `llvm-objdump -d`. Timing is judged only on
the Sky1 by `vx bench`, when the owner hasn't reserved the board, never
on brimstone. A change with no measured gain is made only if the code
also gets simpler.

### Comprehension

- A reader can state the component's invariants from its design note or
  its types, and the note matches the code. Each mismatch is a bug in one
  of the two.
- One mechanism per job (principle 1), inside the component too.
- Dead code: unreachable, unused, or kept for a caller that is gone.
  Link with `--print-gc-sections` on all three arches: only what every
  arch drops is a candidate, and a test-only or asm caller keeps it.
- Files that hold several subjects (`Scheduler.swift` was 2,300 lines).
  Splitting is a move-only commit of its own, after the fixes.

## 2. How one component is reviewed

A **component** is a directory with a spec to check against (a design
note, a decision, a man page) and rows in `docs/risk.tsv`. Past about
5,000 lines, split it by subject.

1. **Inventory.** Entry points, shared state, who locks it, and the
   invariants. Missing ones are written down first: this is what the rest
   is checked against.
2. **Find.** One reviewer, section 1, whole component. Nothing is fixed
   yet.
3. **Verify.** A second reviewer, given the code and the claim but not
   the reasoning, tries to refute each finding. A bug needs a failing
   check or a written sequence of events that reaches it.
4. **Report.** A table of findings (class, file and line, severity,
   verdict, fix or why not), what was found sound and what wasn't looked
   at, shown to the owner. It adds no new kind of file: fixed bugs go in
   the subsystem's design note, deferred findings and owner decisions in
   the roadmap's V6h backlog, and the table in the merge message.
5. **Fix.** One branch per component. Order: bugs, dead code,
   efficiency, then moves and renames, each in separate commits. A cleaned
   imported file keeps its `IMPORTS.tsv` row; a completely rewritten one
   loses it in the same commit.
6. **Gate.** Rebase on local main, then `vx test --changed amd64 arm64`
   (and rv64 when the change is rv64's own) at the final commit, and the
   usual merge gate.

Every fixed bug lands with a check of the mechanism, not of timing: a
kernel test in its own `Kernel/Tests` file with its stage, or a suite in
`user/test/swift/`, with its `risk.tsv` row. The design note changes in
the same commit, and the man page if behaviour does.

Rewrites are not part of a review. If a component needs one, the report
says so and why, and the owner decides.

## 3. Order

By what a bug costs first (kernel, then the code every program trusts,
then services and drivers), then by shared mutable state, size and fix
history. Lines are non-test, non-generated; "fixes" is commits whose
message mentions a bug word, a rough signal only. The scheduler had 5 and
was still in this state, so a low count clears nothing.

| Wave | Component | Lines | Fixes | Why here |
|---|---|---|---|---|
| 0 | `kernel/Kernel/Sched` | 3,600 | 5 | in progress |
| 1 | `kernel/Kernel/Object` | 8,900 | 13 | lifetimes, waits, handles |
| 1 | `kernel/Kernel/User` | 3,800 | 13 | the syscall boundary |
| 1 | `kernel/Kernel/Vm` | 4,900 | 3 | |
| 1 | the rest of `kernel/` (`Irq`, `Time`, `Iommu`, `arch`, entry) | | | per-arch paths drift apart |
| 2 | `system/sys`, `system/ipc`, `system/node`, `system/launch` | 20,500 | 29 | every service sits on them |
| 2 | `system/libc` | 8,500 | 0 | |
| 3 | `services/radharc`, `services/fs`, `fs/taisce` | 21,700 | 15 | state and data that persist |
| 3 | `drivers/devmgr`, block and bus drivers | | | DMA lifetimes, unplug |
| 4 | `graphics/` | the largest | | host-testable; GPU paths need the board |
| 5 | `shell/`, `ui/`, `tools/` | | | |

Drivers and graphics paths that `board-test` covers merge only after a
board run, so their fixes wait while the owner has the board reserved.

## 4. Pace

The limit is brimstone's two test slots and the owner's reading time, not
the number of agents. One or two components in flight, each in its own
worktree.

Wave 1 starts after wave 0 merges. Then compare what the scheduler pass
and the first component found, and change section 1 to match.

## 5. Keeping it from coming back

Decide after wave 1, from what was actually found:

- A class that a tool can catch gets a check in `vx ci`.
- A state machine that broke more than once gets a model in `lib/check`,
  as channel, task and TLB lifetimes have. The scheduler's placement is
  the first candidate.
- `vx mutate` on the new checks, to see that removing a safeguard fails
  them.
- The merge gate reviews each branch's diff against section 1.
