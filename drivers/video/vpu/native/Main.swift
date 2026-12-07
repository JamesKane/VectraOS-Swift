// SPDX-License-Identifier: BSD-3-Clause

// bin/vpu-test (vpu-test(8)): the Sky1's video engine decoding H.264, HEVC and VP9 and encoding H.264 and HEVC through the video class, run by the launcher
// (`start vpu-test`, as board-test does). It makes the H.264 and HEVC streams itself (VideoStreams: every block PCM or skipped,
// each frame a pattern of its number, so the right output is the input's own samples), opens a decoder session of
// the first video device that is the engine's, gives it a pool of bitstream buffers and, once the engine's
// `sequence` event says what it needs, a pool of frame buffers, all write-combining VMOs of its own, submits the
// access units and the end of stream, and compares each frame that comes back, byte for byte, with the pixels it
// wrote. Where no device is the engine's it fails (board-test starts it only where the engine is bound).

import IPC
import Node
import Sys

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  if p.isEmpty { return true }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}


/// The picture: 160 by 144 is the smallest size the engine's decoder takes that is whole macroblocks (04 section 4.2.6: 144).
let width = 160
let height = 144
/// The stream's pictures (PCMStream.codedFrames): I an IDR picture, S a P picture all skipped, M a P picture
/// mixing skipped and I_PCM macroblocks. Its first five are I P P I P.
let pattern = "ISMIMSMMISMS"
let frameCount = pattern.utf8.count
/// The frames the client keeps before it returns them, so a buffer the engine still uses as a reference is not
/// written by a premature queueing: the output would show it in the pictures that copy from it.
let heldMax = 3
let bitstreamBytes = 64 * 1024

/// Whether the visible rows of the frame in `buf`, through the descriptor's strides, are `want` (nv12, no padding).
func visibleMatches(_ buf: Buf, _ d: FrameDescriptor, _ want: [UInt8]) -> Bool {
  let all = buf.map.read(at: 0, count: buf.size)
  for y in 0..<height {
    let row = Int(d.stride0) * y
    if Array(all[row..<(row + width)]) != Array(want[(y * width)..<((y + 1) * width)]) { return false }
  }
  for y in 0..<(height / 2) {
    let row = Int(d.offset1) + Int(d.stride1) * y
    if Array(all[row..<(row + width)]) != Array(want[(width * height + y * width)..<(width * height + (y + 1) * width)]) { return false }
  }
  return true
}

/// A frame the client holds: its buffer, its picture's number and its descriptor.
struct HeldFrame {
  var buffer: UInt32
  var picture: Int
  var descriptor: FrameDescriptor
}

/// A write-combining VMO and its mapping, as the engine, which isn't coherent, needs it (D207).
final class Buf: @unchecked Sendable {
  let vmo: Handle
  let map: Mapping
  let size: Int

  init?(_ bytes: Int) {
    size = (bytes + 4095) & ~4095
    guard let v = try? VMO.create(size: size), (try? VMO.setCachePolicy(v, .writeCombining)) != nil,
      let m = try? VMO.map(v, length: size)
    else { return nil }
    vmo = v
    map = m
  }
}

/// A session of the engine's host.
final class Session {
  let ns: Namespace
  let base: String
  let id: Int
  var ctl: NodeIPC.NodeClient

  init?(_ ns: Namespace, base: String) {
    self.ns = ns
    self.base = base
    guard var clone = try? ns.open("\(base)/clone"), let bytes = try? clone.read("", offset: 0, max: 16), bytes.count > 1
    else { return nil }
    var n = 0
    for c in bytes where c >= 0x30 && c <= 0x39 { n = n * 10 + Int(c - 0x30) }
    id = n
    guard let c = try? ns.open("\(base)/\(n)/ctl") else { return nil }
    ctl = c
  }

  /// Closed on every way out: a session left open holds its slot in the engine, and there are four. (After a `close`
  /// this one finds none.)
  deinit { _ = command("close\n") }

  func command(_ text: String) -> Bool { (try? ctl.write("", offset: 0, Array(text.utf8))) != nil }

  func event() -> String {
    guard let bytes = try? ctl.read("", offset: 0, max: 256) else { return "" }
    return String(decoding: bytes.dropLast(), as: UTF8.self)
  }

  func port(_ role: String) -> VideoPortClient? {
    guard let node = try? ns.open("\(base)/\(id)/\(role)") else { return nil }
    return try? VideoPortClient(node, slots: 16)
  }

  var status: String { ns.readText("\(base)/\(id)/status") ?? "" }

