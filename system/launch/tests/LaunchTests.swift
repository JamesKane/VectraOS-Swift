// SPDX-License-Identifier: BSD-3-Clause

// The launcher (N0e): manifests and their errors, processes with only what
// their manifests grant (their Startup, D65), restarts and reconnecting,
// /srv. bin/launch-test checks the same natively.

import IPC
import Launch
import Node
import Testing

/// A program that serves a tree about itself (TreeService.swift).
let treeProgram = ProgramEntry { start in treeService(start) }

/// A program that exits at once with the code its argument gives.
let exiter = ProgramEntry { start in
  let args = start.args
  Process.exit(code: args.count > 1 ? Int64(args[1]) ?? 0 : 0)
}

/// A per-client service: each client's tree has `who`, the client's name
/// and its grants, as the launcher gave them; a grant `refuse` is
/// refused. Its own tree has `ctl` (`exit CODE`).
let perClient = ProgramEntry { start in
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    tree.service("clients") { (channel: consuming Handle) throws(Status) in
      try dispatcher.add(LaunchIPC.ClientsServer(channel: channel, impl: Clients(dispatcher: dispatcher)))
    }
    tree.text("ctl", read: { "" }, write: { (command: String) throws(NodeError) in
      if NodeIPC.same(command, "exit 3") { Process.exit(code: 3) }
      throw .invalid
    })
    guard let export = start.export() else { Process.exit(code: 98) }
    try tree.serve(export)
    try dispatcher.run()
  } catch {
    Process.exit(code: 99)
  }
}

struct Clients: LaunchIPC.ClientsHandler {
  let dispatcher: IPCDispatcher
  func open(client: String, grants: [String], node: consuming Handle) throws(LaunchIPC.ClientsError) {
    guard !grants.contains("refuse") else { throw .refused }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("who", read: { "\(client) [\(grants.joined(separator: "|"))]\n" })
    do throws(Status) { try tree.serve(node) } catch { throw .refused }
  }
}

/// What `recorder`s were written at their `dev/reboot`, each line its
/// service's first argument and the text.
final class Written: @unchecked Sendable {
  let lock = Lock()
  var lines: [String] = []
}
let written = Written()

/// A service with a `dev/reboot` that records what is written to it.
let recorder = ProgramEntry { start in
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    let name = start.args.count > 1 ? start.args[1] : "?"
    tree.directory("dev")
    tree.text("dev/reboot", read: { "" }, write: { (text: String) throws(NodeError) in
      written.lock.withLock { written.lines.append(name + ": " + text) }
    })
    guard let export = start.export() else { Process.exit(code: 98) }
    try tree.serve(export)
    try dispatcher.run()
  } catch {
    Process.exit(code: 99)
  }
}

let programs = [("tree", treeProgram), ("exiter", exiter), ("per-client", perClient), ("recorder", recorder)]

func launcher() throws -> Launcher { try Launcher(programs: programs, rootJob: try Job.root()) }

func read(_ l: Launcher, _ service: String, _ leaf: String) throws -> String {
  var root = try l.open(service)
  var c = try root.open(leaf)
  return try c.readText()
}

/// Waits until the launcher's status has `line`. The bound only catches a
/// hang: a loaded host (a build beside the tests) took over 3 s to report.
func waitFor(_ l: Launcher, _ line: String, ms: Int = 60_000) -> Bool {
  for _ in 0..<(ms / 5) {
    if l.status.split(separator: "\n").contains(where: { $0 == line }) { return true }
    sleep(until: Clock.monotonic() + 5_000_000)
  }
  return false
}

func launchError(_ files: [(String, String)]) -> String {
  do {
    let l = try launcher()
    defer { l.stop() }
    try l.start(files.map { (path: $0.0, text: $0.1) })
    return "started"
  } catch {
    return "\(error)"
  }
}

@Test func manifestsFailLoudlyWithTheirLine() {
  let ok = "service a\nprogram tree\nexport\n"
  #expect(launchError([("a.m", "service a\nprogram tree\nbogus 1\n")]) == "a.m:3: unknown directive 'bogus'")
  #expect(launchError([("a.m", "# comment\nprogram tree\n")]) == "a.m:2: 'service' must come first")
  #expect(launchError([("a.m", "service a\n")]) == "a.m: no 'program'")
  #expect(launchError([("a.m", "service a\nprogram tree\nrestart sometimes\n")])
    == "a.m:3: 'restart' takes never, on-failure or always")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport now\n")]) == "a.m:3: 'export' takes nothing, or 'per-client'")
  #expect(launchError([("a.m", "service a\nprogram tree\nmount data a\n")]) == "a.m:3: bad path 'data'")
  #expect(launchError([("a.m", "service a\nprogram tree\nmount /data a sideways\n")])
    == "a.m:3: unknown mount option 'sideways'")
  #expect(launchError([("a.m", "service a\nprogram nothing\n")]) == "a.m:2: no program 'nothing'")
  #expect(launchError([("a.m", ok), ("b.m", "service b\nprogram tree\n\nuse block\n")]) == "b.m:4: no service 'block'")
  #expect(launchError([("a.m", "service a\nprogram tree\n"), ("b.m", "service b\nprogram tree\nuse a\n")])
    == "b.m:3: service 'a' exports nothing")
  #expect(launchError([("a.m", ok), ("a2.m", "# again\nservice a\nprogram tree\n")])
    == "a2.m:2: service 'a' is also defined at a.m:1")
  #expect(launchError([("a.m", ok + "use b\n"), ("b.m", "service b\nprogram tree\nexport\nuse a\n")])
    == "a.m:1: services depend on each other: a → b → a")
  #expect(launchError([("a.m", "service a\nprogram tree\nseal\n")]) == "a.m:3: unknown directive 'seal'")
  #expect(launchError([("a.m", "service a\nprogram tree\nshutdown ctl\n")])
    == "a.m:3: 'shutdown' takes a file and what to write to it")
  #expect(launchError([("a.m", "service a\nprogram tree\nshutdown ctl exit 0\n")]) == "a.m:3: 'shutdown' needs 'export'")
}

