// SPDX-License-Identifier: BSD-3-Clause

// Log lines with a severity (D209), at the floor: a process's level, and a
// line written as one debuglog record whose severity the console shows (`W>`
// and `E>` for WARNING and above). The level is LOG's, which the launcher
// sets from the kernel command line's `croi.log=` by the program's name; it
// is read once, at start, and INFO without one. A line below it takes no
// ring slot, and neither does a `print` (INFO) when the level is above INFO
// (Stdout.flushLocked).
//
// The floor has no String (it is compiled with -no-allocations): a line is
// bytes here, and Sys's `Log` (system/sys/api/Log.swift) makes them from an
// autoclosure. The functions are C's, so tier 1's programs, built with the
// full Swift, reach them too.
//
// A process that has a stdout ring (D46) has no severity per line: a ring
// carries bytes, so its Log lines are written there as `print`'s.

import CroiSyscall

enum LogLevel {
  /// The lowest severity this process writes; lower ones take no record.
  nonisolated(unsafe) static var level = UInt8(CROI_LOG_INFO)

  static func enabled(_ severity: UInt8) -> Bool { severity >= level }

  /// The level a name spells: trace, debug, info, warning or error; nil
  /// for any other. `name` is `count` bytes.
  static func parse(_ name: UnsafePointer<UInt8>, _ count: Int) -> UInt8? {
    func same(_ word: StaticString) -> Bool {
      guard word.utf8CodeUnitCount == count else { return false }
      for i in 0..<count where unsafe name[i] != word.utf8Start[i] { return false }
      return true
    }
    if same("trace") { return UInt8(CROI_LOG_TRACE) }
    if same("debug") { return UInt8(CROI_LOG_DEBUG) }
    if same("info") { return UInt8(CROI_LOG_INFO) }
    if same("warning") { return UInt8(CROI_LOG_WARNING) }
    if same("error") { return UInt8(CROI_LOG_ERROR) }
    return nil
  }

  /// The level a process starts at when `LOG` asks for `level`: a release
  /// build has no records below INFO (D209).
  static func clamped(_ level: UInt8) -> UInt8 {
    #if CROI_DEBUG
    return level
    #else
    return max(level, UInt8(CROI_LOG_INFO))
    #endif
  }

  /// Whether a NUL-terminated entry starts with `prefix`.
  static func entry(_ bytes: UnsafePointer<UInt8>, starts prefix: StaticString) -> Bool {
    for i in 0..<prefix.utf8CodeUnitCount where unsafe bytes[i] != prefix.utf8Start[i] { return false }
    return true
  }

  /// Sets the level from `LOG=` in the environment, if it names one, and
  /// pacing from `log.pace=on`.
  static func read(environment envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
    var i = 0
    var named = false
    while let entry = unsafe envp[i] {
      i += 1
      let bytes = unsafe UnsafeRawPointer(entry).assumingMemoryBound(to: UInt8.self)
      #if CROI_DEBUG
      if unsafe Self.entry(bytes, starts: "log.pace=on") { LogPace.enabled = true }
      #endif
      guard unsafe !named, Self.entry(bytes, starts: "LOG=") else { continue }
      named = true  // the first LOG counts
      var count = 0
      while unsafe bytes[4 + count] != 0 { count += 1 }
      if let value = unsafe parse(bytes + 4, count) { level = clamped(value) }
    }
  }
}

/// Pacing (D209): a paced process that is about to write a debuglog record
/// looks, every `interval` records, at how far the console is behind, and
/// waits while it owes `backlog` or more, so that a burst isn't overwritten
/// before it is printed. The wait ends if the console prints nothing for
/// `patience` (it has stopped, at power off): the writer goes on, and does
/// not wait again until the console moves. The kernel never waits (D38).
/// Its state is Stdout's lock's.
enum LogPace {
  nonisolated(unsafe) static var enabled = false
  nonisolated(unsafe) static var count: UInt32 = 0
  /// Where the console stood when a wait was given up.
  nonisolated(unsafe) static var stalled = UInt64.max
  static let interval: UInt32 = 32
  static var backlog: UInt64 { 384 }
  static var step: Int64 { 1_000_000 }
  static var patience: Int64 { 1_000_000_000 }

  static func beforeWrite(_ log: UInt32) {
    guard enabled else { return }
    let due = count % interval == 0
    count &+= 1
    if due { wait(log) }
  }

  static func progress(_ log: UInt32) -> croi_info_debuglog_t? {
    var p = croi_info_debuglog_t()
    let got = unsafe withUnsafeMutablePointer(to: &p) { at in
      unsafe croi_syscall(CROI_SYS_OBJECT_GET_INFO, UInt64(log), UInt64(CROI_INFO_DEBUGLOG),
                          UInt64(UInt(bitPattern: at)), UInt64(MemoryLayout<croi_info_debuglog_t>.size), 0)
    }
    return got < 0 ? nil : p
  }

  static func wait(_ log: UInt32) {
    guard var p = progress(log), p.written &- p.printed >= backlog, p.printed != stalled else { return }
    var last = p.printed
    var since = Runtime.monotonic()
    guard since != 0 else { return }  // no clock to bound a wait by
    var word: UInt32 = 0  // nothing wakes it: a sleep
    while p.written &- p.printed >= backlog {
      let now = Runtime.monotonic()
      if p.printed != last {
        last = p.printed
        since = now
      } else if now - since >= patience {
        stalled = last
        return
      }
      _ = unsafe withUnsafeMutablePointer(to: &word) { at in
        unsafe croi_syscall(CROI_SYS_FUTEX_WAIT, UInt64(UInt(bitPattern: at)), 0, 0, UInt64(bitPattern: now + step), 0)
      }
      guard let next = progress(log) else { return }
      p = next
    }
  }
}

/// Makes this process pace itself, as `log.pace=on` does at start: the
/// launcher's, which no launcher starts.
@c public func td_log_pace() {
  #if CROI_DEBUG
  LogPace.enabled = true
  #endif
}

/// The process's level, as a severity (log.h's CROI_LOG_*).
@c public func td_log_level() -> UInt8 { LogLevel.level }

@c public func td_log_set_level(_ severity: UInt8) { LogLevel.level = severity }

/// Whether a line of `severity` is written.
@c public func td_log_enabled(_ severity: UInt8) -> Bool { LogLevel.enabled(severity) }

/// A line of `n` bytes at `severity`, if it is enabled.
@c public func td_log_write(_ severity: UInt8, _ text: UnsafeRawPointer, _ n: Int) {
  guard LogLevel.enabled(severity) else { return }
  unsafe Stdout.writeLine(severity, text.assumingMemoryBound(to: UInt8.self), n)
}
