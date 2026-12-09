# D210. Screen capture: Radharc's `capture` serves the whole screen, one frame an output, as the image it presented, taken out of its rotation and handed over read only; a trusted surface refuses it; drive(1) saves a frame as a PNG (2026-12-06, accepted)

Status: accepted (the owner, 2026-12-06: the held-out image, the cpu
server's grant and no frame while a trusted surface is up are fine as
defaults, to be revisited later). The scope is the owner's (2026-12-05:
Radharc's `capture`, its whole-screen grant only, as D175 sketches it,
the rest of D175 staying proposed); the design below is the draft's.

D111 named `capture` among Radharc's gated services and D116 left it under
"Not yet". D175 explored it with `observe` and `inject`, by the window and
by meaning first, and scheduled nothing. This builds the one piece the
project has a use for now: the V6f closeout's frames of the board's desktop
for the site (roadmap, V6f item 10). The site's screens are QEMU frames from
before the window frame (D199), its shadow (D200), per-output scale (D203)
and the present Deskbar, and `pixel` can read one pixel at a time only.

## Decided (the owner)

- **Only the whole screen.** `capture` has no per-window grant here. A
  window's frames, `observe` and `inject`, and D175's actor model stay
  proposed there.
- **The trusted path stays out of it** (D111): the prompt, and the lock
  screen drawn on the same path (D118), are never in a frame a holder gets.

## Proposed

- **A gated service, as `shortcuts` is** (D116). A client whose manifest says
  `grant windows capture` gets `/svc/windows/capture` once the user allows
  it, and Radharc holds the channel while the question is open: D111's four
  answers, `Grants:APP.capture` recorded for *always*, Settings listing and
  revoking it, a revoke closing the channel. The prompt reads
  `wants to capture the screen`, which says more than `shortcuts` does: a
  frame is everything on screen.