@Test func shutdownLinesAreWrittenLastStartedFirstBeforeAnyServiceEnds() throws {
  let l = try launcher()
  try l.start([
    ("a.m", "service a\nprogram recorder\narg a\nexport\nshutdown dev/reboot quiesce\n"),
    ("b.m", "service b\nprogram recorder\narg b\nexport\nuse a\nshutdown dev/reboot quiesce now\n"),
    ("c.m", "service c\nprogram tree\nexport\n"),
  ])
  l.stop()
  // b uses a, so a started first and is asked last.
  // (Only a's and b's lines: another test's services write to the same record.)
  let lines = written.lock.withLock { written.lines }.filter { $0.hasPrefix("a: ") || $0.hasPrefix("b: ") }
  #expect(lines == ["b: quiesce now\n", "a: quiesce\n"])
}

@Test func aRestartTellsTheServicesLastStartedFirstThenAsksDevmgrOnce() throws {
  // Only fs's and devmgr's lines: another test's services write to the same record.
  func mine() -> [String] {
    written.lock.withLock { written.lines }.filter { $0.hasPrefix("fs: ") || $0.hasPrefix("devmgr: ") }
  }
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("devmgr.m", "service devmgr\nprogram recorder\narg devmgr\nexport\nshutdown dev/reboot quiesce\n"),
    ("fs.m", "service fs\nprogram recorder\narg fs\nexport\nuse devmgr\nshutdown dev/reboot sync\n"),
    ("bar.m", "service bar\nprogram tree\nexport\nmachine\n"),
  ])
  let before = mine().count
  #expect(throws: LaunchError.self) { try l.powerDown("explode") }
  #expect(mine().count == before)
  try l.powerDown("reboot")
  // fs uses devmgr, so it is told first (its volume committed while the
  // disk's driver runs), then devmgr quiesces, then the command.
  #expect(Array(mine().dropFirst(before)) == ["fs: sync\n", "devmgr: quiesce\n", "devmgr: reboot\n"])
  // One request: a second does nothing.
  try l.powerDown("poweroff")
  #expect(mine().count == before + 3)
}

@Test func machineIsAManifestGrantAndNotAServiceName() throws {
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\nmachine now\n")]) != "")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\nuse tree as machine\n")]) != "")
}

@Test func processesGetWhatTheirManifestsGrantAndNothingElse() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\narg hello there\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse a\narg /svc/a/status\n"),
    ("c.m", "service c\nprogram tree\nexport\n"),
    ("d.m", "service d  # mounts a's tree directly\nprogram tree\nexport\nmount /data a\narg /data/status\n"),
  ])
  #expect(try read(l, "a", "status") == "a hello there\n")
  #expect(try read(l, "b", "peer") == "a hello there\n")
  #expect(try read(l, "b", "ns") == "/env /svc\n")
  #expect(try read(l, "b", "svc") == "a\n")  // only what it uses
  #expect(try read(l, "c", "ns") == "/env\n")
  #expect(try read(l, "d", "peer") == "a hello there\n")
  #expect(try read(l, "d", "ns") == "/data /env\n")
  #expect(l.status == "a running restarts 0\nb running restarts 0\nc running restarts 0\nd running restarts 0\n")
}

@Test func mountsKeepTheirPlacesInAUnion() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\narg from-a\n"),
    ("b.m", "service b\nprogram tree\nexport\narg from-b\n"),
    ("u.m", "service u\nprogram tree\nexport\nmount /u a\nmount /u b before\narg /u/status\n"),
  ])
  #expect(try read(l, "u", "peer") == "b from-b\n")  // b's, mounted before a's
  #expect(try read(l, "u", "ns") == "/env /u\n")
}

/// An optional mount of a directory its service hasn't is left out, and
/// the service starts; one it has is mounted as any other.
@Test func anOptionalMountIsLeftOutWhenItsDirectoryIsnt() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\narg from-a\n"),
    ("u.m", "service u\nprogram tree\nexport\nmount /u a\nmount /v a/nothing before optional\narg /u/status\n"),
  ])
  #expect(try read(l, "u", "ns") == "/env /u\n")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\n"),
                       ("u.m", "service u\nprogram tree\nmount /v a/nothing\n")]) == "u.m:3: can't open 'a/nothing': not found")
}

