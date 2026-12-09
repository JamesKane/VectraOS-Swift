// SPDX-License-Identifier: BSD-3-Clause

// The resampler (D219): a stream's rate to the device's by a windowed sinc, as audio.md §5.2 asks. A polyphase table of a Kaiser-
// windowed sinc, its cutoff just under the lower of the two rates' Nyquist and its width scaled to it, so a down-conversion
// rejects what would alias; the position kept as an exact fraction of the output rate (no drift over hours); stereo, in
// 32-bit floats. No libm: the sine and the Bessel function are series, computed once when a stream starts.

/// sin(x) and I0(x) by their series, and the windowed sinc made of them.
enum SincMath {
  static let pi = 3.141592653589793

  /// sin x: reduced to [-pi, pi], then its Taylor series to x^17 (error under 1e-12 there).
  static func sin(_ x: Double) -> Double {
    let twoPi = 2 * pi
    var r = x - Double(Int(x / twoPi)) * twoPi
    if r > pi { r -= twoPi }
    if r < -pi { r += twoPi }
    let x2 = r * r
    var term = r
    var sum = r
    var k = 1.0
    for _ in 0..<8 {
      term *= -x2 / ((k + 1) * (k + 2))
      sum += term
      k += 2
    }
    return sum
  }

  /// The modified Bessel function of the first kind, order 0.
  static func i0(_ x: Double) -> Double {
    var sum = 1.0
    var term = 1.0
    let q = x * x / 4
    var k = 1.0
    while k < 60 {
      term *= q / (k * k)
      sum += term
      if term < 1e-14 * sum { break }
      k += 1
    }
    return sum
  }

  /// The filter at `t` input frames from the output point: `cutoff` (of the input's Nyquist) sinc under a Kaiser window `half`
  /// frames to a side.
  static func tap(_ t: Double, cutoff: Double, half: Double, beta: Double) -> Double {
    guard abs(t) < half else { return 0 }
    let x = pi * cutoff * t
    let sinc = abs(x) < 1e-9 ? 1.0 : sin(x) / x
    let r = t / half
    let window = i0(beta * (1 - r * r).squareRoot()) / i0(beta)
    return cutoff * sinc * window
  }
}

/// One stream's converter from `inRate` to `outRate` frames a second.
public struct Resampler: Sendable {
  public static let phases = 256
  /// Zero crossings of the sinc to a side (frames to a side at the lower rate's scale); the Kaiser beta below is about 90 dB of rejection.
  static let baseHalf = 24
  static let maxHalf = 192
  static let beta = 9.5
  /// The cutoff's share of the lower Nyquist: the transition band lives above it.
  static let guardBand = 0.96

  public let inRate: Int
  public let outRate: Int
  /// Input frames to a side of the filter: the frames needed before and after a position.
  public let half: Int
  /// `phases + 1` rows of `2 * half` taps, row `p` the filter `p / phases` of a frame past the sample.
  let table: [Float]

  public init(inRate: Int, outRate: Int) {
    self.inRate = inRate
    self.outRate = outRate
    let cutoff = inRate <= outRate ? Self.guardBand : Self.guardBand * Double(outRate) / Double(inRate)
    // The ceiling by hand: tier 0 links no libm.
    let want = Double(Self.baseHalf) / cutoff
    var h = Int(want)
    if Double(h) < want { h += 1 }
    h = min(Self.maxHalf, h)
    half = h
    var t = [Float](repeating: 0, count: (Self.phases + 1) * 2 * h)
    for p in 0...Self.phases {
      let frac = Double(p) / Double(Self.phases)
      var sum = 0.0
      var row = [Double](repeating: 0, count: 2 * h)
      for j in 0..<(2 * h) {
        // Tap j is input frame floor(pos) + j - h + 1, at distance (j - h + 1) - frac from the output point.
        let v = SincMath.tap(Double(j - h + 1) - frac, cutoff: cutoff, half: Double(h), beta: Self.beta)
        row[j] = v
        sum += v
      }
      // Unity gain at DC in every phase.
      for j in 0..<(2 * h) { t[p * 2 * h + j] = Float(row[j] / sum) }
    }
    table = t
  }

  /// Whether the rates differ: equal rates pass frames unchanged.
  public var converts: Bool { inRate != outRate }

  /// One output frame from `hist` (stereo frames, interleaved), the output point `num` over `outRate` input frames past frame
  /// `base`: needs frames `base - half + 1 ... base + half`, which the caller has.
  func frame(_ hist: [Float], base: Int, remainder num: Int) -> (Float, Float) {
    let scaled = num * Self.phases
    let p = scaled / outRate
    let a = Float(scaled % outRate) / Float(outRate)
    let n = 2 * half
    var l0: Float = 0, r0: Float = 0, l1: Float = 0, r1: Float = 0
    let first = 2 * (base - half + 1)
    unsafe table.withUnsafeBufferPointer { t in
      let row0 = p * n, row1 = (p + 1) * n
      for j in 0..<n {
        let x = hist[first + 2 * j], y = hist[first + 2 * j + 1]
        let c0 = unsafe t[row0 + j], c1 = unsafe t[row1 + j]
        l0 += c0 * x
        r0 += c0 * y
        l1 += c1 * x
        r1 += c1 * y
      }
    }
    return (l0 + (l1 - l0) * a, r0 + (r1 - r0) * a)
  }
}
