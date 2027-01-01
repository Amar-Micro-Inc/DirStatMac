// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later

/// A finished scan reduced to one person's files. A view for display only: deleting a folder also deletes what it leaves out.
public struct OwnedTree: Sendable {
    public let tree: Tree
    /// For each node of `tree`, the same item in the full scan.
    public let original: [NodeID]
}

extension Tree {
    /// Keep the original order so parents precede children and names fit the same arena limits.
    public func owned(by account: UInt32) -> OwnedTree {
        guard !isEmpty else { return OwnedTree(tree: self, original: []) }
        // First mark ancestors from the leaves up. A hidden gap travels only
        // to its nearest visible parent. Settlement carries it the rest of the way.
        let keep: NodeID = 1, gap: NodeID = 2
        var map = [NodeID](repeating: 0, count: nodes.count)
        map[0] = keep
        var count = 1
        for node in nodes.dropFirst().reversed() {
            let i = Int(node), up = Int(parent[node]), f = flags[node]
            let uid = accountID(node) ?? AccountTotal.unknown
            let unread = !f.isDisjoint(with: [.excluded, .unlisted, .partial])
            if uid == account && (f.kind != .directory || firstChild[node] == Self.none || unread) {
                map[i] |= keep
            }
            if map[i] & keep != 0 {
                count += 1
                map[up] |= keep
            } else if map[i] & gap != 0 || f.kind == .directory && unread || f.kind == .unknown
                        || f.kind == .file && uid == AccountTotal.unknown {
                map[up] |= gap
            }
        }

        // No hidden nodes means the settled snapshot already is the result.
        if count == nodes.count { return OwnedTree(tree: self, original: Array(nodes)) }
        let tree = Tree()
        // Both snapshots are read-only. Reuse name bytes and intern each suffix once.
        tree.names = names
        var typeMap = [UInt32](repeating: Self.none, count: types.count)
        tree.rootPath = rootPath
        tree.volumes = volumes
        tree.state = state
        var original = [NodeID]()
        original.reserveCapacity(count)
        // Reuse the marks as the old-to-new index for parents and events.
        for node in nodes {
            let i = Int(node), mark = map[i]
            guard mark & keep != 0 else { map[i] = Self.none; continue }
            let up = node == 0 ? Self.none : map[Int(parent[node])]
            let id = copyNode(node, parent: up, into: tree, types: &typeMap)!
            map[i] = id
            original.append(node)
            if mark & gap != 0 {
                tree.flags[id].formUnion([.partial, .upward])
                if tree.state == .complete { tree.state = .partial }
            }
            // UID observations can differ across names if ownership changed mid-scan.
            if isShared(node), let charged = owners[node], (accountID(charged) ?? AccountTotal.unknown) != account {
                tree.flags[id].formUnion([.shared, .uncharged, .unseen])
            }
        }
        copyEvents(into: tree, map: map)
        tree.settle()
        return OwnedTree(tree: tree, original: original)
    }
}