/// An optional mount of a service the image hasn't is left out too, and
/// the service starts; without `optional` the image is refused.
@Test func anOptionalMountIsLeftOutWhenItsServiceIsnt() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\narg from-a\n"),
    ("u.m", "service u\nprogram tree\nexport\nmount /u a\nmount /v b/volume create optional\narg /u/status\n"),
  ])
  #expect(try read(l, "u", "ns") == "/env /u\n")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\n"),
                       ("u.m", "service u\nprogram tree\nmount /v b/volume\n")]) == "u.m:3: no service 'b'")
}

/// An ended service stays ended, whatever its restart policy, until it
/// is restarted.
@Test func anEndedServiceStaysEndedUntilRestarted() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([("a.m", "service a\nprogram tree\nexport\nrestart always\narg first\n")])
  #expect(try read(l, "a", "status") == "a first\n")
  try l.end("a")
  #expect(!waitFor(l, "a running restarts 1", ms: 300))
  #expect(l.status.split(separator: "\n").contains { $0.hasPrefix("a exited") })
  try l.restart("a")
  #expect(waitFor(l, "a running restarts 1"))
  #expect(try read(l, "a", "status") == "a first\n")
}

@Test func aRestartedServiceIsReachedAgainThroughSvc() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart always\narg first\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse a\narg /svc/a/status\n"),
  ])
  #expect(try read(l, "b", "peer") == "a first\n")
  var held = try l.open("a")
  var ctl = try held.open("ctl")
  _ = try? ctl.writeText("exit 3")  // the reply never comes: it has ended
  #expect(waitFor(l, "a running restarts 1"))
  // A channel to the old instance is closed; b's next open reaches the new one.
  var closed = false
  do throws(NodeIPC.NodeClient.Failure) { _ = try held.stat(fields: 0) } catch {
    if case .transport(.peerClosed) = error { closed = true }
  }
  #expect(closed)
  #expect(try read(l, "b", "peer") == "a first\n")
}

/// A mount's channel is to the instance that was running; when it
/// closes, the namespace reconnects through the launcher's forwarder to
/// the new one (PA_NS_RECONNECT).
@Test func aMountReconnectsWhenItsServiceRestarts() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart always\narg first\n"),
    ("b.m", "service b\nprogram tree\nexport\nmount /a a\narg /a/status\n"),
  ])
  #expect(try read(l, "b", "peer") == "a first\n")
  var held = try l.open("a")
  var ctl = try held.open("ctl")
  _ = try? ctl.writeText("exit 3")
  #expect(waitFor(l, "a running restarts 1"))
  #expect(try read(l, "b", "peer") == "a first\n")
  // And again: the forwarder follows each new instance.
  var again = try l.open("a")
  var ctl2 = try again.open("ctl")
  _ = try? ctl2.writeText("exit 3")
  #expect(waitFor(l, "a running restarts 2"))
  #expect(try read(l, "b", "peer") == "a first\n")
}

@Test func useAsNamesTheServiceInSvcAndFollowsItsRestarts() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart always\narg first\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse a as display\narg /svc/display/status\n"),
  ])
  #expect(try read(l, "b", "svc") == "display\n")
  #expect(try read(l, "b", "peer") == "a first\n")
  var held = try l.open("a")
  var ctl = try held.open("ctl")
  _ = try? ctl.writeText("exit 3")
  #expect(waitFor(l, "a running restarts 1"))
  #expect(try read(l, "b", "peer") == "a first\n")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\n"), ("b.m", "service b\nprogram tree\nuse a as\n")])
    == "b.m:3: 'use' takes a service, 'as NAME' and 'optional'")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\n"),
                       ("b.m", "service b\nprogram tree\nuse a\nuse a as a\n")]) == "b.m:4: a second /svc/a")
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\n"),
                       ("b.m", "service b\nprogram tree\nuse a as launcher\n")]) == "b.m:3: bad name 'launcher'")
}

/// ctl's `restart`: a running service is started again whatever its
/// policy, and so is one that has ended; neither counts against it.
@Test func restartStartsAServiceWhateverItsPolicy() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart never\narg first\n"),
    ("n.m", "service n\nprogram exiter\nrestart never\narg 0\n"),
  ])
  #expect(waitFor(l, "n exited 0 restarts 0"))
  var root = NodeIPC.NodeClient(channel: try l.controlChannel())
  var ctl = try root.open("ctl")
  try ctl.writeText("restart a\n")  // as echo writes it
  #expect(waitFor(l, "a running restarts 1"))
  #expect(try read(l, "a", "status") == "a first\n")
  try ctl.writeText("restart n")
  #expect(waitFor(l, "n exited 0 restarts 1"))
  #expect(throws: NodeIPC.NodeClient.Failure.self) { try ctl.writeText("restart nobody") }
}

