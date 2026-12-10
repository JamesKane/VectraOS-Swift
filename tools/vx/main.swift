// SPDX-License-Identifier: BSD-3-Clause

// vx: the one front door (principle 25, D11). After todhchai's td.
//
//   vx build [ARCH...]        configure (once) and build each arch's tree
//   vx test [ARCH...] [--only TEST,...]
//                             build, then each arch's QEMU tests, one arch at a time
//   vx test --changed [REF] [--plan]
//                             only what the change since REF risks (TestCommand.swift, D88)
//   vx test --check           risk.tsv against the tree: names exist, every test has a row
//   vx boot [ARCH] [--cpu [KEY] | --desktop]
//                             build and boot interactively (Ctrl-A x quits); with
//                             --cpu, the launcher and a cpu server for KEY
//                             (this terminal's by default) on localhost!17019;
//                             with --desktop, the launcher and Radharc
//   vx cpu -k NODEKEY [-r ROOT] [-c CMD] NODE
//                             rc on a node, with this terminal (CpuCommand.swift, D77)
//   vx install [-k NODEKEY] [-n NAME] [-m MANIFEST] [--run] NODE PROGRAM [ARG...]
//   vx update [-k NODEKEY] [--from ESPDIR] [--loader F] [--kernel F] [--bootfs F] [--cmdline F] [--in-place] [--reboot] NODE
//                             a program onto a node's volume as an app, started there (InstallCommand.swift, D188)
//   vx bench [--runs N] [--record [--accept]] [--enforce] [--compare REF]
//                             the boot budgets under KVM, judged against
//                             this machine's history (BenchCommand.swift)
//   vx bench --zircon [--rounds N] [--only CONFIG,...] [--logs DIR]
//                             the same budgets against Zircon's (ZirconCommand.swift)
//   vx icount [--no-build] [--boots N] [--workload ID] [--record] [--compare REF]
//   vx icount [--no-build] --attribute ID [--top N]
//                             the kernel's instructions per operation under QEMU's TCG,
//                             and by function for one workload (IcountCommand.swift)
//   vx trace collect|print|summary|diff|profile ...
//   vx loc [--check]          lines per component, and the size budgets
//   vx mutate --list | SUITE [NAME ...]
//                             a suite shown able to fail: its mutants file's edits, each on a
//                             copy of the tree (MutateCommand.swift)
//   vx man [-w] [SECTION] TITLE [NODE] | --check | --missing | --index FILE
//                             the manual (ManCommand.swift, D86)
//   vx hardware [--check]     the hardware support list (HardwareCommand.swift)
//   vx firmware list|check|fetch   the device firmware packages and their cache (FirmwareCommand.swift, D164)
//   vx npu summary [FILE]          what a compiled NPU graph holds (NPUCommand.swift)
//   vx rc-oracle [CASE...]    our rc against 9front's (RcOracleCommand.swift, D70)
//   vx acpi import|fetch-qemu|list  the AML interpreter's corpus (ACPICommand.swift, D74)
//   vx theme check [THEME|FILE]... [--layer FILE]...
//                             theme check: the floor, every variant and knob (ThemeCommand.swift, D109)
//   vx ci                     host tests, rc against 9front's, every arch's
//                             build and tests, the size budgets and the
//                             manual's check; no bench
//
// ARCH is amd64, arm64 or rv64; none means all three (amd64 for boot).
// Run these from the repository root. Build vx first and run its binary,
// so the builds it starts don't wait on SwiftPM's lock:
//   swift build --product vx && .build/debug/vx ci
//
// Build steps, which CMake and tools/qemu.sh run from anywhere:
//
//   vx elf2efi IN.elf OUT.efi                 (ImageCommands.swift)
//   vx mkbootfs OUT.img NAME=FILE...
//   vx library-note OUT.c LIB.so...           a program's note of its libraries' builds (D124)
//   vx disk FILE SIZE [NAME:SIZE|NAME:* ...]  a disk image with a GPT and Taisce volumes (vx-disk(1))
//   vx fsck FILE [PARTITION]                  checks an image's Taisce volume
//   vx fat IMAGE[@PARTITION] ls|cat|put|mkdir|rm|format  a FAT32 volume in an image (vx-fat(1))
//   vx dtc IN.dts -o OUT.dtb [-I DIR]... [--cc CLANG] [--check]   a devicetree (DtcCommand.swift, D154)
//   vx qemu-monitor SOCKET COMMAND...         (MonitorCommand.swift)
//   vx mathgen OUT.swift                      libm's constants (MathgenCommand.swift)

