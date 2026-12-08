// SPDX-License-Identifier: BSD-3-Clause

// A terminal window is sized in cells (the HIG audit's RC2): a new one is
// 80 by 24 cells and what they need around them, in whole pixels.

import TerminalWindows
import Testing

@Test func aNewWindowIsEightyByTwentyFourCells() {
  let screen = WctlRect(minX: 0, minY: 0, maxX: 1280, maxY: 800)
  let size = Wctl.size(columns: 80, rows: 24)
  // 80 x 7.8 and the padding and bar's room; 24 x 17.55 and the padding.
  #expect(size.width == 649 && size.height == 430)
  let r = Wctl.newRect(screen: screen, cascade: 0)
  #expect(r.width == size.width && r.height == size.height)
  // On a small screen, what fits.
  let small = WctlRect(minX: 0, minY: 0, maxX: 400, maxY: 300)
  let s = Wctl.newRect(screen: small, cascade: 0)
  #expect(s.width == 392 && s.height == 292)
}

@Test func moreCellsMakeAWiderWindow() {
  #expect(Wctl.size(columns: 100, rows: 24).width > Wctl.size(columns: 80, rows: 24).width)
  #expect(Wctl.size(columns: 80, rows: 40).height > Wctl.size(columns: 80, rows: 24).height)
}