/// Push and run: a pushed build of a program is started before bootfs's,
/// and the status says so; without one, bootfs's again.
@Test func aPushedBuildIsStartedBeforeBootfss() throws {
  let l = try launcher()
  defer { l.stop() }
  let pushedTree = ProgramEntry { start in
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { "the pushed build\n" })
      guard let export = start.export() else { Process.exit(code: 98) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 99)
    }
  }
  let pushing = Locked(false)
  l.pushed = { name in pushing.withLock { $0 } && name == "tree" ? pushedTree : nil }
  try l.start([("a.m", "service a\nprogram tree\nexport\narg first\n")])
  #expect(try read(l, "a", "status") == "a first\n")
  pushing.withLock { $0 = true }
  try l.restart("a")
  #expect(waitFor(l, "a running restarts 1 pushed"))
  #expect(try read(l, "a", "status") == "the pushed build\n")
  pushing.withLock { $0 = false }
  try l.restart("a")
  #expect(waitFor(l, "a running restarts 2"))
  #expect(try read(l, "a", "status") == "a first\n")
}

@Test func theLauncherDirectiveGrantsItsTreeAndKills() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart on-failure\n"),
    ("b.m", "service b\nprogram tree\nexport\nlauncher\narg /svc/launcher/status\n"),
  ])
  #expect(try read(l, "b", "svc") == "launcher\n")
  #expect(try read(l, "b", "peer") == "a running restarts 0\nb running restarts 0\n")
  // The launcher's ctl, as b reaches it: `kill` ends a as a crash would.
  var root = NodeIPC.NodeClient(channel: try l.controlChannel())
  var ctl = try root.open("ctl")
  try ctl.writeText("kill a")
  #expect(waitFor(l, "a running restarts 1"))
  var bad = false
  do throws(NodeIPC.NodeClient.Failure) { try ctl.writeText("kill nobody") } catch { bad = true }
  #expect(bad)
}

@Test func restartPoliciesAreFollowed() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("n.m", "service n\nprogram exiter\nrestart never\narg 3\n"),
    ("z.m", "service z\nprogram exiter\nrestart on-failure\narg 0\n"),
    ("f.m", "service f\nprogram exiter\nrestart on-failure\narg 4\n"),
  ])
  #expect(waitFor(l, "n exited 3 restarts 0"))
  #expect(waitFor(l, "z exited 0 restarts 0"))
  // A service that fails at once, again and again, is given up on.
  #expect(waitFor(l, "f failed (restarted 5 times in 30 s) restarts \(Launcher.maxRestarts)"))
}

@Test func programsFindEachOtherOnSrv() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("p.m", "service p\nprogram tree\nexport\nsrv\n"),
    ("q.m", "service q\nprogram tree\nexport\nsrv\narg /srv/editor/status\n"),
  ])
  var p = try l.open("p")
  var ctl = try p.open("ctl")
  try ctl.writeText("post editor")
  #expect(try read(l, "q", "peer") == "p\n")
  #expect(try read(l, "q", "ns") == "/env /srv\n")
}

/// `resource`, `programs` and `bootdata` (M3g) grant only what the
/// launcher was allowed: hosted it has none unless a test gives it a
/// stand-in.
@Test func hardwareGrantsNeedTheLaunchersOwn() throws {
  #expect(launchError([("d.m", "service d\nprogram tree\nresource mmio\nexport\n")])
    == "d.m:3: no 'mmio' resource to grant")
  #expect(launchError([("d.m", "service d\nprogram tree\nexport\nprograms\n")]) == "d.m:4: no bootfs to grant")
  #expect(launchError([("d.m", "service d\nprogram tree\nbootdata\n")]) == "d.m:3: no boot data to grant")
  let l = try launcher()
  defer { l.stop() }
  l.allow(resource: .mmio, try Counter.create())
  l.allow(bootfs: try VMO.create(size: 4096))
  l.allow(bootData: try VMO.create(size: 4096))
  try l.start([(path: "d.m", text: "service d\nprogram tree\nresource mmio\nprograms\nbootdata\nexport\n")])
  #expect(waitFor(l, "d running restarts 0"))
}

/// `tracing` grants the system resource's tracing range, which the
/// launcher must have been allowed.
@Test func tracingNeedsTheLaunchersOwn() throws {
  #expect(launchError([("p.m", "service p\nprogram tree\ntracing\n")]) == "p.m:3: no tracing resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\ntracing now\n")]) == "p.m:3: 'tracing' takes 0 arguments")
  let l = try launcher()
  defer { l.stop() }
  l.allow(tracing: try Counter.create())
  try l.start([(path: "p.m", text: "service p\nprogram tree\ntracing\nexport\n")])
  #expect(waitFor(l, "p running restarts 0"))
}

/// `info` grants the system resource's INFO range (D114), which the
/// launcher must have been allowed.
@Test func infoNeedsTheLaunchersOwn() throws {
  #expect(launchError([("p.m", "service p\nprogram tree\ninfo\n")]) == "p.m:3: no info resource to grant")
  let l = try launcher()
  defer { l.stop() }
  l.allow(info: try Counter.create())
  try l.start([(path: "p.m", text: "service p\nprogram tree\ninfo\nexport\n")])
  #expect(waitFor(l, "p running restarts 0"))
}

