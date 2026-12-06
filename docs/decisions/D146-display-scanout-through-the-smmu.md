# D146. The board's display: scan-out through the display SMMU without a copy, `present` in the display class, then the DisplayPort transmitter for EDID, hotplug, mode setting and link rates (2026-10-29, decided; for the owner's review; extends D120, D126)

V6's item 6 left three follow-ups after linlon(3)'s flip:
- mode setting;
- hotplug;
- scan-out through the display SMMU, with no copy.

linlon flips firmware's output at firmware's mode. Its DMA goes through
the stub's BTI, and the engine's streams stay in bypass on the display
SMMU, so the engine could read all of memory. A layer then scans out
only physically contiguous memory, so every flush copies the damage
into one of two buffers of linlon's own.

The functional specs in `chinese-wall/specs` (`linlon-dpu`,
`sky1-dp-tx`) cover what is missing:
- **Streams.** Each engine n has five stream ids on the display SMMU,
  6n, 6n+1, 6n+3, 6n+4 and 6n+5 (6n+2 is its AFBC encoder's). They
  need the same translations (`linlon-dpu/08 §8.2.1`).
- **TBUs.** The layer's TBU-enable bit is for integrated TBUs only, and
  stays 0 behind an external SMMU (`01 §1.5`).
- **Coherency.** The engine never snoops the CPU's caches, whatever
  `_CCA` or the SMMU's coherency say (`08 §8.2.3`).
- **The HDMI converter.** The board's PS185 is a transparent
  DisplayPort-to-HDMI converter (`sky1-dp-tx/04 §4.9`). Plug detection,
  the monitor's capability registers (the DPCD) and its EDID all come
  over DP4's AUX channel. Our board notes said "the PS185 gives no
  EDID", after AbyssBSD, which never drove AUX.

The owner chose the order (2026-10-29): this design, then step 1.

## Decided

### 1. A BTI for a named component

**IORT's named components** (node type 1: platform devices, the
Sky1's display engines among them) get BTIs on their SMMUv3.
- **The id.** `bti_create`'s id on an SMMUv3 unit is a PCI requester
  id below 2^16. With bit 32 set, the low 32 bits name a named
  component by its node's offset in the IORT. Both the kernel and
  devmgr read that table, and the offset is firmware's, stable for the
  boot.
- **The claim.** It takes every stream id the node's mappings route to
  this SMMU: one domain, one context descriptor and one ASID, with
  each stream's entry pointing at the same context descriptor.
- **Reserved memory.** Reserved ranges (RMRs) of any of those streams
  are identity-mapped in the domain, as for a PCI device's stream.
  Firmware's framebuffer stays reachable, so `show` of 0 still puts it
  back. Device addresses are never allocated over a reserved range.
- **The release.** Each stream returns to bypass if it has reserved
  memory, and aborts otherwise, as one stream does today.
- **What a claim costs.** Nothing: each stream's entry stays valid,
  bypass until it translates (its second word is written first, then
  its first in one store). It was first made invalid, then translated,
  and a stream scanning out then took C_BAD_STE (event 0x4, which every
  board boot logged for stream 0x18) and missed its fetches for that
  moment (2026-12-06).

### 2. devmgr gives it

devmgr matches each ACPI device to a named component by the node's
device object name (`\_SB_.DPU4`; names compared segment by segment,
each padded to four characters). That device gets the SMMU's BTI in
place of the stub's, and its `dma` line says `translated by SMMUv3
<base>`. A platform device no named component names keeps the stub.

### 3. Display class version 3: `present`

`present(output, image, damage)` shows the image on the output with
its damage, in one latch. It returns when the frame showing it is the
one being scanned out. `show` and `flush` stay. A client of version 3
draws into an image that isn't on the screen and presents it, so
nothing it draws tears.
- **linlon.**
  - `attach` pins the image through the BTI: one run of device
    addresses, so the layer reads it as one linear buffer.
  - `present` cleans the CPU's caches over the damaged rows
    (`vmo_op_range` `CACHE_CLEAN` on the image's VMO), points the layer
    at the image, and latches.
  - linlon's own buffers and its copy go.
  - `flush` of the shown image cleans the damage and latches with no
    change of buffer. It is version 2's single-image path, which tears
    while the client draws.
- **virtio-gpu.** `present` is `flush`, then `show` if the output was
  showing another image. The host's copy is the GPU's
  (`TRANSFER_TO_HOST_2D`).
- **Radharc.**
  - It keeps two images per output and presents them in turn.
  - A frame copies from the composed desk, as before, into the image
    that isn't shown: its damage and what the last frames put only in
    the other image (buffer age; linlon's `Buffers`, moved to the
    display class's library). The driver's copy goes.
  - Twice an output's memory is the cost: 8 MiB more at 1080p.

### 4. dptx(3): the transmitter, read first

A driver for the Sky1's DisplayPort transmitter (`CIXH502F`), in the
display class's tree.
- **Firmware's link stays up** until a replug or a mode needs another.
  dptx resets nothing; it sets the PHY's rate only for a link a mode
  needs (§5).
- **Trained again after a replug** (the owner, 2026-10-29). On the
  board the PS185 drops HPD while its monitor is gone, and the link
  with it: replugged, the monitor stayed dark. So where the lanes say
  the link is lost, dptx trains it again at the rate and lanes firmware
  trained. On the board it came up at HBR x4, swing 0, in two tries.
- **What it reads.** Over AUX, the DPCD and the EDID (I2C-over-AUX, at
  `0x50`). linlon's `edid` returns that EDID, and Radharc names the
  output by it (D120).
- **Hotplug.** HPD's level and its interrupt are watched. A monitor
  plugged into or out of the PS185 is a short HPD pulse and a change of
  the DPCD's sink count, and becomes `outputsChanged`. An HPD going low
  and staying low, where the link itself is lost, does too.
- **Its interface to linlon** (decided when written, 2026-10-29): a
  protocol, `vectraos.display.link`'s `Link`: `sink` (a monitor there,
  and the sink count), `edid`, and the event `sinkChanged`. linlon
  follows it on a thread of its own and says each change as the display
  class's `outputsChanged`.
- **Pairing and power.** devmgr pairs the n-th transmitter with the n-th
  engine by register address (our ACPI library doesn't read `_DSD`'s
  graph, which names the same pairs), starts the link class before the
  display class, mounts the engine's platform directory at dptx's
  `/dev/engine` (its `power`, read before any register: the
  transmitter has no power resource of its own and sits in the engine's
  domain), and the transmitter's tree at linlon's `/dev/link`.

### 5. Mode setting, and the link at the rate a mode needs

Training at other rates is in V6 (the owner, 2026-10-29), with the mode
setting: the engine's timing, pipeline 0's pixel clock over SCMI, the
transmitter's stream registers (its MSA, transfer unit and video
adapter), the link at a rate that carries the mode, and the modes
offered taken from the EDID.
- **The PHY.** devmgr grants the combo PHY its transmitter's `_DSD`
  `dp_phy` names (the PHY device is the named port's parent). dptx sets
  PLL1 for RBR, HBR or HBR2 in `sky1-dp-tx/03 §3.8.3`'s sequence, on a
  PHY in DisplayPort-only mode only, and gives each training step's
  drive levels to every lane. Level 0 is firmware's drive registers,
  which differ from the vendor's table on this board; higher levels are
  the table's. HBR3 waits: its spread-spectrum writes are an open
  question in the spec, and no sink here trains it.
- **Which link.** One that is up and carries the mode with 5 % to spare
  is kept; otherwise the slowest rate, and at it the fewest lanes, that
  does (the community's rule after the vendor's). A failed training
  tries the next.
- **The link's interface**, version 2: `capacity` (the pixel clock the
  sink's best link carries at 24 bits a pixel), `stop` and
  `start(timing)`.
- **Taking over firmware's timing** follows `linlon-dpu/08 §8.5` for
  every mode set: the stream stopped, a two-phase disable, the pixel
  clock gated, set and ungated, `ip_reset` pulsed through the S5 reset
  controller, the data path built anew (one layer into the compositor
  over black, the image processor, the timing), then the stream
  started. A shown image keeps its size, from the top left.
- **Firmware's conventions win over the vendor driver's**, where the
  board shows them: the MSA's sync polarity as the mode has it and the
  engine's inverted, the secondary stream off, firmware's programmed and
  prefetch lines.
- **Display class version 4**: `modes(output)` (size, refresh and
  pixel clock; the preferred first) and `setMode(output, mode)`.
  `Output` stays as it is. virtio-gpu offers its one size.
- **What modes.** The EDID's detailed timings (and its CTA-861
  extension's), its established and standard timings and CTA video
  codes that a table of common DMT and CTA-861 modes holds; progressive
  only, up to 600 MHz (one pixel a clock), within the timing
  controller's fields and the link's capacity.

On the board: 720p, 640x480 and 1080p set and shown, the link at RBR
x1, RBR x4, HBR x4 and HBR2 x4, and 1080p after RBR x1 bringing up RBR
x4 by itself.

## Deferred

HBR3, MST and audio are out of V6: the owner defers them to a grouping
of their own (2026-10-29).

## Open: the owner's

The board's other DisplayPort outputs.

## Left out

AFBC, the scalers, a second layer, rotation, the AFBC encoder, PSR,
HDCP, DSC and adaptive sync.
