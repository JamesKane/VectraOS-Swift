// SPDX-License-Identifier: BSD-3-Clause

// bin/launch-test: the launcher natively (V2's item 4). bin/launcher
// starts it from its manifest (manifests/launch-test.manifest) beside
// services a and b (bin/launch-service), and exits with its code
// (launcher.until=launch-test, the boot-launch test). It reads its
// namespace from its Startup (D65), reads every /svc/*/status, reaches a
// through b, kills a through /svc/launcher/ctl and reaches its next
// instance by the same paths, and reads UTC from the page every process
// is given (D48), the RTC's on amd64, and checks the services' trees
// against their pages' FILES (D86). It exits 0 if every check passed.

import Fs
import Guide
import IPC
import Node
import Settings
import Sys
import TDCrypto

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ condition: Bool, _ name: StaticString) {
  checks += 1
  if !condition {
    failures += 1
    print("launch-test: FAILED: \(name)")
  }
}

/// A String's bytes are `text`'s.
func same(_ string: String, _ text: StaticString) -> Bool {
  unsafe string.utf8.elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
}

/// Whether `text` has the line `line` (bytes).
func hasLine(_ text: String, _ line: StaticString) -> Bool {
  var current: [UInt8] = []
  for b in text.utf8 {
    if b == 0x0A {
      if same(String(decoding: current, as: UTF8.self), line) { return true }
      current = []
    } else {
      current.append(b)
    }
  }
  return false
}

/// Whether `text` holds `part` anywhere (bytes: Embedded String has no
/// contains).
func holds(_ text: String, _ part: StaticString) -> Bool {
  let t = Array(text.utf8)
  let p = unsafe Array(UnsafeBufferPointer(start: part.utf8Start, count: part.utf8CodeUnitCount))
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<i + p.count]) == p { return true }
  return false
}

/// The line of `text` that starts with `prefix`, if there is one.
func line(_ text: String, startingWith prefix: StaticString) -> String? {
  let p = unsafe Array(UnsafeBufferPointer(start: prefix.utf8Start, count: prefix.utf8CodeUnitCount))
  var current: [UInt8] = []
  for b in text.utf8 {
    if b == 0x0A {
      if current.starts(with: p) { return String(decoding: current, as: UTF8.self) }
      current = []
    } else {
      current.append(b)
    }
  }
  return nil
}

/// The services' trees against the manual (D86): every page in /lib/man
/// whose FILES names a path under /svc/SERVICE/ claims that file. Each
/// claimed file exists, and a service any page claims has each of its
/// files documented, none more. A path with a parameter, such as
/// /svc/x/<name>, claims nothing, and a service this machine doesn't run
/// is passed over.
func documentedTrees(_ ns: Namespace) {
  guard let index = ns.readText("/lib/man/index") else { return check(false, "the manual's index") }
  var pages: [String] = []
  for row in index.utf8.split(separator: 0x0A).dropFirst() {
    let f = row.split(separator: 0x09, omittingEmptySubsequences: false)
    guard f.count == 6, f[3].isEmpty else { continue }
    let path = "/lib/man/" + String(decoding: f[2], as: UTF8.self) + "/" + String(decoding: f[1], as: UTF8.self)
    if !pages.contains(where: { $0.utf8.elementsEqual(path.utf8) }) { pages.append(path) }
  }
  var claimed: [(service: String, file: String, path: String)] = []
  for path in pages {
    guard let text = ns.readText(path), let page = try? Page(Array(text.utf8), file: path) else {
      print("launch-test: \(path) can't be read")
      check(false, "every page in the index reads")
      continue
    }
    var files = false
    for b in page.blocks {
      if b.kind == .heading || b.kind == .node { files = b.kind == .heading && b.text == Array("FILES".utf8) }
      guard files, b.kind == .definition, let spans = try? Inline.spans(b.text) else { continue }
      for s in spans where s.kind == .literal && s.text.starts(with: Array("/svc/".utf8)) && !s.text.contains(0x3C) {
        let parts = s.text.split(separator: 0x2F).map { String(decoding: $0, as: UTF8.self) }
        guard parts.count >= 3 else { continue }
        claimed.append((parts[1], parts[2], String(decoding: s.text, as: UTF8.self)))
      }
    }
  }
  // Only what this machine runs: the time service, say, runs on amd64 alone.
  let running = ((try? ns.list("/svc")) ?? []).map { $0.name }
  claimed = claimed.filter { c in running.contains { $0.utf8.elementsEqual(c.service.utf8) } }
  var services: [String] = []
  for c in claimed {
    if (try? ns.open(c.path)) == nil {
      print("launch-test: \(c.path) is documented and isn't there")
      check(false, "every documented file is in its tree")
    }
    if !services.contains(where: { $0.utf8.elementsEqual(c.service.utf8) }) { services.append(c.service) }
  }
  for service in services {
    for entry in (try? ns.list("/svc/" + service)) ?? [] {
      let documented = claimed.contains {
        $0.service.utf8.elementsEqual(service.utf8) && $0.file.utf8.elementsEqual(entry.name.utf8)
      }
      if !documented {
        print("launch-test: /svc/\(service)/\(entry.name) is in its tree and on no page")
        check(false, "every file in a documented tree is documented")
      }
    }
  }
  print("launch-test: the manual documents \(claimed.count) files of \(services.count) trees")
  check(!claimed.isEmpty, "the manual documents a tree")
}

/// 9gate (D77, D78): this node's key, 32 bytes in hex; nothing listening
/// or imported until its ctl says so; and a line it can't take refused.
/// A normal image has no listener: no cpu server announces its port (D77).
func gate(_ ns: Namespace) {
  guard let tcp = try? ns.list("/net/tcp") else { return check(false, "/net/tcp lists its conversations") }
  let conversations = tcp.map { $0.name }.filter { n in
    !n.utf8.isEmpty && n.utf8.allSatisfy { (0x30...0x39).contains($0) }
  }
  check(!conversations.contains { n in
    holds(ns.readText("/net/tcp/\(n)/local") ?? "", "!17019")
      && line(ns.readText("/net/tcp/\(n)/status") ?? "", startingWith: "Listen") != nil
  }, "no cpu server listens in a normal image")
  let key = Array((ns.readText("/svc/9gate/key") ?? "").utf8)
  let digit = { (b: UInt8) in (0x30...0x39).contains(b) || (0x61...0x66).contains(b) }
  check(key.count == 65 && key[64] == 0x0A && key[..<64].allSatisfy(digit), "9gate's key is 32 bytes in hex")
  check(ns.readText("/svc/9gate/status").map { $0.isEmpty } ?? false, "9gate listens for nothing until told")
  guard var ctl = try? ns.open("/svc/9gate/ctl") else { return check(false, "9gate's ctl") }
  check((try? ctl.writeText("listen")) == nil, "9gate's ctl refuses a line it can't take")
}

