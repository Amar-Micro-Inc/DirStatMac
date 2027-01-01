// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore
import Synchronization

/// One selected file or folder, as it was just read again from the disk.
public struct TrashItem: Sendable {
    public let node: NodeID, path: String, isFolder: Bool
    /// Everything inside a folder, itself not counted. A file counts as one file.
    public let files: Int, folders: Int
    /// Physical size. Moving to the Trash does not free it.
    public let bytes: UInt64
}

/// Why a selection cannot be moved. Nothing has been touched.
public enum TrashRefusal: Error, Equatable, Sendable {
    case nothing, wholeScan, unfinished, protected(String), cloud(String), onlineOnly(String)
    case notFullyRead(String), changed(String), alreadyInTrash(String), cancelled
}

/// What the user is asked to confirm. Only `Trash.prepare` can make one.
public struct TrashPlan: Sendable {
    public let items: [TrashItem]
    fileprivate let home: String, records: [Record]
}

public enum TrashOutcome: Sendable {
    case moved(TrashItem), refused(TrashItem, TrashRefusal), failed(TrashItem, String), notTried(TrashItem)
    /// macOS did not let this account move it. It is certain that nothing was moved.
    case denied(TrashItem, String)

    public var item: TrashItem {
        switch self { case .moved(let item), .refused(let item, _), .failed(let item, _), .notTried(let item), .denied(let item, _): item }
    }
}

private struct Record: Sendable {
    let target: Target, root: Inspection
    // Raw names distinguish canonically equivalent spellings. Listing order is immaterial.
    struct Entry: Hashable {
        let parent: UInt64, name: [UInt8]
    }
    var contents: [Entry: Inspection] = [:]
}

/// Checks and moves. Every call blocks and belongs on a thread of its own, never the main thread.
public final class Trash: Sendable {
    typealias Mover = @Sendable (URL) throws -> URL?
    private let mover: Mover
    private let stopped = Mutex(false)
    private let scanner = ScanCore.Scanner()
    private let lookup: @Sendable (String, Identity?) -> Inspection?

    public convenience init() {
        self.init { url in
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            return result as URL?
        }
    }

    init(lookup: @escaping @Sendable (String, Identity?) -> Inspection? = Inspection.read(_:parent:),
         mover: @escaping Mover) {
        self.lookup = lookup
        self.mover = mover
    }

    public func cancel() {
        stopped.withLock { $0 = true }
        scanner.stop()
    }

    private func checkStop() throws(TrashRefusal) {
        if stopped.withLock({ $0 }) { throw .cancelled }
    }

    public func prepare(_ nodes: [NodeID], in tree: Tree, home: String) throws(TrashRefusal) -> TrashPlan {
        guard !nodes.isEmpty else { throw .nothing }
        guard !nodes.contains(0) else { throw .wholeScan }
        guard tree.state == .complete || tree.state == .partial else { throw .unfinished }
        var selected = Set(nodes), targets = [Target]()
        let all = selected
        outer: for node in nodes where selected.remove(node) != nil {
            try checkStop()
            guard tree.nodes.contains(node) else { throw .unfinished }
            var cursor = node
            while let parent = tree.parent(of: cursor) {
                if all.contains(parent) { continue outer }
                cursor = parent
            }
            let target = try Selection.verify(node, in: tree, home: home)
            var pending = [node]
            while let next = pending.popLast() {
                try checkStop()
                for child in tree.children(of: next) {
                    try checkStop()
                    _ = try Selection.verify(child, in: tree, home: home)
                    if tree.kind(child) == .directory { pending.append(child) }
                }
            }
            targets.append(target)
        }

        var items = [TrashItem](), records = [Record](), counted = Set<Identity>()
        for target in targets {
            try checkStop()
            let record = try read(target, home: home, scanned: tree)
            var bytes: UInt64 = 0, files = 0, folders = 0
            func count(_ info: Inspection) throws(TrashRefusal) {
                if info.kind == .directory { folders += 1; return }
                files += 1
                guard info.kind == .file, counted.insert(info.identity).inserted else { return }
                let (sum, overflow) = bytes.addingReportingOverflow(info.allocated)
                guard !overflow else { throw .notFullyRead(target.path) }
                bytes = sum
            }
            if target.kind != .directory { try count(record.root) }
            for info in record.contents.values { try checkStop(); try count(info) }
            items.append(TrashItem(node: target.node, path: target.path, isFolder: target.kind == .directory,
                                   files: files, folders: folders, bytes: bytes))
            records.append(record)
        }
        try checkStop()
        return TrashPlan(items: items, home: home, records: records)
    }

