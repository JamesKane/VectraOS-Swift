# Performance contracts

This document is todhchai's `docs/performance.md`, adopted unchanged in
mechanism (D10). Read that file for the full doctrine. Here we restate the
rules, list every budget with the milestone that starts enforcing it, and add
the budgets the edge vision needs.

## 1. Rules

1. **Every promise is a budget:** a target, the milestone that first
   enforces it, and a running check. "A budget with no check running is not a
   budget." NeoVectra's budgets went five milestones without a check and came
   in 1.5× to 35× over.
2. **The tool that measures is the tool that explains.** Every budget is read
   from trace events. A failing run keeps its trace, and `vx trace` opens it.
3. **Once met, a budget is also guarded against regression.** A result fails
   if it is worse than the median of the last 5 recorded runs by more than
   *both* the rule's tolerance and its absolute floor. It also fails if it
   passes the rule's hard limit.
4. **No budget is loosened in the same change that would otherwise fail it.**
   Loosening one is a dated entry in docs/decisions/.

## 2. Mechanism

| Piece | Source | What it does |
|---|---|---|
| `Judge` | `todhchai/tools/bench/lib/Judge.swift` | `Rule{tolerance, floor, window=5, limit?, unit}`, verdicts and a Markdown report |
| History | `todhchai/tools/bench/lib/History.swift` | A TSV per host in `bench/history/<host>.tsv`. `--record` refuses to record on a busy machine. `--accept` records a regression openly. |
| Native scrape | `todhchai/tools/td/NativeCommand.swift` | Boots in QEMU and parses `budget name=X value=V unit=U limit=L` lines |
| Trace | `todhchai/docs/trace-format.md`, croi `Trace/` | One 32-byte LE record `{time, kind, cpu, tid, a, b}` shared by kernel and user space |
| Compile-time contract | `@AudioRenderer`-style macros | Puts `@_noAllocation` on real-time callbacks. A run-time count of retains and allocations backs it up. |
| Hardware runs | new | The Q8B runs the native suite over serial with the same scrape, and keeps its own history file. |

Performance is gated on test hardware only, today the Orange Pi 6 Plus (CIX Sky1); `vx ci` runs no bench,
and a shared build host's or an emulator's timings judge nothing (the owner, 2026-12-05). `vx bench` still
boots under KVM and keeps brimstone's history, so until it drives the board no check guards the budgets
it judged against regression.

## 3. Budgets

The milestones are those in roadmap.md. Numbers marked *new* are proposals
for the edge vision. All others come from todhchai or croi and were set
against croi.

### Kernel and IPC (V1)

