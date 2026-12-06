// SPDX-License-Identifier: BSD-3-Clause

// About VectraOS (about(4), D211): what this machine is and what it is doing
// now, in the Kit's own look: sections of labelled rows in two columns, the
// memory and the storage as gauges. It reads what the system already serves (the image's
// release record, devmgr's `cpus` and the GPU's status, proc's `memory`, fs's
// status, the network's interface, Radharc's `status`) and shows only what it
// read. Its host reads them once a second while someone is at the desktop and
// hands the texts to the window.

import Kit
import UICore

/// What About reads: the files' texts, and the time the machine has run
/// (nanoseconds on the monotonic clock). A text not served is empty.
public struct AboutReading: Equatable, Sendable {
  public var release: String
  public var cpus: String
  public var gpu: String
  /// The neural accelerator's `caps`, where there is one.
  public var npu: String
  public var memory: String
  public var volume: String
  public var network: String
  public var windows: String
  public var uptime: Int64

  public init(release: String = "", cpus: String = "", gpu: String = "", npu: String = "", memory: String = "",
              volume: String = "", network: String = "", windows: String = "", uptime: Int64 = 0) {
    self.release = release
    self.cpus = cpus
    self.gpu = gpu
    self.npu = npu
    self.memory = memory
    self.volume = volume
    self.network = network
    self.windows = windows
    self.uptime = uptime
  }
}

/// The files' texts, read as the values About shows.
public enum AboutParse {
  /// An ndb record's `key=value` pairs; a value in single quotes may hold spaces.
  public static func record(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    var key: [UInt8] = [], value: [UInt8] = []
    var inKey = true, quoted = false
    func finish() {
      if !key.isEmpty { out[String(decoding: key, as: UTF8.self)] = String(decoding: value, as: UTF8.self) }
      key = []
      value = []
      inKey = true
      quoted = false
    }
    for b in text.utf8 {
      if quoted {
        if b == 0x27 { quoted = false } else { value.append(b) }
      } else if b == 0x20 || b == 0x0A || b == 0x09 {
        finish()
      } else if inKey, b == 0x3D {
        inKey = false
      } else if !inKey, b == 0x27 {
        quoted = true
      } else if inKey {
        key.append(b)
      } else {
        value.append(b)
      }
    }
    finish()
    return out
  }

  /// A number after a word on a line that starts with `first` (`free 4096`).
  static func number(_ text: String, line first: String, word: String? = nil) -> UInt64? {
    for line in text.split(whereSeparator: { $0.isNewline }) {
      let w = line.split(separator: " ")
      guard w.first == Substring(first) else { continue }
      if let word {
        var i = 1
        while i + 1 < w.count {
          if w[i] == Substring(word) { return UInt64(w[i + 1]) }
          i += 1
        }
      } else if w.count > 1 {
        return UInt64(w[1])
      }
    }
    return nil
  }

  /// devmgr's `cpus`: a line a CPU, its number first; `mhz LOW HIGH` where the
  /// CPU's performance range is known. None served: nil.
  public static func processor(_ text: String) -> (cores: Int, maxMHz: Int)? {
    var cores = 0, top = 0
    for line in text.split(whereSeparator: { $0.isNewline }) {
      let w = line.split(separator: " ")
      guard let first = w.first, Int(first) != nil else { continue }
      cores += 1
      var i = 0
      while i + 2 < w.count {
        if w[i] == "mhz", let high = Int(w[i + 2]) { top = max(top, high) }
        i += 1
      }
    }
    return cores == 0 ? nil : (cores, top)
  }

  /// The GPU's status: `Mali-G720-Immortalis, GPU_ID ...` gives the name, and
  /// `shader cores 10 (...)` the cores: `Mali-G720-Immortalis MC10`.
  public static func gpu(_ text: String) -> String? {
    var name: String?, cores: UInt64?
    for line in text.split(whereSeparator: { $0.isNewline }) {
      if name == nil, line.hasPrefix("Mali-") {
        var b: [UInt8] = []
        for c in line.utf8 {
          if c == 0x2C { break }
          b.append(c)
        }
        name = String(decoding: b, as: UTF8.self)
      } else if cores == nil, line.hasPrefix("shader cores ") {
        let w = line.split(separator: " ")
        if w.count > 2 { cores = UInt64(w[2]) }
      }
    }
    guard let name else { return nil }
    if let cores { return name + " MC\(cores)" }
    return name
  }