/// `profile` and `gpupriority` (D198) each grant their own range of the system resource, which the launcher must have been
/// allowed; a manifest that says one doesn't get the other.
@Test func profileAndGPUPriorityAreEachTheLaunchersOwn() throws {
  #expect(launchError([("p.m", "service p\nprogram tree\nprofile\n")]) == "p.m:3: no profile resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\ngpupriority\n")]) == "p.m:3: no GPU priority resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\ngpupriority now\n")]) == "p.m:3: 'gpupriority' takes 0 arguments")
  // The audio service's grant: the profile range alone. With no GPU priority range allowed, `profile` starts and
  // `gpupriority` is still refused.
  let l = try launcher()
  defer { l.stop() }
  l.allow(profile: try Counter.create())
  try l.start([(path: "p.m", text: "service p\nprogram tree\nprofile\nexport\n")])
  #expect(waitFor(l, "p running restarts 0"))
  #expect(launchError([("q.m", "service q\nprogram tree\ngpupriority\n")]) == "q.m:3: no GPU priority resource to grant")
}

/// `power`, `iommu` and `msi` (D201) each grant their own range of the system resource, which the launcher must have been
/// allowed; one allowed doesn't make another's directive start, and each takes no argument.
@Test func powerIOMMUAndMSIAreEachTheLaunchersOwn() throws {
  #expect(launchError([("p.m", "service p\nprogram tree\npower\n")]) == "p.m:3: no power resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\niommu\n")]) == "p.m:3: no IOMMU resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\nmsi\n")]) == "p.m:3: no MSI resource to grant")
  #expect(launchError([("p.m", "service p\nprogram tree\npower now\n")]) == "p.m:3: 'power' takes 0 arguments")
  let l = try launcher()
  defer { l.stop() }
  l.allow(power: try Counter.create())
  try l.start([(path: "p.m", text: "service p\nprogram tree\npower\nexport\n")])
  #expect(waitFor(l, "p running restarts 0"))
  // With only the power range allowed, `iommu` and `msi` are still refused.
  #expect(launchError([("q.m", "service q\nprogram tree\niommu\n")]) == "q.m:3: no IOMMU resource to grant")
  #expect(launchError([("q.m", "service q\nprogram tree\nmsi\n")]) == "q.m:3: no MSI resource to grant")
}

/// An app on the volume may say none of them.
@Test func anAppOnTheVolumeMayNotAskForPowerIOMMUOrMSI() throws {
  for directive in ["power", "iommu", "msi"] {
    let m = try Manifest(file: "apps/a/manifest", text: "service a\nprogram tree\nexport\napp A\n\(directive)\n")
    #expect(m.volumeProblem(app: "a").map { "\($0)" } == "apps/a/manifest:5: '\(directive)' isn't allowed in an app on the volume")
  }
}

/// An app on the volume may say neither (they stay with bootfs's manifests).
@Test func anAppOnTheVolumeMayNotAskForTheProfileOrGPURange() throws {
  for directive in ["profile", "gpupriority"] {
    let e = launchError([("a.m", "service a\nprogram tree\napp a\n\(directive)\n")])
    #expect(e != "started")
  }
}

/// Apps (D114): not started at boot, listed in `apps`, started by ctl's
/// `start` (once, however often asked); nothing may `use` one, and
/// `preferences` needs `app`.
@Test func anAppStartsWhenAsked() throws {
  #expect(launchError([("a.m", "service a\nprogram tree\nexport\napp Ed\n"), ("b.m", "service b\nprogram tree\nuse a\n")])
    == "b.m:3: service 'a' is an app, started only when asked")
  #expect(launchError([("a.m", "service a\nprogram tree\npreferences\n")]) == "a.m:3: 'preferences' needs 'app'")
  #expect(launchError([("a.m", "service a\nprogram tree\napp\n")]) == "a.m:3: 'app' needs a name")
  #expect(launchError([("a.m", "service a\nprogram tree\ntest\n")]) == "a.m:3: 'test' needs 'app'")
  #expect(launchError([("a.m", "service a\nprogram tree\napp A\npreferences\ntest\n")])
    == "a.m:5: 'test' and 'preferences' are both kinds of app: one")
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("ed.m", "service ed\nprogram tree\nexport\napp Text Editor\n"),
    ("mouse.m", "service mouse\nprogram tree\nexport\napp Mouse\npreferences\n"),
    ("bench.m", "service bench\nprogram tree\nexport\napp Bench\ntest\n"),
    ("c.m", "service c\nprogram tree\nexport\nlauncher\n"),
  ])
  #expect(waitFor(l, "ed stopped restarts 0"))
  #expect(l.apps == "ed\tText Editor\tstopped\tapp\nmouse\tMouse\tstopped\tpreferences\nbench\tBench\tstopped\ttest\n")
  var control = NodeIPC.NodeClient(channel: try l.controlChannel())
  #expect(try control.readText("apps") == l.apps)
  try control.write("ctl", offset: 0, Array("start ed\n".utf8))
  try control.write("ctl", offset: 0, Array("start ed\n".utf8))
  #expect(waitFor(l, "ed running restarts 0"))
  #expect(l.apps.hasPrefix("ed\tText Editor\trunning\tapp\n"))
  // A test app is started when asked, like any other.
  try control.write("ctl", offset: 0, Array("start bench\n".utf8))
  #expect(waitFor(l, "bench running restarts 0"))
  #expect(try read(l, "ed", "status") != "")
  // Not an app: refused.
  #expect(throws: (any Error).self) { try control.write("ctl", offset: 0, Array("start c\n".utf8)) }
}

