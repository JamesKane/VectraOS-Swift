// SPDX-License-Identifier: BSD-3-Clause

// Log: a line with a severity (D209). `print` is INFO; `Log.error`, `.warning`,
// `.info`, `.debug` and `.trace` take the line as an autoclosure, so a line
// below the process's level is never built, and write it as one debuglog
// record whose severity the console shows (`W>` and `E>` for WARNING and
// above). The level is the process's `LOG`, which the launcher sets from the
// kernel command line's `croi.log=` by the program's name (the floor,
// system/sys/floor/Log.swift); INFO without one. Hosted, a line goes to
// standard output.

public enum Log {
  /// A severity, as log.h numbers it.
  public enum Severity {
    public static let trace: UInt8 = 0x10
    public static let debug: UInt8 = 0x20
    public static let info: UInt8 = 0x30
    public static let warning: UInt8 = 0x40
    public static let error: UInt8 = 0x50
  }

  /// The lowest severity this process writes; lower ones take no record.
  public static var level: UInt8 {
    get { Kernel.logLevel() }
    set { Kernel.setLogLevel(newValue) }
  }

  /// Paces this process's records to the console from now on (the floor's):
  /// for the launcher, which gives its programs `log.pace=on`.
  public static func pace() { Kernel.logPace() }

  /// Whether a line of `severity` is written.
  public static func enabled(_ severity: UInt8) -> Bool { severity >= level }

  public static func error(_ text: @autoclosure () -> String) { write(Severity.error, text) }
  public static func warning(_ text: @autoclosure () -> String) { write(Severity.warning, text) }
  public static func info(_ text: @autoclosure () -> String) { write(Severity.info, text) }
  /// Nothing in a release build (no CROI_DEBUG, D209): the line is never built.
  public static func debug(_ text: @autoclosure () -> String) {
    #if CROI_DEBUG
    write(Severity.debug, text)
    #endif
  }
  public static func trace(_ text: @autoclosure () -> String) {
    #if CROI_DEBUG
    write(Severity.trace, text)
    #endif
  }

  static func write(_ severity: UInt8, _ text: () -> String) {
    guard enabled(severity) else { return }
    Kernel.logWrite(severity, text())
  }
}
