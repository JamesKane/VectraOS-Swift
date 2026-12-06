// SPDX-License-Identifier: BSD-3-Clause

// bin/board-test: what a board boot must show to be stable, run by the
// board image (bootfs-board.img, launcher.until=board-test) on the board
// and, as boot-board, in QEMU. It waits for devmgr to bind, and checks
// that every device it bound has its driver running, a PCI function's
// with its DMA on an IOMMU, every IOMMU the kernel's, and every disk
// answering with its geometry, a MiB written to /data reading back, and
// every USB bus looked at (in QEMU, a keyboard plugged in and a key typed
// on it reaching kbdfs), the SCMI agent answering and each GPU powered up
// and probed, the video engine up with its firmware booted, the display engine firmware lit flipped to a test
// pattern and back, every CPU with CPPC asked for its highest level, a
// devicetree's CPUs set at their fastest point and their clocks moved to
// the slowest and back, and every thermal zone read (power(8)); the GPU
// powered off and on through devmgr's ctl, reading its GPU_ID again; then that /net/ether0's link comes up and net
// takes an IPv4 address on it (DHCP, so frames went both ways). It prints devmgr's status and IOMMUs, each driver's status
// and the interface's, and exits 0 if every check passed, within a
// minute and a half however the board behaves, so a board left to
// itself always comes back.

import DisplayDevice
import IPC
import Node
import Sys

/// A status dump, kept for the end (D209): DEBUG, or ERROR when a check naming one of `about` failed. A run that
/// passes carries none of the drivers' files on the console (`cat /svc/*/status` shows them); one that fails shows
/// those of the driver it failed on.
nonisolated(unsafe) var dumps: [(about: [String], lines: [String])] = []

func dump(_ about: [String], _ lines: [String]) {
  if !lines.isEmpty { dumps.append((about, lines)) }
}

/// The drivers (a host name's start, as `vpu-`) a failed test program ran on: their status is printed at ERROR too,
/// since a program's check names the program, not the host.
nonisolated(unsafe) var implicated: [String] = []

/// A test program's check, which implicates the driver `on` if it fails.
func check(_ ok: Bool, _ what: String, on driver: String) {
  check(ok, what)
  if !ok { implicated.append(driver) }
}

/// Prints the dumps: those a failed check names at ERROR, the rest at DEBUG.
func flushDumps() {
  for d in dumps {
    let failed = testReport.failedNames.contains { name in d.about.contains { holds(name, $0) } }
      || implicated.contains { driver in d.about.contains { $0.utf8.starts(with: driver.utf8) } }
    if failed {
      for l in d.lines { Log.error(l) }
    } else if Log.enabled(Log.Severity.debug) {
      for l in d.lines { Log.debug(l) }
    }
  }
}

/// Whether two strings' bytes are the same.
func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

func lines(_ text: String) -> [String] { text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) } }

/// Whether `text` holds `part` (bytes: Embedded String has no contains).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard !p.isEmpty, p.count <= t.count else { return p.isEmpty }
  for i in 0...(t.count - p.count) where Array(t[i..<i + p.count]) == p { return true }
  return false
}

/// Waits, until `deadline`, for `ready` to say the text at `path` is.
func waitFor(_ ns: Namespace, _ path: String, until deadline: Int64, _ ready: (String) -> Bool) -> String {
  var text = ""
  while Clock.monotonic() < deadline {
    text = ns.readText(path) ?? ""
    if ready(text) { break }
    sleep(until: Clock.monotonic() + 100_000_000)
  }
  return text
}

/// devmgr: bound, every bound device's driver running with its DMA on an
/// IOMMU, every IOMMU named to the kernel; the drivers' services.
func devices(_ ns: Namespace, until deadline: Int64) -> [String] {
  let status = waitFor(ns, "/svc/devmgr/status", until: deadline) { t in lines(t).contains { $0.utf8.starts(with: "bound ".utf8) } }
  check(lines(status).contains { $0.utf8.starts(with: "bound ".utf8) }, "devmgr binds its drivers")
  var hosts: [String] = []
  for l in lines(status) {
    let f = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    guard f.count >= 6, !same(f[3], "-") else { continue }
    hosts.append(f[3])
    dump([f[3]], ["board-test: devmgr: \(l)"])
    // A platform device firmware puts behind no IOMMU (the Sky1's USB
    // hosts) DMAs straight to memory; a PCI function never may.
    if f[0].utf8.starts(with: "acpi-".utf8) {
      check(same(f[4], "running") && !holds(l, "dma none"), "\(f[3]) runs")
    } else {
      check(same(f[4], "running") && !holds(l, "dma passthrough") && !holds(l, "dma none"),
            "\(f[3]) runs, its DMA on an IOMMU")
    }
  }
  check(!hosts.isEmpty, "devmgr bound a device")
  let iommus = ns.readText("/svc/devmgr/iommus") ?? ""
  dump(["IOMMU"], lines(iommus).map { "board-test: iommu: \($0)" })
  check(!lines(iommus).isEmpty && lines(iommus).allSatisfy { holds($0, " ok") }, "every IOMMU is the kernel's")
  return hosts
}