  /// Waits (bounded) for the session's status to say `part`.
  func waitStatus(_ part: String, seconds: Int64) -> Bool {
    let deadline = Clock.monotonic() + seconds * 1_000_000_000
    while Clock.monotonic() < deadline {
      if holds(status, part) { return true }
      sleep(until: Clock.monotonic() + 5_000_000)
    }
    return holds(status, part)
  }
}

func note(lines text: String, prefix: String) {
  for l in text.utf8.split(separator: 0x0A) { note("vpu-test: \(prefix): \(String(decoding: l, as: UTF8.self))") }
}

/// The base path of the first video device that is the engine's, or nil.
func findEngine(_ ns: Namespace) -> String? {
  guard let entries = try? ns.list("/dev/video") else { return nil }
  for e in entries {
    let path = "/dev/video/\(e.name)"
    if let caps = ns.readText("\(path)/caps"), holds(caps, "device vpu\n") { return path }
  }
  return nil
}

// MARK: Encoding

/// The encoder's session: the pictures, the settings and what the decoded pictures must be.
let encodeFrames = 6
/// The constant quantiser of every picture. A step of 6.5 at QP 20 keeps a flat picture's samples within a few of the source.
let encodeQP = 20
/// P pictures after each I picture: I P P I P P, so a second I picture shows what the firmware makes of it (an IDR or not).
let encodeGOP = 2
let encodeLevel = 30
/// HEVC's level 3.0, as a general_level_idc.
let encodeLevelHEVC = 90
/// PSNR bounds in tenths of a decibel, over the whole picture (luma and chroma). A flat picture has one value in each plane, which
/// the transform codes in one coefficient a block, so it comes back within a quantiser step: 38 dB is an rms error of 3 or less
/// (the step at QP 20 is 6.5, and the error of a flat block is at most half of it). The gradient and the block have edges and
/// slopes the quantiser rounds, and 30 dB is where an encoder's output is conventionally called good: an rms error of 8.
let flatBoundTenths = 380
let pictureBoundTenths = 300
let encodeBitstreamBytes = 64 * 1024

func tenths(_ t: Int?) -> String {
  guard let t else { return "exact" }
  return "\(t / 10).\(t % 10) dB"
}

func sizes(_ units: [[UInt8]]) -> String {
  var s = ""
  for u in units { s += " \(u.count)" }
  return s
}

/// A stream's NAL types, in order, as a line.
func nalTypes(_ stream: [UInt8]) -> String {
  var s = ""
  for u in H264Analysis.split(stream) { s += " \(u.type)" }
  return s
}

/// Decodes `units` (access units) on the engine through the class and returns each picture's visible samples packed as
/// nv12, by tag; or why it couldn't.
func decodeBack(_ ns: Namespace, _ base: String, codec: String, _ units: [[UInt8]], width w: Int, height h: Int) -> (frames: [Int: [UInt8]], why: String) {
  var most = 0
  for u in units { most = max(most, u.count) }
  let unitBytes = max(most + 4096, 16 * 1024)
  guard let dec = Session(ns, base: base), dec.command("codec \(codec) dec\nformat nv12\n"), var din = dec.port("in"), var dout = dec.port("out")
  else { return ([:], "a decoder session doesn't open") }
  guard (try? dout.attachTimeline()) != nil else { return ([:], "no timeline") }
  var bits: [Buf] = []
  for _ in 0...units.count {
    guard let b = Buf(unitBytes), (try? din.register(b.vmo, size: b.size)) != nil else { break }
    bits.append(b)
  }
  guard bits.count == units.count + 1 else { return ([:], "the bitstream pool doesn't register") }
  guard dec.command("start\n") else { return ([:], "the decoder doesn't start: " + dec.status) }
  bits[0].map.write(units[0], at: 0)
  _ = din.submit(SubmitSlot(flags: 0, tag: 0, buffer: 0, length: UInt32(units[0].count)))
  guard dec.waitStatus("state awaiting\n", seconds: 5) else { return ([:], "no sequence: " + dec.status) }
  var words: [String] = []
  for x in dec.event().utf8.split(separator: 0x20) { words.append(String(decoding: x, as: UTF8.self)) }
  guard words.count == 5, let sw = VideoText.number(words[1]), let sh = VideoText.number(words[2]), let sb = VideoText.number(words[4]) else {
    return ([:], "the sequence event isn't understood")
  }
  var frames: [Buf] = []
  for _ in 0..<min(sb + 2, 16) {
    guard let b = Buf(sw * sh * 3 / 2), (try? dout.register(b.vmo, size: b.size)) != nil else { break }
    frames.append(b)
  }
  guard frames.count >= 4, dec.waitStatus("state running\n", seconds: 5) else { return ([:], "the frame pool is not taken") }
  for i in 0..<frames.count { _ = dout.submit(SubmitSlot(buffer: UInt32(i))) }
  for f in 1..<units.count {
    bits[f].map.write(units[f], at: 0)
    _ = din.submit(SubmitSlot(flags: 0, tag: UInt64(f), buffer: UInt32(f), length: UInt32(units[f].count)))
  }
  _ = din.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 99, buffer: UInt32(units.count), length: 0))
  var out: [Int: [UInt8]] = [:]
  var ended = false
  let deadline = Clock.monotonic() + 20_000_000_000
  while (out.count < units.count || !ended), Clock.monotonic() < deadline {
    guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
    for c in done {
      if c.flags & VideoFlags.endOfStream != 0 { ended = true }
      if let d = c.frame, c.length > 0, Int(c.buffer) < frames.count, Int(d.width) == w, Int(d.height) == h {
        let all = frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size)
        var packed: [UInt8] = []
        for y in 0..<h { packed += all[(Int(d.stride0) * y)..<(Int(d.stride0) * y + w)] }
        for y in 0..<(h / 2) { packed += all[(Int(d.offset1) + Int(d.stride1) * y)..<(Int(d.offset1) + Int(d.stride1) * y + w)] }
        out[Int(c.tag)] = packed
      }
      _ = dout.submit(SubmitSlot(buffer: c.buffer))
    }
  }
  // What the driver says of a session that stalled, while it is still there.
  if out.count != units.count { note(lines: dec.status, prefix: "decode-back status") }
  _ = dec.command("close\n")
  return (out, out.count == units.count ? "" : "\(out.count) of \(units.count) pictures came back")
}

