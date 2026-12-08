# VectraOS: directives for work in this repository

VectraOS is a capability microkernel OS for edge hardware, written in
Embedded Swift 6.4 with C23 where necessary. Read `docs/principles.md`
before designing anything. Read `docs/decisions/` before changing
anything that a decision covers.

## The rules that most often matter

- **One mechanism per job** (principle 1). Before adding a mechanism, name
  the one it replaces or explain why none exists. When croi, todhchai and
  NeoVectra solved the same problem, `docs/provenance.md` says which one
  wins. Do not import the loser.
- **Nodes for control, rings for bulk.** There is one ring format
  (architecture §3) and one wire format (D6). Do not define another.
- **Every promise is a budget with a running check.** A new budget lands
  together with its check and a milestone. Never loosen a budget in the
  change that would otherwise fail it (`docs/performance.md`).
- **Nothing third-party on the device** (D4). Host tools may use third-party
  compilers only to produce our artifact formats.
- **C23 only where Swift can't reach.** Each C file says why in its header
  comment.
- **A change to behaviour changes its page** (D86), in the same commit:
  `man/<section>/<page>`, in guide(6). Something new comes with its page,
  never a row in `man/missing`, and `vx man --check` (run by `vx ci`)
  fails otherwise. Keep the text clean: a page says what the system does,
  its limits, and its known bugs (BUGS). It never says which milestone,
  step, decision or source repository added or changed it; that history
  is in git and `docs/`.
- **New tests are Embedded Swift** (D20): a suite file in `user/test/swift/`
  with named checks, run by `ProgramSelfTest.runSuites`. Don't add to
  `user/test/usertest.c`. When a change touches one of its tests, move
  that test to a suite (D21).

## Toolchain

- Swift 6.4.0 through swiftly, pinned by `.swift-version`. Use the clang,
  lld and llvm-objcopy bundled with it.
- Outside the repository, swiftly picks its default toolchain (6.3.1 on
  this machine). That toolchain crashes compiling Embedded atomics, so call
  6.4.0's `swiftc` by its path in scratch experiments.
- You also need QEMU with edk2 from `/usr/share/edk2`; on a Mac, Homebrew's
  QEMU is found by CMake, which derives that layout under `build/<arch>/edk2`
  (`cmake/Edk2.cmake`; `-DCROI_EDK2_DIR=` overrides). Tier 1's toolchain
  builds on a Mac too (`tools/toolchain/README.md`, "On macOS"; no Homebrew
  libraries linked). CMake runs `vx`
  for its build steps (elf2efi, mkbootfs)
  and builds it with SwiftPM first, so nothing outside the Swift toolchain,
  CMake, Ninja, QEMU and bash is needed. There is no Python.
- SwiftPM's one dependency is swift-syntax (the IPC macro and idlc,
  host-only under D4), pinned `exact:` in `Package.swift`; `Package.resolved`
  isn't tracked. Without network, point SwiftPM at a local clone with
  `swift package config set-mirror --original
  https://github.com/swiftlang/swift-syntax.git --mirror PATH` (kept in the
  untracked `.swiftpm/`).
- Tier 1 (C, C++ and full Swift programs, D47) needs the `*-vectraos`
  toolchain, built from source by `tools/toolchain` into `.cache/toolchain`
  (its README: about 20 minutes on brimstone (Linux) and about 17 on
  an Apple-silicon Mac, which builds it too; several GB a link, so warn
  the other sessions and cap `LINK_JOBS`). Without it, the tree builds and tests as
  before; with it, `cmake/Tier1.cmake` adds tier 1's sysroot and programs.

## Imported code

`IMPORTS.tsv` records every file lifted from croi, todhchai or NeoVectra:
its path here, the source repository, the commit and the source path.
Imported files stay byte-identical to their source when imported, so
`git diff --no-index` against the source shows exactly what changed.
- When you lift a file, add its row in the same commit.
- When you rewrite a file completely, delete its row.

## Build: `vx`

`vx` is the front door (D11). SwiftPM builds `vx` and the host tests;
CMake/Ninja builds the images, with one tree per arch under `build/<arch>/`.

    swift build --product vx && .build/debug/vx ci   # everything vx ci checks
    .build/debug/vx test --changed                   # only what the change risks (D88)
    .build/debug/vx test arm64                       # one arch: build + QEMU tests
    .build/debug/vx boot rv64                        # boot interactively (Ctrl-A x quits)
    .build/debug/vx bench                            # the budgets on the Orange Pi 6 Plus (advisory)
    .build/debug/vx loc                              # size budgets
    .build/debug/vx man TITLE                        # the manual (D86); --check
    .build/debug/vx rc-oracle                        # our rc against 9front's (D70)
    .build/debug/vx hardware                         # the hardware support list (D66)

- Each step's output goes to `build/vx/<step>.log`. On failure, vx shows
  the log's tail.
