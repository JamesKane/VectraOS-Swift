// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's test verbs (D209): `ctl`, which npu-test writes. A debug build links this file and Probes.swift; a
// release build release/Verbs.swift, which has no `ctl`.

import DriverHost
import Node
import Sys

enum DebugVerbs {
  /// `ctl`: `noop` runs the jobs again, `probe` the segment MMU probes; either's lines are appended to the status
  /// under `ctl run <n>`.
  static func install(_ tree: NodeTree, engine running: Engine?, status shown: Locked<String>) {
    let runs = Locked<Int>(0)
    tree.text("ctl", read: { "" }, write: { (line: String) throws(NodeError) in
      guard let running else { throw .invalid }
      let n = runs.withLock { v -> Int in
        v += 1
        return v
      }
      var add = "ctl run \(n):\n"
      if line.utf8.starts(with: "probe".utf8) {
        for l in running.probe() { add += "  " + l + "\n" }
      } else if line.utf8.starts(with: "noop".utf8) {
        for l in running.run().lines { add += "  " + l + "\n" }
      } else {
        throw .invalid
      }
      shown.withLock { $0 += add }
    })
  }
}