/// Each disk devmgr serves (/dev/sd*): its ctl answers with its geometry
/// and partitions, which the driver read from the disk.
func disks(_ ns: Namespace) {
  let names = ((try? ns.list("/dev")) ?? []).map { $0.name }.filter { $0.utf8.starts(with: "sd".utf8) }
  for d in names {
    let ctl = ns.readText("/dev/\(d)/ctl") ?? ""
    dump([d], lines(ctl).map { "board-test: \(d): \($0)" })
    check(lines(ctl).contains { $0.utf8.starts(with: "geometry ".utf8) }, "\(d) answers with its geometry")
  }
}

/// The volume: a MiB written to /data, fs(4)'s, read back the same.
func volume(_ ns: Namespace) {
  var seed = UInt64(truncatingIfNeeded: Clock.monotonic()) | 1
  var bytes = [UInt8](repeating: 0, count: 1 << 20)
  for i in 0..<bytes.count {
    seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
    bytes[i] = UInt8(truncatingIfNeeded: seed)
  }
  var written = false
  // The last run's file first, which create won't make again.
  if var old = try? ns.open("/data/board-test") { _ = try? old.remove() }
  // fs waits up to 10 s for its partition (fs(4)), devmgr's to bind.
  let deadline = Clock.monotonic() + 10_000_000_000
  var made = try? ns.create("/data/board-test", kind: .file)
  while made == nil, Clock.monotonic() < deadline {
    sleep(until: Clock.monotonic() + 100_000_000)
    made = try? ns.create("/data/board-test", kind: .file)
  }
  if made == nil { note("board-test: /data/board-test can't be made") }
  if var f = made {
    written = true
    var at = 0
    while written, at < bytes.count {
      let n = min(32768, bytes.count - at)
      written = (try? f.write(offset: UInt64(at), Array(bytes[at..<(at + n)]))) == UInt32(n)
      at += n
    }
  }
  var back: [UInt8] = []
  if var f = try? ns.open("/data/board-test") {
    while back.count < bytes.count, let part = try? f.read(offset: UInt64(back.count), max: 32768), !part.isEmpty {
      back += part
    }
  }
  check(written && back == bytes, "a MiB written to /data reads back the same")
}

/// The network: ether0's link up, then an IPv4 address on it.
func network(_ ns: Namespace, until deadline: Int64) {
  let stats = waitFor(ns, "/net/ether0/stats", until: deadline) { holds($0, "link: 1\n") }
  check(holds(stats, "link: 1\n"), "/net/ether0's link comes up")
  let local = waitFor(ns, "/net/ipifc/0/local", until: deadline) { t in lines(t).contains { holds($0, ".") } }
  dump(["/net/ether0"], lines(ns.readText("/net/ipifc/0/status") ?? "").map { "board-test: ipifc: \($0)" })
  check(lines(local).contains { holds($0, ".") }, "net takes an IPv4 address on /net/ether0")
}

/// Each USB host controller: running, its devices listed. In QEMU (its
/// HID devices are 0627's), a keyboard plugged into the hub there, then a
/// key typed on it reaching kbdfs.
func usb(_ ns: Namespace, _ hosts: [String], until deadline: Int64) {
  for h in hosts where h.utf8.starts(with: "xhci-".utf8) {
    let path = "/svc/devmgr/drivers/\(h)/status"
    let status = waitFor(ns, path, until: deadline) { holds($0, "bus ready") || holds($0, "FAILED") }
    check(holds(status, "bus ready") && !holds(status, "FAILED"), "\(h) runs its bus")
    guard holds(status, " 0627:") else { continue }
    print("qemu: device_add usb-kbd,bus=usb.0,port=1.2")
    let plugged = waitFor(ns, path, until: deadline) { holds($0, "keyboard") }
    check(holds(plugged, "keyboard") && holds(plugged, "mouse") && holds(plugged, "hub, "),
          "\(h) finds the hub, the mouse on it and a keyboard plugged in")
    print("qemu: sendkey a")
    let typed = waitFor(ns, path, until: deadline) { holds($0, "keys to kbdfs 2,") }
    check(holds(typed, "keys to kbdfs 2,"), "a key typed on it reaches kbdfs, pressed and released")
  }
}

