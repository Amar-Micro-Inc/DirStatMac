// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ScanCore

/// The folders in the order the scan found them.
private func directories(_ tree: Tree) -> [NodeID] { tree.nodes.filter { tree.kind($0) == .directory } }

private func expectMatch(_ live: LiveFolders, _ tree: Tree) {
    var expected = [NodeID: LiveTotal]()
    for node in tree.nodes.reversed() where node != 0 {
        let own = expected[node] ?? LiveTotal(), parent = tree.parent[node]
        let isFolder = tree.kind(node) == .directory
        expected[parent, default: LiveTotal()].bytes += own.bytes + (isFolder ? 0 : tree.rawAllocation(node) ?? 0)
        expected[parent, default: LiveTotal()].files += own.files + (tree.kind(node) == .file ? 1 : 0)
        expected[parent, default: LiveTotal()].folders += own.folders + (isFolder ? 1 : 0)
    }
    let folders = directories(tree)
    var differences = 0
    for (id, node) in folders.enumerated() {
        let id = UInt32(id), total = live.total(id), sum = expected[node] ?? LiveTotal()
        if total != sum || (id > 0 && live.name(id) != tree.displayName(node)) || live.path(id).joined(separator: [47]).elementsEqual(tree.relativePath(node)) == false { differences += 1 }
    }
    #expect(differences == 0)
}

@Suite struct LiveTests {
    private func withFolders(_ body: (String) throws -> Void) throws {
        let temporary = realpath(NSTemporaryDirectory(), nil)!
        defer { free(temporary) }
        let root = URL(filePath: String(cString: temporary)).appending(path: "dirstatmac-live-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<40 {
            let folder = root.appending(path: "a\(i % 5)/b\(i)/c")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 5000 * (i + 1)).write(to: folder.appending(path: "file"))
            // A link is an item, but not a file.
            try FileManager.default.createSymbolicLink(atPath: folder.path + "/link", withDestinationPath: "file")
        }
        try body(root.path)
    }

    @Test func totalsMatchTheTree() throws {
        try withFolders { path in
            let live = LiveFolders()
            var reports = 0, most: UInt32 = 0
            let tree = Scanner(workers: 4).scan(path, home: "/nobody") { progress in
                guard let change = progress.folders else { return }
                live.apply(change)
                reports += 1
                most = max(most, live.total(0).jobs)
            }
            #expect(tree.state == .complete && reports > 1 && most > 1)
            #expect(live.children(0).count == 5 && live.total(0).files == 40 && live.total(0).folders == 85 && live.total(0).jobs == 0)
            expectMatch(live, tree)
        }
    }

    @Test func totalsCrossTheSocket() throws {
        try withFolders { path in
            let (writer, reader) = sockets(), live = LiveFolders()
            defer { close(reader) }
            Thread.detachNewThread {
                let tree = Scanner(workers: 2).scan(path, home: "/nobody") { _ = Relay.send($0, to: writer) }
                _ = Relay.send(tree, to: writer)
                close(writer)
            }
            let tree = try Relay.receive(from: reader, root: path) { if let change = $0.folders { live.apply(change) } }
            #expect(live.total(0).folders == 85)
            expectMatch(live, tree)
        }
    }

    @Test func wrongFoldersAreRefused() {
        func refuses(_ change: LiveChange) -> Bool {
            let (writer, reader) = sockets()
            defer { close(reader) }
            var progress = Progress()
            progress.folders = change
            _ = Relay.send(progress, to: writer)
            close(writer)
            do { _ = try Relay.receive(from: reader) { _ in }; return false } catch { return error == .invalid }
        }
        func change(_ parents: [UInt32], names: [String], totals: [UInt32] = []) -> LiveChange {
            var change = LiveChange()
            for (parent, name) in zip(parents, names) { Array(name.utf8).withUnsafeBytes { change.add($0, in: parent) } }
            change.totals = totals.map { ($0, LiveTotal()) }
            return change
        }
        #expect(refuses(change([0], names: [""])) && refuses(change([Tree.none, 1], names: ["", "a"])))
        #expect(refuses(change([Tree.none, 0], names: ["", "a/b"])) && refuses(change([Tree.none], names: [""], totals: [1])))
    }

    /// The Data volume is read last, and until then neither it nor what is above it looks finished.
    @Test func dataVolumeWaits() throws {
        let fs = startupDisk(), live = LiveFolders()
        var wasSeen = false, lookedFinished = false
        let tree = Scanner(fs: fs, workers: 1, resultSlots: nil).scan("/", home: "/Users/me") { progress in
            if let change = progress.folders { live.apply(change) }
            guard let volumes = live.children(0).first.flatMap({ live.children($0.id).first }), let data = live.children(volumes.id).first else { return }
            wasSeen = true
            if data.total.jobs == 0 && live.total(0).jobs > 0 || live.total(0).jobs == 0 && data.total.jobs > 0 { lookedFinished = true }
        }
        #expect(wasSeen && !lookedFinished && live.total(0).jobs == 0)
        expectMatch(live, tree)
    }

    /// What watching costs, only when asked: LIVE_COST=/some/folder.
    @Test func cost() {
        guard let path = ProcessInfo.processInfo.environment["LIVE_COST"] else { return }
        let clock = ContinuousClock(), scanner = Scanner(workers: 4)
        _ = scanner.scan(path, home: "/nobody")
        for _ in 0..<3 {
            let live = LiveFolders()
            let plain = clock.measure { _ = scanner.scan(path, home: "/nobody") }
            let watched = clock.measure { _ = scanner.scan(path, home: "/nobody") { if let change = $0.folders { live.apply(change) } } }
            print("LIVE_COST", live.total(0).files, live.total(0).folders, plain, watched)
        }
    }
}
