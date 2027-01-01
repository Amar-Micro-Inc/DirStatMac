// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ScanCore

/// A disposable folder, removed when the test ends.
final class Fixture {
    let root: String
    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "dirstatmac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        let resolved = realpath(made.path, nil)!
        root = String(cString: resolved)
        free(resolved)
    }
    deinit { try? FileManager.default.removeItem(atPath: root) }

    func file(_ path: String, _ bytes: Int) throws {
        let url = URL(filePath: root + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }
    func folder(_ path: String) throws { try FileManager.default.createDirectory(atPath: root + "/" + path, withIntermediateDirectories: true) }
    func link(_ existing: String, _ new: String) throws {
        try folder((new as NSString).deletingLastPathComponent)
        try #require(Darwin.link(root + "/" + existing, root + "/" + new) == 0)
    }
    func scan(workers: Int = 4, slots: Int? = nil, home: String = "/nonexistent", at path: String = "") -> Tree {
        Scanner(workers: workers, resultSlots: slots).scan(root + path, home: home)
    }
}

extension Tree {
    func find(_ path: String) -> NodeID? { nodes.first { relativePath($0) == Array(path.utf8) } }
    /// Everything that must not depend on worker timing, keeping unknown values and duplicate rows distinct.
    var rows: [String] {
        nodes.map { node in
            let complete = isComplete(node)
            return "\(relativePath(node))|\(allocation(node), default: "?")|\(logicalSize(node), default: "?")|\(status(node))|\(complete)|\(owners[node].map(relativePath) ?? [])"
        }.sorted() + eventCounts.map { "\($0.key) \($0.value)" }.sorted()
    }
}

/// A gate that workers can be held at, and that records every directory they are about to read.
final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var held: @Sendable (String) -> Bool = { _ in false }
    private var waiting = 0, visited: [String] = []

    @Sendable func probe(_ path: String) {
        condition.withLock {
            visited.append(path)
            waiting += 1; condition.broadcast()
            while held(path) { condition.wait() }
            waiting -= 1
        }
    }
    func hold(_ rule: @escaping @Sendable (String) -> Bool) { condition.withLock { held = rule; condition.broadcast() } }
    func release() { hold { _ in false } }
    func awaitHeld(_ count: Int) { 
        let deadline = Date().addingTimeInterval(10)
        condition.withLock {
            while waiting < count { if !condition.wait(until: deadline) { Issue.record("workers never arrived"); break } }
        }
    }
    var visits: [String] { condition.withLock { visited } }
}

@Suite struct PathOrder {
    @Test func matchesFlattenedBytes() {
        let tree = Tree()
        func add(_ name: [UInt8], _ parent: NodeID, _ kind: Kind) -> NodeID {
            name.withUnsafeBytes { tree.append(name: $0, parent: parent, flags: NodeFlags(kind: kind, volume: 0), fileID: 1, allocated: 0, logical: 0, modified: 0)! }
        }
        let root = tree.append(name: UnsafeRawBufferPointer(start: nil, count: 0), parent: Tree.none,
                               flags: NodeFlags(kind: .directory, volume: 0), fileID: 0, allocated: 0, logical: 0, modified: 0)!
        // Bytes on both sides of the separator (0x2F), a prefix pair, and high bytes.
        let names: [[UInt8]] = [[0x61], [0x61, 0x2E], [0x61, 0x2E, 0x62], [0x61, 0x30], [0x61, 0x61], [0x7F], [0x80], [0xFF], [0x20]]
        var files: [NodeID] = []
        for outer in names {
            files.append(add(outer + [0x21], root, .file))
            let folder = add(outer, root, .directory)
            for inner in names {
                files.append(add(inner, folder, .file))
                files.append(add([0x7A], add(inner + [0x2D], folder, .directory), .file))
            }
        }
        for a in files { for b in files {
            #expect(tree.precedes(a, b) == tree.relativePath(a).lexicographicallyPrecedes(tree.relativePath(b)))
        } }
    }
}

