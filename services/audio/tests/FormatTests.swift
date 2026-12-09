// SPDX-License-Identifier: BSD-3-Clause

// A push stream's own format and the resampler (D219), hosted: the control lines that set a format, each sample format and
// channel count decoded, a tone converted between rates (its level, its pitch, what aliases), the same output however the
// quanta are cut, and the tail of a closed stream played out.

import AudioMix
import Foundation
import Testing

func s16bytes(_ v: [Int16]) -> [UInt8] {
  v.flatMap { x -> [UInt8] in [UInt8(truncatingIfNeeded: x), UInt8(truncatingIfNeeded: x >> 8)] }
}

/// `frames` frames of a tone of `hz` at `rate`, 16-bit, `channels` the same, at `level` of full scale.
func sine(_ hz: Double, rate: Int, frames: Int, level: Double = 0.5, channels: Int = 2) -> [UInt8] {
  var v: [Int16] = []
  for i in 0..<frames {
    let x = Int16((level * 32767 * sin(2 * Double.pi * hz * Double(i) / Double(rate))).rounded())
    for _ in 0..<channels { v.append(x) }
  }
  return s16bytes(v)
}

/// One quantum of `g` at `rate`, the left channel as floats, and whether any stream gave frames.
func quantumOf(_ g: Graph, rate: Int, quantum: Int) -> ([Float], Bool) {
  let f32 = DeviceFormat(sample: .f32, channels: 2)
  var bytes = [UInt8](repeating: 0, count: quantum * f32.frameBytes)
  let gave = bytes.withUnsafeMutableBytes { g.render(frames: quantum, format: f32, rate: rate, into: $0) }
  var out: [Float] = []
  for i in 0..<quantum {
    let at = i * 8
    out.append(Float(bitPattern: UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24))
  }
  return (out, gave)
}

/// What `g` plays at `rate` in quanta of `quantum` frames, until it gives none (three quanta running): the left channel.
func playAll(_ g: Graph, rate: Int, quantum: Int) -> [Float] {
  var out: [Float] = []
  var silent = 0
  while silent < 3 {
    let (q, gave) = quantumOf(g, rate: rate, quantum: quantum)
    silent = gave ? 0 : silent + 1
    if gave { out += q }
  }
  return out
}

/// `bytes` in `format` written as the queue takes them, played at `rate` as it fills (so the stream is never late), closed, and
/// played out.
func convert(_ bytes: [UInt8], _ format: StreamFormat, rate: Int, quantum: Int) -> [Float] {
  let g = Graph()
  let s = g.open(format: format)
  var out: [Float] = []
  var at = 0
  while at < bytes.count {
    let n = min(4096, bytes.count - at)
    if s.write(Array(bytes[at..<(at + n)])) != nil {
      at += n
    } else {
      out += quantumOf(g, rate: rate, quantum: quantum).0
    }
  }
  s.close()
  return out + playAll(g, rate: rate, quantum: quantum)
}

