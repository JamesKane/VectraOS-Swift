// SPDX-License-Identifier: BSD-3-Clause

// Deskbar's gauges (D114), Processor, GPU and Memory. Processor is read from a file
// answered when its value changes: proc(4)'s `/proc/cpu` (`busy N`, the online
// CPUs' time not idle). GPU is a share Deskbar works out once a second from
// the GPU driver's `load` file (`busy N` and `at N`, nanoseconds: the time
// jobs have been in flight, and when it was read), as `busy P` percent. A
// bar's full: all the CPUs, the GPU in use all the second, all the memory in
// use (proc(4)'s `/proc/memory`: `total N`, `free N`, bytes). The audio comes
// with its source.

/// A gauge: its name, how full its bar is (0 to 1), what it reads.
public struct Gauge: Equatable, Sendable {
  public var name: String
  public var fraction: Float
  public var reading: String
  public init(name: String, fraction: Float, reading: String) {
    self.name = name
    self.fraction = fraction
    self.reading = reading
  }
}

public enum Gauges {
  /// A number at a line's word `after` (as "busy 40").
  static func value(_ text: String, _ words: [String]) -> Int64? {
    for line in text.split(separator: "\n") {
      let w = line.split(separator: " ").map(String.init)
      guard w.count > words.count, Array(w.prefix(words.count)) == words else { continue }
      return Int64(w[words.count])
    }
    return nil
  }

  static func percent(_ f: Float) -> String { "\(Int((min(max(f, 0), 1) * 100).rounded()))%" }

  /// /proc/cpu's `busy N`; none read yet, or not served: a dash.
  public static func cpu(_ text: String) -> Gauge {
    guard let p = value(text, ["busy"]) else { return Gauge(name: "Processor", fraction: 0, reading: "—") }
    let f = Float(min(max(p, 0), 100)) / 100
    return Gauge(name: "Processor", fraction: f, reading: percent(f))
  }

  /// /proc/memory's `total N` and `free N` bytes: the share not free; none read yet, or not served: a dash.
  public static func memory(_ text: String) -> Gauge {
    guard let total = value(text, ["total"]), let free = value(text, ["free"]), total > 0 else {
      return Gauge(name: "Memory", fraction: 0, reading: "—")
    }
    let f = Float(min(max(total - free, 0), total)) / Float(total)
    return Gauge(name: "Memory", fraction: f, reading: percent(f))
  }

  /// The GPU's `load` file's two numbers (`busy N`, `at N`), if both are there.
  public static func load(_ text: String) -> (busy: Int64, at: Int64)? {
    guard let b = value(text, ["busy"]), let a = value(text, ["at"]) else { return nil }
    return (b, a)
  }

  /// The share of the time between two readings that jobs were in flight, in percent, rounded; none if the clock didn't
  /// move or went back, as after the driver restarted.
  public static func share(from a: (busy: Int64, at: Int64), to b: (busy: Int64, at: Int64)) -> Int? {
    let span = b.at - a.at, busy = b.busy - a.busy
    guard span > 0, busy >= 0 else { return nil }
    return Int(min(100, (busy * 100 + span / 2) / span))
  }

  /// The GPU's share, `busy P` percent (Deskbar's reading of two of `load`); none read yet, or no GPU driver: a dash.
  public static func gpu(_ text: String) -> Gauge {
    guard let p = value(text, ["busy"]) else { return Gauge(name: "GPU", fraction: 0, reading: "—") }
    let f = Float(min(max(p, 0), 100)) / 100
    return Gauge(name: "GPU", fraction: f, reading: percent(f))
  }
}