/// devmgr (V2 item 7c, D74), once it has bound what it binds: edu, bound
/// with a BTI on the machine's IOMMU, its driver's findings (its registers,
/// interrupt and DMA through that BTI); every IOMMU taken; on amd64 the
/// CMOS clock among ACPI's platform devices.
func devices(_ ns: Namespace) {
  var status = ""
  let deadline = Clock.monotonic() + 30_000_000_000
  while Clock.monotonic() < deadline {
    status = ns.readText("/svc/devmgr/status") ?? ""
    if line(status, startingWith: "bound ") != nil { break }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  print("launch-test: /svc/devmgr/status: \(status)")
  check(line(status, startingWith: "bound ") != nil, "devmgr binds its drivers")
  let edu = line(status, startingWith: "pci-00:10.0 1234:11e8 00.ff.00 edu-00:10.0 running dma ") ?? ""
  check(!edu.isEmpty && !holds(edu, "passthrough") && !holds(edu, "dma none"), "edu is bound, its BTI on the IOMMU")
  let iommus = ns.readText("/svc/devmgr/iommus") ?? ""
  print("launch-test: /svc/devmgr/iommus: \(iommus)")
  check(holds(iommus, " ok\n") && !holds(iommus, "refused"), "devmgr names the IOMMUs to the kernel")
  let driver = ns.readText("/svc/devmgr/drivers/edu-00:10.0/status") ?? ""
  print("launch-test: edu: \(driver)")
  check(driver.utf8.starts(with: "edu 1.0, live, 10! = 3628800, config 1234:11e8, bars 0, confined, irq ".utf8),
        "edu's registers, configuration space and confinement")
  check(holds(driver, " level-") && holds(driver, " 100 taken"), "edu's interrupt, routed through _PRT")
  check(holds(driver, "dma 4096 bytes there and back") && !holds(driver, "FAILED"), "edu's DMA through its BTI")
  #if arch(x86_64)
    check(holds(status, " PNP0B00 - - unbound"), "the CMOS clock, a platform device")
  #endif
  keyboard(ns, status)
  mouse(ns, status)
  network(ns, status)
}

/// The plumber (V2 item 8, D85): plumber(4)'s files at /mnt/plumb. A URL
/// written to send reaches web's reader, rewritten to its port; a message
/// no rule takes is refused; and a rule appended to rules whose `plumb
/// client` starts cat (tier 1's) has its message held until
/// cat opens the port, then printed by cat to the log, on the console.
/// The virtio disk qemu.sh gives every boot (D105, D106): devmgr binds it
/// at /dev/sdF0, its ctl names the partition `vx disk` made, which fs keeps
/// its volume on, and the partition's first 32 KiB read the same through it
/// and through data where it starts; the disk flushes.
func disk(_ ns: Namespace) {
  guard let control = ns.readText("/dev/sdF0/ctl") else { return check(false, "a virtio disk at /dev/sdF0") }
  // Its start, the line's third word (bytes: a String's split compares
  // Characters, which needs Unicode's tables).
  guard let part = line(control, startingWith: "part taisce "),
    let word = part.utf8.split(separator: 0x20).dropFirst(2).first, word.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
  else { return check(false, "/dev/sdF0's ctl names its taisce partition") }
  let start = word.reduce(UInt64(0)) { $0 * 10 + UInt64($1 - 0x30) }
  check(holds(control, "inquiry virtio-blk\n"), "the disk is virtio-blk's")
  // The first 32 KiB: the volume's superblocks among them.
  var head: [UInt8] = [], through: [UInt8] = []
  if var p = try? ns.open("/dev/sdF0/taisce") { head = (try? p.read(offset: 0, max: 32768)) ?? [] }
  if var d = try? ns.open("/dev/sdF0/data") { through = (try? d.read(offset: start * 512, max: 32768)) ?? [] }
  check(head.count == 32768 && head.contains { $0 != 0 } && head == through,
        "the partition reads where it starts on the disk, its volume there")
  if var ctl = try? ns.open("/dev/sdF0/ctl") {
    check((try? ctl.writeText("flush")) != nil, "the disk flushes")
  }
}

func plumbing(_ ns: Namespace) {
  func message(_ data: String) -> [UInt8] { Array("launch-test\n\n/\ntext\n\n\(data.utf8.count)\n\(data)".utf8) }
  guard var web = try? ns.open("/mnt/plumb/web"), var send = try? ns.open("/mnt/plumb/send") else {
    return check(false, "the plumber's send and web")
  }
  web.connection.timeout = 10_000_000_000
  check((try? send.write(offset: 0, message("https://vectra-os.org"))) != nil, "send takes a URL")
  let got = (try? web.read(offset: 0, max: 8192)) ?? []
  check(got == Array("launch-test\nweb\n/\ntext\n\n21\nhttps://vectra-os.org".utf8), "web's reader gets it")
  check((try? send.write(offset: 0, message("nothing takes this"))) == nil, "a message no rule takes is refused")
  guard var rules = try? ns.open("/mnt/plumb/rules") else { return check(false, "the plumber's rules") }
  let rule = "type is text\ndata matches 'hello .*'\nplumb to greet\nplumb client cat /mnt/plumb/greet\n"
  check((try? rules.writeText(rule)) != nil, "a rule appended")
  check((try? send.write(offset: 0, message("hello from the plumber"))) != nil, "its message held, cat started")
  var screen = ""
  let deadline = Clock.monotonic() + 10_000_000_000
  while Clock.monotonic() < deadline {
    screen = ns.readText("/mnt/console/screen") ?? ""
    if holds(screen, "hello from the plumber") { break }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  check(holds(screen, "hello from the plumber"), "cat read the held message from its port")
}

/// Its /env (D81): a group of its own, its manifest's `env` lines in it,
/// each a list of one word ended by a NUL; written and read back.
func environment(_ ns: Namespace) {
  check(ns.environment("LAUNCH_TEST").map { $0.count == 1 && same($0[0], "yes") } ?? false,
        "its /env holds its manifest's env lines")
  try? ns.setEnvironment("words", Array("a\u{0}b c\u{0}".utf8))
  check(ns.getenv("words").map { same($0, "a b c") } ?? false, "a variable written to /env reads back")
}

/// The console (V2 item 8): the log on the framebuffer. A line logged here
/// shows on its screen soon after (its title has scrolled off by then).
func console(_ ns: Namespace) {
  print("launch-test: on the console")
  var screen = ""
  let deadline = Clock.monotonic() + 10_000_000_000
  while Clock.monotonic() < deadline {
    screen = ns.readText("/mnt/console/screen") ?? ""
    if holds(screen, "> launch-test: on the console") { break }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  check(holds(screen, "> launch-test: on the console"), "a line logged shows on the console")
  let status = ns.readText("/mnt/console/status") ?? ""
  print("launch-test: /mnt/console/status: \(status)")
  check(holds(status, "framebuffer ") && !holds(status, "records 0 ") && !holds(status, "frames 0 "),
        "the console reads the debuglog and draws it")
}

/// The keyboard (V2 item 7d, D83): virtio-input bound, MSI-X where the
/// kernel has MSIs and INTx on rv64's PLIC, pushing its keys to kbdfs. Keys
/// typed through QEMU's monitor (qemu.sh's `qemu: sendkey`) come out of
/// kbdfs's /dev/cons as a cooked line (to the console's shell where rc is
/// built), then, with /dev/kbd open, as kbd's `k`, `c` and `K` messages.
/// Each read waits for its keys (D84).
func keyboard(_ ns: Namespace, _ status: String) {
  let bound = line(status, startingWith: "pci-00:11.0 1af4:1052 ") ?? ""
  check(holds(bound, " virtio-input-00:11.0 running dma "), "virtio-input is bound")

  if (try? ns.memory("/bin/rc", executable: true)) != nil {
    consoleShell(ns)  // cons is the shell's
  } else if var cons = try? ns.open("/dev/cons") {
    // cons: a line, cooked.
    cons.connection.timeout = 20_000_000_000
    print("qemu: sendkey h i ret")
    var typed: [UInt8] = []
    while !typed.contains(0x0A), let more = try? cons.read(offset: 0, max: 64), !more.isEmpty { typed += more }
    check(typed == Array("hi\n".utf8), "keys typed reach /dev/cons as a line")
  } else {
    check(false, "keys typed reach /dev/cons as a line")
  }

  // kbd: what is held and what was typed.
  if var kbd = try? ns.open("/dev/kbd") {
    kbd.connection.timeout = 20_000_000_000
    print("qemu: sendkey a")
    // Enter's release, from typing the line, may come first: a K after
    // kbd opened, as kbdfs tracks keys held whether kbd is open or not.
    let typed = Array("ka\0ca\0K\0".utf8)
    func seen(_ b: [UInt8]) -> Bool {
      b.count >= typed.count && (0...(b.count - typed.count)).contains { Array(b[$0..<$0 + typed.count]) == typed }
    }
    var bytes: [UInt8] = []
    while !seen(bytes), bytes.count < 64,
      let more = try? kbd.read(offset: 0, max: 64), !more.isEmpty
    {
      bytes += more
    }
    check(seen(bytes), "/dev/kbd: a held (k), typed (c), let go (K)")
  } else {
    check(false, "/dev/kbd: a held (k), typed (c), let go (K)")
  }

  let driver = ns.readText("/svc/devmgr/drivers/virtio-input-00:11.0/status") ?? ""
  print("launch-test: virtio-input: \(driver)")
  #if arch(riscv64)
    check(holds(driver, "interrupt INTx"), "virtio-input on INTx (the PLIC)")
  #else
    check(holds(driver, "interrupt MSI-X"), "virtio-input on MSI-X")
  #endif
  check(holds(driver, "keys to /dev/kbin") && holds(driver, ", refused 0\n"), "its keys go to kbdfs")
}

/// The pointer (D83): virtio-input bound to QEMU's tablet and, in tests,
/// its mouse, each writing its reports to the mouse service's mousein.
/// Moved, clicked and scrolled through QEMU's monitor (qemu.sh's `qemu:
/// mouse_move` and `qemu: mouse_button`; the monitor's motion is relative,
/// so the mouse's), it comes out of /dev/mouse as 49-byte `m` messages:
/// the motion, the press and the release, and the wheel's notch pressed
/// and released. Each read waits for a change (D84); /dev/mousein's
/// doesn't.
func mouse(_ ns: Namespace, _ status: String) {
  check(holds(line(status, startingWith: "pci-00:14.0 1af4:1052 ") ?? "", " virtio-input-00:14.0 running dma ")
          && holds(line(status, startingWith: "pci-00:15.0 1af4:1052 ") ?? "", " virtio-input-00:15.0 running dma "),
        "virtio-input is bound to the tablet and the mouse")
  /// A message's x, y and buttons, if it is one.
  func fields(_ m: [UInt8]) -> [Int]? {
    guard m.count == 49, m[0] == UInt8(ascii: "m") else { return nil }
    var out: [Int] = []
    for i in 0..<3 {
      var digits = m[(1 + 12 * i)..<(12 + 12 * i)].filter { $0 != UInt8(ascii: " ") }
      let negative = digits.first == UInt8(ascii: "-")
      if negative { digits.removeFirst() }
      guard !digits.isEmpty, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
      let v = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
      out.append(negative ? -v : v)
    }
    return out
  }
  var start: [Int] = []
  if var mousein = try? ns.open("/dev/mousein"), let m = try? mousein.read(offset: 0, max: 64) {
    start = fields(m) ?? []
  }
  check(start.count == 3, "/dev/mousein: the pointer, without waiting")
  if var mouse = try? ns.open("/dev/mouse"), start.count == 3 {
    mouse.connection.timeout = 20_000_000_000
    var seen: [[Int]] = []
    var wellFormed = true
    /// Reads until a message passes `want`.
    func until(_ want: ([Int]) -> Bool) -> Bool {
      while seen.count < 32, let m = try? mouse.read(offset: 0, max: 64), !m.isEmpty {
        print("launch-test: /dev/mouse: \(String(decoding: m, as: UTF8.self))")
        guard let f = fields(m) else {
          wellFormed = false
          continue
        }
        seen.append(f)
        if want(f) { return true }
      }
      return false
    }
    print("qemu: mouse_move 40 30")
    let moved = until { $0[0] == start[0] + 40 && $0[1] == start[1] + 30 }
    check(moved, "/dev/mouse: the mouse moved 40, 30")
    print("qemu: mouse_button 1")
    let pressed = until { $0[2] == 1 }
    print("qemu: mouse_button 0")
    let released = until { $0[2] == 0 }
    check(pressed && released, "/dev/mouse: the left button pressed and released")
    print("qemu: mouse_move 0 0 1")
    let notch = until { $0[2] == 8 || $0[2] == 16 }
    let after = until { $0[2] == 0 }
    check(notch && after, "/dev/mouse: the wheel's notch pressed and released")
    check(wellFormed, "/dev/mouse: each message 49 bytes, m and four fields")
  } else {
    check(false, "/dev/mouse: the mouse moved 40, 30")
  }
  for (address, kind) in [("virtio-input-00:14.0", "kind tablet"), ("virtio-input-00:15.0", "kind mouse")] {
    let driver = ns.readText("/svc/devmgr/drivers/\(address)/status") ?? ""
    print("launch-test: \(address): \(driver)")
    check(driver.utf8.split(separator: 0x0A).contains { $0.elementsEqual(kind.utf8) }
            && holds(driver, "pointer to /dev/mousein") && holds(driver, ", refused 0\ninterrupts"),
          "the tablet's and the mouse's reports go to the mouse service")
  }
}

/// The console's shell (shell/rc/shell.manifest): rc on kbdfs's /dev/cons,
/// in kbdfs's note group. A line typed runs, its output on the console; a
/// program run has the terminal until Delete interrupts it, and rc reads
/// the next line. Where rc is built (tier 1).
func consoleShell(_ ns: Namespace) {
  // It may start after this test does (manifests start in dependency
  // order): wait for it, as under KVM this comes first.
  var running = false
  let shellDeadline = Clock.monotonic() + 5_000_000_000
  while !running && Clock.monotonic() < shellDeadline {
    running = hasLine(ns.readText("/svc/launcher/status") ?? "", "shell running restarts 0")
    if !running { sleep(until: Clock.monotonic() + 10_000_000) }
  }
  check(running, "the console's shell runs")
  check(screenRow(ns, "console shell", typing: "e c h o spc c o n s o l e spc s h e l l ret"),
        "a line typed to the shell runs, on the console")
  // cat, started, has the terminal; Delete ends it, and rc reads on.
  let cats = processes(ns, named: "cat").count
  print("qemu: sendkey c a t ret")
  let deadline = Clock.monotonic() + 10_000_000_000
  while processes(ns, named: "cat", started: true).count <= cats && Clock.monotonic() < deadline {
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  check(processes(ns, named: "cat", started: true).count > cats, "the shell starts cat")
  print("qemu: sendkey delete")
  check(screenRow(ns, "back", typing: "e c h o spc b a c k ret"), "Delete interrupts cat, and the shell reads on")
  check(processes(ns, named: "cat").count == cats, "cat is gone")
}

/// Whether the console shows `row` as a row of its own within 10 s, after
/// `typing` keys.
func screenRow(_ ns: Namespace, _ row: StaticString, typing: String) -> Bool {
  print("qemu: sendkey \(typing)")
  let deadline = Clock.monotonic() + 10_000_000_000
  while Clock.monotonic() < deadline {
    if hasLine(ns.readText("/mnt/console/screen") ?? "", row) { return true }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  print("launch-test: the console's screen:\n\(ns.readText("/mnt/console/screen") ?? "")")
  return false
}

/// The pids of /proc's running processes called `name`.
func processes(_ ns: Namespace, named name: String, started: Bool = false) -> [String] {
  let prefix = Array(name.utf8) + [0x20]
  return ((try? ns.list("/proc")) ?? []).map({ $0.name }).filter { n in
    guard let status = ns.readText("/proc/" + n + "/status") else { return false }
    let bytes = Array(status.utf8)
    guard Array(bytes.prefix(prefix.count)) == prefix else { return false }
    // proc(4): the state, after the name's and the user's 27 columns, is
    // New until the process starts (a linked one is bound first, D124).
    return !started || !Array(bytes.dropFirst(54).prefix(3)).elementsEqual("New".utf8)
  }
}

/// The network's device (V3, D82): virtio-net bound at slot 0x12, its
/// ether(3) directory at /net/ether0. An ARP request for QEMU's gateway
/// (10.0.2.2), written to a conversation of ARP's type, and the gateway's
/// reply read from it: a frame each way through the device. The request
/// itself comes back first, as a broadcast written does in Plan 9.
func network(_ ns: Namespace, _ status: String) {
  check(holds(status, " virtio-net-00:12.0 running dma "), "virtio-net is bound")
  let addr = Array((ns.readText("/net/ether0/addr") ?? "").utf8)
  check(addr.count == 12, "/net/ether0/addr is an address")
  var mac: [UInt8] = []
  for i in stride(from: 0, to: addr.count - 1, by: 2) {
    mac.append(UInt8(String(decoding: addr[i..<(i + 2)], as: UTF8.self), radix: 16) ?? 0)
  }
  guard mac.count == 6, var ctl = try? ns.open("/net/ether0/clone") else {
    check(false, "an ARP reply from the gateway through /net/ether0")
    return
  }
  let number = String(decoding: ((try? ctl.readAll()) ?? []).filter { $0 != 0x20 }, as: UTF8.self)
  let connected = (try? ctl.writeText("connect 0x806")) != nil
  guard connected, var data = try? ns.open("/net/ether0/\(number)/data") else {
    check(false, "an ARP reply from the gateway through /net/ether0")
    return
  }
  data.connection.timeout = 20_000_000_000
  let us: [UInt8] = [10, 0, 2, 15], gateway: [UInt8] = [10, 0, 2, 2]
  var request: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + mac + [0x08, 0x06]
  request += [0, 1, 0x08, 0x00, 6, 4, 0, 1] + mac + us + [0, 0, 0, 0, 0, 0] + gateway
  request += [UInt8](repeating: 0, count: 60 - request.count)
  let sent = (try? data.write(offset: 0, request)) != nil
  var replied = false
  for _ in 0..<4 {
    guard sent, let f = try? data.read(offset: 0, max: 2048), f.count >= 42 else { break }
    // A reply (op 2) from the gateway, to us.
    if f[20] == 0, f[21] == 2, Array(f[28..<32]) == gateway, Array(f[32..<38]) == mac {
      replied = true
      break
    }
  }
  check(replied, "an ARP reply from the gateway through /net/ether0")
  let stats = ns.readText("/net/ether0/stats") ?? ""
  print("launch-test: /net/ether0/stats: \(stats)")
  check(holds(stats, "link: 1\n") && !holds(stats, "\nout: 0\n"), "/net/ether0/stats: the link up, a frame out")
  // The same through the one ring (D93): each take waits for a frame.
  var ringReplied = false
  if let channel = try? ns.open("/net/ether0/\(number)/data"), var ring = try? NodeBulkChannel(channel, slots: 4, dataSize: 16 * 1024) {
    ring.timeout = 20_000_000_000
    if (try? ring.write(at: 0, request)) == request.count {
      for _ in 0..<4 {
        guard let f = try? ring.take(max: 2048), f.count >= 42 else { break }
        if f[20] == 0, f[21] == 2, Array(f[28..<32]) == gateway, Array(f[32..<38]) == mac {
          ringReplied = true
          break
        }
      }
    }
  }
  check(ringReplied, "and through the one ring on /net/ether0's data")
  _ = consume data
  _ = consume ctl
  stack(ns)
}

/// The stack on /net/ether0 (D79): DHCP's lease from QEMU, cs and dns,
/// then a dial by name of the echo QEMU forwards 10.0.2.100!7 to (cat), a
/// stream through it both plainly and through the one ring.
func stack(_ ns: Namespace) {
  var lease = ""
  let deadline = Clock.monotonic() + 30_000_000_000
  while Clock.monotonic() < deadline {
    lease = ns.readText("/net/ndb") ?? ""
    if !lease.isEmpty { break }
    Sys.sleep(until: Clock.monotonic() + 50_000_000)
  }
  // QEMU's restricted network gives no router or name servers.
  check(lease.utf8.elementsEqual("ip=10.0.2.15 ipmask=255.255.255.0\n".utf8), "/net/ndb: DHCP's lease")
  check(holds(ns.readText("/net/ipifc/0/status") ?? "", "device /net/ether0 "), "/net/ipifc/0/status: the device")
  // Names: cs by the database (/lib/ndb/local's QEMU entries), and dns
  // with no name server to ask.
  let cs = ask(ns, "/net/cs", "tcp!qemu-echo!echo")
  check(cs.answers.count == 1 && same(cs.answers[0], "/net/tcp/clone 10.0.2.100!7"), "/net/cs translates by the database")
  // A name not in the database is dns's to find, and dns has no server.
  check(ask(ns, "/net/cs", "tcp!nowhere!echo").failure == .io, "/net/cs: a name only dns could find")
  check(ask(ns, "/net/cs", "tcp!qemu-echo!nosuch").failure == .invalid, "/net/cs: a service it can't translate")
  check(ask(ns, "/net/dns", "example.com ip").failure == .io, "/net/dns: no name server, a dns failure")
  guard var c = try? ns.dial("tcp!qemu-echo!echo") else { return check(false, "dial tcp!qemu-echo!echo") }
  check(holds(ns.readText(c.dir + "/remote") ?? "", "10.0.2.100!7\n"), "dial tcp!qemu-echo!echo")
  c.data.connection.timeout = 20_000_000_000
  let sent = (0..<16384).map { UInt8(truncatingIfNeeded: $0 % 251) }
  var at = 0
  while at < sent.count, let n = try? c.data.write(offset: 0, Array(sent[at..<min(at + 4096, sent.count)])), n > 0 {
    at += Int(n)
  }
  var echoed: [UInt8] = []
  while echoed.count < sent.count, let bytes = try? c.data.read(offset: 0, max: 8192), !bytes.isEmpty {
    echoed += bytes
  }
  check(echoed == sent, "16 KiB echoed through /net/tcp")
  // The same through the one ring: written whole, read a take at a time.
  var ringEchoed: [UInt8] = []
  if let channel = try? ns.open(c.dir + "/data"), var ring = try? NodeBulkChannel(channel, slots: 4, dataSize: 16 * 1024) {
    ring.timeout = 20_000_000_000
    if (try? ring.put(sent)) != nil {
      while ringEchoed.count < sent.count, let bytes = try? ring.take(max: 8192), !bytes.isEmpty { ringEchoed += bytes }
    }
  }
  check(ringEchoed == sent, "and through the one ring on its data")
  check(holds(ns.readText(c.dir + "/status") ?? "", "Established "), "the connection is established")
  _ = consume c
}

/// A query of /net/cs or /net/dns: its answers, one a read, or why its
/// write failed.
func ask(_ ns: Namespace, _ file: String, _ query: String) -> (answers: [String], failure: NodeIPC.NodeError?) {
  guard var f = try? ns.open(file) else { return ([], .notFound) }
  do throws(NodeIPC.NodeClient.Failure) {
    _ = try f.write(offset: 0, Array(query.utf8))
  } catch {
    if case .remote(let code) = error { return ([], code) }
    return ([], .io)
  }
  var answers: [String] = []
  while let bytes = try? f.read(offset: 0, max: 1024), !bytes.isEmpty { answers.append(String(decoding: bytes, as: UTF8.self)) }
  return (answers, nil)
}

/// The last word of `text`, as a decimal number.
func lastNumber(_ text: String) -> Int64? {
  var n: Int64 = 0, digits = 0
  for b in text.utf8 {
    if b >= 0x30 && b <= 0x39 {
      n = n * 10 + Int64(b - 0x30)
      digits += 1
    } else if b == 0x20 {
      n = 0
      digits = 0
    }
  }
  return digits > 0 ? n : nil
}

/// rc from /bin, given this process's /svc and /bin (its programs, the
/// bootfs service's: D71), an environment group of its own (D81), a job,
/// and stdio, and with `data` this process's /data: `script` run by
/// `rc -c`, which must write `expected` and exit 0.
func rcRuns(_ rc: ProgramEntry, _ script: String, _ expected: [UInt8], _ ns: Namespace, job: borrowing Handle, data: Bool = false,
            ignoring prefixes: [StaticString] = [], _ name: StaticString) {
  do throws(Status) {
    let startup = Startup(args: ["rc", "-c", script])
    guard let svc = try? ns.connect("/svc"), let bin = try? ns.connect("/bin") else { return check(false, name) }
    startup.mount(svc, at: "/svc")
    startup.mount(bin, at: "/bin")
    if let lib = try? ns.connect("/lib") { startup.mount(lib, at: "/lib") }  // its programs' libraries (D124)
    if let man = try? ns.connect("/lib/man") { startup.mount(man, at: "/lib/man") }  // the manual (D86)
    guard let env = try? ns.connect("/svc/env/new") else { return check(false, name) }
    startup.mount(env, at: "/env")  // a group of its own (D81)
    if let proc = try? ns.connect("/proc") { startup.mount(proc, at: "/proc") }
    if data, let volume = try? ns.connect("/data") { startup.mount(volume, at: "/data", create: true) }  // fs(4)'s volume
    startup.add(try Job.create(parent: job), info: HandleType.info(HandleType.jobDefault))
    // stdin, stdout, and a stderr of its own (D46: a ring per descriptor).
    let stdio = try ChildStdio(for: startup, descriptors: [(0, true), (1, false), (2, false)])
    let process = try Process.create(job: job, name: "rc")
    let thread = try Process.start(process, entry: rc, startup)
    try stdio.closeInput(deadline: Clock.monotonic() + 5_000_000_000)
    let out = try stdio.readAll(deadline: Clock.monotonic() + 10_000_000_000)
    let err = try stdio.stream(2)!.readAll(deadline: Clock.monotonic() + 5_000_000_000)
    _ = try process.wait(for: Signals.terminated, deadline: Clock.monotonic() + 5_000_000_000)
    let code = try Process.info(process).returnCode
    print("launch-test: rc -c '\(script)' wrote \(out.count) bytes, exited \(code)")
    if !err.isEmpty { print("launch-test:   its stderr: \(String(decoding: err, as: UTF8.self))") }
    // Lines that change as the program reads them (fs's `sessions`, which
    // its own channels add to, and `files`, whose `resident` its opens
    // may ask again) are left out of both.
    func kept(_ b: [UInt8]) -> [[UInt8]] {
      let lines = b.split(separator: 0x0A, omittingEmptySubsequences: false).map { Array($0) }
      let ps = prefixes.map { p in unsafe p.withUTF8Buffer { unsafe Array($0) } }
      return lines.filter { line in !ps.contains { line.starts(with: $0) } }
    }
    check(code == 0 && kept(out) == kept(expected), name)
    _ = consume thread
  } catch {
    check(false, name)
    print("launch-test: rc: \(error.rawValue)")
  }
}

/// A terminal of this test's own, as a window is (D75): a cons file in a
/// tree served here, which its program finds at /dev/cons. A read takes
/// a line typed (waiting for one), an empty one ^D's end; a write is shown.
final class TestTerminal: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  var cons: TreeNode?
  let typed = Locked<[[UInt8]]>([])
  let shown = Locked<[UInt8]>([])

  init() throws(Status) {
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    let typed = self.typed, shown = self.shown
    cons = tree.stream("cons", NodeStream(
      take: { max in
        typed.withLock { (t: inout [[UInt8]]) -> [UInt8]? in t.isEmpty ? nil : Array(t.removeFirst().prefix(max)) }
      },
      write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
        shown.withLock { $0 += bytes }
        return UInt32(bytes.count)
      }))
    let d = dispatcher
    _ = try Thread.spawn { try? d.run() }.release()
  }

  /// A channel to its tree, to mount at /dev.
  func channel() throws(Status) -> Handle {
    let ends = try Channel.create()
    try tree.serve(ends.b)
    return ends.a
  }

  /// A line typed; "" is ^D.
  func type(_ line: String) {
    typed.withLock { $0.append(Array(line.utf8)) }
    if let cons { tree.ready(cons) }
  }

  /// What it has shown since the last time, once that holds every one of
  /// `wants` (in any order); only a hang (60 s) ends the wait early.
  func shown(untilAll wants: [String]) -> [UInt8] {
    let end = Clock.monotonic() + 60_000_000_000
    func holdsAll() -> Bool {
      let bytes = shown.withLock { $0 }
      return wants.allSatisfy { contains(bytes, Array($0.utf8)) }
    }
    while !holdsAll() && Clock.monotonic() < end {
      sleep(until: Clock.monotonic() + 10_000_000)
    }
    return shown.withLock { (s: inout [UInt8]) -> [UInt8] in
      defer { s = [] }
      return s
    }
  }

  /// What it has shown since the last time, once that holds `want`; only a
  /// hang (60 s) ends the wait early.
  func shown(until want: String) -> [UInt8] { shown(untilAll: [want]) }

  deinit { dispatcher.stop() }
}

/// rc on a terminal's /dev/cons, as on the console or in a cpu session:
/// started with no descriptors, it takes /dev/cons as its terminal. It
/// prompts, runs a line, lends the terminal to a program reading it (cat,
/// ended by ^D), takes interrupts posted to its note group (killing the
/// program, abandoning the rest of the line, or running its sigint), and
/// runs its sigexit as it exits.
func rcOnCons(_ rc: ProgramEntry, _ ns: Namespace, job: borrowing Handle) {
  do {
    let terminal = try TestTerminal()
    let startup = Startup(args: ["rc"])
    guard let svc = try? ns.connect("/svc"), let bin = try? ns.connect("/bin") else {
      return check(false, "rc on a cons: /svc and /bin")
    }
    startup.mount(svc, at: "/svc")
    startup.mount(bin, at: "/bin")
    if let lib = try? ns.connect("/lib") { startup.mount(lib, at: "/lib") }  // its programs' libraries (D124)
    startup.mount(try terminal.channel(), at: "/dev")
    if let env = try? ns.connect("/svc/env/new") { startup.mount(env, at: "/env") }
    // Its own note group, which its programs share.
    let group = try Job.create(parent: job)
    startup.add(try group.duplicate(), info: HandleType.info(HandleType.jobDefault))
    let process = try Process.create(job: group, name: "rc")
    let pid = try process.info().koid
    let thread = try Process.start(process, entry: rc, startup)
    /// Until a cat has started that no earlier wait took (/proc says: a cat killed before may still be listed, so each
    /// pid is taken once; no guess at how long it takes; only a hang ends the wait).
    var taken: [String] = []
    func waitForCat() {
      let until = Clock.monotonic() + 60_000_000_000
      while Clock.monotonic() < until {
        if let fresh = processes(ns, named: "cat", started: true).first(where: { pid in !taken.contains { $0.utf8.elementsEqual(pid.utf8) } }) {
          taken.append(fresh)
          return
        }
        sleep(until: Clock.monotonic() + 10_000_000)
      }
    }
    func interruptRc() {
      if var g = try? ns.open("/proc/\(pid)/notepg") { try? g.writeText("interrupt") }
    }
    func interrupt() {
      waitForCat()
      interruptRc()
    }
    func shows(_ bytes: [UInt8], _ text: String) -> Bool { contains(bytes, Array(text.utf8)) }
    check(shows(terminal.shown(until: "% "), "% "), "rc on a cons prompts")
    terminal.type("echo hi\n")
    check(shows(terminal.shown(until: "hi\n% "), "hi\n% "), "rc on a cons runs a typed line")
    // A program given rc's stdin has the terminal while it runs; ^D ends
    // its input (it writes what it read at its end), not rc's.
    terminal.type("cat\n")
    waitForCat()
    terminal.type("typed\n")
    terminal.type("")
    check(shows(terminal.shown(until: "typed\n% "), "typed\n% "), "rc lends the terminal to the program it runs, until ^D")
    // An interrupt kills the program that has the terminal.
    terminal.type("cat\n")
    interrupt()
    check(shows(terminal.shown(until: "% "), "% "), "an interrupt kills the program, and rc prompts")
    // With no sigint function an interrupt abandons what rc was doing. A line run by a child is not judged here: rc
    // takes a note on a thread of its own, so whether it holds the note when the killed program lets rc go on is a
    // race, and the interpreter's own tests (RcTests, notesInAnInteractiveRc) judge the abandoned rest of a line. At
    // the prompt rc waits for the note, so this is judged here: a command left unfinished is dropped, and the prompt
    // is a fresh one.
    terminal.type("prompt=('% ' '>> ')\n")  // a prompt of its own for the rest of a command, to wait on
    _ = terminal.shown(until: "% ")
    terminal.type("echo dropped; {\n")  // not complete: rc prompts for the rest
    check(shows(terminal.shown(until: ">> "), ">> "), "rc prompts for the rest of an unfinished command")
    interruptRc()
    check(shows(terminal.shown(until: "% "), "% "), "an interrupt at the prompt gives a fresh prompt")
    terminal.type("}\n")  // alone, a syntax error: it didn't complete the dropped command
    check(!shows(terminal.shown(until: "% "), "dropped\n"), "an interrupt abandons a command left unfinished")
    // With one, it runs, and the line goes on; sigexit runs as rc exits.
    terminal.type("fn sigint { echo caught }; fn sigexit { echo bye }\n")
    _ = terminal.shown(until: "% ")
    terminal.type("cat; echo a^c\n")
    interrupt()
    // (Whether the function runs before the line's next command or after it is the race above: both are judged.)
    let ran = terminal.shown(untilAll: ["caught\n", "ac\n"])
    check(shows(ran, "caught\n") && shows(ran, "ac\n"), "rc runs its sigint for an interrupt, and the line goes on")
    terminal.type("exit ''\n")  // $status is the killed cat's
    check(shows(terminal.shown(until: "bye\n"), "bye\n"), "rc runs its sigexit")
    _ = try process.wait(for: Signals.terminated, deadline: Clock.monotonic() + 60_000_000_000)
    check(try Process.info(process).returnCode == 0, "rc on a cons exits")
    _ = consume thread
  } catch {
    print("launch-test: rc on a cons: \(error)")
    check(false, "rc on a cons")
  }
}

/// rc's `cat /svc/*/status` (V2's exit test), and a pipeline of programs
/// (each a child of rc's, rc relaying between them), checked against the
/// statuses read here.
func runRc(_ start: Startup, _ ns: Namespace, _ names: [String]) {
  guard let job = start.take(HandleType.info(HandleType.jobDefault)) else { return check(false, "a job to start rc in") }
  // /bin is the bootfs service's (D71): what's there, and rc from it.
  let listed = (try? ns.list("/bin", fields: 0))?.map { $0.name } ?? []
  check(listed.contains { same($0, "launch-test") } && listed.contains { same($0, "launcher") }, "/bin lists bootfs's programs")
  guard let memory = try? ns.memory("/bin/rc", executable: true) else {
    print("launch-test: no /bin/rc (tier 1 isn't built here): rc's checks skipped")
    return
  }
  var rc = ProgramEntry(image: memory.vmo.raw, offset: 0, length: Int(memory.size), name: "rc")
  rc.libraries = ns.libraries
  // The glob's order: the names' bytes.
  let sorted = names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
  var all: [UInt8] = []
  for name in sorted { all += Array((ns.readText("/svc/" + name + "/status") ?? "").utf8) }
  rcRuns(rc, "cat /svc/*/status", all, ns, job: job, ignoring: ["sessions ", "files "], "rc runs cat /svc/*/status")
  let ab = Array(((ns.readText("/svc/a/status") ?? "") + (ns.readText("/svc/b/status") ?? "")).utf8)
  rcRuns(rc, "cat /svc/a/status /svc/b/status | cat | cat", ab, ns, job: job,
         "rc pipes program to program")
  rcRuns(rc, "x=b; cat <<EOF\na $x c\nEOF", Array("a b c\n".utf8), ns, job: job,
         "rc gives a program a here document")
  rcRuns(rc, "{ cat /svc/a/status } & wait", Array((ns.readText("/svc/a/status") ?? "").utf8), ns, job: job,
         "rc runs a compound command in the background")
  // Programs by $path: /bin/NAME is its namespace's (the bootfs
  // service's bin/NAME, D71), which ls lists and rfork N takes away; an
  // rc started by rc can start programs too, and its exit code is its
  // status.
  let a = Array((ns.readText("/svc/a/status") ?? "").utf8)
  rcRuns(rc, "/bin/cat /svc/a/status", a, ns, job: job, "rc runs a program by its path")
  // $apid: a background job's koid (a program's process, a compound's
  // thread), which `wait` takes, the job's status then rc's.
  rcRuns(rc, "{ ~ a b } & x=$apid; ~ $x [0-9]* && ! ~ $x $pid && echo number; wait $x; ~ $status '' || echo failed; cat /svc/a/status & wait $apid",
         Array("number\nfailed\n".utf8) + a, ns, job: job, "rc's $apid is a job's koid, which wait takes")
  rcRuns(rc, "path=() whatis cat || echo none", Array("none\n".utf8), ns, job: job,
         "rc finds nothing on an empty $path")
  rcRuns(rc, "for (p in `{ls /bin}) if (~ $p /bin/rc) echo listed; rfork N; whatis cat || echo gone", Array("listed\ngone\n".utf8),
         ns, job: job, "rc's programs are its namespace's /bin")
  // A program's status is Plan 9's wait message (D72): its name, its koid,
  // and the exit string it ended with.
  rcRuns(rc, "rc -c 'cat /svc/a/status'; rc -c 'exit 3'; ~ $status 'rc '[0-9]*': 3' && echo said", a + Array("said\n".utf8),
         ns, job: job, "rc runs rc, which runs programs and exits with its status")
  rcRuns(rc, "rc -e -c 'echo a; ~ a b; echo never'; ~ $status 'rc '[0-9]*': no match' && echo stopped",
         Array("a\nstopped\n".utf8), ns, job: job, "rc -e stops at a command that fails")
  rcRuns(rc, "x=`{ls /nope >[2=1]}; ~ $status 'ls '[0-9]*': errors' && echo $x; x=`{cat /svc/a/status /nope >[2=1]}; ~ $status 'cat '[0-9]*': can''t open /nope: file does not exist: ''/nope''' && echo fatal; x=`{ls -z >[2=1]}; ~ $status 'ls '[0-9]*': usage' && echo usage",
         Array("ls: /nope: file does not exist: '/nope'\nfatal\nusage\n".utf8), ns, job: job,
         "the commands say what 9front's do, and end with their exit strings")
  rcRuns(rc, "x=(a 'b c'); fn f { echo f $* }; rc -c 'echo $#x; f z'", Array("2\nf z\n".utf8), ns, job: job,
         "rc passes rc its lists and functions")
  // Split at : alone, the status keeps its newline.
  rcRuns(rc, "x=(a b); n=x; echo $$n; echo `:{cat /svc/a/status}", Array("a b\na first\n\n".utf8), ns, job: job,
         "rc takes $$x and `split{}")
  // Descriptors of their own (D46): a program's stderr apart from its
  // stdout, fds above 2, and <{} as /dev/fd/N.
  rcRuns(rc, "x=`{cat /nope}; echo $#x; y=`{cat /nope >[2=1]}; ~ $#y 0 || echo caught", Array("0\ncaught\n".utf8),
         ns, job: job, "rc gives a program a stderr of its own")
  rcRuns(rc, "cat /dev/fd/3 <[3]/svc/a/status", a, ns, job: job, "rc gives a program fd 3")
  // The manual, from bootfs (D86): a page found by name, one by its key,
  // and a page printed whole.
  rcRuns(rc, "man -w lookman; lookman launcher service grant; x=`{man 6 manifest}; ~ $x(1) 'MANIFEST(6)' && echo page",
         Array("/lib/man/1/man\nman 6 manifest # the launcher's service manifests\npage\n".utf8), ns, job: job,
         "rc runs man, lookman and a page")
  rcRuns(rc, "cat <{cat /svc/a/status} <{echo two}", a + Array("two\n".utf8), ns, job: job,
         "rc runs <{} on the device")
  // Where 9front forks, a copy of rc on a system of its own: a cd there is
  // its own (a pipeline's earlier stage, a subshell, a backquote, `&`),
  // and its programs start there; the last stage runs in rc.
  rcRuns(rc, "cd /svc; cat a/status; cd /; {cd /svc} | cat; @{cd /svc}; x=`{cd /svc}; {cd /svc; cat a/status} & wait; pwd; echo | cd /svc; pwd",
         a + a + Array("/\n/svc\n".utf8), ns, job: job, "rc's forks have directories of their own")
  // rfork: n a copy of rc's namespace, N an empty one (/bin gone with it,
  // so nothing runs), E what was given hidden, F every descriptor gone.
  rcRuns(rc, "rfork n; cat /svc/a/status; rfork N; cat /svc/a/status || echo gone", a + Array("gone\n".utf8), ns,
         job: job, "rc's rfork n and N")
  rcRuns(rc, "x=1; rc -c 'echo $x'; rfork E; rc -c 'echo $#x'; x=2; rc -c 'echo $x'; echo a; {rfork F; echo b}; echo c; exit ''",
         Array("1\n0\n2\na\n".utf8), ns, job: job, "rc's rfork E and F")
  // rfork e: a copy of the group, what's in it kept; a child's changes
  // reach rc's group, which it shares (D81).
  rcRuns(rc, "x=1; rfork e; rc -c 'echo $x; y=2; rc -c true'; cat /env/y", Array("1\n2\0".utf8), ns, job: job,
         "rc's rfork e, and the group its programs share")
  // A note posted to rc through /proc runs its sigint function (D87), at
  // its next look between commands.
  rcRuns(rc, "fn sigint {caught=yes}; echo interrupt >/proc/$pid/note; while(! ~ $caught yes) x=`{ls /proc}; echo caught",
         Array("caught\n".utf8), ns, job: job, "rc takes a note through /proc")
  // ps and kill over /proc (D79): kill names this process's note.
  if let me = try? Process.current(), let koid = try? me.info().koid {
    rcRuns(rc, "x=`{ps -a}; ~ $#x 0 && echo none; kill launch-test", Array("@{echo kill>/proc/\(koid)/note} # launch-test\n".utf8), ns,
           job: job, "rc runs ps and kill over /proc")
  }
  // A write a file refuses, as the launcher's ctl refuses a service it
  // doesn't know: echo says so, as 9front's does, and fails.
  rcRuns(rc, "echo restart nobody >[2=1] >/svc/launcher/ctl; ~ $status 'write error' && echo failed",
         Array("echo: write error: file does not exist\nfailed\n".utf8), ns, job: job,
         "rc's echo says when its write fails")
  // The board tools are rc scripts in /bin (D79): restart, given nothing,
  // says how it's used.
  rcRuns(rc, "restart >[2=1]; ~ $status *usage && echo said", Array("usage: restart service ...\nsaid\n".utf8), ns,
         job: job, "the board tools are rc scripts in /bin")
  // Files on fs(4)'s volume (D8): made, copied, moved, listed and removed.
  rcRuns(rc, "echo hello >/data/x; cp /data/x /data/y; mv /data/y /data/z; mkdir /data/d; cp /data/z /data/d; ls /data /data/d; cat /data/d/z; rm /data/x /data/z /data/d/z; rm /data/d; ls /data",
         Array("/data/apps\n/data/d\n/data/lib\n/data/x\n/data/z\n/data/d/z\nhello\n/data/apps\n/data/lib\n".utf8), ns, job: job, data: true,
         "rc makes, copies, moves and removes files on /data")
  // Settings on /data/Settings (D113) and recorded grants in Grants
  // (D111): written, then read, changed, listed and revoked by rc's attr.
  check(Settings.set(Settings.repeatDelay, .int(400), ns) && Grants.record("tile", "shortcuts", true, ns),
        "a setting and a recorded grant on /data/Settings")
  rcRuns(rc, "attr /data/Settings/Keyboard Keyboard:RepeatDelay; attr /data/Settings/Keyboard Keyboard:RepeatDelay 250; attr /data/Settings/Grants; attr -d /data/Settings/Grants Grants:tile.shortcuts",
         Array("400\nGrants:tile.shortcuts true\n".utf8), ns, job: job, data: true,
         "rc's attr reads, sets, lists and revokes on /data/Settings")
  check(Settings.value(Settings.repeatDelay, ns) == .int(250)
          && Grants.recorded("tile", "shortcuts", ns) == nil,
        "Settings and Grants see what rc's attr wrote and removed")
  rcOnCons(rc, ns, job: job)
  _ = consume memory  // rc is started from it until here
}

func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
  guard part.count <= bytes.count else { return part.isEmpty }
  for i in 0...(bytes.count - part.count) where Array(bytes[i..<(i + part.count)]) == part { return true }
  return false
}

@main struct LaunchTest {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(start)
    } catch {
      print("launch-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    if start.args.count == 2 && same(start.args[1], "page-cache") {
      pageCacheOnly(ns)
      print("launch-test: \(checks - failures) of \(checks) checks passed")
      Process.exit(code: failures == 0 ? 0 : 1)
    }
    // `launch-test desktop-memory`: the idle desktop's resident memory
    // (desktop.rss), in the image vx bench boots for it on the board.
    if start.args.count == 2 && same(start.args[1], "desktop-memory") {
      desktopMemory(ns)
      print(failures == 0 ? "desktop-memory: passed" : "desktop-memory: FAILED, \(failures) checks")
      Process.exit(code: failures == 0 ? 0 : 1)
    }
    // `launch-test files`: every file budget and the cipher's, as the
    // services boot runs them, from a board's cpu session (D153: on an
    // encrypted volume). Its files stay on /data, as they do there.
    if start.args.count == 2 && same(start.args[1], "files") {
      fileBudgets(ns)
      cryptoBudgets()
      print("launch-test: \(checks - failures) of \(checks) checks passed")
      Process.exit(code: failures == 0 ? 0 : 1)
    }
    check(ns.mountPoints.count == 12 && same(ns.mountPoints[0], "/bin") && same(ns.mountPoints[1], "/data")
            && same(ns.mountPoints[2], "/dev") && same(ns.mountPoints[3], "/dev/kprint") && same(ns.mountPoints[4], "/env")
            && same(ns.mountPoints[5], "/lib") && same(ns.mountPoints[6], "/lib/man")
            && same(ns.mountPoints[7], "/mnt/console") && same(ns.mountPoints[8], "/mnt/plumb")
            && same(ns.mountPoints[9], "/net") && same(ns.mountPoints[10], "/proc") && same(ns.mountPoints[11], "/svc"),
          "the namespace is /bin, /data, /dev, /dev/kprint, /env, /lib, /lib/man, /mnt/console, /mnt/plumb, /net, /proc and /svc")
    environment(ns)

    // devmgr first: its status is still growing until it has bound.
    devices(ns)
    disk(ns)
    console(ns)
    plumbing(ns)
    gate(ns)
    documentedTrees(ns)

    // cat /svc/*/status
    let names = ((try? ns.list("/svc")) ?? []).map { $0.name }
    #if arch(x86_64)
      let expected = 11  // and the time service
    #else
      let expected = 10
    #endif
    check(names.count == expected && names.contains { same($0, "a") } && names.contains { same($0, "b") }
            && names.contains { same($0, "launcher") }
            && names.contains { same($0, "devmgr") } && names.contains { same($0, "env") }
            && names.contains { same($0, "net") } && names.contains { same($0, "cs") }
            && names.contains { same($0, "dns") } && names.contains { same($0, "9gate") }
            && names.contains { same($0, "fs") },
          "/svc holds what the manifest uses")
    // env is the launcher's groups (D81), with no status.
    for name in names where !same(name, "env") {
      let status = ns.readText("/svc/" + name + "/status")
      check(status != nil, "each /svc/*/status reads")
      if let status { print("launch-test: /svc/\(name)/status: \(status)") }
    }
    check(ns.readText("/svc/a/status").map { same($0, "a first\n") } ?? false, "a's status")
    check(ns.readText("/svc/b/peer").map { same($0, "a first\n") } ?? false, "b reaches a through its own /svc")
    let status = ns.readText("/svc/launcher/status") ?? ""
    check(hasLine(status, "a running restarts 0") && hasLine(status, "b running restarts 0")
            && hasLine(status, "launch-test running restarts 0"), "the launcher's status")

    // UTC (D48): the page every process maps, at least the launcher's
    // backstop; on amd64, the RTC's reading, which the time service set.
    let backstop: Int64 = 1_767_225_600 * 1_000_000_000
    let utc = Clock.realtime()
    check(utc >= backstop, "UTC reads the page, at least its backstop")
    #if arch(x86_64)
      let time = ns.readText("/svc/time/status") ?? ""
      check(time.utf8.starts(with: "set from rtc ".utf8), "the time service set UTC from the RTC")
      if let set = lastNumber(time) {
        check(utc >= set && utc - set < 60_000_000_000, "UTC follows the RTC's reading")
      } else {
        check(false, "UTC follows the RTC's reading")
      }
    #endif

    // rc runs `cat /svc/*/status` (V2's exit test): rc from /bin, given
    // this process's /svc and /bin, a job, and stdio;
    // what it writes is every status, in the glob's order. Tier 1: not on
    // rv64 yet.
    runRc(start, ns, names)

    // A crash, as the launcher's ctl makes one: a restarts (`restart always`).
    if var ctl = try? ns.open("/svc/launcher/ctl") {
      check((try? ctl.writeText("kill a")) != nil, "ctl kills a")
    } else {
      check(false, "ctl kills a")
    }
    var restarted = false
    let deadline = Clock.monotonic() + 5_000_000_000
    while !restarted && Clock.monotonic() < deadline {
      restarted = hasLine(ns.readText("/svc/launcher/status") ?? "", "a running restarts 1")
      if !restarted { sleep(until: Clock.monotonic() + 10_000_000) }
    }
    check(restarted, "a restarted")
    check(ns.readText("/svc/a/status").map { same($0, "a first\n") } ?? false, "the new a, by the same path")
    check(ns.readText("/svc/b/peer").map { same($0, "a first\n") } ?? false, "and through b")

    boardFiles(ns)
    files(ns)
    queries(ns)
    volumeManual(ns)
    volumeApps(ns)
    procs(ns)
    servicesMemory(ns)
    fileCopy()
    fileBudgets(ns)
    cryptoBudgets()
    print("launch-test: \(checks - failures) of \(checks) checks passed")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}

/// The services' resident memory (V2's exit: < 32 MiB), from the
/// The board tools' files (D79): /dev/kprint gives the log from its
/// oldest line kept, the launcher's own among them; /dev/reboot refuses
/// a command it doesn't know (and is never told one it does, here).
func boardFiles(_ ns: Namespace) {
  var log = ""
  if var k = try? ns.open("/dev/kprint"), let bytes = try? k.read(offset: 0, max: 32768) {
    log = String(decoding: bytes, as: UTF8.self)
  }
  check(log.utf8.split(separator: 0x0A).contains { $0.starts(with: "[".utf8) && $0.contains(0x3E) }
          && contains(Array(log.utf8), Array("launcher: ".utf8)), "/dev/kprint gives the log as the screen shows it")
  var refused = false
  if var reboot = try? ns.open("/dev/reboot") { refused = (try? reboot.writeText("nonsense\n")) == nil }
  check(refused, "/dev/reboot refuses what it doesn't know")
}

/// The manual on the volume (D105): vx disk put it at /data/lib/man, and
/// the manifest binds it before bootfs's, so /lib/man's pages are the
/// volume's, the same as bootfs's.
func volumeManual(_ ns: Namespace) {
  let fromVolume = ns.readText("/data/lib/man/1/rc")
  check(fromVolume.map { !$0.isEmpty } ?? false, "the volume holds the manual")
  check(ns.readText("/data/lib/man/index").map { holds($0, "\trc\t1\t") } ?? false, "and its index")
  let bound = ((try? ns.list("/lib/man")) ?? []).map { $0.name }
  check(bound.contains { same($0, "index") } && bound.contains { same($0, "1") }, "/lib/man lists the pages")
  if let fromVolume, let seen = ns.readText("/lib/man/1/rc") { check(fromVolume.utf8.elementsEqual(seen.utf8), "/lib/man/1/rc reads as the volume's") }
}

/// fs(4)'s queries, live queries, whole listings and mapped files (V4's
/// step 3) on /data: an index declared, a query through it, a live query
/// hearing a file appear, the whole listing a batched one kept, and a
/// file read from its mapping, then again once written.
func queries(_ ns: Namespace) {
  guard let channel = try? ns.connect("/data") else { return check(false, "/data takes fs's own calls") }
  var data = FsIPC.DirectoryClient(channel: channel)
  check((try? data.declareIndex("Test:Year", kind: 2, caseless: false)) != nil
          && ((try? data.indices()) ?? []).contains { same($0.name, "Test:Year") && !$0.building },
        "an index declared, and filled")
  guard var first = try? data.makeFile("q1"), (try? first.setAttribute(.int64("Test:Year", 1993))) != nil else {
    return check(false, "a file with an attribute")
  }
  let found = (try? data.query("Test:Year > 1990", scan: false)) ?? []
  check(found.count == 1 && same(found[0].path, "/q1"), "a query finds it through the index")
  guard let liveChannel = try? data.live("Test:Year > 1990", scan: false) else { return check(false, "a live query") }
  var live = FsIPC.LiveQueryClient(channel: liveChannel)
  func next() -> FsIPC.QueryChange? {
    guard case .changed(let c)? = try? live.nextEvent(deadline: Clock.monotonic() + 2_000_000_000) else { return nil }
    return c
  }
  let now = next(), current = next()
  check(now.map { same($0.path, "/q1") } ?? false && current?.kind == .current, "the live query's matches, then current")
  if var second = try? data.makeFile("q2") { _ = try? second.setAttribute(.int64("Test:Year", 2001)) }
  let appeared = next()
  check(appeared?.kind == .added && appeared.map { same($0.path, "/q2") } ?? false, "and a file as it matches")
  let batched = (try? data.listAll(attributes: ["Test:Year"])) ?? []
  var wholeCount = -1
  if let vmo = try? data.wholeListing(attributes: ["Test:Year"]), let size = try? VMO.size(vmo),
    let m = try? VMO.map(vmo, length: (size + 4095) & ~4095, writable: false), let r = ListingVMO.Reader(m.read(at: 0, count: size))
  {
    wholeCount = r.count
  }
  check(!batched.isEmpty && wholeCount == batched.count, "the whole listing is the batched one")
  _ = try? first.write(Array("mapped bytes".utf8))
  let cache = FileCache(ns)
  let before = (try? cache.read("/data/q1", count: 64)) ?? []
  _ = try? first.write(Array("MAPPED".utf8))
  let after = (try? cache.read("/data/q1", count: 64)) ?? []
  check(before == Array("mapped bytes".utf8) && after == Array("MAPPED bytes".utf8) && cache.misses == 1,
        "a mapped file reads from memory, kept current")
}

/// fs(4)'s volume at /data (D8), on the virtio disk's taisce partition: a
/// file written and read back, committed within the volume's delay, and
/// there again through /svc/fs/volume once fs has restarted.
func files(_ ns: Namespace) {
  check(hasLine(ns.readText("/svc/fs/status") ?? "", "volume taisce"), "fs serves the volume vx disk made, labelled taisce")
  // Push and run is the cpu images' alone (etc/launcher/push): here the
  // launcher made no bin on the volume, and runs nothing from it.
  check((try? ns.open("/svc/fs/volume/bin")) == nil, "a normal image has no /dev/bin to push to")
  /// The groups fs has committed, from its status's `commits` line.
  func commits() -> Int64 {
    let status = ns.readText("/svc/fs/status") ?? ""
    for line in status.utf8.split(separator: 0x0A) where line.starts(with: "commits ".utf8) {
      return lastNumber(String(decoding: line, as: UTF8.self)) ?? -1
    }
    return -1
  }
  let before = commits()
  var made = false
  if var f = try? ns.create("/data/kept", kind: .file), (try? f.writeText("kept\n")) != nil { made = true }
  check(made && (ns.readText("/data/kept").map { same($0, "kept\n") } ?? false), "a file on /data reads back")
  // Read through its VMO, a pager's (D131): status's `files N resident B
  // dirty B paged`. N, not the last number: dirty is 0 once a group commits.
  var paged = false
  for line in (ns.readText("/svc/fs/status") ?? "").utf8.split(separator: 0x0A)
  where line.starts(with: "files ".utf8) && line.reversed().starts(with: " paged".utf8.reversed()) {
    let words = line.split(separator: 0x20)
    paged = words.count > 1 && (lastNumber(String(decoding: words[1], as: UTF8.self)) ?? 0) > 0
  }
  check(paged, "fs reads files through VMOs a pager fills")
  // Each wait below is for a state that must come; 60 s only ends a hang.
  let deadline = Clock.monotonic() + 60_000_000_000
  while commits() <= before && Clock.monotonic() < deadline { sleep(until: Clock.monotonic() + 50_000_000) }
  check(before >= 0 && commits() > before, "the volume commits within its delay")
  if var ctl = try? ns.open("/svc/launcher/ctl") {
    check((try? ctl.writeText("kill fs")) != nil, "ctl kills fs")
  } else {
    check(false, "ctl kills fs")
  }
  var restarted = false
  let again = Clock.monotonic() + 60_000_000_000
  while !restarted && Clock.monotonic() < again {
    restarted = hasLine(ns.readText("/svc/launcher/status") ?? "", "fs running restarts 1")
    if !restarted { sleep(until: Clock.monotonic() + 10_000_000) }
  }
  check(restarted, "fs restarted")
  // Running is not yet serving: the new fs opens its volume after the
  // launcher has started it, so each read is waited for.
  func readsBack(_ path: String) -> Bool {
    let until = Clock.monotonic() + 60_000_000_000
    while Clock.monotonic() < until {
      if ns.readText(path).map({ same($0, "kept\n") }) ?? false { return true }
      sleep(until: Clock.monotonic() + 10_000_000)
    }
    return false
  }
  check(readsBack("/svc/fs/volume/kept"), "the new fs finds the file on the disk the RAM disk kept")
  check(readsBack("/data/kept"), "/data reconnects to the new fs (PA_NS_RECONNECT)")
  // Settings and recorded grants across every architecture (D113, D111).
  check(Settings.value(Settings.theme, ns) == .string("platinum-indigo")
          && Settings.set(Settings.clock24, .bool(false), ns)
          && Settings.value(Settings.clock24, ns) == .bool(false),
        "Settings reads defaults and persists a change on /data/Settings")
  check(Grants.record("paint", "cam", false, ns)
          && Grants.list(ns) == [Grants.Entry(app: "paint", service: "cam", allowed: false)]
          && Grants.revoke("paint", "cam", ns)
          && Grants.recorded("paint", "cam", ns) == nil,
        "Grants records, lists and revokes on /data/Settings/Grants")
}

/// launcher's `memory`: each service's private and scaled-shared bytes,
/// with what it started, summed over every service but this one (a test,
/// not a service) and the launcher's own, after the checks above have
/// used them. The bench judges the budget (vx bench's services boot);
/// here, only that the launcher says it for each.
func servicesMemory(_ ns: Namespace) {
  guard let text = ns.readText("/svc/launcher/memory") else { return check(false, "the launcher's memory reads") }
  var total: UInt64 = 0, lines = 0
  for line in text.utf8.split(separator: 0x0A) {
    let words = line.split(separator: 0x20).map { Array($0) }
    guard words.count == 9, let privateBytes = decimal(words[4]), let scaled = decimal(words[8]) else {
      return check(false, "the launcher's memory lines")
    }
    lines += 1
    print("launch-test: memory \(String(decoding: line, as: UTF8.self))")
    if words[0] != Array("launch-test".utf8) { total += privateBytes + scaled }
  }
  check(lines >= 5 && total > 0, "the launcher says each service's memory")
  print("launch-test: budget name=services.rss value=\(total) unit=bytes limit=33554432")
}

/// desktop.rss (performance.md): every service's private and scaled bytes, but
/// for this program's, 45 s after the kernel's entry with nobody at the desk.
/// The desktop has to be there for the figure to mean anything, so its window
/// server, Tracker and Deskbar must each hold memory.
func desktopMemory(_ ns: Namespace) {
  Sys.sleep(until: 45_000_000_000)
  guard let text = ns.readText("/svc/launcher/memory") else { return check(false, "the launcher's memory reads") }
  var total: UInt64 = 0, desktop = 0
  for line in text.utf8.split(separator: 0x0A) {
    let words = line.split(separator: 0x20).map { Array($0) }
    guard words.count == 9, let privateBytes = decimal(words[4]), let scaled = decimal(words[8]) else {
      return check(false, "the launcher's memory lines")
    }
    print("desktop-memory: \(String(decoding: line, as: UTF8.self))")
    if words[0] == Array("desktop-memory".utf8) { continue }
    total += privateBytes + scaled
    let shown = words[0] == Array("windows".utf8) || words[0] == Array("tracker".utf8) || words[0] == Array("deskbar".utf8)
    if shown && privateBytes > 0 { desktop += 1 }
  }
  check(desktop == 3, "the window server, Tracker and Deskbar run")
  print("  budget name=desktop.rss value=\(total) unit=bytes limit=268435456")
}

/// node.file_copy (D103): 64 MiB copied between two memory files of a
/// tree of its own, on a dispatcher thread of its own, through NodeFile,
/// a preferred size a read and write: on their rings once they move bulk,
/// the writes behind waited for at the end. In nanoseconds; the bench
/// judges it (the services boot), here only that it ran and copied.
func fileCopy() {
  let size = 64 << 20
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    let source = try VMO.create(size: size)
    let piece = (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 10) }
    do {
      let m = try VMO.map(source, length: size)
      for i in 0..<(size >> 20) { m.write(piece, at: i << 20) }
    }
    tree.memory("source", source, size: UInt64(size), executable: false)
    try tree.memory("copy", growable: try VMO.create(size: size), capacity: UInt64(size))
    let thread = try Thread.spawn { try? dispatcher.run() }
    let ends = try Channel.create()
    try tree.serve(ends.b)
    var root = NodeIPC.NodeClient(channel: ends.a)
    var copied = false, onRings = false
    var elapsed: Int64 = 0
    do throws(NodeIPC.NodeClient.Failure) {
      var from = NodeFile(try root.open("source")), to = NodeFile(try root.open("copy"))
      let start = Clock.monotonic()
      var at: UInt64 = 0
      while true {
        let bytes = try from.read(offset: at, max: NodeFile.preferredIO)
        if bytes.isEmpty { break }
        try to.write(offset: at, bytes)
        at += UInt64(bytes.count)
      }
      try to.finish()
      elapsed = Clock.monotonic() - start
      onRings = from.onRing && to.onRing
      let tail = try root.read("copy", offset: UInt64(size - 4096), max: 4096)
      copied = at == UInt64(size) && tail == Array(piece[((1 << 20) - 4096)...])
    } catch {}
    check(copied, "64 MiB copied between two memory files")
    check(onRings, "on their rings")
    if copied { print("launch-test: budget name=node.file_copy value=\(elapsed) unit=ns limit=256000000 target=64000000") }
    dispatcher.stop()
    _ = try? Thread.join(thread)
    dispatcher.removeAll()
  } catch {
    check(false, "a tree for node.file_copy")
  }
}

