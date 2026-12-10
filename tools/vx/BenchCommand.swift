// SPDX-License-Identifier: BSD-3-Clause

// vx bench: the budgets, judged on the Orange Pi 6 Plus (docs/performance.md).
//
// Performance is gated on test hardware, and the Sky1 is the only one
// (the owner, 2026-12-05): a build host's or an emulator's timings say
// nothing about what ships, so nothing here boots QEMU. The bench builds
// esp-board, boots it on the board <n> times through
// board-run.sh (the board-run skill: lock, console capture, one-shot boot
// entry, back to FreeBSD), and takes from each console the `budget
// name=... value=... unit=... [limit=...] [target=...]` lines board-test's
// run prints (the loader's and kernel's boot, the GPU's, the compositor's,
// the power path's). It takes each budget's median and judges it against
// the board's history, bench/history/sky1.tsv (values in seconds, or the
// count). Then it boots esp-board-idle, the desktop, once, for the one
// figure that image reports: desktop.rss.
//
// Advisory unless --enforce; --record appends the medians, but not from a
// dirty tree or with a regression unless --accept (a decision made in the
// open). --compare REF builds REF in a worktree (bench/out/compare/) and
// alternates boots of the two, so both see the same board.

import Bench
import HostSystem

let out = "bench/out"
private let historyDir = "bench/history"
private let historyHost = "sky1"
private let machineDescription = "Orange Pi 6 Plus (CIX Sky1), 12 CPUs"
/// Lines that aren't a measurement of the build: the firmware's time is the
/// counter's since the power-on, right only after one, and each run here is
/// a reset.
private let notJudged: Set<String> = ["boot.firmware"]
private let runner = ".claude/skills/board-run/board-run.sh"

/// One boot of `tree`'s image `esp` on the board, which says `says`: passed or
/// FAILED: its budgets, or nil if the run didn't pass (`skipFailed`: said, and
/// left out; else fatal).
private func boot(tree: String, label: String, index: Int, skipFailed: Bool = false, esp: String = "esp-board",
                  says: String = "board-test") -> [String: Reported]? {
  let image = "\(tree)/build/arm64/\(esp)"
  guard FileManager.default.fileExists(atPath: image) else { fail("no \(image)") }
  makeDirectory("\(out)/logs")
  let console = "\(out)/logs/\(label)-\(index).log"
  let log = "\(out)/logs/\(label)-\(index)-run.log"
  removeTree(console)
  removeTree(log)
  setenv("BOARD_TAG", "bench", 1)
  setenv("BOARD_PASS", "\(says): passed", 1)
  setenv("BOARD_FAIL", "\(says): FAILED", 1)
  let r = run([runner, image, console], log: log)
  let said = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
  if !r.ok || !said.contains("BOARDRUN DONE passed") {
    guard skipFailed else { fail("\(label) boot \(index) didn't pass; see \(log) and \(console)") }
    say("vx bench: \(label) boot \(index) didn't pass, left out; see \(log)")
    return nil
  }
  return parseBudgets((try? String(contentsOfFile: console, encoding: .utf8)) ?? "")
}

private func collect(tree: String, label: String, runs: Int, into values: inout [String: [Double]],
                     meta: inout [String: Reported], index: Int? = nil, skipFailed: Bool = false) {
  for i in index.map({ [$0] }) ?? Array(0..<runs) {
    guard let budgets = boot(tree: tree, label: label, index: i, skipFailed: skipFailed) else { continue }
    for (name, b) in budgets where !notJudged.contains(name) {
      values[name, default: []].append(b.value)
      meta[name] = b
    }
  }
}

func utcNow() -> String {
  var t = time(nil)
  var tm = tm()
  gmtime_r(&t, &tm)
  func two(_ v: Int32) -> String { v < 10 ? "0\(v)" : "\(v)" }
  return "\(tm.tm_year + 1900)-\(two(tm.tm_mon + 1))-\(two(tm.tm_mday))T\(two(tm.tm_hour)):\(two(tm.tm_min))Z"
}

