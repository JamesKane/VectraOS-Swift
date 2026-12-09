// SPDX-License-Identifier: BSD-3-Clause

// Launcher manifests (architecture §3, §5): line-based text in the style of
// Plan 9's namespace files. One directive a line; `#` starts a comment.
//
//     service fs              # first: the service's name
//     program fs              # what runs (natively bootfs's bin/NAME; hosted, a registered program)
//     arg --cache 64          # arguments, in order
//     env NAME=value          # a variable of its /env (D81)
//     export                  # it serves a Node tree others may use
//     export per-client       # it serves each client its own tree, through its `clients` node (LaunchIPC.Clients)
//     grant factotum proto=noise-ik   # words for a per-client service's tree of this one (each line one grant)
//     use block               # granted at /svc/block
//     use radharc-1 as display   # granted at /svc/display
//     use env                 # /svc/env, the launcher's: its `new` makes an environment group
//     mount /data fs/data/me after create   # PATH SERVICE[/SUB] [before|after] [create]
//     srv                     # the session board, at /srv
//     restart on-failure      # never (the default), on-failure or always
//     early                   # started before every service not marked early
//     notegroup kbdfs         # its job under kbdfs's: in its note group (the console's shell)
//     resource mmio           # a kind of hardware: mmio, irq, ioport, smc or system
//     programs                # it starts programs from bootfs, in a job under its own
//     jobs                    # the launcher's job, holding every service and what each starts (proc's, D79)
//     tracing                 # the kernel's trace and samples: the system resource's tracing range (proc's, D102)
//     info                    # the CPUs' counts: the system resource's INFO range (proc's /proc/cpu, D114)
//     profile                 # scheduling profiles: the system resource's profile range (the latch's and the mixer's deadlines)
//     gpupriority             # the right to GPU groups of high and realtime priority: its own range of the system resource (D198)
//     power                   # power control, the crash log and the test panic: the system resource's power range (crashd's, devmgr's)
//     iommu                   # the IOMMUs: the system resource's IOMMU range (devmgr's)
//     msi                     # MSI allocation: the system resource's MSI range (devmgr's)
//     reload                  # it hot reloads its own code: VMEX alone, in images that push (D122)
//     hot [DIR]               # an app on the volume: its DIR (default hot) of images, at /svc/hot, made runnable by the launcher for hot reload (D195)
//     bootdata                # firmware's boot data (croi's ZBI items: RSDP, framebuffer, memory)
//     debuglog                # the debuglog's ring and its doorbell, to read (D38; the console's)
//     libraries               # it loads shared objects (dlopen) from bootfs's lib/ (M5k)
//     bootfs                  # the boot image itself, read only (the bootfs service, which serves it)
//     launcher                # the launcher's tree at /svc/launcher: status, memory, apps, and ctl (`kill`,
//                             # `restart` and `start SERVICE`)
//     clock                   # it sets UTC: the UTC page, writable (the time service, D48)
//     app Tracker             # an app (D114): not started at boot; started by ctl's `start`, listed in `apps`
//                             # by this name
//     preferences             # an app that's a preference app (Deskbar's Preferences submenu, as Be's)
//     test                    # an app that's a test or a benchmark: not in Deskbar's menu, still started by `start`
//     icon folder.icon        # its icon file: bootfs's lib/icons/NAME, or the volume's apps/SERVICE/NAME; listed in `apps`
//     shutdown dev/reboot quiesce   # at the launcher's stop, before any service ends: TEXT written to FILE
//                             # in its own tree, waited for (5 s at most); devmgr's quiesces the devices
//
// Every process is given the UTC page to read (D48), if the launcher has
// one; `clock` gives it writable too.
// `resource`, `programs` and `bootdata` are what devmgr is given (M3g,
// M3h): the launcher's own ranged root resource of the kind, bootfs with a
// job, so that it can start driver hosts, and the boot data. A launcher
// that has none to give refuses them.
//
// Not lifted yet (V2): `seal`, scripting (D65) and Tracker's add-ons.
//
// Its lines are directives (Directives, D86): anything wrong stops the
// launch with its file and line.
//
// Names and words are compared as bytes (`NodeIPC.same`): String's `==`
// and `split` need Unicode tables tier 0 lacks.

