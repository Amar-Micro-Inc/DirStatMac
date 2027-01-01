// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
// Exchange format version 1: docs/Scanner-Tests.md §1.
import Darwin
import ScanCore

private let digits = Array("0123456789abcdef".utf8)

private func hex(_ bytes: [UInt8]) -> String {
    "\"" + String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self) + "\""
}
private func number(_ value: (some BinaryInteger)?) -> String { value.map { "\"\($0)\"" } ?? "null" }
private func bool(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "null" }
/// For identifiers and codes. Escapes everything JSON requires.
private func text(_ value: String) -> String {
    "\"" + value.unicodeScalars.map { $0 == "\"" || $0 == "\\" ? "\\\($0)" : $0.value < 32 ? "\\u00" + String($0.value + 256, radix: 16).suffix(2) : String($0) }.joined() + "\""
}
private func identity(_ id: Identity?) -> String {
    id.map { "[\"\($0.volume & 0xFFFF_FFFF)\",\"\($0.volume >> 32)\",\"\($0.fileID)\"]" } ?? "null"
}

func export(_ tree: Tree, to path: String, caseID: String, step: String, workers: Int) {
    // Exclusive creation: an export never replaces an existing file.
    guard let file = fopen(path, "wx") else { stop("Could not create \(path): \(String(cString: strerror(errno)))") }
    func line(_ fields: KeyValuePairs<String, String>) {
        fputs("{" + fields.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}\n", file)
    }
    line(["record": "\"header\"", "version": "1", "caseID": text(caseID), "step": text(step),
          "rootID": identity(tree.isEmpty ? nil : tree.identity(0)), "generation": "1", "workers": "\(workers)", "mode": "\"bulk\""])

    for node in tree.nodes {
        let kind = tree.kind(node), isFile = kind == .file, isDirectory = kind == .directory
        let complete = tree.isComplete(node), id = tree.identity(node)
        let type = switch kind { case .file: "file"; case .directory: "dir"; case .symlink: "symlink"; case .special: "special"; case .unknown: "unknown" }
        line(["record": "\"node\"", "path": hex(tree.relativePath(node)), "type": text(type), "id": identity(id),
              "links": number(isFile ? tree.linkCount(node) : nil), "dataless": bool(isFile || isDirectory ? tree.isDataless(node) : nil),
              "logical": number(isFile ? tree.rawLogical(node) : nil), "allocation": number(isFile ? tree.rawAllocation(node) : nil),
              "owner": isFile && id != nil ? hex(tree.relativePath(tree.owners[node] ?? node)) : "null",
              "charged": number(isFile ? tree.allocation(node) : nil),
              "shared": bool(isFile ? tree.isShared(node) : nil), "unseen": bool(isFile ? tree.hasUnseenNames(node) : nil),
              "status": text(tree.status(node)),
              "subtotalA": number(isDirectory ? tree.allocation(node) : nil), "subtotalL": number(isDirectory ? tree.logicalSize(node) : nil),
              "completeA": bool(isDirectory ? complete.allocation : nil), "completeL": bool(isDirectory ? complete.logical : nil)])
    }
    for event in tree.events {
        let parent = event.node.map(tree.relativePath) ?? []
        let path = hex(event.name.isEmpty || parent.isEmpty ? parent + event.name : parent + [0x2F] + event.name)
        line(["record": "\"event\"", "path": path, "stage": text(event.stage.rawValue), "code": text(event.code.rawValue),
              "errno": event.errno.map(String.init) ?? "null", "fields": "[" + event.fields.map(text).joined(separator: ",") + "]"])
    }
    let types = tree.types.map {
        "\(hex($0.suffix)):{\"names\":\"\($0.names)\",\"A\":\"\($0.allocated)\",\"L\":\"\($0.logical)\",\"completeA\":\($0.completeA),\"completeL\":\($0.completeL)}"
    }
    let complete = tree.isEmpty ? (false, false) : tree.isComplete(0)
    line(["record": "\"summary\"", "state": text(tree.state.rawValue), "entries": number(tree.entryCount), "files": number(tree.fileCount),
          "directories": number(tree.directoryCount),
          "subtotalA": number(tree.isEmpty ? nil : tree.allocation(0)), "subtotalL": number(tree.isEmpty ? nil : tree.logicalSize(0)),
          "completeA": bool(complete.0), "completeL": bool(complete.1),
          "online": number(tree.isEmpty ? nil : tree.onlineBytes), "completeOnline": bool(tree.isEmpty ? false : tree.onlineComplete),
          "types": "{" + types.joined(separator: ",") + "}",
          "events": "{" + tree.eventCounts.map { "\(text($0.key.rawValue)):\"\($0.value)\"" }.sorted().joined(separator: ",") + "}",
          "fallbackDirs": "\"0\""])
    guard ferror(file) == 0, fclose(file) == 0 else { stop("Could not finish writing \(path)") }
}