- **The holder over `vx cpu` is the cpu server.** A script run through
  cpu(8) has Radharc's tree as the cpu session has it, so the grant is the
  cpu server's, and anything run over that link may capture once it is
  given. This is as wide as D111's per-app grants get. It is accepted
  because the link is the owner's own authenticated access (D103),
  because Radharc's bar shows a lamp naming the holder while a `capture`
  channel is open (D175's lamp, taken as is), and because Settings revokes
  it. Someone at the board answers once, with *always*, before scripts run
  (only physical input answers: D111). Finer grants, by program, wait for
  D175's actor model.

- **The protocol, `todhchai.radharc.Capture`,** in the one wire format
  (D6), a channel: `outputs()` returns each output's index, size in device
  pixels, scale and place on the screen; `frame(output)` returns that
  output's frame: a read only VMO handle, its width, height, stride and
  format (the 32-bit `0x00RRGGBB` sRGB words of a window's image, as
  radharc-window(5) says), and a serial that counts the frames Radharc has
  presented on that output. It throws `secure` while a trusted surface is
  up, `nothing` before the output's first frame, `denied` once revoked.
  The screen is the outputs side by side, so the holder places them by
  `outputs()`.

- **A frame is an image Radharc presented, handed over, not copied.** Radharc
  gives each output two images (radharc(4)); the one last presented is the
  frame. `frame` takes it out of the rotation: the holder gets a read only
  handle to the image (the display keeps showing it until the next present
  replaces it), and Radharc allocates a replacement image from the display
  driver for its own rotation, the machinery it already has for a mode
  change. The image is never written again, so the holder reads a still
  picture however long it takes; closing the handle gives it back. The
  unified-memory rule stands: no pixel is copied to make a frame, and the
  display's own hand-off is untouched. A channel takes at most eight frames before `frame` throws `busy`, so a script can't take every image
  the driver has.

- **While a trusted surface is up there is no frame.** D111 said a capture
  shows the prompt as black. A frame is a whole image of the output, with
  the prompt and the screen dimmed to a quarter of its light, so a frame
  with a black hole would show that a prompt was there, and an image taken
  from the rotation after the prompt was drawn into it would hold it. So
  `frame` throws `secure`, and the frame last presented before the surface
  came up, if a holder has it, is clean: it was taken out of the rotation
  before the prompt was drawn. `pixel` is unchanged (it reads the panel as
  black, D111). This amends D111's one line about capture, as the roadmap
  already words it ("which `capture` can't read").

- **drive(1) gets a step, `shot <file>`:** it opens `/svc/windows/capture`,
  asks for every output's frame, and writes the screen as a PNG at `<file>`,
  the outputs side by side. The PNG is the frame's rows as stored deflate
  blocks: there is no compressor on the device and nothing third-party may
  be put there (D4), and a 1080p frame is about 8 MiB uncompressed. The file
  is written where drive's namespace has it, as `/mnt/term/root/...` over
  `vx cpu -r` (vx-cpu(1)), so the frame lands on the dev machine. `shot`
  waits for `settle` as a script has asked (drive's other steps' pacing,
  not a new one), and prints `drive: shot <file>, <w>x<h>, frame <serial>`,
  naming the frame so the caption's commit and image can be told from the
  line. A scene is then a drive script that can be run again, as the
  roadmap wants, and the site's frames are made by scripts kept in
  `docs/boards/orangepi-6-plus/`.

- **Host side, `vx`,** may recompress a PNG for the site (a host tool may use
  third-party compressors to make our artifact formats, D4); the frame as
  the board wrote it is the source.

- **What a frame for the site must not show** (the roadmap's exit): no
  user's name, no address, no node's name, no retouching. That is a rule for
  the scripts and for the person who reads the frames before they are used,
  not something `capture` can enforce; the scripts open only synthetic
  content, and the frames are read once before they are published.

## Tests and budgets

- **Host tests:** the protocol and its layouts (the IDL's tests), the grant
  and its refusals (`denied` and `secure`), the busy limit, and `shot`'s PNG
  (a known frame's file decodes to the same pixels through the PNG codec).
- **In QEMU,** a boot test that takes a frame of a known desktop and checks
  its pixels against `pixel`, takes none while the prompt is up and takes one
  after, and sees the lamp; every added test with its `docs/risk.tsv` row.
- **A budget with a check** (principle 13): a frame costs no pixel copy.
  The check is a mechanism, not a timing (the owner's rule on timing tests):
  the frame's image is the image the output presented (the same memory
  object), and Radharc's own rotation has two images again after it.
  `capture.frame` is reported as a budget in ns on the board's run
  (the cost of the call, replacement image included) and judged against its
  history by `vx bench`; it lands with the first number measured.
- **On the board,** the drive scripts for the closeout's frames run on the
  release build at 1920x1080 over `vx cpu`, and their output is the first
  use.

## Built (2026-12-06)

What the build settled, where it differs from the draft above:

- **A channel takes eight frames,** not four held at once: Radharc has no way to see a holder let one go (the handle
  is the holder's), so the count is of frames taken on the channel. A script opens a channel for each `shot`.
- **Asked again before the next present,** an output gives the same image (an idle desktop presents nothing, and two
  `shot`s in a row must both work).
- **A trusted surface is judged twice:** while one is up, and by each image, marked when its frame was copied or drawn
  (`secure`); an image drawn while the prompt or the lock screen was up is never given, even after it has gone.
- **The boot framebuffer** (QEMU's ramfb, and a board with no display driver) holds no image of Radharc's: its frame
  is the composed desk copied into pages of their own, the one copy; every display driver's outputs are handed over.
- **On the GPU's direct path** (the Mali driver on one output) the target last shown is taken out and a new one made
  and attached; the old target's texture is kept for the process's life (at most sixteen), since the memory under a
  handle is the GPU's. Its frame carries an alpha byte that `shot` drops. On the Orange Pi 6 Plus a frame taken this way was right.
- **The lamp is Deskbar's** (2026-12-09), a row of its panel naming the holders, read from Radharc's `capturing` file
  (`none`, or a name to a line, answered when it changes). Radharc's `status` counts the holders and the frames given,
  and Settings lists the grant. `shot` holds the channel only for its frames, so a frame of the site shows the lamp
  only for a program that keeps the channel open.
- **The prompt says the service's name** (`capture`) beside the app, as it says `shortcuts`'s; its own wording
  ("wants to capture the screen") is not made.
- **The test of `shot`'s PNG** reads the stored blocks itself (there is no PNG decoder in the tree): the chunks'
  CRC-32s, the zlib stream's Adler-32 and the rows' pixels.
- **The cpu server holds the grant,** its manifest saying `grant windows capture`: the user answers Radharc's
  question once, at the board, with *always*.

## Not chosen

- **A copy of the screen into a buffer of the holder's:** it would be simple
  and could carry the prompt as black pixels. It copies 8 MiB a frame for a
  holder that reads once, and the display path already has the image.
- **Reading the screen through `pixel`:** one pixel a call.
- **A screendump in the compositor's own control file,** for the dev
  machine only: it would be a second route to the screen beside the gated
  service, and nothing would ask the user (principle 1, and D111's rule that
  a gated service asks).
- **Window capture first, by meaning (D175):** needs the accessibility tree
  Kit builds but doesn't give Radharc, which this item doesn't need.
- **A black hole where the prompt is:** see above.

## Open

- Whether the frame should carry the output's colour description, so a
  frame is never read as sRGB when the screen isn't.
- Whether `frame` should wait for the next present on request (a `fresh`
  flag), so a script need not `settle` before it.
- Whether a holder over a recording needs frames as a stream. This design
  is for stills; a stream would hand over each presented image as it comes,
  one of the cases for D175's `capture`.
- The lamp's look, with the other lamps (D175).