import Directives
import Node
import Sys

/// A manifest error, with where it is.
public struct LaunchError: Error, Equatable, CustomStringConvertible, Sendable {
  /// Why a request was refused, for the control file to say it as Node
  /// does: a name or a manifest that is wrong, a file or an app that isn't
  /// there, or a request nothing here permits.
  public enum Kind: Sendable { case other, invalid, notFound, denied }

  public let description: String
  public let kind: Kind
  public init(_ description: String, kind: Kind = .other) {
    self.description = description
    self.kind = kind
  }

  public static func == (a: LaunchError, b: LaunchError) -> Bool { NodeIPC.same(a.description, b.description) }
}

public enum RestartPolicy: Sendable {
  case never
  case onFailure
  case always
}

/// Whether `s` is `literal`, as bytes.
func `is`(_ s: String, _ literal: StaticString) -> Bool {
  unsafe s.utf8.elementsEqual(UnsafeBufferPointer(start: literal.utf8Start, count: literal.utf8CodeUnitCount))
}

public struct Manifest: Sendable {
  /// A grant of a service's tree: `use` (at /svc/NAME, reconnected after a
  /// restart) or `mount` (anywhere, a direct channel).
  public struct Grant: Sendable {
    public var path: String
    public var service: String
    /// `use`: its name in /svc (the service's, or `as NAME`).
    public var name: String
    public var subpath: [String]
    public var placement: Namespace.Placement
    public var create: Bool
    /// `use`: through the process's /svc.
    public var viaSvc: Bool
    public var line: Int
    /// `mount ... optional`: left out, said so, if the service has no such
    /// directory (the volume's manual before one is put there), or the
    /// image has no such service (fs, on a board with no disk). `use ...
    /// optional`: left out, said so, if the image has no such service or
    /// it isn't running (Radharc's prompt, only in the desktop's images).
    public var optional = false
  }

  public var file: String
  public var service = ""
  public var program = ""
  public var programLine = 0
  public var args: [String] = []
  public var environment: [String] = []
  public var exports = false
  /// `export per-client`: others reach it only through trees it serves
  /// each of them (LaunchIPC.Clients).
  public var perClient = false
  /// `grant SERVICE WORDS`: what this service asks of a per-client
  /// service it uses, a line each.
  public var grantLines: [(service: String, words: String, line: Int)] = []
  public var grants: [Grant] = []
  public var srv = false
  public var restart = RestartPolicy.never
  /// `resource` lines: the kinds of hardware granted.
  public var resources: [(kind: ResourceKind, line: Int)] = []
  /// `programs`: its line, or 0.
  public var programsLine = 0
  /// `jobs`: its line, or 0.
  public var jobsLine = 0
  /// `tracing`: its line, or 0.
  public var tracingLine = 0
  /// `info`: its line, or 0.
  public var infoLine = 0
  /// `profile`: its line, or 0.
  public var profileLine = 0
  /// `gpupriority`: its line, or 0.
  public var gpuPriorityLine = 0
  /// `power`, `iommu` and `msi`: their lines, or 0.
  public var powerLine = 0
  public var cpuControlLine = 0
  public var iommuLine = 0
  public var msiLine = 0
  /// `reload`: its line, or 0.
  public var reloadLine = 0
  /// `hot [DIR]`: its line, or 0, and the directory of the app's own directory.
  public var hotLine = 0
  public var hotDirectory = "hot"
  /// `app NAME`: an app (D114, Deskbar's menu), by this name; started on
  /// request, not at boot.
  public var app: String? = nil
  /// `preferences`: the app is a preference app.
  public var preferences = false
  public var preferencesLine = 0
  /// `test`: the app is a test or benchmark, kept out of Deskbar's menu.
  public var test = false
  public var testLine = 0
  /// `icon FILE`: the name of the file of the service's icon, and its line.
  public var icon = ""
  public var iconLine = 0
  /// `libraries`: its line, or 0.
  public var librariesLine = 0
  /// `bootfs`: its line, or 0.
  public var bootfsLine = 0
  /// `bootdata`: its line, or 0.
  public var bootDataLine = 0
  /// `debuglog`: its line, or 0.
  public var debuglogLine = 0
  /// `launcher`: its line, or 0. The launcher's own tree at /svc/launcher,
  /// whose `ctl` ends a service as a crash would (tests of restarts).
  public var launcherLine = 0
  /// `machine`: its line, or 0. The machine's tree at /svc/machine, whose
  /// `ctl` restarts or powers off the machine (Machine.swift).
  public var machineLine = 0
  /// `clock`: its line, or 0.
  public var clockLine = 0
  /// `early`: started first (the console, for its budget).
  public var early = false
  /// `notegroup SERVICE`: its job made under that service's, so a note
  /// posted to that service's note group reaches it too (kbdfs's
  /// interrupt, the console's shell). Empty for its own.
  public var noteGroup = ""
  public var noteGroupLine = 0
  public var serviceLine = 0
  /// `shutdown FILE TEXT`: what the launcher writes to the file in the
  /// service's tree when it stops, before any service ends; nil for none.
  public var shutdown: (file: String, text: String)? = nil
  public var shutdownLine = 0
  /// `describe WORDS`: one plain sentence saying what the service is (D218), for Inspector; empty for none.
  public var describe = ""
  public var describeLine = 0
  /// `group NAME`: `desktop` or `system` (the default), where Inspector lists the service (D218); an app is in Apps.
  public var group = ""
  public var groupLine = 0