/// `icon FILE` (manifest(6)): one plain file name, once; listed in `apps` after an empty field, with the
/// file's place in bootfs; a service that is no app but has one is listed too, as a `service`.
@Test func anIconIsListedWithItsApp() throws {
  let base = "service a\nprogram tree\nexport\napp A\n"
  #expect(launchError([("a.m", base + "icon\n")]) == "a.m:5: 'icon' takes 1 argument")
  #expect(launchError([("a.m", base + "icon a.icon b.icon\n")]) == "a.m:5: 'icon' takes 1 argument")
  #expect(launchError([("a.m", base + "icon a.icon\nicon b.icon\n")]) == "a.m:6: a second 'icon'")
  for bad in ["..", ".", ".hidden", "x/y.icon", "/lib/icons/a.icon", "../a.icon"] {
    #expect(launchError([("a.m", base + "icon \(bad)\n")]) == "a.m:5: bad icon file '\(bad)'", "\(bad)")
  }
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("ed.m", "service ed\nprogram tree\nexport\napp Text Editor\nicon ed.icon\n"),
    ("mouse.m", "service mouse\nprogram tree\nexport\napp Mouse\npreferences\nicon prefs.icon\n"),
    ("plain.m", "service plain\nprogram tree\nexport\napp Plain\n"),
    ("tracker.m", "service tracker\nprogram tree\nexport\nicon folder.icon\nrestart on-failure\n"),
    ("quiet.m", "service quiet\nprogram tree\nexport\n"),
  ])
  #expect(waitFor(l, "ed stopped restarts 0"))
  let lines = l.apps.split(separator: "\n").map(String.init)
  #expect(lines.contains("ed\tText Editor\tstopped\tapp\t\t/lib/icons/ed.icon"))
  #expect(lines.contains("mouse\tMouse\tstopped\tpreferences\t\t/lib/icons/prefs.icon"))
  // None: no more fields.
  #expect(lines.contains("plain\tPlain\tstopped\tapp"))
  // Not an app: its own line, of its kind, once it runs too; and the quiet one, nothing.
  #expect(lines.contains { $0.hasPrefix("tracker\ttracker\t") && $0.hasSuffix("\tservice\t\t/lib/icons/folder.icon") })
  #expect(!lines.contains { $0.hasPrefix("quiet\t") })
  var control = NodeIPC.NodeClient(channel: try l.controlChannel())
  #expect(try control.readText("apps") == l.apps)
  // It is no app: it can't be started as one.
  #expect(throws: (any Error).self) { try control.write("ctl", offset: 0, Array("start tracker\n".utf8)) }
}

/// `early` services start before the rest, whatever the files' order.
@Test func earlyServicesStartFirst() throws {
  let manifests = try [("a.m", "service a\nprogram tree\nexport\n"), ("b.m", "service b\nprogram tree\nuse a\n"),
                       ("c.m", "service c\nprogram tree\nearly\n")].map { try Manifest(file: $0.0, text: $0.1) }
  #expect(try launchOrder(manifests, programs: ["tree"]).map { $0.service } == ["c", "a", "b"])
}

/// `notegroup` makes a service's job under another's, which starts first
/// (the console's shell in kbdfs's group): one service named, not itself.
@Test func aNoteGroupIsAnotherServicesJob() throws {
  let manifests = try [("s.m", "service s\nprogram tree\nnotegroup k\n"), ("k.m", "service k\nprogram tree\n")]
    .map { try Manifest(file: $0.0, text: $0.1) }
  #expect(try launchOrder(manifests, programs: ["tree"]).map { $0.service } == ["k", "s"])
  #expect(launchError([("s.m", "service s\nprogram tree\nnotegroup k\n")]) == "s.m:3: no service 'k'")
  #expect(launchError([("s.m", "service s\nprogram tree\nnotegroup s\n")])
    == "s.m:3: 'notegroup' names the service itself")
  #expect(launchError([("s.m", "service s\nprogram tree\nnotegroup\n")]) == "s.m:3: 'notegroup' takes 1 argument")
  let l = try launcher()
  defer { l.stop() }
  try l.start([(path: "s.m", text: "service s\nprogram tree\nexport\nnotegroup k\n"),
               (path: "k.m", text: "service k\nprogram tree\nexport\n")])
  #expect(waitFor(l, "s running restarts 0") && waitFor(l, "k running restarts 0"))
}

/// The UTC page (D48): every process is given it to read, and one whose
/// manifest says `clock` writable too; a launcher without one refuses
/// `clock`.
@Test func everyProcessReadsUTCAndClockWritesIt() throws {
  #expect(launchError([("t.m", "service t\nprogram tree\nclock\n")]) == "t.m:3: no UTC page to grant")
  let l = try launcher()
  defer { l.stop() }
  l.allow(utcPage: try VMO.create(size: 4096))
  try l.start([
    ("t.m", "service t\nprogram tree\nexport\nclock\n"),
    ("a.m", "service a\nprogram tree\nexport\n"),
  ])
  #expect(try read(l, "t", "utc") == "read write\n")
  #expect(try read(l, "a", "utc") == "read\n")
  // Without a page, nothing.
  let bare = try launcher()
  defer { bare.stop() }
  try bare.start([("a.m", "service a\nprogram tree\nexport\n")])
  #expect(try read(bare, "a", "utc") == "\n")
}