@Suite struct Accounting {
    @Test func chargesHardLinkOnceToFirstPath() throws {
        let fixture = try Fixture()
        try fixture.file("B/two.txt", 8192)
        try fixture.link("B/two.txt", "A/one.bin")
        let tree = fixture.scan()
        let a = try #require(tree.find("A")), b = try #require(tree.find("B")), one = try #require(tree.find("A/one.bin"))
        let size = try #require(tree.rawAllocation(one))
        #expect(size > 0 && tree.allocation(a) == size && tree.allocation(b) == 0 && tree.allocation(0) == size)
        #expect(tree.logicalSize(0) == 16384 && tree.state == .complete && !tree.hasUnseenNames(one))

        let alone = fixture.scan(at: "/B")
        let two = try #require(alone.find("two.txt"))
        #expect(alone.allocation(0) == size && alone.hasUnseenNames(two))
    }

    @Test(arguments: [("a.b/x", "a/y", "a.b/x"), ("a/child", "a.z", "a.z")])
    func ownerFollowsWholePathOrder(first: String, second: String, owner: String) throws {
        let fixture = try Fixture()
        try fixture.file(first, 100)
        try fixture.link(first, second)
        let tree = fixture.scan()
        #expect(tree.owners[try #require(tree.find(first))].map(tree.path) == fixture.root + "/" + owner)
    }

    @Test func listsLinksAndPipesWithoutFollowing() throws {
        let fixture = try Fixture()
        try fixture.file("root/a.bin", 10)
        try fixture.file("outside/marker", 10)
        for (target, name) in [(".", "loop"), ("../outside", "escape"), ("missing", "dangling")] {
            try #require(symlink(target, fixture.root + "/root/" + name) == 0)
        }
        try #require(mkfifo(fixture.root + "/root/pipe", 0o600) == 0)
        let tree = fixture.scan(at: "/root")
        #expect(tree.entryCount == 5 && tree.fileCount == 1 && tree.logicalSize(0) == 10 && tree.state == .complete)
    }
}

@Suite struct Scope {
    @Test func skipsCloudFoldersUnlessChosen() throws {
        let fixture = try Fixture()
        try fixture.file("Library/CloudStorage/Drive/big.bin", 5000)
        try fixture.file("Library/Mobile Documents/note.txt", 700)
        try fixture.file("Documents/kept.txt", 30)
        let wide = fixture.scan(home: fixture.root)
        #expect(wide.logicalSize(0) == 30 && wide.state == .partial && !wide.isComplete(0).allocation)
        #expect(wide.events.map(\.code) == [.cloudExcluded, .cloudExcluded])
        #expect(wide.find("Library/CloudStorage").map(wide.allocation) == .some(nil))
        #expect(wide.find("Library/CloudStorage/Drive") == nil)
        try #require(symlink("Library/CloudStorage/Drive", fixture.root + "/shortcut") == 0)
        let sneaky = fixture.scan(home: fixture.root, at: "/shortcut")
        #expect(sneaky.state == .failed && sneaky.eventCounts == [.selectedLink: 1])
        try #require(symlink("Drive", fixture.root + "/Library/CloudStorage/other") == 0)
        #expect(fixture.scan(home: fixture.root, at: "/Library/CloudStorage/other").eventCounts == [.selectedLink: 1])
        #expect(Tree(policyFailure: 1).state == .failed)
        let chosen = fixture.scan(home: fixture.root, at: "/Library/CloudStorage/Drive")
        #expect(chosen.logicalSize(0) == 5000 && chosen.state == .complete)
    }