- **Test what a change risks; the full suite closes a milestone** (D88).
  During a milestone, run `vx test --changed` (`--plan` to see it first),
  not the full suite after each step. `docs/risk.tsv` maps paths to the
  tests they risk: a new test or test target gets its row in the same
  change (`vx test --check`, in `vx ci`), and a map that missed
  something is fixed in the map. `vx ci` on every arch is the exit.
- `vx test` runs an arch's QEMU tests in parallel (`ctest -j`, a boot
  for every four host CPUs), one arch after another. No arch's run may
  take over 5 minutes on a local, quiet machine (a shared build server's
  times aren't judged); a check that flakes is removed, not retried.
- rv64's suite is back in `vx test` and `vx ci` (2026-10-25), with tier
  1 there (llvm 0005 to 0007). During a milestone, leave it out:
  `vx test --changed amd64 arm64`; rv64 runs at the milestone's exit
  (owner, 2026-10-30), unless a change is rv64's own. Its QEMU rows in docs/hardware stay
  experimental until its board (V6b).
- `vx bench` boots the release's board image on the Orange Pi 6 Plus
  (the only test hardware) and judges against `bench/history/sky1.tsv`,
  which holds seconds or counts. It is advisory. Record only from a
  committed tree. It is never run on brimstone or in `vx ci`.
- Budget names, and the noise allowed for each, are in
  `tools/bench/lib/Rules.swift`. Limits come from the boot's own
  `budget ... limit=` lines.

## Status

V0 is done (2026-10-15). V1's work is done: 91 syscalls, the audit's
target (`docs/syscall-audit.md`, D20-D38), the hot calls batched
(D39-D42), the one ring in Swift and `ring.h` with RingCheck (D43), ports
and the debuglog as rings (D38, D44). V2 is under way. Done: the one ABI,
the floor, Sys, the libc, ld, the trace, the control plane (IPC, Node
with bulk rings, the launcher), time (but for two RTCs) and the
environment as /env (D81). Begun: tier 1 (amd64, arm64 and rv64), and byte
streams (the ring's byte-stream mode, stdio, FDIO, rc and its
commands, which an audit against 9front found
far from complete), and drivers (D74:
ACPI, PCI, devmgr with edu's DMA through each IOMMU, virtio, virtio-input and
kbdfs's /dev/kbd and /dev/cons, D83:
item 7's exit met). Done: the console and the plumber (item 8, D85), and the manual (item 9, D86). V2's exit test `cat /svc/*/status` passes, run by
rc. V3, the bring-up link, is done on amd64 and arm64 (2026-10-18): cpu
and `vx cpu` with the terminal's files and /net, warm boot and `vx
remote boot`, the link on rings (D103), `trace` (D102); rv64's waits
for tier 1 there. V4, Taisce on disk, is done (2026-10-18): the block
class and virtio-blk (D106), /data a Taisce volume on a virtio disk
across reboots, its queries, live queries and mapped files, and the
file budgets judged (D105). V5, the desktop, is done on amd64 and arm64
(2026-10-22, D107-D123): Radharc, the SDK and Kit, rio and vt, the shell,
the themes, the GPU through Venus, the guide and hot reload, its exit
budgets judged under KVM (boot-rio-kvm), `reload.module_10k` missed and
accepted. Tier 1 programs are linked against shared libraries in
bootfs's `lib/` (D124, 2026-10-23), bound by the process that starts
them (linkmap(6)); FDIO stays in each program, with the libc.
V6, the Orange Pi 6 Plus, is done (2026-10-29): the native suite and
V3's link pass on the board, Taisce on its NVMe, and the desktop on
its display (linlon(3) and dptx(3): scan-out through the display SMMU,
EDID, hotplug, modes and link rates, D146; the desk follows a mode,
D147); four items were moved out by the owner (the roadmap's V6).
V7, the edge, is done (2026-10-30): 9gate toward Linux and 9front,
`cpu -h`, 9P2000.vx, the swarm (D152) and Taisce's S2 (D153: snapshots,
send and receive, encrypted volumes unlocked by passphrase or a swarm
member); the LAN bulk read was accepted below its budget.
V6f, the Orange Pi 6 Plus feature complete (the owner, 2026-11-20; the
roadmap's V6f), has run its exit conditions (2026-12-08) and is not yet
closed: glmark2 is slower than recorded, which the owner decides. What its
items left moved to V6h, usability from daily driving. Its
drivers are written from chinese-wall's functional specs
(`../chinese-wall/specs`) and permissive sources (Mesa's MIT files,
FreeBSD, AbyssBSD, public documents), each file's licence checked; never
from GPL source (Linux, and any GPL or LGPL file), which only the wall
reads (the owner, 2026-12-01; `../chinese-wall/README.md`).
Where it stands, and what is open on the board, is the notebook's
"Handoff, 2026-12-04" (`docs/boards/orangepi-6-plus/README.md`); the
logging work of D209 is in beside it (all 9 slices, 2026-12-05).
Beside it, V6g (the owner, 2026-11-28): VectraOS installed on the
board from a USB stick, beside what is on the NVMe, with its own boot
entry, applications from the desktop on the GPU, and TLS 1.3 brought
ahead of V10, ready for the native applications (the roadmap's V6g).
V6b, the Orange Pi RV2, is paused: where it stands and what is open
are in its notebook's "Handoff, 2026-11-02"
(`docs/boards/orangepi-rv2/README.md`).
`docs/roadmap.md` opens with where things stand; keep
it current.

Milestones run in order, and each puts the next one's dependencies in
place. Board bring-up (V6) waits for V3, the bring-up link (cpu and
warm boot), and for Taisce on disk (V4) and the desktop (V5), both
finished in QEMU (D76). The first board is the Orange Pi 6 Plus (CIX Sky1, D69,
`docs/boards/orangepi-6-plus/`); the Q8B moved to V8, whose CDSP and
Adreno need it. The rv64 board, the Orange Pi RV2 (Ky X1 = SpacemiT K1,
RVA22 as rv64's baseline), follows as V6b (D51,
`docs/boards/orangepi-rv2/`), and the AMD tower as amd64's first board,
V6c (`docs/boards/pc-7900x/`). amd64's baseline is the 2013 Mac Pro's
Ivy Bridge (`-march=ivybridge`: AVX, no AVX2 or FMA; D52); arm64's is
the Q8B's, `armv8.2-a+fp16+dotprod+rcpc`, which the CIX Sky1 also
meets (D53). See `docs/roadmap.md`. What runs where, and at what level
(research to supported), is `docs/hardware/` (D66).

## Kernel rules

@docs/kernel/rules.md

## Toolchain pitfalls

These are lifted from todhchai's `CLAUDE.md`, keeping the ones that apply
to code in this tree. The rest come back with the code they concern.

- **Swift 6.4 miscompiles a `throws(E)` closure passed to a `rethrows`
  function** (such as `Array.withUnsafeMutableBytes`) when the caller then
  casts the caught error (`error as? E`). The error comes out corrupt.
  Pass an untyped closure there.
- **Swift Testing's `#expect` and `#require` can't take an expression on a
  `~Copyable` value.** Compute it into a local first.
- **`Set` and `Dictionary` in tier 0 code need libm.** Embedded Swift's
  hashed collections call `ceil`, and tier 0 links without libm. Use
  arrays.
- **No key paths in tier 0 code.** Embedded Swift rejects them, including
  `\.name` passed as a function. Write a closure. Only the Embedded build
  catches this.
- **Tier 0 code has no `weak` or `unowned`**, and has no Synchronization
  `Mutex` on the kernel's targets.
- **Embedded Swift's String has no `contains(String)`.** Compare bytes or
  lines.
- **rv64 user code is `lp64` (soft-float), not the kernel's `lp64d`.** The
  toolchain's prebuilt rv64 Embedded libraries are soft-float, and ld.lld
  won't mix the two ABIs.
- **A value's lifetime ends at its last use, not at the end of its
  scope.** Something that must outlive a wait, such as a channel, needs a
  use after the wait (`_ = consume x`).
- **On arm64, a short String read through a nested function that
  captures a `var` struct came out corrupt.** Its discriminator lost bits
  61 and 62, so the small string was read as a large one and faulted;
  instrumenting the code hid it. Found in the plumber's `Rules.apply`
  (D122), and again in the loader's library check (D124: a soname read
  through a closure into `Array($0.utf8)`). Pass such a value to a static
  function, and read it into a local; for names, compare bytes in loops.
  A third time in devmgr on the Orange Pi 6 Plus: a short String *made*
  in a closure (`cells.map { " \($0)" }` in `DeviceLink.summary`, ` 50`)
  had its top byte 0xe3 read as 0x83, and the concatenation after
  faulted in `getSharedUTF8Start` (FAR `0x0300000000000018`). Build
  short Strings in loops; the arm64 kernel's fault report now has the
  frame records' return addresses, to symbolize such a fault.
- **Swift's `Mutex` spins with `wfe` on arm64.** Its contended path runs
  `wfe` in user mode, so EL0 must run it: the kernel sets SCTLR_EL1.nTWE
  (and the event stream) per CPU. Left trapping, a program crashes
  only when its lock is contended (rio, ESR EC 1, "general"), which depends
  on timing, so one host passes and another doesn't.
- **Generic SIMD conversions don't inline across files.** Load and store
  whole vectors through spans, and convert lanes by hand.
- **A CMake option meant for Swift must be guarded in a target that has
  assembly** (`$<$<COMPILE_LANGUAGE:Swift>:...>`), or clang gets it.
- **To Swift, CR LF is one Character.** `split(separator: "\n")` doesn't
  split a QEMU serial console's lines; use `split(whereSeparator:
  \.isNewline)`. Found in V0, in `vx bench`.