  /// The accelerator's `caps` (accel(3)): `device zhouyi`, `target X2_1204`,
  /// `cores 3`: `Zhouyi X2_1204 (3 cores)`. None served, or no device: nil.
  public static func npu(_ text: String) -> String? {
    var device: String?, target: String?, cores: UInt64?
    for line in text.split(whereSeparator: { $0.isNewline }) {
      let w = line.split(separator: " ")
      guard w.count > 1 else { continue }
      if w[0] == "device", device == nil { device = String(w[1]) }
      else if w[0] == "target", target == nil { target = String(w[1]) }
      else if w[0] == "cores", cores == nil { cores = UInt64(w[1]) }
    }
    guard let device else { return nil }
    var out = capital(device)
    if let target { out += " " + target }
    if let cores { out += cores == 1 ? " (1 core)" : " (\(cores) cores)" }
    return out
  }

  /// What Radharc's `status` says of the display and the renderer.
  public struct Compositor: Equatable, Sendable {
    public var theme: String?
    public var screen: String?
    /// The display's scale, as the status gives it (`150%`), and its refresh a
    /// second, from the compositor's vblank period.
    public var scale: String?
    public var hertz: Int?
    /// The renderer's kind (`gpu`), the device it runs on (`mali`) and how its
    /// frames reach the display (`direct`), where the line says them.
    public var renderer: String?
    public var device: String?
    public var scanout: String?
    public init() {}
  }

  public static func compositor(_ text: String) -> Compositor {
    var c = Compositor()
    for line in text.split(whereSeparator: { $0.isNewline }) {
      let w = line.split(separator: " ")
      guard let first = w.first else { continue }
      if first == "theme", w.count > 1, w[1] != "switch", c.theme == nil {
        c.theme = String(w[1])
      } else if first == "screen", w.count > 1, c.screen == nil {
        c.screen = String(w[1])
      } else if first == "output", w.count > 3, c.scale == nil, w[3].hasSuffix("%") {
        c.scale = String(w[3])
      } else if first == "vblank", c.hertz == nil {
        var i = 1
        while i + 1 < w.count {
          if w[i + 1] == "ns", let period = Int64(w[i]), period > 0 { c.hertz = Int((1_000_000_000 + period / 2) / period) }
          i += 1
        }
      } else if first == "renderer", w.count > 1, w[1] != "compose", c.renderer == nil {
        c.renderer = String(w[1])
        var i = 2
        while i + 1 < w.count {
          if w[i] == "on" { c.device = String(w[i + 1]) }
          if w[i] == "scanout" { c.scanout = String(w[i + 1]) }
          i += 1
        }
      }
    }
    return c
  }

  /// The first IPv4 address an interface's status lists (`ipifc/0/status`).
  public static func address(_ text: String) -> String? {
    for line in text.split(whereSeparator: { $0.isNewline }) {
      let w = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
      guard let a = w.first, !a.contains(":"), a.split(separator: ".").count == 4,
            a.split(separator: ".").allSatisfy({ UInt8($0) != nil }) else { continue }
      return String(a)
    }
    return nil
  }

  /// A word with its first letter capital (`mali` is `Mali`).
  static func capital(_ s: String) -> String {
    var b = Array(s.utf8)
    if let f = b.first, f >= 0x61, f <= 0x7A { b[0] = f - 32 }
    return String(decoding: b, as: UTF8.self)
  }

  /// `2.6 GHz`, or `800 MHz` below a gigahertz.
  public static func speed(mhz: Int) -> String {
    if mhz < 1000 { return "\(mhz) MHz" }
    let tenths = (mhz + 50) / 100
    return "\(tenths / 10).\(tenths % 10) GHz"
  }