func rms(_ x: ArraySlice<Float>) -> Double { (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot() }

@Test func controlLinesSetAFormatAndStartTheData() {
  var f = StreamFormat.standard
  func apply(_ line: String) -> StreamControl { StreamControl.apply(Array(line.utf8), to: f) }
  #expect(f == StreamFormat(sample: .s16, channels: 2, rate: 44100))
  if case .format(let g) = apply("speed 48000") { f = g }
  if case .format(let g) = apply("chans 1") { f = g }
  if case .format(let g) = apply("bits 24") { f = g }
  #expect(f == StreamFormat(sample: .s24, channels: 1, rate: 48000) && f.frameBytes == 3)
  if case .format(let g) = apply("bits 32") { f = g }
  #expect(f.sample == .s32)
  if case .format(let g) = apply("float") { f = g }
  #expect(f.sample == .f32 && f.name == "f32 1 speed 48000")
  if case .format(let g) = apply("bits 32") { f = g }
  #expect(f.sample == .f32)  // still floats: 32 bits says only the size
  if case .format(let g) = apply("int") { f = g }
  #expect(f.sample == .s32)
  if case .format(let g) = apply("bits 8") { f = g }
  #expect(f.sample == .u8)
  #expect(apply("data") == .data)
  #expect(apply("  speed \t 8000\r") == .format(StreamFormat(sample: .u8, channels: 1, rate: 8000)))
  #expect(apply("") == .format(f))
  for bad in ["speed 100", "speed 400000", "speed x", "speed", "chans 0", "chans 9", "bits 12", "data now", "volume 50", "float 1"] {
    #expect(apply(bad) == .invalid, "\(bad)")
  }
}

@Test func everySampleFormatAndChannelCountIsDecodedToLeftAndRight() {
  func one(_ f: StreamFormat, _ bytes: [UInt8]) -> (Float, Float) { f.stereo(bytes, at: 0) }
  #expect(one(StreamFormat(sample: .u8, channels: 2, rate: 8000), [0, 255]) == (-1, 127.0 / 128))
  #expect(one(StreamFormat(sample: .u8, channels: 1, rate: 8000), [128]) == (0, 0))
  #expect(one(StreamFormat(sample: .s16, channels: 2, rate: 8000), s16bytes([-32768, 16384])) == (-1, 0.5))
  #expect(one(StreamFormat(sample: .s24, channels: 2, rate: 8000), [0, 0, 0x80, 0, 0, 0x40]) == (-1, 0.5))
  #expect(one(StreamFormat(sample: .s32, channels: 2, rate: 8000), [0, 0, 0, 0x80, 0, 0, 0, 0x40]) == (-1, 0.5))
  let half = Float(0.25).bitPattern
  let fb = [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: half >> UInt32($0)) }
  #expect(one(StreamFormat(sample: .f32, channels: 1, rate: 8000), fb) == (0.25, 0.25))  // mono is both
  // More than two channels: the first two.
  #expect(one(StreamFormat(sample: .s16, channels: 6, rate: 8000), s16bytes([100, 200, 300, 400, 500, 600])).0 == 100.0 / 32768)
  #expect(one(StreamFormat(sample: .s16, channels: 6, rate: 8000), s16bytes([100, 200, 300, 400, 500, 600])).1 == 200.0 / 32768)
}

@Test func aStreamInItsOwnFormatIsConverted() {
  let h = Graph()
  let t = h.open(format: StreamFormat(sample: .u8, channels: 1, rate: 48000))
  _ = t.write([128, 255, 0])
  let (l, gave) = quantumOf(h, rate: 48000, quantum: 3)  // its own rate: its frames as they are, one channel in both
  #expect(gave && l[0] == 0 && abs(l[1] - 127.0 / 128) < 1e-6 && l[2] == -1)
}

@Test func aToneKeepsItsLevelAndItsPitchGoingBetweenRates() {
  for (from, to) in [(44100, 48000), (48000, 44100), (22050, 48000), (8000, 44100), (96000, 48000), (44100, 192000)] {
    let hz = 1000.0
    let n = from * 2
    let out = convert(sine(hz, rate: from, frames: n, level: 0.5), StreamFormat(sample: .s16, channels: 2, rate: from), rate: to, quantum: 256)
    // Whole length, to a filter's width.
    let expected = n * to / from
    #expect(abs(out.count - expected) <= 300, "\(from) to \(to): \(out.count) frames, wanted \(expected)")
    // Level: the middle's RMS of a half-scale sine is 0.5/sqrt 2.
    let mid = out[(out.count / 4)..<(3 * out.count / 4)]
    #expect(abs(rms(mid) - 0.5 / 2.0.squareRoot()) < 0.003, "\(from) to \(to): rms \(rms(mid))")
    // Pitch: against the ideal tone at the output's rate, the sample-wise error is small once the phase is found.
    var best = Double.infinity
    for shift in stride(from: -2.0, through: 2.0, by: 0.05) {
      var e = 0.0
      for i in (out.count / 4)..<(out.count / 4 + 2000) {
        let ideal = 0.5 * sin(2 * Double.pi * hz * (Double(i) + shift) / Double(to))
        e += (Double(out[i]) - ideal) * (Double(out[i]) - ideal)
      }
      best = min(best, (e / 2000).squareRoot())
    }
    #expect(best < 0.002, "\(from) to \(to): error \(best)")
  }
}

