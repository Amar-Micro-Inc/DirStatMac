// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore

struct Target: Sendable {
    let node: NodeID, path: String, parent: Identity, identity: Identity, kind: Kind
    /// The path of the folder it is in.
    var folder: String { "/" + path.pathParts.dropLast().joined(separator: "/") }
}

enum Selection {
    private static let standard: Set<Substring> = [
        "applications", "desktop", "documents", "downloads", "library", "movies", "music",
        "pictures", "public", "sites", "icloud drive"
    ]

    static func check(_ path: String, home: String) throws(TrashRefusal) {
        let parts = path.lowercased().pathParts
        guard path.utf8.first == 47, let top = parts.first, !path.utf8.contains(0),
              !parts.contains(where: { $0 == "." || $0 == ".." }) else { throw .protected(path) }
        if parts.contains(".trash") || parts.contains(".trashes") { throw .alreadyInTrash(path) }
        for (parent, name) in zip(parts, parts.dropFirst()) where parent == "library" {
            if name == "cloudstorage" || name == "mobile documents" { throw .cloud(path) }
        }
        if ["system", "usr", "bin", "sbin", "etc", "var"].contains(top)
            || top == "private" && !(parts.count > 2 && parts[1] == "tmp")
            || top == "volumes" && parts.count <= 2
            || parts.count == 1 && ["library", "applications", "users"].contains(top) {
            throw .protected(path)
        }
        let account = home.lowercased().pathParts
        if !account.isEmpty && (account.starts(with: parts)
            || parts.count == account.count + 1 && parts.starts(with: account) && standard.contains(parts.last!)) {
            throw .protected(path)
        }
        // Include home hierarchies on mounted volumes and in restored copies, but not a folder of one's own called "users".
        if account.isEmpty || !parts.starts(with: account), let i = parts.lastIndex(of: "users") {
            let tail = parts.dropFirst(i + 1)
            if tail.count <= 1 || tail.count == 2 && standard.contains(tail.last!) { throw .protected(path) }
        }
    }

    static func verify(_ node: NodeID, in tree: Tree, home: String) throws(TrashRefusal) -> Target {
        let path = tree.path(node)
        try check(path, home: home)
        guard String(validating: tree.relativePath(node), as: UTF8.self) != nil else { throw .notFullyRead(path) }
        if tree.containsOnlineOnly(node) { throw .onlineOnly(path) }
        let complete = tree.isComplete(node)
        guard tree.status(node) == "ok", complete.allocation, complete.logical,
              !tree.containsMissingMetadata(node), tree.isDataless(node) == false,
              let parent = tree.parent(of: node).flatMap(tree.identity),
              let identity = tree.identity(node), tree.kind(node) != .unknown else { throw .notFullyRead(path) }
        guard parent.volume == identity.volume else { throw .protected(path) }
        return Target(node: node, path: path, parent: parent, identity: identity, kind: tree.kind(node))
    }
}
