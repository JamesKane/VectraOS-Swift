# VectraOS

> *The future we were promised took a wrong turn somewhere around 1992. We went back for it.*

There was a moment when computing could have gone another way. Plan 9 made every resource a file and every machine part of one namespace. BeOS gave files typed attributes and answered live queries over them. The Amiga ran a whole multitasking desktop out of a few hundred kilobytes. Microkernels promised systems small enough to understand and too modular to bring down. Then the industry chose the other road: bigger kernels, deeper stacks, layers wrapped round layers, and machines their owners can no longer read.

The edge is where it shows. A Raspberry Pi, an SC8280XP board and a desktop PC each carry silicon that would have filled a machine room, and each comes with its own vendor SDK, its own kernel and its own idea of what a file is. Frames, packets and tensors get copied across boundaries they never needed to cross. The people who pay for it are the indie game developers, makers and systems hackers who just want the hardware to do what it says on the box.

**VectraOS takes the road not taken.** It is a retro-future operating system: the clarity of those lost systems, rebuilt from the ground up for the hardware of now. Maker SBCs, desktop PCs, the GPUs and NPUs attached to them, and a swarm of your own machines on the desk. A capability microkernel written in Embedded Swift with strict memory safety, so the language catches what a proof would otherwise have to. Neon on chrome. Small enough to hold in your head, fast enough to keep a frame deadline.

> [!WARNING]
> **VectraOS is a hobby OS, built so you can see everything your machine is doing. It is not hardened, and it never will be.** Traces, counters, `/proc`, the debuglog and the namespace are open to whoever owns the machine, by design. That openness is a feature, not a bug: the user owns the machine, and the system hides nothing from them. It also means a clever party with access to your machine or your swarm can find and take whatever is on it. The capabilities, KASLR, W^X, PAC and BTI below keep programs honest with each other; they are not a promise to stand up to a determined attacker. An encrypted volume keeps a disk that leaves your swarm unreadable; it does nothing for a machine that is running. Don't put secrets, credentials or anything sensitive on a VectraOS machine, and don't expose one to a network you don't trust.

## Jack in

**A kernel that sets up and steps aside.** The kernel creates address spaces, threads, capabilities and shared memory, then gets out of the way. Bulk data never passes through it. Drivers are ordinary user processes that receive their DMA memory as capabilities.

**Nodes for control, rings for bulk.** Every service is a node you can browse, script and reach over the network. When a path gets hot, the node hands you a lock-free shared-memory ring. There is one ring format for input, audio, frames, packets, blocks and tensors, and one wire format for everything structured.

**Your machines are one machine.** The namespace is exported over 9P2000, sealed by Noise IK between your own nodes, which also speak 9P2000.vx, its extensions for renames and typed attributes. A board's `/dev` is a directory on your PC; a Q8B's NPU will appear under `/dev/accel` beside your own GPU. Linux mounts an export with stock `v9fs`, and 9front with its own `mount`.

**Write the model once.** Models are lowered on the host to one artifact and run on the CPU, GPU or NPU of whichever node they land on. A camera ring feeds the accelerator, the accelerator feeds the renderer, and the CPU never touches the frames.

**Files that know things.** Taisce, the file system, carries typed attributes and answers live queries, as BeOS did. Window positions and folder layouts are attributes, not preference files. It keeps dated snapshots, sends a snapshot's changes to another node's volume, and encrypts a volume with AES-XTS, unlocked by a passphrase or by another machine of your swarm.

**A desktop both ways.** Every workspace is either tiled or spatial, and you can flip it at any time. Both arrangements persist, so switching is a projection, not a loss.

**One wait, one deadline, one intent.** A thread waits on one port for everything: doorbells, IRQs, timers, child exits, window events. Time is an absolute deadline with a leeway. Threads declare what they are for (`frame`, `interactive`, `realtime`), never a priority.

**Every promise is a budget.** Boot time, IPC latency, syscall count and line count are numbers with checks running against them. A budget is never loosened in the change that would fail it.

**Your namespace is your map.** No ambient authority. A process can name only what it was handed. Nothing phones home: the system sends nothing off your machine, or your own swarm, unless you tell it to. That keeps programs in their lanes; it is not a wall against someone determined to get in.