func benchCommand(_ args: [String]) -> Bool {
  if args.first == "--zircon" { return zirconCompare(Array(args.dropFirst())) }
  var runs = 3
  var record = false, accept = false, enforce = false
  var compareRef: String?
  var i = 0
  while i < args.count {
    switch args[i] {
    case "--runs":
      i += 1
      guard i < args.count, let n = Int(args[i]), n >= 1 else { fail("--runs needs a number ≥ 1") }
      runs = n
    case "--record": record = true
    case "--accept": accept = true
    case "--enforce": enforce = true
    case "--compare":
      i += 1
      guard i < args.count else { fail("--compare needs a commit") }
      compareRef = args[i]
    default: fail("unknown option \(args[i])")
    }
    i += 1
  }
  guard FileManager.default.isExecutableFile(atPath: runner) else { fail("no \(runner): run from the repository's root") }
  guard step("arm64-board-image", ["cmake", "--build", "build/arm64", "--target", "esp-board"]) else { return false }
  if let compareRef { return compare(compareRef, runs: runs) }

  say("vx bench: \(runs) boots of the board image on the \(machineDescription)")
  var values: [String: [Double]] = [:]
  var meta: [String: Reported] = [:]
  collect(tree: ".", label: "this", runs: runs, into: &values, meta: &meta)

  // The idle desktop's memory, from its own image: once, as it moves little
  // from boot to boot. Its other lines are another image's and are left.
  guard step("arm64-idle-image", ["cmake", "--build", "build/arm64", "--target", "esp-board-idle"]) else { return false }
  say("vx bench: 1 boot of the idle desktop")
  let idle = boot(tree: ".", label: "idle", index: 0, esp: "esp-board-idle", says: "desktop-memory")
  guard let rss = idle?["desktop.rss"] else { fail("the idle desktop's boot reported no desktop.rss; see \(out)/logs/idle-0.log") }
  values["desktop.rss"] = [rss.value]
  meta["desktop.rss"] = rss

  let historyPath = "\(historyDir)/\(historyHost).tsv"
  let history = parseHistory((try? String(contentsOfFile: historyPath, encoding: .utf8)) ?? "")
  let sha = treeCommit()
  var judgements: [Judgement] = []
  for name in values.keys.sorted() {
    let b = meta[name]!
    var rule = Rule.for(name)
    rule.unit = b.unit
    rule.limit = b.limit
    var j = judge(name, seconds: median(values[name]!), history: history, rule: rule)
    j.target = b.target
    judgements.append(j)
  }
  let bad = judgements.contains { $0.verdict == .regressed || $0.verdict == .overLimit }
  let date = utcNow()
  var text = report(judgements, machine: machineDescription, commit: sha, date: date)
  text += "\nMedian of \(runs) boots (desktop.rss: one boot of the idle desktop). The serial console drops lines, so a budget may come from fewer.\n\n"
    + (enforce ? "Enforced: a regression or a missed limit fails.\n" : "Advisory: nothing fails.\n")
  makeDirectory(out)
  _ = try? text.write(toFile: "\(out)/report.md", atomically: true, encoding: .utf8)
  say(text)

  if record {
    if sha.hasSuffix("-dirty") && !accept {
      say("not recorded: the tree has uncommitted changes; record a commit.")
    } else if bad && !accept {
      say("not recorded: a budget regressed. Fix it, or re-decide with --accept (in the open).")
    } else {
      makeDirectory(historyDir)
      var lines = FileManager.default.fileExists(atPath: historyPath) ? ""
        : "# Budget history for the \(machineDescription). Appended by vx bench --record; values in seconds or the count.\n"
      for j in judgements { lines += Sample(date: date, commit: sha, name: j.name, seconds: j.seconds).line + "\n" }
      append(lines, to: historyPath)
      say("recorded in \(historyPath)")
    }
  }
  return !(enforce && bad)
}

func append(_ text: String, to path: String) {
  let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
  guard fd >= 0 else { fail("can't write \(path)") }
  let bytes = Array(text.utf8)
  _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
  close(fd)
}