    private func inspect(_ target: Target) throws(TrashRefusal) -> Inspection {
        let found = lookup(target.path, target.parent)
        if found == nil, Inspection.isDenied(target.folder) { throw .notFullyRead(target.path) }
        return try validate(found, against: target)
    }

    private func validate(_ result: Inspection?, against target: Target) throws(TrashRefusal) -> Inspection {
        guard let info = result,
              info.identity == target.identity, info.kind == target.kind else { throw .changed(target.path) }
        guard !info.onlineOnly else { throw .onlineOnly(target.path) }
        return info
    }

    /// The warnings come from `scanned`, so with it the folder must still hold exactly what they describe.
    private func read(_ target: Target, home: String, scanned: Tree? = nil) throws(TrashRefusal) -> Record {
        let root = try inspect(target)
        try checkStop()
        if let scanned, !Self.agrees(root, with: target.node, in: scanned) { throw .changed(target.path) }
        var record = Record(target: target, root: root)
        guard root.kind == .directory else {
            return record
        }
        let tree = scanner.scan(target.path, home: home)
        try checkStop()
        guard !tree.isEmpty, tree.identity(0) == root.identity else { throw .changed(target.path) }
        if tree.containsOnlineOnly(0) { throw .onlineOnly(target.path) }
        if tree.eventCounts[.cloudExcluded] != nil { throw .cloud(target.path) }
        guard tree.state == .complete else { throw .notFullyRead(target.path) }
        if let scanned { try compare(scanned, target, tree) }
        record.contents.reserveCapacity(tree.entryCount)
        for folder in tree.nodes where tree.kind(folder) == .directory {
            try checkStop()
            guard let id = tree.identity(folder), id.volume == root.identity.volume,
                  let fd = Inspection.openDirectory(tree.path(folder), expected: id) else { throw .changed(target.path) }
            defer { close(fd) }
            for node in tree.children(of: folder) {
                try checkStop()
                let child = try Selection.verify(node, in: tree, home: home)
                let info = try validate(Inspection.read(tree.displayName(node), in: fd), against: child)
                guard Self.agrees(info, with: node, in: tree) else { throw .changed(target.path) }
                let key = Record.Entry(parent: id.fileID, name: tree.rawName(node))
                guard record.contents.updateValue(info, forKey: key) == nil else { throw .changed(target.path) }
            }
        }
        guard try inspect(target) == root else { throw .changed(target.path) }
        return record
    }

    /// The owner and link count behind the warnings are still true.
    static func agrees(_ info: Inspection, with node: NodeID, in tree: Tree) -> Bool {
        tree.accountID(node) == info.owner && (info.kind != .file || tree.linkCount(node) == info.links)
    }

    /// Same names, objects, kinds, owners and link counts at every level below the selected folder.
    private func compare(_ old: Tree, _ target: Target, _ new: Tree) throws(TrashRefusal) {
        var folders: [(NodeID, NodeID)] = [(target.node, 0)]
        while let (a, b) = folders.popLast() {
            var known: [[UInt8]: NodeID] = [:]
            for node in old.children(of: a) { try checkStop(); known[old.rawName(node)] = node }
            for node in new.children(of: b) {
                try checkStop()
                guard let match = known.removeValue(forKey: new.rawName(node)),
                      old.identity(match) == new.identity(node), old.kind(match) == new.kind(node),
                      old.accountID(match) == new.accountID(node), old.linkCount(match) == new.linkCount(node) else { throw .changed(target.path) }
                if new.kind(node) == .directory { folders.append((match, node)) }
            }
            guard known.isEmpty else { throw .changed(target.path) }
        }
    }

