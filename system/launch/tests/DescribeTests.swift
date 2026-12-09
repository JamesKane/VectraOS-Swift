// SPDX-License-Identifier: BSD-3-Clause

// `describe` and `group` (D218), hosted: what a manifest says of itself, the launcher's `about` that serves it, and that every
// manifest the system ships says it.

import Foundation
import IPC
import Launch
import Node
import Testing

@Test func aManifestsDescribeIsOneSentenceAndItsGroupOneOfTwo() throws {
  let m = try Manifest(file: "m", text: "service shown\nprogram tree\ndescribe Keeps the window's pixels: all of them.\ngroup desktop\n")
  #expect(m.describe == "Keeps the window's pixels: all of them." && m.group == "desktop")
  let plain = try Manifest(file: "m", text: "service plain\nprogram tree\n")
  #expect(plain.describe.isEmpty && plain.group.isEmpty)
  let cases: [(String, String)] = [
    ("describe A.\ndescribe B.\n", "a second 'describe'"), ("describe\n", "'describe' needs a sentence"),
    ("group other\n", "bad group 'other'"), ("group desktop\ngroup system\n", "a second 'group'"),
  ]
  for (text, why) in cases {
    #expect(launchError([("m", "service s\nprogram tree\n" + text)]).contains(why), "\(text)")
  }
}

@Test func anAppOnTheVolumeMayDescribeItselfButNotPickItsGroup() throws {
  let ok = try Manifest(file: "apps/notes/manifest", text: "service notes\nprogram notes\napp Notes\ndescribe Takes notes.\n")
  #expect(ok.volumeProblem(app: "notes") == nil)
  let g = try Manifest(file: "apps/notes/manifest", text: "service notes\nprogram notes\napp Notes\ngroup desktop\n")
  #expect("\(g.volumeProblem(app: "notes") as Any)".contains("'group' isn't allowed in an app on the volume"))
}

@Test func theLaunchersAboutNamesEachServicesJobGroupSentenceAndUses() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    (path: "a", text: "service base\nprogram tree\nexport\ndescribe The base.\ngroup desktop\n"),
    (path: "b", text: "service user\nprogram tree\nexport\nuse base\nmount /x base\ndescribe Uses the base.\n"),
    (path: "c", text: "service tool\nprogram tree\nexport\napp Tool\n"),
  ])
  let lines = l.about.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
  func line(_ s: String) -> [String]? { lines.first { $0.count == 5 && $0[2] == s } }
  #expect(lines.count == 3 && lines.allSatisfy { $0.count == 5 && UInt64($0[0]) != nil })
  #expect(line("base")?[1] == "desktop" && line("base")?[3] == "The base.")
  #expect(line("user")?[1] == "system" && line("user")?[4] == "base")
  #expect(line("tool")?[1] == "apps" && line("tool")?[3] == "")
  #expect(Set(lines.map { $0[0] }).count == 3)
}

/// The directories whose manifests are fixtures, not the system's.
let fixtureDirectories = ["/tests/", "/test/", "/.build/", "/build/", "/.cache/", "/.git/", "/.swiftpm/"]

@Test func everyManifestTheSystemShipsSaysWhatItIs() throws {
  var root = URL(filePath: #filePath)
  for _ in 0..<4 { root.deleteLastPathComponent() }
  var missing: [String] = []
  var checked = 0
  guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { Issue.record("no tree"); return }
  for case let url as URL in walk {
    let path = url.path
    if fixtureDirectories.contains(where: { path.contains($0) }) { walk.skipDescendants(); continue }
    guard path.hasSuffix(".manifest") || path.hasSuffix(".manifest.in"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else { continue }
    // A record is a `service` or `driver` line and what follows it up to the next; a test or benchmark app is exempt.
    var records: [(name: String, body: [Substring])] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
      if words.count == 2, words[0] == "service" || words[0] == "driver" {
        records.append((String(words[1]), []))
      } else if !records.isEmpty {
        records[records.count - 1].body.append(line)
      }
    }
    for r in records {
      let says = { (d: String) in r.body.contains { $0.hasPrefix(d + " ") || $0 == Substring(d) } }
      if says("test") { continue }
      checked += 1
      if !says("describe") { missing.append(String(path.dropFirst(root.path.count + 1)) + ": " + r.name) }
    }
  }
  #expect(checked > 60, "found \(checked) records")
  #expect(missing.isEmpty, "no 'describe': \(missing.joined(separator: ", "))")
}