/// `bytes` as a decimal number, if they are one.
func decimal(_ bytes: [UInt8]) -> UInt64? {
  guard !bytes.isEmpty else { return nil }
  var n: UInt64 = 0
  for b in bytes {
    guard b >= 0x30 && b <= 0x39 else { return nil }
    n = n * 10 + UInt64(b - 0x30)
  }
  return n
}

/// /proc (D79): a directory for each process under the launcher's job,
/// with Plan 9's status line; a note posted through it kills a process
/// that doesn't take notes (D87), which the launcher then restarts.
func procs(_ ns: Namespace) {
  let names = ((try? ns.list("/proc")) ?? []).map { $0.name }
  check(names.count >= 8, "/proc lists the services' processes")
  /// The koid of the process whose status starts with `service` and a blank.
  func koid(_ service: String) -> String? {
    let prefix = Array(service.utf8) + [0x20]
    for n in ((try? ns.list("/proc")) ?? []).map({ $0.name }) {
      guard let status = ns.readText("/proc/" + n + "/status") else { continue }
      if Array(status.utf8.prefix(prefix.count)) == prefix && hasWord(status, "Running") { return n }
    }
    return nil
  }
  guard let a = koid("a") else { return check(false, "/proc has a's status") }
  let status = ns.readText("/proc/" + a + "/status") ?? ""
  print("launch-test: /proc/\(a)/status: \(status)")
  check(status.utf8.count == 27 + 1 + 27 + 1 + 11 + 9 * 12 + 1, "its status is Plan 9's line")
  check(ns.readText("/proc/" + a + "/args").map { same($0, "a") } ?? false, "its args")
  if var note = try? ns.open("/proc/" + a + "/note") {
    check((try? note.writeText("interrupt\n")) != nil, "a note posted through /proc")
  } else {
    check(false, "a note posted through /proc")
  }
  var restarted = false
  let deadline = Clock.monotonic() + 5_000_000_000
  while !restarted && Clock.monotonic() < deadline {
    restarted = hasLine(ns.readText("/svc/launcher/status") ?? "", "a running restarts 2")
    if !restarted { sleep(until: Clock.monotonic() + 10_000_000) }
  }
  check(restarted, "kills it, and a restarts")
  check(ns.readText("/proc/" + a + "/status") == nil, "its directory goes with it")
}