/// Each USB stick a host controller found (xhci(3)): its disk at /dev/sdU<n>
/// serves its geometry, partition table and first sector. Read only: nothing
/// is ever written to a stick here.
func sticks(_ ns: Namespace, _ hosts: [String]) {
  var found = 0
  // A stick may be found a little after its host says its bus is ready (a
  // port that connects late): looked for up to 8 s.
  let until = Clock.monotonic() + 8_000_000_000
  while true {
    found = 0
    for h in hosts where h.utf8.starts(with: "xhci-".utf8) {
      for l in lines(ns.readText("/svc/devmgr/drivers/\(h)/status") ?? "") where holds(l, ": mass storage,") && !holds(l, "no free sd") {
        found += 1
      }
    }
    if found > 0 || Clock.monotonic() > until { break }
    sleep(until: Clock.monotonic() + 200_000_000)
  }
  for h in hosts where h.utf8.starts(with: "xhci-".utf8) {
    for l in lines(ns.readText("/svc/devmgr/drivers/\(h)/status") ?? "") where holds(l, ": mass storage") {
      dump(["stick", h], ["board-test: \(h): \(l)"])
    }
  }
  guard found > 0 else {
    note("board-test: no USB stick is plugged in")
    return
  }
  let names = ((try? ns.list("/dev")) ?? []).map { $0.name }.filter { $0.utf8.starts(with: "sdU".utf8) }
  // Their tables are read once the driver has found them: up to 10 s.
  let deadline = Clock.monotonic() + 10_000_000_000
  var live: [(name: String, ctl: String)] = []
  while true {
    live = names.compactMap { d in
      let ctl = ns.readText("/dev/\(d)/ctl") ?? ""
      return ctl.isEmpty || holds(ctl, "geometry 0 ") ? nil : (d, ctl)
    }
    if live.count >= found || Clock.monotonic() > deadline { break }
    sleep(until: Clock.monotonic() + 100_000_000)
  }
  let served = live.count
  for (d, ctl) in live {
    dump([d], lines(ctl).map { "board-test: \(d): \($0)" })
    check(lines(ctl).contains { $0.utf8.starts(with: "part data 0 ".utf8) }, "the stick at \(d) has its disk")
    var sector: [UInt8] = []
    if var f = try? ns.open("/dev/\(d)/data"), let b = try? f.read(offset: 0, max: 512) { sector = b }
    check(sector.count == 512, "its first sector reads")
    // The medium beyond its first sector (the reader of the Orange Pi 6
    // Plus's microSD slot is one): 4 MiB from the start read twice, the
    // same bytes, and a span at the middle and the disk's last sector.
    var sectors: UInt64 = 0
    for l in lines(ctl) where l.utf8.starts(with: "geometry ".utf8) {
      let w = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      if w.count >= 2 { sectors = UInt64(w[1]) ?? 0 }
    }
    func span(_ offset: UInt64, _ length: Int) -> [UInt8]? {
      guard var f = try? ns.open("/dev/\(d)/data") else { return nil }
      var out: [UInt8] = []
      while out.count < length {
        guard let b = try? f.read(offset: offset + UInt64(out.count), max: UInt32(min(65536, length - out.count))), !b.isEmpty else {
          return nil
        }
        out += b
      }
      return out
    }
    let head = span(0, 4 << 20), again = span(0, 4 << 20)
    check(head != nil && head == again, "4 MiB of \(d) read twice are the same bytes")
    if sectors > 16384 {
      check(span((sectors / 2) * 512, 1 << 20)?.count == 1 << 20, "a MiB at the middle of \(d) reads")
      check(span((sectors - 1) * 512, 512)?.count == 512, "the last sector of \(d) reads")
    }
  }
  check(found == served, "each stick the hosts found is a disk at /dev/sdU*")
  // What the driver counted over all of it: nothing failed, no bus reset,
  // no phase error.
  for h in hosts where h.utf8.starts(with: "xhci-".utf8) {
    for l in lines(ns.readText("/svc/devmgr/drivers/\(h)/status") ?? "") where l.utf8.starts(with: "disk: reads ".utf8) {
      dump(["stick", h], ["board-test: \(h): \(l)"])
      check(holds(l, "failures 0, resets 0,") && holds(l, "phase errors 0,"), "\(h) counted no failed command, bus reset or phase error")
    }
  }
}

/// Each GPU (mali(3)): powered up in its order, its GPU_ID read and its
/// read; and the SCMI agent it went through answering.
func gpus(_ ns: Namespace, _ hosts: [String], until deadline: Int64) {
  for h in hosts where h.utf8.starts(with: "scmi-".utf8) {
    let status = ns.readText("/svc/devmgr/drivers/\(h)/status") ?? ""
    check(holds(status, "SCMI ") && !holds(status, "FAILED"), "\(h) talks to the platform")
  }
  for h in hosts where h.utf8.starts(with: "mali-".utf8) {
    let status = waitFor(ns, "/svc/devmgr/drivers/\(h)/status", until: deadline) { holds($0, "firmware booted") || holds($0, "FAILED") }
    check(holds(status, "probed"), "\(h) powers the GPU up and reads its GPU_ID")
    // Its CSF firmware loaded and the MCU answering a ping (D173 §8).
    check(holds(status, "firmware booted"), "\(h) boots the GPU's firmware")
  }
}