  /// "file:line: message"
  func error(_ line: Int, _ message: String) -> LaunchError { LaunchError("\(file):\(line): \(message)") }

  /// The directives a manifest takes (manifest(6)).
  public static let directives: [StaticString] = [
    "service", "program", "arg", "env", "export", "use", "mount", "srv", "restart", "resource", "programs",
    "bootdata", "debuglog", "libraries", "bootfs", "launcher", "machine", "clock", "early", "jobs", "tracing",
    "notegroup", "grant", "info", "profile", "gpupriority", "cpucontrol", "power", "iommu", "msi", "reload", "hot", "app", "preferences", "test", "shutdown",
    "icon", "describe", "group",
  ]

  public init(file: String, text: String) throws(LaunchError) {
    self.file = file
    let read: [Directive]
    do throws(DirectiveError) { read = try Directives.read(Array(text.utf8), file: file, known: Self.directives) } catch {
      throw LaunchError(error.description)
    }
    for d in read {
      let lineNumber = d.line, directive = d.name, rest = d.arguments
      if service.isEmpty && !`is`(directive, "service") { throw error(lineNumber, "'service' must come first") }
      func count(_ n: ClosedRange<Int>) throws(LaunchError) {
        guard n.contains(rest.count) else {
          let expected = n.lowerBound == n.upperBound ? "\(n.lowerBound)" : "\(n.lowerBound) to \(n.upperBound)"
          throw error(lineNumber, "'\(directive)' takes \(expected) argument\(n.upperBound == 1 ? "" : "s")")
        }
      }
      if `is`(directive, "service") {
        guard service.isEmpty else { throw error(lineNumber, "a second 'service'") }
        try count(1...1)
        guard NodeIPC.isValidName(rest[0]) else { throw error(lineNumber, "bad service name '\(rest[0])'") }
        service = rest[0]
        serviceLine = lineNumber
      } else if `is`(directive, "program") {
        try count(1...1)
        program = rest[0]
        programLine = lineNumber
      } else if `is`(directive, "arg") {
        args += rest
      } else if `is`(directive, "env") {
        try count(1...1)
        guard rest[0].utf8.contains(UInt8(ascii: "=")), rest[0].utf8.first != UInt8(ascii: "=") else {
          throw error(lineNumber, "env needs NAME=value")
        }
        environment.append(rest[0])
      } else if `is`(directive, "export") {
        guard rest.isEmpty || (rest.count == 1 && `is`(rest[0], "per-client")) else {
          throw error(lineNumber, "'export' takes nothing, or 'per-client'")
        }
        exports = true
        perClient = !rest.isEmpty
      } else if `is`(directive, "grant") {
        guard rest.count >= 2, NodeIPC.isValidName(rest[0]) else {
          throw error(lineNumber, "'grant' takes a service and what it grants")
        }
        grantLines.append((rest[0], rest.dropFirst().joined(separator: " "), lineNumber))
      } else if `is`(directive, "use") {
        var rest = rest
        let optional = rest.count > 1 && `is`(rest[rest.count - 1], "optional")
        if optional { rest.removeLast() }
        guard rest.count == 1 || (rest.count == 3 && `is`(rest[1], "as")) else {
          throw error(lineNumber, "'use' takes a service, 'as NAME' and 'optional'")
        }
        guard NodeIPC.isValidName(rest[0]) else { throw error(lineNumber, "bad service name '\(rest[0])'") }
        let name = rest.count == 3 ? rest[2] : rest[0]
        guard NodeIPC.isValidName(name), !`is`(name, "launcher"), !`is`(name, "machine") else { throw error(lineNumber, "bad name '\(name)'") }
        guard !grants.contains(where: { $0.viaSvc && NodeIPC.same($0.name, name) }) else {
          throw error(lineNumber, "a second /svc/\(name)")
        }
        grants.append(Grant(path: "/svc/\(name)", service: rest[0], name: name, subpath: [], placement: .replace,
                            create: false, viaSvc: true, line: lineNumber, optional: optional))
      } else if `is`(directive, "mount") {
        try count(2...5)
        do throws(NamespaceError) { _ = try Namespace.clean(rest[0]) } catch {
          throw self.error(lineNumber, "bad path '\(rest[0])'")
        }
        let target = NodeIPC.names(rest[1])
        guard let name = target.first, target.allSatisfy(NodeIPC.isValidName) else {
          throw error(lineNumber, "bad service path '\(rest[1])'")
        }
        var grant = Grant(path: rest[0], service: name, name: name, subpath: Array(target.dropFirst()),
                          placement: .replace, create: false, viaSvc: false, line: lineNumber)
        for option in rest.dropFirst(2) {
          if `is`(option, "before") {
            grant.placement = .before
          } else if `is`(option, "after") {
            grant.placement = .after
          } else if `is`(option, "create") {
            grant.create = true
          } else if `is`(option, "optional") {
            grant.optional = true
          } else {
            throw error(lineNumber, "unknown mount option '\(option)'")
          }
        }
        grants.append(grant)
      } else if `is`(directive, "srv") {
        try count(0...0)
        srv = true
      } else if `is`(directive, "restart") {
        try count(1...1)
        if `is`(rest[0], "never") {
          restart = .never
        } else if `is`(rest[0], "on-failure") {
          restart = .onFailure
        } else if `is`(rest[0], "always") {
          restart = .always
        } else {
          throw error(lineNumber, "'restart' takes never, on-failure or always")
        }
      } else if `is`(directive, "resource") {
        try count(1...1)
        guard let kind = ResourceKind(name: rest[0]), kind != .root else {
          throw error(lineNumber, "'resource' takes mmio, irq, ioport, smc or system")
        }
        guard !resources.contains(where: { $0.kind == kind }) else {
          throw error(lineNumber, "a second 'resource \(rest[0])'")
        }
        resources.append((kind, lineNumber))
      } else if `is`(directive, "programs") {
        try count(0...0)
        programsLine = lineNumber
      } else if `is`(directive, "jobs") {
        try count(0...0)
        jobsLine = lineNumber
      } else if `is`(directive, "tracing") {
        try count(0...0)
        tracingLine = lineNumber
      } else if `is`(directive, "bootdata") {
        try count(0...0)
        bootDataLine = lineNumber
      } else if `is`(directive, "debuglog") {
        try count(0...0)
        debuglogLine = lineNumber
      } else if `is`(directive, "libraries") {
        try count(0...0)
        librariesLine = lineNumber
      } else if `is`(directive, "bootfs") {
        try count(0...0)
        bootfsLine = lineNumber
      } else if `is`(directive, "launcher") {
        try count(0...0)
        launcherLine = lineNumber
      } else if `is`(directive, "machine") {
        try count(0...0)
        machineLine = lineNumber
      } else if `is`(directive, "clock") {
        try count(0...0)
        clockLine = lineNumber
      } else if `is`(directive, "early") {
        try count(0...0)
        early = true
      } else if `is`(directive, "notegroup") {
        try count(1...1)
        guard noteGroup.isEmpty else { throw error(lineNumber, "a second 'notegroup'") }
        guard NodeIPC.isValidName(rest[0]) else { throw error(lineNumber, "bad service name '\(rest[0])'") }
        noteGroup = rest[0]
        noteGroupLine = lineNumber
      } else if `is`(directive, "info") {
        try count(0...0)
        infoLine = lineNumber
      } else if `is`(directive, "profile") {
        try count(0...0)
        profileLine = lineNumber
      } else if `is`(directive, "gpupriority") {
        try count(0...0)
        gpuPriorityLine = lineNumber
      } else if `is`(directive, "cpucontrol") {
        try count(0...0)
        cpuControlLine = lineNumber
      } else if `is`(directive, "power") {
        try count(0...0)
        powerLine = lineNumber
      } else if `is`(directive, "iommu") {
        try count(0...0)
        iommuLine = lineNumber
      } else if `is`(directive, "msi") {
        try count(0...0)
        msiLine = lineNumber
      } else if `is`(directive, "reload") {
        try count(0...0)
        reloadLine = lineNumber
      } else if `is`(directive, "hot") {
        try count(0...1)
        guard hotLine == 0 else { throw error(lineNumber, "a second 'hot'") }
        if let d = rest.first {
          guard NodeIPC.isValidName(d), !NodeIPC.same(d, "..") else { throw error(lineNumber, "bad directory '\(d)'") }
          hotDirectory = d
        }
        hotLine = lineNumber
      } else if `is`(directive, "app") {
        guard !rest.isEmpty else { throw error(lineNumber, "'app' needs a name") }
        guard app == nil else { throw error(lineNumber, "a second 'app'") }
        app = rest.joined(separator: " ")
      } else if `is`(directive, "preferences") {
        try count(0...0)
        preferences = true
        preferencesLine = lineNumber
      } else if `is`(directive, "test") {
        try count(0...0)
        test = true
        testLine = lineNumber
      } else if `is`(directive, "icon") {
        try count(1...1)
        guard iconLine == 0 else { throw error(lineNumber, "a second 'icon'") }
        guard NodeIPC.isValidName(rest[0]), rest[0].utf8.first != UInt8(ascii: ".") else {
          throw error(lineNumber, "bad icon file '\(rest[0])'")
        }
        icon = rest[0]
        iconLine = lineNumber
      } else if `is`(directive, "describe") {
        guard !rest.isEmpty else { throw error(lineNumber, "'describe' needs a sentence") }
        guard describeLine == 0 else { throw error(lineNumber, "a second 'describe'") }
        describe = rest.joined(separator: " ")
        describeLine = lineNumber
      } else if `is`(directive, "group") {
        try count(1...1)
        guard groupLine == 0 else { throw error(lineNumber, "a second 'group'") }
        guard `is`(rest[0], "desktop") || `is`(rest[0], "system") else { throw error(lineNumber, "bad group '\(rest[0])': desktop or system") }
        group = rest[0]
        groupLine = lineNumber
      } else if `is`(directive, "shutdown") {
        guard rest.count >= 2 else { throw error(lineNumber, "'shutdown' takes a file and what to write to it") }
        guard shutdown == nil else { throw error(lineNumber, "a second 'shutdown'") }
        let names = NodeIPC.names(rest[0])
        guard !names.isEmpty, names.allSatisfy(NodeIPC.isValidName) else { throw error(lineNumber, "bad file '\(rest[0])'") }
        shutdown = (rest[0], rest.dropFirst().joined(separator: " "))
        shutdownLine = lineNumber
      }
    }
    guard !service.isEmpty else { throw LaunchError("\(file): no 'service'") }
    guard !program.isEmpty else { throw LaunchError("\(file): no 'program'") }
    if preferences && app == nil { throw error(preferencesLine, "'preferences' needs 'app'") }
    if test && app == nil { throw error(testLine, "'test' needs 'app'") }
    if test && preferences { throw error(testLine, "'test' and 'preferences' are both kinds of app: one") }
    if shutdown != nil && !exports { throw error(shutdownLine, "'shutdown' needs 'export'") }
  }
}

