// SPDX-License-Identifier: BSD-3-Clause

// The kernel command line's `croi.log=` (D209): `croi.log=info,vpu=debug,kernel=trace`,
// a default level and a level for each component named. The launcher gives
// each program it starts the level the list names for it in `LOG`, which the
// floor reads at start; a level changes at a (re)start.
//
// Bytes throughout: Embedded Swift's String == and Character need the
// Unicode tables, which not every target has.

public enum LogSpec {
  /// The level names, lowest first: severity 0x10, 0x20, ... as log.h numbers them.
  public static let levels = ["trace", "debug", "info", "warning", "error"]

  /// A level's severity as log.h numbers it (TRACE 0x10 to ERROR 0x50).
  public static func severity(of level: String) -> UInt8? {
    for (i, name) in levels.enumerated() where same(Array(name.utf8), Array(level.utf8)) { return UInt8(0x10 + 0x10 * i) }
    return nil
  }

  /// The command line's word, before its value.
  public static let word = "croi.log="

  /// The values of the `croi.log=` words among `strings`, in order: the
  /// launcher's boot options, or the environment a launcher handed on to a
  /// program with a launcher of its own.
  public static func specs(in strings: [String]) -> [String] {
    let key = Array(word.utf8)
    return strings.compactMap {
      $0.utf8.starts(with: key) ? String(decoding: Array($0.utf8.dropFirst(key.count)), as: UTF8.self) : nil
    }
  }

  /// The level `specs` (the values of the command line's `croi.log=` words,
  /// in order) give the service called `name`, running `program`: the last
  /// item naming the service, else the last naming its program (a driver's
  /// service is named for its device too), else the last bare level, else
  /// nil (the floor's default, INFO, applies). An item that is neither a
  /// level nor `component=level` with a level is ignored.
  public static func level(in specs: [String], for name: String, program: String = "") -> String? {
    let service = Array(name.utf8), runs = Array(program.utf8)
    var named: String?
    var byProgram: String?
    var fallback: String?
    for spec in specs {
      let bytes = Array(spec.utf8)
      var start = 0
      while start <= bytes.count {
        var end = start
        while end < bytes.count && bytes[end] != UInt8(ascii: ",") { end += 1 }
        let item = Array(bytes[start..<end])
        if let equals = item.firstIndex(of: UInt8(ascii: "=")) {
          if let level = known(Array(item[(equals + 1)...])) {
            let component = Array(item[..<equals])
            if same(component, service) { named = level }
            if !runs.isEmpty && same(component, runs) { byProgram = level }
          }
        } else if let level = known(item) {
          fallback = level
        }
        start = end + 1
      }
    }
    return named ?? byProgram ?? fallback
  }

  /// The level name `bytes` spell, or nil.
  static func known(_ bytes: [UInt8]) -> String? {
    for name in levels where same(Array(name.utf8), bytes) { return name }
    return nil
  }

  static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.elementsEqual(b) }
}