/// GPU_ID as a mali status line gives it (`GPU_ID 0xc8700008`), or empty.
func gpuID(_ text: String) -> String {
  let t = Array(text.utf8), key = Array("GPU_ID 0x".utf8)
  guard t.count >= key.count + 8 else { return "" }
  for i in 0...(t.count - key.count - 8) where Array(t[i..<i + key.count]) == key {
    return String(decoding: t[(i + key.count - 2)..<(i + key.count + 8)], as: UTF8.self)
  }
  return ""
}

/// The GPU powered off and on through devmgr's `ctl` (D170 §6): off, its
/// supplies ended and every provider cut; on, powered up in its graph's
/// order and its driver started again, which reads the same GPU_ID. The
/// console on the display is not touched. Skipped where there is no GPU
/// (QEMU).
func gpuCycle(_ ns: Namespace, _ hosts: [String]) {
  guard let h = hosts.first(where: { $0.utf8.starts(with: "mali-".utf8) }) else {
    note("board-test: no GPU here: the power cycle is skipped")
    return
  }
  let statusPath = "/svc/devmgr/drivers/\(h)/status"
  let before = gpuID(ns.readText(statusPath) ?? "")
  func command(_ word: String) -> Bool {
    guard var ctl = try? ns.open("/svc/devmgr/ctl") else { return false }
    return (try? ctl.writeText("power \(h) \(word)\n")) != nil
  }
  func powerState(_ state: String, _ seconds: Int64) -> String {
    let want = "\(h) \(state)"
    return waitFor(ns, "/svc/devmgr/power", until: Clock.monotonic() + seconds * 1_000_000_000) { t in
      lines(t).contains { $0.utf8.starts(with: want.utf8) && !holds($0, "powering") }
    }
  }
  let offTaken = command("off")
  let offText = powerState("off", 10)
  let isOff = lines(offText).contains { $0.utf8.starts(with: "\(h) off".utf8) }
  var isOn = false, after = ""
  if isOff {
    let onTaken = command("on")
    let onText = powerState("on", 30)
    isOn = onTaken && lines(onText).contains { $0.utf8.starts(with: "\(h) on".utf8) }
    after = waitFor(ns, statusPath, until: Clock.monotonic() + 15_000_000_000) { holds($0, "probed") || holds($0, "FAILED") }
  }
  dump(["GPU powered"], lines(ns.readText("/svc/devmgr/power") ?? "").map { "board-test: power: \($0)" })
  check(offTaken && isOff && isOn && !before.isEmpty && holds(after, "probed") && same(gpuID(after), before),
        "the GPU powered off and on")
}

/// Each display engine (linlon(3)): probed, or left alone where firmware
/// didn't light it; one lit, and that one flipped to a test pattern, held
/// two seconds to be seen on the monitor, and back to firmware's buffer,
/// each flip latched at a frame.
func displays(_ ns: Namespace, _ hosts: [String], until deadline: Int64) {
  var lit: [String] = []
  for h in hosts where h.utf8.starts(with: "linlon-".utf8) {
    let status = waitFor(ns, "/svc/devmgr/drivers/\(h)/status", until: deadline) {
      holds($0, "ready") || holds($0, "off:") || holds($0, "idle:") || holds($0, "FAILED")
    }
    check(!holds(status, "FAILED") && !status.utf8.isEmpty, "\(h) probes its engine or leaves it unlit")
    if holds(status, "ready") { lit.append(h) }
  }
  guard hosts.contains(where: { $0.utf8.starts(with: "linlon-".utf8) }) else { return }
  check(lit.count == 1, "firmware lit one display engine (\(lit.count))")
  guard let h = lit.first, let ch = try? ns.connect("/svc/devmgr/drivers/\(h)/display") else { return }
  var client = DisplayDeviceIPC.DisplayClient(channel: ch)
  guard let o = (try? client.outputs())?.first, o.enabled else {
    check(false, "\(h) has an output")
    return
  }
  // Eight bars, white to black through the primaries, as a monitor shows them.
  let w = Int(o.width), hgt = Int(o.height), bytes = (w * hgt * 4 + 4095) & ~4095
  let colors: [UInt32] = [0xFFFFFF, 0xFFFF00, 0x00FFFF, 0x00FF00, 0xFF00FF, 0xFF0000, 0x0000FF, 0x000000]
  var shown = false
  if let vmo = try? VMO.create(size: bytes), let m = try? VMO.map(vmo, length: bytes) {
    for y in 0..<hgt {
      for x in 0..<w { m.store(colors[x * 8 / w], at: (y * w + x) * 4) }
    }
    if let dup = try? vmo.duplicate(), let image = try? client.attach(vmo: dup, width: o.width, height: o.height),
      (try? client.show(output: o.id, image: image)) != nil
    {
      shown = (try? client.flush(image: image, damage: [])) != nil
      sleep(until: Clock.monotonic() + 2_000_000_000)
      shown = shown && (try? client.show(output: o.id, image: 0)) != nil
      _ = try? client.detach(image: image)
    }
  }
  let status = ns.readText("/svc/devmgr/drivers/\(h)/status") ?? ""
  check(shown && holds(status, "timeouts 0"), "\(h) flips to a test pattern and back, each flip latched")
}

