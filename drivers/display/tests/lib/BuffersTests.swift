// SPDX-License-Identifier: BSD-3-Clause

// A client's two images of an output: what each frame draws (D146).

import DisplayDevice
import Testing

@Test func eachFrameDrawsItsDamageAndWhatTheOtherImageGotAlone() {
  var b = Buffers(width: 100, height: 50)
  let whole = DisplayRect(x: 0, y: 0, width: 100, height: 50)
  // The first frame fills the image it shows.
  #expect(b.back == 0)
  #expect(b.draw(DisplayRect(x: 10, y: 10, width: 5, height: 5)) == whole)
  b.shown()
  #expect(b.front == 0 && b.back == 1)
  // The second fills the other, which lacks everything still.
  #expect(b.draw(DisplayRect(x: 20, y: 0, width: 5, height: 5)) == whole)
  b.shown()
  // The third: its damage and the second's, which image 0 lacks.
  #expect(b.draw(DisplayRect(x: 0, y: 40, width: 5, height: 20)) == DisplayRect(x: 0, y: 0, width: 25, height: 50))
  b.shown()
  // The fourth: its damage and the third's (clipped), which image 1 lacks.
  #expect(b.draw(DisplayRect(x: 90, y: 0, width: 10, height: 1)) == DisplayRect(x: 0, y: 0, width: 100, height: 50))
}

@Test func aReplacedImageLacksEverythingTheOtherDoesNot() {
  // A frame handed over (D210) leaves its image's place to a new one: blank, so the next frame that draws it draws it
  // whole, while the image shown is as it was.
  var b = Buffers(width: 100, height: 50)
  _ = b.draw(DisplayRect(x: 0, y: 0, width: 100, height: 50))
  b.shown()
  _ = b.draw(DisplayRect(x: 10, y: 10, width: 5, height: 5))
  b.shown()
  let shown = b.front!
  b.replaced(shown)
  #expect(b.stale[shown] == DisplayRect(x: 0, y: 0, width: 100, height: 50))
  #expect(b.back == (shown == 0 ? 1 : 0) && b.stale[b.back] == DisplayRect(x: 10, y: 10, width: 5, height: 5))
  // The next frame draws into the other image, then the replaced one is drawn whole.
  _ = b.draw(DisplayRect(x: 0, y: 0, width: 1, height: 1))
  b.shown()
  #expect(b.draw(DisplayRect(x: 0, y: 0, width: 1, height: 1)) == DisplayRect(x: 0, y: 0, width: 100, height: 50))
}
