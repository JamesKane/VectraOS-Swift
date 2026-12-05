// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi in a release build (D209): no test verbs. debug/Verbs.swift is the debug build's form.

import DriverHost
import Node
import Sys

enum DebugVerbs {
  static func install(_ tree: NodeTree, engine running: Engine?, status shown: Locked<String>) {}
}