  /// A size in the biggest unit that keeps it above 1: `812 MiB`, `7.6 GiB`.
  public static func size(_ bytes: UInt64) -> String {
    if bytes < 1 << 20 { return "\(bytes >> 10) KiB" }
    if bytes < 1 << 30 { return "\((bytes + (1 << 19)) >> 20) MiB" }
    func tenths(_ unit: UInt64) -> String {
      let t = (bytes * 10 + unit / 2) / unit
      return "\(t / 10).\(t % 10)"
    }
    return bytes < 1 << 40 ? tenths(1 << 30) + " GiB" : tenths(1 << 40) + " TiB"
  }

  static func counted(_ n: Int64, _ unit: String) -> String { n == 1 ? "1 \(unit)" : "\(n) \(unit)s" }

  /// How long the machine has run, in the two biggest units it has reached:
  /// `2 days, 3 hours`, `5 hours, 12 minutes`, `7 minutes`, `40 seconds`.
  public static func uptime(nanoseconds ns: Int64) -> String {
    let s = max(ns, 0) / 1_000_000_000
    let days = s / 86400, hours = s % 86400 / 3600, minutes = s % 3600 / 60
    if days > 0 { return counted(days, "day") + ", " + counted(hours, "hour") }
    if hours > 0 { return counted(hours, "hour") + ", " + counted(minutes, "minute") }
    if minutes > 0 { return counted(minutes, "minute") }
    return counted(s, "second")
  }
}

/// A row: a label and a value; a gauge row also has how full its bar is (0 to 1).
public struct AboutRow: Equatable, Sendable {
  public var label: String
  public var value: String
  public var fraction: Float?
  public init(_ label: String, _ value: String, fraction: Float? = nil) {
    self.label = label
    self.value = value
    self.fraction = fraction
  }
}

/// A section of the panel: a heading, its rows, and which column it stands in.
public struct AboutSection: Equatable, Sendable {
  public var title: String
  public var column: Int
  public var rows: [AboutRow]
}

@MainActor public final class About: App {
  public private(set) var reading: AboutReading?

  public init() {}

  public var title: String { "About VectraOS" }

  /// A new reading.
  public func update(_ r: AboutReading) { reading = r }

  /// The sections the panel shows, with the rows whose values were read.
  public var sections: [AboutSection] {
    guard let r = reading else { return [] }
    let rec = AboutParse.record(r.release)
    let c = AboutParse.compositor(r.windows)
    var out: [AboutSection] = []

    var system: [AboutRow] = []
    if let m = rec["machine"] { system.append(AboutRow("Host", m)) }
    if let c = rec["commit"] { system.append(AboutRow("Build", c + (rec["date"].map { " (" + $0 + ")" } ?? ""))) }
    if let k = rec["kernel"] { system.append(AboutRow("Kernel", k + (rec["arch"].map { " (" + $0 + ")" } ?? ""))) }
    system.append(AboutRow("Uptime", AboutParse.uptime(nanoseconds: r.uptime)))
    out.append(AboutSection(title: "System", column: 0, rows: system))

    var cpu: [AboutRow] = []
    if let soc = rec["soc"] { cpu.append(AboutRow("Chip", soc)) }
    if let p = AboutParse.processor(r.cpus) {
      cpu.append(AboutRow("Cores", "\(p.cores)"))
      if p.maxMHz > 0 { cpu.append(AboutRow("Up to", AboutParse.speed(mhz: p.maxMHz))) }
    }
    if !cpu.isEmpty { out.append(AboutSection(title: "Processor", column: 0, rows: cpu)) }

    if let total = AboutParse.number(r.memory, line: "total"), let free = AboutParse.number(r.memory, line: "free"),
       total > 0 {
      let used = total > free ? total - free : 0
      out.append(AboutSection(title: "Memory", column: 0, rows: [
        AboutRow("In use", AboutParse.size(used) + " of " + AboutParse.size(total), fraction: Float(used) / Float(total))]))
    }

    if let blocks = AboutParse.number(r.volume, line: "blocks"), let free = AboutParse.number(r.volume, line: "blocks", word: "free"),
       let unit = AboutParse.number(r.volume, line: "blocks", word: "size"), blocks > 0 {
      let total = blocks * unit, used = (blocks > free ? blocks - free : 0) * unit
      out.append(AboutSection(title: "Storage", column: 0, rows: [
        AboutRow("Data", AboutParse.size(used) + " of " + AboutParse.size(total), fraction: Float(used) / Float(total))]))
    }

    var graphics: [AboutRow] = []
    if let g = AboutParse.gpu(r.gpu) { graphics.append(AboutRow("GPU", g)) }
    if let n = AboutParse.npu(r.npu) { graphics.append(AboutRow("NPU", n)) }
    if let kind = c.renderer {
      graphics.append(AboutRow("Renderer", kind == "gpu" ? "GPU" : AboutParse.capital(kind)))
    }
    if let s = c.scanout { graphics.append(AboutRow("Scan-out", AboutParse.capital(s))) }
    if !graphics.isEmpty { out.append(AboutSection(title: "Graphics", column: 1, rows: graphics)) }

    var display: [AboutRow] = []
    if let s = c.screen { display.append(AboutRow("Screen", s + (c.hertz.map { " at \($0) Hz" } ?? ""))) }
    if let s = c.scale { display.append(AboutRow("Scale", s)) }
    if !display.isEmpty { out.append(AboutSection(title: "Display", column: 1, rows: display)) }

    if let a = AboutParse.address(r.network) {
      out.append(AboutSection(title: "Network", column: 1, rows: [AboutRow("Address", a)]))
    }

    if let t = c.theme { out.append(AboutSection(title: "Desktop", column: 1, rows: [AboutRow("Theme", t)])) }
    return out
  }

