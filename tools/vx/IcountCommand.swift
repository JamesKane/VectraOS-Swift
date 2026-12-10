// SPDX-License-Identifier: BSD-3-Clause

// vx icount: the kernel's instructions per operation, counted under QEMU's TCG
// (docs/kernel/design/user.md, "Instructions per operation"), where nothing
// depends on the machine it runs on.
//
// It boots the arm64 release tree's esp-icount image, which starts bin/icount
// (user/icount) alone, at -smp 1 with a plugin (tools/icount/insn.c) that
// counts instructions by address, user and kernel, and reports the totals at
// each mark the bench puts just outside a timed loop. The figure for a loop is
// the difference of its two marks over its operations. Advisory: nothing here
// is judged against a budget.
//
// --compare REF measures the kernel at REF too: its release tree, in a
// worktree (bench/out/compare/), supplies the loader and kernel, and this
// tree's bench and command line go on that image, so the user code is the
// same on both and only the kernel differs.
//
// --attribute ID instead boots once with a second plugin (tools/icount/profile.c)
// that counts the kernel's instructions by address in ID's loops, and prints the
// functions they are in (tools/bench/lib/IcountAttribution.swift), using the
// symbols of the image's kernel.elf and the KASLR slide its console line gives.

import Bench
import HostSystem

private let icountOut = "\(out)/icount"
private let historyPath = "bench/history/icount-arm64.tsv"
private let doneLine = "userboot: bin/icount exited with 0"
private let esp = "build/arm64-release/esp-icount"

/// The value a CMake cache file gives `name`.
private func cacheValue(_ name: String, in path: String) -> String? {
  guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
  for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("\(name):") {
    return line.split(separator: "=", maxSplits: 1).last.map(String.init)
  }
  return nil
}

/// Where QEMU's plugin header is: beside the QEMU in use.
private func pluginHeaderDirectory() -> String? {
  var candidates: [String] = []
  if let prefix = capture(["brew", "--prefix", "qemu"]) { candidates.append("\(prefix)/include") }
  if let qemu = capture(["which", "qemu-system-aarch64"]) {
    let real = URL(fileURLWithPath: qemu).resolvingSymlinksInPath()
    candidates.append(real.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("include").path)
  }
  candidates += ["/usr/local/include", "/usr/include"]
  return candidates.first { FileManager.default.fileExists(atPath: "\($0)/qemu-plugin.h") }
}

/// A plugin (`insn` or `profile`), built with the host's cc into build/icount/ (once, and again when its source is newer).
private func buildPlugin(_ name: String) -> String? {
  #if canImport(Darwin)
    let library = "build/icount/\(name).dylib"
    let linking = ["-undefined", "dynamic_lookup"]
  #else
    let library = "build/icount/\(name).so"
    let linking: [String] = []
  #endif
  let source = "tools/icount/\(name).c"
  func modified(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
  }
  if let built = modified(library), let edited = modified(source), built > edited { return library }
  guard let headers = pluginHeaderDirectory() else {
    complain("no qemu-plugin.h: vx icount needs a QEMU with the plugin API (Homebrew's has it)")
    return nil
  }
  let glib = (capture(["pkg-config", "--cflags", "glib-2.0"]) ?? "").split(separator: " ").map(String.init)
  makeDirectory("build/icount")
  guard step("icount-plugin", ["cc", "-std=c23", "-O2", "-shared", "-fPIC"] + linking + glib + ["-I\(headers)", source, "-o", library])
  else { return nil }
  return library
}

private func absolute(_ path: String) -> String {
  path.hasPrefix("/") ? path : "\(FileManager.default.currentDirectoryPath)/\(path)"
}

/// One boot of `espDirectory` under TCG with the plugin: each loop's instructions per operation.
private func boot(_ espDirectory: String, label: String, index: Int, plugin: String, edk2: String) -> [IcountRep]? {
  let work = absolute("\(icountOut)/\(label)-\(index)")
  removeTree(work)
  makeDirectory(work)
  let marksLog = "\(work)/plugin.log"
  let runLog = "\(work)/qemu.sh.log"
  let r = run(["tools/qemu.sh", "--timeout", "300", "--test", doneLine, "--exits", "arm64", absolute(espDirectory),
               "\(work)/qemu", edk2, "-smp", "1", "-accel", "tcg", "-machine", "iommu=none",
               "-plugin", "file=\(absolute(plugin))", "-d", "plugin", "-D", marksLog], log: runLog)
  let consolePath = "\(work)/qemu/console.log"
  let console = (try? String(contentsOfFile: consolePath, encoding: .utf8)) ?? ""
  let marks = parseIcountMarks((try? String(contentsOfFile: marksLog, encoding: .utf8)) ?? "")
  do throws(IcountError) {
    let reps = try icountReps(parseIcountConsole(console), marks: marks)
    guard r.ok else { throw .unfinished }
    say("vx icount: \(label) boot \(index) ok (\(formatSeconds(r.seconds)), \(reps.count) loops)")
    return reps
  } catch {
    complain("\(label) boot \(index): \(error); see \(runLog), \(consolePath) and \(marksLog)")
    return nil
  }
}

