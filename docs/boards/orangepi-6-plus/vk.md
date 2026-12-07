# Orange Pi 6 Plus: Vulkan and vkmark

vkmark(8) on the board, over our Vulkan layer on the core's Mali backend:
D177's `uc_vkmark`, a fixed set of scenes' frame times in a window of
Radharc's, and the same scenes headless.

## How it is run

Two images, each built on request with tier 1 and the port fetched and
patched (ports/vkmark), boot the board image's drivers, run vkmark's default
benchmarks (thirteen scenes, ten seconds each) until it ends, and reboot into
FreeBSD:

    ninja -C build/arm64 esp-board-vkmark esp-board-vkmark-window
    BOARD_DEADLINE=600 BOARD_PASS="vkmark Score:" BOARD_FAIL="exited with -?[1-9]|PANIC" \
      .claude/skills/board-run/board-run.sh build/arm64/esp-board-vkmark LOG

- `esp-board-vkmark`: `vkmark --winsys headless -s 800x600`, no compositor.
  The swapchain is the layer's `VK_EXT_headless_surface` one: nothing is
  shown, and a frame waits only for the GPU's work three frames back.
- `esp-board-vkmark-window`: Radharc on the display, and `vkmark -s 800x600`
  in a window of it, presented mailbox, vkmark's default (D184): a frame
  never waits for the display, and Radharc shows the newest drawn at each
  vblank. With `arg -p` and `arg fifo` added to
  `ports/vkmark/vkmark-window.manifest`, the run is FIFO, paced by the
  display (60 Hz at 1080p60), and measures at most that rate per scene.

