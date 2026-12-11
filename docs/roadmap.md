# Roadmap

Each milestone has exit criteria. A milestone is done when its criteria pass
under `vx ci` and every budget it introduces has a running check
(principle 13). This file looks ahead: a finished milestone keeps a brief
here, and its history, step by step, is in git and `docs/decisions/`.

## Where things stand (2026-12-09)

- **V6h goes on** (the owner, 2026-12-09): a rewrite of the kernel in
  modern C++ was spiked and found no real advantage, so the kernel stays
  Embedded Swift and performance is taken in Swift: profile, and fix the
  code where it lags (the extract's notes, `../kernel/croi/docs/perf/07-verdict.md`,
  list the fixes and the order). Done in
  V6h since V6f closed, all on main: the rv64 vulkan-test's robust check,
  Inspector's groups and descriptions (D218), the audio service's
  resampler and per-stream formats (D219: `/svc/audio/new`), boot-desktop's
  frame-pixel waits (item 18), crashd naming a policy crash by its limit
  (item 17's `rc` crash itself waits on its record, on the board), and
  Deskbar's capture lamp (item 10). Owed on the board, which is released to
  a sister project: one run each for D218, vulkan-test's check and D219's
  48,000 Hz device, and a look at the lamp on a screen. What is left is in
  V6h's table.
- **The component review** (`docs/review.md`, 2026-12-10): the scheduler,
  then wave 1, the syscall layer (b901759a) and the task objects
  (00fa7e7b): two kernel panics any program could cause (deep job chains,
  nested VMARs), a use-after-free on exception channels, leaks and inputs
  accepted and ignored, each with a check. Wave 2, the rest of the
  kernel objects (1d5afcc1, 3c2ffab2): objects are destroyed from a
  per-thread list (a chain of channels panicked the kernel), a last
  handle closes a channel, port, interrupt or BTI as Zircon's does,
  bindings are capped, a driver's DMA-window panic and two use-after-frees
  are gone. Wave 3, memory (87eb07a7, c6022886, c3f1a592): arm64's kernel resumed after its own Swift traps (brk #1) since V0, now a panic; snapshot chains are capped at 32, offsets and charges are checked, a pager child can no longer read zeros for file data, a large page that can't be split is cleared whole, and work under a SpinLock is bounded (rules.md), where any program could hold a CPU masked for minutes. The address space's lock is now a Mutex (D221, e80a3b95), so long maps and unmaps no longer hold a CPU masked. What is left is in V6h's table. Next: Irq, Time, Iommu and arch.
- **The croi extract is back in the kernel** (2026-12-09): its refactoring and
  fixes (world-generic handle, suspension, port, channel and TLB modules with
  model checks, NO_MEMORY where the kernel panicked, the ABI freeze and the
  recorded syscall results). Its C++ hot-path port stays in `../kernel/croi` as a measuring
  floor only; its Swift performance fixes (`@inline(__always)` on small
  hot helpers, `me` passed down, early returns, no zeroed scratch) merged
  on 2026-12-09 (5b0f233b); next, in the extract's order (`docs/perf/07`, §4):
  syscall dispatch with the hot calls first, `Scheduler.current` read once
  per call, `-O` on hot files, then the scheduler path, each measured in
  instructions per operation before and after. amd64 and rv64 ran on brimstone.

- **V6f is done** (the owner, 2026-12-08, closed as it stood): its exit
  conditions were run (below, "V6f's exit, as run"), with one budget open,
  `gl.glmark2.shadow`, over its limit by 1% (589 us against 583) after the fix
  for glmark2's slowdown (4c21543d): its 1600x1200 depth pass of 7172 triangles
  may outgrow the tiler heap by the bound and takes the large-pass path. What
  V6f left is in V6h, with that.

- **V0 to V7 are done**: the kernel, the userland, the bring-up link,
  Taisce, the desktop, the Orange Pi 6 Plus and the swarm. amd64 and arm64
  run everything; rv64 runs its whole QEMU suite, tier 1 included.
- **The board** runs VectraOS beside its FreeBSD, its `/data` an encrypted
  volume unlocked at boot by a swarm member.
- **Under way:** V6f, the Orange Pi 6 Plus feature complete: the focus
  board until every device on it is driven (the owner, 2026-11-20),
  the GPU, the video codec and the NPU included. First the Sky1's I2C
  controllers and the RX8900 real-time clock on them (D163), with its
  GPIO controllers. Done: firmware for devices (D164), the GPU's CSF
  image read by mali(3); D173's parts 1 to 3 (parser, page tables,
  interface, scheduler) tested on the host, and part 4 (the Sky1's control
  order, the MCU's VM and the firmware's boot) proved on the board
  (`firmware booted` in mali's status); the `csf` capset served over the
  hardware (devmgr grants a device all its interrupts by index, mali serves
  the JOB and MMU lines, the scheduler's link over the interface is tested
  against the model firmware, the MCU is halted before the supply ends),
  proved on the board by gpu-test: a user stream wrote a GPU timestamp and
  raised its counter, a faulting stream ended only its group, the empty
  job 16 us (D173's first half done, 2026-11-20). The GPU's user side
  (D174) is done on the board (2026-11-21): our SPIR-V compiler for Valhall,
  the core interface with its Mali backend, Loinnir and Radharc composing
  on it with no copies, and the Vulkan layer over the core, which
  vulkan-test (tier 1) passes on Mali and under Venus. The owner then asked
  for the full GPU feature set (D174's amendment): the core, Venus, the
  compiler, the layer and presentation have it (on Mali too, with no copy
  and no CPU wait, 2026-11-23). On Mali every amendment item is done
  (2026-11-23): multisampling, layers, multiview, transfers as GPU kernels,
  sparse resources; polygon modes and more than one viewport stay off (the
  hardware has no polygon modes, and its scissor array faulted on the
  board). OpenGL ES 2.0 and EGL are our own library over the core (D183,
  2026-11-27), with a GLSL ES front end into the compiler; glmark2, a tier
  1 port, runs every scene off-screen on the board above AbyssBSD's
  Panfrost (score 4879 against 3064; docs/boards/orangepi-6-plus/gl.md);
  each scene and the score are budgets at 98% of Panfrost's
  (`gl.glmark2.*`, V6f's), printed by glmark2 and checked by the board's
  run of `esp-board-glmark2`.
  vkmark 2025.01, a tier 1 port, runs every scene on the board headless
  (score 9283 at 800x600 then, 8055 on 2026-12-06 after the conformance
  work, item 16) and in a Radharc window: 6051 then presented mailbox
  (D184, 2026-11-28: Radharc and the Vulkan layer present mailbox as well
  as FIFO, and the display's present no longer holds Radharc's lock), 58
  FIFO at the display's 60 Hz (from 13: Radharc's scanout direct never
  attached, and each frame re-uploaded the windows' chrome;
  docs/boards/orangepi-6-plus/vk.md); its references, panvk on the board's
  Ubuntu with GNOME (D177) and on its FreeBSD with sway, score 2899 and
  2273 headless (VectraOS 3.2 and 4.1 times them, with the same frames:
  frame 100 of every scene matches lavapipe's and panvk's, and panvk's GPU
  takes up to twenty times as long for them) and 2088 and 2539 in a
  window, mailbox as Radharc's (VectraOS 2.9 and 2.4 times them). The texture scenes'
  GPU hang is fixed (no empty tile read), and phong (598 to 5240 FPS: an
  inlined callee's variables were left in memory). A copy before a pass,
  17 ms in Radharc's frame, was the copy kernel's own cost (a thread a unit:
  an 800x600 image 8.8 ms, now 0.7), alone as beside another context;
  loinnir-test judges it beside one. The Vulkan CTS is a tier 1 port
  run as a report (D174's step 7, D205, 2026-11-30): 1361 cases of its
  core groups, on the board's Mali 555 passing, 26 failing, 8 crashing
  at f2d0ac39 (first 383, 150 and 30; under Venus 449, 100 and 34 before
  them); the layer's own crashes and bugs of that run are fixed since, all
  eight crashes gone from the cases that had them (docs/boards/orangepi-6-plus/cts.md).
  The video codec (the linlon-vpu spec): vpu(3) brings the engine up
  and boots its firmware on the board (2026-12-03), and the video class
  (D207, video(3)) is served by a software test codec and by vpu, whose
  H.264 decoder runs on the engine for the class (vpu-test, run by
  board-test, decodes a stream of I_PCM macroblocks of its own writing
  and compares each frame byte for byte, 2026-12-03; with P pictures,
  skipped and mixed, and frames held as references, the same evening).
  The H.264 encoder runs too (2026-12-03; vpu-test encodes six frames and decodes them back on the engine).
  HEVC decode and encode and VP9 decode run the same way (2026-12-04): vpu-test decodes an HEVC stream of PCM and skipped coding units
  byte for byte, as for H.264 (the CABAC written by the test), encodes and decodes back an HEVC clip within PSNR bounds, and decodes a
  lossless VP9 sample of six pictures equal to its source.
  The NPU (zhouyi(3), 2026-12-03): brought up, identified (3 cores) and
  running no-op jobs on the board; its programs come from Arm China's
  Compass compiler on the host (the owner). Our loader for that compiler's
  output runs a compiled ResNet-50 on the board (2026-12-03): the model
  names its sample picture's class in about 2.3 ms. The accelerator class
  (accel(3), D208, accepted 2026-12-03) followed: sessions at /dev/accel/0 load a model
  container (a .vxm made on the host by vx npu convert) and run jobs on
  tensor buffers of the client's, which npu-test drives; a model runs
  again and again, zhouyi writing only the task TCB chain before each job
  (2026-12-03). Next is the class's second backend (V8). Open: which of
  the four TCB words the NPU writes stops a rerun.
- **Logging** (D209, accepted 2026-12-04; the owner asked for fewer
  pages of boot output, the noise in a debug build only, and self-tests
  kept out of the production code): every record has a severity, the
  console shows INFO and above with W> and E>, and `croi.log=` sets a
  level for the kernel and each program (slices 1 and 2); one test
  report for every test program, a passing check at DEBUG and a
  failure at ERROR with what came before it, and status files printed
  only for what failed (slices 3 and 4, 2026-12-04: the board's console
  from 1730 lines with 677 records dropped to 646 with none); writers
  paced, with a `log.dropped` budget of 0 that fails a QEMU test or a
  board run (slice 5, 2026-12-05); the drivers' routine lines at DEBUG,
  and `croi.log=` reaching the drivers devmgr starts, which it had not
  (slice 6, 2026-12-05); a line that has been said not said again, the
  BTI warnings on a board boot 15 for 72, and the launcher's stop
  seeing every service end (slice 7, 2026-12-05); `CROI_DEBUG` and the
  release presets, each release built and booted in `vx ci` (slice 8);
  and the kernel's self-tests and the test verbs linked only into a
  debug build, with a size budget on the release kernel (slice 9, both
  2026-12-05; a release still allows the debugging syscalls with
  `croi.debug_syscalls=on`, the owner). Open: the release bootfs's
  allow list, and performance judged on test hardware, the Orange Pi 6
  Plus: `vx bench` still needs KVM, so nothing runs it there yet.
- **Audio** (V6f item 3, begun in QEMU 2026-11-26, on the board
  2026-11-30, D182): the graph and the buffer as the hardware's are decided
  (D179, D180), and its clock is a counter (D181); audio(3)'s class and
  virtio-snd(3) play and record in boot-audio, and the audio service,
  audio(4), mixes push streams into the leased device in
  boot-audio-service; hda(3) does both on QEMU's HD Audio, and plays on
  the Orange Pi 6 Plus's ALC269 (board-test). Next: its headphone jack,
  capture on the board, DisplayPort audio.
- **Crash records** (V6g item 12, D191, 2026-11-29): a crashed process is held
  by crashd, recorded in `/data/crash` and announced as a notice; a kernel
  panic leaves a checked record in a RAM region the loader reserves, which
  the next boot prints and crashd publishes (crash(6), crashlog(6)).
- **Paused:** V6b, the Orange Pi RV2 (the owner, 2026-11-20). Its
  kernel runs on the board's harts from our own devicetree (D154), V3's
  link and the native suite pass there, 8 of its budgets over their
  limits (the ring's two accepted), its microSD is /data, and power(8)
  keeps its thermal zones and steps its CPUs (D160-D162). The RV2
  notebook's "Handoff, 2026-11-02" is where to pick it up.
- **Next, beside V6f:** V6g, VectraOS installed on the board (the
  owner, 2026-11-28): from a USB stick onto the NVMe beside what is
  there, with its own boot entry, applications from the desktop on the
  GPU, and TLS 1.3 ahead of V10, ready for the native applications.
  Every item is in (2026-11-29), and VectraOS is installed on the
  board's 990 PRO beside FreeBSD, its own entry last, and its exit is
  met on the board (2026-11-29). Since: the GPU-priority right
  (D198) and no service but the launcher holding the whole system
  resource (D201); the installed system updates itself through `vx
  update`, a new ESP holds two copies, and a volume app whose libraries
  changed says "rebuild needed" (D202); A/B slots with trial boots and a
  way back (D204, 2026-11-30; on the board, board-test passed with its
  loader, and a trial of slot b counted its start and wrote the record
  through the firmware; the installed system's 249 MiB ESP needs room for
  two copies before it can take a slot update);
  windows' shadows, a popup per menu level and panels at the screen's
  edge (D200), and apps' own icons in Deskbar (2026-11-29); one UI
  scale per output (D203, 2026-11-30; rio's windows aren't scaled, and a
  window across two outputs has no resampled view). Fixed on the way
  (2026-11-30): the warm boot's timer storm (boot-crash-warm), the
  sampler self-tests' fixed time, the Mali GPU hang (the firmware's
  10 ms shader-core power-off: the cores now stay powered while the GPU
  is, idle power unmeasured, and the firmware's own trace isn't read),
  and amd64's stuck CPU (the panic quiesce list's lock); boot-venus's
  QEMU that once printed nothing in 230 s on brimstone (Venus rendered on
  the GPU driving brimstone's re-probing display; it renders on the AMD
  iGPU there now, and qemu.sh records a silent QEMU's host stacks); four
  checks that judged speed now judge state, and the interrupt suite's
  quiet windows are judged by order (a fire made after the device stops
  is the next packet).
- **V6h, usability** (the owner, 2026-12-08): what V6f's items left, and
  what daily driving the board finds, taken together.
- **Then:** V6b's rest, then the amd64 board (V6c), which waits (the owner),
  then the devicetree boards (V6d, V6e: D154, D155); then compute (V8). Below, after the briefs: what the finished
  milestones left open, then the milestones ahead.
- **Backlog (proposed):** eight items from a review of the Rust
  reenvisioning (`../Vectra-OS`), B1 to B8 below the milestones:
  checks shown able to fail, supply leases, observed confinement and
  coherence, whole-machine checks, and smaller ones.
- **Testing (D88):** `vx test --changed` runs what a change risks, reading
  build files for what they name. Each arch's QEMU tests run in parallel
  and take under 5 minutes, and a check that flakes is removed, not
  retried. The full suite, `vx ci`, closes a milestone.

Milestones run in order. Each one puts in place what the next one
depends on. Board bring-up is attempted only once its dependencies are in
place, each finished in QEMU first (D76).

## V0. Ground — done 2026-10-15

croi lifted in, booting and passing its self-tests on three arches; the
bench, the trace format, `vx`, the size budgets.

## V1. Setup-engine kernel — done

154 calls cut to 91 (D18-D38), the hot calls batched (D39-D42), the one
ring with RingCheck (D43), ports and the debuglog as rings (D44).

## V2. Userland base — done 2026-10-16

One ABI (D45); the floor, Sys, libc, ld, the trace; tier 1 (D47); IPC,
Node and the launcher; time (D48) and `/env` (D81); byte streams (D46);
drivers under devmgr (D74, D83, D84); the console and plumber (D85); the
manual (D86).

## V3. Bring-up link (D15, D77) — done 2026-10-18

`/proc`, crypto, `/net` with cs and dns; 9gate, factotum and `vx cpu`;
warm boot (D101), the link on rings (D103), `trace` (D102).

## V4. Taisce on disk — done 2026-10-18

The block class and virtio-blk (D82, D106); `/data` across reboots with
queries, live queries, whole listings and mapped files; the file budgets
(D105).

## V5. Desktop (D107-D123) — done 2026-10-22

The text stack, UICore and themes as data; Radharc, the SDK and Kit, rio
and vt; Tracker, Deskbar, Settings, workspaces, notices, the lock
screen; the GPU through Venus; guide and hot reload. Shared libraries
for tier 1 followed (D124), and fs's page cache (D131, D145).

## V6. Orange Pi 6 Plus (D69, D125-D147) — done 2026-10-29

The platform, rge(3), NVMe, xHCI and HID, the GPU's first probe, the
desktop on its display (linlon(3), dptx(3)); the native suite and V3's
link pass on the board, and Taisce's crash harness on its NVMe. Four
items were moved out by the owner (below).

## V7. Edge: 9gate and the swarm (D148-D153) — done 2026-10-30

9P2000 to Linux's v9fs (pjdfstest, docs/v9fs-conformance.md) and 9front;
a PC mounting the board's `/dev`; `cpu -h` between nodes; 9P2000.vx
(renames, typed attributes); the swarm (each node's key, the swarm file,
membership as trust, the swarm service); Taisce's S2 (dated snapshots,
send and receive, AES-256-XTS with passphrase and swarm slots). The LAN
bulk read was accepted below its budget (below).

## Carried forward

What the finished milestones left open, by area. Each is work to pick up,
not history; the measurements behind them are in git.

**Kernel and runtime**
- The kernel's budgets on the board: 7 of the native suite's 17 over
  (`syscall.null` 173 ns, `ipc.channel_call` 2.6 µs, `port.wake_median`
  6.3 µs, `counter.wake_median` 5.8 µs, `ring.per_1000_slots` 14 µs,
  `ring.round_trip` 352 ns, `trace.probe_enabled` 60 ns), for D127's
  comparison to judge.
  The scheduler's review was timed there on 2026-12-10: m2 on debug
  kernels from a cold boot, so not to be set against the figures above,
  1e7f6f5e and ade72603 alternating, the medians of five boots each.
  `port.wake_median` went from 5.99 to 5.59 µs and `counter.wake_median`
  from 5.17 to 4.71; `ipc.channel_call` (3.18 and 3.09 µs), `syscall.null`
  (207 ns) and `timer.wake_error_p99` (5.1 and 5.2 µs) are within their
  spread. The ring takes the same on the same CPUs, 11.4 µs for 1000 slots
  and about 0.4 µs a round trip. Ring figures from before ec91c028 may
  not be from the CPUs m2 asked for (1 and 2): a mask set on a thread
  running alone was ignored until it blocked. m2 now takes the two biggest
  and names them (1 and 6 there: 11.6 µs and 399 ns, both still over).
  Those runs were at the clock firmware leaves, and their wakes went to a
  small core (CPU 2). As it ships (a release kernel, at the clock power(8)
  sets, through `vx remote test`; 030b612c, one boot, 2026-12-10, CPUs 1
  and 6), 5 are over: `syscall.null` 132 ns, `ipc.channel_call` 2.03 µs,
  `port.wake_median` 2.81 µs, `counter.wake_median` 2.54 µs and
  `ring.round_trip` 354 ns; `ring.per_1000_slots` is met, 9.1 µs.
  A call's cost is its path, about 10,000 instructions in three system
  calls and two switches, with next to no data cache misses. A port wake's
  is mostly in reaching and waking an idle CPU, which the clock hardly
  moves: traced, 0.83 µs to the wakeup, 0.82 to the interrupt, 1.5 from
  there to user space.
  Accepted for now (the owner, 2026-12-10): on arm64 m2 enforces the
  board's figures as it ships plus ~15% (three boots at 1e069bc4,
  medians: null 131 ns, channel_call 2.12 µs, port wake 2.86, counter
  wake 2.53, ring round trip 352 ns; limits 155 ns, 2.45, 3.3, 2.95 µs
  and 410 ns), and prints the budgets as targets, which stay open.
- fs's read that finds nothing stays (the owner, 2026-12-10). A
  prototype had `channel_read` say when it took the last message, so the
  dispatcher didn't read again. On the Orange Pi 6 Plus (release builds,
  1e069bc4 against 73b0471d, three boots each, alternating; `peer-bench`
  unpinned; medians of the boots) fs's CPU a small read fell from 9.84 to
  9.08 µs, but `small_read` went from 19.93 to 20.29 µs and `tree_walk`
  from 1.62 to 1.69 µs an entry, every boot of it slower than every boot
  without; `read_4k` was within its spread. Why wasn't traced: fs may
  sleep sooner and be woken more often. Not merged; it also renamed a
  field of the frozen ABI.
- `process.spawn_to_main` on the Orange Pi 6 Plus, 3.0% slower, accepted
  (the owner, 2026-12-11): an address space's lock became a Mutex (D221,
  e80a3b95), and spawn maps and faults a new process through it. Release
  builds, three alternating boots each against c3f1a592: 106.5 to 109.7
  µs (limit 200), every boot slower; `channel_call` 2114 to 2132 ns
  (limit 2450). m2 has no page-fault budget, so the fault path itself
  wasn't measured.
- The Orange Pi RV2's ring budgets, accepted (the owner, 2026-11-02):
  `ring.per_1000_slots` about 128 µs (limit 10) and `ring.round_trip`
  about 930 ns (limit 300). Each is the X60's cross-hart line transfers,
  about 130 ns one way with none overlapped; prefetch, Zicbom and
  FastForward's slots didn't reach the limits, and the bench now lets go
  every 64 slots (D159, the RV2 notebook).
- A wake costs ~1.7 µs a hop, 0.75 of it the IPI to an idle CPU; idle
  CPUs keep sleeping in WFI (the owner), so cuts are software only.
- A fresh-page fault spends 0.27 of its 0.93 µs scanning fs's mappings
  linearly (`handleFault`, `mapPresent`).
- The floor's stdout mixes the lines of a process's threads printing at
  once (one line buffer, locked a character at a time).
- `port.wake_p99` (V2's exit, 14.7 µs against 9.1), to compare
  interleaved; arm64's RTCs (rv64's: the Orange Pi RV2's P1 PMIC, time(4)); the warm boot's return in two
  speeds (0.42 and 0.62 s).
- m2 3-5 times slower on the board than under KVM, cause open.

**Files**
- `fs.refault_4k` ~45 µs on the board: BLAKE3 checking the block ~6.8 µs
  (kept, the owner), `NodeBulkChannel.read` growing an Array each read,
  the pager reading one range at a time and never ahead.
- `fs.seq_read_64m`'s limit, and `services.rss` with the cache in it (the
  owner's, D131).
- A pager FAIL faults a mapping's reader instead of returning EIO;
  CrashTests don't cover write-behind.
- A volume filled to its last blocks can't be emptied, and fs then commits
  without end (taisce(4)); nothing holds a writer back while its pages
  wait for a commit (a 512 MiB node writing 256 MiB went out of memory).
- Encrypted volumes: a new one can't be made on a node without a
  keyboard, and fs restarted on one comes back locked (fs(4)).
- The idle desktop's resident memory (the sum of `/svc/launcher/memory`'s
  private and scaled bytes) is within its 256 MiB, judged by `vx bench`
  (`desktop.rss`: 186 MiB, first recorded 2026-12-08).
  `video.vpu.boot_ms` was accepted over its history at 0179645a
  (2026-12-08): the driver reports whole milliseconds, 1 or 2 from boot
  to boot, against a limit of 2 s.
  Read by hand the same day, 45 s after boot at 1680x1050 with a cpu
  session: 178 MiB (Radharc 97, devmgr 24, Tracker 12, fs 12, net 10),
  from 361 on 2026-10-25. The kernel had 637 MiB in use: about 254 of
  page records (32 bytes a page of 32 GiB), 357 of VMOs, among them the
  desktop's 163 MiB boot image, held whole (its NPU model 17, glmark2's
  data 9 and test programs among them), and 23 of heap, page tables and
  the rest.

