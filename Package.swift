// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-3-Clause

// Host build: vx and the libraries and tests that run on the developer's
// machine. The images (loader, kernel, user space) are CMake's
// (CMakeLists.txt, one tree per arch); vx drives both (D11, D13), and
// CMake runs vx's build steps (elf2efi, mkbootfs),
// building it here first.

import CompilerPluginSupport
import PackageDescription

let unchecked: [SwiftSetting] = [.unsafeFlags(["-enforce-exclusivity=unchecked"])]
let c23: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-std=gnu23"])]
// The flags device code is held to everywhere (cmake/CroiUser.cmake's).
let tier0: [SwiftSetting] = [
  .enableExperimentalFeature("Lifetimes"),
  .strictMemorySafety(),
  .unsafeFlags(["-Werror", "StrictMemorySafety"]),
]

// What C reaches V1's calls through: croi/syscall.h, and the kernel's ABI
// headers it includes by quoted names.
let abiHeaders = CSetting.unsafeFlags([
  "-I", "\(Context.packageDirectory)/user/include", "-iquote", "\(Context.packageDirectory)/kernel/include",
])

// A target list of its own: one literal of them all is too much for the
// type checker.
let ipc: [Target] = [
  // IPC (system/ipc, V2): the wire format (D6, docs/wire-format.md),
  // @IPCLibrary (the macro, and the runtime its generated code calls,
  // over Sys), and idlc (C headers, docs and API baselines from the same
  // protocol files). Echo is the test protocol and its server.
  .target(name: "IPCWire", path: "system/ipc/wire", swiftSettings: tier0),
  .testTarget(name: "IPCWireTests", dependencies: ["IPCWire"], path: "system/ipc/tests/wire",
              swiftSettings: tier0),
  .target(name: "IPCModel", dependencies: [
    "IPCWire", .product(name: "SwiftSyntax", package: "swift-syntax"),
    .product(name: "SwiftParser", package: "swift-syntax"),
  ], path: "system/ipc/model"),
  .macro(name: "IPCMacros", dependencies: [
    "IPCModel",
    .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
    .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
  ], path: "system/ipc/macros"),
  .testTarget(name: "IPCMacrosTests", dependencies: [
    "IPCMacros",
    .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
  ], path: "system/ipc/tests/macros"),
  .target(name: "IDL", dependencies: [
    "IPCModel", .product(name: "SwiftParser", package: "swift-syntax"),
  ], path: "system/ipc/idl"),
  .executableTarget(name: "idlc", dependencies: ["IDL"], path: "tools/idlc"),
  .target(name: "IPC", dependencies: ["IPCWire", "Sys", "Trace", "IPCMacros"], path: "system/ipc/runtime",
          swiftSettings: tier0),
  // td_wire.h: the wire format in C, over V1's calls (croi/syscall.h, whose
  // quoted includes find the kernel's ABI headers; -iquote keeps its
  // time.h from the host's <time.h>). Hosted, only the codec runs: the C
  // client's calls run natively.
  .target(name: "TDWire", path: "system/ipc/c",
          cSettings: [abiHeaders]),
  .target(name: "IDLCTests", dependencies: ["TDWire"], path: "system/ipc/tests/c", exclude: ["generated"],
          cSettings: [.headerSearchPath("generated"), abiHeaders]),
  .testTarget(name: "IDLTests", dependencies: ["IDL", "IDLCTests", "IPC", "Echo"], path: "system/ipc/tests/idl",
              swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
  .target(name: "Echo", dependencies: ["IPC"], path: "system/ipc/tests/echo",
          swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
  .testTarget(name: "IPCTests", dependencies: ["IPC", "Echo"], path: "system/ipc/tests/runtime",
              swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
  // Node (system/node, V2): the protocol every service serves, batched
  // (D18, D64), the tree helper that serves it, namespaces and /srv.
  .target(name: "Node", dependencies: ["IPC", "Ring"], path: "system/node/lib", swiftSettings: tier0),
  .testTarget(name: "NodeTests", dependencies: ["HostSystem", "Node", "IPC", "IDL"], path: "system/node/tests",
              exclude: ["native"], swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
  // crash-test(8)'s plan (services/fs/crash-test): files' bytes and a cut's verdict.
  .target(name: "CrashPlan", path: "services/fs/crash-test/lib", swiftSettings: tier0),
  .testTarget(name: "CrashPlanTests", dependencies: ["CrashPlan"], path: "services/fs/crash-test/tests"),
  // The power service's policy (services/power, D130): CPPC levels and thermal steps.
  .target(name: "PowerPolicy", path: "services/power/lib", swiftSettings: tier0),
  .testTarget(name: "PowerTests", dependencies: ["PowerPolicy"], path: "services/power/tests"),
  // The time service's RTC reading (services/time, D48): its registers as UTC.
  .target(name: "RTC", path: "services/time/lib", swiftSettings: tier0),
  .testTarget(name: "RTCTests", dependencies: ["RTC"], path: "services/time/tests"),
  // The fs protocol and its client side (services/fs/lib): FDIO's, and the
  // fs service's (services/fs/server, below).
  .target(name: "Fs", dependencies: ["Node", "IPC"], path: "services/fs/lib", swiftSettings: tier0),
  // FDIO (system/fdio, V2): POSIX descriptors over the namespace, tier 1's
  // files; hosted, over a namespace a test installs.
  .target(name: "FDIO", dependencies: ["Fs", "Node", "IPC"], path: "system/fdio",
          exclude: ["native", "tests", "README.md"], sources: ["lib", "hosted"], swiftSettings: tier0),
  .testTarget(name: "FDIOTests", dependencies: ["HostSystem", "FDIO", "Node", "IPC"], path: "system/fdio/tests", exclude: ["native"]),
  // rcport: our rc on Linux, which `vx rc-oracle` checks against 9front's (D70).
  .executableTarget(name: "rcport", dependencies: ["Rc", "HostSystem"], path: "tools/rc-oracle/port",
                    swiftSettings: [.swiftLanguageMode(.v5)]),
  // rc, the shell (shell/rc, V2: tier 1 natively): its grammar and
  // evaluation, over a system.
  .target(name: "Rc", path: "shell/rc/lib"),
  .testTarget(name: "RcTests", dependencies: ["Rc"], path: "shell/rc/tests"),
  // drive(1)'s scripts (shell/drive): a user's input, and what it cost.
  .target(name: "Drive", path: "shell/drive/lib", swiftSettings: tier0),
  .testTarget(name: "DriveTests", dependencies: ["Drive"], path: "shell/drive/tests"),
  // The shell's file commands (shell/commands, V2: tier 1 natively, with rc).
  .target(name: "Commands", dependencies: ["Fs", "Guide", "Node", "IPC"], path: "shell/commands/lib"),
  .testTarget(name: "CommandsTests", dependencies: ["HostSystem", "Commands", "Node", "IPC"], path: "shell/commands/tests"),
  // Directives (D86): the one record format, one directive a line: the
  // launcher's manifests, drivers' and the manual's page headers.
  .target(name: "Directives", path: "system/directives/lib", swiftSettings: tier0),
  .testTarget(name: "DirectivesTests", dependencies: ["Directives"], path: "system/directives/tests"),
  // The shared test report (D209): every native test program compiles Report.swift in beside its
  // wrapper (user/test/native/Check.swift); the host drives it with a sink of its own.
  .target(name: "TestReporting", path: "user/test/report", exclude: ["tests"], swiftSettings: tier0),
  .testTarget(name: "TestReportTests", dependencies: ["TestReporting"], path: "user/test/report/tests"),
  // guide (D86): the manual's page format, its parser and its renderer for
  // a terminal; the one reader of pages.
  .target(name: "Guide", dependencies: ["Directives"], path: "system/guide/lib", swiftSettings: tier0),
  .testTarget(name: "GuideTests", dependencies: ["Guide"], path: "system/guide/tests"),
  // The launcher (system/launch, V2): manifests, a job and a process per
  // service, each process's namespace as its Startup (D65), restarts.
  .target(name: "Launch", dependencies: ["Directives", "Node", "IPC"], path: "system/launch/lib", swiftSettings: tier0),
  .testTarget(name: "LaunchTests", dependencies: ["Launch", "Node", "IPC"], path: "system/launch/tests",
              exclude: ["native"], swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
  // ACPI (drivers/bus/acpi, V2 item 7a, D74): its tables and our AML
  // interpreter, todhchai's; tier 0. Its tests run over a corpus of
  // firmware tables out of the tree (vx acpi).
  .target(name: "TDACPI", path: "drivers/bus/acpi/lib", swiftSettings: tier0),
  .testTarget(name: "ACPITests", dependencies: ["HostSystem", "TDACPI"], path: "drivers/bus/acpi/tests", exclude: ["native"]),
  // Cryptography, ours (D89): tier 0, optimized even in debug builds (every
  // Taisce block is hashed). 9front's libsec is the tests' oracle, host only.
  // TDCryptoAccel: AES in the CPU's instructions (D153).
  .target(name: "TDCryptoAccel", path: "crypto/accel", cSettings: [.unsafeFlags(["-O2"])]),
  .target(name: "TDCrypto", dependencies: ["TDCryptoAccel"], path: "crypto/lib",
          swiftSettings: tier0 + [.unsafeFlags(["-O"])]),
  .target(name: "LibsecOracle", path: "crypto/oracles/9front", exclude: ["LICENSE", "NOTICE", "aes_gcm.c","jacobian.mp", "secp256r1.mp"],
          cSettings: [.headerSearchPath("."), .unsafeFlags(["-std=gnu99", "-fms-extensions", "-w"])]),
  .testTarget(name: "CryptoTests", dependencies: ["TDCrypto", "LibsecOracle"], path: "crypto/tests"),
  // The TLS 1.3 client (D190): a library a protocol service links, tier 0.
  // Its tests run RFC 8448's trace and a handshake with `openssl s_server`.
  .target(name: "TLS", dependencies: ["TDCrypto", "Node", "IPC"], path: "system/tls/lib", swiftSettings: tier0),
  .testTarget(name: "TLSTests", dependencies: ["TLS", "TDCrypto", "HostSystem"], path: "system/tls/tests",
              exclude: ["native", "pki", "boot-tls.sh"]),
  // Unicode (text/unicode, todhchai's): normalization, case folding and
  // segmentation over tables ucdgen writes from data/unicode; tier 0.
  // Taisce's attribute names and caseless keys are its first users.
  .target(name: "TDUnicode", path: "text/unicode/lib", swiftSettings: tier0),
  .target(name: "UCDGen", path: "text/unicode/gen"),
  .executableTarget(name: "ucdgen", dependencies: ["UCDGen"], path: "tools/ucdgen"),
  .testTarget(name: "UnicodeTests", dependencies: ["TDUnicode", "UCDGen"], path: "text/unicode/tests"),
  // Taisce (fs/taisce, D8), todhchai's: the one file system's engine,
  // tier 0. TaisceHost is its devices on the host (an image file), for
  // its tests; its FUSE mount isn't lifted.
  .target(name: "Taisce", dependencies: ["TDUnicode", "TDCrypto"], path: "fs/taisce/lib", swiftSettings: tier0),
  .target(name: "TaisceHost", dependencies: ["HostSystem", "Taisce"], path: "fs/taisce/host"),
  .testTarget(name: "TaisceTests", dependencies: ["Taisce", "TaisceHost", "TDCrypto"], path: "fs/taisce/tests/core"),
  // FAT32 (fs/fat32, D132, D186): the ESP's and the sticks' file system, read and
  // written, tier 0; Fat32Host is its device on the host (an image file).
  .target(name: "Fat32", path: "fs/fat32/lib", swiftSettings: tier0),
  .target(name: "Fat32Host", dependencies: ["HostSystem", "Fat32"], path: "fs/fat32/host"),
  .testTarget(name: "Fat32Tests", dependencies: ["Fat32", "Fat32Host"], path: "fs/fat32/tests",
              exclude: ["fixtures"]),
  // The fatfs service's volume (services/fatfs, fatfs(4)): Fat32 on a disk's partition, served as Node.
  .target(name: "FatFsServer", dependencies: ["Fat32", "IPC", "Node", "Sys"], path: "services/fatfs/server",
          swiftSettings: tier0),
  .testTarget(name: "FatFsTests", dependencies: ["FatFsServer", "Fat32", "Sd", "Node", "IPC", "Sys"],
              path: "services/fatfs/tests/host"),
  // The fs service's volume (services/fs/server, fs(4)): Taisce on a
  // disk's partition over Node, served as the fs protocol's Directory and
  // File.
  .target(name: "FsServer", dependencies: ["Fs", "IPC", "Node", "Sys", "Taisce"], path: "services/fs/server",
          swiftSettings: tier0),
  .testTarget(name: "FsTests",
              dependencies: ["FDIO", "Fs", "FsServer", "IPC", "Node", "Sd", "Sys", "Taisce", "TDCrypto"],
              path: "services/fs/tests"),
  // Settings (system/settings, D113): typed attributes on /data/Settings
  // over Fs, D111's recorded grants in Grants, and Recent; tier 0.
  .target(name: "Settings", dependencies: ["Fs", "IPC", "Node", "Sys"], path: "system/settings/lib",
          swiftSettings: tier0),
  .testTarget(name: "SettingsTests",
              dependencies: ["Settings", "Fs", "FsServer", "IPC", "Node", "Rc", "Sd", "Sys", "Taisce"],
              path: "system/settings/tests"),
  // PCI over ECAM (drivers/bus/pci, V2 item 7b, D74): configuration space,
  // enumeration, BARs and capabilities, todhchai's; ECAM's registers
  // through the runtime's accessors (CroiMMIO, croi/mmio.h).
  .systemLibrary(name: "CroiMMIO", path: "user/include"),
  .target(name: "PCI", dependencies: ["CroiMMIO"], path: "drivers/bus/pci/lib", swiftSettings: tier0),
  .testTarget(name: "PCITests", dependencies: ["PCI", "TDACPI"], path: "drivers/bus/pci/tests", exclude: ["native"]),
  // devmgr and the driver host (V2 item 7c, D74): todhchai's, its BTIs on
  // the machine's IOMMUs and its registers through CroiMMIO.
  .target(name: "DriverHost", dependencies: ["CroiMMIO", "Sys"], path: "drivers/host", exclude: ["tests"],
          swiftSettings: tier0),
  .testTarget(name: "DriverHostTests", dependencies: ["DriverHost", "Sys"], path: "drivers/host/tests"),
  // The devicetree as a bus (drivers/bus/dt, D154): devmgr's devices on a
  // machine the loader made the tables for.
  .target(name: "DeviceTreeBus", dependencies: ["Fdt"], path: "drivers/bus/dt/lib", swiftSettings: tier0),
  .testTarget(name: "DeviceTreeTests", dependencies: ["DeviceTreeBus", "Dtc", "Fdt"], path: "drivers/bus/dt/tests",
              exclude: ["native"]),
  .target(name: "DevMgr", dependencies: ["CroiMMIO", "DeviceTreeBus", "Directives", "DriverHost", "PCI", "Sys", "TDACPI"], path: "drivers/devmgr/lib",
          swiftSettings: tier0),
  .testTarget(name: "DevMgrTests", dependencies: ["DevMgr", "DeviceTreeBus", "PCI", "Launch", "TDACPI"], path: "drivers/devmgr/tests"),
  // virtio over PCI (V2 item 7d, D74): the modern transport and split
  // queues, todhchai's; virtio-blk's request format, which its tests'
  // model drives the rings through (the block class comes in V3).
  .target(name: "Virtio", dependencies: ["CroiMMIO", "DriverHost", "Sys"], path: "drivers/virtio/lib",
          swiftSettings: tier0),
  .target(name: "VirtioBlk", dependencies: ["Virtio", "DriverHost", "Node", "Sd", "Sys"],
          path: "drivers/block/virtio-blk/lib", swiftSettings: tier0),
  .testTarget(name: "VirtioTests", dependencies: ["Virtio", "VirtioBlk", "Node", "Sd"], path: "drivers/virtio/tests"),
  // The input class (V2 item 7d, D83): the usages keyboards push to kbdfs, the
  // records pointers write to the mouse service.
  .target(name: "InputDevice", path: "drivers/input/lib", swiftSettings: tier0),
  // The display class (D120) and virtio-gpu's requests.
  .target(name: "DisplayDevice", dependencies: ["IPC", "Node"], path: "drivers/display/lib", swiftSettings: tier0),
  .testTarget(name: "DisplayDeviceTests", dependencies: ["DisplayDevice"], path: "drivers/display/tests/lib"),
  .target(name: "VirtioGPU", dependencies: ["Virtio"], path: "drivers/display/virtio-gpu/lib",
          exclude: [], swiftSettings: tier0),
  .testTarget(name: "GPUTests", dependencies: ["VirtioGPU", "Virtio"], path: "drivers/display/virtio-gpu/tests"),
  // A Linlon-D6 display engine's registers and buffers (bin/linlon compiles them in).
  .target(name: "Linlon", path: "drivers/display/linlon/lib", swiftSettings: tier0),
  .testTarget(name: "LinlonTests", dependencies: ["Linlon"], path: "drivers/display/linlon/tests"),
  // The Sky1's DisplayPort transmitter: its registers and AUX (bin/dptx compiles them in).
  .target(name: "DPTX", path: "drivers/display/dptx/lib", swiftSettings: tier0),
  .testTarget(name: "DPTXTests", dependencies: ["DPTX", "DisplayDevice"], path: "drivers/display/dptx/tests"),
  .testTarget(name: "InputTests", dependencies: ["InputDevice"], path: "drivers/input/tests"),
  // The audio class (D179, D180): a device as audio(3)'s directory over its
  // cyclic buffers, and virtio-snd's messages and engine (bin/virtio-snd).
  .target(name: "AudioDevice", dependencies: ["IPC", "Node", "Sys"], path: "drivers/audio/lib", swiftSettings: tier0),
  .target(name: "VirtioSnd", dependencies: ["AudioDevice", "DriverHost", "Node", "Sys", "Virtio"],
          path: "drivers/audio/virtio-snd/lib", swiftSettings: tier0),
  .testTarget(name: "AudioTests", dependencies: ["AudioDevice", "VirtioSnd", "IPC", "Node", "Sys"],
              path: "drivers/audio/tests"),
  // HD Audio (drivers/audio/hda, D179): its registers, verbs, codec graph,
  // controller and engine (bin/hda compiles them in).
  .target(name: "HDA", dependencies: ["AudioDevice", "CroiMMIO", "DriverHost", "Node", "Sys"],
          path: "drivers/audio/hda/lib", swiftSettings: tier0),
  .testTarget(name: "HDATests", dependencies: ["HDA", "AudioDevice", "DriverHost", "Sys"], path: "drivers/audio/hda/tests"),
  // The audio service's graph (services/audio/lib, D179).
  .target(name: "AudioMix", dependencies: ["Sys"], path: "services/audio/lib", swiftSettings: tier0),
  .testTarget(name: "AudioServiceTests", dependencies: ["AudioMix", "Sys"], path: "services/audio/tests",
              exclude: ["native"]),
  // USB's descriptors, xHCI's endpoint rules and a DWC3's setup (bin/xhci
  // compiles them in).
  .target(name: "USB", path: "drivers/usb/lib", swiftSettings: tier0),
  .testTarget(name: "USBTests", dependencies: ["USB"], path: "drivers/usb/tests", exclude: ["native"]),
  // SCMI's messages (bin/scmi compiles them in) and a Mali GPU's probe (bin/mali).
  .target(name: "SCMI", path: "drivers/power/scmi/lib", swiftSettings: tier0),
  .testTarget(name: "SCMITests", dependencies: ["SCMI"], path: "drivers/power/scmi/tests"),
  // The K1's clock and reset units (bin/k1-syscon compiles them in).
  .target(name: "K1Syscon", path: "drivers/clock/k1-syscon/lib", swiftSettings: tier0),
  .testTarget(name: "K1SysconTests", dependencies: ["K1Syscon", "DeviceTreeBus", "Dtc", "Fdt"],
              path: "drivers/clock/k1-syscon/tests"),
  // The Sky1's reset controllers (bin/sky1-reset compiles them in).
  .target(name: "Sky1Reset", path: "drivers/clock/sky1-reset/lib", swiftSettings: tier0),
  .testTarget(name: "Sky1ResetTests", dependencies: ["Sky1Reset", "DriverHost"], path: "drivers/clock/sky1-reset/tests"),
  // The Sky1's audio clock and reset unit (bin/sky1-audss compiles it in).
  .target(name: "Sky1Audss", path: "drivers/clock/sky1-audss/lib", swiftSettings: tier0),
  .testTarget(name: "Sky1AudssTests", dependencies: ["Sky1Audss"], path: "drivers/clock/sky1-audss/tests"),
  .target(name: "K1Pinctrl", path: "drivers/pinctrl/k1-pinctrl/lib", swiftSettings: tier0),
  .testTarget(name: "K1PinctrlTests", dependencies: ["K1Pinctrl", "DriverHost", "DeviceTreeBus", "Dtc", "Fdt"],
              path: "drivers/pinctrl/k1-pinctrl/tests"),
  .target(name: "K1Gpio", path: "drivers/gpio/k1-gpio/lib", swiftSettings: tier0),
  .testTarget(name: "K1GpioTests", dependencies: ["K1Gpio", "DriverHost"], path: "drivers/gpio/k1-gpio/tests"),
  .target(name: "CdnsGpio", path: "drivers/gpio/cdns-gpio/lib", swiftSettings: tier0),
  .testTarget(name: "CdnsGpioTests", dependencies: ["CdnsGpio", "DriverHost"], path: "drivers/gpio/cdns-gpio/tests"),
  .target(name: "K1Pcie", path: "drivers/bus/k1-pcie/lib", swiftSettings: tier0),
  .testTarget(name: "K1PcieTests", dependencies: ["K1Pcie", "DriverHost", "DeviceTreeBus", "Dtc", "Fdt"],
              path: "drivers/bus/k1-pcie/tests"),
  .target(name: "K1PciePhy", path: "drivers/phy/k1-pcie-phy/lib", swiftSettings: tier0),
  .testTarget(name: "K1PciePhyTests", dependencies: ["K1PciePhy"], path: "drivers/phy/k1-pcie-phy/tests"),
  .target(name: "K1Usb2Phy", path: "drivers/phy/k1-usb2-phy/lib", swiftSettings: tier0),
  .target(name: "K1I2C", path: "drivers/i2c/k1-i2c/lib", swiftSettings: tier0),
  .testTarget(name: "K1I2CTests", dependencies: ["K1I2C"], path: "drivers/i2c/k1-i2c/tests"),
  .target(name: "CdnsI2C", path: "drivers/i2c/cdns-i2c/lib", swiftSettings: tier0),
  .testTarget(name: "CdnsI2CTests", dependencies: ["CdnsI2C"], path: "drivers/i2c/cdns-i2c/tests"),
  // The Sky1's SPI controllers (drivers/spi/cdns-spi, D212).
  .target(name: "CdnsSPI", path: "drivers/spi/cdns-spi/lib", swiftSettings: tier0),
  .testTarget(name: "CdnsSPITests", dependencies: ["CdnsSPI"], path: "drivers/spi/cdns-spi/tests"),
  .target(name: "P1", path: "drivers/power/p1/lib", swiftSettings: tier0),
  .testTarget(name: "P1Tests", dependencies: ["P1"], path: "drivers/power/p1/tests"),
  .target(name: "RX8900", path: "drivers/rtc/rx8900/lib", swiftSettings: tier0),
  .testTarget(name: "RX8900Tests", dependencies: ["RX8900"], path: "drivers/rtc/rx8900/tests", exclude: ["mutants"]),
  .target(name: "RTS5453", path: "drivers/typec/rts5453/lib", swiftSettings: tier0),
  .testTarget(name: "RTS5453Tests", dependencies: ["RTS5453", "CdnsGpio", "DriverHost"],
              path: "drivers/typec/rts5453/tests"),
  .target(name: "K1Tsensor", path: "drivers/thermal/k1-tsensor/lib", swiftSettings: tier0),
  .testTarget(name: "K1TsensorTests", dependencies: ["K1Tsensor"], path: "drivers/thermal/k1-tsensor/tests"),
  .testTarget(name: "K1Usb2PhyTests", dependencies: ["K1Usb2Phy"], path: "drivers/phy/k1-usb2-phy/tests"),
  .target(name: "FixedRegulator", path: "drivers/power/regulator-fixed/lib", swiftSettings: tier0),
  .testTarget(name: "FixedRegulatorTests", dependencies: ["FixedRegulator", "DeviceTreeBus", "Dtc", "Fdt"],
              path: "drivers/power/regulator-fixed/tests"),
  .target(name: "Mali", path: "drivers/gpu/mali/lib", swiftSettings: tier0),
  // The Sky1's video engine (drivers/video/vpu, D207): its registers, bring-up, per-session MMU, firmware image,
  // queues and boot handshake (bin/vpu compiles them in).
  // The Sky1's NPU (drivers/accel/zhouyi): its registers, bring-up, command pool and TCBs (bin/zhouyi compiles them in).
  .target(name: "Zhouyi", dependencies: ["IPCWire"], path: "drivers/accel/zhouyi/lib", swiftSettings: tier0),
  .testTarget(name: "ZhouyiTests", dependencies: ["Zhouyi"], path: "drivers/accel/zhouyi/tests"),
  // The accelerator class (D208): a device as sessions in clonable directories, each with its ctl, a model port and a
  // job port of a ring pair and a pool of tensor buffers, over a backend (the NPU's, or the tests' software one).
  // bin/zhouyi compiles it in.
  .target(name: "AccelClass", dependencies: ["IPC", "Node", "Ring", "Sys"], path: "drivers/accel/lib", swiftSettings: tier0),
  .testTarget(name: "AccelTests", dependencies: ["HostSystem", "AccelClass", "Node", "IPC", "Sys"], path: "drivers/accel/tests", exclude: ["native"]),
  .target(name: "VPU", path: "drivers/video/vpu/lib", swiftSettings: tier0),
  .testTarget(name: "VPUTests", dependencies: ["VPU"], path: "drivers/video/vpu/tests"),
  // The video class (D207): a device as sessions in clonable directories, each with its ctl and a ring pair and
  // a pool of VMOs for each port, over a codec behind it (the software test codec, or the engine's firmware).
  // bin/vpu and bin/video-soft compile it in.
  .target(name: "VideoClass", dependencies: ["IPC", "Node", "Ring", "Sys"], path: "drivers/video/lib", swiftSettings: tier0),
  // Writers of H.264 and HEVC streams of PCM blocks, for testing decoders with known pixels, and what judges a stream (the engine's check on the
  // board compiles it in).
  .target(name: "VideoStreams", path: "drivers/video", sources: ["h264", "hevc", "stream", "vp9"], swiftSettings: tier0),
  .testTarget(name: "VideoTests", dependencies: ["HostSystem", "VideoClass", "VideoStreams", "Node", "IPC", "Sys"], path: "drivers/video/tests"),
  // The page-table formats the loader and kernel build with (their CMake builds it too) and the GPU's.
  .target(name: "PageTables", path: "lib/pagetables/PageTables"),
  // The `csf` capset's server (D173 section 7), over a backend; the driver host compiles Service.swift with its
  // Main.swift, and ServiceIPC.swift (the protocol's side, which needs the IPC macro's module) only there.
  .target(name: "MaliService", dependencies: ["Mali"], path: "drivers/gpu/mali", sources: ["Service.swift"],
          swiftSettings: tier0),
  .testTarget(name: "MaliTests", dependencies: ["Mali", "MaliService", "PageTables"], path: "drivers/gpu/mali/tests",
              exclude: ["Model"]),
  // The CSF request/acknowledge protocol on the model checker (D173, D166).
  .testTarget(name: "MaliCheckTests", dependencies: ["Mali", "ModelCheck"], path: "drivers/gpu/mali/tests/Model",
              swiftSettings: unchecked),
  // The user side of the Mali GPU (D174): the command-stream builder, the compute descriptors and the dispatch recipe.
  .target(name: "MaliCore", path: "graphics/mali/lib", swiftSettings: tier0),
  .testTarget(name: "MaliCoreTests", dependencies: ["MaliCore", "Mali", "ValhallISA"], path: "graphics/mali/tests"),
  // The block class (D82, D106): a disk as Plan 9's sd(3) directory.
  .target(name: "Sd", dependencies: ["Node", "IPC", "Sys"], path: "drivers/block/lib", swiftSettings: tier0),
  .testTarget(name: "BlockTests", dependencies: ["Sd", "FsServer", "Taisce", "Node", "IPC", "Sys"],
              path: "drivers/block/tests"),
  // The installer's plan (install(8), D192): what it asks and does to a disk's table, decided from the table alone.
  .target(name: "InstallPlan", dependencies: ["Sd", "Node"], path: "system/install/lib", swiftSettings: tier0),
  .testTarget(name: "InstallPlanTests", dependencies: ["InstallPlan", "Sd", "Node"], path: "system/install/tests",
              exclude: ["native"]),
  // The update's plan (update(8), D202): which of the ESP's files are written beside the old and which in place.
  .target(name: "UpdatePlan", path: "system/update/lib", swiftSettings: tier0),
  .testTarget(name: "UpdatePlanTests", dependencies: ["UpdatePlan"], path: "system/update/tests"),
  // An SD host controller's registers, commands, CSD and ADMA2 table
  // (bin/sdhci's lib; its controller code is the driver's alone).
  .target(name: "SdHostController", path: "drivers/block/sdhci/lib", exclude: ["Host.swift"], swiftSettings: tier0),
  .testTarget(name: "SdhciTests", dependencies: ["SdHostController"], path: "drivers/block/sdhci/tests",
              exclude: ["native"]),
  // The net class (D82): a NIC as Plan 9's ether(3) directory.
  .target(name: "NetClass", dependencies: ["Node", "IPC", "Sys"], path: "drivers/net/lib", swiftSettings: tier0),
  .testTarget(name: "NetClassTests", dependencies: ["HostSystem", "NetClass", "Node", "IPC", "Sys"], path: "drivers/net/tests"),
  // The K1 EMAC's registers, descriptors, PHY and node (bin/k1-emac's lib; its
  // MAC and rings are the device's).
  .target(name: "K1Emac", dependencies: ["DriverHost"], path: "drivers/net/k1-emac/lib", exclude: ["Mac.swift", "Rings.swift"], swiftSettings: tier0),
  .testTarget(name: "K1EmacTests", dependencies: ["K1Emac", "DriverHost", "DeviceTreeBus", "Dtc", "Fdt"],
              path: "drivers/net/k1-emac/tests"),
  // The network stack (D79): one interface's protocols, no I/O of its own.
  .target(name: "Net", dependencies: ["TDCrypto"], path: "services/net/lib", swiftSettings: tier0),
  .testTarget(name: "NetTests", dependencies: ["Net"], path: "services/net/tests"),
  // /net's protocols over it, as Plan 9's ip(3) (D79).
  .target(name: "IP", dependencies: ["Net", "Node", "IPC", "Sys"], path: "services/net/ip", exclude: ["tests"],
          swiftSettings: tier0),
  .testTarget(name: "IPTests", dependencies: ["HostSystem", "IP", "Net", "Node", "IPC", "Sys"], path: "services/net/ip/tests"),
  // Names (D79): the network database, cs and dns, as Plan 9's ndb(8).
  // ndb(6)'s format, the system's one rules syntax (D109), which ndb and
  // the themes read.
  .target(name: "NdbFile", path: "system/ndb/lib", swiftSettings: tier0),
  .testTarget(name: "NdbFileTests", dependencies: ["NdbFile"], path: "system/ndb/tests"),
  .target(name: "Ndb", dependencies: ["NdbFile", "Net", "Node", "IPC", "Sys"], path: "services/ndb/lib",
          swiftSettings: tier0),
  .testTarget(name: "NdbTests", dependencies: ["HostSystem", "Ndb", "IP", "Net", "Node", "IPC", "Sys"], path: "services/ndb/tests"),
  // 9gate (D77, D78): 9P2000's codec, and Noise IK, its transport. 9front's
  // fcall(2) is the codec's oracle, host only, as libsec is crypto's (D89).
  .target(name: "NineP", path: "services/9gate/p9", swiftSettings: tier0),
  .target(name: "Noise", dependencies: ["TDCrypto"], path: "services/9gate/noise", swiftSettings: tier0),
  .target(name: "FcallOracle", path: "services/9gate/oracles/9front", exclude: ["LICENSE", "NOTICE"],
          cSettings: [.headerSearchPath("."), .unsafeFlags(["-std=gnu99", "-fms-extensions", "-w"])]),
  // 9gate's export and import over them (services/9gate/lib).
  .target(name: "Gate", dependencies: ["Fs", "NineP", "Noise", "Factotum", "Net", "Node", "IPC", "IPCWire", "Sys"],
          path: "services/9gate/lib",
          swiftSettings: tier0),
  // The swarm service (D152): the swarm file, a node's roles, pushes.
  .target(name: "Swarm", dependencies: ["Factotum", "Gate", "NdbFile", "NineP", "Noise", "Node", "IPC", "Sys"],
          path: "services/swarm/lib", swiftSettings: tier0),
  .testTarget(name: "GateTests", dependencies: ["Gate", "NineP", "Noise", "FcallOracle", "IP", "Net", "Node", "IPC",
                                               "Fs", "FsServer", "Ndb", "Sd", "Settings", "Swarm", "Taisce",
                                               "Sys"],
              path: "services/9gate/tests"),
  // factotum (D75): todhchai's keyring, under Plan 9's name; its AuthIPC
  // sessions, and proto=noise-ik for 9gate (D77).
  .target(name: "Factotum", dependencies: ["TDCrypto", "Noise", "Node", "IPC", "Sys", "Directives"],
          path: "services/factotum/lib", swiftSettings: tier0),
  .testTarget(name: "FactotumTests", dependencies: ["Factotum", "Noise", "Node", "IPC", "Sys"],
              path: "services/factotum/tests"),
  // cpu (D77): the session's wire, which the node's server and vx cpu share,
  // and vx cpu's side, the terminal: its tree in 9P2000, host only.
  .target(name: "CpuProtocol", path: "services/cpu/protocol", swiftSettings: tier0),
  .target(name: "CpuTerminal", dependencies: ["CpuProtocol", "HostSystem", "NineP", "Noise"], path: "tools/cpu/lib"),
  // The node's cpu server (services/cpu), tested against vx cpu's terminal.
  .target(name: "CpuServer", dependencies: ["CpuProtocol", "Gate", "IPC", "Net", "NineP", "Node", "Sys"],
          path: "services/cpu/lib", swiftSettings: tier0),
  .testTarget(name: "CpuTests", dependencies: ["CpuProtocol", "CpuServer", "CpuTerminal", "Gate", "IPC", "Ndb", "Node", "Noise",
                                              "Sys", "HostSystem"],
              path: "services/cpu/tests"),
  // kbdfs (D83): the keyboard and the console, after 9front's.
  .target(name: "Kbdfs", dependencies: ["TDUnicode"], path: "services/kbdfs/lib", swiftSettings: tier0),
  .testTarget(name: "KbdfsTests", dependencies: ["Kbdfs"], path: "services/kbdfs/tests"),
  // The mouse service (D83): the pointer, after 9front's devmouse.
  .target(name: "Mouse", path: "services/mouse/lib", swiftSettings: tier0),
  .testTarget(name: "MouseTests", dependencies: ["Mouse"], path: "services/mouse/tests"),
  // /proc (V3, D79): a directory a process, notes posted through it (D87).
  .target(name: "Proc", dependencies: ["Node", "IPC"], path: "services/proc/lib", swiftSettings: tier0),
  .testTarget(name: "ProcTests", dependencies: ["HostSystem", "Proc", "Node", "IPC"], path: "services/proc/tests"),
  // Crash records (D191): the kernel panic record's format, shared by the
  // kernel and crashd, and crashd's files and policy.
  .target(name: "CrashLog", path: "lib/crashlog/CrashLog", swiftSettings: tier0),
  .testTarget(name: "CrashLogTests", dependencies: ["CrashLog"], path: "lib/crashlog/tests"),
  // The panic quiesce list (D196): devmgr's registered writes, replayed by the
  // kernel's panic before a warm boot.
  .target(name: "Quiesce", path: "lib/quiesce/Quiesce", swiftSettings: tier0),
  .testTarget(name: "QuiesceTests", dependencies: ["Quiesce"], path: "lib/quiesce/tests"),
  .target(name: "CrashD", dependencies: ["CrashLog"], path: "services/crashd/lib", swiftSettings: tier0),
  .testTarget(name: "CrashDTests", dependencies: ["CrashD", "CrashLog", "Notices"], path: "services/crashd/tests"),
  // The console (V2 item 8): its text grid and renderer, and fontgen,
  // which writes its font from data/fonts/spleen (third-party data, D4's
  // data not code).
  .target(name: "FontGen", path: "text/fonts/gen"),
  .executableTarget(name: "fontgen", dependencies: ["FontGen"], path: "tools/fontgen"),
  .target(name: "Console", dependencies: ["TDUnicode"], path: "services/console/lib", swiftSettings: tier0),
  .testTarget(name: "ConsoleTests", dependencies: ["Console", "FontGen"], path: "services/console/tests"),
  // The plumber (V2 item 8, D85): plumber(4)'s files, todhchai's rules.
  .target(name: "Plumber", dependencies: ["Directives"], path: "services/plumber/lib", swiftSettings: tier0),
  .testTarget(name: "PlumberTests", dependencies: ["Plumber"], path: "services/plumber/tests"),
]

// The text stack (text/, todhchai's, D107): fonts, shaping, rasterizing,
// distance fields, the atlas and paragraphs; all tier 0. FreeType and
// HarfBuzz are the tests' oracles, the host's through pkg-config, never
// on the device (D4).
let text: [Target] = [
  .target(name: "OpenType", path: "text/opentype/lib", swiftSettings: tier0),
  .systemLibrary(name: "CFreeType", path: "text/opentype/tests/freetype", pkgConfig: "freetype2"),
  .testTarget(name: "OpenTypeTests", dependencies: ["OpenType", "CFreeType"], path: "text/opentype/tests",
              exclude: ["freetype"]),
  .target(name: "Shape", dependencies: ["OpenType", "TDUnicode"], path: "text/shape/lib", swiftSettings: tier0),
  .systemLibrary(name: "CHarfBuzz", path: "text/shape/tests/harfbuzz", pkgConfig: "harfbuzz"),
  .testTarget(name: "ShapeTests", dependencies: ["Shape", "OpenType", "CHarfBuzz"], path: "text/shape/tests",
              exclude: ["harfbuzz"]),
  .target(name: "Raster", dependencies: ["OpenType"], path: "text/raster/lib", swiftSettings: tier0),
  .testTarget(name: "RasterTests", dependencies: ["Raster", "OpenType", "CFreeType"], path: "text/raster/tests"),
  .target(name: "MSDF", dependencies: ["OpenType"], path: "text/msdf/lib", swiftSettings: tier0),
  .testTarget(name: "MSDFTests", dependencies: ["MSDF", "OpenType"], path: "text/msdf/tests",
              swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  .target(name: "GlyphAtlas", dependencies: ["MSDF", "Raster", "OpenType"], path: "text/atlas/lib", swiftSettings: tier0),
  .testTarget(name: "AtlasTests", dependencies: ["GlyphAtlas", "MSDF", "Raster", "OpenType"], path: "text/atlas/tests"),
  .target(name: "TextLayout",
          dependencies: ["GlyphAtlas", "MSDF", "Shape", "OpenType", "TDUnicode", "Light", "PixelKernels"],
          path: "text/layout/lib", swiftSettings: tier0),
  .testTarget(name: "TextLayoutTests", dependencies: ["TextLayout", "GlyphAtlas", "OpenType", "TDUnicode"],
              path: "text/layout/tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // Light (ui/light, D110): blending in linear light, through tables
  // lightgen writes from the sRGB formula (LightGen, host only); tier 0.
  .target(name: "Light", path: "ui/light/lib", swiftSettings: tier0),
  .target(name: "LightGen", path: "ui/light/gen"),
  .executableTarget(name: "lightgen", dependencies: ["LightGen"], path: "tools/lightgen"),
  .testTarget(name: "LightTests", dependencies: ["Light", "LightGen"], path: "ui/light/tests"),
  // PixelKernels (ui/kernels, D129): the UI libraries' pixel work on
  // spans, against its scalar reference; tier 0, its suite on the target.
  .target(name: "PixelKernels", dependencies: ["Light"], path: "ui/kernels/lib", swiftSettings: tier0),
  // Themes (ui/theme, D91, D108, D109): theme files in ndb's format, the
  // resolver's layers and theme check; tier 0. The shipped themes are
  // files in ui/theme/themes.
  .target(name: "Themes", dependencies: ["NdbFile"], path: "ui/theme/lib", swiftSettings: tier0),
  .testTarget(name: "ThemesTests", dependencies: ["Themes", "NdbFile"], path: "ui/theme/tests",
              exclude: ["neon-tab.styles", "neon-tab-high-contrast.styles"]),
  // Radharc (todhchai's, D107): its scene (windows, focus, decorations drawn
  // from the theme, CPU composition), its protocol, windows' input rings,
  // its devices' decoders and the trusted prompt; tier 0, tested hosted.
  .target(name: "Radharc", dependencies: ["Themes", "Light", "PixelKernels", "Kbdfs", "NdbFile", "TDUnicode", "IPC", "Node", "Ring", "UICore", "TextLayout"],
          path: "services/radharc/lib",
          swiftSettings: tier0),
  .testTarget(name: "RadharcTests", dependencies: ["Radharc", "Themes", "Light", "Kbdfs", "TDUnicode", "UICore", "TextLayout", "GlyphAtlas", "OpenType"],
              path: "services/radharc/tests",
              exclude: ["native", "lock", "gpu", "cpu"]),
  // The UI kit's tier 0 core (ui/core, todhchai's, D107): the display list,
  // the CPU renderer and the widgets, drawn in a resolved theme. Its icons
  // come from todhchai's storyboard by iconsgen (IconGen over XMLReader,
  // host only); AccessTree is the accessibility tree and its packed form.
  .target(name: "AccessTree", path: "ui/access/lib", swiftSettings: tier0),
  .testTarget(name: "AccessTreeTests", dependencies: ["AccessTree"], path: "ui/access/tests"),
  .target(name: "XMLReader", path: "tools/xml"),
  // Vulkan and Venus (D121, todhchai's M5): vkgen turns data/vulkan/vk.xml
  // into a C header (TDVulkan) and a command table (Vulkan, over the
  // host's libvulkan.so.1 hosted), and data/venus into the Vulkan types
  // (TDVenus) and Venus's encoders and decoders (Venus, tier 0).
  .target(name: "VulkanGen", dependencies: ["XMLReader"], path: "graphics/vulkan/gen"),
  .executableTarget(name: "vkgen", dependencies: ["VulkanGen", "VenusGen"], path: "tools/vkgen"),
  .target(name: "TDVulkan", path: "graphics/vulkan/c"),
  .target(name: "Vulkan", dependencies: ["TDVulkan"], path: "graphics/vulkan/swift",
          sources: ["Vulkan.swift", "generated", "hosted"], swiftSettings: tier0),
  .testTarget(name: "VulkanTests", dependencies: ["Vulkan", "VulkanGen", "HostSystem"], path: "graphics/vulkan/tests"),
  .target(name: "VenusGen", dependencies: ["VulkanGen", "XMLReader"], path: "graphics/venus/gen"),
  .target(name: "TDVenus", path: "graphics/venus/c"),
  .target(name: "Venus", dependencies: ["TDVenus"], path: "graphics/venus/lib", swiftSettings: tier0),
  .testTarget(name: "VenusTests", dependencies: ["Venus", "TDVenus", "VenusGen"], path: "graphics/venus/tests",
              exclude: ["driver"]),
  // The Venus client driver: its core (tier 0), and vtest's transport
  // (hosted, against the host's virgl_test_server --venus).
  .target(name: "VenusDriver", dependencies: ["Venus", "TDVenus"], path: "graphics/venus/driver", swiftSettings: tier0),
  .target(name: "TDVtest", path: "graphics/venus/vtest-c"),
  .target(name: "VenusVtest", dependencies: ["VenusDriver", "TDVtest"], path: "graphics/venus/vtest"),
  .testTarget(name: "VenusDriverTests", dependencies: ["VenusDriver", "VenusVtest", "Venus", "TDVenus"],
              path: "graphics/venus/tests/driver"),
  // Our Vulkan loader (tier 0), and the hosted registry that gives it Venus
  // over vtest: libtdvulkan.so, which Loinnir opens in place of the host's
  // loader (TODHCHAI_VULKAN_LIBRARY).
  .target(name: "VulkanLoader", dependencies: ["TDVulkan"], path: "graphics/vulkan/loader", swiftSettings: tier0),
  .target(name: "VulkanDrivers", dependencies: ["VenusDriver", "VenusVtest"],
          path: "graphics/vulkan/drivers/hosted", linkerSettings: [.unsafeFlags(["-Xlinker", "-z", "-Xlinker", "nodelete"], .when(platforms: [.linux]))]),  // ELF only
  // The core (D174 section 1, gpucore(2)): what a native GPU driver implements and Loinnir is written on. Tier 0,
  // no graphics API in it; its backends are graphics/core/vulkan and graphics/core/mali.
  .target(name: "GPUCore", path: "graphics/core", sources: ["Types.swift", "Capability.swift", "Formats.swift", "Images.swift", "PipelineState.swift", "Commands.swift", "Rules.swift", "Device.swift", "Present.swift", "Sparse.swift", "Serial.swift"],
          swiftSettings: tier0),
  .testTarget(name: "GPUCoreTests", dependencies: ["GPUCore"], path: "graphics/core/tests"),
  // The core over Vulkan (D174 section 5): Loinnir's Vulkan code behind the core, the backend Venus is reached through.
  .target(name: "GPUCoreVulkan", dependencies: ["GPUCore", "Vulkan"], path: "graphics/core/vulkan", swiftSettings: tier0),
  // Loinnir: the SDK's GPU library, on the core.
  .target(name: "Loinnir", dependencies: ["GPUCore", "GPUCoreVulkan", "Vulkan"], path: "graphics/loinnir", sources: ["lib", "hosted"],
          swiftSettings: tier0),
  .testTarget(name: "LoinnirTests", dependencies: ["Loinnir"], path: "graphics/loinnir/tests",
              exclude: ["shaders", "PresentTests.swift", "native"]),
  // The Vulkan layer's lowering (D174 step 5): a Vulkan program's SPIR-V rewritten onto the core's root block and
  // heap; the ABI it shares with the layer's driver (graphics/vulkan/drivers/core).
  .target(name: "VulkanLowering", dependencies: ["ShaderCompiler"], path: "graphics/vulkan/drivers/core/lowering", exclude: ["tests"],
          swiftSettings: tier0),
  // The Vulkan layer over the core (D174 step 5): a loader driver written on GPUDevice and nothing beside it, with the
  // lowering (above) run on each pipeline stage. Tier 0, as its neighbours; the host tests drive it through its
  // vkGetInstanceProcAddr over a fake device.
  .target(name: "VulkanCoreDriver", dependencies: ["GPUCore", "TDVulkan", "VulkanLowering"], path: "graphics/vulkan/drivers/core",
          exclude: ["lowering", "tests"], sources: ["lib"], swiftSettings: tier0),
  .testTarget(name: "VulkanCoreDriverTests", dependencies: ["VulkanCoreDriver", "GPUCore", "TDVulkan", "VulkanLowering"],
              path: "graphics/vulkan/drivers/core/tests"),
  // The shader compiler (D174): the SPIR-V reader, the SSA IR with its
  // lowering and passes. Each GPU's backend is a target of its own in a
  // subdirectory of graphics/compiler (valhall/).
  .target(name: "ShaderCompiler", path: "graphics/compiler", exclude: ["tests", "valhall"], sources: ["spirv", "ir", "passes"],
          swiftSettings: tier0),
  // The corpus, its SPIR-V assembler and the IR interpreter the compiler's tests share (host only).
  .target(name: "ShaderTestKit", dependencies: ["ShaderCompiler"], path: "graphics/compiler/testkit"),
  .testTarget(name: "ShaderCompilerTests", dependencies: ["ShaderCompiler", "ShaderTestKit"], path: "graphics/compiler/tests"),
  // The Valhall instruction set (D174, graphics/compiler/valhall): the
  // instruction model, its encoder, decoder, assembler notation and
  // validator, from chinese-wall's specs/valhall 10 to 13 and 15. The
  // compiler's other parts (graphics/compiler) are another target.
  .target(name: "ValhallISA", path: "graphics/compiler/valhall", exclude: ["tests", "interp", "backend", "alu"], swiftSettings: tier0),
  .testTarget(name: "ValhallISATests", dependencies: ["ValhallISA"], path: "graphics/compiler/valhall/tests"),
  // The Valhall backend (D174 section 3): the IR to instructions, registers, waits and the shader's ABI, as
  // MaliCore's `ComputeShader`. Tier 0 like the rest of the compiler; it builds on the device.
  .target(name: "ValhallBackend", dependencies: ["ShaderCompiler", "ValhallISA", "MaliCore"],
          path: "graphics/compiler/valhall/backend/lib", swiftSettings: tier0),
  // Host only: ISA instructions into the interpreter (ValhallInterp), to run what the backend compiled.
  .target(name: "ValhallBridge", dependencies: ["ValhallISA", "ValhallInterp", "ValhallBackend", "MaliCore"],
          path: "graphics/compiler/valhall/backend/bridge"),
  .testTarget(name: "ValhallBackendTests",
              dependencies: ["ValhallBackend", "ValhallBridge", "ValhallISA", "ValhallInterp", "ShaderCompiler", "ShaderTestKit", "MaliCore"],
              path: "graphics/compiler/valhall/backend/tests"),
  // Subgroups, atomics, narrow types and float precision (D174 amendment, part 2): shaders in GLSL (committed .spv)
  // and assembler text, run on the interpreter and checked against CPU references.
  .testTarget(name: "ValhallAluTests",
              dependencies: ["ValhallBackend", "ValhallBridge", "ValhallISA", "ValhallInterp", "ShaderCompiler", "ShaderTestKit", "MaliCore"],
              path: "graphics/compiler/valhall/alu/tests", exclude: ["shaders"]),
  // The lowering's tests (D174 step 5): GLSL-made Vulkan programs lowered, taken by the compiler and its Valhall
  // backend, and run on the IR interpreter over memory laid out as the root block and set records say.
  .testTarget(name: "VulkanLoweringTests",
              dependencies: ["VulkanLowering", "ShaderCompiler", "ShaderTestKit", "ValhallBackend", "ValhallBridge", "ValhallISA", "ValhallInterp", "MaliCore"],
              path: "graphics/vulkan/drivers/core/lowering/tests", exclude: ["shaders"]),
  // The GLSL ES 1.00 front end (D183): GLSL ES into the Vulkan-style SPIR-V the layer's lowering takes. Tier 0's
  // flags, as its neighbours'; the GLES library links it on the device (tier 1).
  .target(name: "GLSL", path: "graphics/glsl", exclude: ["tests"], swiftSettings: tier0),
  // Its tests: the preprocessor, the checks, the built-ins and the link rules, and each program through the lowering, the
  // compiler and its Valhall backend, run on the IR interpreter (and glmark2's shaders, from .cache, when they are there).
  .testTarget(name: "GLSLTests",
              dependencies: ["GLSL", "VulkanLowering", "ShaderCompiler", "ShaderTestKit", "ValhallBackend", "ValhallISA", "MaliCore"],
              path: "graphics/glsl/tests"),
  // The core over a Mali GPU (D174 sections 2 and 5): MaliCore and the compiler's backend behind the core. The CSF
  // client (native/) is the device's; the host builds the rest over a fake transport.
  .target(name: "GPUCoreMali", dependencies: ["GPUCore", "MaliCore", "ValhallBackend"], path: "graphics/core/mali",
          exclude: ["native", "tests", "fake", "shaders"], sources: ["lib"], swiftSettings: tier0),
  // The fake transport the Mali backend's tests and the Vulkan layer's run it over (host only).
  .target(name: "MaliFakeTransport", dependencies: ["GPUCore", "GPUCoreMali"], path: "graphics/core/mali/fake"),
  // The Vulkan layer over the Mali backend, with the real lowering (D174 step 5): host only.
  .testTarget(name: "VulkanLayerTests",
              dependencies: ["VulkanCoreDriver", "VulkanLowering", "GPUCore", "GPUCoreMali", "MaliFakeTransport", "TDVulkan"],
              path: "graphics/vulkan/layer-tests"),
  // OpenGL ES 2.0 and EGL over the core (D183; gles(3), egl(3)): the state machine on GPUDevice and the lowering, its
  // C names exported. Hosted it has no platform (hosted/); its tests give it a fake device, and the Mali backend over the
  // fake transport, where the real lowering and the Valhall compiler take its pipelines.
  .target(name: "GLES", dependencies: ["GLSL", "GPUCore", "VulkanLowering"], path: "graphics/gles",
          exclude: ["c", "include", "native", "tests", "shaders", "README.md"], sources: ["lib", "hosted"], swiftSettings: tier0),
  .testTarget(name: "GLESTests", dependencies: ["GLES", "GPUCore", "VulkanLowering", "GPUCoreMali", "MaliFakeTransport"],
              path: "graphics/gles/tests", exclude: ["shaders"]),
  // The transfers' kernels run on the interpreter over the fake transport's memory (TransferTests.swift).
  .testTarget(name: "GPUCoreMaliTests", dependencies: ["GPUCoreMali", "GPUCore", "MaliCore", "ShaderTestKit", "MaliFakeTransport",
                                                     "ValhallBackend", "ValhallBridge", "ValhallInterp"], path: "graphics/core/mali/tests"),
  .target(name: "IconGen", dependencies: ["XMLReader"], path: "ui/icons/gen"),
  .executableTarget(name: "iconsgen", dependencies: ["IconGen"], path: "tools/iconsgen"),
  .target(name: "UICore", dependencies: ["AccessTree", "Themes", "Light", "PixelKernels", "Raster", "TextLayout", "GlyphAtlas", "MSDF",
                                         "Shape", "OpenType", "TDUnicode"],
          path: "ui/core/lib", swiftSettings: tier0),
  .testTarget(name: "UICoreTests", dependencies: ["UICore", "AccessTree", "IconGen", "Light", "PixelKernels", "Raster", "TextLayout", "GlyphAtlas",
                                                 "OpenType", "HostSystem"],
              path: "ui/core/tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // UIGPU (D193): UICore's display list drawn by Loinnir. Its lowering, which needs no GPU, is tested here; its shader's
  // pixels are checked on a GPU (uigpu-test: Venus, the board).
  .target(name: "UIGPULowering", dependencies: ["UICore"], path: "ui/gpu/lowering", swiftSettings: tier0),
  .target(name: "UIGPU", dependencies: ["UIGPULowering", "UICore", "Loinnir", "GlyphAtlas", "Light"], path: "ui/gpu",
          exclude: ["lowering", "tests", "shaders"], sources: ["lib", "generated"], swiftSettings: tier0),
  .testTarget(name: "UIGPUTests", dependencies: ["UIGPULowering", "UICore", "GlyphAtlas", "OpenType", "TextLayout"],
              path: "ui/gpu/tests", exclude: ["native"]),
  // Kit (ui/kit, todhchai's, D107): views written with result builders
  // over UICore, bindings and async actions; full Swift, tier 1 on the
  // device. Its platform (ui/kit/platform) is the device's, over the SDK.
  .target(name: "Kit", dependencies: ["UICore", "AccessTree"], path: "ui/kit/lib"),
  .target(name: "KitSample", dependencies: ["Kit", "GlyphAtlas", "TextLayout"], path: "ui/kit/sample"),
  .testTarget(name: "KitTests", dependencies: ["Kit", "KitSample", "GlyphAtlas", "OpenType", "TextLayout"],
              path: "ui/kit/tests", exclude: ["native", "native-gpu", "kit-sample.tsv"],
              swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // terminal (shell/terminal, D75, D107): a window's text, its files and wctl's
  // verbs, and the window as a Kit app; bin/terminal serves them on the device.
  .target(name: "TerminalWindows", dependencies: ["Kit", "Kbdfs", "IPC", "Node", "TDUnicode"], path: "shell/terminal/lib"),
  .testTarget(name: "TerminalWindowsTests", dependencies: ["TerminalWindows", "Kit", "GlyphAtlas"], path: "shell/terminal/tests", exclude: ["native"]),
  // vt (shell/vt, todhchai's Terminal, D75, D107): TerminalCore's DEC
  // parser, screen and key encoder, and the screen as a Kit app, which
  // bin/vt shows in a terminal window's surface.
  .target(name: "TerminalCore", path: "shell/vt/core"),
  .testTarget(name: "TerminalCoreTests", dependencies: ["TerminalCore", "HostSystem"], path: "shell/vt/tests", exclude: ["native"]),
  .target(name: "TerminalApp", dependencies: ["TerminalCore", "Kit", "Kbdfs"], path: "shell/vt/app"),
  .testTarget(name: "TerminalAppTests", dependencies: ["TerminalApp", "TerminalCore", "Kit", "Kbdfs", "GlyphAtlas", "OpenType"],
              path: "shell/vt/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // The codecs index (codecs/lib, codecs(2)): MIME type sniffing from
  // codecs/*/*/codec.manifest; tier 0.
  .target(name: "Codecs", path: "codecs/lib", swiftSettings: tier0),
  .testTarget(name: "CodecsTests", dependencies: ["Codecs"], path: "codecs/tests"),
  // Tracker (shell/tracker, tracker(4), D107, D111): its model over the fs
  // service, and its folder, query and chooser views as Kit apps.
  .target(name: "Tracker", dependencies: ["Codecs", "Fs", "IPC", "Node", "Sys", "TDUnicode"],
          path: "shell/tracker/lib"),
  .testTarget(name: "TrackerTests", dependencies: ["Tracker", "Fs", "FsServer", "IPC", "Node", "Sd", "Sys", "Taisce"],
              path: "shell/tracker/tests", exclude: ["native"]),
  .target(name: "TrackerApp", dependencies: ["Tracker", "Fs", "IPC", "Kit", "Node", "Sys", "UICore"],
          path: "shell/tracker/app"),
  .testTarget(name: "TrackerAppTests",
              dependencies: ["TrackerApp", "Tracker", "Fs", "FsServer", "GlyphAtlas", "IPC", "Kit", "Node", "OpenType",
                             "Sd", "Sys", "Taisce", "TextLayout", "UICore"],
              path: "shell/tracker/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // Deskbar (shell/deskbar, deskbar(4), D114): the menu, the gauges and the
  // running apps as a Kit app in a panel.
  .target(name: "DeskbarApp", dependencies: ["Kit", "UICore"], path: "shell/deskbar/app"),
  .testTarget(name: "DeskbarAppTests", dependencies: ["DeskbarApp", "GlyphAtlas", "Kit", "OpenType", "TextLayout", "UICore"],
              path: "shell/deskbar/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // The Settings app (D115): the preference apps (shell/preferences,
  // preferences(4)) and the Inspector (shell/inspector, inspector(4)).
  .target(name: "PreferencesApp", dependencies: ["Kit", "Settings", "UICore"], path: "shell/preferences/app"),
  .testTarget(name: "PreferencesAppTests",
              dependencies: ["PreferencesApp", "GlyphAtlas", "Kit", "OpenType", "Settings", "TextLayout", "UICore"],
              path: "shell/preferences/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  .target(name: "InspectorApp", dependencies: ["Kit", "UICore"], path: "shell/inspector/app"),
  .testTarget(name: "InspectorAppTests", dependencies: ["InspectorApp", "GlyphAtlas", "Kit", "OpenType", "TextLayout", "UICore"],
              path: "shell/inspector/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // About VectraOS (shell/about, about(4), D211): the machine and what it is doing now.
  .target(name: "AboutApp", dependencies: ["Kit", "UICore"], path: "shell/about/app"),
  .testTarget(name: "AboutAppTests", dependencies: ["AboutApp", "GlyphAtlas", "Kit", "OpenType", "TextLayout", "UICore"],
              path: "shell/about/app-tests", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  // Workspaces (D116): master-stack, the first layout (shell/layouts), and
  // the chord map of `chords` (shell/chords); tier 0.
  .target(name: "MasterStack", path: "shell/layouts/master-stack/lib", swiftSettings: tier0),
  .testTarget(name: "MasterStackTests", dependencies: ["MasterStack"], path: "shell/layouts/master-stack/tests"),
  .target(name: "ChordMap", path: "shell/chords/lib", swiftSettings: tier0),
  .testTarget(name: "ChordMapTests", dependencies: ["ChordMap"], path: "shell/chords/tests"),
  // Notices (shell/notices, notices(4), D117): the slips and the drawer,
  // the history of notices and of the clipboard.
  // guide (shell/guide, guide(4), D122): the manual as hypertext.
  .target(name: "GuideViewer", dependencies: ["Guide"], path: "shell/guide/lib"),
  .target(name: "GuideApp", dependencies: ["Guide", "GuideViewer", "Kit", "UICore"], path: "shell/guide/app"),
  .testTarget(name: "GuideViewerTests",
              dependencies: ["Guide", "GuideViewer", "GuideApp", "GlyphAtlas", "Kit", "OpenType", "TextLayout", "UICore"],
              path: "shell/guide/tests", exclude: ["native"],
              swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  .target(name: "Notices", dependencies: ["NdbFile"], path: "shell/notices/lib"),
  .target(name: "NoticesApp", dependencies: ["Kit", "Notices", "UICore"], path: "shell/notices/app"),
  .testTarget(name: "NoticesTests",
              dependencies: ["Notices", "NoticesApp", "Radharc", "GlyphAtlas", "Kit", "OpenType", "TextLayout", "UICore"],
              path: "shell/notices/tests", exclude: ["native"],
              swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
]

// The GPU compiler's host-side tools (graphics/compiler, D174 §7). ValhallInterp runs the shaders the
// Valhall backend makes, from the spec's semantics, for the compiler's tests: host only, never on the
// device (D4), over its own small instruction representation (its Adapter.swift says how ValhallISA's
// decoded instructions reach it).
let compiler: [Target] = [
  .target(name: "ValhallInterp", path: "graphics/compiler/valhall/interp/lib"),
  .testTarget(name: "ValhallInterpTests", dependencies: ["ValhallInterp"],
              path: "graphics/compiler/valhall/interp/tests"),
]

let package = Package(
  name: "vectraos",
  // Linux ignores this; on the Mac it lifts the default (macOS 12) to the
  // release whose standard library has what the host code uses (Span's
  // typed loads, InlineArray).
  platforms: [.macOS("27.0")],
  products: [
    .executable(name: "vx", targets: ["vx"]),
    // Our Vulkan loader with Venus over vtest, for Loinnir's hosted tests
    // (D121).
    .library(name: "tdvulkan", type: .dynamic, targets: ["VulkanLoader", "VulkanDrivers"]),
  ],
  dependencies: [
    // Host toolchain under D4, not code on the device: the release matching
    // the Swift 6.4 compiler, for the @IPCLibrary macro and idlc.
    .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
  ],
  targets: [
    .target(name: "TraceFormat", path: "system/trace/format"),
    .target(name: "TraceReader", dependencies: ["TraceFormat", "Ring"], path: "system/trace/reader"),
    // The trace writer (system/trace, V2): hosted over a file
    // ($TODHCHAI_TRACE); natively over the region its process is given
    // (CMake). Its C side: the cycle counter, a thread-local pointer and
    // atomics on shared memory.
    .target(name: "TDTraceCPU", path: "system/trace/c"),
    .target(name: "Trace", dependencies: ["TraceFormat", "Ring", "TDTraceCPU"], path: "system/trace/writer",
            exclude: ["native"], swiftSettings: [.enableExperimentalFeature("Lifetimes")]),
    .testTarget(name: "TraceTests", dependencies: ["Trace", "TraceReader", "HostSystem"], path: "system/trace/tests",
                exclude: ["native"]),
    .target(name: "Bench", path: "tools/bench/lib"),
    .testTarget(name: "BenchTests", dependencies: ["Bench"], path: "tools/bench/tests"),
    .target(name: "ImageFormats", path: "tools/image/lib"),
    // vx dtc (D154): devicetree source to a flattened tree, through lib/fdt's writer.
    .target(name: "Dtc", dependencies: ["Fdt"], path: "tools/dtc/lib"),
    .testTarget(name: "DtcTests", dependencies: ["Dtc", "Fdt"], path: "tools/dtc/tests"),
    .testTarget(name: "ImageFormatsTests", dependencies: ["ImageFormats"], path: "tools/image/tests"),
    // The one ring (D43): Ring.swift, ring.h through CRing, and RingCheck,
    // the model checker that runs both (CRingChecked: ring.h on its hooks).
    // Code that runs on RingCheck's coroutines has no runtime exclusivity
    // checks: their record of accesses is a list in stack order, which
    // switching stacks breaks.
    .target(name: "Ring", path: "lib/ring/Ring", swiftSettings: unchecked),
    .target(name: "ModelCheckContext", path: "lib/check/context"),
    .target(name: "ModelCheck", dependencies: ["Ring", "ModelCheckContext"], path: "lib/check/Checker",
            swiftSettings: unchecked),
    .target(name: "CRing", path: "lib/ring/tests/CRing"),
    .target(name: "CRingChecked", path: "lib/ring/tests/CRingChecked"),
    .testTarget(name: "RingTests", dependencies: ["Ring", "CRing"], path: "lib/ring/tests/Native",
                swiftSettings: [.unsafeFlags(["-Xcc", "-std=gnu23"])]),
    .testTarget(name: "RingCheckTests", dependencies: ["Ring", "ModelCheck", "CRingChecked"],
                path: "lib/ring/tests/Model", swiftSettings: unchecked + [.unsafeFlags(["-Xcc", "-std=gnu23"])]),
    // A BTI's and its PMTs' lifetimes (D166): DmaLife.swift is also the kernel's (kernel/CMakeLists.txt);
    // its check explores them on the model checker, so it has no exclusivity checks either.
    .target(name: "DmaLife", path: "lib/dmalife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "DmaLifeCheckTests", dependencies: ["DmaLife", "ModelCheck"],
                path: "lib/dmalife/tests/Model", swiftSettings: unchecked),
    // A supply and what is bound to it (D169): SupplyLife.swift is also the kernel's (kernel/CMakeLists.txt);
    // its check explores it on the model checker, as DmaLife's.
    .target(name: "SupplyLife", path: "lib/supplylife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "SupplyCheckTests", dependencies: ["SupplyLife", "ModelCheck"],
                path: "lib/supplylife/tests/Model", swiftSettings: unchecked),
    // Thread suspension, handles, port bindings and packets, channels and TLB maintenance: each
    // file is also the kernel's (kernel/CMakeLists.txt) and its check explores it as DmaLife's.
    .target(name: "TaskLife", path: "lib/tasklife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "TaskLifeCheckTests", dependencies: ["TaskLife", "ModelCheck"],
                path: "lib/tasklife/tests/Model", swiftSettings: unchecked),
    .target(name: "HandleLife", path: "lib/handletable", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "HandleLifeCheckTests", dependencies: ["HandleLife", "ModelCheck"],
                path: "lib/handletable/tests/Model", swiftSettings: unchecked),
    .target(name: "PortLife", path: "lib/portlife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "PortLifeCheckTests", dependencies: ["PortLife", "ModelCheck"],
                path: "lib/portlife/tests/Model", swiftSettings: unchecked),
    .target(name: "ChannelLife", path: "lib/channellife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "ChannelLifeCheckTests", dependencies: ["ChannelLife", "ModelCheck"],
                path: "lib/channellife/tests/Model", swiftSettings: unchecked),
    .target(name: "MutexLife", path: "lib/mutexlife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "MutexLifeCheckTests", dependencies: ["MutexLife", "ModelCheck"],
                path: "lib/mutexlife/tests/Model", swiftSettings: unchecked),
    .target(name: "TlbLife", path: "lib/tlblife", exclude: ["tests"], swiftSettings: unchecked),
    .testTarget(name: "TlbLifeCheckTests", dependencies: ["TlbLife", "ModelCheck", "Ring"],
                path: "lib/tlblife/tests/Model", swiftSettings: unchecked),
    // The ABI headers (D45): object.h is the one source of statuses, rights
    // and object types; the kernel's Swift enums, which need literals, are
    // checked against it.
    .systemLibrary(name: "CroiAbi", path: "kernel/include"),
    // KernelAbi is Status.swift alone, through a link.
    .target(name: "KernelAbi", dependencies: ["CroiAbi"], path: "kernel/tests/Abi/KernelAbi",
            swiftSettings: c23),
    .testTarget(name: "AbiTests", dependencies: ["KernelAbi", "CroiAbi", "TraceFormat"], path: "kernel/tests/Abi/Tests",
                swiftSettings: c23),
    // Sys (system/sys, V2): what services use to reach the kernel. SysABI
    // is the ABI's values as Sys's types (from CroiAbi, D45); SysHost the
    // hosted kernel (one Linux process, a handle table per hosted process),
    // on V1's model; Sys the typed API over it, natively over the kernel
    // (CMake). SysHost has no dynamic exclusivity checks: a thread's end is
    // accounted in a pthread key destructor, which may run after the Swift
    // runtime's thread-local access set is gone; its lock serializes it.
    .target(name: "SysABI", dependencies: ["CroiAbi"], path: "system/sys/abi", swiftSettings: tier0 + c23),
    .target(name: "SysHost", dependencies: ["SysABI"], path: "system/sys/host", swiftSettings: unchecked + c23),
    .target(name: "Sys", dependencies: ["SysABI", "SysHost"], path: "system/sys",
            exclude: ["abi", "host", "tests", "floor", "native", "backend/native"], sources: ["api", "backend/host"],
            swiftSettings: tier0 + c23 + [.define("CROI_DEBUG")]),
    .testTarget(name: "SysTests", dependencies: ["Sys", "SysHost", "HostSystem"], path: "system/sys/tests", exclude: ["native", "warmboot"],
                swiftSettings: c23),
    // Our libc (system/libc, V2), tier 0, tested against the host's glibc.
    // native/ exports the functions under their C names: CMake's build
    // only. Optimized in debug builds too: its value-generic conversions
    // run unspecialized at -Onone, several times slower, and its tests run
    // millions of them. errno is glibc's hosted (Errno.swift).
    .target(name: "LibC", path: "system/libc", exclude: ["README.md", "native", "tests", "pthread", "include"],
            swiftSettings: tier0 + [.enableExperimentalFeature("Extern"), .unsafeFlags(["-O"], .when(configuration: .debug))]),
    .target(name: "TDFloat128", path: "system/libc/tests/float128"),  // glibc's binary128, for the tests
    .testTarget(name: "LibCTests", dependencies: ["LibC", "TDFloat128", "HostSystem"], path: "system/libc/tests",
                exclude: ["float128"]),
    // Its pthreads, a module of their own: natively over the floor
    // (CMake), hosted over Sys, for the tests that compare them with glibc's.
    .target(name: "TDAtomic", path: "system/libc/pthread/c"),
    .target(name: "PThread", dependencies: ["Sys", "TDAtomic", "HostSystem"], path: "system/libc/pthread",
            exclude: ["c", "native", "tests", "platform/floor"], sources: ["lib", "platform/hosted"],
            swiftSettings: tier0 + c23),
    .testTarget(name: "PThreadTests", dependencies: ["PThread", "Sys", "HostSystem"], path: "system/libc/pthread/tests",
                swiftSettings: c23),
    // ELF images as croi loads them (lib/elf: the kernel's, the loader's
    // and userboot's) and the dynamic linker's core (system/ld, V2), tested
    // hosted on shared objects linked for each machine; natively, dlopen
    // over them is CMake's (croi_user_sys).
    .target(name: "Elf", path: "lib/elf/Elf", swiftSettings: tier0),
    // The flattened devicetree, read in place (lib/fdt, D154): the
    // loader's, and DtAcpi's.
    .target(name: "Fdt", path: "lib/fdt/Fdt", swiftSettings: tier0),
    // ACPI tables from a devicetree (lib/dtacpi, D51): the loader's, for
    // RISC-V firmware that gives only a DT. Its tests walk the tables
    // with the ACPI bus driver's parser.
    .target(name: "DtAcpi", dependencies: ["Fdt"], path: "lib/dtacpi/DtAcpi", swiftSettings: tier0),
    .testTarget(name: "DtAcpiTests", dependencies: ["DtAcpi", "Dtc", "Fdt", "TDACPI"], path: "lib/dtacpi/tests"),
    // The loader's boot entry (lib/bootentry, D187): the request, the load
    // option and BootOrder, as bytes.
    .target(name: "BootEntry", path: "lib/bootentry/BootEntry", swiftSettings: tier0),
    .testTarget(name: "BootEntryTests", dependencies: ["BootEntry"], path: "lib/bootentry/tests"),
    // The CBS wakeup rule (lib/cbs): the kernel scheduler's, judged here with given times.
    .target(name: "Cbs", path: "lib/cbs/Cbs", swiftSettings: tier0),
    .testTarget(name: "CbsRuleTests", dependencies: ["Cbs"], path: "lib/cbs/tests"),
    // The ESP's slot record (lib/bootslot, D204): which copy of the system starts, the trial's tries and the way back.
    .target(name: "BootSlot", path: "lib/bootslot/BootSlot", swiftSettings: tier0),
    .testTarget(name: "BootSlotTests", dependencies: ["BootSlot"], path: "lib/bootslot/tests"),
    .target(name: "Ld", path: "system/ld", exclude: ["native", "tests"], sources: ["lib"], swiftSettings: tier0),
    .testTarget(name: "LdTests", dependencies: ["Ld", "Elf"], path: "system/ld/tests", exclude: ["native", "linked"]),
    // Firmware packages (D164): firmware/packages/*.pkg, their hashes and licences; vx firmware.
    .target(name: "FirmwarePackages", dependencies: ["Directives", "TDCrypto"], path: "tools/firmware/lib"),
    .testTarget(name: "FirmwareTests", dependencies: ["FirmwarePackages"], path: "tools/firmware/tests"),
    // The NPU sample set's host side (vx npu, vx firmware fetch): a baseline JPEG decoder and the model hub's image pre-processing.
    .target(name: "NPUSamples", path: "tools/npu/lib"),
    .testTarget(name: "NPUSamplesTests", dependencies: ["NPUSamples"], path: "tools/npu/tests"),
    .target(name: "Hardware", path: "tools/hardware/lib"),
    .testTarget(name: "HardwareTests", dependencies: ["Hardware"], path: "tools/hardware/tests"),
    // Checks over a whole machine's description (D171, B4): devmgr's model of a
    // board, from its captured ACPI tables or its devicetree, judged by
    // `vx dtc --check` and the board tests.
    .target(name: "BoardCheck", dependencies: ["DevMgr", "DeviceTreeBus", "Fdt", "PCI", "Sys", "TDACPI"],
            path: "tools/boardcheck/lib"),
    .testTarget(name: "BoardCheckTests", dependencies: ["BoardCheck", "DevMgr", "DeviceTreeBus", "Dtc", "Fdt", "PCI", "TDACPI"],
                path: "tools/boardcheck/tests"),
    // Risk-based testing (D88): docs/risk.tsv, vx test --changed.
    .target(name: "Risk", path: "tools/risk/lib"),
    .testTarget(name: "RiskTests", dependencies: ["Risk"], path: "tools/risk/tests"),
    // vx install's pure parts (vx-install(1)).
    .target(name: "AppInstall", path: "tools/install/lib"),
    .testTarget(name: "InstallTests", dependencies: ["AppInstall"], path: "tools/install/tests"),
    // The count of `unsafe` in drivers (D172): vx loc --check.
    .target(name: "UnsafeCount", path: "tools/unsafe/lib"),
    .testTarget(name: "UnsafeCountTests", dependencies: ["UnsafeCount"], path: "tools/unsafe/tests"),
    // vx mutate: a suite's mutants file, an edit, how a run ends.
    .target(name: "Mutate", dependencies: ["HostSystem"], path: "tools/mutate/lib"),
    .testTarget(name: "MutateTests", dependencies: ["Mutate"], path: "tools/mutate/tests"),
    // The manual on the dev machine (D86): its pages, index and backlog, and
    // the check against the code (vx man).
    // The host's C library and Foundation under one name (Glibc or Darwin).
    .target(name: "HostSystem", path: "tools/host"),
    .target(name: "Manual", dependencies: [
      "Guide", "HostSystem", .product(name: "SwiftParser", package: "swift-syntax"),
      .product(name: "SwiftSyntax", package: "swift-syntax"),
    ], path: "tools/man/lib"),
    .testTarget(name: "ManualTests", dependencies: ["Manual", "Guide"], path: "tools/man/tests"),
    .executableTarget(name: "vx", dependencies: ["Bench", "BoardCheck", "CpuTerminal", "Dtc", "DeviceTreeBus", "DevMgr", "Fdt", "FirmwarePackages", "Guide", "Hardware", "HostSystem", "ImageFormats", "AppInstall", "Manual", "Mutate", "NPUSamples", "Risk", "Sd", "TDACPI", "UnsafeCount", "Zhouyi",
                                                 "Fat32", "Fat32Host", "Taisce", "TaisceHost", "Themes", "TraceFormat", "TraceReader"], path: "tools/vx"),
  ] + ipc + text + compiler,
  cLanguageStandard: .gnu2x
)