/// The encoder: raw frames in, an H.264 stream out through the class, its structure read, and the stream decoded
/// back on the engine and each picture compared with its source.
func encodeTest(_ ns: Namespace, _ base: String, codec: String) {
  note("vpu-test: encoder: \(codec)")
  checkTag = "\(codec) encoder: "
  defer { checkTag = "" }
  let need = width * height * 3 / 2
  let options = (VideoText.same(codec, "hevc") ? "option profile main\noption level \(encodeLevelHEVC)\n" : "option profile baseline\noption level \(encodeLevel)\n") + "option qp \(encodeQP)\noption gop \(encodeGOP)\noption frame-rate 30\n"
  guard let enc = Session(ns, base: base), enc.command("codec \(codec) enc\nformat nv12\nsize \(width) \(height)\n"), enc.command(options),
    var ein = enc.port("in"), var eout = enc.port("out")
  else {
    check(false, "an encoder session opens with its ports and takes its options")
    return
  }
  check((try? eout.attachTimeline()) != nil, "the timeline attaches to the encoder's output port")
  var raw: [Buf] = []
  for _ in 0...encodeFrames {
    guard let b = Buf(need), (try? ein.register(b.vmo, size: b.size)) != nil else { break }
    raw.append(b)
  }
  var packets: [Buf] = []
  for _ in 0..<(encodeFrames + 4) {
    guard let b = Buf(encodeBitstreamBytes), (try? eout.register(b.vmo, size: b.size)) != nil else { break }
    packets.append(b)
  }
  check(raw.count == encodeFrames + 1 && packets.count == encodeFrames + 4, "the pools of raw frames and of bitstream buffers register")
  var sources: [[UInt8]] = []
  for f in 0..<encodeFrames { sources.append(H264TestPictures.nv12(width: width, height: height, frame: f)) }
  let started = enc.command("start\n")
  check(started, "the encoder starts on the engine")
  if !started {
    note(lines: enc.status, prefix: "status")
    return
  }
  for i in 0..<packets.count { _ = eout.submit(SubmitSlot(buffer: UInt32(i))) }
  for f in 0..<encodeFrames {
    raw[f].map.write(sources[f], at: 0)
    _ = ein.submit(SubmitSlot(flags: 0, tag: UInt64(f), buffer: UInt32(f), length: UInt32(need)))
  }
  _ = ein.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 99, buffer: UInt32(encodeFrames), length: 0))

  // What comes out, in order.
  var stream: [UInt8] = []
  var chunkLines = ""
  var chunks = 0
  var firstSync = false
  var fencesOK = true
  var ended = false
  var rejected = 0
  let deadline = Clock.monotonic() + 20_000_000_000
  while !ended, Clock.monotonic() < deadline {
    guard let done = try? eout.reap(wait: true, timeout: 5_000_000_000) else { break }
    for c in done {
      if c.flags & VideoFlags.endOfStream != 0 { ended = true }
      if c.length == 0 {
        if c.flags & VideoFlags.endOfStream == 0 { rejected += 1 }
        note("vpu-test: encoder: an empty bitstream buffer came back: flags \(c.flags) status \(c.status) buffer \(c.buffer)")
        continue
      }
      let bytes = packets[Int(c.buffer)].map.read(at: Int(c.offset), count: Int(c.length))
      if chunks == 0 { firstSync = c.flags & VideoFlags.sync != 0 }
      if c.fence == 0 || (try? eout.waitTimeline(c.fence, timeout: 1_000_000_000)) == nil { fencesOK = false }
      chunkLines += " [tag \(c.tag) flags \(c.flags) \(c.length) bytes, NALs\(VideoText.same(codec, "hevc") ? nalTypesHEVC(bytes) : nalTypes(bytes))]"
      stream += bytes
      chunks += 1
    }
  }
  note("vpu-test: encoder: \(chunks) bitstream buffers, \(stream.count) bytes:\(chunkLines)")
  var consumed = 0
  while consumed < encodeFrames + 1, let done = try? ein.reap(wait: true, timeout: 5_000_000_000) { consumed += done.count }
  check(chunks > 0, "the encoder returns bitstream (\(chunks) buffers, \(stream.count) bytes)")
  check(ended, "the end of stream comes back on the encoder's output port")
  check(consumed == encodeFrames + 1, "every raw frame and the end of stream come back consumed (\(consumed))")
  check(rejected == 0, "no bitstream buffer came back unused (\(rejected))")
  check(firstSync, "the first bitstream buffer is a sync point")
  check(fencesOK, "each bitstream buffer's fence was reached on the timeline")
  check(holds(enc.status, "copies 0\n"), "the host copied no bytes on the encoder")
  note(lines: enc.status, prefix: "encoder status")
  _ = enc.command("close\n")

  // The stream's structure.
  if VideoText.same(codec, "hevc") { structureHEVC(stream) } else { structureH264(stream) }


  // Back through the decoder, and each picture against its source.
  let accessUnits = VideoText.same(codec, "hevc") ? HEVCAnalysis.accessUnits(stream) : H264Analysis.accessUnits(stream)
  note("vpu-test: encoder: \(accessUnits.count) access units of\(sizes(accessUnits)) bytes")
  check(accessUnits.count == encodeFrames, "the stream is \(encodeFrames) access units (\(accessUnits.count))")
  guard !accessUnits.isEmpty, accessUnits.count <= 32 else { return }
  let back = decodeBack(ns, base, codec: codec, accessUnits, width: width, height: height)
  check(back.why.isEmpty, "the engine decodes the encoder's stream (\(back.why))")
  var allGood = true
  for f in 0..<min(accessUnits.count, encodeFrames) {
    guard let got = back.frames[f] else {
      allGood = false
      note("vpu-test: encoder: picture \(f) is missing")
      continue
    }
    let sum = H264Analysis.squaredError(got, sources[f])
    var worst = 0
    for i in 0..<got.count { worst = max(worst, abs(Int(got[i]) - Int(sources[f][i]))) }
    let psnr = H264Analysis.psnrTenthsOfDB(squaredError: sum, samples: got.count)
    let bound = H264TestPictures.isFlat(f) ? flatBoundTenths : pictureBoundTenths
    let good = H264Analysis.psnrAtLeast(squaredError: sum, samples: got.count, tenthsOfDB: bound)
    if !good { allGood = false }
    note("vpu-test: encoder: picture \(f) (\(H264TestPictures.isFlat(f) ? "flat" : "other"), \(accessUnits[f].count) bytes): PSNR \(tenths(psnr)), worst sample error \(worst), bound \(bound / 10) dB")
  }
  check(allGood, "every decoded picture is within its PSNR bound of its source: flat \(flatBoundTenths / 10) dB, the others \(pictureBoundTenths / 10) dB")
}