extension Manifest {
  /// What this manifest's `use`, `mount` and `grant` lines name must be
  /// there: a service that exports, is no app, and serves each client a
  /// tree of its own only to those that `use` it. `named` finds a
  /// manifest by service name.
  func checkUses(_ named: (String) -> Manifest?) throws(LaunchError) {
    let m = self
    for g in m.grants {
      if NodeIPC.same(g.service, "env") {
        guard g.viaSvc else { throw m.error(g.line, "env is granted with `use env`") }
        continue
      }
      guard let target = named(g.service) else {
        if g.optional { continue }
        throw m.error(g.line, "no service '\(g.service)'")
      }
      guard target.exports else { throw m.error(g.line, "service '\(g.service)' exports nothing") }
      // An app starts only when asked: nothing waits on it at boot.
      guard target.app == nil else { throw m.error(g.line, "service '\(g.service)' is an app, started only when asked") }
      // A per-client service's own tree is the launcher's alone.
      if target.perClient && !g.viaSvc {
        throw m.error(g.line, "service '\(g.service)' serves each client its own tree: 'use' it")
      }
    }
    for g in m.grantLines {
      guard m.grants.contains(where: { $0.viaSvc && NodeIPC.same($0.service, g.service) }) else {
        throw m.error(g.line, "'grant \(g.service)' without 'use \(g.service)'")
      }
      let use = m.grants.first { $0.viaSvc && NodeIPC.same($0.service, g.service) }
      if use?.optional == true && named(g.service) == nil { continue }
      guard let target = named(g.service), target.perClient else {
        throw m.error(g.line, "service '\(g.service)' doesn't serve each client its own tree")
      }
    }
  }