    @Test func reportsUnreadableFolder() throws {
        let fixture = try Fixture()
        try fixture.file("keep.bin", 3)
        try fixture.file("box/item.txt", 5)
        try #require(chmod(fixture.root + "/box", 0) == 0)
        defer { chmod(fixture.root + "/box", 0o700) }
        let tree = fixture.scan()
        #expect(tree.events.map(\.code) == [.denied] && tree.state == .partial && tree.logicalSize(0) == 3)
        #expect(tree.status(try #require(tree.find("box"))) == "unknown")
    }

    @Test func failsForMissingRoot() throws {
        let tree = try Fixture().scan(at: "/absent")
        #expect(tree.state == .failed && tree.isEmpty && tree.events.map(\.code) == [.vanished])
    }
}

@Suite struct Concurrency {
    @Test func resultsDoNotDependOnWorkersOrQueueSize() throws {
        let fixture = try Fixture()
        for i in 0..<300 { try fixture.file("d\(i % 40)/e\(i % 7)/f\(i).t\(i % 5)", i * 37) }
        try fixture.file("many/first", 1)
        for i in 0..<2000 { try fixture.link("many/first", "many/n\(i)") }
        let expected = fixture.scan(workers: 1, slots: 1).rows
        #expect(Set(expected).count == expected.count)
        for workers in [2, 8, 32] { for slots in [1, 2] {
            #expect(fixture.scan(workers: workers, slots: slots).rows == expected)
        } }
    }

    private func wide() throws -> Fixture {
        let fixture = try Fixture()
        for i in 0..<400 { try fixture.file("d\(i)/f", 1) }
        return fixture
    }

    @Test(arguments: [1, 8]) func pauseStopsReadingAndResumeFinishes(workers: Int) async throws {
        let fixture = try wide(), gate = Gate(), root = fixture.root
        let scanner = Scanner(workers: workers, resultSlots: 1, probe: gate.probe)
        let expected = scanner.scan(root, home: "/nonexistent").rows
        let before = gate.visits.count
        gate.hold { $0 != root }
        let scan = Job { scanner.scan(root, home: "/nonexistent").rows }
        gate.awaitHeld(1)
        scanner.pause()
        gate.release()
        try await Task.sleep(for: .milliseconds(30))  // let calls already under way settle
        let settled = gate.visits.count
        try await Task.sleep(for: .milliseconds(30))
        #expect(gate.visits.count == settled && settled - before < 401)
        scanner.resume()
        #expect(await scan.value == expected)
    }

    @Test func stopBeforeScanIsKept() throws {
        let fixture = try wide(), scanner = Scanner(workers: 2)
        scanner.stop()
        let tree = scanner.scan(fixture.root, home: "/nonexistent")
        #expect(tree.state == .cancelled && tree.isEmpty)
    }

    @Test func cancelReturnsWhileEveryWorkerIsBlocked() async throws {
        let fixture = try wide(), gate = Gate(), root = fixture.root
        let scanner = Scanner(workers: 4, resultSlots: 1, probe: gate.probe)
        let expected = scanner.scan(root, home: "/nonexistent").rows
        gate.hold { $0 != root }
        let blocked = Job { scanner.scan(root, home: "/nonexistent") }
        gate.awaitHeld(4)
        // If cancelling ever waits for the workers, fail instead of hanging.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { gate.release() }
        let clock = ContinuousClock(), asked = clock.now
        scanner.cancel()
        let tree = await blocked.value
        #expect(clock.now - asked < .milliseconds(100))
        #expect(tree.state == .cancelled && tree.eventCounts == [.cancelled: 1])
        // Folders never read must say so instead of looking empty.
        #expect(tree.children(of: 0).allSatisfy { tree.status($0) == "unknown" && tree.allocation($0) == nil })
        let held = tree.rows
        gate.release()
        #expect(scanner.scan(root, home: "/nonexistent").rows == expected && tree.rows == held)
    }

    @Test func cancelOnLastProgressIsNotReportedAsComplete() throws {
        let fixture = try Fixture(), scanner = Scanner(workers: 1)
        for _ in 0..<50 {
            let tree = scanner.scan(fixture.root, home: "/nonexistent") { _ in scanner.cancel() }
            #expect(tree.state == .cancelled)
        }
    }