/// The environment (D81): each service's /env from its manifest's `env`
/// lines, a group of its own; `use env`'s /svc/env/new makes another, and
/// a group goes when its last channel closes; `env` is the launcher's.
@Test func everyServiceHasItsOwnEnvironment() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nenv GREETING=hello\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse env\n"),
  ])
  #expect(try read(l, "a", "env") == "hello\n")
  #expect(try read(l, "b", "env") == "none\n")  // its own group, not a's
  #expect(try read(l, "b", "newenv") == "one|two|\n")
  #expect(try read(l, "a", "newenv") == "no /svc/env\n")  // not granted
  // Each service's group, and the one newenv made has gone with its channels.
  let deadline = Clock.monotonic() + 2_000_000_000
  while l.env.count != 2 && Clock.monotonic() < deadline { sleep(until: Clock.monotonic() + 5_000_000) }
  #expect(l.env.count == 2)
  #expect(launchError([("e.m", "service env\nprogram tree\n")]) == "e.m:1: 'env' is the launcher's, not a service")
  #expect(launchError([("f.m", "service f\nprogram tree\nmount /e env\n")]) == "f.m:3: env is granted with `use env`")
}

@Test func aPerClientServiceKnowsWhoUsesIt() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("p.m", "service p\nprogram per-client\nexport per-client\nrestart always\n"),
    ("a.m", "service a\nprogram tree\nexport\nuse p\ngrant p admin\ngrant p proto=noise-ik\narg /svc/p/who\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse p as keys\narg /svc/keys/who\n"),
  ])
  #expect(try read(l, "a", "peer") == "a [admin|proto=noise-ik]\n")
  #expect(try read(l, "b", "peer") == "b []\n")
  // Restarted, it's opened again for each.
  var root = try l.open("p")
  var ctl = try root.open("ctl")
  _ = try? ctl.writeText("exit 3")
  #expect(waitFor(l, "p running restarts 1"))
  #expect(try read(l, "a", "peer") == "a [admin|proto=noise-ik]\n")
}

@Test func anOptionalUseIsLeftOutWithoutItsService() throws {
  // In an image without p, a's use of it and its grants are left out; b's
  // is there where p refuses it.
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nuse p optional\ngrant p prompt\n"),
    ("q.m", "service q\nprogram per-client\nexport per-client\n"),
    ("b.m", "service b\nprogram tree\nexport\nuse q as keys optional\ngrant q refuse\n"),
  ])
  #expect(try read(l, "a", "svc") == "\n")
  #expect(try read(l, "b", "svc") == "\n")
  // Where p is, it's used as any other.
  let k = try launcher()
  defer { k.stop() }
  try k.start([
    ("p.m", "service p\nprogram per-client\nexport per-client\n"),
    ("a.m", "service a\nprogram tree\nexport\nuse p optional\ngrant p prompt\narg /svc/p/who\n"),
  ])
  #expect(try read(k, "a", "peer") == "a [prompt]\n")
  #expect(launchError([("a.m", "service a\nprogram tree\nuse p optional as q\n")])
            == "a.m:3: 'use' takes a service, 'as NAME' and 'optional'")
}

@Test func perClientGrantsFailLoudly() {
  let p = ("p.m", "service p\nprogram per-client\nexport per-client\n")
  #expect(launchError([p, ("a.m", "service a\nprogram tree\nmount /keys p\n")])
            == "a.m:3: service 'p' serves each client its own tree: 'use' it")
  #expect(launchError([p, ("a.m", "service a\nprogram tree\ngrant p admin\n")])
            == "a.m:3: 'grant p' without 'use p'")
  #expect(launchError([("q.m", "service q\nprogram tree\nexport\n"), ("a.m", "service a\nprogram tree\nuse q\ngrant q admin\n")])
            == "a.m:4: service 'q' doesn't serve each client its own tree")
  #expect(launchError([p, ("a.m", "service a\nprogram tree\nuse p\ngrant p refuse\n")])
            == "a.m:3: service 'p' refused this service's tree")
  #expect(launchError([("q.m", "service q\nprogram tree\nexport private\n")])
            == "q.m:3: 'export' takes nothing, or 'per-client'")
}

/// A service whose restart failed for a service it uses that was down
/// (cpu, whose net ended with it) is tried again when that one starts.
@Test func aRestartThatFailedForAServiceDownIsTriedWhenItStarts() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart never\narg first\n"),
    ("b.m", "service b\nprogram tree\nexport\nmount /a a\nrestart always\narg /a/status\n"),
  ])
  var a = try l.open("a")
  var actl = try a.open("ctl")
  _ = try? actl.writeText("exit 3")
  #expect(waitFor(l, "a exited 3 restarts 0"))
  var b = try l.open("b")
  var bctl = try b.open("ctl")
  _ = try? bctl.writeText("exit 3")
  // Its restart can't open /a: it waits.
  sleep(until: Clock.monotonic() + 100_000_000)
  #expect(!l.status.split(separator: "\n").contains { $0 == "b running restarts 1" })
  try l.restart("a")
  #expect(waitFor(l, "a running restarts 1"))
  #expect(waitFor(l, "b running restarts 1"))
  #expect(try read(l, "b", "peer") == "a first\n")
}

