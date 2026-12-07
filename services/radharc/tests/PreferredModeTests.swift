// SPDX-License-Identifier: BSD-3-Clause

import Radharc
import Testing

private let modes: [(width: UInt32, height: UInt32)] = [(1680, 1050), (1280, 1024), (800, 600)]

@Test func aNewMonitorGetsItsPreferredMode() {
  #expect(wantsPreferredMode(width: 1920, height: 1080, modes: modes, newMonitor: true))
  #expect(wantsPreferredMode(width: 800, height: 600, modes: modes, newMonitor: true))
  #expect(!wantsPreferredMode(width: 1680, height: 1050, modes: modes, newMonitor: true))
}

@Test func aModeSetByHandStays() {
  #expect(!wantsPreferredMode(width: 800, height: 600, modes: modes, newMonitor: false))
}

@Test func aSizeTheMonitorHasNotIsReplaced() {
  #expect(wantsPreferredMode(width: 1920, height: 1080, modes: modes, newMonitor: false))
}

@Test func withNoModesNothingChanges() {
  #expect(!wantsPreferredMode(width: 1920, height: 1080, modes: [], newMonitor: true))
}