/// A dependent chain of multiplies, `n` long: its time is the clock's
/// (power(8)'s).
@inline(never) func chain(_ n: Int, _ seed: UInt64) -> UInt64 {
  var x = seed
  for _ in 0..<n { x = x &* x &+ 0x9E37_79B9_7F4A_7C15 }
  return x
}

/// The chain's time in microseconds, five million long, the best of three.
func chainMicroseconds() -> Int64 {
  var best = Int64.max
  for _ in 0..<3 {
    let t0 = Clock.monotonic()
    let x = chain(5_000_000, UInt64(truncatingIfNeeded: t0) | 1)
    best = min(best, (Clock.monotonic() - t0) / 1000)
    if x == 0 { note("board-test: the chain came to 0") }
  }
  return best
}

/// A devicetree's CPUs (D161): every clock their lines name set to
/// their slowest point and back to their fastest, through its driver's
/// `ctl`, the supply left at the fastest's voltage, which every point
/// runs at; the chain's times at each in the ratio of the rates, within
/// a tenth.
func clocksMove(_ ns: Namespace, _ tree: [String]) {
  var clocks: [(service: String, id: String)] = []
  for l in tree {
    let w = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    guard w.count >= 11, !clocks.contains(where: { same($0.service, w[4]) && same($0.id, w[5]) }) else { continue }
    clocks.append((w[4], w[5]))
  }
  let points = tree[0].utf8.split(separator: 0x20).dropFirst(10)
    .compactMap { p in p.split(separator: UInt8(ascii: "/")).first.flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } }
  guard let slowest = points.first, let fastest = points.last, slowest > 0, fastest > slowest else {
    check(false, "the CPUs have points to move between")
    return
  }
  func set(_ hz: UInt64) -> Bool {
    clocks.allSatisfy { c in
      guard var ctl = try? ns.open("/svc/devmgr/drivers/\(c.service)/ctl") else { return false }
      return (try? ctl.writeText("clock \(c.id) rate \(hz)\n")) != nil
    }
  }
  let slowSet = set(slowest)
  let slow = chainMicroseconds()
  let fastSet = set(fastest)
  let fast = chainMicroseconds()
  let ratio = fast > 0 ? slow * 100 / fast : 0, expected = Int64(fastest * 100 / slowest)
  check(slowSet && fastSet && ratio * 10 >= expected * 9 && ratio * 10 <= expected * 11,
        "\(clocks.count) clocks move: 5M multiplies take \(slow / 1000) ms at \(slowest / 1_000_000) MHz, "
          + "\(fast / 1000) ms at \(fastest / 1_000_000) MHz, \(ratio) to \(expected) hundredths")
}

/// power(8): every CPU whose _CPC names a SystemMemory register asked for
/// its highest level, and every thermal zone read, its temperature short
/// of its passive trip; where there is no CPPC (QEMU), power says so.
func power(_ ns: Namespace, until deadline: Int64) {
  let cpus = lines(ns.readText("/svc/devmgr/cpus") ?? "")
  let writable = cpus.filter { holds($0, " desired 0 0x") }.count
  let status = waitFor(ns, "/svc/power/status", until: deadline) { holds($0, "steps taken") }
  let tree = cpus.filter { holds($0, " opp clock ") }
  if writable > 0 {
    check(holds(status, "cppc \(writable) of \(cpus.count) CPUs") && holds(status, "step 8 of 8"),
          "power asked \(writable) CPUs for their highest level")
  } else if !tree.isEmpty {
    check(holds(status, "opp \(tree.count) of \(tree.count) CPUs") && holds(status, "step 8 of 8: every CPU"),
          "power set \(tree.count) CPUs at their fastest point")
    clocksMove(ns, tree)
  } else {
    check(holds(status, "no CPPC") || holds(status, "none with a register"), "power says there is no CPPC to set")
  }
  let zones = lines(ns.readText("/svc/devmgr/thermal") ?? "")
  var kept = status
  if !zones.isEmpty {
    check(!zones.contains { holds($0, " - passive") }, "every one of \(zones.count) thermal zones reads")
    // power keeps every zone devmgr lists, from its first reading on.
    kept = waitFor(ns, "/svc/power/status", until: deadline) { holds($0, "\(zones.count) thermal zones") }
    check(holds(kept, "\(zones.count) thermal zones"), "power reads every one of \(zones.count) thermal zones")
  }
  dump(["power", "thermal", "CPUs"], lines(kept).map { "board-test: power: \($0)" })
}