/// `reload` grants a VMEX range (hot reload, D122), which only images that
/// push give the launcher.
@Test func reloadNeedsTheLaunchersOwn() throws {
  #expect(launchError([("p.m", "service p\nprogram tree\nreload\n")])
    == "p.m:3: no VMEX resource to grant (only images that push have one)")
  let l = try launcher()
  defer { l.stop() }
  l.allow(reload: try Counter.create())
  try l.start([(path: "p.m", text: "service p\nprogram tree\nreload\nexport\n")])
  #expect(waitFor(l, "p running restarts 0"))
}

/// `croi.log=` (D209): a default level and a level per component; the last item that names a program
/// wins, else the last bare level, else nothing (the floor's default applies). What isn't a level is ignored.
@Test func theLogLevelAProgramGets() {
  #expect(LogSpec.level(in: [], for: "vpu") == nil)
  #expect(LogSpec.level(in: ["info"], for: "vpu") == "info")
  #expect(LogSpec.level(in: ["info,vpu=debug,kernel=trace"], for: "vpu") == "debug")
  #expect(LogSpec.level(in: ["info,vpu=debug,kernel=trace"], for: "devmgr") == "info")
  #expect(LogSpec.level(in: ["vpu=debug"], for: "devmgr") == nil)
  #expect(LogSpec.level(in: ["debug", "vpu=error,vpu=warning"], for: "vpu") == "warning")
  #expect(LogSpec.level(in: ["warning,error"], for: "x") == "error")
  // A name that merely starts with another's is not it; junk is ignored.
  #expect(LogSpec.level(in: ["vpu=debug"], for: "vpu-test") == nil)
  #expect(LogSpec.level(in: ["loud,vpu=loud,=debug,vpu=,debug=info"], for: "vpu") == nil)
  #expect(LogSpec.level(in: ["kernel=trace"], for: "launcher") == nil)
  // A program's name names its services; a service's own name beats it, and it beats the default.
  #expect(LogSpec.level(in: ["scmi=debug"], for: "scmi-acpi-_SB_.SCMI", program: "scmi") == "debug")
  #expect(LogSpec.level(in: ["x=error,scmi=debug,x-1=trace,error"], for: "x-1", program: "scmi") == "trace")
  #expect(LogSpec.level(in: ["warning,scmi=debug"], for: "x-1", program: "scmi") == "debug")
  #expect(LogSpec.level(in: ["vpu=debug"], for: "vpu-test", program: "vpu-test") == nil)
  #expect(LogSpec.specs(in: ["LOG=info", "croi.log=a=debug", "croi.logx=1", "croi.log=trace"]) == ["a=debug", "trace"])
  #expect(LogSpec.level(in: ["trace,x=error"], for: "board-test") == "trace")
  #expect(LogSpec.severity(of: "trace") == 0x10 && LogSpec.severity(of: "info") == 0x30
    && LogSpec.severity(of: "error") == 0x50)
  #expect(LogSpec.severity(of: "loud") == nil)
}

/// The launcher gives a program its level in its environment as `LOG` (none without a `croi.log=`), and
/// `log.pace=on` always.
@Test func theLauncherGivesAProgramItsLogLevel() throws {
  let l = try launcher()
  defer { l.stop() }
  l.logSpecs = ["info,b=debug"]
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\n"),
    ("b.m", "service b\nprogram tree\nexport\n"),
  ])
  #expect(try read(l, "a", "log") == "LOG=info log.pace=on\n")
  #expect(try read(l, "b", "log") == "LOG=debug log.pace=on\n")
  l.allow(bootfs: try VMO.create(size: 4096))
  // Only a program with `programs`, which may start others, is handed the list.
  try l.start([("c.m", "service c\nprogram tree\nprograms\nexport\n")])
  #expect(try read(l, "c", "log") == "LOG=info log.pace=on croi.log=info,b=debug\n")
  let bare = try launcher()
  defer { bare.stop() }
  try bare.start([("a.m", "service a\nprogram tree\nexport\n")])
  #expect(try read(bare, "a", "log") == "log.pace=on\n")
}

/// `stop` sees every service end before it returns, and says each end its own kill made as detail.
@Test func stopSeesEveryServiceEnd() throws {
  let l = try launcher()
  let said = Lock()
  nonisolated(unsafe) var ends: [String] = []
  nonisolated(unsafe) var loud: [String] = []
  l.log = { line in said.withLock { loud.append(line) } }
  l.detail = { line in said.withLock { ends.append(line) } }
  let names = (0..<12).map { "s\($0)" }
  try l.start(names.map { ("\($0).m", "service \($0)\nprogram tree\nexport\n") })
  l.stop()
  #expect(said.withLock { ends.count } == names.count, "\(ends)")
  #expect(names.allSatisfy { name in said.withLock { ends.contains { $0.hasPrefix(name + " exited ") } } })
  #expect(said.withLock { loud.filter { $0.contains(" exited ") } }.isEmpty, "\(loud)")
}
