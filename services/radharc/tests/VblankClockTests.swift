// SPDX-License-Identifier: BSD-3-Clause

import Testing

@testable import Radharc

@Suite struct VblankClockTests {
  @Test func countsFromItsOrigin() {
    let clock = VblankClock(origin: 1000)
    #expect(clock.at(0) == 1000)
    #expect(clock.after(0) == 0)
    #expect(clock.after(1001) == 1)
    #expect(clock.after(clock.at(7)) == 7)
    #expect(!clock.locked)
  }

  @Test func aLatchMovesTheNearestVblankThere() {
    var clock = VblankClock(origin: 0)
    let p = clock.period
    clock.latched(10 * p + 3_000_000)
    #expect(clock.locked)
    #expect(clock.at(10) == 10 * p + 3_000_000)
    // One in the second half of a period is the next vblank, early.
    clock.latched(clock.at(20) - 2_000_000)
    #expect(clock.at(20) == 10 * p + 3_000_000 + 10 * p - 2_000_000)
  }

  @Test func noTimeLeavesItAlone() {
    var clock = VblankClock(origin: 5)
    clock.latched(0)
    #expect(clock == VblankClock(origin: 5))
  }

  /// A display at 59.954 Hz, as the Orange Pi 6 Plus's monitor: followed
  /// for two minutes, it stays within a microsecond of its latches, where
  /// 60 Hz of Radharc's own would have passed it five times.
  @Test func followsADisplayThatIsNotSixtyHertz() {
    var clock = VblankClock(origin: 0)
    clock.mode(refresh: 59_954, now: 1_000_000)
    let real: Int64 = 16_679_385
    var worst: Int64 = 0
    for i in Int64(1)...7200 {
      let time = 4_000_000 + i * real
      if i > 1 { worst = max(worst, abs(clock.at(clock.after(time - 1000)) - time)) }
      clock.latched(time)
    }
    #expect(worst < 1000)
  }

  @Test func aModeChangeKeepsTheNextVblank() {
    var clock = VblankClock(origin: 0)
    clock.latched(100)
    let now = clock.at(1_000_000) - 1
    let n = clock.after(now), next = clock.at(n)
    clock.mode(refresh: 75_000, now: now)
    #expect(clock.period == 13_333_333)
    #expect(clock.after(now) == n)
    #expect(clock.at(n) == next)
    #expect(!clock.locked)
    clock.mode(refresh: 0, now: now)
    #expect(clock.period == VblankClock.nominal)
  }
}