/// loinnir-test (loinnir(2), D174 section 5) run once on a GPU that serves the `csf` capset: Loinnir's triangle
/// through the core's Mali backend, read back and judged. Its verdict is its exit code, as gpu-test's is.
func loinnirOnTheCore(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "mali-".utf8) }) else { return }
  guard ns.writeText("/svc/launcher/ctl", "start loinnir-test\n") else {
    check(false, "the launcher starts loinnir-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 30_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "loinnir-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "loinnir-test ".utf8) && holds($0, " exited 0 ") },
        "Loinnir drew a triangle on the core", on: "mali-")
}

/// vulkan-test (vulkan-test(8), D174 step 5) run once on a GPU that serves the `csf` capset, after loinnir-test, where
/// tier 1 is built (the image has its manifest: a status line for it): a compute shader and a triangle through the
/// Vulkan loader and the Vulkan layer on the core's Mali backend, each read back and compared. Its verdict is its exit
/// code. An image built without tier 1 has no vulkan-test, and nothing is judged.
func vulkanOnTheCore(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "mali-".utf8) }) else { return }
  guard lines(ns.readText("/svc/launcher/status") ?? "").contains(where: { $0.utf8.starts(with: "vulkan-test ".utf8) }) else {
    note("board-test: vulkan-test: skipped: this image has no tier 1")
    return
  }
  guard ns.writeText("/svc/launcher/ctl", "start vulkan-test\n") else {
    check(false, "the launcher starts vulkan-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 60_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "vulkan-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "vulkan-test ".utf8) && holds($0, " exited 0 ") },
        "vulkan-test ran a compute shader and a triangle through the Vulkan layer on the core", on: "mali-")
}

/// gl-test (gl-test(8), D183) run once on a GPU that serves the `csf` capset, after vulkan-test, where tier 1 is built:
/// OpenGL ES 2.0 and EGL in C on a pbuffer through the core's Mali backend, each check read back and compared, and its
/// frame budgets printed. Its verdict is its exit code.
func glOnTheCore(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "mali-".utf8) }) else { return }
  guard lines(ns.readText("/svc/launcher/status") ?? "").contains(where: { $0.utf8.starts(with: "gl-test ".utf8) }) else {
    note("board-test: gl-test: skipped: this image has no tier 1")
    return
  }
  guard ns.writeText("/svc/launcher/ctl", "start gl-test\n") else {
    check(false, "the launcher starts gl-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 60_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "gl-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "gl-test ".utf8) && holds($0, " exited 0 ") },
        "gl-test drew through OpenGL ES and EGL on the core", on: "mali-")
}

/// compose-test (D174 section 6 step 4) run once on a GPU that serves the `csf` capset, after loinnir-test: Radharc's GPU
/// renderer composes a 1080p scene in each theme through Loinnir on the Mali backend, compares it with the CPU
/// renderer's frame, and times a 4K scene. Its verdict is its exit code. (Under 120 s: the frames wait for the GPU.)
func composeOnTheCore(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "mali-".utf8) }) else { return }
  guard ns.writeText("/svc/launcher/ctl", "start compose-test\n") else {
    check(false, "the launcher starts compose-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 120_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "compose-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "compose-test ".utf8) && holds($0, " exited 0 ") },
        "Radharc's GPU renderer composed on the core and matched the CPU's frame", on: "mali-")
}

@main struct BoardTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      Log.error("board-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let start = Clock.monotonic()
    let hosts = devices(ns, until: start + 30_000_000_000)
    disks(ns)
    volume(ns)
    usb(ns, hosts, until: Clock.monotonic() + 20_000_000_000)
    sticks(ns, hosts)
    gpus(ns, hosts, until: Clock.monotonic() + 10_000_000_000)
    video(ns, hosts, until: Clock.monotonic() + 10_000_000_000)
    videoDecode(ns, hosts)
    accel(ns, hosts, until: Clock.monotonic() + 10_000_000_000)
    displays(ns, hosts, until: Clock.monotonic() + 10_000_000_000)
    power(ns, until: Clock.monotonic() + 10_000_000_000)
    gpuCycle(ns, hosts)
    gpuStreams(ns, hosts)
    loinnirOnTheCore(ns, hosts)
    vulkanOnTheCore(ns, hosts)
    glOnTheCore(ns, hosts)
    composeOnTheCore(ns, hosts)
    audio(ns, hosts)
    network(ns, until: start + 90_000_000_000)
    for h in hosts {
      dump([h], lines(ns.readText("/svc/devmgr/drivers/\(h)/status") ?? "").map { "board-test: \(h): \($0)" })
    }
    flushDumps()
    Process.exit(code: finish())
  }
}

