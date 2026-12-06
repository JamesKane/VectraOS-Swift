// SPDX-License-Identifier: BSD-3-Clause

// A `budget` line is one a boot's judges read (test(6)), so a program
// prints it: through `note` it is DEBUG, and `vx bench` and the boot
// tests' consoles lose it without a failure. This reads the tree's test
// programs for one.

import Foundation
import Testing

private func isNotedBudget(_ line: Substring) -> Bool {
  line.contains("note(\"") && line.contains("budget name=")
}

@Test func theJudgeKnowsANotedBudgetLine() {
  #expect(isNotedBudget(#"    note("x-test: budget name=a.b value=\(n) unit=ns")"#))
  #expect(!isNotedBudget(#"    print("x-test: budget name=a.b value=\(n) unit=ns")"#))
}

@Test func noTestProgramNotesABudgetLine() throws {
  var root = URL(fileURLWithPath: #filePath)
  for _ in 0..<5 { root.deleteLastPathComponent() }  // user/test/report/tests/<this>
  var read = 0
  var noted: [String] = []
  for top in ["drivers", "graphics", "services", "shell", "system", "ui", "user"] {
    let files = try #require(FileManager.default.enumerator(atPath: root.appendingPathComponent(top).path))
    while let path = files.nextObject() as? String {
      guard path.hasSuffix(".swift"), !path.hasSuffix("BudgetLinesTests.swift") else { continue }
      let text = try String(contentsOf: root.appendingPathComponent(top).appendingPathComponent(path), encoding: .utf8)
      read += 1
      for line in text.split(whereSeparator: \.isNewline) where isNotedBudget(line) {
        noted.append("\(top)/\(path): \(line)")
      }
    }
  }
  #expect(read > 100)
  #expect(noted.isEmpty, "\(noted.joined(separator: "\n"))")
}