@Test func whatWouldAliasIsRejectedGoingDown() {
  // 48,000 to 32,000: a tone at 20 kHz is past the output's Nyquist, 16 kHz; it must not come back as a 12 kHz tone.
  let n = 48000
  let out = convert(sine(20000, rate: 48000, frames: n, level: 0.5), StreamFormat(sample: .s16, channels: 2, rate: 48000), rate: 32000, quantum: 256)
  let mid = out[(out.count / 4)..<(3 * out.count / 4)]
  #expect(rms(mid) < 0.5 / 2.0.squareRoot() * 0.001, "alias rms \(rms(mid))")  // 60 dB down
  // And one well inside, 12 kHz, passes.
  let kept = convert(sine(12000, rate: 48000, frames: n, level: 0.5), StreamFormat(sample: .s16, channels: 2, rate: 48000), rate: 32000, quantum: 256)
  #expect(abs(rms(kept[(kept.count / 4)..<(3 * kept.count / 4)]) - 0.5 / 2.0.squareRoot()) < 0.01)
}

@Test func theGainIsFlatAcrossThePassband() {
  // 44,100 to 48,000: from 100 Hz to 18 kHz within 0.1 dB.
  for hz in [100.0, 1000, 5000, 10000, 15000, 18000] {
    let out = convert(sine(hz, rate: 44100, frames: 22050, level: 0.5), StreamFormat(sample: .s16, channels: 2, rate: 44100), rate: 48000, quantum: 256)
    let r = rms(out[(out.count / 4)..<(3 * out.count / 4)])
    let db = 20 * log10(r / (0.5 / 2.0.squareRoot()))
    #expect(abs(db) < 0.1, "\(hz) Hz: \(db) dB")
  }
}

@Test func theOutputDoesntDependOnHowTheQuantaAreCut() {
  let bytes = sine(1234, rate: 44100, frames: 6000, level: 0.4)
  let format = StreamFormat(sample: .s16, channels: 2, rate: 44100)
  let a = convert(bytes, format, rate: 48000, quantum: 256)
  let b = convert(bytes, format, rate: 48000, quantum: 7)
  let n = min(a.count, b.count)
  #expect(n > 6000)
  #expect(a[0..<n] == b[0..<n])
}

@Test func aClosedStreamPlaysItsLastFramesOutAndGoes() {
  let g = Graph()
  let s = g.open(format: StreamFormat(sample: .s16, channels: 1, rate: 8000))
  _ = s.write(s16bytes([Int16](repeating: 16384, count: 800)))
  s.close()
  let out = playAll(g, rate: 48000, quantum: 128)
  // 800 frames at 8,000 is 0.1 s: 4,800 at 48,000, give or take the filter.
  #expect(abs(out.count - 4800) <= 140 && g.all.isEmpty)
  // A constant is a constant (unity gain at zero Hz), until the last frames fade into the silence after it.
  #expect(abs(out[2400] - 0.5) < 0.001)
  #expect(s.underruns == 0)
}

@Test func streamsOfDifferentRatesAndFormatsMixTogether() {
  let g = Graph()
  let a = g.open()  // 9front's
  let b = g.open(format: StreamFormat(sample: .s16, channels: 1, rate: 8000))
  _ = a.write(s16bytes([Int16](repeating: 8192, count: 2 * 22050)))
  _ = b.write(s16bytes([Int16](repeating: 8192, count: 800)))
  a.close()
  b.close()
  let out = playAll(g, rate: 48000, quantum: 256)
  // While both play, 0.25 and 0.25 make 0.5; once the short one is out, 0.25.
  #expect(abs(out[2000] - 0.5) < 0.002)
  #expect(abs(out[7000] - 0.25) < 0.002)
  #expect(g.all.isEmpty)
}

@Test func aLateConvertingStreamUnderrunsAndCatchesUp() {
  let g = Graph()
  let s = g.open(format: StreamFormat(sample: .s16, channels: 2, rate: 22050))
  _ = s.write(sine(440, rate: 22050, frames: 400))
  // At 44,100 a quantum of 256 takes 128 of this stream's frames: two quanta, then not enough for a third.
  let device = DeviceFormat(sample: .s16, channels: 2)
  var gave = render(g, 256, device).1
  #expect(gave && s.underruns == 0)
  gave = render(g, 256, device).1
  #expect(gave && s.underruns == 0)
  gave = render(g, 256, device).1
  #expect(gave && s.underruns == 1)  // part of it, then silence: its client was late
  _ = s.write(sine(440, rate: 22050, frames: 400))
  gave = render(g, 256, device).1
  #expect(gave)
}
