// SPDX-License-Identifier: BSD-3-Clause

// The audio service's graph (D179), its first part: push streams mixed
// into one device. A push stream is one client's frames in its own format (D219), 9front's
// (16-bit stereo, 44,100 a second) when it says none, converted to the device's rate, queued as the
// client writes them; each quantum the graph takes a quantum's frames
// from every stream, sums them as 32-bit floats, and writes the sum into
// the device's lent buffer (D180, D181) in the device's format, clipped.
// A stream with fewer frames than a quantum gives what it has, the rest
// silence: an underrun of its own (its client was late), never the
// device's. A stream whose channel has closed plays out what it holds and
// then goes.

import Sys

/// One client's push stream: a queue of its bytes in its own format (`StreamFormat`, 9front's by default), written on the
/// service's dispatcher and taken on the mixing thread, converted there to the device's rate (D219).
public final class PushStream: @unchecked Sendable {
  public let id: Int
  public let format: StreamFormat
  /// Bytes it may hold: about 370 ms of its own format, at least 64 KiB, at most 1 MiB; more than a Node write.
  public let capacity: Int
  static let minimumCapacity = 65536
  let lock = Lock()
  var bytes: [UInt8] = []
  var start = 0
  public private(set) var closed = false
  public private(set) var frames: UInt64 = 0
  public private(set) var underruns: UInt64 = 0
  /// Whether it has given frames since it last ran dry: a stream that
  /// hasn't started isn't late.
  var flowing = false
  // The conversion to the device's rate, made at the first quantum at that rate: its filter, the input decoded to floats (stereo
  // frames, the first `half - 1` of them silence before the stream began), where the output point is (`base`, and `num` over the
  // device's rate past it) and where the real frames end (the zeros after them let the last one play).
  var resampler: Resampler?
  var hist: [Float] = []
  var base = 0
  var num = 0
  var realEnd = 0

  public init(id: Int, format: StreamFormat = .standard) {
    self.id = id
    self.format = format
    capacity = min(1 << 20, max(Self.minimumCapacity, format.frameBytes * format.rate * 3 / 8))
  }

  /// Bytes queued and not yet mixed.
  public var buffered: Int { lock.withLock { bytes.count - start } }

  /// Takes `data` whole, or nothing (nil) if it doesn't fit yet: the
  /// client's write waits.
  public func write(_ data: [UInt8]) -> UInt32? {
    lock.withLock { () -> UInt32? in
      let held = bytes.count - start
      guard held + data.count <= capacity || held == 0 else { return nil }
      // What was mixed goes before the queue grows past its capacity.
      if start > 0, start == bytes.count || start >= capacity {
        bytes.removeSubrange(0..<start)
        start = 0
      }
      bytes += data
      return UInt32(data.count)
    }
  }

  public func close() { lock.withLock { closed = true } }

  /// Drops what it holds, unplayed: there is no device.
  public func drop() {
    lock.withLock {
      bytes.removeAll(keepingCapacity: true)
      start = 0
      flowing = false
      hist.removeAll(keepingCapacity: true)
      base = 0
      num = 0
      realEnd = 0
    }
  }

  /// Closed and played out: the graph drops it.
  public var finished: Bool {
    lock.withLock {
      closed && bytes.count - start < format.frameBytes && (resampler == nil || base >= realEnd)
    }
  }

  /// Adds up to `count` of its frames, at `rate` frames a second, into `mix` (interleaved stereo floats, two a frame): the
  /// frames it gave.
  public func take(_ count: Int, rate: Int = StreamFormat.standard.rate, into mix: inout [Float]) -> Int {
    lock.withLock { () -> Int in
      let n = format.rate == rate ? direct(count, into: &mix) : converting(count, rate: rate, into: &mix)
      frames += UInt64(n)
      if n < count {
        // Dry: late if it had been giving and isn't closing.
        if flowing && !closed { underruns += 1 }
        flowing = false
      } else {
        flowing = true
      }
      return n
    }
  }

  /// The stream's rate is the device's: its frames as they are.
  func direct(_ count: Int, into mix: inout [Float]) -> Int {
    let size = format.frameBytes
    let n = min((bytes.count - start) / size, count)
    var at = start
    for f in 0..<n {
      let (l, r) = format.stereo(bytes, at: at)
      mix[2 * f] += l
      mix[2 * f + 1] += r
      at += size
    }
    start = at
    return n
  }

  /// Decodes queued frames into `hist` until it holds `total` frames or the queue is out of whole frames.
  func decode(upTo total: Int) {
    let size = format.frameBytes
    while hist.count < 2 * total, bytes.count - start >= size {
      let (l, r) = format.stereo(bytes, at: start)
      hist.append(l)
      hist.append(r)
      start += size
      realEnd += 1
    }
  }