import HostSystem

let allArches = ["amd64", "arm64", "rv64"]
/// The arches whose QEMU suites `vx test` and `vx ci` run by default: all
/// three since tier 1 runs on rv64 (2026-10-25). An arch left out would
/// still build, and `vx test ARCH` would run it.
let testedArches = allArches

func arches(_ args: [String]) -> [String] {
  for a in args where !allArches.contains(a) { fail("unknown arch \(a); vx knows \(allArches.joined(separator: ", "))") }
  return args.isEmpty ? allArches : args
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
  fail("usage: vx build|test|boot|cpu|remote|reload|install|update|bench|icount|trace|loc|mutate|man|hardware|rc-oracle|acpi|theme|shaders|ci [options]")
}
args.removeFirst()

switch command {
case "elf2efi": exit(elf2efiCommand(args) ? 0 : 1)
case "mkbootfs": exit(mkbootfsCommand(args) ? 0 : 1)
case "library-note": exit(libraryNoteCommand(args) ? 0 : 1)
case "disk": exit(diskCommand(args) ? 0 : 1)
case "fat": exit(fatCommand(args) ? 0 : 1)
case "fsck": exit(fsckCommand(args) ? 0 : 1)
case "dtc": exit(dtcCommand(args) ? 0 : 1)
case "cpu-keys": exit(cpuKeysCommand(args) ? 0 : 1)
case "qemu-monitor": exit(qemuMonitorCommand(args) ? 0 : 1)
case "trace": exit(traceCommand(args) ? 0 : 1)
case "mathgen": exit(mathgenCommand(args) ? 0 : 1)
case "cpu": exit(cpuCommand(args) ? 0 : 1)
case "remote": exit(remoteCommand(args) ? 0 : 1)
case "reload": exit(reloadCommand(args) ? 0 : 1)
case "install": exit(installCommand(args) ? 0 : 1)
case "update": exit(updateCommand(args) ? 0 : 1)
default: break
}

guard FileManager.default.fileExists(atPath: "Package.swift"),
  FileManager.default.fileExists(atPath: "CMakePresets.json")
else { fail("run vx \(command) from the repository root") }

switch command {
case "build": exit(arches(args).allSatisfy { build($0) } ? 0 : 1)
case "test": exit(testCommand(args) ? 0 : 1)
case "boot": exit(bootCommand(args) ? 0 : 1)
case "bench": exit(benchCommand(args) ? 0 : 1)
case "icount": exit(icountCommand(args) ? 0 : 1)
case "loc": exit(locCommand(args) ? 0 : 1)
case "mutate": exit(mutateCommand(args) ? 0 : 1)
case "man": exit(manCommand(args) ? 0 : 1)
case "hardware": exit(hardwareCommand(args) ? 0 : 1)
case "firmware": exit(firmwareCommand(args) ? 0 : 1)
case "npu": exit(npuCommand(args) ? 0 : 1)
case "rc-oracle": exit(rcOracleCommand(args) ? 0 : 1)
case "acpi": exit(acpiCommand(args) ? 0 : 1)
case "theme": exit(themeCommand(args) ? 0 : 1)
case "shaders": exit(shadersCommand(args) ? 0 : 1)
case "ci": exit(ci(args) ? 0 : 1)
default: fail("unknown command \(command); vx has build, test, boot, cpu, remote, reload, install, update, bench, icount, trace, loc, mutate, man, hardware, firmware, npu, rc-oracle, acpi, theme, shaders and ci")
}