/// `boots` boots of `espDirectory`, summarized.
private func measure(_ espDirectory: String, label: String, boots: Int, plugin: String, edk2: String) -> [IcountResult]? {
  var reps: [IcountRep] = []
  for i in 0..<boots {
    guard let one = boot(espDirectory, label: label, index: i, plugin: plugin, edk2: edk2) else { return nil }
    reps += one
  }
  return summarizeIcount(reps)
}

/// The image of the kernel at `ref`: its release tree's loader and kernel (its esp-release) with this
/// tree's bench and command line on them.
private func stageOtherTree(_ ref: String, build: Bool) -> (sha: String, esp: String)? {
  guard let (sha, tree) = compareWorktree(ref) else { return nil }
  let image = "\(tree)/build/arm64-release/esp-release"
  if build || !FileManager.default.fileExists(atPath: image) {
    say("vx icount: building \(sha)'s release kernel in \(tree)")
    guard step("icount-\(sha)-configure", ["cmake", "-S", tree, "--preset", "arm64-release"]),
      step("icount-\(sha)-build", ["cmake", "--build", "\(tree)/build/arm64-release", "--target", "esp-release"])
    else { return nil }
  }
  let staged = "\(icountOut)/stage-\(sha)"
  removeTree(staged)
  makeDirectory(icountOut)
  do {
    try FileManager.default.copyItem(atPath: image, toPath: staged)
    for file in ["bootfs.img", "cmdline"] {
      try? FileManager.default.removeItem(atPath: "\(staged)/croi/\(file)")
      try FileManager.default.copyItem(atPath: "\(esp)/croi/\(file)", toPath: "\(staged)/croi/\(file)")
    }
  } catch {
    complain("can't stage \(sha)'s image: \(error)")
    return nil
  }
  return (sha, staged)
}

/// The names `swift-demangle` gives, by raw name (the others are left as they are).
private func demangled(_ names: [String], tool: String) -> [String: String] {
  let mangled = names.filter { $0.hasPrefix("$") }
  guard !mangled.isEmpty, let text = capture([tool, "--simplified", "--compact"] + mangled) else { return [:] }
  let lines = text.split(whereSeparator: \.isNewline).map(String.init)
  guard lines.count == mangled.count else { return [:] }
  var shown: [String: String] = [:]
  for (raw, name) in zip(mangled, lines) { shown[raw] = name.count > 120 ? String(name.prefix(119)) + "…" : name }
  return shown
}

/// `vx icount --attribute ID`: one boot of the release image with the profile plugin counting the kernel's
/// instructions by address in `ID`'s loops, mapped to the image's symbols.
private func attribute(_ id: String, top: Int, plugin: String, edk2: String) -> Bool {
  guard let range = icountLoopRange(id) else { fail("no workload \(id)") }
  let work = absolute("\(icountOut)/attribute-\(id)")
  removeTree(work)
  makeDirectory(work)
  let table = "\(work)/profile.txt"
  let runLog = "\(work)/qemu.sh.log"
  let sha = treeCommit()
  say("vx icount: profiling \(id) in \(sha) under TCG (a callback for each kernel instruction: slower than a count)")
  let r = run(["tools/qemu.sh", "--timeout", "600", "--test", doneLine, "--exits", "arm64", absolute(esp),
               "\(work)/qemu", edk2, "-smp", "1", "-accel", "tcg", "-machine", "iommu=none", "-plugin",
               "file=\(absolute(plugin)),from=\(range.lowerBound),to=\(range.upperBound),out=\(table)"], log: runLog)
  let consolePath = "\(work)/qemu/console.log"
  let console = (try? String(contentsOfFile: consolePath, encoding: .utf8)) ?? ""
  let seen = parseIcountConsole(console)
  guard r.ok, seen.ended, seen.failures.isEmpty else {
    complain("\(id) profiling boot failed; see \(runLog) and \(consolePath)")
    return false
  }
  guard seen.loops.count > range.upperBound, seen.loops[range].allSatisfy({ $0.id == id }) else {
    complain("the bench's loops are not where the table of workloads says \(id)'s are (Icount.swift)")
    return false
  }
  guard let profile = parseIcountProfile((try? String(contentsOfFile: table, encoding: .utf8)) ?? ""),
    profile.first == range.lowerBound, profile.last == range.upperBound
  else {
    complain("\(id): the profile plugin wrote no table; see \(runLog)")
    return false
  }
  guard let slide = parseKernelSlide(console) else {
    complain("\(id): no `kaslr:` line in the console, so the kernel's addresses can't be mapped; see \(consolePath)")
    return false
  }
  guard let nm = cacheValue("CMAKE_NM", in: "build/arm64-release/CMakeCache.txt") else {
    fail("no CMAKE_NM in build/arm64-release/CMakeCache.txt")
  }
  let kernel = "\(esp)/croi/kernel.elf"
  guard let symbolText = capture([nm, "-n", "--defined-only", kernel]) else {
    complain("\(nm) failed on \(kernel)")
    return false
  }
  let operations = seen.loops[range.lowerBound].n
  guard let attribution = attributeIcount(profile, id: id, slide: slide, symbols: parseIcountSymbols(symbolText),
                                          operations: operations)
  else {
    complain("\(id): the profile has no kernel instructions in its loops")
    return false
  }
  let demangle = URL(fileURLWithPath: nm).deletingLastPathComponent().appendingPathComponent("swift-demangle").path
  let names = demangled(attribution.functions.map(\.name), tool: demangle)
  let text = renderIcountAttribution(attribution, commit: sha, top: top, names: names)
  _ = try? text.write(toFile: "\(icountOut)/attribute-\(id).md", atomically: true, encoding: .utf8)
  // Every function, for what the top rows leave out.
  let every = attribution.functions.map { "\($0.perOperation)\t\($0.symbols)\t\($0.calls)\t\(names[$0.name] ?? $0.name)\n" }.joined()
  _ = try? every.write(toFile: "\(icountOut)/attribute-\(id).tsv", atomically: true, encoding: .utf8)
  say(text)
  return true
}