/// A decoder session of `codec` ("h264", "hevc") on the engine given the pictures of the PCM stream (`make` writes a coded
/// picture's access unit).
func decodePCMTest(_ ns: Namespace, _ base: String, codec: String, make: (PCMStream.CodedFrame, Bool) -> [UInt8]?) {
  guard let coded = PCMStream.codedFrames(pattern, width: width, height: height) else {
    check(false, "\(codec): the stream's pictures are made")
    return
  }
  let wanted = PCMStream.expected(width: width, height: height, frames: coded)
  var units: [[UInt8]] = []
  for f in 0..<frameCount {
    guard let au = make(coded[f], f == 0), au.count <= bitstreamBytes else {
      check(false, "\(codec): the stream's access unit \(f) is made")
      return
    }
    units.append(au)
  }
  note("vpu-test: \(codec): the stream \(pattern) is \(frameCount) frames of \(width) by \(height), \(units[0].count) bytes the first")
  decodeTest(ns, base, codec: codec, units: units, wanted: wanted)
}

/// A decoder session of `codec` on the engine given a stream's access units (the first in the first buffer, the
/// codec's headers with it) and what each decodes to: every frame that comes out is compared with it, byte for byte.
func decodeTest(_ ns: Namespace, _ base: String, codec: String, units: [[UInt8]], wanted: [[UInt8]]) {
  let frameCount = units.count
  var sizes = ""
  for f in 1..<frameCount { sizes += " \(units[f].count)" }
  note("vpu-test: \(codec): the other access units are\(sizes) bytes")

  guard let dec = Session(ns, base: base), dec.command("codec \(codec) dec\nformat nv12\n"), var din = dec.port("in"),
    var dout = dec.port("out")
  else {
    check(false, "\(codec): a decoder session opens with its ports")
    return
  }
  check((try? dout.attachTimeline()) != nil, "\(codec): the timeline attaches to the output port")
  var bits: [Buf] = []
  for _ in 0...frameCount {
    guard let b = Buf(bitstreamBytes), (try? din.register(b.vmo, size: b.size)) != nil else { break }
    bits.append(b)
  }
  check(bits.count == frameCount + 1, "\(codec): a pool of \(frameCount + 1) bitstream buffers registers")
  let started = dec.command("start\n")
  check(started, "\(codec): the decoder starts on the engine")
  if !started {
    note(lines: dec.status, prefix: "\(codec) status")
    return
  }

  // The first access unit: the engine finds the sequence and asks for frames.
  bits[0].map.write(units[0], at: 0)
  _ = din.submit(SubmitSlot(flags: 0, tag: 0, buffer: 0, length: UInt32(units[0].count)))
  let sequenced = dec.waitStatus("state awaiting\n", seconds: 5)
  check(sequenced, "\(codec): the engine reports a sequence from the first access unit")
  if !sequenced {
    note(lines: dec.status, prefix: "\(codec) status")
    return
  }
  let sequence = dec.event()
  note("vpu-test: event: \(sequence)")
  var words: [String] = []
  for w in sequence.utf8.split(separator: 0x20) { words.append(String(decoding: w, as: UTF8.self)) }
  var seqW = 0, seqH = 0, seqBuffers = 0
  if words.count == 5, VideoText.same(words[0], "sequence"), VideoText.same(words[3], "nv12") {
    seqW = VideoText.number(words[1]) ?? 0
    seqH = VideoText.number(words[2]) ?? 0
    seqBuffers = VideoText.number(words[4]) ?? 0
  }
  check(seqW >= width && seqH >= height && seqBuffers >= 4, "\(codec): the sequence is at least \(width) by \(height) in nv12 asking for 4 frames or more")

  // The frame pool: more than it asks for, so frames can be held while others are decoded.
  var frames: [Buf] = []
  let poolSize = min(seqBuffers + heldMax + 1, 16)
  for _ in 0..<poolSize {
    guard let b = Buf(seqW * seqH * 3 / 2), (try? dout.register(b.vmo, size: b.size)) != nil else { break }
    frames.append(b)
  }
  check(frames.count == poolSize && poolSize >= 4, "\(codec): a pool of \(poolSize) frame buffers registers")
  check(dec.waitStatus("state running\n", seconds: 5), "\(codec): a pool that fits answers the sequence")
  for i in 0..<frames.count { _ = dout.submit(SubmitSlot(buffer: UInt32(i))) }

  // The rest of the stream, then its end.
  for f in 1..<frameCount {
    bits[f].map.write(units[f], at: 0)
    _ = din.submit(SubmitSlot(flags: 0, tag: UInt64(f), buffer: UInt32(f), length: UInt32(units[f].count)))
  }
  _ = din.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 99, buffer: UInt32(frameCount), length: 0))

  // The frames, in order, with their tags, and their pixels against what the stream said.
  var got = 0
  var exact = 0
  var ordered = true
  var lastEnd = false
  var timelineOK = true
  var descriptorsOK = true
  var firstBad = ""
  var held: [HeldFrame] = []
  var heldTotal = 0
  var heldIntact = 0
  var referenceFlags = 0
  var decodeOnlyFlags = 0
  var flagLines = ""
  let deadline = Clock.monotonic() + 20_000_000_000
  while got < frameCount, Clock.monotonic() < deadline {
    guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
    for c in done {
      if c.length == 0 || c.frame == nil {
        note("vpu-test: a frame buffer came back with no picture: flags \(c.flags) status \(c.status) buffer \(c.buffer)")
        if c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
        _ = dout.submit(SubmitSlot(buffer: c.buffer))
        continue
      }
      if Int(c.tag) != got { ordered = false }
      if c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
      guard let d = c.frame, Int(c.buffer) < frames.count else { continue }
      if d.format != .nv12 || Int(d.width) != width || Int(d.height) != height || Int(d.stride0) < width || Int(d.stride1) < width
        || Int(d.offset1) < Int(d.stride0) * height
      {
        descriptorsOK = false
        if firstBad.isEmpty { firstBad = "frame \(got): format \(d.format.rawValue) \(d.width)x\(d.height) strides \(d.stride0) \(d.stride1) offset1 \(d.offset1)" }
      }
      if c.fence == 0 || (try? dout.waitTimeline(c.fence, timeout: 1_000_000_000)) == nil { timelineOK = false }
      // Compare the visible area, row by row, through the descriptor.
      let all = frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size)
      guard Int(c.tag) < frameCount else {
        ordered = false
        continue
      }
      let want = wanted[Int(c.tag)]
      var same = descriptorsOK
      if c.flags & VideoFlags.reference != 0 { referenceFlags += 1 }
      if c.flags & VideoFlags.decodeOnly != 0 { decodeOnlyFlags += 1 }
      flagLines += " \(c.tag):\(c.flags)"
      if same {
        for y in 0..<height {
          let row = Int(d.stride0) * y
          if Array(all[row..<(row + width)]) != Array(want[(y * width)..<((y + 1) * width)]) {
            same = false
            if firstBad.isEmpty { firstBad = "frame \(c.tag): luma row \(y) differs" }
            break
          }
        }
        for y in 0..<(height / 2) where same {
          let row = Int(d.offset1) + Int(d.stride1) * y
          if Array(all[row..<(row + width)]) != Array(want[(width * height + y * width)..<(width * height + (y + 1) * width)]) {
            same = false
            if firstBad.isEmpty { firstBad = "frame \(c.tag): chroma row \(y) differs" }
          }
        }
      }
      if !same && descriptorsOK {
        // Which luma rows differ.
        var rowsBad = ""
        var n = 0
        for y in 0..<height where n < 16 && Array(all[(Int(d.stride0) * y)..<(Int(d.stride0) * y + width)]) != Array(want[(y * width)..<((y + 1) * width)]) {
          rowsBad += " \(y)"
          n += 1
        }
        note("vpu-test: frame \(c.tag) in buffer \(c.buffer): luma rows that differ:\(rowsBad)")
      }
      if same { exact += 1 }
      got += 1
      // The client keeps the frame for a while and checks it again when it returns it: the engine must not have
      // written it meanwhile, whatever its flags say.
      held.append(HeldFrame(buffer: c.buffer, picture: Int(c.tag), descriptor: d))
      while held.count > heldMax {
        let h = held.removeFirst()
        heldTotal += 1
        if descriptorsOK, visibleMatches(frames[Int(h.buffer)], h.descriptor, wanted[h.picture]) { heldIntact += 1 }
        _ = dout.submit(SubmitSlot(buffer: h.buffer))
      }
    }
  }
  // The held frames go back, after the same check, and one of them takes the end of stream.
  for h in held {
    heldTotal += 1
    if descriptorsOK, visibleMatches(frames[Int(h.buffer)], h.descriptor, wanted[h.picture]) { heldIntact += 1 }
    _ = dout.submit(SubmitSlot(buffer: h.buffer))
  }
  held = []
  // The end of stream: the frame that carries it, or the empty buffer the host gives back with the flag.
  while !lastEnd, Clock.monotonic() < deadline {
    guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
    for c in done where c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
  }
  check(got == frameCount, "\(codec): \(frameCount) frames come out of the engine (\(got))")
  check(ordered, "\(codec): the frames come in order, each with the tag of its access unit")
  check(descriptorsOK, "\(codec): each frame's descriptor says nv12 \(width) by \(height) with its planes' strides \(firstBad)")
  check(exact == got && got > 0, "\(codec): every frame's pixels equal the stream's samples, byte for byte (\(exact) of \(got)) \(firstBad)")
  check(heldTotal == got && heldIntact == heldTotal, "\(codec): each frame held for \(heldMax) others was unchanged when it was returned (\(heldIntact) of \(heldTotal))")
  note("vpu-test: picture:flags\(flagLines); \(referenceFlags) frames flagged reference, \(decodeOnlyFlags) decode-only")
  check(timelineOK, "\(codec): each frame's fence was reached on the timeline")
  check(lastEnd, "\(codec): the end of stream comes back on the output port")
  // The input side: each access unit and the end of stream come back consumed.
  var consumed = 0
  while consumed < frameCount + 1, let done = try? din.reap(wait: true, timeout: 5_000_000_000) { consumed += done.count }
  check(consumed == frameCount + 1, "\(codec): every bitstream buffer comes back consumed (\(consumed))")
  if consumed == frameCount + 1 {
    // The event is there once the end of stream's input has come back; a read of ctl would wait for it forever.
    let end = dec.event()
    check(VideoText.same(end, "eos"), "\(codec): the end of stream is an event (\(end))")
  }
  check(holds(dec.status, "copies 0\n"), "\(codec): the host copied no bytes")
  note(lines: dec.status, prefix: "\(codec) status")
  check(dec.command("close\n"), "\(codec): the session closes")
}