/// Whether `text` holds `word` between blanks.
func hasWord(_ text: String, _ word: String) -> Bool {
  let w = Array(word.utf8)
  return text.utf8.split(separator: 0x20).contains { Array($0) == w }
}

/// The middle of `samples` sorted, or the one at `fraction` of the way.
func percentile(_ samples: [Int64], _ fraction: Double) -> Int64 {
  let sorted = samples.sorted()
  return sorted.isEmpty ? 0 : sorted[Swift.min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))]
}

/// An encrypted volume's cipher (D153): a 4 KiB block encrypted with
/// AES-256-XTS, the median of 1000. Its limit is the CPU's instructions';
/// without them (rv64) the software's time is reported.
func cryptoBudgets() {
  let xts = AESXTS(key: (0..<64).map { UInt8($0) })
  var block = [UInt8](repeating: 0x5A, count: 4096)
  var times: [Int64] = []
  for unit in 0..<1000 {
    let t = Clock.monotonic()
    xts.encrypt(&block, firstUnit: UInt64(unit))
    times.append(Clock.monotonic() - t)
  }
  var back = block
  xts.decrypt(&back, firstUnit: 999)
  xts.encrypt(&back, firstUnit: 999)
  check(back == block, "a block decrypted and encrypted again")
  let limit = AESXTS.hardware ? " limit=10000" : ""
  print("launch-test: budget name=crypto.aes_xts_4k value=\(percentile(times, 0.5)) unit=ns\(limit)")
}