**Desktop and GPU**
- The GPU: hotplug acted on; per-output scale, EDID names and colour;
  suspend in devmgr's protocol; buffer objects (D121); which desktop
  programs draw on the GPU (UIGPU, D193); `theme.compose.4k` reported
  on the board, 1.47 ms there with direct targets (2026-11-28).
- The shell: Deskbar's tray replicants, GPU and AUDIO gauges, Restart and
  Shut down, and its idle wakeups untested; the Inspector's jobs,
  threads, handles, IPC graph and tracer; Do not disturb.
- Settings' idle wakeups are untested: settings-test's check that an
  unchanged Keyboard pane stays asleep over 3 s failed two runs in three
  on a loaded host (2026-10-31) and was removed; judge it on a quiet
  machine before it returns.
- Themes: Appearance's Edit and Save as theme, an output's layer and app
  rules, Graphite, Indigo Magic and NeXT; themes and fonts on the volume
  (D133, proposed).
- Translucent windows and blur behind them, not designed yet.
- Studio's asks of the desktop (`docs/studio.md` §10, D96): Radharc's
  gated `capture` with damage regions, Deskbar's capture lamp, NV12 and
  P010 buffers.
- The terminal's throughput (D134, proposed).
- Hot reload: TLS in loaded objects, pointer input in HotFrame;
  `reload.module_10k` missed and accepted (1.5 s against 1 s).
- The kit frame's reference images; `cpu -h` from a rio window, not yet
  run; Tracker's slow menus on the board.

**The Orange Pi 6 Plus**
- `boot.console` 118 ms against 100 (deferred): time the kernel's phases,
  start the console earlier.
- The idle desktop's wakeups, 5,582 in 60 s against 0: power's thermal
  poll, and rge's interrupts, which a networked board's budget must
  allow for.
- D127's comparison: VectraOS's own column (its libc needs posix_spawn,
  nftw and clock_nanosleep), the best-mechanism column, and the bench
  drive's, network, loaded-latency, boot_shell and bash rows.
- Firmware as packages per device, amending D4; a tested
  critical-temperature shutdown; HBR3, MST and audio, and the other
  DisplayPort outputs.

**Network and the swarm**
- A held read on /net must not wake itself (fixed in f89b9ea8): IPTests'
  check of it read the process's CPU time, which counts the tests run beside
  it, and failed on a loaded brimstone (2026-11-28); it was removed, and
  returns as a count of the read's wakeups.
- The LAN bulk read, accepted below 112 MB/s (the owner, 2026-10-30):
  84-86 MB/s off the board's export, 111-112 onto it. The board's send
  path is the work: one connection's serial chain (encrypt, write into
  net, segment, send), net's main thread the busiest; a second
  connection adds about 40%.
- 9P2000.vx: memory (a program run from an import needs VMEX), watch,
  query and lease, each waiting for its first user.
- v9fs's remaining pjdfstest failures, each a Node feature: symbolic
  links, special files, owners, modes, atime.
- The `auth` role (a multi-user swarm); `/swarm/pool` is V8's.

**Tools**
- rc and its commands against 9front's (`vx rc-oracle`, D70).
- `esp-cpu` and `esp-board-cpu` go stale unless built by their own
  targets.

## V6f. The Orange Pi 6 Plus, feature complete (arm64)

**Done (the owner, 2026-12-08), with `gl.glmark2.shadow` 1% over its limit. Remaining
work moved to V6h**: what the items below still name as open or next is taken
up there, from daily driving.

The focus board until every device on it is driven (the owner,
2026-11-20), after V6's platform, display and NVMe. Its facts are in
`docs/boards/orangepi-6-plus/`; the hardware's functional specs are
chinese-wall's `sky1-*`, `panthor`, `linlon-vpu` and `zhouyi-npu`
(`../chinese-wall/specs`), which a driver is written from. Each item
lands with its page, its host tests and its `support.tsv` row, and is
checked on the board through the cpu image and a warm boot.