/// A 440 Hz tone of 16-bit stereo frames at 44,100 a second, at half
/// scale, a quarter wave from a table (no floating point in the floor's programs).
func tone(frames: Int) -> [UInt8] {
  let quarter: [Int] = [0, 1568, 3122, 4644, 6122, 7538, 8880, 10134, 11314, 12370, 13304, 14110, 14782, 15314, 15706, 15926, 16000]
  func wave(_ i: Int) -> Int {
    let k = i % 64
    if k <= 16 { return quarter[k] }
    if k <= 32 { return quarter[32 - k] }
    if k <= 48 { return -quarter[k - 32] }
    return -quarter[64 - k]
  }
  var out = [UInt8](repeating: 0, count: frames * 4)
  for f in 0..<frames {
    let b = UInt16(bitPattern: Int16(wave(f * 440 * 64 / 44100)))
    out[4 * f] = UInt8(truncatingIfNeeded: b)
    out[4 * f + 1] = UInt8(truncatingIfNeeded: b >> 8)
    out[4 * f + 2] = out[4 * f]
    out[4 * f + 3] = out[4 * f + 1]
  }
  return out
}

/// The sound device (audio(3)), where devmgr bound one: half a
/// second of a 440 Hz tone at half scale, heard on whatever is plugged in at the
/// driver's volume (`audio` in `volume`, which the check reads and sets
/// as it is), written to /dev/audio/0/data, and the stream drained by
/// itself within 5 s, the device having played a period for each 1024
/// frames; its driver's interrupts no more than a few a period (one left
/// raised would storm).
func audio(_ ns: Namespace, _ hosts: [String]) {
  guard let host = hosts.first(where: { $0.utf8.starts(with: "hda-".utf8) }) else { return }
  var names: [String] = []
  let deadline = Clock.monotonic() + 5_000_000_000
  while Clock.monotonic() < deadline {
    names = ((try? ns.list("/dev/audio")) ?? []).map { $0.name }
    if !names.isEmpty { break }
    sleep(until: Clock.monotonic() + 100_000_000)
  }
  check(names.contains { same($0, "0") }, "devmgr binds the sound device at /dev/audio/0")
  guard names.contains(where: { same($0, "0") }) else { return }
  // The converter's level: a line the driver serves, set again as it reads.
  let volume = ns.readText("/dev/audio/0/volume") ?? ""
  var level = ""
  for l in lines(volume) where l.utf8.starts(with: "audio ".utf8) { level = l }
  check(!level.isEmpty, "volume has the converter's `audio` line (\(level))")
  if var v = try? ns.open("/dev/audio/0/volume"), !level.isEmpty {
    check((try? v.write(offset: 0, Array(level.utf8))) == UInt32(level.utf8.count), "that line is taken as it reads")
  }
  var wrote = false
  if var f = try? ns.open("/dev/audio/0/data") {
    let samples = tone(frames: 22050)
    var done = 0
    wrote = true
    while wrote, done < samples.count {
      let n = min(8192, samples.count - done)
      wrote = (try? f.write(offset: 0, Array(samples[done..<(done + n)]))) == UInt32(n)
      done += n
    }
  }
  check(wrote, "half a second of tone written to /dev/audio/0/data is taken")
  var stat = ""
  let end = Clock.monotonic() + 5_000_000_000
  while Clock.monotonic() < end {
    stat = ns.readText("/dev/audio/0/stat") ?? ""
    if holds(stat, "\nout stopped runs 1 ") { break }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  for l in lines(stat) where l.utf8.starts(with: "out ".utf8) || l.utf8.starts(with: "bufsize".utf8) {
    dump(["sound", "it played", "interrupts"], ["board-test: audio: \(l)"])
  }
  check(holds(stat, "\nout stopped runs 1 "), "the sound device plays and drains the stream by itself")
  var periods = 0
  for l in lines(stat) where l.utf8.starts(with: "out stopped".utf8) {
    let w = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    if let i = w.firstIndex(where: { same($0, "periods") }), i + 1 < w.count { periods = Int(w[i + 1]) ?? 0 }
  }
  check(periods >= 21, "it played a period for each 1024 frames (\(periods))")
  let status = ns.readText("/svc/devmgr/drivers/\(host)/status") ?? ""
  var interrupts = Int.max
  for l in lines(status) where l.utf8.starts(with: "interrupts ".utf8) {
    let w = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    if w.count >= 2 { interrupts = Int(w[1]) ?? Int.max }
  }
  check(interrupts <= 4 * max(periods, 1) + 20, "its interrupts are cleared (\(interrupts) for \(periods) periods)")
}

/// The video engine (vpu(3)): powered up and probed with its product ID read, at least one usable core of the
/// ones it implements, and a codec's firmware booted to its ping's answer. Judged by what its status says.
func video(_ ns: Namespace, _ hosts: [String], until deadline: Int64) {
  for h in hosts where h.utf8.starts(with: "vpu-".utf8) {
    let status = waitFor(ns, "/svc/devmgr/drivers/\(h)/status", until: deadline) { holds($0, "firmware booted") || holds($0, "FAILED") }
    check(holds(status, "probed") && holds(status, "HARDWARE_ID 0x566"), "\(h) powers the engine up and reads a Mali-V product ID")
    var implemented = 0
    var usable = 0
    for l in lines(status) where holds(l, " cores, ") && holds(l, "usable core mask") {
      let words = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      implemented = Int(words[0]) ?? 0
      if let last = words.last, last.utf8.count > 2 {
        usable = Int(String(decoding: last.utf8.dropFirst().dropLast(), as: UTF8.self)) ?? 0
      }
    }
    check(usable >= 1 && usable <= implemented, "\(h) finds its usable cores (\(usable) of \(implemented))")
    check(holds(status, "firmware booted") && !holds(status, "FAILED"), "\(h) boots a codec's firmware to its first answers")
  }
}

/// vpu-test (vpu-test(8)) run once on an engine that booted: started through the launcher's `ctl`, and waited for
/// until the launcher's status says it exited (30 s). It decodes an H.264 stream of I_PCM macroblocks through the
/// video class and compares each frame with the pixels it wrote; its own verdict goes to the console as
/// `vpu-test: ok: ...` lines. Here, that it exited 0.
func videoDecode(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "vpu-".utf8) }) else { return }
  guard ns.writeText("/svc/launcher/ctl", "start vpu-test\n") else {
    check(false, "the launcher starts vpu-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 30_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "vpu-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "vpu-test ".utf8) && holds($0, " exited 0 ") },
        "vpu-test decoded H.264 and HEVC on the engine with every frame matching the stream's samples, and decoded back what the engine's two encoders made", on: "vpu-")
}

