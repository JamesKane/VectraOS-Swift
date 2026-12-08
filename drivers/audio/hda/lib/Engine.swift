// SPDX-License-Identifier: BSD-3-Clause

// The audio class over an HD Audio controller (D179, D180): an
// AudioHardware whose playback is the first output stream descriptor
// driving the codec's output path's DAC, and whose capture is the first
// input descriptor fed by its input path's ADC. Each stream's cyclic
// buffer is memory the controller reaches, one BDL entry a period, and
// the descriptor runs through it on its own once started: handing a
// period to it is nothing, but the first, which sets it running. The
// position is SDnLPIB, read at each interrupt (and each poll, where the
// interrupt is INTx): every period it has moved past since the last read
// is finished, so an interrupt coalesced or lost still counts each one.

import AudioDevice
import CroiMMIO
import DriverHost
import Node
import Sys

/// Where a volume starts.
enum AudioLevel {
  static let initial = 50
}

@safe public final class HDAAudio: AudioHardware, @unchecked Sendable {
  public let name = "hda"
  public let controller: HDAController
  public let graph: CodecGraph
  public let paths: (output: [Int]?, input: [Int]?)
  public let maxBufferBytes = 256 * 1024
  public let externalDelay = 0
  /// Verbs the codec refused or didn't answer while its paths were set up.
  public private(set) var refused = 0
  /// The headphone jack's path, if the codec has one beside the speaker's,
  /// and whether a plug was sensed at the last look (`jackChecked`, the
  /// monotonic time of it).
  public let headphones: [Int]?
  public private(set) var plugged = false
  /// The D/A converter's output levels, 0 to 100 (volume's `audio` line).
  var levels = (left: AudioLevel.initial, right: AudioLevel.initial)
  var jackChecked: Int64 = 0
  public var finished: @Sendable (AudioDirection) -> Void = { _ in }

  struct Stream {
    var sd: Int
    var tag: Int
    var converter: Int
    var buffer: Region
    var bdl: Region
    var periods = 0
    var periodBytes = 0
    var armed = false
    var running = false
    var last = 0
  }

  let memory: DMAMemory
  let lock = Lock()
  var streams: [Stream?]
  public private(set) var periodsDone = [0, 0]
  static var maxPeriods: Int { 64 }

  /// Resets the controller, reads the first codec with an audio function
  /// group, and sets its playback and capture paths up; then the streams'
  /// buffers and BDLs.
  public init(controller: HDAController, memory: DMAMemory, board: [UInt32] = []) throws(HDAError) {
    self.controller = controller
    self.memory = memory
    try controller.start()
    var found: CodecGraph?
    for c in 0..<15 where controller.codecs & (1 << UInt16(c)) != 0 {
      // A board's verbs, for the codec they were written for, before its graph is read.
      if !board.isEmpty, c == 0,
        (try? controller.send(Verb.command(codec: c, node: 0, verb: Verb.getParameter, payload: Parameter.vendor)))
          == Sky1Board.alc269Vendor
      {
        for v in board { _ = try? controller.send(v) }
      }
      if let g = CodecGraph.read(codec: c, send: { try? controller.send($0) }) {
        found = g
        break
      }
    }
    guard let graph = found else { throw .noCodec }
    self.graph = graph
    paths = (graph.outputPath(), graph.inputPath())
    var refusals = 0
    for (p, output) in [(paths.output, true), (paths.input, false)] {
      guard let p else { continue }
      for v in graph.setUp(p, output: output) where (try? controller.send(v)) == nil { refusals += 1 }
    }
    refused = refusals
    headphones = paths.output.flatMap { graph.headphonePath(beside: $0) }
    var made: [Stream?] = [nil, nil]
    for (i, output) in [(0, true), (1, false)] {
      let path = output ? paths.output : paths.input
      let count = output ? controller.outputStreams : controller.inputStreams
      guard let path, count > 0 else { continue }
      do throws(Status) {
        made[i] = Stream(sd: controller.descriptor(output: output, 0), tag: i + 1,
                         converter: output ? path.last! : path.first!,
                         buffer: try Region(memory, bytes: maxBufferBytes), bdl: try Region(memory, bytes: 16 * Self.maxPeriods))
      } catch {
        throw .noStream
      }
    }
    streams = made
    updateJack(force: true)
    applyLevels()
  }