func icountCommand(_ args: [String]) -> Bool {
  var building = true
  var boots = 1
  var workload: String?
  var record = false
  var compareRef: String?
  var attributing: String?
  var top = 25
  var i = 0
  while i < args.count {
    switch args[i] {
    case "--no-build": building = false
    case "--record": record = true
    case "--boots":
      i += 1
      guard i < args.count, let n = Int(args[i]), n >= 1 else { fail("--boots needs a number ≥ 1") }
      boots = n
    case "--workload":
      i += 1
      guard i < args.count, icountWorkloads.contains(where: { $0.id == args[i] }) else {
        fail("--workload needs one of \(icountWorkloads.map(\.id).joined(separator: ", "))")
      }
      workload = args[i]
    case "--compare":
      i += 1
      guard i < args.count else { fail("--compare needs a commit") }
      compareRef = args[i]
    case "--attribute":
      i += 1
      guard i < args.count, icountWorkloads.contains(where: { $0.id == args[i] }) else {
        fail("--attribute needs one of \(icountWorkloads.map(\.id).joined(separator: ", "))")
      }
      attributing = args[i]
    case "--top":
      i += 1
      guard i < args.count, let n = Int(args[i]), n >= 1 else { fail("--top needs a number ≥ 1") }
      top = n
    default: fail("unknown option \(args[i])")
    }
    i += 1
  }
  if attributing != nil, record || compareRef != nil || workload != nil {
    fail("--attribute takes a workload of its own, and neither --record, --compare nor --workload")
  }
  guard let plugin = buildPlugin(attributing == nil ? "insn" : "profile") else { return false }
  if building { guard releaseBuild("arm64", ["--target", "esp-icount"]) else { return false } }
  guard FileManager.default.fileExists(atPath: "\(esp)/croi/bootfs.img") else { fail("no \(esp): build first (vx icount without --no-build)") }
  guard let edk2 = cacheValue("CROI_EDK2_DIR", in: "build/arm64-release/CMakeCache.txt") else {
    fail("no CROI_EDK2_DIR in build/arm64-release/CMakeCache.txt")
  }
  if let attributing { return attribute(attributing, top: top, plugin: plugin, edk2: edk2) }
  func shown(_ results: [IcountResult]) -> [IcountResult] { results.filter { workload == nil || $0.id == workload } }

  let sha = treeCommit()
  say("vx icount: \(boots) boot\(boots == 1 ? "" : "s") of \(sha) under TCG")
  guard let here = measure(esp, label: "this", boots: boots, plugin: plugin, edk2: edk2) else { return false }
  var text: String
  if let compareRef {
    guard let (otherSha, otherEsp) = stageOtherTree(compareRef, build: building) else { return false }
    say("vx icount: \(boots) boot\(boots == 1 ? "" : "s") of \(otherSha) under TCG")
    guard let there = measure(otherEsp, label: otherSha, boots: boots, plugin: plugin, edk2: edk2) else { return false }
    text = renderIcountCompare(old: shown(there), oldLabel: otherSha, new: shown(here), newLabel: sha, boots: boots)
  } else {
    text = renderIcount(shown(here), commit: sha, boots: boots)
  }
  makeDirectory(icountOut)
  _ = try? text.write(toFile: "\(icountOut)/report.md", atomically: true, encoding: .utf8)
  say(text)

  if record {
    if sha.hasSuffix("-dirty") {
      say("not recorded: the tree has uncommitted changes; record a commit.")
    } else {
      makeDirectory("bench/history")
      var lines = FileManager.default.fileExists(atPath: historyPath) ? ""
        : "# Instructions per operation under QEMU's TCG at -smp 1 (arm64 release, user/icount), the lowest of the repetitions. Appended by vx icount --record; counts.\n"
      for s in icountSamples(here, date: utcNow(), commit: sha) { lines += s.line + "\n" }
      append(lines, to: historyPath)
      say("recorded in \(historyPath)")
    }
  }
  return true
}