**Only our code on the device.** First-party Swift and C23, with C only where Swift can't reach. Heavy compilers stay on the developer's host and produce our formats; vendor firmware blobs are the only exception, each listed with its provenance.

## Where it comes from

This repository joins three earlier projects, and when two of them solved the same problem, one solution wins and the other goes ([docs/provenance.md](docs/provenance.md)):

| Source | What it gives VectraOS |
|---|---|
| [croi](../croi) | the kernel, the UEFI loader and the arch code (already Embedded Swift + C23) |
| [todhchai](../todhchai) | performance contracts, the Node protocol and typed IPC, the Taisce file system, the Radharc compositor and the SDK |
| [NeoVectra](../NeoVectra) | the "one mechanism per job" rule, the ring and doorbell data plane, the swarm design and the Q8B hardware notes |

## Status

VectraOS is installed on its first board, the Orange Pi 6 Plus (CIX Sky1), beside FreeBSD, and that board is being finished: every device on it driven. The full plan is [docs/roadmap.md](docs/roadmap.md); what runs where, and how sure we are of it, is [docs/hardware/](docs/hardware/).

### Done

| Milestone | Done | What it gave |
|---|---|---|
| V0–V5 | 2026-10-22 | The kernel on amd64, arm64 and rv64, cut to 91 syscalls; the userland; the bring-up link; Taisce on disk; the desktop. All in QEMU. |
| V6 | 2026-10-29 | The Orange Pi 6 Plus: all 12 cores, the native suite and the bring-up link, Taisce on its NVMe, the desktop on its display. |
| V7 | 2026-10-30 | The swarm: 9P exports to Linux and 9front, `cpu -h`, per-node keys, snapshots sent between nodes, volumes unlocked by another member. |
| V6g | 2026-11-29 | Installed on the board from a USB stick, with its own boot entry; apps installed on the volume; updates, with A/B slots and trial boots where the ESP has room for two; TLS 1.3. |

### Under way

**V6f, the Orange Pi 6 Plus feature complete.** Drivers are written from functional specs. Done so far:

- **GPU:** the Mali-G720 under its own firmware (mali(3)); our own SPIR-V compiler for Valhall; frames handed to the display with no copies.
- **Vulkan and OpenGL ES 2.0,** our own layers over the GPU core. vkmark scores 9283 against panvk's 2899 under Ubuntu; glmark2 scores 4879 against Panfrost's 3064 under AbyssBSD.
- **Video codec:** the Mali-V engine under its own firmware (vpu(3)), behind a native video class: H.264, HEVC and VP9 decode, H.264 and HEVC encode, with no copies on the host.
- **NPU:** the Zhouyi NPU (zhouyi(3)) behind `/dev/accel` (accel(3)): models compiled on the host by Arm China's Compass compiler run on the board; ResNet-50 names a picture in about 2.3 ms.
- **Audio:** a mixing audio service, and HD Audio playing through the board's codec.
- **Vulkan conformance:** the CTS's core groups run on the board as a report.
- **Logging, under way:** every record has a severity, the console shows only what matters by default (`croi.log=` for more), and test programs print a line each unless something fails: the board's boot went from 1730 console lines to 646. Next, the noise and the self-tests move into a debug build.
- **The rest so far:** I2C, the real-time clock, GPIO, resets, CPU frequency.

Next: the rest of the board's audio, its other DisplayPort outputs, and USB beyond keyboards, mice and sticks.

**Paused:** the Orange Pi RV2 (rv64). Its kernel runs on all 8 harts, and the native suite and the bring-up link pass there.

### What runs today