  func converting(_ count: Int, rate: Int, into mix: inout [Float]) -> Int {
    if resampler == nil || resampler!.outRate != rate || resampler!.inRate != format.rate {
      resampler = Resampler(inRate: format.rate, outRate: rate)
      hist.removeAll(keepingCapacity: true)
      num = 0
    }
    let half = resampler!.half
    if hist.isEmpty {
      hist = [Float](repeating: 0, count: 2 * (half - 1))
      base = half - 1
      realEnd = half - 1
    }
    var produced = 0
    while produced < count {
      let need = base + half + 1
      decode(upTo: need)
      var have = hist.count / 2
      if have < need {
        // Out of input. A stream closing and played out has silence after its last frame for the filter to read; one that
        // is only late has nothing more to give yet.
        guard closed, bytes.count - start < format.frameBytes, base < realEnd else { break }
        hist.append(contentsOf: [Float](repeating: 0, count: 2 * (need - have)))
        have = need
      }
      let (l, r) = resampler!.frame(hist, base: base, remainder: num)
      mix[2 * produced] += l
      mix[2 * produced + 1] += r
      produced += 1
      num += resampler!.inRate
      while num >= resampler!.outRate {
        num -= resampler!.outRate
        base += 1
      }
    }
    // What the filter has no more use for goes.
    let drop = base - (half - 1)
    if drop >= 4096 {
      hist.removeSubrange(0..<(2 * drop))
      base -= drop
      realEnd -= drop
    }
    return produced
  }
}

/// The device side's format, as the lease's layout gives it: sample
/// format (s16, s32 or f32) and channels.
public struct DeviceFormat: Equatable, Sendable {
  public enum Sample: Equatable, Sendable { case s16, s32, f32 }
  public var sample: Sample
  public var channels: Int

  public init(sample: Sample, channels: Int) {
    self.sample = sample
    self.channels = channels
  }

  /// From the lease's layout's sample index (s8, u8, s16, s24, s32, f32),
  /// nil for one the graph doesn't write.
  public init?(sampleIndex: UInt32, channels: UInt32) {
    switch sampleIndex {
    case 2: sample = .s16
    case 4: sample = .s32
    case 5: sample = .f32
    default: return nil
    }
    guard channels >= 1 else { return nil }
    self.channels = Int(channels)
  }

  public var sampleBytes: Int { sample == .s16 ? 2 : 4 }
  public var frameBytes: Int { sampleBytes * channels }
}

/// Every stream, and the quantum's mix written out.
public final class Graph: @unchecked Sendable {
  let lock = Lock()
  var streams: [PushStream] = []
  var nextID = 0
  public private(set) var quanta: UInt64 = 0
  /// Quanta in which some stream gave frames.
  public private(set) var audible: UInt64 = 0
  var mix: [Float] = []

  public init() {}

  public func open(format: StreamFormat = .standard) -> PushStream {
    lock.withLock {
      nextID += 1
      let s = PushStream(id: nextID, format: format)
      streams.append(s)
      return s
    }
  }

  public var all: [PushStream] { lock.withLock { streams } }

  /// Whether any stream holds frames to play.
  public var pending: Bool { lock.withLock { streams.contains { $0.buffered >= $0.format.frameBytes } } }

  /// One quantum of `frames` mixed into `out` (`frames` frames of
  /// `format`), the streams played out dropped: whether any gave frames.
  @discardableResult
  public func render(frames: Int, format: DeviceFormat, rate: Int = StreamFormat.standard.rate,
                     into out: UnsafeMutableRawBufferPointer) -> Bool {
    let current = lock.withLock { () -> [PushStream] in
      streams.removeAll { $0.finished }
      return streams
    }
    if mix.count != 2 * frames { mix = [Float](repeating: 0, count: 2 * frames) }
    for i in 0..<mix.count { mix[i] = 0 }
    var gave = false
    for s in current where s.take(frames, rate: rate, into: &mix) > 0 { gave = true }
    unsafe Self.write(mix, frames: frames, format: format, into: out)
    lock.withLock {
      quanta += 1
      if gave { audible += 1 }
    }
    return gave
  }

  /// Stereo floats into the device's frames: clipped to [-1, 1]; one
  /// channel takes the average, more than two take left and right and
  /// silence on the rest.
  public static func write(_ mix: [Float], frames: Int, format: DeviceFormat, into out: UnsafeMutableRawBufferPointer) {
    precondition(unsafe out.count >= frames * format.frameBytes)
    var at = 0
    for f in 0..<frames {
      for c in 0..<format.channels {
        var v: Float = format.channels == 1 ? (mix[2 * f] + mix[2 * f + 1]) / 2 : c < 2 ? mix[2 * f + c] : 0
        v = min(max(v, -1), 1)
        switch format.sample {
        case .s16:
          let x = v * 32767
          let s = UInt16(bitPattern: Int16(x >= 0 ? x + 0.5 : x - 0.5))  // to nearest (no libm)
          unsafe out[at] = UInt8(truncatingIfNeeded: s)
          unsafe out[at + 1] = UInt8(truncatingIfNeeded: s >> 8)
        case .s32:
          let x = Double(v) * 2147483647
          let s = UInt32(bitPattern: Int32(x >= 0 ? x + 0.5 : x - 0.5))
          for b in 0..<4 { unsafe out[at + b] = UInt8(truncatingIfNeeded: s >> (8 * UInt32(b))) }
        case .f32:
          let s = v.bitPattern
          for b in 0..<4 { unsafe out[at + b] = UInt8(truncatingIfNeeded: s >> (8 * UInt32(b))) }
        }
        at += format.sampleBytes
      }
    }
  }
}
