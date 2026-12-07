// SPDX-License-Identifier: BSD-3-Clause

// How far behind the reader of a window's events (or of `shortcuts`' presses) is (D213). A channel holds what its
// reader hasn't taken, and a writer is killed past 3500 messages of it, which no writer can ask about. So the reader
// says what it has read (`heard`), every `report` events, and the writer stops at `limit` unreported ones, keeping the
// latest of what is a state and sending it when the reader says more.

/// The writer's side.
public struct EventFlow: Equatable, Sendable {
  /// The unreported events at which the writer stops.
  public static let limit: UInt32 = 256
  /// The events a reader reads before it says so; under `limit`, so one that reads is never left stopped.
  public static let report: UInt32 = 64

  public private(set) var unheard: UInt32 = 0
  public var behind: Bool { unheard >= Self.limit }

  public init() {}

  /// An event is about to be written (counted before the write: the report of it must not come first).
  public mutating func sent() { unheard &+= 1 }

  /// The reader's `heard`: no more than was sent.
  public mutating func heard(_ events: UInt32) { unheard -= min(events, unheard) }
}

/// The reader's side.
public struct EventReader: Sendable {
  var unreported: UInt32 = 0

  public init() {}

  /// An event was read: the number to report with `heard`, when one is due.
  public mutating func read() -> UInt32? {
    unreported += 1
    guard unreported >= EventFlow.report else { return nil }
    defer { unreported = 0 }
    return unreported
  }
}