@main struct VPUTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      Log.error("vpu-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    guard let base = findEngine(ns) else {
      // board-test starts this only where the engine is bound: no device is a failure, not a skip.
      var seen = ""
      for e in (try? ns.list("/dev")) ?? [] { seen += " " + e.name }
      Log.error("vpu-test: FAILED: no video device is the engine's (/dev holds:\(seen))")
      Process.exit(code: 1)
    }
    note("vpu-test: the engine is \(base)")
    note(lines: ns.readText("\(base)/caps") ?? "", prefix: "caps")
    decodePCMTest(ns, base, codec: "h264") { PCMStream.accessUnit(width: width, height: height, coded: $0, first: $1) }
    decodePCMTest(ns, base, codec: "hevc") { HEVCPCMStream.accessUnit(width: width, height: height, coded: $0, first: $1) }
    vp9Test(ns, base)
    encodeTest(ns, base, codec: "h264")
    encodeTest(ns, base, codec: "hevc")
    note(lines: ns.readText("\(base)/status") ?? "", prefix: "device after the encoder")
    Process.exit(code: finish())
  }
}

/// The structure of the HEVC encoder's stream: a start code, the video, sequence and picture parameter sets and an IDR
/// slice, a slice for each frame (the first an I slice), and the sequence parameter set's profile, level and size.
func structureHEVC(_ stream: [UInt8]) {
  let units = HEVCAnalysis.split(stream)
  var types: [Int] = []
  for u in units { types.append(u.type) }
  var kinds = ""
  var slices = 0
  var firstSlice: Int?
  let kindNames = ["B", "P", "I"]
  var firstOfPicture = 0
  for u in units where u.isSlice {
    slices += 1
    if let r = u.rbsp.first, r & 0x80 != 0 { firstOfPicture += 1 }
    var t: Int?
    var r = StreamBitReader(u.rbsp)
    if r.bit() == 1 {
      if u.isIRAP { _ = r.bit() }
      _ = r.ue()
      let k = r.ue()
      if !r.failed && k < 3 { t = k }
    }
    kinds += " " + (t.map { kindNames[$0] } ?? "?")
    if firstSlice == nil { firstSlice = t }
  }
  note("vpu-test: encoder: NAL types\(nalTypesHEVC(stream)); slices\(kinds)")
  var startCode = false
  if stream.count >= 4 {
    startCode = (stream[0] == 0 && stream[1] == 0 && stream[2] == 1) || (stream[0] == 0 && stream[1] == 0 && stream[2] == 0 && stream[3] == 1)
  }
  check(startCode, "the stream begins with a start code")
  check(types.count >= 4 && types[0] == 32 && types[1] == 33 && types[2] == 34 && (types[3] == 19 || types[3] == 20),
        "the stream begins with a VPS, an SPS, a PPS and an IDR slice")
  check(slices == encodeFrames && firstOfPicture == encodeFrames, "the stream has a slice for each frame (\(slices) slices, \(firstOfPicture) pictures, of \(encodeFrames))")
  check(firstSlice == 2, "the first slice is an I slice")
  var parsed: HEVCAnalysis.SPS?
  for u in units where u.type == 33 && parsed == nil { parsed = HEVCAnalysis.parseSPS(u.rbsp) }
  if let sps = parsed {
    note("vpu-test: encoder: SPS profile \(sps.profile) tier \(sps.tier) level \(sps.level) \(sps.width)x\(sps.height) (coded \(sps.codedWidth)x\(sps.codedHeight)) chroma \(sps.chromaFormat) depth \(sps.lumaDepth) blocks \(1 << sps.log2MinCodingBlock) to \(1 << sps.log2CodingTreeBlock)")
    check(sps.profile == 1, "the SPS says Main, as asked (general_profile_idc \(sps.profile))")
    check(sps.level == encodeLevelHEVC, "the SPS says level 3.0, as asked (general_level_idc \(sps.level))")
    check(sps.width == width && sps.height == height, "the SPS says \(width) by \(height) (\(sps.width) by \(sps.height))")
  } else {
    check(false, "the SPS parses")
  }
}