1. **Low-speed buses and the clock** (D163): the Cadence I2C
   controllers (`CIXH200B`) and devices on them as links; the RX8900
   real-time clock (`\_SB_.I2C3.RTC0`) read by the time service on
   arm64; the Cadence GPIO controllers (`CIXH1002`, `CIXH1003`) and
   `GpioInt`/`GpioIo` links. Then SPI (`CIXH2001`) and the USB-C PD
   controllers (`CIXH200D`). SPI and the PD controllers are in
   (2026-12-06; D212 accepted by the owner, 2026-12-07). What needs
   hardware to prove it, and PWM, are moved out of the phase to "When
   the hardware is there or needed" (the owner, 2026-12-06 and
   2026-12-07).
2. **Power:** the idle governor over `_LPI` with the GPT as the
   always-on timer (KP, sky1-soc 03), a CPU frequency governor and
   floor, the little cluster's temperature, a tested critical
   shutdown; the idle desktop's wakeups and resident memory (Carried
   forward). Begun 2026-12-08: a driver's wired interrupt line is no
   longer polled every 50 ms, which took the board's idle desktop from
   20,899 wakeups in 60 s to 3,670; D215 sets what the budget counts and
   how often a cool machine is read. Deep idle waits for a way to
   measure the board's power. The critical shutdown is tested with a
   pretend zone, in QEMU and on the board, and goes by the machine's
   Shut down. No source gives the little cluster a temperature
   (chinese-wall `sky1-soc` 06). The resident memory has its check
   (`desktop.rss`). D216: no demand governor until the board's power can be
   measured, and no floor until something needs it; the kernel is told
   how fast the CPUs run when they are slowed for heat. Tried on the
   board with a pretend zone: every CPU to 800 MHz, a loop about three
   times slower, and back; not by real heat.
3. **Audio:** the audio class (D179, D180; V9's, brought forward), HDA
   (`CIXH6020`) with the ALC269 (sky1-audio), and DisplayPort audio.
   Begun in QEMU while the board is elsewhere (2026-11-26): the graph and
   the buffer as the hardware's decided (D179, D180), audio(3)'s
   directory over each stream's cyclic buffer, and virtio-snd(3), tested
   by boot-audio. Then the clock as a counter (D181) and the audio
   service, audio(4): push streams mixed into the device it leases, on
   an admitted deadline, tested by boot-audio-service. Then hda(3),
   tested in QEMU against `ich9-intel-hda` (boot-audio-hda,
   boot-audio-service-hda), with the Sky1's word-only registers, polled
   RIRB, stream reset and DMA window in it. On the board (2026-11-26):
   sky1-audss(3) and devmgr bring the audio domain up (its RCSU words
   written), and hda(3) plays through the ALC269 from the HDA's 2 MiB
   carve-out (D182), board-test passing, though that only ran the stream:
   no sample had reached the buffer. Heard on the headphone jack
   (2026-12-06): the board's codec table, the jack's pin driven (the
   board has no speaker), the plug sensed late after power-up, the
   DAC's level as `volume`'s `audio` line (a half-scale tone at 0 dB
   overdrove the output), and a barrier before each period (the
   buffer is write-combining). board-test plays a tone
   (5b2331dd). Next: capture on the board,
   DisplayPort audio; the service's resampler, per-stream formats,
   usages and capture.
4. **Display:** the other DisplayPort outputs, HBR3, MST and hotplug
   acted on.
5. **Before the large devices,** the backlog's adoptions (below the
   milestones), in their order: B1 (checks shown able to fail), B6
   (model checks beyond the ring), then B2 (supply leases: mali(3)'s
   power-up loses its own order) with B3 (coherence and own-MMU
   masters as observed) and B5 (one owner a register page). B7, B8
   and B4 fit beside any item. With them, firmware for devices (D164,
   accepted, amending D4; built 2026-11-20): how a device's blob (the GPU's CSF
   firmware, the video codec's) is shipped, named and given to its
   driver: packages in `firmware/packages`, `vx firmware`, board images' `lib/firmware`, and `firmware` record lines that devmgr mounts read only; mali(3) reads its image and reports it. Items 6 to 8 come after.
6. **GPU:** mali(3) from its probe to running command streams under its
   firmware, its MMU and a job scheduler (panthor's spec): D173, its first half done on the board (2026-11-20);
   the user side our own (its §9, from a new chinese-wall spec), then UIGPU's
   buffers and Vulkan compute and rendering (D62, D121). OpenGL ES over
   the core (D183): glmark2's budgets, each scene of its default run and
   the score at 98% of AbyssBSD's Panfrost (`gl.glmark2.*`,
   docs/performance.md), enforced from V6f by the board's run of
   `esp-board-glmark2`, whose last line judges them.
7. **Video codec:** Mali-V (`CIXH3010`, linlon-vpu): H.264, HEVC and VP9
   decode, H.264 and HEVC encode. All five run on the board through the
   video class (D207, 2026-12-04), judged by vpu-test in board-test.
8. **NPU:** the Zhouyi X2 (`CIXH4000`, `CIXH4010`) as a backend of V8's
   `/dev/accel`, whose protocol and CPU executor come forward for it.
   The class and the Zhouyi backend run on the board (D208, 2026-12-03:
   ResNet-50 from the Compass compiler, run again and again); the CPU
   executor is V8's.
9. **USB:** devices beyond HID boot devices. Mass storage moved to
   V6g's item 5.
10. **Screen capture** (the owner, 2026-12-05): Radharc's `capture`
    (D111, D116), its whole-screen grant only, as D175 sketches it; the
    rest of D175 stays proposed. Built and merged (2026-12-06, D210): `capture`,
    drive(1)'s `shot`, the pages and tests; a frame on the board came
    through scanout direct. The bar lamp is built (2026-12-09): Deskbar
    shows who holds `capture`. Open: the scene scripts and frames for
    the site. The grant is asked on the trusted prompt,
    which no frame ever holds (D111, D210). Only physical input answers it, so someone at the board
    allows it always once, which records it, before scripts run over
    `vx cpu`. drive(1) gets a step that saves a frame, so that a scene
    is a script that can be run again. Its first user is the project's
    site, whose screens are QEMU test frames older than the window
    frame (D199), its shadow (D200), per-output scale (D203) and the
    present Deskbar.
11. **GPU load in Deskbar** (the owner, 2026-12-06): built
    (2026-12-06). Deskbar's second gauge is GPU, in place of Frame delay
    (Radharc's `pacing` file stays). The Mali service counts the time jobs
    are on rings awaiting completion (`loadLines`, a pump to the next) and
    serves it as `/mnt/devmgr/dev/gpu0/load`; Deskbar reads it once a
    second on a timed wait while the desktop is active and shows the
    share, and beside it Memory, the share not free (`/proc/memory`). GPU is job time, not shader-core use. The readings share a
    column as wide as "100%". Not for QEMU, which has no Mali driver: a
    dash there.
12. **Bug: menus stay open** (the owner, 2026-12-06 for Tracker's,
    2026-12-07 for Deskbar's): fixed (2026-12-07). A menu closed only on
    a press its own window received, and a press elsewhere goes to
    another window. Radharc already said the window lost the focus; Kit
    now closes its menus on that (kit(2)), a press of any button gives
    the focus, and Kit draws a frame before it takes a press, without
    which a press that arrived with the pointer's move was lost.
    boot-deskbar and boot-tracker hold it.
13. **Bug: Deskbar's clock doesn't update** (the owner, 2026-12-06):
    fixed (2026-12-06). On the board's GPU renderer a clock face drawn
    for the next minute kept the first face's `Pixels.source` (0), so the
    renderer saw the same pixels and kept its copy; it took a new one
    only when Deskbar's window presented, which is why the clock moved
    when something redrew the panel. Each face set now has its own
    source and, like a frame's chrome, is never taken again for its
    window's presents (`Scene.needsUpload`); DecorationsTests holds it.
    The board showed the minute change with vkmark animating. The
    Processor and Frame delay gauges stood still too: `idle` was input
    alone (D114), so with vkmark drawing and nobody typing /proc/cpu was
    closed. The desktop is now active while a window animates (5
    presents latched in a second), and idle 10 s after input and
    animation both stop, so a still desktop keeps the budget "idle
    desktop wakeups over 60 s: 0"; on the board `idle` read `active`
    under vkmark and `idle` once it was killed.
14. **Inspector as a task manager** (backlog, the owner, 2026-12-06):
    **Built (2026-12-06, a88d5601):** the sort, the search and a selection
    that holds, as inspector(4) says; seen on the board. The other
    proposals below still wait for the owner.
    Inspector (inspector(4)) lists every process, but isn't much use as
    it is. Asked for: columns that sort (a click on a header, and again
    to reverse), and a search that narrows the list by name or pid as
    it is typed. Proposed beside them, for the owner to confirm: ending
    a process from the list (a write of `kill` to `/proc/<pid>/ctl`,
    asking first), CPU time and system time in the share (proc(4) gives
    user time alone), a selection that holds through the updates and
    the sort, and the GPU's load beside Processor's once item 11's
    reading exists. It lands with inspector(4)'s page, tests for the
    sort and the filter on the table's model (host tests), and a check
    in its boot test.
    **Built (2026-12-09, D218): groups and descriptions** (the owner,
    2026-12-06; inspector(4) says what it does now). A lay user can't tell that `rge-61:00.0` is their
    network card's driver, and would take it for bloat. The list gains
    a plain-words description for each process and groups under
    headings, so that what runs is explained, not only named.
    - *Groups,* collapsible, each with its own count, CPU and memory:
      Apps (what the user started: the `app` manifests), Desktop
      (Radharc, Deskbar, the console), Drivers (what devmgr bound, a
      row for each device), System services (everything else the
      launcher started), and Other for a process none of those names.
      The table's sort works within a group, a search across them; a
      group with no match is hidden; the groups are Inspector's
      default view, with a plain list one click away.
    - *Descriptions,* one line a process: `Network driver: Realtek
      RTL8126 5 GbE`, `Keeps files on the disk`. There is one source
      (principle 1): a `describe` directive in the service's manifest
      (manifest(6)) and in a driver's `driver.manifest`, a sentence
      the manifest's author writes in plain words, and for a driver
      the device's own name from the match (`rge`'s class `net`, the
      PCI id's name) when it has none. Not a second table in
      Inspector, and not a guess from the process's name.
    - *How Inspector learns them:* the launcher and devmgr already hold
      the manifests; they serve each running process's group and
      description (a `/proc/<pid>/about` line, or the launcher's own
      status), and proc(4) joins them, so Inspector reads one place.
      Open: whether proc(4) or the launcher is that place.
    - *Tooltips and a details pane:* a description is the row's second
      line or its tooltip (Kit has no tooltips yet: a details pane
      under the list shows the selected process's description, its
      group, what it uses and what uses it, from the manifest's `use`
      lines).
    - *Every shipped manifest gets its `describe`,* and `vx man
      --check`'s neighbour fails a service or driver without one, so
      none ships unexplained. It lands with manifest(6), launcher(8),
      inspector(4) and driver pages, host tests of the grouping and
      the join, and a boot check that each process in the image has a
      group.

**Exit:**
- Each device on the board is experimental in
  `docs/hardware/support.tsv` with its test, or moved out by the owner.
- The native suite and V3's exit commands pass on the board.
- D209's slice 8 is in: the release build, booted in every `vx ci`.
- The frames for the site are item 10's remainder, moved to V6h.
- The site's numbers (vectra-os.org, `status.html` and `hardware.html`)
  are brought to the closing commit, each from its own source, each
  captioned with the commit it was read at:
  - the syscall count (`docs/syscall-audit.md`), man pages (`vx man`),
    decisions and principles (`docs/decisions/`, `docs/principles.md`),
    and the size budgets (`vx loc`);
  - the board's medians from `bench/history/sky1.tsv` (boot, GPU, NPU,
    VPU, compositor, power), the board-test check count and
    `log.dropped`, from a recorded `vx bench` run on a committed tree;
  - vkmark and glmark2 scores against panvk and Panfrost on the same
    board, the NPU's ResNet-50 time, and the video codec's five runs
    (`gl.glmark2.*`, vpu-test, the `/dev/accel` run);
  - `hardware.html` from `docs/hardware/support.tsv` (`vx hardware`),
    the level of each row as it stands.
  A number the board hasn't measured says so, and none is rounded up.

**V6f's exit, as run (2026-12-08, code at a0ab1806):**
- The native suite and V3's commands passed on the board (`docs/hardware/runs.tsv`).
  Six of the suite's 19 timings were over their limits, which that run
  reports and does not enforce: `syscall.null` 172 against 100 ns,
  `port.wake_median` 6260 against 2000 ns, and four others.
- `vx bench` recorded at 0179645a, `video.vpu.boot_ms` accepted (whole
  milliseconds, 1 or 2 against a 2 s limit). An earlier attempt ended at its
  first boot, in the video engine's stall.
- `vx ci` ran once and ended failed, at rv64's boot-venus alone; rv64's
  tests then passed with its build tree naming brimstone's AMD Vulkan
  driver, as the other two trees do (V6h, below).
- The site's numbers are updated in the site's own folder, not published.
- **Open:** glmark2 scored 3856 (missing `gl.glmark2.shadow`, 598 us against
  583) and 4234 before the fix below, and 4449 after it, again missing
  `shadow` (589 us); 4816 was recorded on 2026-11-29. No run logged a thermal
  step.
- **The cause** (found the same day, bisected on the board): merge e7c15b39,
  incremental rendering. `rendersIncrementally` counts every vertex of a pass
  in every 8x8 tile, so at 800x600 a pass of about 560 vertices or more (at
  4K, about 32) takes the large-pass layout: two queues, load shaders made for
  the pass, no checksum table. Three short glmark2 scenes: 122 to 124 us a
  frame before the merge, 170 to 175 with it, 128 on main with that layout
  switched off (one run).
- **The fix** (4c21543d): the bound counts a pass's primitives (from each
  draw's mode and instances) and vertices over the bins of 32 pixels, the
  finest of the levels a draw pass now names (mask 0xAA, or 0xAC for a tile over
  1024 pixels). Of the three parts of the large path's cost, the two-queue
  layout is about 17 us, the lost checksum table 11 and the handler's setup
  16 (three short scenes; each one run). The bound's 256 bytes per primitive per
  bin is not measured; the pass of `shadow` and the model of 14348 triangles
  in `shading` stay flagged. Boots differ by about 6% in scenes the fix does
  not touch, unexplained. vkmark was not rerun.

15. **A frame-rate meter over a window** (the owner, 2026-12-06; D211's
    amendment). A window that asks for it gets a small meter drawn in its
    corner by Radharc: the frames it presents a second and the frames that
    reach the display (`5973 / 60` for vkmark in a mailbox window), so a
    screen capture of the real desktop holds the number beside the scene.
    One mechanism, the compositor's (it already counts presents and
    latches): no drawing by vkmark and none on every window. Built
    (2026-12-06): `ctl`'s `meter on|off [ID|TITLE...]`, no grant (D211's
    "Built: the meter"); the glyphs are not scaled with the UI.

