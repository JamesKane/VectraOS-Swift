// SPDX-License-Identifier: BSD-3-Clause

// A push stream's own format (D219): the rate, the channels and the sample
// format its client writes, and the control lines that say them. The graph
// converts every stream at its edge, to 32-bit float stereo at the device's
// rate (D179), so a client writes what it has.

/// What one stream's client writes.
public struct StreamFormat: Equatable, Sendable {
  public enum Sample: Equatable, Sendable { case u8, s16, s24, s32, f32 }
  public var sample: Sample
  public var channels: Int
  public var rate: Int

  /// 9front's: 16-bit stereo, 44,100 frames a second.
  public static let standard = StreamFormat(sample: .s16, channels: 2, rate: 44100)
  public static let rates = 4000...192000
  public static let channelCounts = 1...8

  public init(sample: Sample, channels: Int, rate: Int) {
    self.sample = sample
    self.channels = channels
    self.rate = rate
  }

  public var sampleBytes: Int {
    switch sample {
    case .u8: 1
    case .s16: 2
    case .s24: 3
    case .s32, .f32: 4
    }
  }

  public var frameBytes: Int { sampleBytes * channels }

  /// The word the status says it by: `s16 2 speed 44100`.
  public var name: String { sampleName + " " + String(channels) + " speed " + String(rate) }

  public var sampleName: String {
    switch sample {
    case .u8: "u8"
    case .s16: "s16"
    case .s24: "s24"
    case .s32: "s32"
    case .f32: "f32"
    }
  }

  /// One frame at `at` in `bytes` as left and right: one channel is both, more than two give their first two. Integer samples
  /// are little-endian, signed but for 8 bits, which are unsigned as 9front's are.
  public func stereo(_ bytes: [UInt8], at: Int) -> (Float, Float) {
    func sample(_ c: Int) -> Float {
      let p = at + c * sampleBytes
      switch self.sample {
      case .u8: return (Float(Int(bytes[p]) - 128)) * (1 / 128)
      case .s16: return Float(Int16(bitPattern: UInt16(bytes[p]) | UInt16(bytes[p + 1]) << 8)) * (1 / 32768)
      case .s24:
        let v = Int32(bitPattern: UInt32(bytes[p]) << 8 | UInt32(bytes[p + 1]) << 16 | UInt32(bytes[p + 2]) << 24) >> 8
        return Float(v) * (1 / 8388608)
      case .s32:
        let v = Int32(bitPattern: UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16 | UInt32(bytes[p + 3]) << 24)
        return Float(v) * (1 / 2147483648)
      case .f32:
        return Float(bitPattern: UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16 | UInt32(bytes[p + 3]) << 24)
      }
    }
    let l = sample(0)
    return (l, channels == 1 ? l : sample(1))
  }
}

/// What a line written to a stream's control says (the `new` file, D219), 9front's audioctl words:
/// `speed N` (frames a second), `chans N`, `bits N` (8, 16, 24 or 32), `float` (32-bit samples are IEEE floats) and `int` (they
/// are not); and `data`, after which the channel's bytes are audio.
public enum StreamControl: Equatable, Sendable {
  case format(StreamFormat)
  case data
  case invalid

  /// `line` applied to `format`: the format it makes, or `data`, or invalid.
  public static func apply(_ line: [UInt8], to format: StreamFormat) -> StreamControl {
    var words: [[UInt8]] = []
    var word: [UInt8] = []
    for b in line {
      if b == 0x20 || b == 0x09 || b == 0x0D {
        if !word.isEmpty { words.append(word) }
        word = []
      } else {
        word.append(b)
      }
    }
    if !word.isEmpty { words.append(word) }
    guard let first = words.first else { return .format(format) }
    func number(_ w: [UInt8]) -> Int? {
      guard !w.isEmpty, w.count < 10 else { return nil }
      var n = 0
      for c in w {
        guard c >= 0x30, c <= 0x39 else { return nil }
        n = n * 10 + Int(c - 0x30)
      }
      return n
    }
    func is_(_ w: [UInt8], _ s: String) -> Bool { w.elementsEqual(s.utf8) }
    var f = format
    if is_(first, "data"), words.count == 1 { return .data }
    if is_(first, "speed"), words.count == 2, let n = number(words[1]), StreamFormat.rates.contains(n) {
      f.rate = n
    } else if is_(first, "chans"), words.count == 2, let n = number(words[1]), StreamFormat.channelCounts.contains(n) {
      f.channels = n
    } else if is_(first, "bits"), words.count == 2, let n = number(words[1]) {
      switch n {
      case 8: f.sample = .u8
      case 16: f.sample = .s16
      case 24: f.sample = .s24
      case 32: f.sample = format.sample == .f32 ? .f32 : .s32
      default: return .invalid
      }
    } else if is_(first, "float"), words.count == 1 {
      f.sample = .f32
    } else if is_(first, "int"), words.count == 1 {
      if f.sample == .f32 { f.sample = .s32 }
    } else {
      return .invalid
    }
    return .format(f)
  }
}