The serial console carries each scene's line, `[scene] options: FPS: N
FrameTime: T ms`, and the end's `vkmark Score: N`.

## Headless, 2026-11-27 (branch at a1af5fe2)

`esp-board-vkmark`: the default list in order, 800x600, `B8G8R8A8_SRGB`, on
whatever core the scheduler gives it.

| Scene | FPS | Frame (ms) |
|---|---:|---:|
| vertex device-local=true | 11235 | 0.089 |
| vertex device-local=false | 10771 | 0.093 |
| texture anisotropy=0 | 10331 | 0.097 |
| texture anisotropy=16 | 10047 | 0.100 |
| shading shading=gouraud | 7525 | 0.133 |
| shading shading=blinn-phong-inf | 7275 | 0.137 |
| shading shading=phong | 597 | 1.675 |
| shading shading=cel | 5631 | 0.178 |
| effect2d kernel=edge | 11942 | 0.084 |
| effect2d kernel=blur | 6388 | 0.157 |
| desktop | 5849 | 0.171 |
| cube | 12134 | 0.082 |
| clear | 15777 | 0.063 |

vkmark score: **8884**.

What it took to get here, on the board:

- Every scene but effect2d and clear first failed with `OpTypeMatrix: not
  supported by the compiler`. glslang's SPIR-V has matrices, which our GLSL
  front end never wrote; the shader compiler now lowers them as their columns
  (shadercompiler(2)).
- clear ran at 117 FPS (8.5 ms a frame). The Mali backend ran
  `vkCmdClearColorImage` as its `copy` kernel, a texel a thread. A whole
  clear of a one-level render target is now a pass that draws the clear:
  15777 FPS.

## In a window, 2026-11-27 (branch at a1af5fe2)

`esp-board-vkmark-window`: the default list in a window of 800x600 on the
Radharc of the display (1920x1080 at 60 Hz), presented FIFO.

| Scene | FPS | Scene | FPS |
|---|---:|---|---:|
| vertex device-local=true | 14 | shading cel | 13 |
| vertex device-local=false | 12 | effect2d edge | 14 |
| texture anisotropy=0 | 15 | effect2d blur | 13 |
| texture anisotropy=16 | 12 | desktop | 13 |
| shading gouraud | 15 | cube | 14 |
| shading blinn-phong-inf | 12 | clear | 13 |
| shading phong | 14 | | |

vkmark score: **13**. Every scene runs, at 12 to 15 frames a second whatever
its GPU work (the same scenes run at 600 to 16000 frames a second headless):
the window's presents are paced at about one in four or five of the
display's vblanks, not at each one. The cause is below.

## In a window, mailbox, 2026-11-28 (D184)

Radharc presents mailbox as well as FIFO (D184): a drawn present replaces the
one queued before it, whose image is free when the call returns, and a
vblank shows the newest drawn. vkmark asks for mailbox by default and now
gets it. `esp-board-vkmark-window`, the default list, 800x600 on the
1920x1080 display, against FIFO's run of the same build (`-p fifo`):

| Scene | Mailbox, first | Mailbox | FIFO |
|---|---:|---:|---:|
| vertex device-local=true | 2139 | 6717 | 56 |
| vertex device-local=false | 4290 | 6570 | 60 |
| texture anisotropy=0 | 2957 | 7406 | 60 |
| texture anisotropy=16 | 4052 | 7245 | 57 |
| shading gouraud | 2631 | 5337 | 60 |
| shading blinn-phong-inf | 2282 | 5206 | 57 |
| shading phong | 2410 | 4100 | 60 |
| shading cel | 1295 | 4094 | 57 |
| effect2d edge | 4570 | 6908 | 60 |
| effect2d blur | 1503 | 6093 | 57 |
| desktop | 3237 | 4322 | 60 |
| cube | 1758 | 6872 | 57 |
| clear | 5589 | 7802 | 59 |
| **Score** | **2977** | **6051** | **58** |

Headless, the same build: 9312 (main's 9283).

- **The first run, 2977.** Lines the Vulkan layer and Radharc printed every
  2 s (dropped since) showed the layer's CPU wait for the GPU at 4 to 160 us
  a present, its acquire 1 to 2 us, and its present call to Radharc taking
  from 50 us up to 1.7 ms, rising through a scene and falling back. Radharc's
  latch held its lock 2 to 16 ms a frame, rising by about 13 us a frame,
  while the GPU's own frame stayed at 0.5 to 0.9 ms: the latch waited, under
  the lock, for linlon's `present`, which returns at the display's latch, and
  Radharc's own 60.0 Hz vblank drifts against the display's 59.9 Hz (Known
  problems). Every window present waited for that lock.
- **Fixed:** the latch now gives the display its target after dropping the
  lock (D184, "As built"). 6051, 2.0 times; FIFO unchanged at 58.
- **Against headless** the window keeps 65% (6051 against 9312): each frame
  is a present call to Radharc and a CPU wait for the frame before, where
  headless does neither; phong and cel keep 77% and 72%, desktop 74%, clear
  48%.
- **At the merge, 5610.** The same code rebased onto main, with vkmark's
  patch 0004 in it, scored 5610 in one run: most scenes within a few
  percent, cube 4675 (against 6872) and texture anisotropy=16 6258 (against
  7245) lowest. Not yet studied: one run each, so the spread between runs
  isn't known.

## Rechecked, 2026-12-06 (main 66e125e9)

The figures above came before most of the driver's conformance work. The
same images, the same default list, one run each:

| Scene | Headless, then | Headless, now | Window 800x600 pixels, now | Window `-s 800x600`, now |
|---|---:|---:|---:|---:|
| vertex device-local=true | 11398 | 10481 | 5903 | 3997 |
| vertex device-local=false | 10919 | 10194 | 5733 | 4027 |
| texture anisotropy=0 | 10281 | 10101 | 5708 | 4309 |
| texture anisotropy=16 | 9983 | 9702 | 5667 | 4257 |
| shading gouraud | 7481 | 7413 | 5170 | 3455 |
| shading blinn-phong-inf | 7235 | 7272 | 5116 | 3407 |
| shading phong | 5240 | 5268 | 4077 | 2902 |
| shading cel | 5606 | 5561 | 4068 | 2887 |
| effect2d edge | 11970 | 11879 | 6652 | 4152 |
| effect2d blur | 6384 | 6395 | 6035 | 3230 |
| desktop | 5847 | 5762 | 4203 | 2993 |
| **cube** | **12058** | **6252** | 5047 | 4266 |
| **clear** | **16280** | **8441** | 5613 | 4992 |
| **Score** | **9283** | **8055** | **5307** | **3759** |

- **Headless, 9283 to 8055 (-13%).** Eleven scenes are within 8% of before.
  `cube` and `clear` run at about half their old rate, and are 85% of the
  fall in the score. It repeats: run alone, twice each, in one boot, cube
  6535 and 6529, clear 8754 and 8937, with effect2d edge at 11952 between
  them.
- **Why `cube` and `clear` fell: vkmark's own probe** (bisected the same
  day). The port's patch 0004, "A frame dump and GPU times, off by
  default" (0ddb9165), asked `getenv` from every frame whether on or off,
  and `getenv` here reads `/env` each time (D81), a round trip. `cube` and
  `clear` are the scenes the CPU limits; `effect2d edge`, which the GPU
  limits, never moved. The commit before the patch read `cube` 11252 and
  `clear` 15095, the patch 7121 and 12297, erratic from round to round. The
  probe now reads its environment once (2fad7d22): headless 8940 against
  8465 the same evening before it (`cube` 10198 against 8298, `clear` 13836
  against 10779), and 9108 for the build of the 9283 run. One build's
  `cube` and `clear` vary about 10% between boots (174cb8d7: 12046 and
  16309, later 10802 and 14952), so what is left of the gap isn't resolved
  by these runs.
- **In a window the large fall is the window's size.** Since the UI scale
  (D203) vkmark's `-s 800x600` is in points, so on this display at 150%
  it draws 1200x900 pixels, 2.25 times as many: 3759. A window of 800x600
  pixels (`-s 534x400`) scores 5307, against 6051, 5610 and 5649 before
  (-6% from the last).
- **Against the references** (unchanged, above): headless 8055 is 2.8 times
  Ubuntu's panvk and 3.5 times FreeBSD's; in a window of 800x600 pixels
  5307 is 2.5 times GNOME's and 2.1 times sway's.

## Does a busy GPU application slow the compositor? (D198, 2026-11-29)

On the installed system (main 055cf735), with glmark2 running in a window,
typing in an rc window was janky. The keys arrived (xhci passed 180 to
kbdfs, and Radharc counted them); Radharc's GPU compose, which is one draw
a frame, read `renderer gpu ... last 10363 us`, then `9144 us`, against about
0.8 ms with the GPU idle, with `missed 1 frames` and the latch up to 0.7 ms
late. Radharc waited behind glmark2's work: both were medium groups, and the
firmware had no reason to prefer the compositor.

D198 gives Radharc's renderer a realtime group (high and realtime are for a
context that shows the right, which Radharc's manifest gives it) and leaves
the applications at medium. The measurement is Radharc's own, from
`/svc/windows/status`: the line `renderer compose median <us> us most <us> us
of <n> frames, queue priority <name>` (the median and the most of the last
120 frames' GPU time, submit to done), read while the application runs, and
`missed <n> frames`. It is reported, not judged: a time is no test's.

Method: two images of the board's drivers with Radharc on the display and the
application in a window of 800x600 of it, run until the application ends:
`esp-board-glmark2-window` (glmark2's default run, FIFO as it is) and
`esp-board-vkmark-window` (vkmark's default run, mailbox). Radharc prints
the median and the most of its last 120 frames' GPU time (submit to done)
every 240 frames as `budget name=radharc.gpu_compose_median` and
`radharc.gpu_compose_most`, with no limit; the table has the median and the
most of those lines over the whole run (66 to 79 lines for glmark2, 31 for
vkmark). The "before" is the same tree with the renderer's queue left at
medium (the one line that asks for realtime removed, not built from main:
main has no such budget lines, and the groups of main are all medium, which
is what this leaves), the "after" is the branch as it stands. One run each
(2026-11-29, glmark2 on the branch merged with main 1d06b2ac, vkmark before that merge, board at root@192.168.0.16); the time is
reported, not judged.

| Radharc's GPU compose, microseconds | before (medium) | after (realtime) |
|---|---:|---:|
| glmark2 running: median of the medians | 5565 | 526 |
| glmark2 running: median of the mosts | 10549 | 551 |
| glmark2 running: the worst of the mosts | 14788 | 1254 |
| glmark2 Score | 5729 | 5698 |
| vkmark (mailbox) running: median of the medians | 607 | 530 |
| vkmark running: median of the mosts | 700 | 557 |
| vkmark running: the worst of the mosts | 930 | 690 |
| vkmark Score | 5587 | 5649 |

- **The report reproduced.** With glmark2 in a window and the compositor at
  medium, Radharc's GPU compose took 5.6 ms at the median of its frames and
  10.5 ms at the most, up to 14.8 ms: the 9 to 10 ms of the installed system,
  against about 0.5 ms with nothing else on the GPU.
- **With realtime** the compose stays at 0.53 ms at the median and 0.55 ms
  at the most (the worst 120-frame most of the run was 1.3 ms), and
  glmark2's score is within 0.6% of before (5698 against 5729; the run's
  noise is not known, one run each). The compositor's share is small, as
  designed, and the application keeps the rest.
- **vkmark's frames are small** (0.15 ms of GPU time a frame at its
  fastest), so there is less to wait behind: 607 to 530 at the median, 700
  to 557 at the most. Its score, 5587 and 5649, differs by the run-to-run
  spread of the last measurements (5610 and 6051).
- **Not measured here:** the missed frames and the key latency, which need
  the desktop and a person typing; the compose time is the cause the
  installed system showed, and it is the number the mechanism acts on.

## Does a mailbox window starve input? Measured on the board, 2026-11-29

The owner saw the pointer stop and a click on Deskbar's menu take about 30 s
while vkmark presented mailbox in a window, with Radharc's status showing
341412 presents replaced and nothing missed. The suspect was Radharc's
loop: a present is an IPC call that takes the state's lock, whether or not
it is ever shown.

A throwaway probe in Radharc (not kept) ran through the whole default list
of `esp-board-vkmark-window` (5000 to 12000 presents a second, 724484 in
all, score 5623):

- a thread that took the state's lock every 10 ms, as the input readers do,
  waited 0 us on average and 5 us at most between latches; the latch
  itself, drawing under the lock, held it up to 0.9 ms;
- a message put on a channel the dispatcher serves, as another client's call
  is, was handled 7 us later on average and 31 us at most;
- Radharc composed in 0.5 to 0.8 ms, 7542 latches in 131 s, none late.

So with Radharc, vkmark and the console on the board, a window presenting as
fast as it can does not starve Radharc's lock or its dispatcher, and no
change was made to them. What the probe did not have is a moving mouse, the
desktop's other clients (Deskbar, rio, the GPU-drawn Kit windows) and the
installed system's services; the stall seen was in that setting. Where it
could be: the GPU shared by the compositor's frames and Kit's, whose work
queues behind the flood in the Mali's time slices; or the input path
before Radharc (the mouse's server, xhci). desktop-test now keeps a window
presenting mailbox flat out while the pointer follows moves and another
client's call is answered, in QEMU.

## The windowed rate: Radharc's frame took 62 ms (fixed, 2026-11-28)

Measured on the board with lines Radharc and the Vulkan layer printed every
2 s (dropped since), over `vkmark -b clear -b vertex` in the window:

- **The timeline at 13 FPS.** vkmark's present waited 66 to 83 ms for its
  credit; its acquire waited 1 us (three images, always one free). Radharc
  took every present at the first latch after it arrived (14 ms in the queue
  at most) and never found one not yet drawn. Its latch thread woke on time
  (2 us late) but latched 26 to 30 times in 2 s, skipping three vblanks of
  four: each latch's frame took 58 to 68 ms. The frame was the GPU's whole
  desk (18 ms), the GPU's copy of it back into memory the CPU reads (37 ms),
  the CPU's copy of the damage into the shadow (0.5 ms) and into the
  output's image. The latch's deadline profile was not the cause (1.8 ms of
  CPU a latch; the same with no profile).
- **Cause 1: scanout direct never attached.** `renderer gpu` was on Mali but
  not `scanout direct`. linlon refused both targets: `bti_pin` failed
  ACCESS_DENIED. bti_pin asks MAP of the VMO it pins, as Zircon's does, and
  mali(3)'s `exportVMO` gave transfer, read and measure only. No board run
  had ever had Radharc's direct path; compose-test checked that the targets
  export, never that a display pins them. With MAP, both attach: 28 to 30
  FPS, Radharc latching at every other vblank.
- **Cause 2: the window's chrome uploaded at every frame.** The draw was
  still 17.5 ms. Not the GPU wait or its notification (a 30 ms spin on the
  chain word saw the same), not the scheduler (no profile, or vkmark's group
  at the lowest priority: the same), not the window's imported image (drawn
  as a fill instead: the same, and bound GPU-cacheable: the same). The same
  desk drawn with nothing in it took 0.87 ms, and the desk drawn before
  vkmark started 0.4 ms. The renderer copied each window's chrome into its
  texture at every frame (a staging copy before the pass), though a chrome
  changes only by being made again. Uploaded once for each chrome made, the
  frame takes 0.6 ms and Radharc latches at every vblank.

Why a copy before the pass cost 17 ms is found below ("A copy before a pass:
the kernel's own cost"): not the other context.

`esp-board-vkmark-window` after both, 2026-11-28 (branch at 29efb71e), the
default list:

| Scene | FPS | Scene | FPS |
|---|---:|---|---:|
| vertex device-local=true | 59 | shading cel | 57 |
| vertex device-local=false | 57 | effect2d edge | 60 |
| texture anisotropy=0 | 60 | effect2d blur | 57 |
| texture anisotropy=16 | 57 | desktop | 60 |
| shading gouraud | 60 | cube | 59 |
| shading blinn-phong-inf | 57 | clear | 57 |
| shading phong | 60 | | |

vkmark score: **58** (13 before). The scenes alternate between 57 and 60:
Radharc's vblank is its own 60.0 Hz while the display's is 59.9 Hz, and as
the two drift, a latch now and then falls just after the display's latch
and waits a frame.

## The texture scenes' GPU hang: empty tile read (fixed, 2026-11-27)

A run of the texture scene of 50 s used to end, every time, with
`vulkan-core: failed: a pass ended its group (group state 9, bit 1 is a fatal
fault)` at its teardown. mali's status gave `CSG 0 progress timer expired`, an
unacknowledged TERMINATE and a GPU reset, and no MMU fault. It came after 9 to
26 s of the scene, at any anisotropy, with tiled textures and without. The
vertex scene never hung, even in 50 s (570 000 frames).

What stopped:
- **The fragment run never ended.** At the progress timeout a dump of each
  queue's status (a STATUS_UPDATE, then CS_STATUS_*) showed this.
  - The pass's queue stood at its last `WAIT`, blocked on two scoreboard
    slots. The stream before it was `RUN_FRAGMENT`, a load of the
    completed-chunk words, then `FINISH_FRAGMENT`, which waits on the
    fragment run. Tiling had finished.
  - With the pass on two queues, the fragment queue stood at the same
    instructions.
- **The descriptors were whole.** At the fault, the heap's GPU copy matched
  the CPU's words, and the draws' root blocks and combined image-sampler
  record held what they were written with.
- **The timing repeated.** Two runs of the same image stopped at the same
  millisecond after boot (21.07 s), and each experiment's image at a time of
  its own.

One run of each experiment, 120 s of the texture scene (60 s at anisotropy 0,
then 60 s at 16), headless at 800x600:

| What was off | Result | FPS |
|---|---|---:|
| nothing | hung at 20 s, twice | |
| AFBC | hung at 14 s | |
| tiled textures | hung | |
| one queue a pass (`singleQueuePasses`) | hung at 14 s | |
| CRC tables | 120 s, no hang | 7764 |
| CRC read | 120 s, no hang | 7738 |
| empty tile read (08 word 12 bit 28) | 120 s, no hang | 10345 |

- **Empty tile read was the cause.** With only it off, the scene ran at its
  usual rate and never stopped. Empty tile read skips the load of a tile that
  was empty last time and is empty again. A pass that clears loads nothing,
  so the skip gained nothing here. It is now never set (gpucore(2)). CRC read
  and write and empty tile write stay on.
- **Why it stops the GPU is not known.** The spec has the reference setting
  empty tile read whenever a pass has one colour target. vkmark does what that
  allows: three swapchain images, each with its CRC table, and one depth
  image they share. glmark2 ran its texture scene (mipmap, then linear) for
  60 s each with empty tile read still on, and didn't hang (6767 and 6459
  FPS). GL wasn't seen to be affected, but no other GL scene was run that
  long.
- **The checks.** The Mali tests check that a pass with a CRC table never
  sets empty tile read (RenderPassTests' textured pass, and the FBD's
  words).
- **Long runs on the board after the fix**, at d1aea543: 120 s of the texture
  scene three times passed (scores 10179, 10166 and 10151). The full default
  list passed, score 8767 (texture 10282 and 9989; cube 11227 and clear 14894,
  against 12134 and 15777 before). Those two drops were not measured again.

## phong's 1.7 ms: an inlined callee's variables in memory (fixed, 2026-11-28)

phong ran at 598 FPS, 1.67 ms a frame, where gouraud ran at 7439 and
blinn-phong-inf at 7217. It wasn't pow: blinn-phong-inf's fragment shader
also takes the general exp2(y log2 x) path. It wasn't the vertex side either:
cel uses phong's vertex shader and ran at 5634.

- **The cause.** phong's fragment shader calls `compute_color`, and glslang
  passes the arguments as pointers to Function variables of `main`. The
  Valhall backend inlines every call, but it left the callee's variables
  (`eye_direction`, `reflection`, `result` and the rest) in the callee's
  cloned blocks. Promotion only takes variables in the entry block. So each
  of them stayed in the thread's stack memory.
- **The listing.** The shader was 202 instructions, with 144 bytes of stack
  and a `STORE` or `LOAD ... thread_local_pointer` for every component of
  every variable access: 30 stores and 36 loads, and 37 NOPs that wait for them.
  Now it is 99 instructions, with no stack and no thread-local access. Of
  vkmark's 17 shaders, it was the only one that changed. A multiview vertex
  shader's copies kept their outputs' slots in memory the same way (48 bytes
  for two views). Both now put the cloned variables in the entry block
  (valhallbackend(2)).
- **The checks.** ValhallBackendTests' InliningTests compile a fragment
  shader that calls a function with pointer parameters, and a compute shader
  that makes the call inside a branch. Each must have no stack bytes and no
  thread-local access. MultiviewTests checks that a two-view shader has no
  stack.

Headless, 800x600, before (main 420a8bd2) and after:

| Scene | Before | After |
|---|---:|---:|
| vertex device-local=true | 11488 | 11398 |
| vertex device-local=false | 10932 | 10919 |
| texture anisotropy=0 | 10285 | 10281 |
| texture anisotropy=16 | 9989 | 9983 |
| shading shading=gouraud | 7439 | 7481 |
| shading shading=blinn-phong-inf | 7217 | 7235 |
| shading shading=phong | 598 | **5240** |
| shading shading=cel | 5634 | 5606 |
| effect2d kernel=edge | 11929 | 11970 |
| effect2d kernel=blur | 6381 | 6384 |
| desktop | 5844 | 5847 |
| cube | 11961 | 12058 |
| clear | 16101 | 16280 |
| **vkmark Score** | **8907** | **9283** |

The shading scenes alone gave the same: 7417, 7269, 599 and 5640 before, and
7368, 7248, 5253 and 5622 after. glmark2 takes no calls into the backend
(the GLSL front end inlines its functions itself), so GL can't change. Its
shading scenes on the same build gave 4927, 4838, 3759 and 3842 FPS, against
gl.md's last 4861, 4755, 3690 and 3763.

## A copy before a pass: the kernel's own cost (fixed, 2026-11-28)

Radharc's desk with a staging copy before its pass took 17.5 ms while vkmark's
context was on the GPU, and its readback copy of 1080p 37 ms; the same frame
before vkmark started took 0.4 ms. It was taken for the other context's
doing. It was the copy kernel's, alone as beside.

How it was shown. loinnir-test's CoreBeside (loinnir-test(8)) times a copy on
one device while another, a context of its own, draws frames in a loop on a
thread (a frame, a wait, the next), against the same copy with nothing beside:

| Copy (the kernel as it was) | Alone | Beside |
|---|---:|---:|
| image 64 x 64 from memory | 246 us | 681 us |
| memory, 16 KiB | 178 us | 615 us |
| image 800 x 600 | 8853 us | 9319 us |
| memory, 1.9 MB | 2527 us | 3016 us |
| image 1920 x 1080 | 37270 us | 38004 us |
| memory, 8.3 MB | 10590 us | 11113 us |

- **The other context costs a submission 0.3 to 0.45 ms, not 17.** A pass of
  one draw takes 80 us alone and 300 us beside, whatever the copy.
- **The copy alone takes the 17 ms.** An 800 x 600 image is 8.85 ms: the two
  chromes of a window of Radharc's and a client's are 17.5 ms, and the 1080p
  image 37.3 ms is the 37 ms of its readback. Before vkmark started the desk
  had no window of a client's, so no chrome to copy.
- **Why it is slow.** The kernel ran a thread for each unit, and a thread reads
  its job's 20 words from memory the GPU doesn't cache before it moves a unit.
  The 1080p image (2.07 million 4-byte units) with a thread taking n units:

  | Units a thread | 1 | 1.9 | 3.75 | 7.5 | 15 |
  |---|---:|---:|---:|---:|---:|
  | ns a unit | 17.9 | 9.9 | 5.4 | 2.9 | 1.8 |

  That is 17 ns a thread to start and 0.7 ns a unit to move (6 GB/s; README.md's
  compute copy probe reached 6.9).
- **The fix.** copy.comp loops over the units of its row and over rows, in at
  most 128 workgroups (a job smaller than that keeps its own grid). The
  grid's size, on the 1080p image and 8.3 MB of memory alone (us):

  | Workgroups | 16 | 32 | 64 | 128 | 256 | 512 | 2048 | 8192 |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|
  | image 1080p | 2944 | 2538 | 2514 | 2324 | 2754 | 2639 | 2983 | 10014 |
  | memory 8.3 MB | 1451 | 977 | 829 | 631 | 1068 | 1228 | 3371 | 12240 |

  More workgroups than the GPU holds are slower again; 128 was the best.
- **After**, in board-test's loinnir-test (the check below): an image of
  800 x 600 from memory 714 us alone and 828 us beside another context's
  frames (8853 and 9319), the copy and a pass 1023 us beside, 8 MiB of memory
  596 us (10.6 ms), and the 1080p image 2.3 ms alone (37.3), 2.7 beside. The
  kernel's results are exact in images of 801 x 33, 800 x 600 and 3 x 5.
- **The check.** `gpu.mali.beside_copy_800x600_us` (under 3000 us) and
  `gpu.mali.beside_copy_pass_us` (under 3500 us) fail loinnir-test, so
  board-test, when passed (docs/performance.md). The kernel's old time, 9319 us,
  fails the first.

## Runs after the copy kernel's fix (2026-11-29, branch at 6bf69a90)

- **Headless, same session, back to back** (`esp-board-vkmark`): main (882f3755)
  8238, the branch 8279 (8241 in the first run). The 8241 against vkmark's
  9283 of the phong fix was the board's state that day, not the change: cube
  and clear, which don't use the copy kernel, were the scenes that moved.
- **One window, mailbox:** 5618 (5484 before the change).
- **Two clients** (`esp-board-vkmark-two`: the mailbox vkmark beside one paced
  by the display): the mailbox one 5318 (5351 on the build before the change),
  98% of one client's rate; the FIFO one 55 to 60 in every scene. Two mailbox
  vkmarks (built on the same image without `-p fifo`, run before the change
  only) share the GPU, 2673 and 2819 against 5484 alone: the sum is one
  client's, as it is for any GPU-bound pair.

## Known problems
- **The intermittent GPU hang is the firmware's power-off of the shader cores;
  worked around 2026-11-30, the firmware's reason not known.** Seen twice in
  board-test, both with `CSG 0 did not acknowledge SUSPEND in time`, then
  TERMINATE, one reset and `the GPU was lost`, and no fault event: loinnir-test
  at 02effe50 (`frame a new device's first pass after a transfer: a pass ended
  its group`; `address space 2: AS_STATUS active before the command` every
  100 ms after) and compose-test at f8373d34 (its first 1080p frame). The
  first request unanswered was a status update, which looked like a lost
  doorbell or one of the requests the firmware drops (mali(3), BUGS). It is
  not either: the firmware had stopped.
  - **What was done.** board-test's GPU part (power cycle, gpu-test,
    loinnir-test, vulkan-test, gl-test, compose-test) repeated for 330 s a
    boot, on the board, with a report of the GPU's registers, the interface's
    words and the driver's last 64 operations taken when a request wasn't
    answered or the MCU's status changed (commit 4c5ddfcc of the branch
    `worktree-agent-ac0c1a3e9b2bbec5c`, kept apart from the fix: the diagnostic
    build, not for main). A pass is 4.3 s.
  - **What it showed.** With the firmware configured as the generic order has
    it, 6 of 7 boots hung, after 9, 4, 10, 7, 15 and 17 passes (6 hangs in 112
    passes; the seventh boot made 50). Of the 5 reports that are whole, 4 read
    `MCU_STATUS` 3 (fatal) and one read it enabled; in all, `GLB_HALT_STATUS` 0,
    no MMU or GPU fault, the cores' ready masks full, the rings consistent, and
    the doorbells asked for after it unacknowledged. The two where the
    MCU_STATUS_CHANGED interrupt was served in time (the same last operations
    both times, at the end of a test's jobs) had the MCU go fatal 9.2 ms after
    the last status update, with nothing asked of the GPU since: the firmware's
    `GLB_PWROFF_TIMER` (10 ms) running out and the shader cores being powered
    off. The one with the MCU enabled had a second group started on a slot
    after the GPU had been idle for seconds, an address-space command that
    never completed (sighting 1's `AS_STATUS active`) and a soft reset that
    failed too (`no RESET_COMPLETED`): the cores powering on. gpu-test's
    deliberate faults aren't needed: a boot without gpu-test in its passes hung
    after 17.
  - **The check.** With `GLB_PWROFF_TIMER` out of reach (the cores never powered
    off) the same boots made 73, 73 and 73 passes without a hang: 219, where 6
    in 112 predicts 11, and the chance of none is about 1 in 100 000. With the
    fix as it is (30 minutes) two more made 73 and 73.
  - **The fix.** The timer is 30 minutes (`Sky1GPU.powerOffMicroseconds`): the
    shader cores stay powered while the GPU is, which costs some idle power
    (not measured), and a power-off after a long idle is still possible.
    mali also asks for the reset when `MCU_STATUS` goes fatal (the GPU
    interrupt's MCU_STATUS_CHANGED), not when a request has gone unanswered
    100 to 300 ms later, and says `MCU_STATUS is fatal` with the halt status.
  - **Not known.** Why the power-off kills the firmware once in some hundreds
    of idles; Linux's panthor uses the same 10 ms. The firmware keeps a log (its
    `firmware trace` and `debug monitor out` entries; the image's strings have a
    `CSFFW Oops!` dump with the exception and the fault address) in memory the
    driver doesn't read, so reading it is what's left, or a longer hysteresis
    that is shorter than 30 minutes. Whether the whole-board hang at phong's
    start (below) is the same is not known.
- **Radharc's vblank is its own.** 60.0 Hz against the display's 59.9 Hz,
  so a window at the display's rate loses a frame now and then (57 to 60 in
  vkmark's FIFO scenes); linlon's `present` returns at the display's latch,
  which Radharc doesn't follow. Its wait no longer holds Radharc's lock, so
  a window's present doesn't wait for it (D184).
- **One whole-board hang at phong's start**, 2026-11-28, on the first run of
  the fixed build (the shading scenes alone). The console stopped at
  `[shading] shading=phong:`, with no mali message, and the watchdog reset the
  board. The same image then ran the four scenes again, phong passing at 5253
  FPS. A build that starts phong twelve times in one boot didn't hang, nor did
  the full list after it. Whether it comes from the faster shader, or from the
  GPU or the board, is not known.
- **The board not coming back after a reboot: partly an address change.**
  - 2026-11-27, after a 60 s texture run: FreeBSD did come back, at the
    login prompt, but DHCP had given it 192.168.0.16, and board-run looked
    only at .32. It was not a hang. The serial console's last line was the
    loader's framebuffer information. board-run now reaches the board by name
    (`root@opi6plus`).
  - The same day, after a run that ended well (vkmark exited 0 and mali's
    MCU halted, disabled and soft reset), the board hung: the console ended
    at `croi kernel: rebooting` and its budget lines, with no firmware
    output after them, and the owner power-cycled it. That one was a real
    hang, in our reboot or the firmware's reset.
  - **The reset hang, looked into (2026-11-28; cause not found).** One
    other console ends the same way: 2026-11-26, before the quiesce fix,
    glmark2 killed by an exception with GPU work in flight. Of the 88
    consoles kept from that week's board runs that reach
    `croi kernel: rebooting`, 87 go on to the firmware's BL2; of the 45
    or so after the quiesce fix, all do, so with the hang above the rate
    since is about 1 in 46, not 1 in 12.
    - **Where it stops.** The kernel now prints the reset's last lines
      (system(2)); the last is `croi kernel: PSCI SYSTEM_RESET (SMC)`.
      board-run's `LOG.times` puts BL2's first line 1 to 2 s after it, so a
      hang is in the reset itself or in firmware before BL2.
    - **The watchdog doesn't rescue it.** The SBSA watchdog (GTDT,
      `0x16003000`; the kernel arms it, 30 s, firmware and FreeBSD leave
      it off: WCS 0 at our boot) is on at the reset, 16.6 s from its own
      reset in both runs measured. It was on in the 11-26 hang too, and
      the board stayed hung: either the reset happened and took the
      watchdog with it, or the reset machinery can't act. A shorter
      timeout armed just before the reset would not help.
    - **What the reset found running**, against FreeBSD's reboot, which
      PSCI SYSTEM_RESET as we do (AbyssBSD's shutdown too): the GPU is
      quiesced; PCI bus mastering is off (NVMe, the RTL8126s); DPU4
      scans out the GOP framebuffer through the display SMMU's RMR
      identity map, as under FreeBSD; but ten xHCI controllers are left
      running with their rings in our memory and no IOMMU (USB1 polls a
      keyboard every few ms), which FreeBSD halts, and both SMMUv3s and
      the ITS were left on. The reset now turns the other CPUs off
      (PSCI CPU_OFF) and the ITS and both SMMUs off first, as a warm boot
      does (CR0 0 on the last line).
    - **Not the xHCIs.** A build that held all ten in reset before the
      reset (through their Cadence controllers' lines on RST0, 71 to 90)
      reset cleanly ten times and hung on the eleventh, after
      `PSCI SYSTEM_RESET (SMC)`, as before. It was not merged. What still
      runs at the reset is DPU4's scan-out and devices that do no DMA.
    - **Left as it is (the owner, 2026-11-28).** The hang has a manual
      workaround, a power cycle, and doesn't affect correctness, so it is
      not chased further.
    - **Reboots since:** ten board-test runs (one with the last lines
      only, nine with the hand-over too), none hung. At about 1 in 46
      that says little either way.
    - **One slow reset.** In nine of the ten, BL2's first line came 0.95
      to 1.8 s after the PSCI line; in one (with the hand-over) it came
      11.2 s after. Something in the reset or the firmware before BL2
      waits, and here gave up after about 10 s; a wait that never gives
      up would be the hang. What it waits on is not known.
  - The two cases below are older. Nobody looked for the board at another
    address then, so it is not known whether either was an address change
    or a hang.
  - Before main's quiesce fix (devmgr halts and disables mali's MCU and
    soft-resets the GPU before a reset), the console stayed silent after
    FreeBSD's reboot into the next image.
  - With it, once: a boot in which vkmark never started (the diagnostic's
    manifest was wrong) quiesced mali (`the MCU (enabled) halted, disabled
    and the GPU soft reset`), printed `croi kernel: rebooting`, and the
    firmware and FreeBSD's loader came up. The console ended after the
    loader's framebuffer information, in FreeBSD's kernel start. Today's
    address change ended the console at the same line (the serial console
    shows nothing of FreeBSD's kernel), so this one may have been an address
    change too; that was not checked.

## The reference

D177 names GNOME on Ubuntu as the comparison for `uc_vkmark` (AbyssBSD's
notes list vkmark only as a diagnostic, with no numbers). Run 2026-11-28 on
this board's own Ubuntu by `ports/vkmark/reference.sh`: Ubuntu 26.04.1 LTS,
Linux 7.0.0-41-cix with panthor, Mesa 26.0.8-1ubuntu0.3's panvk (the
Mali-G720 MC10; panvk warns it is not conformant), GNOME on Wayland,
vkmark 2025.01 unpatched at the port's pin (2bf2ca7f), 800x600, nothing
else on the GPU. VectraOS's columns are main's (headless at d555ee9a,
windowed at 4fef477e; in Radharc, mailbox, D184's branch).

| Scene | Ubuntu panvk headless | FreeBSD panvk headless | VectraOS headless | Ubuntu panvk in GNOME | FreeBSD panvk in sway | VectraOS in Radharc |
|---|---:|---:|---:|---:|---:|---:|
| vertex device-local=true | 968 | 1191 | 11398 | 1019 | 1145 | 6717 |
| vertex device-local=false | 1041 | 1137 | 10919 | 834 | 1167 | 6570 |
| texture anisotropy=0 | 5940 | 4103 | 10281 | 3873 | 5655 | 7406 |
| texture anisotropy=16 | 5833 | 4083 | 9983 | 3962 | 5784 | 7245 |
| shading gouraud | 584 | 688 | 7481 | 590 | 615 | 5337 |
| shading blinn-phong-inf | 216 | 334 | 7235 | 228 | 357 | 5206 |
| shading phong | 191 | 279 | 5240 | 225 | 259 | 4100 |
| shading cel | 550 | 819 | 5606 | 501 | 758 | 4094 |
| effect2d edge | 1280 | 1351 | 11970 | 1221 | 790 | 6908 |
| effect2d blur | 1209 | 1272 | 6384 | 252 | 1259 | 6093 |
| desktop | 6607 | 4245 | 5847 | 3993 | 5585 | 4322 |
| cube | 8145 | 4815 | 12058 | 5470 | 5478 | 6872 |
| clear | 5127 | 5242 | 16280 | 4987 | 4155 | 7802 |
| **Score** | **2899** | **2273** | **9283** | **2088** | **2539** | **6051** |

- **Headless:** VectraOS scores 3.2 times Ubuntu's panvk, and is ahead in
  every scene but desktop (5847 against 6607, 88%).
- **In a window, like for like:** all three present mailbox (GNOME and
  sway by vkmark's default, Radharc since D184). VectraOS scores 6051 in
  Radharc, 2.9 times GNOME's 2088 and 2.4 times sway's 2539, and is ahead
  in every scene but desktop against sway; its closest are desktop (4322 against sway's 5585 and
  GNOME's 3993: behind sway, 77%) and texture anisotropy=16 (7245 against sway's 5784). FIFO, at
  the display's 60 Hz, scores 58.
- `ports/vkmark/reference.sh` makes the run again on the board's Ubuntu
  (firmware entry Boot0004, booted once by BootNext from FreeBSD).

### FreeBSD, 2026-11-28

The same vkmark on the board's resident FreeBSD, the system glmark2's
reference (gl.md) ran on: FreeBSD 16.0-CURRENT (the owner's
GENERIC-HMP-IOMMU kernel) with AbyssBSD's port of Linux's panthor
(`panthor.ko`, with its frequency scaling), komeda and drm-kmod; panvk
from Mesa 26.2.2, the release of the system's Mesa; one run each, 800x600,
nothing else on the GPU. `vulkaninfo --summary` names the device
`Mali-G720 MC10`, `DRIVER_ID_MESA_PANVK`, Mesa 26.2.2 (not conformant, it
warns).

- **Score: 2273 headless and 2539 in a window under sway**, against
  Ubuntu's 2899 and 2088. VectraOS's headless 9283 is 4.1 times FreeBSD's,
  and ahead in every scene.
- **Against Ubuntu's panvk, headless:** FreeBSD is ahead in the vertex,
  shading, effect2d and clear scenes (phong 279 against 191) and behind
  in texture, desktop and cube (4815 against 8145). Ubuntu's Mesa is
  26.0.8 and its kernel panthor Linux's own, so the split is not one cause.
- **Its window outscores its headless run** (texture, desktop, cube), the
  reverse of Ubuntu's. Not looked into; one run each.
- **The window:** sway 1.12 (wlroots 0.20.2) on komeda's DP-1 at 1680x1050,
  59.954 Hz, compositing with GLES2 on Panfrost (`GL renderer: Mali-G720
  MC10 (Panfrost)`), vkmark's window floating at 800x600. vkmark asks for
  mailbox by default and the surface offers mailbox, FIFO and immediate, so
  it presents **mailbox**, as GNOME did: the frames never wait for the
  display.

How it was built, all under /root on the board, with nothing installed
into the system:
- **panvk:** Mesa 26.2.2's tarball (sha256 eeb29ca7…cc4216, the port's),
  configured with `-Dvulkan-drivers=panfrost -Dgallium-drivers=
  -Dplatforms=wayland -Dopengl=false -Degl=disabled -Dgbm=disabled
  -Dglx=disabled -Dgles1=disabled -Dgles2=disabled -Dllvm=enabled
  -Dshared-llvm=enabled -Dvideo-codecs= -Dbuildtype=release` into
  /root/panvk-prefix, and used through `VK_DRIVER_FILES` naming its
  `panfrost_icd.aarch64.json`.
- **Two FreeBSD build fixes, both outside Mesa's source:** Mesa's Wayland
  WSI uses `CLOCK_MONOTONIC_RAW`, which FreeBSD doesn't define
  (`-DCLOCK_MONOTONIC_RAW=CLOCK_MONOTONIC_PRECISE` in `c_args`); and
  panvk includes `<sys/sysmacros.h>`, which FreeBSD doesn't have (a
  one-line header on the include path including `<sys/types.h>`, where
  `major` and `minor` are). The FreeBSD port patches the Wayland WSI
  instead; its patches weren't used.
- **libdrm:** the system's, 2.4.134_4, already the owner's build with the
  platform-device patch (`dev.drm.<minor>.busid`, `platform:panthor`)
  that AbyssBSD's notes call the test-harness libdrm; panvk finds the GPU
  through it with nothing more.
- **Build dependencies** the system lacked (py-mako, py-pyyaml, py-ply,
  glslang, bison, libclc-llvm19; glm and assimp for vkmark; vulkan-tools
  for vulkaninfo): `pkg fetch`ed and unpacked into /root/panvk-deps, found
  through `PATH`, `PYTHONPATH`, `PKG_CONFIG_PATH` and `LD_LIBRARY_PATH`.
- **vkmark:** 2025.01 at 2bf2ca7f, unpatched, `-Dwayland=true -Dxcb=false
  -Dkms=false` into /root/vkmark-prefix, with `/usr/local/include` added
  to `cpp_args` (FreeBSD's cc doesn't search it, and one test plugin
  needs `vulkan.hpp`).
- **sway** as root from an ssh session through seatd, with the owner's
  `WLR_RENDERER=gles2` and `WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128`, a
  config that floats every window and starts `vkmark -s 800x600`.

## Correctness of the frames

Headless, nothing is shown and vkmark checks nothing it draws, so a driver
that dropped draws or tiles would look fast. Checked 2026-11-28: frame 100 of
every scene on VectraOS against the same frame from Mesa's lavapipe (the
CPU, conformant) and panvk on the board's Ubuntu, and each frame's GPU time.
VectraOS draws the same frames as both, and its GPU does each one in 0.1 to
0.3 ms; panvk's GPU takes 0.2 to 3.7 ms for the same frames. **The headless
lead is real work.**

**How.** Patch 0004 of the port (vkmark(8)): with `VKMARK_DUMP_FRAME=100`
each scene animates on a fixed clock of 16667 µs a frame, not the time, so
every system draws the same frame 100; that frame is read back from the
presented image and the scene ends. On VectraOS it goes out on the serial
console, averaged over 4x4 boxes (200x150), as PackBits and base64 lines
with a CRC each, and an FNV-1a hash of the whole 800x600 frame; on Linux it
is also written in full as a PPM. The references are vkmark at the port's pin
with patches 0001 (the same model loader, so the same meshes) and 0004 only,
built on the board's Ubuntu 26.04 (Mesa 26.0.8: panvk, and lavapipe on LLVM
21.1.8). All runs: `--winsys headless -s 800x600 --pixel-format
B8G8R8A8_SRGB`, VectraOS from `esp-board-vkmark` with the dump's `env` added
to its manifest. The comparison takes per pixel the largest difference of its
three channels (0 to 255) on the 200x150 frames; a check of the encoding
(panvk's console frames against its PPMs averaged the same way) found no
difference.

| Scene | VectraOS = panvk, whole frame | vs panvk: max, PSNR (dB) | vs lavapipe: max, pixels > 8, PSNR (dB) |
|---|:---:|---:|---:|
| vertex device-local=true | identical | 0, — | 1, 0, 70.6 |
| vertex device-local=false | identical | 0, — | 1, 0, 70.6 |
| texture anisotropy=0 | no | 1, 92.9 | 1, 0, 60.3 |
| texture anisotropy=16 | no | 8, 63.3 | 7, 0, 57.6 |
| shading gouraud | no (identical at 200x150) | 0, — | 1, 0, 71.9 |
| shading blinn-phong-inf | no (identical at 200x150) | 0, — | 1, 0, 70.8 |
| shading phong | no (identical at 200x150) | 0, — | 1, 0, 70.9 |
| shading cel | identical | 0, — | 10, 1, 76.7 |
| effect2d edge | identical | 0, — | 1, 0, 73.5 |
| effect2d blur | identical | 0, — | 1, 0, 70.9 |
| desktop | identical | 0, — | 2, 0, 61.3 |
| cube | no (identical at 200x150) | 0, — | 1, 0, 67.0 |
| clear | identical (lavapipe's too) | 0, — | 0, 0, — |

- Every scene matches both within rounding: no pixel of any frame is more
  than 10 from lavapipe's. panvk and lavapipe differ from each other by as
  much (full resolution: at most 1 in seven scenes, 39 on 573 pixels in
  texture anisotropy=16, 160 on 2 pixels of cel's outline).
- The two texture scenes differ most, by filtering (anisotropy 16 most),
  as panvk's do from lavapipe's.
- The images, the diffs and the logs are kept outside the tree (the
  session's scratch `vkmark-frames/`): `sheet-final.png` has the three
  side by side.

**GPU time.** `VKMARK_GPU_TIME=32:64`: every 64th frame of each scene, 32 of
them, is timed alone, the queue idle before and after it, by timestamp
queries in submissions of their own before and after the scene's. The time
includes laying out the scene's submission and the timestamps' own cost; the
floor, an empty pair alone, was 18 to 28 µs on VectraOS. A frame alone
can't overlap the one before it, as frames do in the benchmark, so it is an
upper bound on a pipelined frame's GPU time. The frame times are the same
runs' (VectraOS's score 8676 with the probe, against 9283 without; panvk's
the plain run, 2727).

| Scene | VectraOS GPU (µs, median of 32) | VectraOS frame (ms) | panvk GPU (µs, median) | panvk frame (ms) |
|---|---:|---:|---:|---:|
| vertex device-local=true | 122 | 0.088 | 1368 | 1.538 |
| vertex device-local=false | 122 | 0.092 | 1293 | 1.395 |
| texture anisotropy=0 | 112 | 0.097 | 240 | 0.170 |
| texture anisotropy=16 | 115 | 0.100 | 242 | 0.172 |
| shading gouraud | 185 | 0.133 | 2398 | 2.457 |
| shading blinn-phong-inf | 188 | 0.137 | 3660 | 5.682 |
| shading phong | 260 | 0.189 | | 6.173 |
| shading cel | 247 | 0.177 | | 2.513 |
| effect2d edge | 114 | 0.084 | | 1.314 |
| effect2d blur | 189 | 0.157 | | 0.899 |
| desktop | 183 | 0.170 | | 0.151 |
| cube | 120 | 0.114 | | 0.129 |
| clear | 75 | 0.087 | | 0.200 |

- **VectraOS is bound by the GPU.** A frame alone, less the floor, takes
  0.9 to 1.3 times the benchmark's frame time in every scene but clear
  (0.66, the least GPU work of all, where the CPU counts for more); frames in a row overlap
  (vertex and fragment work of neighbours, two submissions on the GPU), so
  the rate is the GPU's work and not the CPU racing ahead. The timestamps
  are the GPU's own counter, so the GPU really finishes each frame.
- **So is panvk, at ten to twenty times the GPU time.** Its frame alone is
  close to its frame time (vertex 1.37 against 1.54 ms, gouraud 2.40
  against 2.46): panvk's frames are slow on the GPU, not in its CPU or its
  waits. Most of the gap is in the scenes with a model of many vertices
  (vertex, shading) and in effect2d's fragment shaders; desktop, cube and
  texture, with few vertices, are within two times. Why panvk's GPU work
  takes this long is not ours to find (its shaders, or its clocks: the
  devfreq state under Ubuntu wasn't looked at).
- panvk lost its device (`ErrorDeviceLost` in `waitIdle`) in shading phong
  with the probe's idle waits, so its last seven scenes have no GPU time.

**A stale build, found on the way.** The first dump from VectraOS differed
from both references in seven scenes, by animation, not by drawing: the
build had linked scene objects compiled before patch 0004 changed them, so
those scenes animated on the real clock. cmake/Vkmark.cmake compiled each
source with no record of its headers, and an edit made while a compile ran
looked current. Each source now has its depfile (`-MD`), and after a clean
rebuild the frames match.