    public func move(_ plan: TrashPlan) -> [TrashOutcome] {
        zip(plan.items, plan.records).map { item, confirmed in
            if stopped.withLock({ $0 }) { return .notTried(item) }
            let target = confirmed.target
            let url = URL(filePath: item.path, directoryHint: .notDirectory)
            // Opened under its checked folder, so a link put in the way leads nowhere. Held through the move, so the
            // confirmed object can be followed wherever it goes, even into a Trash this app cannot read.
            guard let folder = Inspection.openDirectory(target.folder, expected: target.parent) else {
                return .refused(item, Inspection.isDenied(target.folder) ? .notFullyRead(item.path) : .changed(item.path))
            }
            let leaf = String(item.path.pathParts.last ?? "")
            let pin = openat(folder, leaf, O_EVTONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
            defer {
                close(folder)
                if pin >= 0 { close(pin) }
            }
            do {
                let fresh = try read(target, home: plan.home)
                guard url.path.utf8.elementsEqual(item.path.utf8),
                      fresh.root == confirmed.root, fresh.contents == confirmed.contents,
                      holds(pin, target, at: item.path),
                      try inspect(target) == confirmed.root else { throw TrashRefusal.changed(item.path) }
            } catch {
                if stopped.withLock({ $0 }) { return .notTried(item) }
                return .refused(item, error as? TrashRefusal ?? .changed(item.path))
            }
            if stopped.withLock({ $0 }) { return .notTried(item) }
            // FileManager accepts a path, not a checked descriptor. A name can
            // still be replaced here. Never interrupt the move or its verification.
            do {
                let destination = try mover(url)
                // A file with several names can have one of the others moved in its place. The confirmed name must be gone from its folder.
                // Gone means no such name, or a name for something else. Not being able to look is not gone.
                var (named, held) = (stat(), stat())
                let isGone = fstatat(folder, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0
                    ? fstat(pin, &held) == 0 && (named.st_dev != held.st_dev || named.st_ino != held.st_ino) : errno == ENOENT
                if let destination, isGone, holds(pin, target, at: destination.path) { return .moved(item) }
                return .failed(item, "Something else may have been moved to the Trash in its place, because this location changed at the last moment. Open the Trash in Finder and check “\((destination ?? url).lastPathComponent)”.")
            } catch let error as CocoaError where error.code == .fileWriteNoPermission { return .denied(item, error.localizedDescription) }
            catch { return .failed(item, error.localizedDescription) }
        }
    }

    /// Whether the confirmed object, held by `pin`, is what `path` names. Any doubt means no.
    private func holds(_ pin: Int32, _ target: Target, at path: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard pin >= 0, Inspection.identity(of: pin) == target.identity, fcntl(pin, F_GETPATH, &buffer) == 0,
              let actual = String(validating: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) else { return false }
        if actual.utf8.elementsEqual(path.utf8) { return true }
        // A file with several names can answer with any of them. What counts is that this name leads to the object held here.
        var (named, held) = (stat(), stat())
        if fstatat(AT_FDCWD, path, &named, AT_SYMLINK_NOFOLLOW) == 0, fstat(pin, &held) == 0,
           named.st_dev == held.st_dev, named.st_ino == held.st_ino { return true }
        // macOS can write one folder's path in several ways, so the folders are compared and not their spelling.
        let (a, b) = (URL(filePath: actual, directoryHint: .notDirectory), URL(filePath: path, directoryHint: .notDirectory))
        var (first, second, disk) = (stat(), stat(), statfs())
        guard stat(a.deletingLastPathComponent().path, &first) == 0, stat(b.deletingLastPathComponent().path, &second) == 0,
              first.st_dev == second.st_dev, first.st_ino == second.st_ino else { return false }
        let (name, expected) = (a.lastPathComponent, b.lastPathComponent)
        if name.utf8.elementsEqual(expected.utf8) { return true }
        // Apple's own formats never hold two names that differ only in how an accent is stored. Others may.
        guard name == expected, fstatfs(pin, &disk) == 0 else { return false }
        return withUnsafeBytes(of: disk.f_fstypename) { type in ["apfs", "hfs"].contains { type.starts(with: $0.utf8CString.map(UInt8.init(bitPattern:))) } }
    }
}
