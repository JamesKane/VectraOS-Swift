// SPDX-License-Identifier: BSD-3-Clause

// The frame-rate meter Radharc draws over a window that asks for one (radharc(4)'s
// `ctl`, D211): in the corner of its content, the frames a second the window
// presents (`drawn`: what the program makes, which a mailbox window may make
// thousands of a second) and the frames a second that reach the display
// (`shown`: at most the display's refresh). It is the compositor's drawing, not
// the program's, so a capture of the desktop holds it beside what the program
// draws. Here, the text; Scene draws it, State counts.

public enum Meter {
  /// A count over `nanoseconds` as a rate a second, rounded.
  public static func rate(_ count: Int, over nanoseconds: Int64) -> Int {
    guard nanoseconds > 0 else { return 0 }
    return Int((Int64(max(count, 0)) * 1_000_000_000 + nanoseconds / 2) / nanoseconds)
  }

  /// The two lines; a dash for a rate not measured yet.
  public static func lines(drawn: Int?, shown: Int?) -> [String] {
    var a = "- fps drawn", b = "- fps shown"
    if let drawn { a = "\(drawn) fps drawn" }
    if let shown { b = "\(shown) fps shown" }
    return [a, b]
  }
}