  /// What an app on the volume may ask of its manifest: what a program
  /// needs to run, to use the services it is granted, and to be started by
  /// name. Not hardware, boot data, the launcher's own tree, other
  /// programs' jobs or memory that runs: installing an app is not editing
  /// bootfs's manifests. Each refusal says which line, as a manifest's own
  /// errors do.
  public func volumeProblem(app name: String) -> LaunchError? {
    func refuse(_ line: Int, _ what: String) -> LaunchError {
      LaunchError("\(file):\(line): \(what) isn't allowed in an app on the volume", kind: .denied)
    }
    guard NodeIPC.same(service, name) else {
      return LaunchError("\(file):\(serviceLine): service '\(service)' in the directory of app '\(name)'", kind: .invalid)
    }
    guard app != nil else {
      return LaunchError("\(file):\(serviceLine): an app on the volume needs 'app'", kind: .invalid)
    }
    guard NodeIPC.isValidName(program), !NodeIPC.same(program, "..") else {
      return LaunchError("\(file):\(programLine): bad program name '\(program)'", kind: .invalid)
    }
    if let r = resources.first { return refuse(r.line, "'resource'") }
    let lines: [(Int, String)] = [
      (programsLine, "'programs'"), (jobsLine, "'jobs'"), (tracingLine, "'tracing'"), (infoLine, "'info'"),
      (profileLine, "'profile'"), (gpuPriorityLine, "'gpupriority'"),
      (cpuControlLine, "'cpucontrol'"), (powerLine, "'power'"), (iommuLine, "'iommu'"), (msiLine, "'msi'"),
      (reloadLine, "'reload'"), (librariesLine, "'libraries'"), (bootfsLine, "'bootfs'"),
      (bootDataLine, "'bootdata'"), (debuglogLine, "'debuglog'"), (launcherLine, "'launcher'"),
      (groupLine, "'group'"), (clockLine, "'clock'"), (noteGroupLine, "'notegroup'"), (shutdownLine, "'shutdown'"),
    ]
    for (line, what) in lines where line != 0 { return refuse(line, what) }
    if early { return refuse(serviceLine, "'early'") }
    // The services whose tree is a right of bootfs's manifests alone (D202): the ESP's, which holds the
    // loader, the kernel and the system, is written by the cpu server and no app.
    for g in grants where Self.guardedServices.contains(where: { NodeIPC.same($0, g.service) }) {
      return refuse(g.line, "'\(g.service)' (a guarded service)")
    }
    return nil
  }