    @Test func stopsVisiblyAtTheEntryLimit() throws {
        let fixture = try wide()
        let tree = Scanner(workers: 4, resultSlots: nil, entryLimit: 100).scan(fixture.root, home: "/nonexistent")
        #expect(tree.entryCount == 100 && tree.state == .partial && tree.eventCounts == [.resourceLimit: 1] && !tree.isComplete(0).allocation)
    }
}

@Suite struct LiveChanges {
    /// Runs `change` once, when a worker is about to read the folder with this name.
    private func scan(_ fixture: Fixture, before name: String, _ change: @escaping @Sendable () -> Void) -> Tree {
        Scanner(workers: 1, resultSlots: nil, probe: { if $0.hasSuffix("/" + name) { change() } }).scan(fixture.root, home: "/nonexistent")
    }

    @Test func folderReplacedByLinkOrRemoved() throws {
        for (replacement, code) in [(true, nil as Code?), (false, .vanished)] {
            let fixture = try Fixture(), root = fixture.root
            try fixture.file("outside/secret", 9)
            try fixture.folder("in/box")
            let tree = Scanner(workers: 1, resultSlots: nil, probe: {
                guard $0.hasSuffix("/box") else { return }
                rmdir(root + "/in/box")
                if replacement { symlink(root + "/outside", root + "/in/box") }
            }).scan(root + "/in", home: "/nonexistent")
            #expect(tree.logicalSize(0) == 0 && tree.state == .partial && tree.fileCount == 0)
            if let code { #expect(tree.eventCounts == [code: 1]) }
        }
    }

    @Test func swappedFolderIsNotListed() throws {
        let fixture = try Fixture(), root = fixture.root
        try fixture.folder("box")
        try fixture.file("other/file", 9)
        let tree = Scanner(workers: 1, resultSlots: nil, probe: {
            if $0.hasSuffix("/box") { rename(root + "/box", root + "/aside"); mkdir(root + "/box", 0o700) }
        }).scan(root, home: "/nonexistent")
        #expect(tree.eventCounts == [.changed: 1])
    }

    @Test func secondNameAddedDuringScanIsStillCountedOnce() throws {
        let fixture = try Fixture(), root = fixture.root
        try fixture.file("a/one", 5000)
        try fixture.folder("b")
        for (first, second) in [("a", "b"), ("b", "a")] {
            let made = "/\(second)/late"
            unlink(root + "/a/late"); unlink(root + "/b/late")
            let tree = scan(fixture, before: first) { link(root + "/a/one", root + made) }
            let one = try #require(tree.find("a/one"))
            #expect(tree.allocation(0) == tree.rawAllocation(one))
        }
    }
}

@Suite struct Sums {
    @Test func overflowGivesNoTotalInsteadOfAWrongOne() {
        let tree = Tree()
        func add(_ name: String, _ parent: NodeID, _ kind: Kind, _ size: UInt64) -> NodeID {
            Array(name.utf8).withUnsafeBytes { tree.append(name: $0, parent: parent, flags: NodeFlags(kind: kind, volume: 0), fileID: UInt64(tree.nodes.count), allocated: size, logical: kind == .file ? 1 : 0, modified: 0)! }
        }
        tree.volumes = [1]
        let root = add("", Tree.none, .directory, 0), folder = add("d", root, .directory, 0)
        _ = add("x.TXT", folder, .file, .max)
        _ = add("y.txt", folder, .file, 1)
        tree.settle()
        #expect(tree.allocation(folder) == nil && tree.allocation(root) == nil && !tree.isComplete(root).allocation)
        #expect(tree.logicalSize(root) == 2 && tree.isComplete(root).logical && tree.eventCounts == [.overflow: 1])
        #expect(tree.types.map(\.names) == [1, 1])
    }
}