/// V4's file budgets (docs/performance.md, D105), on /data: a cached 4
/// KiB read (a mapped file's, through FileCache), the same of a page
/// evicted, 64 MiB read cold through Node (D131), a live query's update,
/// fsync's p99 (reported: a board judges it), a group commit of 64, four
/// readers of a mapped file against one, and, where timing is real, a
/// warm whole listing of 100k entries.
func fileBudgets(_ ns: Namespace) {
  guard let channel = try? ns.connect("/data") else { return check(false, "/data for the file budgets") }
  var data = FsIPC.DirectoryClient(channel: channel)
  guard var file = try? data.makeFile("bench"), (try? file.write([UInt8](repeating: 0x5A, count: 4096))) != nil else {
    return check(false, "a file for the budgets")
  }
  // A cached 4 KiB read.
  let cache = FileCache(ns)
  _ = try? cache.read("/data/bench", count: 4096)
  var reads: [Int64] = []
  for _ in 0..<2000 {
    let t = Clock.monotonic()
    guard (try? cache.read("/data/bench", count: 4096))?.count == 4096 else { break }
    reads.append(Clock.monotonic() - t)
  }
  check(reads.count == 2000, "a 4 KiB file read from its mapping, 2000 times")
  print("launch-test: budget name=fs.read_4k value=\(percentile(reads, 0.5)) unit=ns limit=5000")

  pageCacheBudgets(ns, &data, &file)

  // A live query's update: a change made, until its event comes.
  var updates: [Int64] = []
  if (try? data.declareIndex("Bench:N", kind: 2, caseless: false)) != nil,
    let liveChannel = try? data.live("Bench:N > 0", scan: false)
  {
    var live = FsIPC.LiveQueryClient(channel: liveChannel)
    _ = try? live.nextEvent(deadline: Clock.monotonic() + 2_000_000_000)  // current
    for i in 1...20 {
      let t = Clock.monotonic()
      guard (try? file.setAttribute(.int64("Bench:N", Int64(i)))) != nil,
        case .changed? = try? live.nextEvent(deadline: Clock.monotonic() + 2_000_000_000)
      else { break }
      updates.append(Clock.monotonic() - t)
    }
  }
  check(updates.count == 20, "a live query's 20 updates")
  print("launch-test: budget name=fs.live_update value=\(percentile(updates, 0.5)) unit=ns limit=1000000")

  // fsync: a small write, then the file's sync (the intent log).
  var syncs: [Int64] = []
  for i in 0..<100 {
    guard (try? file.write([UInt8(truncatingIfNeeded: i)], at: 0)) != nil else { break }
    let t = Clock.monotonic()
    guard (try? file.sync()) != nil else { break }
    syncs.append(Clock.monotonic() - t)
  }
  check(syncs.count == 100, "100 fsyncs")
  print("launch-test: budget name=fs.fsync_p99 value=\(percentile(syncs, 0.99)) unit=ns")

  // A group commit of 64: 64 files written (ten a batch: a walk to each,
  // its write, a walk back), then the directory's sync.
  var made = 0
  for i in 0..<64 where (try? data.makeFile("group\(i)")) != nil { made += 1 }
  var commits: [Int64] = []
  if made == 64, var dir = try? ns.open("/data") {
    for round in 0..<20 {
      var wrote = true
      var i = 0
      while i < 64 && wrote {
        var ops: [NodeIPC.Op] = []
        for j in i..<Swift.min(i + 10, 64) {
          ops += [.walk(names: ["group\(j)"]), .write(offset: 0, data: [UInt8](repeating: UInt8(round), count: 512)),
                  .walk(names: [".."])]
        }
        wrote = (try? dir.run(ops)) != nil
        i += 10
      }
      let t = Clock.monotonic()
      guard wrote, (try? data.sync()) != nil else { break }
      commits.append(Clock.monotonic() - t)
    }
  }
  check(commits.count == 20, "20 group commits of 64")
  print("launch-test: budget name=fs.commit_64_p99 value=\(percentile(commits, 0.99)) unit=ns limit=20000000")

  // Four readers of a mapped file at once, against one alone.
  if let mapped = try? file.mapped() {
    final class Reader: @unchecked Sendable {
      let data: MappedData
      init(_ data: MappedData) { self.data = data }
      /// Into a buffer of its own: readers at once share no allocator.
      func run() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        unsafe buffer.withUnsafeMutableBytes { b in for _ in 0..<100_000 { _ = unsafe data.read(into: b) } }
      }
    }
    let reader = Reader(mapped)
    var t = Clock.monotonic()
    reader.run()
    let one = Clock.monotonic() - t
    t = Clock.monotonic()
    var threads: [UInt32] = []
    for _ in 0..<4 { if let h = try? Thread.spawn({ reader.run() }) { threads.append(h.release()) } }
    for raw in threads { _ = try? Thread.join(Handle(raw: raw)) }
    let four = Clock.monotonic() - t
    check(threads.count == 4 && one > 0, "four readers of a mapped file")
    print("launch-test: budget name=fs.readers_4_x100 value=\(one > 0 ? four * 100 / one : 0) unit=count limit=151")
  } else {
    check(false, "a mapped file for the readers")
  }

  // 100k entries listed whole, warm: where timing is real, as creating
  // them under TCG would take minutes. Sixteen made a message.
  guard Clock.timingIsReal else { return }
  guard var dir = try? data.makeDirectory("listing"), let raw = try? data.walk(to: "listing") else {
    return check(false, "a directory for the listing")
  }
  var node = NodeIPC.NodeClient(channel: raw)
  made = 0
  while made < 100_000 {
    var ops: [NodeIPC.Op] = []
    for i in made..<Swift.min(made + 16, 100_000) { ops += [.create(name: "e\(i)", kind: .file), .walk(names: [".."])] }
    do throws(NodeIPC.NodeClient.Failure) { _ = try node.run(ops) } catch {
      print("launch-test: making entries stopped at \(made): \(NamespaceError(error).text)")
      break
    }
    made += ops.count / 2
  }
  check(made == 100_000, "100k entries made")
  _ = try? dir.listAll(attributes: [])  // served whole, so kept
  func whole() -> Int {
    guard let vmo = try? dir.wholeListing(attributes: []), let size = try? VMO.size(vmo),
      let m = try? VMO.map(vmo, length: (size + 4095) & ~4095, writable: false),
      let r = ListingVMO.Reader(m.read(at: 0, count: size))
    else { return -1 }
    return r.count
  }
  _ = whole()  // its VMO built
  let t = Clock.monotonic()
  let count = whole()
  let elapsed = Clock.monotonic() - t
  check(count == 100_000, "the 100k entries listed whole")
  print("launch-test: budget name=fs.list_100k value=\(elapsed) unit=ns limit=100000000")
}