| Budget | Limit |
|---|---|
| null syscall | < 100 ns |
| `channel_call` round trip, with deadline donation | < 1 µs on hardware (KVM: about 1.3 µs, held under 1.6 µs; V1 item 6) |
| cross-core port wake | < 2 µs |
| ring submit + complete, both sides busy (`ring.round_trip`, `ring.kicks`; under a hypervisor, whose host's stalls make a side sleep a few times a run, the kicks are judged against history instead) | < 300 ns, `ring_kicks` = 0 on hardware |
| uncontended futex | 0 syscalls |
| IRQ → driver thread | < 5 µs |
| real-time wake error, p99 | < 100 µs |
| ring throughput, 64-byte slots, cross-core, each side letting go every 64 slots (`ring.per_1000_slots`, D159) *(new)* | ≥ 100 M slots/s on amd64 KVM |

### Boot and processes (V0–V2)

| Budget | Limit |
|---|---|
| kernel → console: kernel entry until the console's first frame is on the screen (`boot.console`, console(4)); entry to userboot is `boot.userboot_start`, with this as its target | < 100 ms |
| spawn → main | < 200 µs |
| spawn → main, a program linked against the shared runtime (`process.spawn_to_main.linked`, swift-hello's, D124) | limit set at its first record |
| shutdown | < 500 ms |
| services RSS (`services.rss`: each service and what it started, private plus its share of shared pages, from the launcher's `memory`; vx bench's services boot) | < 32 MiB |
| idle desktop wakeups over 60 s | 0 |
| idle desktop RSS | < 256 MiB |
| smallest full-Swift program, spawn → exit | < 1 ms, < 8 MiB loaded |
| a board's power-on → desktop: kernel entry until Radharc shows the desktop's window and a panel (`boot.desktop`, Tracker's and Deskbar's); firmware's time from the counter's start to the loader (`boot.firmware`; right only after a power-on, as a reset may leave the counter running, as the Sky1's does), and the loader's (`boot.loader`), reported separately by the kernel | < 3 s (firmware time is reported separately) |

### Bring-up link (V3 in QEMU, V6 on the boards; all *new*)

| Budget | Limit |
|---|---|
| warm boot: `vx remote boot` → cpu answering again, QEMU KVM (`remote.warmboot`, boot-cpu; vx bench's cpu boot) | < 2 s |
| warm boot on a board: `vx remote boot --image board-*` → cpu answering again (`remote.warmboot.board`; the Orange Pi 6 Plus at V6, the Q8B at V8) | < 5 s |
| a 64 MiB copy from `/mnt/term` to the board, virtio-net under KVM (`remote.copy`, boot-cpu; vx bench's cpu boot) | ≥ 100 MB/s |
| the first `vx cpu` call after a cold boot, as the server starts listening, QEMU KVM (`remote.first_call`, boot-cpu; vx bench's cpu boot) | < 500 ms |
| a node's own 64 MiB copy between two memory files through NodeFile (`node.file_copy`, D103; vx bench's services boot) | < 256 ms (≥ 250 MB/s), target 64 ms |
| the same copy on the Q8B over 2.5 GbE | ≥ 100 MB/s (debug builds: tracked, no limit until V6 sets one) |
| `vx cpu`: a line sent → the program's reply on the dev terminal, on-link | < 5 ms p99 |
| `log -f` lag: debuglog write → dev machine | < 50 ms p99 |
| a normal (non-`--cpu`) image's listening TCP ports | 0 |

### Files (V4)

From the services boot's /data, a Taisce volume on a virtio disk (launch-test, vx bench's services boot; D105).

| Budget | Limit |
|---|---|
| cached 4 KiB read: a mapped file's, through FileCache (`fs.read_4k`) | < 5 µs |
| live query update: a change made until its event comes (`fs.live_update`) | < 1 ms |
| fsync, p99 (`fs.fsync_p99`; under QEMU reported, judged on a board, D105) | < 2 ms |
| group commit of 64, p99 (`fs.commit_64_p99`) | < 20 ms |
| 4 lock-free readers of a mapped file (`fs.readers_4_x100`, their time against one's ×100) | ≤ 1.5× the single-reader time |
| a listing of 100k entries through fs(4), warm (`wholeListing`; `fs.list_100k`, where timing is real) | < 100 ms |
| a 4 KiB read of a page evicted: one pager round trip and one device read (`fs.refault_4k`, D131; judged under KVM) | < 100 µs |
| 64 MiB read cold through Node: the read-ahead (`fs.seq_read_64m`, D131) | reported; a board run sets the limit |
| a 4 KiB block encrypted with AES-256-XTS, the CPU's instructions (`crypto.aes_xts_4k`, D153; without them, rv64's software, reported) | < 10 µs |

### Desktop and apps (V5)

| Budget | Limit |
|---|---|
| Tracker listing 100k entries, warm (moved from V4, D105) | < 100 ms |
| minimal windowed app | ≤ 12 API calls |
| cold start → first frame: minimal started through the launcher until Radharc shows its first frame (`desktop.cold_start.<theme>`, reported by boot-rio; judged under KVM, boot-rio-kvm, and on a board for arm64, D123) | < 50 ms |
| terminal key → draw: a key in rc's rio window until rio's present (`terminal.key_draw.<theme>`, the median of ten; judged under KVM, boot-rio-kvm) and until it is shown (`terminal.key_glass.<theme>`, D123) | < 1 ms; on the glass in ≤ 2 frames |
| game-loop frame error against present feedback, p99 (judged in V9, D107) | ≤ 1 ms |
| synth at 128 frames (judged in V9, D107) | 0 underruns |
| editor steady state (judged in V11, D107) | 0 dropped frames, 0 allocations in layout and paint |
| workspace mode switch, tile ↔ space, 20 windows (`desktop.mode_switch`, reported by boot-workspaces, D116; animation waits on motion) | animated, and done within 2 frames of input |
| a Kit app's own file, linked against the shared runtime and Kit (`t1.app_size`, rio's, reported by boot-rio, D124) | < 1 MiB |
| the memory the desktop's tier 1 programs hold together (`desktop.shared_rss`: rio, its rc and rio-test, each process's own and its share of what it shares, reported by boot-rio, D124) | no more than they held static (27.8 MB under KVM; 27.4 MB linked, with bootfs's files shared; 26.4 MB with Kit drawing in place; 8.9 MB with atlases that grow as they fill; re-baselined from "a third of static" in the open, 2026-10-23, D124) |
| theme switch: every window following the theme shown in the new one, Platinum Indigo ↔ Neon Tab (`theme.switch`) and a knob turned (`theme.switch_knob`), reported by boot-kit (D119) | ≤ 2 frames of the change |
| every shipped theme, its variants and its knobs' extremes pass `theme check` (`theme.check`, in `vx ci`, D119) | 0 findings |
| the SDK's reference app hot reloaded from the dev machine: a 10,000-line module rebuilt from a touched source, copied through a cpu session's /mnt/term and running (`reload.module_10k`, reported by boot-reload, D122; missed and accepted 2026-10-22: 1.5 s, swiftc's front end) | < 1 s |
| a layout policy replaced live, master-stack by a second one registering under its name (`plugin.replace`, reported by boot-workspaces, D122) | 0 frames missed |
| a 4K frame of twelve windows composed on the GPU, each shipped theme (`theme.compose.4k.<theme>`, reported by boot-venus under Venus, D121; measured submit to done, the copy to host-visible memory included; judged under Venus only: on the Orange Pi 6 Plus it is reported, not judged, see the next row) | < 1.5 ms (target) |
| on the Orange Pi 6 Plus, a 1080p frame of twelve windows composed on the Mali-G720 straight into a target the display shows (`theme.compose.1080p.<theme>`, reported by compose-test on the board; submit to done of the draw; the board aims at 1080p or lower, the owner, 2026-11-21) | < 2 ms (target; relaxed by the owner from 4K's 1.5 ms, 2026-11-21) |
| a 1080p frame of twelve windows, each showing an image, composed by Radharc on the CPU, each shipped theme (`ui.compose_cpu.1080p.<theme>`, compose-cpu's median of ten, reported by boot-rio; judged under KVM, boot-rio-kvm, and on the board at V6's exit, D129) | < 4 ms, the latch thread's share of each frame, which composes it (set from the floor tier's first run on spans, D129: 0.94-1.20 ms under KVM on a quiet machine, against 7.4-7.7 ms a pixel at a time, 2026-10-24; about 0.25 ms once what windows hide is not drawn, the same day; an x86-64-v3 copy of the kernels gave nothing, so none is built) |

On the Orange Pi 6 Plus a 4K frame is bounded by the GPU itself
(gpu-test's ceiling probes, 2026-11-21, 900 MHz core clock): a clear
alone takes 1.30 ms (33 MB written, 25.5 GB/s), one full-screen texel
a pixel 1.80 ms, two blended layers 1.88 ms. The compose drew 4K in
2.8 ms. So 4K's 1.5 ms is out of reach there as frames are drawn today;
`theme.compose.4k` stays reported. Paths to try later, each measured
against those probes:
- AFBC render targets and textures, which linlon scans out: the
  tile write-back that sets the 1.30 ms floor shrinks.
- Damage-only redraw into the zero-copy targets, tracking each buffer's
  age, so most frames draw a fraction of the screen.
- Register use: every compiled shader reports 61 registers; at 32 or
  fewer a core runs twice the threads. The compute copy probe reaches
  6.9 GB/s against the render path's 37-53 GB/s, which points at the
  compiler, not the memory.
- The compose shader's own cost: 2.8 ms against the two-layer probe's
  1.88 ms.

### OpenGL ES on the Orange Pi 6 Plus (V6f, D183)

glmark2's default run off-screen at 800x600 (`esp-board-glmark2`, a board
run of its own: the run takes about six minutes, board-test about 90 s).
glmark2 prints the lines itself (glmark2(8), BUDGETS) and exits with 1 when
one is missed, so the run's last line, `glmark2: budgets met`, is the
check. A budget line's limit is a ceiling, so each rate is printed as a
frame's time. The reference and the runs are in
`docs/boards/orangepi-6-plus/gl.md`.

| Budget | Limit |
|---|---|
| each scene of the default run (`gl.glmark2.<scene>`: its frame time, 33 scenes) | ≥ 98% of AbyssBSD's Panfrost's frames a second for the scene, on the same board |
| the score (`gl.glmark2.score`: one second over the score) | ≥ 98% of Panfrost's score, 3064 (a limit of 3002.7) |

### Two GPU applications at once on the Orange Pi 6 Plus (V6g)

loinnir-test's CoreBeside (loinnir-test(8)) on the board: a device on a context of its own draws frames in a loop while
another times what Radharc's frame asks, one every 2 ms, the median of 11; the test fails when a limit is passed, so
board-test does (it takes 0.2 s).

| Budget | Limit |
|---|---|
| an image of 800 x 600 filled from memory, beside another context's frames (`gpu.mali.beside_copy_800x600_us`; 0.83 ms measured, 9.3 ms when the copy moved a unit a thread) | < 3 ms |
| that copy and a pass of one draw in one submission, beside (`gpu.mali.beside_copy_pass_us`; 1.0 ms measured) | < 3.5 ms |
| the same copy alone (`gpu.mali.copy_800x600_us`), 8 MiB of memory copied alone (`gpu.mali.copy_8mib_us`) and the pass beside (`gpu.mali.beside_pass_us`) | reported |

### Edge (V7–V9, all *new*)

| Budget | Limit |
|---|---|
| 9gate's share of a 4 KiB Tread node to node: the board and a QEMU node bridged onto the LAN, the Tread's p50 less a ping's from the dev machine to the board (D148, D149; peer-bench's `remote_read_4k`) | < 50 µs |
| 9gate, LAN bulk read, the dev machine reading the Orange Pi 6 Plus's export (D148, D149; `remote_bulk`) | ≥ 112 MB/s (90% of 1 GbE); target 90% of the link (2.5 GbE: about 281 MB/s) |
| Linux `v9fs` mount of a VectraOS export, `version=9p2000` | passes pjdfstest on the host, but for tests listed as outside 9P2000 (D148) |
| accel: ring → CPU backend dispatch overhead | < 20 µs per graph invocation |
| accel: camera → CDSP → render ring, 1080p frame | 0 CPU copies of pixel data (counted) |

### Tracer

| Budget | Limit |
|---|---|
| enabled zone | < 20 ns |
| disabled zone | one load + one branch |
| flight recorder overhead | < 1% |

### Size (enforced from V0)

todhchai had no enforcement for principle 10. Here it is a budget.

| Budget | Limit |
|---|---|
| syscall count | published; the ceiling is set at V1 and only goes down |
| first-party lines per component | published by `vx loc`; growth beyond 10% in one change needs a reason in the commit |
| the manual's parser and renderer (`system/guide/lib`) | ≤ 1,500 Swift lines (D86; `vx loc --check`) |
| the TLS 1.3 client (`system/tls/lib`: records, handshake, X.509; its primitives are `crypto/lib`) | ≤ 2,000 Swift lines (D190; `vx loc --check`) |
| lines with `unsafe` per driver, outside DriverHost (`drivers/host`) | the recorded number in `docs/unsafe.tsv`, which only falls; a new driver starts at 0 (D172; `vx loc --check`) |
| `swift_retain`/`swift_release` symbols in tier-0 images | 0 (croi's `CheckNoArc`) |
| the release kernel, stripped (`llvm-objcopy -S`; D209, enforced from V6f) | ≤ 800 KiB on amd64 and arm64, ≤ 768 KiB on rv64, about 10% over what each measured when set (`cmake/CheckKernelSize.cmake`, at every release link) |
| self-tests in a release kernel | none (D209; `cmake/CheckNoSelfTests.cmake`, at every release link) |