  /// Services an app on the volume may not `use` or `mount`.
  static let guardedServices = ["esp"]
}

/// Checks a set of manifests against each other and the programs there
/// are: every service named exists and exports, no name is taken twice,
/// nothing depends on itself. The order to start them in.
public func launchOrder(_ manifests: [Manifest], programs: [String]) throws(LaunchError) -> [Manifest] {
  func named(_ name: String) -> Manifest? { manifests.first { NodeIPC.same($0.service, name) } }
  for (i, m) in manifests.enumerated() {
    if let other = manifests[..<i].first(where: { NodeIPC.same($0.service, m.service) }) {
      throw m.error(m.serviceLine, "service '\(m.service)' is also defined at \(other.file):\(other.serviceLine)")
    }
    // env is the launcher's (D81): granted with `use env`, never a service.
    if NodeIPC.same(m.service, "env") { throw m.error(m.serviceLine, "'env' is the launcher's, not a service") }
    guard programs.contains(where: { NodeIPC.same($0, m.program) }) else {
      throw m.error(m.programLine, "no program '\(m.program)'")
    }
    try m.checkUses(named)
    if !m.noteGroup.isEmpty {
      guard named(m.noteGroup) != nil else { throw m.error(m.noteGroupLine, "no service '\(m.noteGroup)'") }
      guard !NodeIPC.same(m.noteGroup, m.service) else {
        throw m.error(m.noteGroupLine, "'notegroup' names the service itself")
      }
    }
  }
  var order: [Manifest] = []
  func visit(_ m: Manifest, _ path: [String]) throws(LaunchError) {
    if order.contains(where: { NodeIPC.same($0.service, m.service) }) { return }
    if let start = path.firstIndex(where: { NodeIPC.same($0, m.service) }) {
      let cycle = (path[start...] + [m.service]).joined(separator: " → ")
      throw m.error(m.serviceLine, "services depend on each other: \(cycle)")
    }
    for g in m.grants where !NodeIPC.same(g.service, m.service) && !NodeIPC.same(g.service, "env") {
      guard let used = named(g.service) else { continue }  // an optional use of none
      try visit(used, path + [m.service])
    }
    // Its note group's job is made first.
    if !m.noteGroup.isEmpty { try visit(named(m.noteGroup)!, path + [m.service]) }
    if m.grants.contains(where: { NodeIPC.same($0.service, m.service) }) {
      throw m.error(m.serviceLine, "services depend on each other: \(m.service) → \(m.service)")
    }
    order.append(m)
  }
  // Early services first, each after what it uses; then the rest.
  for m in manifests where m.early { try visit(m, []) }
  for m in manifests where !m.early { try visit(m, []) }
  return order
}