  /// Control-Q: the host ends it.
  public var onQuit: (() -> Void)?

  public var actions: [ActionHandler] {
    func ctrl(_ c: Character) -> KeyPress { KeyPress(.character(c.unicodeScalars.first!.value), control: true) }
    return [ActionHandler(Action("about.quit", label: "Quit About", key: ctrl("q"))) { [self] _ in onQuit?() }]
  }

  public var body: Group {
    VStack(width: .percent(1), height: .percent(1)) {
      MenuBar([MenuSpec("About", entries: [MenuItem("about.quit")])])
      VStack(class: "pane", width: .percent(1), height: .percent(1)) {
        AboutColumns(sections: sections)
      }
    }
  }
}

/// The sections, in their two columns.
struct AboutColumns: View {
  let sections: [AboutSection]

  @MainActor func build(_ c: inout BuildContext, id: String) {
    let cq = Theme.cqw
    c.ui.open(id, class: "default", width: .percent(1), height: .percent(1), axis: .horizontal)
    for column in 0..<2 {
      c.ui.open("column\(column)", class: "default", width: .percent(0.5), height: .percent(1), axis: .vertical)
      for s in sections where s.column == column { AboutSectionView(section: s).build(&c, id: "s." + s.title) }
      c.ui.spacer("end")
      c.ui.close()
      if column == 0 { c.ui.box("gutter", width: .pixels(cq(1.2)), height: .pixels(0)) }
    }
    c.ui.close()
  }
}

struct AboutSectionView: View {
  let section: AboutSection

  @MainActor func build(_ c: inout BuildContext, id: String) {
    c.ui.open(id, class: "default", width: .percent(1), height: .children(), axis: .vertical)
    c.ui.label("title", section.title, class: "heading")
    for (i, row) in section.rows.enumerated() {
      c.ui.open("row\(i)", class: "pane.row", width: .percent(1), height: .children(), axis: .horizontal)
      c.ui.label("label", row.label, class: "label.dim")
      c.ui.spacer("gap")
      c.ui.label("value", row.value)
      c.ui.accessible(.label, label: row.label, value: row.value)
      c.ui.close()
      if let f = row.fraction {
        let fraction = min(max(f, 0), 1)
        c.ui.custom("bar\(i)", width: .percent(1), height: .pixels(Theme.cqw(0.7))) { p, r in
          let progress = p.theme.style("progress")
          p.shape(r.x, r.y, r.width, r.height, progress)
          let inset = progress.border
          p.shape(r.x + inset, r.y + inset, (r.width - 2 * inset) * fraction, r.height - 2 * inset,
                  p.theme.style("progress.bar"))
        }
      }
    }
    c.ui.box("space", width: .pixels(0), height: .pixels(Theme.cqw(0.8)))
    c.ui.close()
  }
}