/// The page cache's budgets (D131): a 4 KiB read of a page evicted (of
/// `file`, a page of 0x5A), the pager's round trip and a device read
/// from its mapping; and 64 MiB read cold through Node, the read-ahead.
func pageCacheBudgets(_ ns: Namespace, _ data: inout FsIPC.DirectoryClient, _ file: inout FsIPC.FileClient) {
  if (try? file.sync()) != nil, let refaults = refaults(&file) {
    check(refaults.count == 200, "a 4 KiB page read again after its eviction, 200 times")
    print("launch-test: budget name=fs.refault_4k value=\(percentile(refaults, 0.5)) unit=ns limit=100000")
  } else {
    check(false, "the file mapped and written back for the refaults")
  }
  seqRead(ns, &data)
}

/// `launch-test page-cache`: those budgets alone, in files of their own
/// on /data (removed after), as a board's cpu session runs them.
func pageCacheOnly(_ ns: Namespace) {
  guard let channel = try? ns.connect("/data") else { return check(false, "/data for the page cache's budgets") }
  var data = FsIPC.DirectoryClient(channel: channel)
  guard var file = try? data.makeFile("refault"), (try? file.write([UInt8](repeating: 0x5A, count: 4096))) != nil else {
    return check(false, "a file for the refaults")
  }
  pageCacheBudgets(ns, &data, &file)
  if var node = try? ns.open("/data/refault") { _ = try? node.remove() }
}