- **Kernel:** a capability microkernel after Zircon, on three architectures. KASLR, W^X, PAC and BTI; SMP and scheduling contexts; VMOs and the pager; channels, ports and futexes; user-space drivers' IRQs, MSIs and DMA, through VT-d, AMD-Vi, SMMUv3 or the RISC-V IOMMU. Its loader boots through UEFI and ACPI alone.
- **Checked by a model checker:** the one ring, in Swift and C, and DMA lifetimes, over every interleaving.
- **Userland:** the floor, libc and `dlopen`, typed IPC, the Node protocol with bulk rings, the launcher, rc. Tier 1 runs C, C++ and full Swift programs.
- **Storage:** Taisce at `/data` on virtio, NVMe or SD, with typed attributes, live queries, mapped files, snapshots and AES-XTS encryption; FAT32 and USB sticks.
- **The swarm:** 9P2000 to Linux and 9front, 9P2000.vx between nodes over Noise IK, `cpu -h`, and factotum holding every key.
- **Drivers,** each a user process: PCI, virtio, NVMe, SDHCI, Ethernet, xHCI and EHCI with keyboards, mice and sticks, I2C, GPIO, SCMI, RTCs, thermal and CPU frequency, the Mali-V video engine and the Zhouyi NPU.
- **Graphics, media and audio:** Mali natively, and Venus under QEMU; Vulkan and OpenGL ES 2.0 for ports; video decode and encode through the video class; models on the NPU through `/dev/accel`; virtio-snd and HD Audio.
- **The desktop:** Radharc composing on the GPU, tiled and spatial workspaces, Kit, Terminal, Tracker, Deskbar, Settings and the guide, in the Platinum Indigo and Neon Tab themes.
- **For developers:** `vx`, the one front door; the bring-up link and warm boot; hot reload with state kept; push to an installed board and run; crash records.
- **Budgets:** boot, size, desktop and GPU budgets reported on every run, and each arch's QEMU suite under 5 minutes.

### Next

After the Orange Pi 6 Plus: the rest of the Orange Pi RV2 (V6b), an AMD desktop (V6c), two devicetree boards (V6d, V6e), compute on the Radxa Dragon Q8B (V8), then games (V9).

Support for hardware not on the list needs a contribution from someone who has it, or donated test hardware (contact the BDFL, James Kane, first).

## Build it

```sh
swift build --product vx && .build/debug/vx ci   # everything vx ci checks
.build/debug/vx test arm64                       # one arch: build + QEMU tests
.build/debug/vx boot rv64                        # boot interactively (Ctrl-A x quits)
.build/debug/vx bench                            # boot budgets under KVM (advisory)
.build/debug/vx loc                              # size budgets
.build/debug/vx hardware                         # the hardware support list
```

You need Swift 6.4.0 through swiftly (pinned by `.swift-version`, with its bundled clang, lld and llvm-objcopy), CMake, Ninja, bash, and QEMU with edk2 from `/usr/share/edk2`. Nothing else.

## The blueprint

| Doc | Contents |
|---|---|
| [docs/vision.md](docs/vision.md) | What we are building, and what we take from the Scalable Edge Architecture paper |
| [docs/principles.md](docs/principles.md) | The twenty-nine rules every change follows |
| [docs/architecture.md](docs/architecture.md) | How the layers fit: kernel, the ring, the Node protocol, the swarm, Taisce, the desktop, compute |
| [docs/performance.md](docs/performance.md) | The budgets and how they are enforced |
| [docs/provenance.md](docs/provenance.md) | Which code comes from which repository, and why |
| [docs/decisions/](docs/decisions/) | The dated decision log |
| [docs/roadmap.md](docs/roadmap.md) | The milestones and their exit criteria |
| [docs/hardware/](docs/hardware/) | What runs where, at what support level (research to supported), and the evidence for each (D66) |
| [docs/boards/](docs/boards/) | One notebook per board and PC: its facts, sources and what to check on the machine |
| [docs/syscall-audit.md](docs/syscall-audit.md) | V1's audit: which calls stay, which go, and what replaces them |
| [docs/trace-format.md](docs/trace-format.md) | The trace format the budgets are read from |
| [docs/design/storyboard/](docs/design/storyboard/) | The desktop storyboard ([live canvas](https://claude.ai/artifact/BcQQLDod1qqmgwVzabeTPX)): the Platinum Indigo look, D24 |
| [docs/kernel/](docs/kernel/) | The kernel's rules, roadmap, design notes per subsystem, and its divergences from Zircon |

## License

VectraOS is BSD-3-Clause licensed: see [LICENSE](LICENSE).
