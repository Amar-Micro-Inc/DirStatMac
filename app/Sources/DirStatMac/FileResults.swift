// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore

/// One packed, zero-terminated UTF-8 name per entry. Never index a path or read a file.
/// A worker can reuse the folded bytes across keystrokes and size changes.
struct SearchNames: Sendable {
    private let tree: Tree
    private var bytes = [UInt8]()

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    @concurrent static func build(_ tree: Tree) async -> Self? { Self(tree) }

    init?(_ tree: Tree) {
        self.tree = tree
        bytes.reserveCapacity(tree.entryCount * 20)
        for id in tree.nodes.dropFirst() {
            if id & 1023 == 0 && Task.isCancelled { return nil }
            var name = tree.displayName(id)
            name.withUTF8 { raw in
                if raw.allSatisfy({ $0 < 128 }) {
                    for c in raw { bytes.append(c >= 65 && c <= 90 ? c + 32 : c) }
                } else {
                    bytes.append(contentsOf: Self.fold(String(decoding: raw, as: UTF8.self)).utf8)
                }
            }
            bytes.append(0)
        }
    }

    func matches(_ text: String, in report: Report) -> FileResults {
        var result = FileResults(limit: 10_000)
        let query = Self.fold(text)
        guard tree === report.tree, !query.isEmpty, !query.utf8.contains(0), !bytes.isEmpty else { return result }
        bytes.withUnsafeBytes { buffer in
            query.withCString { needle in
                var name = buffer.baseAddress!.assumingMemoryBound(to: CChar.self)
                for id in report.tree.nodes.dropFirst() {
                    if id & 1023 == 0 && Task.isCancelled { return }
                    if strstr(name, needle) != nil {
                        let kind = report.tree.kind(id)
                        if kind == .file || kind == .directory { result.include(id, report.size(id)) }
                    }
                    name += strlen(name) + 1
                }
            }
        }
        return result
    }
}

/// Bounded heap with the least desirable match at the root. Unknown sizes follow known zeros.
struct FileResults: Sendable {
    private struct Entry: Comparable {
        let id: NodeID, bytes: UInt64?
        static func < (a: Self, b: Self) -> Bool {
            if a.bytes == b.bytes { return a.id > b.id }
            guard let x = a.bytes, let y = b.bytes else { return a.bytes == nil }
            return x < y
        }
    }
    private var heap = [Entry]()
    private let limit: Int
    private(set) var count = 0
    var rows: [NodeID] { heap.sorted(by: >).map(\.id) }

    fileprivate init(limit: Int) { self.limit = limit }

    fileprivate mutating func include(_ id: NodeID, _ bytes: UInt64?) {
        count += 1
        let entry = Entry(id: id, bytes: bytes)
        if heap.count < limit {
            heap.append(entry)
            var i = heap.count - 1
            while i > 0 && heap[(i - 1) / 2] > entry {
                heap[i] = heap[(i - 1) / 2]
                i = (i - 1) / 2
            }
            heap[i] = entry
        } else if entry > heap[0] {
            var i = 0
            while 2 * i + 1 < limit {
                var child = 2 * i + 1
                if child + 1 < limit && heap[child + 1] < heap[child] { child += 1 }
                if heap[child] >= entry { break }
                heap[i] = heap[child]
                i = child
            }
            heap[i] = entry
        }
    }

    @concurrent static func fetch(_ report: Report, _ names: SearchNames?, _ text: String) async -> ([NodeID], Int) {
        guard !Task.isCancelled else { return ([], 0) }
        let result = names?.matches(text, in: report) ?? largest(in: report)
        return Task.isCancelled ? ([], 0) : (result.rows, result.count)
    }

    static func largest(in report: Report) -> Self {
        var result = Self(limit: 100)
        let tree = report.tree, full = report.fullTree
        for id in tree.nodes.dropFirst() {
            if id & 1023 == 0 && Task.isCancelled { break }
            guard tree.kind(id) == .file, !tree.isExcluded(id), let size = report.size(id) else { continue }
            let original = report.original(id)
            if let charged = full.owners[original], charged != original { continue }
            result.include(id, size)
        }
        return result
    }
}

extension Report {
    /// Stable sorting preserves the preceding column on ties. Keep path construction
    /// and localized comparisons off the event loop even for a full search result.
    @concurrent func ordered(_ rows: [NodeID], by key: String, ascending: Bool, owners: [UInt32: String]) async -> [NodeID] {
        do {
            switch key {
            case "physical", "logical":
                let physical = key == "physical"
                return try rows.sorted {
                    try Task.checkCancellation()
                    let a = physical ? self.physical($0) : tree.logicalSize($0)
                    let b = physical ? self.physical($1) : tree.logicalSize($1)
                    guard let a, let b else { return ascending ? a == nil && b != nil : a != nil && b == nil }
                    return ascending ? a < b : a > b
                }
            case "changed":
                return rows.sorted {
                    let a = totals.changed[Int($0)], b = totals.changed[Int($1)]
                    return ascending ? a < b : a > b
                }
            default:
                let keys = try rows.map { id -> (NodeID, String) in
                    try Task.checkCancellation()
                    return switch key {
                    case "folder": (id, tree.path(tree.parent(of: id)!))
                    case "owner": (id, tree.accountID(id).flatMap { owners[$0] } ?? "")
                    default: (id, tree.displayName(id))
                    }
                }
                return try keys.sorted {
                    try Task.checkCancellation()
                    return $0.1.localizedStandardCompare($1.1) == (ascending ? .orderedAscending : .orderedDescending)
                }.map(\.0)
            }
        } catch { return [] }
    }
}