16. **Check the vkmark numbers** (the owner, 2026-12-06): checked on the
    board and bisected (the board notes' vk.md, "Rechecked"). Headless
    8055 against 9283 was `cube` and `clear` at half their rate, and the
    cause was vkmark's, not the driver's: the port's frame probe called
    `getenv`, a read of `/env` here, every frame. Fixed (2fad7d22): 8940,
    `cube` 10198 and `clear` 13836, the rest of the gap within what one
    build varies between boots. In a window the lower figures seen on the
    desktop are a window 2.25 times the size (`-s 800x600` is points since
    D203). vkmark has no budgets, so none is re-recorded.

17. **Radharc dies writing to a client that doesn't read** (the owner,
    2026-12-06: fix before the Sky1 work is called done): fixed
    (2026-12-06). Radharc crashed on the board twice (`/data/crash/94` and
    `95`, `policy-error`), losing the desktop and every window. The
    kernel's line, kept for one of them, said why: `code 16`, a write past a
    channel's 3500 unread messages, not a bad handle as first recorded (no
    job sets that policy). Every `windows` connection was subscribed to
    the list's `changed`, and rio's, notices' and one of Deskbar's only
    make calls, so each change stayed queued on them for good. A
    connection now hears `changed` only when it asks (`watch`), once for
    each ask; desktop-test holds it. A window's events and `shortcuts`'
    presses, which queued without limit for a client that had stopped
    reading, are now bounded by what the reader reports (2026-12-07,
    D213); desktop-test holds that too, and with the bound off it dies
    as the board did. Open: the `rc` crash of the same day (`93`, a
    single `Channel.write`) hasn't been looked into.
18. **boot-desktop's frame pixels failed once on amd64** (2026-12-06,
    brimstone, TCG, the clock-face branch at fc56f8b6): "the right
    border's outermost pixel is the darkest", the bottom border's and
    "the corner is marked 22 pixels from it" (158 of 161 checks). The
    two later runs of the branch and the meter's before it passed all.
    Cause not reproduced. The reads were single reads of `pixel` after
    a wait on the left border alone (services/radharc/tests/native/Main.swift),
    so a frame redrawn between them was the likely cause; each now waits
    for its own state (2026-12-09).
19. **Rio's name** (the owner, 2026-12-06): done (2026-12-08, D217). The
    program that shows text windows running rc is `terminal`; "rio" is
    Plan 9's. Radharc and `vt` keep their names.

