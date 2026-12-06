# D211. About VectraOS: an app that says what this machine is and what it is doing now, in the HIG's own look; it reads what the system already serves, adds one file for the release and one for memory, and is the thing a screen capture shows beside vkmark (2026-12-06, proposed)

Status: proposed. The owner asked for it (2026-12-06): an About panel that
takes the place of the community's fastfetch in "rices", in the BeOS-inspired
design and not a terminal's; the goal is a screen capture of it and vkmark,
with frame rates, for the site (V6f item 10's frames).

## What it is

A window of the Kit, an app (manifest(6)) in Deskbar's menu, named
**About VectraOS**. Deskbar's Program menu has no About, and the HIG audit asked
for one (hig-audit.md, the Program menu: About and Settings); this is it, and
Deskbar's menu gains its row. It is an app like Inspector: a window, no tray.

The look is Haiku's About System, not a terminal's: the mark and the name
large on the left, the version under them, and on the right sections with
a heading and rows, each a label in the UI face and its value in the body
face; the memory as a gauge in the theme's progress bar, as Deskbar's gauges
are; no monospace, no box-drawing, no ASCII art, no colour swatches. It takes
the theme in force, so a capture in Platinum Indigo and one in Neon Tab are
both right.

## What it says

| Section | Rows | Where each comes from |
|---|---|---|
| (title) | VectraOS, `Version <v> (<commit>)`, the build's date | `etc/release`, a bootfs file the build writes (below) |
| System | Machine; Kernel; Uptime | `etc/release` (the board the image is for); the kernel's name and version there; the monotonic clock |
| Processor | `12 cores, up to 2.6 GHz`, and the clusters' sizes | devmgr's `cpus` (`/mnt/devmgr/cpus`): the count, the highest `mhz` |
| Memory | `Used of Total`, a gauge | proc(4)'s `memory` (below), from the kernel's memory statistics |
| Graphics | the GPU's name and driver (`Mali-G720, native`), each display's size and rate | the GPU class's `/dev/gpu0` and the display class, as Radharc's `status` reads them |
| Desktop | the theme in force | Radharc's `status` |
| Frames | the compositor's frames a second (live), its scanout (`direct` or copied), and each window's present rate | Radharc's `status` (`frames`) read twice a second; the window rates are below |

Live rows move: the page reads while the desktop is active (radharc(4)'s `idle`)
and stops when it is not, as Inspector does, so an About left open costs nothing.
Nothing in it is typed by a person at build time but the release file's words;
every other value is read from the system, so it is right on any board.

## vkmark with its frame rate in the capture

vkmark prints each scene's frames a second to its console, and the windowed
vkmark draws only the scene. A frame of both windows would show a scene and
no number. The number is the compositor's to know: Radharc counts the presents
of each window, and a window that presents in mailbox mode (D184) renders far
faster than the display shows. About's Frames section lists the windows that
present, each with two numbers: `rendered` (presents a second, as the window
made them) and `shown` (frames a second reaching the display). vkmark in a
mailbox window reads, say, `vkmark: 5973 rendered, 60 shown`. Radharc serves it as
a new `presents` file in its tree (radharc(4)), a line a window with a title and
the two counts over the last second; one source, read by About and by anyone
else. The system log window's `budget` lines stay the benchmarks' own record.

## Decided here

- One file for the release: the build writes `etc/release` into bootfs, an ndb
  record (ndb(6)): `name=VectraOS version=<v> commit=<sha> date=<d>
  kernel=croi machine=<the board the image is for>`. The machine is the image's,
  stated by the build, until the firmware's own name is read (the loader reads no
  SMBIOS today); QEMU images say `QEMU virt`. Nothing else holds the version.
- One file for memory: proc(4) serves `/proc/memory` beside `cpu`, given the
  system resource's INFO range as `cpu` is: `total`, `free`, `wired`, `heap`,
  `vmo`, `mmu`, `ipc`, `other`, in bytes, one `name value` a line, from
  `KMemStats`. Inspector's total and About's gauge read it.
- A table of the apps' words is not made: the section names and labels are
  About's, as an app's menu is its own (HIG).
- It is not a settings page, and runs no benchmark.

## Built in this order

1. The app, its manifest and page (about(4)), reading what is there: the name,
   the processor, the graphics, the theme, the uptime and the frames a second.
2. `etc/release` and its reader; `/proc/memory` and the gauge.
3. Radharc's `presents` and the Frames section's per-window rows.
4. Deskbar's menu row; the frames for the site, with vkmark running, through
   `shot` (D210).

## Tests

Host tests of the page's model over fixtures (the cpus lines, the release
record, the memory lines, a presents line) and of the rates between two
readings; a Runner frame checking the labels and a gauge; a boot check that the
app starts and its `status` line says its sections are read. No timing test:
the rates are computed from injected readings.

## Not chosen

- **A text dump in a terminal window (fastfetch's way):** the design's rule is
  against it, and an app is what Deskbar's menu holds.
- **The version in the kernel image:** it would be read by a call nothing else
  makes; a bootfs record is read as every other directive file is.
- **An overlay of frame rates drawn by vkmark or by Radharc on every window:**
  it changes what is shown; a capture of the real desktop is the point.

## Amended (2026-12-06, the owner)

The first build was judged spartan beside fastfetch's output, and the frame
rate was meant as an overlay, not a row. What changed:

- **More rows, from what the system serves:** Host, Kernel and Uptime; Chip,
  Cores and the top speed; Memory and Storage as gauges; the GPU's name and
  shader cores, the renderer and scan-out; the screen, its refresh and scale;
  the network address; the theme; and the build under the name. Two columns,
  not one.
- **`etc/release` has no version.** The project has none (no tags, no scheme),
  so the record is `commit`, `date`, `kernel`, `arch`, `machine` and `soc`,
  and the panel says `Build <commit>`. The build writes it for each image
  (`cmake/WriteRelease.cmake`): the Orange Pi 6 Plus for the board's images,
  QEMU's otherwise. A version, when there is one, is a field in the record.
- **`/proc/memory`** is built as decided (proc(4)).
- **No frame-rate row, and no `presents` file for About.** The rate is
  *over the window*: Radharc draws a small meter in the corner of a window
  that asks for one, showing the frames that window presents a second
  (`rendered`) and the frames that reach the display (`shown`). It is the
  compositor's drawing, so a screen capture holds it, and a window of vkmark
  in mailbox mode reads, say, `5973 / 60`. This reverses the "overlay" entry
  under Not chosen: that was a drawing *by vkmark or on every window*; this is
  an opt-in meter the compositor draws, for a capture of the real desktop.
  Planned, not built (roadmap V6f item 15); open: how a window asks (a
  `meter` line in its manifest, which the launcher gives Radharc with the
  window, is the likeliest), and whether it needs a grant.

### Built (2026-12-06): the meter

`ctl`'s `meter on|off [ID|TITLE...]` (radharc(4)), no manifest line and no
grant: `ctl` is the desk's own, as `lock` and `workspace` are, and the meter
only changes how a window looks to the person at the screen. Radharc counts
each window's presents taken and latched, reads them once a second while a
meter is on (a timer on the latch thread's one wait, and none otherwise, so
`idle.wakeups` is as before), and draws `<n> fps drawn` and `<n> fps shown`
as the scene's own 8 by 16 glyph quads over the window's top right. It is
drawn in every renderer's path, and a capture holds it. Not kept across a
window's close. The glyphs are not scaled with the UI.