func nalTypesHEVC(_ stream: [UInt8]) -> String {
  var s = ""
  for u in HEVCAnalysis.split(stream) { s += " \(u.type)" }
  return s
}

func structureH264(_ stream: [UInt8]) {
  // The stream's structure.
  let units = H264Analysis.split(stream)
  var types: [Int] = []
  for u in units { types.append(u.type) }
  var kinds = ""
  var slices = 0
  var firstSlice: Int?
  let kindNames = ["P", "B", "I", "SP", "SI"]
  for u in units {
    guard let k = H264Analysis.sliceKind(u) else { continue }
    slices += 1
    kinds += " " + kindNames[k]
    if firstSlice == nil { firstSlice = k }
  }
  note("vpu-test: encoder: NAL types\(nalTypes(stream)); slices\(kinds)")
  var startCode = false
  if stream.count >= 4 {
    startCode = (stream[0] == 0 && stream[1] == 0 && stream[2] == 1) || (stream[0] == 0 && stream[1] == 0 && stream[2] == 0 && stream[3] == 1)
  }
  check(startCode, "the stream begins with a start code")
  check(types.count >= 3 && types[0] == 7 && types[1] == 8 && types[2] == 5, "the stream begins with an SPS, a PPS and an IDR slice")
  check(slices == encodeFrames, "the stream has a slice for each frame (\(slices) of \(encodeFrames))")
  check(firstSlice == 2, "the first slice is an I slice")
  var parsed: H264Analysis.SPS?
  for u in units where u.type == 7 && parsed == nil { parsed = H264Analysis.parseSPS(u.rbsp) }
  if let sps = parsed {
    note("vpu-test: encoder: SPS profile \(sps.profile) constraints \(sps.constraints) level \(sps.level) \(sps.width)x\(sps.height) (\(sps.macroblocksAcross)x\(sps.macroblocksDown) macroblocks) chroma \(sps.chromaFormat) reference frames \(sps.referenceFrames)")
    check(sps.profile == 66, "the SPS says Baseline, as asked (profile_idc \(sps.profile))")
    check(sps.level == encodeLevel, "the SPS says level 3.0, as asked (level_idc \(sps.level))")
    check(sps.width == width && sps.height == height, "the SPS says \(width) by \(height) (\(sps.width) by \(sps.height))")
  } else {
    check(false, "the SPS parses")
  }
}

