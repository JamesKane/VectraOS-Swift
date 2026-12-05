# Smidiríní: the reference game

A design specification (2026-12-05, draft) for V9's reference game
(roadmap, D176): a brick breaker in the line of Arkanoid and MegaBall,
with 3D particle effects, arcade sound effects and a high-score board.

**Smidiríní** (Irish, "smithereens"; the program is `smidirini`) is a
working name; the name is the owner's to choose (§12).

Nothing here is built. The decisions it needs are in §11 and the open
questions in §12.

## 1. Goal and scope

**Goal:** a game that is worth playing for twenty minutes and that, by
being played, proves V9: a frame loop with an intent, input and audio
rings, Vulkan through Loinnir, and hot reload with looped replay and no
frame missed. It is the program the SDK's game surfaces grow from
(principle 22), as `minimal` is for the core loop.

- **In scope:** one player; keyboard and pointer; a campaign of our own
  levels; capsules and multiball; 3D particles; synthesised sound
  effects; a local high-score board with replays; the attract mode.
- **Later:** gamepads (V9's controller design), music, a level editor, a
  swarm-wide board, spatial audio (`docs/audio.md` §7.4).
- **Out of scope:** network play, an online leaderboard run by anyone
  but the user (principle 27), and any other game's levels, art, sounds
  or names. The mechanics are the genre's; the content is ours.

**Where it runs:** the Orange Pi 6 Plus first, then amd64 and arm64
under QEMU with Venus. Not rv64 until a board there has a GPU; its
simulation tests run everywhere.

## 2. What VectraOS already gives it, and what it lacks

| Need | Today | Gap |
|---|---|---|
| Loop, window, frames | sdk(2): one port, `requestFrame`, `target` and `refresh`, FIFO and mailbox | the `frame` intent (principle 11): the SDK has no thread intents |
| Fullscreen | the SDK's `Loop.setFullscreen` (radharc-window(5)) | none |
| Keys | `.keyDown`, `.keyUp`, HID usages, `typed`, `isRepeat` | none |
| Pointer | absolute, in window points | capture or relative motion: a paddle loses a pointer that leaves the window |
| GPU | loinnir(2): instanced draws, one alpha blend, copies | a blend mode on `pipeline` (additive), a depth attachment; the core's `ColorBlendAttachment` takes blend factors and the Mali backend maps them (`PipelineMapping.factor`) and claims depth, both to confirm on the board |
| Hot reload | hotreload(2): `@HotState`, `HotHost`, `hot` for an installed app | `HotFrame` carries CPU pixels and eight keys: no pointer, no key releases, no GPU, no sound |
| Replay | the design in `docs/plugins.md` §2.3 | not built |
| Sound | audio(4): push streams, 16-bit stereo at the device's rate, mixed | no SDK call (`Audio.output(usage:)`, `docs/audio.md` §7.7), no usage, no way to ask for a short queue |
| Scores | Taisce: typed attributes, indices, live queries (query(6)) | how an app confined to one directory gets its index (§12) |

Each gap is closed in the SDK or the library it belongs to, with its
manual page (D86), not inside the game.

## 3. Shape

```
  ┌────────────────────────── smidirini (tier 0) ─────────────────────────┐
  │ host: Loop, window, Loinnir, audio stream, score files, input log     │
  │    events ──▶ ┌──────────── image (hot reloaded) ───────────┐         │
  │               │ sim: fixed steps over the state block        │         │
  │               │ view: state ──▶ instance lists, camera       │         │
  │               │ sound: state's cues ──▶ voices ──▶ samples   │         │
  │               └──────────────┬──────────────────────┬───────┘         │
  │            draw lists, shaders│              samples │                 │
  └───────────────────────────────┼──────────────────────┼────────────────┘
                                  ▼                      ▼
                         Loinnir ──▶ Radharc      /svc/audio (push stream)
```

- **The host** owns everything that survives a reload and can't live in
  the state block: the window, GPU memory and pipelines, the audio
  stream, files. It changes rarely.
- **The image** is the game: simulation, view and sound. All of its
  state is in the state block.
- **Tier 0, Embedded Swift,** because `HotHost` is tier 0 only. No
  `Set`, no `Dictionary`, no key paths; the other tier 0 pitfalls in
  `CLAUDE.md` apply.
- **No allocation in the frame loop:** not in the simulation, the view,
  the mixer or the host's submit.

## 4. Play

### 4.1 The field

A box seen from the front and a little above: three walls, an open
floor, the paddle near the floor, bricks in a grid of 14 columns by 20
rows. Play is on one plane; depth is for looks only (brick thickness,
particles, camera). The field is 224 by 288 units, portrait, centred in
the window and scaled to fit; the sides hold the score, lives, level and
the capsule in effect.

### 4.2 Paddle and ball

- The paddle follows the pointer's x, or the arrow keys with
  acceleration; Space or the left button launches and fires.
- **The paddle aims.** The angle off the paddle comes from where the ball
  struck it, from 60° left of vertical to 60° right, plus a part of the
  paddle's own speed. After a wall or brick bounce too, it is never
  within 15° of horizontal.
- The ball speeds up with time and with each ceiling strike, to a cap
  per level, and returns to the level's start speed after a lost life.
- **No endless loops.** After ten seconds without touching the paddle or
  a breakable brick, the ball's angle is nudged by the simulation's own
  random stream.
- Three lives; one more at 20,000 points and at each 60,000 after.

### 4.3 Bricks

| Brick | Behaviour |
|---|---|
| plain | one hit; its colour sets its points |
| tough | two to four hits, cracking at each |
| steel | never breaks; doesn't count toward clearing |
| explosive | breaks its eight neighbours, which may chain |
| moving | slides along its row between obstacles |
| regrowing | comes back after 12 s unless the level is cleared |
| ghost | invisible until first hit |

A level is cleared when no breakable brick is left.

### 4.4 Capsules

A broken brick drops a capsule with the level's odds; it falls, and the
paddle catches it. One paddle effect is in force at a time (a new one
replaces it); ball and field effects stack. Losing a life clears all.

| Capsule | Kind | Effect |
|---|---|---|
| Wide / Narrow | paddle | the paddle grows or shrinks |
| Catch | paddle | the ball sticks; launch it again |
| Laser | paddle | fire two bolts upward |
| Multi | ball | each ball becomes three |
| Fire | ball | goes through breakable bricks for 8 s |
| Mega | ball | three times the size for 10 s |
| Slow / Fast | ball | speed down, or up with double points |
| Floor | field | a barrier saves one lost ball |
| Gate | field | an exit at the right wall: leave the level, with a bonus |
| Life | field | one more life; rare |
| Skull | field | loses a life; looks it |

Up to 24 balls at once. A life is lost when the last one falls.

### 4.5 Score

Brick points by colour and hits, times a combo that rises with each
brick broken since the ball last touched the paddle (to ×8), plus bonuses
for capsules caught, balls left in play at a clear, and time.

### 4.6 Levels

Our own text files, in the shape of the system's directive files: a
header (name, ball speeds, capsule odds, palette), then the grid, a
character a brick. The first set has 24 levels, the last of which is a
set piece with moving walls of steel. Levels ship in the app; a file in
the app's data directory overrides or adds one. A malformed level is
refused with its file and line.

### 4.7 Modes and screens

- **Campaign:** the 24 levels in order.
- **Endless:** levels drawn from a seed, rising in speed. Its own board.
- **Screens:** title, play, pause (`p`, and when focus is lost), level
  clear, game over, name entry, high scores, settings. The title shows
  the **attract mode** after 15 s: the best recorded replay, playing.
- All screens are drawn by the game; there is no Kit window.

## 5. Simulation

- **Fixed steps of 1/120 s,** as many a frame as the time of the frame's
  events asks for (two at 60 Hz). The view interpolates the last two.
- **Integers only:** positions and velocities in 16.16 fixed point,
  angles from a table. The same inputs give the same state on every
  arch, whatever its FPU, which replay and score checks rest on.
- **Time and chance come from outside the step:** time from events,
  random numbers from a generator whose seed is in the state. The
  simulation never reads a clock.
- **Swept collision:** a ball's movement in a step is tested as a swept
  circle against walls, paddle and the bricks of the cells it crosses,
  earliest hit first, so no speed tunnels.
- **Fixed capacity,** since `@HotState` is `BitwiseCopyable`, in
  `InlineArray`s:

| Thing | Most |
|---|---|
| bricks | 280 |
| balls | 24 |
| capsules falling | 16 |
| laser bolts | 16 |
| bursts (§6) | 256, the oldest replaced |
| cues to sound a frame | 32 |
| inputs a step | 8 |

The whole state fits well inside the block's 1 MiB; its size is checked
at compile time. A level added or a field changed alters the layout
hash, so the image carries `hot_migrate` for the layouts it can take.

- **The simulation is a library** with no GPU, sound or file in it,
  tested on the host.

## 6. 3D particles

### 6.1 Particles are computed, not stored

The state holds **bursts**, not particles: kind, origin, direction,
colour, start step, seed and count. The vertex shader gives each
particle of a burst its place from those and its index, in closed form
(launch velocity, gravity, drag, spin), and drops it when its life is
over. So:

- the state stays small, and replay shows the same sparks;
- a reload changes how every particle in flight looks at once;
- it needs no compute dispatch, which Loinnir lacks, and no CPU work a
  particle.

The cost: particles don't collide. The floor is faked by reflecting the
closed form once.

### 6.2 Effects

| Event | Effect |
|---|---|
| brick hit | a fan of sparks along the ball's rebound |
| brick broken | the brick bursts into tumbling shards in its colour, with sparks |
| explosive | a shock ring, a flash, many shards; the camera shakes |
| chain | each link's burst delayed a step or two, so it reads as a wave |
| ball in flight | a trail; fire and mega balls their own |
| paddle hit | a ripple along the paddle, a few sparks upward |
| capsule | a glow as it falls; a spiral into the paddle on catch |
| laser | bolt trails and impact splashes |
| life lost | the paddle comes apart and falls out of the field |
| level cleared | fireworks in depth while the walls fold away |
| new high score | confetti behind the name entry |

Behind the field, a slow starfield gives the depth.

### 6.3 Drawing

One perspective camera. A frame is a handful of instanced draws, at
most sixteen:

1. background and walls;
2. bricks, solid boxes with a simple light, drawn back to front, back
   faces collapsed by the vertex shader;
3. paddle, balls, capsules;
4. shards, alpha blended, in burst order;
5. sparks, trails, rings and glows, **additive**, which needs no sort
   and no depth;
6. text and the side panels.

- The camera is fixed so that painter's order is right for the bricks.
  A depth attachment, if Loinnir gains one, would let shards turn among
  them; the first version doesn't need it.
- Glow is sprites with soft falloff, not a post-process pass.
- Shaders are GLSL in the app's directory, compiled by `vx shaders` into
  Swift byte arrays in the image, so a reload brings new shaders and the
  host rebuilds its pipelines when `loads` rises. A shader the device
  refuses keeps the old pipeline and says why.
- **Settings:** particle density (off, low, full), screen shake, and a
  flash limit, on by default, that caps full-field brightness changes.

## 7. Sound

### 7.1 Synthesised, in the image

Effects are made by a small synthesiser: square, triangle and noise
oscillators, a pitch sweep, an envelope, a one-pole filter, and 16
voices (the oldest, least important voice is taken). It is integer and
fixed point, as the simulation is, with no libm, so its samples are the
same on every platform. An effect is a few
numbers, so it ships in the image, hot reloads, and needs no asset
pipeline or sample licence. Samples made on a host could join later.

| Cue | Character |
|---|---|
| paddle hit | a rounded "tok", pitched by where it struck |
| wall, ceiling | a short dry click |
| brick broken | a bright blip, rising a semitone with the combo |
| tough brick | a duller knock, higher as it cracks |
| steel | a metallic ring |
| explosion | a filtered noise burst with a low thump |
| capsule falls / caught | a warble / an arpeggio, major for good, minor for bad |
| catch, launch | a soft clamp, a spring |
| laser | a falling zap |
| multiball | three quick rising notes |
| mega, fire | a swell on start, a fall as it ends |
| life lost | a long descending sweep |
| level cleared, high score | short fanfares |

Cues pan with their x on the field. At most four of one cue start in a
step, so a chain reaction is loud but not clipped to mud.

### 7.2 Reaching the device

- The game opens one push stream with the `game` usage once usages
  exist.
- **It mixes a short lead,** not whole clips: audio(4) takes up to 64 KiB
  (about 370 ms at 44.1 kHz) before a write waits, and a game that fills
  that is a third of a second late. Each frame the game writes only up
  to a target lead (two quanta and a frame's worth, to start), tracked
  from the time it has written; the SDK's stream should report what is
  queued, and take a watermark (`docs/audio.md` §5.5).
- A voice's samples come from the simulation step of its cue, so a replay
  sounds the same.
- With no audio device the game plays silently and says so in its
  settings screen.
- Volume and mute are the game's settings until usages carry them.

## 8. High scores

- **A score is a file** in the app's data directory on Taisce,
  `/data/Games/smidirini/scores/`, with typed attributes:

| Attribute | Type |
|---|---|
| `Score:Points` | int64 |
| `Score:Name` | string, at most 12 characters |
| `Score:Mode` | string: `campaign`, `endless` |
| `Score:Level` | int64, the level reached |
| `Score:Date` | time |
| `Score:Rules` | string: the hash of the simulation and levels |

  The file's contents are the game's replay (§9).
- **The board is a live query** per mode, ordered by `Score:Points`,
  limit 10, through an index on it. A score added by anything (another
  window, `cp`, a swarm sync) appears without the game polling.
- **Name entry** uses what the keys type (`typed`); the last name is
  offered again.
- **A score can be checked.** Playing its replay under the same
  `Score:Rules` must give the same points. The board marks entries that
  were checked, those that failed, and those of older rules (shown, not
  checkable). This catches corruption and bugs, and casual editing; it
  is not anti-cheat, since anyone can write a replay.
- Only the ten best of each mode keep their replays; a lower score's file
  is removed.
- With no volume, the board lasts as long as the program, and says so.
- **Swarm board (later):** other machines' score directories, mounted
  over 9gate and joined into the query, only where the user's policy
  allows (principle 27).
- From the shell: `attr` reads the entries; no other format is needed.

## 9. Hot reload and replay

V9's exit: the game runs with hot reload and looped replay, with no frame
missed at a reload.

- **Reload** is hotreload(2)'s: `vx reload` renames a new image into
  place, the host looks at most every 50 ms, and the new code runs from
  the next frame over the same state.
- **A recording** is a snapshot of the state block, then each step's
  inputs (paddle position, keys down and up, the step number). It is
  small enough to keep for a whole game, since the simulation takes
  nothing else.
- **Looped replay,** a developer key: mark a start, mark an end, and the
  host restores the snapshot and plays the inputs again, round and
  round, while the code changes under it. The paddle's physics is tuned
  this way.
- **Divergence is shown.** Every 120 steps the recording holds a hash of
  the state; a replay under changed code that differs says at which
  step. Under unchanged code, differing is a bug.
- A reload that refuses (layout changed, no `hot_migrate`) leaves the old
  code running and shows `refused`.

This is the generic record and replay of `docs/plugins.md` §2.3, built
in the SDK for any hot host, with the game its first user.

## 10. Budgets and checks

Proposed; each lands in `docs/performance.md` with its check and V9, and
limits marked "measured" are set from the first measurement on the
board. Checks judge state and mechanisms; timings are budgets a board or
KVM run reports, never test failures on a shared machine. Each check
fits within a few minutes.

| Budget | Limit | Check |
|---|---|---|
| `reload.frames_missed` | 0 | the game reloads during a replay; Radharc's and the loop's counts |
| game-loop frame error against present feedback, p99 (D107) | ≤ 1 ms | board run, FIFO, a replay of the heaviest level |
| `reload.module_10k` | < 1 s (missed and accepted at 1.5 s, D122) | as boot-reload, if the image reaches that size |
| `game.sim_step` | measured | one step with 24 balls and a full field, bench |
| `game.frame_cpu` | ≤ 4 ms of a 16.7 ms frame | trace zones on the board |
| `game.particles` | 20,000 live at 60 Hz, measured | board run, a scripted chain explosion |
| `game.draws` | ≤ 16 a pass | counted in the host, tested |
| `game.frame_allocs` | 0 after the first level loads | run-time count |
| `audio.game_latency` (`docs/audio.md` §10) | 11 ms plus external delay | trace and loopback on the board |
| `game.audio_underruns` | 0 over a replayed level | `/svc/audio/status` |
| `game.cold_start` | measured; to start from `desktop.cold_start`'s 50 ms | the launcher to the first frame |
| size | a ceiling set at the first step (proposed: 6,000 Swift lines, host and image) | `vx loc --check` |

D107 also judges "synth at 128 frames: 0 underruns" in V9. The game's
push stream doesn't prove it; that is a pull client's budget, and needs
either the audio work's own program or a pull mode for the game's
synthesiser (§12).

### Tests

- **Host:** collision cases, including corners and high speed; each brick
  and capsule; the level parser, with refusals; the synthesiser's output
  against stored hashes; score attributes and ordering; a recorded game
  replayed to the same hash, on both host platforms.
- **In QEMU** (a suite, D20, with its `docs/risk.tsv` rows): a short
  scripted replay runs to a known state hash; with particle density off, the
  screen's integer-derived parts (bricks, paddle, balls, text) are read in
  the guest at named steps, and bursts are judged by count, not pixels,
  since GPUs round their floats differently; the audio service reports audible
  quanta; a score is written and the live query shows it; a reload
  during the replay misses no frame and keeps the hash.
- **On the board:** the budgets above, added to board-test.

## 11. Decisions this needs

1. **The game's name** (D12).
2. **Where it lives:** `games/smidirini/`, built into images and also
   installable as an app of the volume (launcher(8)). Proposed: both.
3. **Hot host for a GPU program:** extend `HotFrame` with input events,
   draw lists and cues, or let a host declare its own frame structure
   over `HotHost`'s loading. Proposed: the second; `HotFrame` stays the
   minimal one, and the loading, hashing and replay stay shared.
4. **Pointer capture** in radharc-window(5): who may ask, and how the
   user always gets out (the focus keys, and the trusted prompt, must
   break it).
5. **Loinnir's blend choice,** and whether depth comes with it.
6. **The SDK's push-audio call,** its queue report and watermark.
7. **The replay file's format:** the IPC wire format (D6), with the
   state snapshot and an input stream. No new encoding.

## 12. Open questions

1. **The name.** "Smidiríní" is a proposal; an ASCII title on screen and
   in paths either way.
2. **Order of work.** Proposed: (1) the simulation library and levels,
   host-tested; (2) the window and bricks on Loinnir, hot reloading;
   (3) particles; (4) sound, with the SDK call; (5) scores; (6) record,
   replay and the attract mode; (7) the budgets and V9's exit. Steps 1
   to 3 need no V9 audio or controller work and could start earlier,
   which is the owner's call (milestones run in order).
3. **Indices for a confined app.** Declaring one is a call on the volume.
   Does the app get that right for its own attributes, or does the
   installer declare an app's indices from its manifest?
4. **The 128-frame synth budget:** does the game grow a pull mode, or is
   the budget another program's?
5. **Music.** None in the first version. A tracker-style player over the
   same synthesiser would be the cheapest second step.
6. **A machine with no GPU.** Proposed: the game says it needs one. A
   CPU renderer would be a second path for one job (principle 1).
7. **Mailbox:** the frame budget is judged FIFO; whether a lower-latency
   setting is offered is a matter of measurement.

## Sources

- `docs/roadmap.md`, V9; D92, D107, D176, D179 to D181, D184.
- `docs/plugins.md` §2 and §9; `docs/audio.md` §5, §7 and §10;
  `docs/performance.md`.
- sdk(2), hotreload(2), loinnir(2), gpucore(2), audio(4), query(6),
  manifest(6), radharc-window(5).
- The genre: Taito's *Arkanoid* (1986) and Ed Mackey's *MegaBall*
  (Amiga), for mechanics only.