/// A worktree of `ref` in bench/out/compare/<sha>, set up to build as this tree does (its
/// SwiftPM configuration and tier 1 toolchain, which git doesn't track): the commit's name
/// and the tree's path. vx bench --compare and vx icount --compare build it.
func compareWorktree(_ ref: String) -> (sha: String, tree: String)? {
  guard let sha = capture(["git", "rev-parse", "--short", ref]) else { fail("no such commit: \(ref)") }
  let tree = "\(out)/compare/\(sha)"
  if !FileManager.default.fileExists(atPath: tree) {
    makeDirectory("\(out)/compare")
    guard step("compare-worktree", ["git", "worktree", "add", "--detach", tree, sha]) else { return nil }
  }
  // This tree's SwiftPM configuration (its swift-syntax mirror), which git
  // doesn't track: without it, the worktree's build clones from GitHub, and
  // offline it waits for good.
  let config = ".swiftpm/configuration"
  if FileManager.default.fileExists(atPath: config) {
    makeDirectory("\(tree)/.swiftpm")
    try? FileManager.default.removeItem(atPath: "\(tree)/\(config)")
    do {
      try FileManager.default.copyItem(atPath: config, toPath: "\(tree)/\(config)")
    } catch {
      fail("can't copy \(config) to \(tree): \(error)")
    }
  }
  // This tree's tier 1 toolchain, also untracked: without it the other
  // tree builds without tier 1's programs (no /bin/cat), and its services
  // boot fails launch-test. Configured each time, as tier 1 is found then.
  let toolchain = ".cache/toolchain"
  if FileManager.default.fileExists(atPath: toolchain),
    !FileManager.default.fileExists(atPath: "\(tree)/\(toolchain)")
  {
    makeDirectory("\(tree)/.cache")
    let target = URL(fileURLWithPath: toolchain).resolvingSymlinksInPath().path
    do {
      try FileManager.default.createSymbolicLink(atPath: "\(tree)/\(toolchain)", withDestinationPath: target)
    } catch {
      fail("can't link \(toolchain) into \(tree): \(error)")
    }
  }
  return (sha, tree)
}

/// This tree against `ref`, boots alternating so both see the same machine.
private func compare(_ ref: String, runs: Int) -> Bool {
  guard let (sha, tree) = compareWorktree(ref) else { return false }
  say("vx bench: building \(sha) in \(tree)")
  guard step("compare-\(sha)-configure", ["cmake", "-S", tree, "--preset", "arm64"]),
    step("compare-\(sha)-build", ["cmake", "--build", "\(tree)/build/arm64", "--target", "esp-board"])
  else { return false }

  say("vx bench: \(runs) interleaved boots on the board, this tree (\(treeCommit())) and \(sha)")
  var here: [String: [Double]] = [:], there: [String: [Double]] = [:]
  var meta: [String: Reported] = [:]
  for i in 0..<runs {
    collect(tree: ".", label: "this", runs: runs, into: &here, meta: &meta, index: i, skipFailed: true)
    collect(tree: tree, label: sha, runs: runs, into: &there, meta: &meta, index: i, skipFailed: true)
  }
  var text = "# Comparison: this tree (\(treeCommit())) against \(sha)\n\n"
    + "Median of \(runs) interleaved boots, less any that didn't pass.\n\n"
    + "| Budget | This tree | \(sha) | Change | Spread here (min-max) |\n|---|---:|---:|---:|---|\n"
  for name in Set(here.keys).union(there.keys).sorted() {
    let show = { (v: Double) in Rule(tolerance: 0, floor: 0, window: 0, unit: meta[name]?.unit ?? .seconds).format(v) }
    let a = here[name].map { median($0) }, b = there[name].map { median($0) }
    let change = a.flatMap { a in b.flatMap { b in b > 0 ? "\(a >= b ? "+" : "")\(Int(((a - b) / b * 100).rounded()))%" : nil } } ?? "—"
    let spread = here[name].map { "\(show($0.min()!))-\(show($0.max()!))" } ?? "—"
    text += "| `\(name)` | \(a.map(show) ?? "—") | \(b.map(show) ?? "—") | \(change) | \(spread) |\n"
  }
  makeDirectory(out)
  _ = try? text.write(toFile: "\(out)/compare.md", atomically: true, encoding: .utf8)
  say(text)
  return true
}