/// Whether `vmo`'s first `pages` pages went: hinted DONT_NEED, then
/// evicted. A pass whose harvest finds a page touched since (fs wrote it)
/// undoes its hint, so up to three.
func evicted(_ vmo: borrowing Handle, pages: Int) -> Bool {
  var gone = 0
  for _ in 0..<3 where gone < pages {
    guard (try? VMO.dontNeed(vmo, offset: 0, length: pages * 4096)) != nil,
      let n = try? VMO.evictHinted(pages: pages - gone)
    else { return false }
    gone += n
  }
  return gone >= pages
}

/// `file`'s first page, written back, read from its mapping 200 times,
/// each after its eviction: the times (fewer if a page wouldn't go), or
/// nil if it wouldn't map. Each read must come back whole.
func refaults(_ file: inout FsIPC.FileClient) -> [Int64]? {
  guard let map = try? file.map(), let mapping = try? VMO.map(map.data, length: 4096, writable: false) else {
    return nil
  }
  var times: [Int64] = []
  var buffer = [UInt8](repeating: 0, count: 4096)
  var whole = true
  for _ in 0..<200 {
    guard evicted(map.data, pages: 1) else { break }
    let t = Clock.monotonic()
    unsafe buffer.withUnsafeMutableBytes { b in
      unsafe b.copyMemory(from: UnsafeRawBufferPointer(start: mapping.address, count: 4096))
    }
    times.append(Clock.monotonic() - t)
    whole = whole && buffer.allSatisfy { $0 == 0x5A }
  }
  check(whole, "a page read after its eviction comes back whole")
  return times
}