  /// When the jack is next to be looked at; nil with no headphones to sense.
  public var nextWake: Int64? {
    guard headphones != nil, paths.output != nil else { return nil }
    return jackChecked + Self.jackInterval
  }

  static var jackInterval: Int64 { 1_000_000_000 }

  /// Looks at the jack, at most once a second (a plug isn't announced here:
  /// the RIRB's unsolicited responses are left off, and the codec is asked,
  /// as Linux's does once a second), and shuts the speaker off or on when a
  /// plug appears or goes. The headphones' pin is always driven.
  func updateJack(force: Bool = false) {
    guard let hp = headphones, let speaker = paths.output, let pin = hp.first else { return }
    let now = Clock.monotonic()
    if !force && now - jackChecked < Self.jackInterval { return }
    jackChecked = now
    // A pin senses only while it is powered, which the speaker's path
    // doesn't do for the jack's.
    for n in hp where graph.widget(n)?.caps.powerControl == true { send(n, Verb.setPowerState, 0) }
    send(pin, Verb.executePinSense, 0)
    let sense = (try? controller.send(graph.command(pin, Verb.getPinSense, 0))) ?? 0
    let present = sense & 0x8000_0000 != 0
    guard force || present != plugged else { return }
    if !force { print("hda: headphones " + (present ? "plugged" : "unplugged")) }
    plugged = present
    for v in graph.jackVerbs(speaker: speaker, headphones: hp, plugged: present) { _ = try? controller.send(v) }
  }

  // MARK: Volume

  /// The converter whose output amplifier is the `audio` source: playback's
  /// DAC, if it has one.
  var volumeNode: (node: Int, caps: AmpCaps)? {
    guard let dac = paths.output?.last, let w = graph.widget(dac), w.caps.outAmp, w.outAmp.steps > 0 else { return nil }
    return (dac, w.outAmp)
  }

  /// A level of 0 to 100 as the amplifier's gain field: its steps from
  /// the bottom, 0 muted.
  public static func gain(_ percent: Int, _ caps: AmpCaps) -> UInt32 {
    let steps = Int(caps.steps)
    let step = (percent * steps + 50) / 100
    return step == 0 && caps.mute ? 0x80 : UInt32(step)
  }

  func applyLevels() {
    guard let v = volumeNode else { return }
    let l = lock.withLock { levels }
    for (left, level) in [(true, l.left), (false, l.right)] {
      let payload: UInt32 = 1 << 15 | (left ? 1 << 13 : 1 << 12) | Self.gain(level, v.caps)
      send(v.node, Verb.setAmp, payload)
    }
  }

  public var amplifiers: [String] { volumeNode == nil ? [] : ["audio"] }

  public func level(_ source: String) -> (left: Int, right: Int)? {
    guard AudioText.same(source, "audio"), volumeNode != nil else { return nil }
    return lock.withLock { levels }
  }

  public func setLevel(_ source: String, left: Int, right: Int) throws(NodeIPC.NodeError) {
    guard AudioText.same(source, "audio"), volumeNode != nil else { throw .unsupported }
    lock.withLock { levels = (left, right) }
    applyLevels()
  }

  static func index(_ d: AudioDirection) -> Int { d == .output ? 0 : 1 }

  func send(_ node: Int, _ verb: UInt32, _ payload: UInt32) {
    _ = try? controller.send(Verb.command(codec: graph.codec, node: node, verb: verb, payload: payload))
  }

  // MARK: AudioHardware

  public func capabilities(_ d: AudioDirection) -> PCMCapabilities? {
    guard let s = lock.withLock({ streams[Self.index(d)] }), let w = graph.widget(s.converter) else { return nil }
    let c = PCMBits.capabilities(w.pcm, channels: 1...(w.caps.stereo ? 2 : 1))
    return c.samples.isEmpty || c.rates.isEmpty ? nil : c
  }

  public func prepare(_ d: AudioDirection, _ format: PCMFormat, periodBytes: Int, periods: Int)
    throws(NodeIPC.NodeError) -> AudioBuffer
  {
    let i = Self.index(d)
    guard var s = lock.withLock({ streams[i] }) else { throw .unsupported }
    guard periods <= Self.maxPeriods, periods * periodBytes <= maxBufferBytes, periodBytes % 128 == 0 else {
      throw .invalid
    }
    guard let word = StreamFormat.word(format) else { throw .unsupported }
    if s.running || s.armed { stop(d) }
    do throws(HDAError) {
      try controller.setUp(sd: s.sd, tag: s.tag, buffer: s.buffer.bus, periods: periods, periodBytes: periodBytes,
                           bdl: s.bdl, format: word)
    } catch {
      throw .io
    }
    send(s.converter, Verb.setFormat, UInt32(word))
    send(s.converter, Verb.setStream, UInt32(s.tag) << 4)
    s.periods = periods
    s.periodBytes = periodBytes
    s.armed = false
    s.running = false
    lock.withLock { streams[i] = s }
    return s.buffer.buffer(periods * periodBytes)
  }

