// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

extension Failure {
    static let changed = Failure(stage: .refresh, code: .changed, errno: nil)
    static let limit = Failure(stage: .merge, code: .resourceLimit, errno: nil)
    static let cancelled = Failure(stage: .control, code: .cancelled, errno: nil)
}

struct Refresh: Sendable {
    let old: Tree, folder: NodeID

    /// Check from the root down before touching a deeper component.
    func verify(_ scope: Scope, on fs: some FileSystem, live: () -> Bool) throws(Failure) {
        guard scope.root == old.identity(0) else { throw .changed }
        for node in [0] + old.chain(old.parent[folder]) {
            guard live() else { throw .cancelled }
            let path = old.absolutePath(node)
            let id = try ObjectInfo.at(path.map(CChar.init(bitPattern:)) + [0], on: fs).approve(.refresh).identity
            guard id == old.identity(node), scope.cloudVeto(id, name: old.name(node), path: { path }) == nil else {
                throw .changed
            }
        }
    }

    /// Copy source observations only. Rebuild derived flags, types, ownership
    /// and all subtotals together after reading the replacement.
    func retain(in tree: Tree, limit: Int, affected: inout Set<Identity>, live: () -> Bool) throws(Failure) -> NodeID {
        tree.volumes = old.volumes
        var map = [NodeID](repeating: Tree.none, count: old.nodes.count)
        var types = [UInt32](repeating: Tree.none, count: old.types.count)
        for node in old.nodes {
            if node & 4095 == 0 && !live() { throw .cancelled }
            let parent = node == 0 ? Tree.none : map[Int(old.parent[node])]
            if node != 0 && (parent == Tree.none || node == folder && !old.isExcluded(node)) {
                if old.isShared(node), let id = old.identity(node) { affected.insert(id) }
                continue
            }
            guard node == 0 || tree.entryCount < limit,
                  let id = old.copyNode(node, parent: parent, into: tree, types: &types) else { throw .limit }
            map[Int(node)] = id
        }
        old.copyEvents(into: tree, map: map)
        return map[Int(old.parent[folder])]
    }

    /// The worker has exclusive use of the unpublished snapshot here.
    /// A removed link can demote a survivor, and a new link can promote
    /// a previously ordinary file. Never infer today's count by subtraction.
    func reconcile(_ tree: Tree, from start: NodeID, affected: Set<Identity>, scope: Scope,
                   on fs: some FileSystem, live: () -> Bool) throws(Failure) {
        guard start > 1 else { return }
        var incoming: [Identity: NodeID] = [:]
        for node in start..<tree.nodes.upperBound {
            if node & 4095 == 0 && !live() { throw .cancelled }
            guard tree.kind(node) == .file, let id = tree.identity(node) else { continue }
            if let other = incoming.updateValue(node, forKey: id) {
                guard tree.linkCount(node) == tree.linkCount(other), (tree.linkCount(node) ?? 0) > 1,
                      tree.rawAllocation(node) == tree.rawAllocation(other),
                      tree.rawLogical(node) == tree.rawLogical(other) else { throw .changed }
            }
        }
        guard !affected.isEmpty || !incoming.isEmpty else { return }
        for node in 0..<start {
            if node & 4095 == 0 && !live() { throw .cancelled }
            guard tree.kind(node) == .file, let id = tree.identity(node), affected.contains(id) || incoming[id] != nil else { continue }
            let survivor = Refresh(old: tree, folder: node)
            try survivor.verify(scope, on: fs, live: live)
            guard live() else { throw .cancelled }
            let path = tree.absolutePath(node).map(CChar.init(bitPattern:)) + [0]
            let info = try ObjectInfo.at(path, on: fs, file: true)
            guard info.type == VREG.rawValue, info.identity == id, let links = info.links,
                  let a = info.allocated, let l = info.logical, let flags = info.flags else { throw .changed }
            if let other = incoming[id] {
                guard links > 1, links == tree.linkCount(other), a == tree.rawAllocation(other),
                      l == tree.rawLogical(other) else { throw .changed }
            }
            tree.linkCounts[node] = links > 1 ? links : nil
            tree.updateAccount(info.account, at: node)
            tree.allocated[node] = a
            tree.logical[node] = l
            if flags & datalessFlag != 0 { tree.flags[node].insert(.dataless) }
            else { tree.flags[node].remove(.dataless) }
        }
    }
}

