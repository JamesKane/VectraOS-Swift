// SPDX-License-Identifier: BSD-3-Clause

// When the latch thread's vblanks are (D214): `origin` plus n periods.
// With a display that says when its frames latch, each such time moves
// the origin onto it, so the two don't drift apart; without one they are
// Radharc's own.

public struct VblankClock: Equatable, Sendable {
  /// The period where nothing says one: 60 Hz.
  public static let nominal: Int64 = 16_666_667

  /// When vblank 0 was.
  public private(set) var origin: Int64
  public private(set) var period = nominal
  /// Whether a latch the display saw has set the origin.
  public private(set) var locked = false

  public init(origin: Int64) { self.origin = origin }

  public func at(_ n: Int64) -> Int64 { origin + n * period }

  /// The first vblank at or after `time`.
  public func after(_ time: Int64) -> Int64 { time <= origin ? 0 : (time - origin + period - 1) / period }

  /// The display's refresh, in millihertz (0: it doesn't say), taken at
  /// `now`. The next vblank keeps its number and its time.
  public mutating func mode(refresh: UInt32, now: Int64) {
    let new = refresh == 0 ? Self.nominal : 1_000_000_000_000 / Int64(refresh)
    guard new != period else { return }
    let n = after(now)
    origin = at(n) - n * new
    period = new
    locked = false
  }

  /// The display latched a frame at `time` (0: it doesn't say when). The
  /// vblank nearest it moves there.
  public mutating func latched(_ time: Int64) {
    guard time > 0 else { return }
    let since = time - origin
    let n = (since + (since < 0 ? -period / 2 : period / 2)) / period
    origin = time - n * period
    locked = true
  }
}