  public func start(_ d: AudioDirection) throws(NodeIPC.NodeError) {
    let i = Self.index(d)
    try lock.withLock { () throws(NodeIPC.NodeError) in
      guard var s = streams[i], s.periods > 0 else { throw .io }
      s.armed = true
      s.last = 0
      streams[i] = s
    }
  }

  /// The first period handed sets the descriptor running; it reads the
  /// buffer by itself after that.
  public func hand(_ d: AudioDirection, slot: Int) {
    // The period's frames were written through a write-combining mapping:
    // they are in memory, where the descriptor reads them, once a barrier
    // orders them.
    croi_dma_barrier()
    let i = Self.index(d)
    lock.withLock {
      guard var s = streams[i], s.armed, !s.running else { return }
      controller.run(sd: s.sd)
      s.running = true
      streams[i] = s
    }
  }

  public func stop(_ d: AudioDirection) {
    let i = Self.index(d)
    guard var s = lock.withLock({ streams[i] }) else { return }
    if s.running || s.armed {
      try? controller.stop(sd: s.sd)
      // The converter's stream and format are kept: the next prepare
      // sets them again.
    }
    s.running = false
    s.armed = false
    lock.withLock { streams[i] = s }
  }

  public func lend(_ d: AudioDirection) throws(NodeIPC.NodeError) -> Handle {
    guard let s = lock.withLock({ streams[Self.index(d)] }), let vmo = memory.vmo(bus: s.buffer.bus) else {
      throw .unsupported
    }
    return vmo
  }

  // MARK: The interrupt

  /// The periods each running stream has moved past since the last look,
  /// told to the class in order, with no lock held.
  public func serviceInterrupt() {
    _ = controller.serviceInterrupt()
    updateJack()
    var ended: [(AudioDirection, Int)] = []
    lock.withLock {
      for (i, d) in [(0, AudioDirection.output), (1, .input)] {
        guard var s = streams[i], s.running, s.periodBytes > 0 else { continue }
        let now = (controller.position(sd: s.sd) / s.periodBytes) % s.periods
        let n = (now - s.last + s.periods) % s.periods
        s.last = now
        streams[i] = s
        if n > 0 {
          periodsDone[i] += n
          ended.append((d, n))
        }
      }
    }
    let tell = finished
    for (d, n) in ended {
      for _ in 0..<n { tell(d) }
    }
  }

  /// A path's nodes, built in a loop (short Strings made in closures
  /// have come out corrupt on arm64: CLAUDE.md).
  static func nodes(_ path: [Int]?) -> String {
    guard let path else { return "none" }
    var s = ""
    for n in path {
      if !s.isEmpty { s += " " }
      s += String(n)
    }
    return s
  }

  /// The status's lines about the controller and codec.
  public var report: String {
    var s = "streams in \(controller.inputStreams) out \(controller.outputStreams)\n"
    s += "codecs 0x\(String(controller.codecs, radix: 16)) codec \(graph.codec) vendor 0x\(String(graph.vendor, radix: 16))"
      + " widgets \(graph.widgets.count)\n"
    s += "output path " + Self.nodes(paths.output) + "\ninput path " + Self.nodes(paths.input) + "\n"
    s += "headphones " + Self.nodes(headphones) + (headphones == nil ? "" : plugged ? " plugged" : " unplugged") + "\n"
    let done = lock.withLock { periodsDone }
    for i in 0..<2 {
      if let st = lock.withLock({ streams[i] }), st.periods > 0 { s += controller.streamLine(sd: st.sd) + "\n" }
    }
    s += "periods out \(done[0]) in \(done[1])\ncommands \(controller.commands) by "
      + (controller.immediateCommands ? "immediate" : "ring") + " refused \(refused)"
      + " unsolicited \(controller.unsolicited)\n"
    return s
  }
}