20. **Bug: frames dip every 22 seconds** (2026-12-07, the owner saw
    vkmark's meter swing): on the Orange Pi 6 Plus the frames shown
    fall to about half for a second or two, in FIFO and mailbox, before
    and after D213. Cause: Radharc composes on a synthetic vblank of
    16,666,667 ns and the monitor runs at 59.954 Hz (16.679385 ms
    between the display's interrupts, in a kernel trace), so the two
    pass each other every 21.9 s, and the traced dip was as the
    display's interrupt crossed the point where Radharc wakes to
    compose. Fixed (D214): the
    display class's `latched` says when each present latched and Radharc
    puts its vblanks there; on the board, 90 s each of FIFO and mailbox
    with no second under 55 frames.

21. **Bug: the desktop was drawn larger than the monitor** (2026-12-07,
    the owner): firmware lights the Orange Pi 6 Plus at 1920x1080 and
    scales it to a 1680x1050 monitor. Fixed: Radharc sets each monitor's
    preferred mode (radharc(4)). The first try broke the display at boot:
    the thread following the outputs was started before the GPU's
    renderer was made, so a mode set at once resized the desk under it.
    It is now started after the desk is set up.

## V6g. VectraOS installed on the Orange Pi 6 Plus (arm64; the owner, 2026-11-28)

A subset of the work ahead, taken out of order so that the board runs
VectraOS as an installed system. It installs from a USB stick onto the
NVMe beside what is there, boots from its own boot entry, runs
applications from the desktop on the GPU, and is ready for the native
applications (V11). It runs beside V6f, whose remaining devices don't
block it. Each item is tested in QEMU first (D76), then on the board.

**Installing**

1. **Partitions on the device** (D185; done 2026-11-28, in QEMU). The GPT reader and writer that
   `vx disk` used moves into the block library, so the device and the
   host share it: the protective MBR, the primary and backup headers and
   entries, 512- or 4096-byte sectors, and an edit that keeps every
   other entry's bytes. A `disk` program lists a disk's partitions and
   its free space, deletes and creates partitions, and sets their names.
   It writes the table through `data`, and sd(3)'s `ctl` takes `reread`
   (refused while a partition is open); there is no `part` or `delpart`,
   as the table on the disk is the one list. It installs into free
   space, which a user may already have on a drive, and never moves or
   resizes a partition, or touches another system's bytes.
2. **FAT32, read and written** (D132, D186), for the ESP: done in QEMU.
   `fs/fat32` is the engine (long names, writes ordered with the
   device's flush, the dirty bit, mkfs), `bin/fatfs` serves a partition
   at `/mnt/<name>` (fatfs(4)), `vx fat` and `vx disk`'s EFI partitions
   use it on the host. boot-fat adds `\EFI\vectra` and `\croi` to an ESP
   that holds other systems' files and checks them whole after a new
   mount; the host's fsck_msdos checks the cuts. On the board it is
   untried: item 3 is its first user, and nothing on the board mounts
   an ESP yet.
3. **The installer image** (`esp-board-install`): a FAT32 stick that the
   firmware boots by its removable path (`\EFI\BOOT\BOOTAA64.EFI`).
   The files it installs are in its bootfs, which the loader loads
   through UEFI, so installing needs no USB mass storage. The installer
   picks a disk with free space, or an existing ESP, makes the
   `taisce` partition there, and writes the loader, kernel, bootfs and
   cmdline into the ESP's `\EFI\vectra` and `\croi`. The board's
   firmware boots a stick, chosen from its UEFI boot menu (the owner,
   2026-11-28). **Done in QEMU (D192, 2026-11-29):** `bin/install`
   (install(8)) lists the disks, plans in free space (a pure plan,
   host-tested: it refuses no free space, a gap under Taisce's 64 MiB, a
   `taisce` already there unless `--taisce keep`, an ESP that isn't
   FAT32 or is too small), makes a new ESP and `taisce` or uses an
   ESP that is there, copies and reads back the files, and asks on the
   console what the command line and the stick's `\croi\install` leave
   open. `esp-board-install` is the Orange Pi's stick, carrying the
   board's desktop (260 MB); `tools/install-stick.sh` makes its disk image.
4. **A boot entry.** The kernel calls no firmware after
   ExitBootServices (the kernel rules), so the loader adds the entry.
   When a request file is on its ESP, it writes its own `Boot####` and
   puts it in BootOrder, before ExitBootServices, then removes the
   request. The installer writes the request. Other systems' entries
   are kept. **Done (D187, amended by D192):** the installed loader has
   never been started by firmware, so the installer's request is on the
   *stick's* ESP, naming the installed ESP by its GUID (`target=`) and
   asking for BootNext and a reset (`next`): the stick's second boot makes
   the entry, `place=last` where another system stays first, and starts the
   installed system.
5. **USB mass storage:** bulk-only transport and SCSI under xhci(3),
   into the block class (from V6f's item 9; V6c's item 1 needs it
   too). It reads the stick after boot, for logs and payloads larger
   than a bootfs. **Done in QEMU (D189, 2026-11-28):** a stick is the
   removable disk of its controller's sd(3) unit, `/dev/sdU<n>`, read
   and written through its GPT's partitions and flushed; boot-usb-storage
   pulls it out, puts it back, and plugs a write protected one in.
   Bulk-Only Transport only (no UAS), the first logical unit, one stick
   for each controller. On the board no stick was plugged in (its
   FreeBSD showed a keyboard and a mouse only): board-test reads a
   stick's table and first sector, never writing it, when one is there,
   and that check waits for the owner to plug one in.
6. **The test:** boot-install in QEMU installs from a `usb-storage`
   stick onto an emulated NVMe disk that already has another system's
   partitions and free space, then boots the disk alone. On the board,
   one install goes into free space on the 990 PRO, beside FreeBSD,
   which stays the board's home for board runs. **QEMU done (D192,
   2026-11-29, 64 s, arm64):** the stick lists the firmware's entries and
   installs into a new ESP and `taisce` on an NVMe disk holding another
   system's ESP (with files), a partition of known bytes and free space;
   the same install into the other system's ESP beside its files with a
   `taisce` kept and the table unwritten; the stick again (entry last,
   BootNext, reset) starts the installed system with fs on the new
   partition; the entry is reused and moved first; the disk alone starts
   it, its volume keeping a file. The other system's bytes, files, table
   entries and the firmware's own entries are checked unchanged. **The board:
   done 2026-11-29** (the owner approved it: unattended, `taisce` p7
   kept, the entry last so FreeBSD stays first): from the Kingston stick,
   booted by BootNext 0006 from FreeBSD, the installer made
   `vectraos-esp` (249 MiB, p8) in the 990 PRO's free space, kept p7,
   wrote and read back the loader, kernel, bootfs and cmdline, and
   touched no other partition; the stick's second boot made `Boot000B
   VectraOS` last in BootOrder, set BootNext and reset, and the installed
   desktop came up from the NVMe (fs's check of p7 passed, the desktop
   up at 1036 ms). It is started again by `efibootmgr -n -b 000B`. The
   first attempt stopped before writing anything: the stick's image
   lacked the mouse service devmgr mounts (fixed, b130773c).

   **Updating the installed system** (D202, 2026-11-29; QEMU; the board's run
   below): the installed image runs the `esp` service (`fatfs --system`) over the
   ESP the installer wrote, a right of the cpu server alone, and `vx update NODE
   --from build/arm64/esp-board-desktop` replaces its loader, kernel, bootfs
   and command line over the cpu link, read back, with no FreeBSD (update(8),
   vx-update(1)). A new ESP is sized for two copies of the files and a margin
   (the board's would be 364 MiB), so an update writes beside the old and
   renames; the 249 MiB one on the board is written in place, which `update`
   says. An app of the volume linked against libraries an update changed says
   `rebuild needed: libraries changed` in status, apps, the log and Deskbar,
   where it failed with `process_start: -42`. boot-install updates the disk it
   installed and starts the second build.

   **A/B slots, trial boots and a way back** (D204, 2026-11-30; QEMU; the
   board is the owner's): the ESP holds two copies of kernel, bootfs and command
   line (slot a is the installer's `croi/`, slot b `croi/b/`) and a 16-byte
   record `croi/slot` that the loader reads and writes before the kernel. `update`
   with kernel, bootfs and command line writes the slot that isn't running and
   changes the record last, to a trial of `--tries` starts; the loader counts a
   start before it makes it and goes back to the last good slot when they are
   spent; the launcher commits a boot that comes up (`update.commit=manual` leaves
   it to `update --commit`); `update --rollback` goes back by hand, and
   `--slots` shows the record. No EFI variable is written. boot-install-slots
   boots six builds in turn and checks the record, each slot and the other
   system's bytes. The board's 249 MiB ESP has no room for a second bootfs: its
   update says `NO SLOT` and writes in place, as before, until it has a bigger
   ESP (a reinstall sizes one). amd64 and rv64 are not run here.

**Applications on the GPU**

7. **Mailbox presents** in Radharc windows (D184; under way
   2026-11-28).
8. **Programs from the volume** (D188; done in QEMU 2026-11-28, the board
   at the merge). An installed app is `apps/NAME/` on Taisce, not in
   bootfs: the launcher reads its manifest and program there, makes the
   program runnable with the VMEX range it holds for push and run (no
   kernel change), and starts it if the file is marked `Program:Executable`;
   Deskbar lists it, and `start` takes arguments. A pushed program is
   kept by installing it as an app, which a reboot finds again. Tier 1
   programs find bootfs's `lib/`. Boot-launch installs, starts with
   arguments and restarts one across fs's restart, with the refusals
   (unmarked, outside `apps/`, asking for hardware); boot-persist
   installs one in a cpu session and finds it after a power-off.
9. **Two GPU applications at once** (done 2026-11-29): the copy before a
   pass, and UIGPU (D193, D121 part 8), so Kit applications draw on the
   GPU. The 17 ms was the copy kernel's own, one thread a unit each
   reading its job from uncached memory, not the other context's: each
   thread now loops over its row, and an 800x600 copy is 0.71 ms (0.83
   beside another context), judged in board-test by loinnir-test's
   `gpu.mali.beside_copy_800x600_us` (vk.md); a mailbox vkmark beside a
   FIFO one scores 5318, the FIFO one at 55 to 60 FPS, and glmark2's
   budgets are met. UICore's display list is one draw of one shader into
   the window's own sRGB frame, the CPU renderer the reference and the
   fallback; `Session.drawOnGPU()` in KitGPU asks for it. On the board the
   kit frame in both shipped themes at 100% and 200% matches the CPU's
   within 3 steps in a channel, in 0.5 to 1.4 ms of GPU time against the
   CPU's 1.2 to 5.2 ms (compose-test); kit-gpu-test, a Kit window in
   Radharc, passes on the board (`esp-board-kit-gpu`) and in boot-venus.
   `theme.compose.4k` is Radharc's compose, which UIGPU doesn't touch:
   1.47 and 1.49 ms on the board, under its 1.5 ms. Open: which desktop
   programs ask for the GPU, damage regions, and the blit kernels' one
   unit a thread.
10. **What daily use needs** (D194; done: tested in QEMU on arm64 and amd64, the board
    run at its merge): Restart and Shut down in Deskbar, through the
    launcher's `machine` tree (the services told, fs's volume committed,
    the devices quiesced, then PSCI or ACPI); key repeat by Settings'
    delay and rate; and the US, UK and German layouts, chosen in
    Preferences. Left: About, a question before Restart, dead keys.

**Ready for the native applications**

11. **TLS 1.3**, moved ahead of V10 (the owner, 2026-11-28): a
    first-party client, with the ciphers D89's library lacks (AES-GCM,
    P-256 and RSA signatures) checked against libsec as D89's are, each
    with its first user (D138). V11's `webfs` is the first. Done
    2026-11-28 (D190): `system/tls`, a library a protocol service links
    over a dialed connection, tls(2); AES-GCM, SHA-384, HKDF, P-256,
    ECDSA and RSA verification in `crypto/lib` against libsec and
    Wycheproof; RFC 8448 and `openssl s_server` on the host, and
    boot-tls against three of them in QEMU. Open: the system's roots
    (the owner's policy; an image ships none), P-384 for the public
    web's intermediates, and a first service that links it.
12. **Crash records,** the design V11's debugger waits for: a held
    crashed process, and a kernel panic record that survives a reboot.
    Done in QEMU (D191, 2026-11-29): crashd holds a crashed process (30 s,
    or for a debugger), writes `/data/crash/N` with typed attributes and
    posts a notice; the kernel's panic record is in a RAM region the
    loader reserves and crashd publishes it at the next boot. boot-crash
    passes on arm64. The Sky1's DRAM did not keep it across PSCI SYSTEM_RESET
    (measured from FreeBSD after the reset); D191 proposes the fallback.
13. **The developer loop** onto the installed board: build on the Mac,
    push to the volume, run from the desktop, hot reload. `vx install
    [--run] NODE PROGRAM [ARG...]` (vx-install(1)) is the push: it copies
    a built program to `/data/apps/NAME/` through a cpu session, writes or
    keeps its manifest, marks it `Program:Executable`, asks the launcher
    to `install` it, replaces a copy that runs (files, stop, install,
    start) and with `--run` starts it with arguments and shows the log
    and status; Deskbar lists and starts it. A tier 1 program loading
    bootfs's `lib/` runs from the volume (D188's untested case), boot-devloop
    in QEMU. **Hot reload for an app of the volume (D195, the owner's
    choice):** its manifest says `hot`, not `reload` (still refused), and the
    launcher serves `/svc/hot`, the app's images in `apps/NAME/hot` made
    runnable by the launcher as it does the program at `start`, so the app's
    HotHost links them and the app holds no VMEX. `vx reload NODE IMAGE
    /data/apps/NAME/hot/IMAGE` is the push (it marks the build before the
    rename). boot-devloop reloads a volume app from the Mac with its state
    kept. An app that doesn't hot reload is iterated with `vx install
    --run`: a copy and a restart.

System updates and rollback come later (the owner, 2026-11-28): their
row stays in "Designs waiting for a trigger".

**Exit:**
- On a board with free space on its NVMe, the stick installs VectraOS
  beside the other system. With the stick removed and the board power
  cycled, the board boots VectraOS's desktop from its own entry, with
  `/data` on Taisce, and the other system still boots from its entry.
  Met on the board 2026-11-29 (item 6), the entry last at the owner's
  choice, so the installed system starts from its entry when chosen
  (BootNext or the firmware's menu); and its own restart, through
  `/svc/machine/ctl` as Deskbar's Restart does, returned the board to
  FreeBSD in 60 s (2026-11-29). A mouse plugged in after boot attached
  there but delivered no input (fixed in xhci, 05ab6b50: every HID
  interface gets SET_IDLE and its report descriptor read).
- glmark2, vkmark and a Kit application start from Deskbar, installed
  on the volume, and two GPU applications run at once at the display's
  rate, judged by budgets. Met on the installed board 2026-11-29:
  vkmark-vol, glmark2-vol and inspector-vol, installed with `vx install`,
  were started from Deskbar by the owner; vkmark and glmark2 ran at once,
  each in its window (vkmark 2772 beside glmark2, which met its scenes'
  frame times far under the display's period), Radharc missing no frame.
  It showed a bug: vkmark's mailbox presents, thousands a second, flood
  Radharc's loop, so the pointer and a Deskbar click stalled for a while
  (fixed, 1cbdb2dc, judged by desktop-test's flood check); rio crashed
  twice at the installed desktop's start and was restarted (fixed: EL0
  wfe trapped, so a contended Mutex killed it, fd7a4507).
- TLS 1.3 reaches a reference server on the host (boot-tls; met 2026-11-28).
- boot-install passes in QEMU (met 2026-11-29).

## V6h. Usability, from daily driving (arm64; the owner, 2026-12-08)

The place for what using the board every day turns up: bugs, rough
edges and missing pieces, gathered here and taken together. It starts
with what V6f left. New findings are added as rows, with the date they
were seen.

| From | What's left |
|---|---|
| V6f item 2, power | deep idle over `_LPI` with the GPT as the always-on timer, which waits for a way to measure the board's power; D216's governor and floor with it |
| V6f item 3, audio | capture on the board; DisplayPort audio; the service's usages and capture; a run of the resampler on the board's 48,000 device (D219 was tried in QEMU only) |
| V6f item 4, display | the other DisplayPort outputs, HBR3, MST, and hotplug acted on |
| V6f item 9, USB | devices beyond HID boot devices |
| V6f item 10, screen capture | the site's frames, below |
| V6f item 14, Inspector | ending a process, system time in the share and the GPU's load beside Processor's (proposed) |
| V6f item 17 | the `rc` crash of 2026-12-06 (`/data/crash/93`): its record is on the board; crashd now names a policy crash by its limit, so read 93 when the board is back |
| V6f item 18 | boot-desktop's frame pixels failed once on amd64: waits added, not reproduced |
| Known issue 14 | vpu-test stalls in about 2 starts in 100; at the start of 2 of about 10 board boots on 2026-12-08, both at the H.264 encoder |
| Closing V6f, 2026-12-08 | `gl.glmark2.shadow` 1% over after the bound's fix (4c21543d); measure the heap one primitive of a bin takes, then lower the 256 bytes the bound assumes (a value set too low wedges the GPU), or let the large path be cheaper (a checksum table kept, as the reference does); the unexplained 6% between boots; rerun vkmark |
| Closing V6f, 2026-12-08 | no merge check runs the board's glmark2 or vkmark, so the slowdown merged on 2026-12-02 (e7c15b39) went unseen until 2026-12-08; whether merges that touch `graphics/core/mali`, `graphics/mali` or the OpenGL ES and Vulkan layers add `esp-board-glmark2` (its budgets) to their gate is the owner's call |
| Closing V6f, 2026-12-08 | the native suite's timings on the board, 6 of its 19 over their limits and reported, not enforced (`syscall.null` 172 against 100 ns, `ipc.channel_call` 2556 against 1600, `port.wake_median` 6260 against 2000, `counter.wake_median` 5410 against 2000, `ring.round_trip` 387 against 300, `trace.probe_enabled` 62 against 30), unchanged from the 7 of 17 carried forward under Kernel and runtime, for D127's comparison to judge |
| Component review, wave 1, 2026-12-10 | single-step set at THREAD_STARTING isn't armed: the start frame carries pc, sp and three arguments, not SPSR.SS or TF (`UserTraps.enter`); `Exceptions.isCanonical` tests the user range, and its name should say so |
| Component review, wave 1, 2026-12-10 | not done, by choice: handle_close's unbounded count has no kill check (as Zircon's); two publishers of the topology or power page can leave the older values; PROCESS_VMOS and HANDLE_TABLE build the whole list for a size query, and batched port calls look the port up per packet (not measured) |
| Component review, wave 2, 2026-12-10 | not done, by choice: object_bind's at-once fires lend no profile; UniqueArray growth traps on an empty heap (objects.md says so); a handle table grows under its lock (16 MiB at a million handles); crashd still names policy code 19, which nothing raises |
| Component review, wave 2, 2026-12-10 | a bind already holding a port can register after that port's last handle has cancelled its bindings, and then holds the port until the bound object closes (reasoned, as in Zircon); a BTI's detach behind an IOMMU is checked by DmaLifeCheckTests only, as no boot has an IOMMU-backed BTI to close |
| Component review, wave 3, 2026-12-11 | setCachePolicy: a mapping written while the cache is cleaned can lose its bytes to an old dirty line (named in the code); the bounded reclaim walks and that race have no check, needing timing or a second CPU; the mapping cap (16384) was measured in QEMU (63 at most), not on the board's desktop; InterruptSuite's "an overrun reported" timed out once on brimstone's amd64, not seen again |

**The site's frames** (moved from V6f's exit):

- drive(1) scripts in `docs/boards/orangepi-6-plus/` take these frames
  of the board's desktop through `capture`, on the release build at
  1920x1080: the desktop with Deskbar, Tracker, the terminal and
  Inspector; a GPU benchmark in a window; Deskbar's menus; Tracker's
  folders and a live query; a page plumbed from the terminal into Guide;
  Neon Tab with Appearance; a tiled workspace; notices and their drawer.
- Those frames replace the screens on the site (vectra-os.org, outside
  this tree), each captioned with its image and commit. The trusted
  prompt and the lock screen, which `capture` can't read, are QEMU
  screendumps captioned as such. No frame shows a user's name, a public
  address or a node's name (the LAN's address may show), and none is
  retouched.

## V6b. Orange Pi RV2 (rv64)

The rv64 board (D51), after V6's board (D69) and on the same V3 link.
Its facts are in `docs/boards/orangepi-rv2/`, and its handoff, where
to start, in that notebook's "Bring-up": it is driven from the Mac
Studio, which has the SD card slot (the owner, 2026-10-30). The
firmware path is decided: the loader reads the DTB first (D51). rv64
builds and tests against RVA22 in QEMU (`-cpu rva22s64`) before the
kernel runs on the board.

1. **Console first:** the loader and kernel print through UART0, a
   16550-style UART at `0xd401_7000` with 32-bit registers 4 bytes apart.
2. **The platform:** 8 harts through SBI HSM, the PLIC, the SBI timer,
   and DMA within each bus's window, with no IOMMU.
3. **Ethernet:** a K1 EMAC driver in the net class (RGMII, Motorcomm
   PHYs), whose bus reaches only the first 4 GiB of DRAM. It is the
   first device devmgr finds in a devicetree, so D154's pieces come
   with it: `lib/fdt`, `vx dtc` and our trees on the ESP, `bus/dt`, and
   links to the APBC and APMU clocks and resets.
4. **The V3 link on the board,** as for V6's.
5. **Then the rest:** eMMC and microSD (SDHCI, below 2 GiB, done), PCIe
   with a DesignWare MSI backend (written, D156: k1-pcie(3) and its PHYs
   and slot power, devmgr binding what it finds, the kernel's MSI frames;
   the link waits for a drive), USB 3 for HID (done), the P1 PMIC's
   power-off (done; reset is the SoC's watchdog, which also runs as the
   kernel's: done), the thermal sensor, its zones' critical trips
   kept by power(8) (D160, done), and the CPUs' clocks and supply
   stepped by power(8) at a passive trip (D161).

**Exit:**
- V3's exit commands pass against the board.
- The native suite passes on the board through the serial budget scrape.
- RV2 power-on → console, and warm-boot turnaround, are within budget.
- The RV2 and its required components are experimental in
  `docs/hardware/support.tsv` (D66).

## V6c. The AMD tower (amd64)

amd64's first board (D69): the Ryzen 9 7900X tower, after V6b and on
the same V3 link and Realtek driver. Its facts are in
`docs/boards/pc-7900x/`. It boots from a USB stick only, when the owner
frees the machine; its disks hold other work.

1. **Console first:** the board has no serial port (no SPCR, DBG2 or
   16550), so the console is a GOP framebuffer text console (V6's item
   5), or a PCIe serial card whose address the loader is told.
   **Queued (owner, 2026-10-24): logs to a USB stick,** in case the
   serial card isn't here in time: the console's log written to the
   stick the tower boots from, read on the dev machine afterwards. It
   needs USB mass storage first (bulk-only transport and SCSI, under
   xhci(3), into the block class; xhci drives HID and hubs only today),
   then FAT32 written as well as read (D132, amending D8), which UEFI
   loading needs anyway: a node writing its own ESP. The log is a file
   on the stick that the dev machine opens anywhere.
2. **The platform:** xAPIC as firmware leaves it, the LAPIC one-shot
   timer (no TSC-deadline on AMD), and AMD-Vi with interrupt remapping:
   croi's K12b, tested so far only in QEMU.
3. **Ethernet:** the RTL8125, through V6's Realtek family driver.
4. **The V3 link on the board,** as for V6's.
5. **Then the rest:** NVMe (Taisce's volumes, as V6's) and xHCI for HID. The Radeon 610M (RDNA 2)
   waits for D62's desktop track.

**Exit:**
- V3's exit commands pass against the board.
- The native suite passes on the board through the console budget
  scrape.
- Power-on → console, and warm-boot turnaround, are within budget.
- The tower and its required components are experimental in
  `docs/hardware/support.tsv` (D66).

## V6d. Orange Pi 5 Plus (arm64, devicetree)

The second arm64 board and the first arm64 one with a devicetree
(D154), on mainline U-Boot's EFI (the owner, 2026-10-31). Its facts
are in `docs/boards/orangepi-5-plus/`. It needs D154's pieces from V6b
(`lib/fdt`, `vx dtc` and the shipped trees, `bus/dt`, links), and adds
arm64's tables.

1. **arm64's tables from the tree,** first on QEMU's `virt` with no
   ACPI, then the board: UART2 at 1.5 Mbaud, the GIC-600 with the ITS
   fix (erratum RK3588001), PSCI.
2. **PCIe:** the DesignWare host and its PHYs, with the CRU's clocks
   and resets as providers; then NVMe and the RTL8125s, for the V3 link.
3. **Then the rest:** the fan (failing safe), eMMC and microSD, USB 3.

**Exit:** V3's exit commands and the native suite pass on the board;
the board and its required components are experimental (D66).

## V6e. VisionFive 2 (rv64, below RVA22)

A small, old rv64 board, run through fallbacks (D155): four U74 harts
at `rv64gc_zba_zbb`, no V, Svpbmt, Zicbom or Sstc. Its facts are in
`docs/boards/visionfive-2/`. It comes after V6b, on the same DT path.

1. **The floor dropped** (D155), after the K1's cost is measured on the
   RV2, and the kernel's boot-time fallbacks.
2. **The board:** the console, four harts, the L2 controller's flush as
   a board rule, then the PLDA PCIe host for NVMe and the USB hub, and
   the DesignWare MACs.

**Exit:** V3's exit commands and the native suite pass on the board;
the board and its required components are experimental (D66).

## V8. Compute

- **The Q8B's bring-up first** (D69: it moved here from the first board's milestone, since the CDSP
  and the Adreno need it), on V3's link:
  - Console: the loader and kernel print through the GENI UART (SPCR
    interface type 0x13), a polled driver after AbyssBSD's
    `uart_dev_qcom_geni.c`, with a register-level model test, since QEMU
    has no GENI. It needs a 1.8 V USB-serial adapter on the 40-pin
    header: pin 6 GND, pin 8 TX (gpio63), pin 10 RX (gpio64). Never
    connect it to the 3-pin header by USB-C, which is 12–20 V power in.
  - The platform: GIC with ITS, SMP across the A78C and X1C clusters,
    PCIe segment 4 behind UEFI's TC9563 switch, and the SMMUv3 under the
    hypervisor's rules (AbyssBSD's `lessons.md`).
  - Ethernet: a TC956x driver (XGMAC2, XPCS, QCA8081 PHY) in the net
    class, after AbyssBSD's `tcx` driver and `ethernet-tc956x.md`, with
    the DMA address offset of `0x10_0000_0000`.
  - The V3 link on the board, then NVMe, `qcom-gcc` and USB for HID.
  - The Q8B and its required components become experimental in
    `docs/hardware/support.tsv` (D66).
- The `/dev/accel` class and its first `.vxm` payload came forward for the
  NPU (D208); TOSA as the second payload kind, the `vxc` host compiler
  (ONNX/StableHLO → TOSA) and the CPU TOSA executor.
- The swarm's `/swarm/pool`: leases for accelerators, and remote
  `/dev/accel` (from V7, D148).
- The CDSP backend on the Q8B: a first-party FastRPC driver following
  AbyssBSD's NPU notes.
- Adreno Vulkan compute.

**Exit:**
- One `.vxm` runs on the CPU, the CDSP and Adreno, with results checked
  against the CPU reference.
- The camera → NPU → render path does 0 CPU pixel copies.

## V9. Games (D176)

- A reference game: a frame-loop intent, input and audio rings, Vulkan.
  Its design is `docs/game.md` (proposed): a brick breaker with 3D
  particles, synthesised effects and a high-score board.
- Audio output, which the game needs first and V14's player reuses: an
  audio device class fed by a ring, with drivers for virtio-snd in
  QEMU, HD Audio on amd64 and the Orange Pi 6 Plus's output. No
  milestone before this one plays sound.
- Record and replay over the hot-reload state block (D92).
- **Designs to write when V9 starts** (placeholders, from the NeoDarwin
  API study, carried by both donors):
  - Game controllers: one HID gamepad class with per-family drivers and
    a controller database as data (F-214; todhchai SDK §6, NeoVectra's
    `/dev/input/gamepads`).
  - Variable refresh and tearing for the frame intent (todhchai's game
    mode).

**Exit:**
- The reference game runs with hot reload and looped replay, with no
  frame missed at a reload (`reload.frames_missed`).

## V10. The Ghost (D90, proposed)

The opt-in, local-first agent (`docs/ghost.md`), on V3's `/net` and
factotum, V4's Taisce, V5's trusted path, V7's swarm and V8's
accelerators. Earlier milestones design in what it needs
(`docs/ghost.md` §11): effect classes in `.schema`, structured
failures, a Taisce origin attribute, non-realtime GPU queues, and the
executor's decoding ops in V8's `.vxm` format.

1. Watchers, signatures and insights, with no model.
2. The CPU runner and local models, as `.vxm` from `vxc`.
3. The GPU and NPU runners, and placement.
4. Evolution and automation (and the time trigger, `docs/ghost.md` §13).
5. Frontier providers, over V6g's TLS 1.3 client.

**Exit:**
- On the Orange Pi 6 Plus, a planted driver failure yields a cited
  insight from a local model, whose fix runs and undoes.
- An automation the Ghost wrote runs with the Ghost disabled.
- The Ghost's budgets (`docs/ghost.md` §10) are green.

## V11–V16. Native applications (D95, D96, proposed)

The applications that both NeoVectra and todhchai planned
(`docs/apps.md`), under one axiom: the web is hypermedia content,
not an application delivery device, so applications are native and
the browser runs nothing it fetches. Each is our own code speaking
existing protocols and formats, as a stated profile within a line
ceiling that the milestone sets as its first step (`vx loc --check`);
every exit below includes its components within their ceilings. A
protocol is a service that keeps standard files in Taisce, and an
application is a live query plus that service's node. Each
milestone adds the kits its applications need, grown from those
applications (principle 22). Studio may move up to follow V14
directly; that is the owner's call (`docs/apps.md` §9).

### V11. Reading and writing

- **The browser:** its own engine, from the WHATWG specifications,
  with a stated CSS profile and no JavaScript: links and forms are its
  only interactivity. It also reads Gemini, Gopher and CommonMark.
  `webfs` serves HTTP/1.1 over V6g's TLS 1.3 (D190). With it come two
  of TLS's choices (the owner, 2026-11-28): which roots an image trusts
  (it ships none until then), and P-384, which Let's Encrypt's ECDSA
  chains need.
- **The editor:** Acme's architecture, sam's structural regular
  expressions, LSP to language servers on the developer's host over
  cpu (none on the device, D4), and Git written first-party.
- **The debugger and trace viewer:** DWARF 5, through `/proc`.
  Design to write when V11 starts (placeholder): crash records, from
  todhchai M7's debugd (post-mortem attach to a held crashed process)
  and NeoVectra's `/tmp/crash/N`, and a kernel panic record that
  survives a reboot.
- **Translators** for images, fuzzed and checked against host oracles
  (D89's pattern).

**Exit:** the browser renders the manual and a reference set of
documents within its page budget, and the editor edits, builds and
debugs a VectraOS program over cpu.

### V12. Communications

In this order: feeds (Atom, RSS), mail (IMAP4rev2, SMTP, MIME), contacts
and calendar (CardDAV, CalDAV), chat (IRCv3, then XMPP with OMEMO), and
social (ActivityPub, then AT Protocol and Nostr). Each protocol is one
service per account, with its keys held by factotum. ActivityPub's
profile includes PeerTube's videos and channels, VectraOS's answer to
video sites (`docs/apps.md` §7): a followed channel is a live query,
and a video plumbs to V14's player.

**Exit:**
- Each service interoperates with a reference server run on the host.
- An idle inbox costs no wakeups.
- No application process holds a socket or a key.

### V13. Documents

Write, Sheet and Show save ODF as their own format, with OpenFormula
for formulas. OOXML, CSV, Markdown and EPUB come in through
translators, and output is tagged PDF. One typesetter, one formula
engine and one PDF writer serve all three, and the browser's printing
too. There are no macros.

**Exit:** each application round-trips the ODF conformance documents
it claims, and opens a reference set of OOXML files.

### V14. Media

- **The media pipeline** is processes on rings, shown in the patch bay.
- **Decoders:**
  - images: PNG, JPEG, GIF, WebP, AVIF;
  - audio: FLAC, Opus, Vorbis, MP3, AAC-LC;
  - video: AV1 and VP9 in software, then H.264 and HEVC on each
    board's video unit (the Sky1's Mali-V), and H.264 in software
    where there is none (`docs/apps.md` §11, question 5).
- **Containers:** Matroska and WebM, MP4, Ogg.
- **Streaming:** progressive HTTP and an HLS client (RFC 8216), for
  video on demand and live; no DASH.
- **Applications:** the player, music and photos.

**Exit:**
- 1080p60 AV1 plays on the Orange Pi 6 Plus with no CPU pixel copy and
  no dropped frame.
- Every decoder matches its oracle.
- A video from a PeerTube instance run on the host plays over HLS,
  H.264 with AAC, from a channel followed in V12's social service.

### V15. Studio (D96)

Streaming and recording for creators (`docs/studio.md`):

- capture, game, camera (UVC), audio and remote sources;
- scenes in Taisce;
- a realtime mixer;
- hardware encoders first, with Opus and AV1 in software;
- outputs to RTMP(S) and Enhanced RTMP, SRT, WHIP and HLS;
- recordings and a replay buffer.

The Recorder is Studio with a file as its only output.

**Exit:**
- An hour's 1080p60 stream from the Orange Pi 6 Plus to an RTMP server
  and to its own HLS origin at once drops no frame and makes no CPU
  pixel copy.
- The reference game holds its frame budget while being streamed.
- Studio's budgets are green.

### V16. Calls and remote windows

- Voice and video calls on WebRTC's media path only (ICE, DTLS-SRTP,
  RTP; no data channels or SCTP)
  and Opus, reusing V15's encoders and WHIP's stack. Signalling is
  XMPP's Jingle, through V12's service.
- Remote windows across the swarm as encoded surface streams, which
  also show a web application running on another machine (D95), with the
  latency target an open question (NeoVectra 02 §9).

**Exit:** a call between two VectraOS nodes, and one with a standard
WebRTC peer, within the latency budget; a remote window on the LAN
under its frame budget.

## Backlog: from the Rust reenvisioning (proposed, 2026-11-20)

A review of `../Vectra-OS` (its `docs/kernel/01` to `13` and
`docs/HANDOFF.md`) against croi and the drivers. Its kernel is younger
and narrower (arm64, one CPU, one lock), so none of its structure is
taken: not its twelve objects, its single lock, its static manifest or
its WaitSet. What is taken is how it models a SoC and how it shows a
check can fail. Each item is proposed until the owner schedules it; an
item that changes a mechanism gets its decision when it starts. In the
order they'd be done:

| | Item | Size | Fits with |
|---|---|---|---|
| B1 | Every check shown able to fail | done (2026-11-20), stopped at the tool | — |
| B2 | Supply leases: a register window that depends on its power | done (2026-11-20, D169, D170): the G720 off and on under a running desktop | — |
| B3 | Confinement and coherence as observed | done (2026-11-20, D168) | — |
| B4 | Checks over a whole machine's description | done (2026-11-20, D171): the Sky1's tables pass; the RV2's EHCI VBUS bits in the APMU's page open | V6f; V6d and V6e's trees |
| B5 | One owner a register page | done (2026-11-20, D167) | — |
| B6 | Model checks beyond the ring | done (2026-11-20): the PMT and BTI lifetimes | — |
| B7 | A board run that ends itself | done (2026-11-20): a wedged board-test run on the Sky1 reported its waiter and reset itself | V6f |
| B8 | A count of `unsafe` in drivers | counted and held (2026-11-20, D172); DriverHost's safe forms open | any milestone |

### B1. Every check shown able to fail — done 2026-11-20, stopped (the owner)

`vx mutate` (D165) is in place with its five-minute limit, and
RX8900Tests' mutants are all caught; no further suite gets mutants (the
owner, 2026-11-20: not worth their run times). The plan as written
follows, for the record.

A clean result is suspect until each safeguard it rests on is removed
and the check catches the removal. There, this found properties that
held of nothing, a safeguard that did nothing (the state count the same
without it) and a checker that asked the kernel for the answer under
test.

- **Design impact.** `vx` gains a step (`vx mutate SUITE`) that builds
  copies of the tree, each with one named edit, and runs the suite that
  should catch it; an edit must apply exactly once, a survivor is said
  with why it survives, and unbroken controls run among them, so a busy
  machine's failure isn't taken for a catch. The edits are a file beside
  each suite. In Swift (D14), run on copies, never in place. Not in
  `vx ci`: a milestone's exit, or by name while working (D88; rows in
  `docs/risk.tsv`).
- **Limit:** a run takes at most five minutes (D165), so a suite is
  mutated only if its mutants fit. RingCheck doesn't: one run takes 92 s
  (2026-11-20), and its safeguards stay shown by the checker's own broken
  variants. The QEMU suites (`dma`, drivers, interrupts, the IOMMUs')
  take a boot each, so they qualify only with a short list.
- **Exit:** `vx mutate` in place with its limit, and each suite that fits
  it has a mutants file whose mutants are all caught or explained.

### B2. Supply leases — done 2026-11-20

D169 (the kernel's supply object and its three calls) and D170 (devmgr
holding them in its graph's order). On the Orange Pi 6 Plus the G720
 was powered off and on under a running desktop, mali's power-up has no
 order of its own, and no SError came of it. The plan as written follows.

**Kernel half done (D169):** `supply_create`, `supply_bind` and
`supply_end` (246-248), the state machine checked as SupplyCheckTests,
the boot self-test and the budget `supply.end_to_clear` (limit to be set
from hardware). devmgr, scmi and the reset controller, and mali(3)'s
power-up, are the other halves.

Today a device's power-up order is each driver's convention through
devmgr's links (D154's item 4 orders binding, not removal), a touch of
an unpowered block is an SError, and croi panics on any SError. There,
a window is derived from a lease on what powers it: to end one the
kernel asks the holder, and at a deadline unmaps the window, masks its
interrupt and aborts its stream, and only then tells the provider it
may cut. The stray access becomes a page fault in one driver host. It
runs on their Sky1 for DPU4 and the G720.

- **Replaces** (principle 1): the order kept in each driver, and most of
  the open "SError delivered to the faulting process".
- **Kernel.** Kept on Zircon's objects: a physical VMO made from an MMIO
  resource can be given a *supply*, an object its provider holds.
  Ending it runs, in order: a signal to each holder's port; at the
  holder's release or the deadline, every mapping of the VMO unmapped
  and shot down (interrupts on, never under the scheduler lock), the
  interrupt objects bound with it masked, the BTI's domain set to
  abort and waited out; then the provider's signal. A provider has a
  deadline too. New calls (the audit's count rises from 91), a new
  entry in the lock orders (supply -> aspace -> vmo; supply -> IRQ
  table; supply -> IOMMU unit), a section in `drivers.md` and an entry
  in `zircon-divergences.md`.
- **What a deadline can't do.** A master the kernel doesn't translate
  (B3) can't be aborted: its pins stay quarantined until its provider
  reports a reset. A foreign processor (the PM core, a DSP) can't be
  forced: the supply ends *pinned*, and the provider leaves it on.
- **devmgr.** The provider graph gains its other direction: a provider's
  driver holds the supplies of what it feeds, joined where a device
  needs several (the Sky1's largest has 5), and devmgr refuses a graph
  with a cycle or a supply with no root (B4). scmi(3), devmgr's `_ON`
  and the reset controller become providers of supplies rather than
  steps a driver calls.
- **Drivers.** DriverHost's `Registers` becomes a borrow of the grant
  (`~Escapable`, the Lifetimes feature), so a view can't be kept past a
  release; a quiesce is a packet on the host's one port, at a point the
  driver chose; firmware's state is looked at first (a device may be
  inherited running).
- **Not covered:** core idle and hardware clock gating (too fast for a
  lease: a table of which idle states each timer allows), and a cut
  firmware makes by itself (a thermal trip), which stays an SError.
- **Budget and check:** the time from an end to clear, with its limit
  (performance.md); the supply's state machine under B6's checker with
  B1's flaws; on the board, a driver that reads on after its supply is
  cut faults and the board runs on.
- **Exit:** mali(3)'s power-up has no order of its own, and the G720
  powered off and on under a running desktop without a power cycle.

### B3. Confinement and coherence as observed

- **Coherence has a source.** devmgr takes a device's coherence from
  `_CCA`, coherent when there's none (`Devices.swift`); the Sky1's GPU
  says 1 and isn't, and its NPU ran ten times slower on the wrong
  memory type. A manifest (or a board rule, D126) states the observed
  value with where it was seen, and it wins over firmware's; a
  DMA-capable device bound on firmware's word alone says so in devmgr's
  `status`.
- **Own-MMU masters are unconfined.** The G720 and the Mali-V translate
  through tables their driver writes, so no SMMU confines them and the
  driver is trusted with all of memory. Their BTIs are the passthrough
  kind with its WARNING, whatever the IORT says, and `vx hardware`
  prints each board's trusted base: every driver whose master the
  kernel doesn't translate, and every SMC range whose calls take
  addresses.
- **Quarantine has a rule.** Nothing in drivers or services calls
  `bti_release_quarantine` today. A translated device's quarantined
  pins are released once its domain is detached; an untranslated one's
  only after its provider reports the device reset (B2), and are
  charged to devmgr's account meanwhile.
- **Design impact:** devmgr's device record and manifest grammar,
  `support.tsv`'s columns, dma(2)'s and devmgr(8)'s pages. No kernel
  mechanism.
- **Exit:** every DMA-capable device on the Sky1 has a stated source for
  its coherence, and `vx hardware` lists its trusted base.

### B4. Checks over a whole machine's description

Their generator refuses a chip that doesn't check out, and over their
own hand-written tables it found a video codec granted to the console.
A second description format would break principle 1, so the checks run
on what we have: our trees (D154, `vx dtc`) and devmgr's provider
record built from a board's captured ACPI tables.

- **Checks:** register ranges that overlap unless one nests the other;
  an enabled device no manifest matches and nothing marks as left
  alone; a supply graph with a cycle, or a supply with no root or no
  provider; a master whose IOMMU has no supply of its own (the Sky1's
  display SMMU is in a power domain); an interrupt with two owners; a
  stream id in two devices on one unit; a register page split between
  two hosts (B5); a driver's register offsets against the spec's tables
  where chinese-wall has them.
- **Design impact:** `vx dtc --check` and a host test over each board's
  captured tables (`docs/boards/*/`), in `vx ci`; each check lands with
  a description that must fail it (B1). The device record gains what
  the checks need said: a device left alone on purpose, with its
  reason.
- **Exit:** the Sky1's captured tables and the RV2's tree pass, each
  check with its failing control.
- **Done (2026-11-20, D171), but for one finding:** `vx dtc --check` and
  `BoardCheckTests` run seven of the checks (a driver's register offsets
  against the spec's tables, and a supply with no root beyond a link with
  no provider, are not done: D171 says why) over devmgr's own model, with
  a control for each; devices left alone are `leave` records
  (`drivers/left-alone`). The Sky1's tables pass. The RV2's tree has one
  open finding, for B5's rule: its two EHCI controllers' VBUS words are
  in the APMU's page, which k1-syscon owns; ehci(3) needs a syscon link
  through the APMU's tree, and the test names the finding until then.

### B5. One owner a register page

An MMIO resource grants every page it touches (Zircon's non-strict
validation), so two hosts whose registers share a page each get all of
it, and the MMU can't keep them apart. On the Sky1 mailbox 6's page
holds SCMI's shared memory and every CPU's CPPC register, which power(8)
maps (D130) beside scmi(3).

- **Design impact:** devmgr grants a page to one host (exclusive
  resources, which it doesn't make today) and refuses a second, or
  names the pair in a manifest as one group in one host; a register
  another host needs is reached through its owner's node. power(8)'s
  CPPC writes are the first case to settle: through scmi(3), or the
  page's owner changed.
- **Exit:** devmgr's `status` shows no page in two hosts on any board,
  and B4's check holds it.

### B6. Model checks beyond the ring — done 2026-11-20 for the PMT and BTI lifetimes

D166: the lifetime logic is `lib/dmalife`, generic over a world the
kernel and a model provide; the shared checker (`lib/check`) explores
one BTI and two PMTs in 14 s on brimstone, its broken variants failing.
It found no bug. Port rings against cancel and close, and B2's supply,
are left for when they are next changed. The plan as written follows.

There the kernel's lease, call and domain logic is plain code behind a
trait for hardware, so the checker explores the code that ships, in
every reachable state of a small machine. croi can't be lifted whole
under one, but RingCheck (D43) already does this for the ring.

- **Candidates,** by the bugs they've had: a PMT's and its BTI's
  lifetimes through unpin, close, quarantine and process death (the
  "holder isn't a CPU" bug); port rings' packets against cancel and
  close; B2's supply, which is written this way from the start.
- **Design impact:** each candidate's state machine moves out of its
  object into a type with no locks or pointers of its own (indices and
  generations), which the kernel calls under the object's lock and a
  host checker drives; a memory budget in the checker that reports
  incomplete, never a kill by the OS; `lib/check`'s Checker made
  the shared one.
- **Exit:** the PMT and BTI lifetimes hold in every state, and each
  check's broken variant (a dropped safeguard in the checker, as
  RingCheck's) fails; each check runs within RingCheck's time or less.

### B7. A board run that ends itself

There a board's test kernel feeds the watchdog for a bounded time only,
ends a run once nothing has been said for 20 s, and, idle late in a
run, says what each process still there waits on. It ended their power
cycles for a wedged run.

- **Design impact:** board-test's image only: the kernel's watchdog
  feed gains a limit taken from the command line, and a stuck report
  (each thread's wait, by process) goes to the debuglog before the
  reset. board-test(8)'s BUGS (the launcher goes on after it ends)
  closes with it.
- **Exit:** a board-test run wedged on purpose resets the Sky1 by
  itself and its log names the waiter.
- **Done (2026-11-20):** `croi.watchdog_limit=SECONDS` and the stuck report
  (`StuckReport`, docs/kernel/design/boot.md), `bin/wedge` and
  `esp-board-wedge` (board-test(8)), and boot-stuck in QEMU (amd64 and
  arm64: a wedge, a 6 s limit, the console names the waiter). On the Orange Pi 6 Plus
  (2026-11-20, `esp-board-wedge`): board-test passed its 74 checks, the
  launcher waited on the wedge, and at 150 s the report listed 147
  threads in 61 processes, `"wedge-port": blocked in port_wait` among
  them; the watchdog reset the board into FreeBSD one timeout later.

### B8. A count of `unsafe` in drivers — the count done 2026-11-20 (D172)

`vx loc --check` holds each driver's lines with `unsafe` (outside
`drivers/host`, tests not counted) to the row in `docs/unsafe.tsv`: 187
lines in 19 units at the start, `drivers/block` 83 and `drivers/net` 49 of
them. A row only falls; a new driver starts at zero. What is left is the
safe forms in DriverHost, to be lowered row by row. The patterns, by lines
(they overlap): a pointer made from a mapping's or region's address
(`UnsafeMutableRawPointer(bitPattern:)`, 54); a DMA region's `.bus` or
`.pointer` read off `PinnedMemory.allocate`'s `(pointer:, bus:)` tuple,
which is flagged only because the tuple holds a pointer (24 `.bus`, 20
`allocate`: a `@safe` struct with a plain `bus` would drop most); typed
`load`/`store`/`loadUnaligned` of descriptor fields (26); `copyMemory` and
`initializeMemory` into or out of a region (18); `withUnsafe*Bytes` (11).

Their drivers forbid `unsafe` outright, with the raw access kept in one
audited runtime. Ours mark it (`-strict-memory-safety`) but don't bound
it: 84 lines in `drivers/block`, 49 in `drivers/net`.

- **Design impact:** a build check beside `CheckNoArc`: `unsafe`
  outside `drivers/host` is counted per driver against a recorded
  number that only falls (a size budget, `vx loc`), with DriverHost
  growing the safe forms the drivers lack (bounded views of pinned
  memory and of rings a device writes, copied out before they're
  checked).
- **Exit:** the count recorded for each driver, and a new driver starts
  at zero.

## When the hardware is there or needed (the owner, 2026-12-07)

Device support that no milestone's exit waits for. Each is taken up when
its hardware is at hand, or something needs it. Their `support.tsv` rows
say `open`.

| Device | What's left | What it waits for |
|---|---|---|
| Sky1 GPIO (cdns-gpio(3)) | no line has been driven, and the one watched (the PD chips' interrupt) hasn't fired | something wired to a line, or a driver that uses one |
| Sky1 SPI (cdns-spi(3), D212) | the data path; only a transfer with no chip selected has run | a device on the bus, or a jumper from MOSI to MISO for `loopback` |
| Sky1 USB-C PD (rts5453(3)) | a valid status: both chips reply `80 5f ...`, to FreeBSD too, so each port reads `unread`; a plug is not yet seen | a device in the second port, or USB-C DisplayPort needing the state |
| Sky1 PWM (`CIXH2011`) | no driver | an eDP panel, whose backlight is its one consumer in the tables |

## Research tracks (unscheduled)

- CHERI-RISC-V on rv64 (QEMU-CHERI first).
- Halide-style algorithm/schedule split in VXCompute.
- hetIR-style checkpoint and migration of accelerator work across swarm
  nodes.
- The Hailo-8 over M.2, on the Orange Pi 5 Plus (V6d).
- A stretch goal: the Mac mini (M4, base), from Asahi Linux's facts and
  reverse engineering. No UEFI or ACPI, 16 KiB DART pages, and Asahi is
  at early bring-up on the M4 (`docs/boards/macmini-m4/`).

## Designs waiting for a trigger

Placeholders with no milestone yet. Each design is written when its
trigger arrives, not before.

| Design | Trigger | Start from |
|---|---|---|
| Secure and measured boot; a system that goes back with its data (Taisce snapshots with the slot) | Before others install the system | todhchai M9 (atomic updates on Taisce S2). ESP slots, trial boots and the way back are D204 |
| USB beyond HID: mass storage, audio, networking; exFAT read | Daily use of the desktop | todhchai's xHCI classes |
| Network management: several interfaces, firewall, VPN, NTP, mDNS/DNS-SD | Daily use of the desktop | NeoVectra's trusted networks |
| Wi-Fi and Bluetooth | A desktop with a radio is a target (the SBCs have none) | Nothing in any donor |
| Battery and laptop power | A developer with a laptop to build and test on | todhchai architecture §8 (profiles) |
| MIPI cameras | VectraOS is a usable desktop; for makers | V15's UVC capture |
| RDP or VNC | Managing mixed fleets | `cpu` and V16's remote windows |
| Printing and scanning | Undecided | NeoVectra's driverless IPP Everywhere and eSCL |

Out of scope: accessibility beyond the High contrast theme (D91),
unless funded with a team; localization beyond English and its close
cousins; touchscreens and pens; HDR and colour calibration. Hosting VMs
is a non-goal: VectraOS boots on hardware.

## Known issues

1. ~~**The rv64 PMU self-test fails intermittently**~~ **Fixed 2026-10-15.**
   The test's definition of idle was wrong; the PMU code was fine. See
   `docs/kernel/design/user.md`, K6e. The original report follows. (Found
   2026-10-15, in V0's first `vx ci`.) `boot-smoke` panicked with `pmu self-test: overflow
   sampling`: overflows 57, samples 55, with frames 55, on idle CPUs 1
   (overflows 1). The next 4 runs passed, so it failed 1 time in about 6
   rv64 boots. `PmuSelfTest` counts any cycle sample on another CPU as
   "on an idle CPU". A background thread (`dlog-dumper`, `reclaim`) that
   runs during the sampling window may be enough to trip it. Not yet
   diagnosed. Fix before V0 exits, either in the kernel or in the test's
   definition of idle, with the reason written in
   `docs/kernel/design/cpu.md`.
2. **Status of todhchai's N1** (2026-10-15). It lives on its unmerged `n1`
   branch:
   - **Done:** crypto, the stack hosted and native, sshd hosted with SFTP,
     the net class, virtio-net.
   - **Left:** push and run (N1e). sshd on croi (d4) and rc on a pty (d5)
     are no longer needed: V3's link is cpu (D77).
   - **Open there:** a decision on where a headless boot's key lives (now
     its Noise IK static key, D77), because the native keyring needs
     Radharc for its prompt. D75 settles
     the prompt (a headless factotum asks no one and makes the key on
     first use); where keys persist across boots waits for V4.

   V3 lifts crypto, the stack, the net class and virtio-net from a pinned
   commit of that branch; IMPORTS.tsv records the commit.
3. **`trace.probe_enabled` rose from 18 to 21 ns under KVM, accepted
   (2026-10-16).** D50 put the trace rings on the one ring, whose
   OVERWRITE protocol costs each record a sequence mark, a release fence
   and the sequence's store besides the record and the cursor. `vx bench
   --compare 801b3f6` measured 21.0 ns against 18.0 ns in every one of 5
   interleaved runs; the limit stays 30 ns, met. A cheaper write (filling
   the slot in place instead of copying a built record, fewer checks of
   the CPU's writer) is worth trying before a probe-heavy budget needs it.

4. ~~**The cpu server stops listening under a burst of calls**~~ **Fixed
   2026-10-17.** Found by `vx remote boot`'s first probing (16 dials at
   once, 5 s each, which QEMU's port forward handed the new boot
   together), then reproduced with 16 bare calls that hang up at once.
   Two bugs, one hiding the other, both silent until the launcher logged
   ends and the kernel logged limit kills:
   - net was killed by the kernel, past its port's 4096 user packets
     (`PORT_TOO_MANY_PACKETS`): NodeTree readies every waiting session of
     each live conversation each time the stack settles, a frame or a
     request, and each `IPCDispatcher.wake` queued a packet. A wake now
     queues one only if none is waiting to be taken. ipc-test wakes a
     server 10,000 times before its dispatcher runs: one wake, where the
     old code was killed.
   - Nothing restarted it: the launcher's bootfs entries borrow bootfs's
     handle, which its `main` closed after its last use (a duplicate), so
     only images with `launcher.until`, which kept it to the end,
     restarted a bootfs program. In a cpu image no service could restart,
     and cpu, whose net was gone, couldn't either. The Launcher now holds
     the image.
   boot-cpu restarts net and sends 32 bare calls, and the cpu server
   answers after each; five bursts of 64 under KVM leave it answering.
   The launcher now logs each end (`exited`, `restarted`, `didn't
   restart:` and why), the kernel each process killed past a limit, and
   dial errors their reason. vx's probing stays at 4 dials at once.

5. **arm64's boot-ipc hung once in a full `vx test` run** (2026-10-18).
   ipc-test started and printed nothing more until the 90 s timeout
   (no check failed: something waited for good). The same run's other
   tests, and the run before it (where QEMU was killed from outside,
   floor-hello and fdio-test with it), passed or failed for other
   reasons; boot-ipc alone passed 25 times since, 12 of them beside an
   amd64 suite, and boot-lean-icount, which missed m2's exit once in
   that run, 3 times. The change under test touched nothing ipc-test
   runs; 422eb5a's coalesced wakes, which its last check exercises, are
   the first suspect if it comes back.

6. ~~**IdleSuite's "and never entered it while bound" failed once**~~
   **Fixed 2026-10-18:** the check counted CPU 0's entries from before
   the profile, when it may rightly enter the deep state: woken in the
   gap, or choosing with the bound it read just before the profile came
   (whose kick then ends that idle at once). It counts from once a
   demotion is seen (docs/kernel/design/cpu.md). The original report:
   (2026-10-18, amd64's boot-intremap-off, TCG, load about 5): CPU 0 was
   seen entering the deep idle state within 50 ms of an interrupt's
   deadline profile bounding it. Four runs after, at load 8.7, passed.
   A timing check that a busy host can break, or a real race between
   the profile's bound and the idle governor's choice: not looked into.
   Again 2026-10-18 (amd64's boot-intremap-off, TCG, in a vx test
   --changed run beside arm64's suite); three runs after passed.

7. **boot-cpu's trace hung once under KVM** (2026-10-18, `vx bench`'s
   second cpu boot, a quiet machine): `trace 2 DIR` printed `trace:
   recording` and its session never ended, while the 60 copies beside
   it all did; nothing on the console. The next 21 boots to the same
   step passed. Where in the script (the sleep, the stop, or the copies
   to /mnt/term through the import's ring) is not known; when it fails,
   boot-cpu now reads `/proc/trace/ctl` in a call of its own (still
   `recording`, `stopped`, or no answer from proc) and lists what
   reached the terminal, for next time.

8. ~~**m2's `ring.kicks` misses its limit**~~ **Decided 2026-10-18.**
   0-8 in most full and lean boots under KVM, against `limit=1` (none),
   the same at 01b3437. Each kick answers a real sleep: m2's throughput
   run logged its kicks' entries, one in four quiet lean boots, mid-run,
   the consumer ringing a producer that had spun its 50 µs on a full
   ring while the consumer was stalled; the round trip, whose sides
   never sleep, rang none. So the count is the host's stalls of a vCPU.
   By the owner's choice the limit holds only off a hypervisor (CPUID's
   hypervisor bit); under KVM `vx bench` judges the count against
   history (+50%, 8 kicks).

9. **`services.rss` at 14.5 MiB under KVM, accepted (2026-10-24).**
   `vx bench --record` at b09c3eb judged it against the median of the
   last five records (11.4 MiB, from runs as low as 3.9 MiB) and refused
   it. The rise predates D128's changes: an interleaved `--compare
   89d8649`, the commit before them, measured 14.3 MiB there and 14.5
   here, and the last record (262c478, 2026-10-19) was 14.4 MiB. The
   owner accepted it as the new baseline; where the services' memory
   went since 11.4 MiB is not yet looked into. The limit stays 31.9 MiB.

10. **Two faults found drafting D131** (2026-10-24, by reading, not run):
    - **A mapped file shows old bytes after a shrink.** `MappedHeader.resize`
      (`services/fs/lib/Mapped.swift`) zeroes only when the file grows,
      and `mappedWrite` (`services/fs/server/MappedFiles.swift`) zeroes no
      gap. A file shrunk, then written past its new end but within the
      VMO's capacity, shows the old bytes in the gap through its mapping,
      where Taisce reads zeros. Fix: zero from the new size to the old on
      a shrink. FsTests' `mappedFilesStayCurrent` gets the check. D131
      would remove the cause (shrinking a pager VMO drops its pages), but
      the fix shouldn't wait for it.
    - **memory.md says pager VMOs can't be resizable.** Its K13d note
      ("RESIZABLE / UNBOUNDED NOT_SUPPORTED (no resizable VMOs)") is out
      of date: `pager_create_vmo` takes RESIZABLE since K13h (that
      section says so) and UNBOUNDED since K14i (`PagerSyscalls.swift`);
11. **vpu-test's H.264 encoder returned no bitstream on the board**
    (twice; cause found and fixed 2026-12-05, to be confirmed if seen
    again). First 2026-12-04, at a commit of D209's slices 3 and 4 whose vpu-test
    change only moved its lines to the new report): the encoder started,
    and no bitstream buffer, raw frame or end of stream came back within
    5 s; the decoders before it passed. Not seen in two board runs
    since. That run lost the encoder's status (a note after the failure
    was DEBUG); now a note after a failure is ERROR and board-test prints
    the VPU driver's status when vpu-test fails.
    - Seen again 2026-12-05 (D209's slice 7 branch, one board run of
      two at the commit): 7 raw frames and 10 bitstream buffers queued,
      none returned, the session `running`, no error; the firmware's
      last messages `SWITCHED_IN`, `JOB_DEQUEUED`, and it was resident.
    - Cause: the driver answered `JOB_DEQUEUED` with a new `JOB` and did
      not ring the doorbell (linlon-vpu 03 sections 3.3.3 and 3.7.2
      require it); the firmware was told only if something else rang
      later (an RPC answered, a switch-out with work left, a client's
      buffer). The link now sends the `JOB` and says the doorbell is
      owed (host test), and `service` also rings for what it moves from
      its backlogs to the rings, which it did not.
    - The stall was not reproduced in four board runs with reading held
      back (experiments, not committed), with the fix and without. One
      observation, at the HEVC encoder's start with the firmware
      resident: without the doorbell the new `JOB` was still unread at
      the firmware's next message (`STATE_CHANGE 2`), with it read. So
      the cause is consistent with what was seen, not confirmed.
    - The driver's status now has `engine rings unread ...`: words of the
      message ring unread at a recurrence mean the firmware was not told;
      0 means the cause is another.
12. ~~**loinnir-test passes with failed checks under Venus**~~ **Fixed
    2026-12-05.** A core case's failure is counted softly, and
    `CoreCases.runAll` failed the run on the count only on the Mali
    backend; it does on every backend now (boot-venus then failed on 64
    texels). Those were the test's: its clear colour's 4-bit 0.3 is 4.5,
    which the host GPU stored as 4 where the test required 5. A value
    between two unorm steps may be stored as either (Vulkan only says
    implementations should round to nearest); the Mali backend is still
    held to the nearest, either at a tie.
13. **boot-launch's sequential read stopped short once on amd64**
    (2026-12-05, brimstone, TCG, `vx test --changed` of a branch that
    changes only `vx` and pages): `launch-test: FAILED: 64 MiB read cold
    through Node`, 189 of 190 checks. The read took 14.2 s
    (`fs.seq_read_64m`; the arm64 boot of the same run 1.6 s), after
    guest memory pressure went to Warning for 12 s. The check does not
    say what stopped it; the likely end is NodeBulkChannel's 10 s wait
    for a completion (`system/node/lib/Bulk.swift`), which would mean a
    completion stalled that long. Unconfirmed, not reproduced, not
    rerun. The same guest had passed boot-launch two hours earlier. The check now prints the bytes read, the time and the error when the read stops short (seqread-report); the next failure will say which.

14. **vpu-test's H.264 decoder stalled once on the board** (2026-12-07,
    board-test at ee13f806, a branch that changes only the display
    class, its drivers and Radharc; merged on the owner's word): one of
    12 frames came out, then none within 5 s. The session `running`, no
    error, in 13 submitted and 1 completed, out 9 and 1; the firmware
    resident and running, `engine rings unread messages 0 input 0
    output 0`, `jobqueue 0xf0f0f30`, so it is not issue 11's unrung
    doorbell. Cause not known.
    - 2026-12-07: reproduced by starting vpu-test 200 times on the live
      board, about 2 runs in 100 fail, in the H.264, HEVC and VP9
      decoders, the decode of the encoders' streams and a session's start.
      Two ways seen. (a) No core runs the session (`CORELSID` 0xffff),
      the queue is empty and the driver thinks it resident: a
      `JOB_DEQUEUED` with no `SWITCHED_OUT` after it. (b) The firmware is
      on all four cores, has read everything and says nothing; the board
      run's failure was this one.
    - Also found: a stalled session kept its LSID, and after four the
      engine started nothing until a reboot. That was vpu-test leaving
      sessions open; it now closes them on every way out.
    - 2026-12-08, the dirty room (linlon-vpu 03 sections 3.4, 3.7, 3.11):
      no erratum and no named cause; what Arm's driver does about a
      silence is in. vpu now leaves a message it can't read yet where it
      is (it skipped it), takes a return announced before it shows, nudges
      a silent session and gives it up after the fifteenth time, flushes
      before it replies and before it frees, queues the slot with each new
      `JOB`, and completes its stores before each register write.
    - Still open. Loops of 200 starts gave 1 to 5 failures before and
      after, 1 in the last, so no lower rate is shown. A firmware silent
      on its cores at a session's start is not revived by the nudges. Some
      runs fail vpu-test's PSNR bound with no stall, seen before these
      changes too. Checking the firmware's checksums (03 section 3.3.4)
      was tried and taken out: it held whole messages for ever.


## Open questions

1. Host tests: SwiftPM plus CTest, as todhchai does, or CTest only (D11).
   Decided in V0.
2. ~~The shell~~: todhchai's rc, because V3's cpu sessions run it (D15, D77).
3. A dedicated transport for remote ring bridging, versus 9P reads and
   writes (V7).
4. Whether the CDSP accepts unsigned first-party Hexagon code on the Q8B's
   firmware. Check AbyssBSD's `npu/` notes before V8.
5. ~~`space` mode~~: plain free placement with spatial memory, not a
   canvas larger than the screen (D116, decided 2026-10-22 against a
   bring-up reference workflow).
6. A hardware watchdog on V6's board, so that a hang becomes a reboot
   into the stick's known-good kernel instead of a walk. The Orange Pi 6
   Plus has an SBSA watchdog in its GTDT that refreshes only through
   `WOR` (D69): a board rule selects it. Whether the Q8B's firmware
   exposes WDAT or an SBSA watchdog is checked in V8.
7. UEFI network boot (todhchai N1f), for recovering from a kernel that
   won't come up at all. Not chosen for V3 (D15); revisit if V6's hangs
   are frequent.