extension Tree {
    /// Whether any part of this refreshed tree was read less well than in `old`. When unsure, the answer is yes.
    public func losesDetail(from old: Tree) -> Bool {
        func problems(_ tree: Tree) -> [NodeID: Int] {
            var found: [NodeID: Int] = [:]
            for event in tree.events { if let node = event.node { found[node, default: 0] += 1 } }
            for (group, count) in tree.omitted { found[group.folder, default: 0] += count }
            return found
        }
        func rank(_ flags: NodeFlags) -> Int { flags.isDisjoint(with: [.excluded, .unlisted]) ? flags.contains(.partial) ? 1 : 2 : 0 }
        func hasGap(_ node: NodeID) -> Bool {
            let complete = isComplete(node)
            return !complete.allocation || !complete.logical || rank(flags[node]) < 2 || containsMissingMetadata(node)
        }
        let now = problems(self), before = problems(old)
        var pending: [(NodeID, NodeID)] = [(0, 0)]
        while let (node, match) = pending.popLast() {
            guard kind(node) == old.kind(match) else { return true }
            guard kind(node) == .directory else {
                // A file's gaps are its own.
                let (a, b) = (isComplete(node), old.isComplete(match))
                if b.allocation && !a.allocation || b.logical && !a.logical
                    // Without its flags, a file can no longer be told from one stored online only.
                    || isDataless(node) == nil && old.isDataless(match) != nil
                    || containsMissingMetadata(node) && !old.containsMissingMetadata(match) { return true }
                continue
            }
            // A folder's own reading is judged here, and what it inherits is judged where it comes from.
            let trouble = now[node, default: 0]
            if trouble > before[match, default: 0] || rank(flags[node]) < rank(old.flags[match]) { return true }
            // Folders keep their number when renamed, so a name taken over by another folder is not mistaken for it.
            var folders: [Identity: NodeID] = [:], others: [[UInt8]: NodeID] = [:]
            for child in old.children(of: match) {
                if old.kind(child) == .directory, let id = old.identity(child) { folders[id] = child } else { others[old.rawName(child)] = child }
            }
            // Each earlier item answers for one item now.
            func earlier(_ child: NodeID) -> NodeID? {
                if kind(child) == .directory, let id = identity(child) { return folders.removeValue(forKey: id) }
                return others.removeValue(forKey: rawName(child))
            }
            // Where the folder's own listing had trouble, an item that is gone may be one that could not be read.
            let listed = trouble > 0 || rank(flags[node]) < 2
            for child in children(of: node) where listed || hasGap(child) {
                if let other = earlier(child) { if hasGap(child) { pending.append((child, other)) } }
                else if hasGap(child) { return true }
            }
            if listed && !(folders.isEmpty && others.isEmpty) { return true }
        }
        return false
    }

    @inline(__always)
    func copyNode(_ node: NodeID, parent: NodeID, into tree: Tree, types: inout [UInt32]) -> NodeID? {
        var flags = self.flags[node].subtracting([.below, .shared, .unseen, .uncharged])
        let directory = flags.kind == .directory
        if directory {
            flags.subtract([.noAllocation, .noLogical])
            if flags.isDisjoint(with: [.excluded, .partial, .unlisted]) { flags.subtract(.upward) }
        }
        let type = flags.kind == .file ? Int(detail[node]) : nil
        let mapped = type.map { types[$0] } ?? Tree.none
        let offset = names === tree.names ? nameOffset[node] : nil
        guard let id = tree.append(name: name(node), parent: parent, flags: flags, fileID: fileID[node],
                                   allocated: directory ? 0 : self.allocated[node], logical: directory ? 0 : self.logical[node],
                                   modified: modified[node], account: accountID(node), existingName: offset,
                                   existingType: mapped == Tree.none ? nil : mapped) else { return nil }
        if let type, mapped == Tree.none { types[type] = tree.detail[id] }
        if let links = self.linkCounts[node], links != 1 { tree.linkCounts[id] = links }
        return id
    }

    func copyEvents(into tree: Tree, map: [NodeID]) {
        for var event in events where event.code != .overflow {
            if let node = event.node {
                guard map[Int(node)] != Tree.none else { continue }
                event.node = map[Int(node)]
            }
            tree.record(event)
        }
        for (group, count) in omitted where group.code != .overflow {
            let folder = map[Int(group.folder)]
            if folder != Tree.none { tree.recordOmitted(group.code, in: folder, count: count) }
        }
    }
}
