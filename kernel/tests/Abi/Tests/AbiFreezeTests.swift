// SPDX-License-Identifier: BSD-3-Clause

// Every constant, structure size and field of the headers user space sees,
// against kernel/tests/Abi/facts-<arch>.txt. A line there that no longer
// holds is a program built before now that no longer works.
//
// clang says what the headers declare and computes each value, for each
// arch (they differ: feature bits, register states), so a new declaration needs no table here: run with
// CROI_ABI_ADD=1 to append its lines. That never changes or removes one;
// a meant ABI change edits the file by hand.

import Foundation
import Testing

private let root = URL(filePath: #filePath).deletingLastPathComponent()
  .appending(path: "../../../..").standardizedFileURL
private let targets = [("arm64", "aarch64-unknown-none-elf"), ("amd64", "x86_64-unknown-none-elf"),
                       ("rv64", "riscv64-unknown-none-elf")]

private struct Failed: Error { let what: String }

/// What clang prints for `source`, compiled for `target`.
private func clang(_ target: String, _ source: String, _ arguments: [String]) throws -> Data {
  let directory = FileManager.default.temporaryDirectory.appending(path: "croi-abi-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let input = directory.appending(path: "probe.c"), output = directory.appending(path: "out")
  try source.write(to: input, atomically: true, encoding: .utf8)
  _ = FileManager.default.createFile(atPath: output.path, contents: nil)
  let process = Process()
  process.executableURL = URL(filePath: "/usr/bin/env")
  process.arguments = ["clang", "-target", target, "-ffreestanding", "-std=c23",
                       "-I", root.appending(path: "user/include").path,
                       "-I", root.appending(path: "kernel/include").path,
                       "-I", root.appending(path: "lib/ring").path] + arguments + [input.path]
  process.standardOutput = try FileHandle(forWritingTo: output)
  try process.run()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw Failed(what: "clang failed for \(target)") }
  return try Data(contentsOf: output)
}

/// The headers: syscall.h, the ring's and everything in the CroiAbi module.
private func includes() throws -> String {
  let map = try String(contentsOf: root.appending(path: "kernel/include/module.modulemap"), encoding: .utf8)
  guard let module = map.split(separator: "module CroiAbi {").last?.split(separator: "}").first else {
    throw Failed(what: "no CroiAbi module")
  }
  let headers = module.split(separator: "\n").compactMap { line -> String? in
    let words = line.split(separator: " ")
    return words.first == "header" ? words[1].trimmingCharacters(in: ["\""]) : nil
  }
  return (["croi/syscall.h", "ring.h"] + headers).map { "#include \"\($0)\"\n" }.joined()
}

private typealias Node = [String: Any]

private func children(_ node: Node) -> [Node] { node["inner"] as? [Node] ?? [] }

/// The id of the record a typedef declares, wherever the dump puts it.
private func ownedRecord(_ node: Node) -> String? {
  if let tag = node["ownedTagDecl"] as? Node { return tag["id"] as? String }
  return children(node).lazy.compactMap(ownedRecord).first
}

/// (name, expression) for every fact the headers declare. The expressions
/// are C, with the value still to be computed.
private func declared(_ target: String, _ source: String) throws -> [(String, String)] {
  let dump = try clang(target, source, ["-fsyntax-only", "-Xclang", "-ast-dump=json"])
  guard let tree = try JSONSerialization.jsonObject(with: dump) as? Node else { throw Failed(what: "no AST") }
  var facts: [(String, String)] = []
  var records: [String: Node] = [:]

  func fields(_ record: Node, of type: String, name: String, prefix: String) {
    var nested: Node = [:]
    for child in children(record) {
      if child["kind"] as? String == "RecordDecl" { nested = child }
      guard child["kind"] as? String == "FieldDecl" else { continue }
      let kind = (child["type"] as? Node)?["qualType"] as? String ?? ""
      let unnamed = kind.contains("(unnamed") || kind.contains("(anonymous")
      guard let field = child["name"] as? String else {
        fields(nested, of: type, name: name, prefix: prefix)  // an anonymous member's fields are ours
        continue
      }
      let path = prefix + field
      facts.append(("offsetof \(name).\(path)", "__builtin_offsetof(\(type), \(path))"))
      let size = kind.hasSuffix("[]") ? "0" : "sizeof(((\(type) *)0)->\(path))"
      facts.append(("fieldsize \(name).\(path)", size))
      if unnamed && !kind.contains("[") { fields(nested, of: type, name: name, prefix: path + ".") }
    }
  }

  func record(_ node: Node, type: String, name: String) {
    facts.append(("sizeof \(name)", "sizeof(\(type))"))
    facts.append(("alignof \(name)", "_Alignof(\(type))"))
    fields(node, of: type, name: name, prefix: "")
  }

  for node in children(tree) {
    switch node["kind"] as? String {
    case "EnumDecl":
      for constant in children(node) where constant["kind"] as? String == "EnumConstantDecl" {
        if let name = constant["name"] as? String, name.hasPrefix("CROI_") {
          facts.append(("const \(name)", name))
        }
      }
    case "RecordDecl":
      if let id = node["id"] as? String { records[id] = node }
      if let name = node["name"] as? String, name.hasPrefix("croi_"), node["completeDefinition"] as? Bool == true {
        record(node, type: "\(node["tagUsed"] as? String ?? "struct") \(name)", name: name)
      }
    case "TypedefDecl":
      if let name = node["name"] as? String, name.hasPrefix("croi_"), name != "croi_ring_t",  // a process's own cursor
         let id = ownedRecord(node),
         let owned = records[id], owned["name"] == nil {
        record(owned, type: name, name: name)
      }
    default:
      break
    }
  }
  return facts
}

/// "kind name value" lines for `target`, sorted.
private func current(_ target: String) throws -> [String] {
  let source = try includes()
  let facts = try declared(target, source)
  let probe = source + facts.enumerated()
    .map { "const unsigned long long fact_\($0.offset) = (unsigned long long)(\($0.element.1));\n" }.joined()
  let ir = String(decoding: try clang(target, probe, ["-S", "-emit-llvm", "-o", "-"]), as: UTF8.self)
  var values: [Int: String] = [:]
  let pattern = /@fact_([0-9]+) = .*constant i64 (-?[0-9]+)/
  for line in ir.split(separator: "\n") {
    if let match = line.firstMatch(of: pattern), let index = Int(match.1) { values[index] = String(match.2) }
  }
  guard values.count == facts.count else { throw Failed(what: "\(values.count) values for \(facts.count) facts") }
  return facts.enumerated().map { "\($0.element.0) \(values[$0.offset]!)" }.sorted()
}

private func name(_ line: String) -> String { line.split(separator: " ").dropLast().joined(separator: " ") }

@Test(arguments: ["arm64", "amd64", "rv64"])
func theAbiOnlyGrows(_ arch: String) throws {
  let now = try current(targets.first { $0.0 == arch }!.1)
  let manifest = root.appending(path: "kernel/tests/Abi/facts-\(arch).txt")
  let text = (try? String(contentsOf: manifest, encoding: .utf8)) ?? ""
  let frozen = text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
  let values = Dictionary(now.map { (name($0), $0) }, uniquingKeysWith: { first, _ in first })
  for line in frozen where values[name(line)] != line {
    Issue.record("the ABI changed: was '\(line)', now '\(values[name(line)] ?? "gone")'")
  }
  let known = Set(frozen.map(name))
  let new = now.filter { !known.contains(name($0)) }
  guard !new.isEmpty else { return }
  if ProcessInfo.processInfo.environment["CROI_ABI_ADD"] == "1" {
    let header = "# The ABI user space is built against (AbiFreezeTests.swift): <kind> <name> <value>.\n"
    try (header + (frozen + new).sorted().joined(separator: "\n") + "\n")
      .write(to: manifest, atomically: true, encoding: .utf8)
  } else {
    Issue.record("not in facts-\(arch).txt (add with CROI_ABI_ADD=1): \(new.prefix(10)) (\(new.count) in all)")
  }
}