/// Where the image holds the VP9 sample (an IVF file of six frames of 160 by 144, lossless).
let vp9Path = "/lib/video/vp9-lossless.ivf"

/// The VP9 decoder on the sample: each IVF frame is one access unit (a buffer), and each picture that comes out is the one
/// the encoder was given, byte for byte.
func vp9Test(_ ns: Namespace, _ base: String) {
  guard let file = try? ns.memory(vp9Path, executable: false), file.size > 0,
    let map = try? VMO.map(file.vmo, length: Int(file.size), writable: false)
  else {
    check(false, "vp9: the sample is in the image (\(vp9Path))")
    return
  }
  guard let ivf = IVF.parse(map.read(at: 0, count: Int(file.size))), ivf.width == width, ivf.height == height,
    ivf.frames.count == VP9Sample.pictures
  else {
    check(false, "vp9: the sample is an IVF of \(VP9Sample.pictures) frames of \(width) by \(height)")
    return
  }
  var wanted: [[UInt8]] = []
  for f in 0..<VP9Sample.pictures { wanted.append(VP9Sample.nv12(frame: f)) }
  note("vpu-test: vp9: the sample is \(ivf.frames.count) frames of \(width) by \(height), \(sizes(ivf.frames)) bytes")
  decodeTest(ns, base, codec: "vp9", units: ivf.frames, wanted: wanted)
}