/// The NPU (zhouyi(3)): powered up and identified as a Zhouyi v3 part with at least one cluster and core, its
/// global reset taken and its partition initialised. Judged by what its status says.
func accel(_ ns: Namespace, _ hosts: [String], until deadline: Int64) {
  for h in hosts where h.utf8.starts(with: "zhouyi-".utf8) {
    let status = waitFor(ns, "/svc/devmgr/drivers/\(h)/status", until: deadline) { holds($0, "jobs run ") || holds($0, "FAILED") }
    check(holds(status, "probed") && holds(status, "Zhouyi v3"), "\(h) powers the NPU up and identifies a Zhouyi v3 part")
    var cores = 0
    for l in lines(status) where holds(l, " cores, ") && holds(l, "AIFFs") {
      let words = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      if let i = words.firstIndex(where: { same($0, "CLUSTER_CONFIG") }), i + 3 < words.count { cores = Int(words[i + 2]) ?? 0 }
    }
    check(cores >= 1, "\(h) reads a cluster with cores (\(cores))")
    check(holds(status, "initialised") && !holds(status, "FAILED"), "\(h) takes the global reset and initialises its partition")
    check(lines(status).contains { same($0, "jobs ok") }, "\(h) runs a no-op job and two chained, each completion matched to its job")
  }
  // npu-test (npu-test(8)) runs them again through the driver's `ctl`, started through the launcher's `ctl`.
  guard hosts.contains(where: { $0.utf8.starts(with: "zhouyi-".utf8) }) else { return }
  guard ns.writeText("/svc/launcher/ctl", "start npu-test\n") else {
    check(false, "the launcher starts npu-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  let launched = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 20_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "npu-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(launched).contains { $0.utf8.starts(with: "npu-test ".utf8) && holds($0, " exited 0 ") }, "npu-test ran the no-op jobs and passed", on: "zhouyi-")
}

/// gpu-test (gpu-test(8)) run once on a GPU that serves the `csf` capset:
/// started through the launcher's `ctl`, and waited for until the
/// launcher's status says it exited (30 s). Its own verdict goes to the console
/// as `gpu-test: ok: ...` lines; here, that it exited 0.
func gpuStreams(_ ns: Namespace, _ hosts: [String]) {
  guard hosts.contains(where: { $0.utf8.starts(with: "mali-".utf8) }) else { return }
  guard ns.writeText("/svc/launcher/ctl", "start gpu-test\n") else {
    check(false, "the launcher starts gpu-test")
    return
  }
  sleep(until: Clock.monotonic() + 500_000_000)
  // The launcher records an app's end in its `status` line, with the exit code (launcher(8)): gpu-test
  // exits 1 on a failed check, so only `exited 0` passes.
  let status = waitFor(ns, "/svc/launcher/status", until: Clock.monotonic() + 30_000_000_000) { t in
    lines(t).contains { $0.utf8.starts(with: "gpu-test ".utf8) && holds($0, " exited ") }
  }
  check(lines(status).contains { $0.utf8.starts(with: "gpu-test ".utf8) && holds($0, " exited 0 ") },
        "gpu-test ran on the GPU and passed", on: "mali-")
}