/// 64 MiB written, written back and evicted, then read through Node (on
/// its ring after the first read), timed; the file goes after. No limit
/// until a board run sets one.
func seqRead(_ ns: Namespace, _ data: inout FsIPC.DirectoryClient) {
  let size = 64 << 20
  guard var made = try? data.makeFile("seq"), let raw = try? ns.open("/data/seq") else {
    return check(false, "a file for the sequential read")
  }
  var out = NodeFile(raw)
  let chunk = [UInt8](repeating: 0xA5, count: NodeFile.preferredIO)
  var at = 0
  while at < size, (try? out.write(offset: UInt64(at), chunk)) != nil { at += chunk.count }
  guard at == size, (try? out.finish()) != nil, (try? made.sync()) != nil, let map = try? made.map() else {
    return check(false, "64 MiB written")
  }
  check(evicted(map.data, pages: size / 4096), "and evicted")
  guard let rawIn = try? ns.open("/data/seq") else { return check(false, "the file opened again") }
  var input = NodeFile(rawIn)
  var got = 0
  var same = true
  let t = Clock.monotonic()
  var stopped = "ended"
  while got < size {
    do {
      let bytes = try input.read(offset: UInt64(got), max: NodeFile.preferredIO)
      if bytes.isEmpty {
        stopped = "an empty read"
        break
      }
      same = same && bytes.first == 0xA5 && bytes.last == 0xA5
      got += bytes.count
    } catch {
      stopped = "\(error)"
      break
    }
  }
  let elapsed = Clock.monotonic() - t
  if got != size || !same {
    print("launch-test: the sequential read stopped at \(got) of \(size) bytes after \(elapsed) ns (\(stopped)), contents \(same ? "right" : "wrong")")
  }
  check(got == size && same, "64 MiB read cold through Node")
  print("launch-test: budget name=fs.seq_read_64m value=\(elapsed) unit=ns")
  if var node = try? ns.open("/data/seq") { _ = try? node.remove() }
}
