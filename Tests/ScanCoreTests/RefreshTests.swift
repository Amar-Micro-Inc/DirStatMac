// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ScanCore

private let home = "/nonexistent"

private func compare(_ tree: Tree, _ fresh: Tree) throws {
    #expect(tree.state == fresh.state)
    #expect(tree.rows == fresh.rows)
    #expect(tree.directoryCount == fresh.directoryCount && tree.fileCount == fresh.fileCount)
    #expect(tree.onlineComplete == fresh.onlineComplete && tree.onlineBytes == fresh.onlineBytes)
    #expect(tree.accounts == fresh.accounts)
    #expect(tree.owners.count == fresh.owners.count)
    func types(_ tree: Tree) -> [String] {
        tree.types.map { "\($0.suffix) \($0.names) \($0.allocated) \($0.logical) \($0.completeA) \($0.completeL)" }.sorted()
    }
    #expect(types(tree) == types(fresh))
    let paths = Dictionary(uniqueKeysWithValues: fresh.nodes.map { (fresh.relativePath($0), $0) })
    for node in tree.nodes {
        let other = try #require(paths[tree.relativePath(node)])
        #expect(tree.accountID(node) == fresh.accountID(other))
        #expect(tree.containsOtherAccount(node, than: 501) == fresh.containsOtherAccount(other, than: 501))
        #expect(tree.identity(node) == fresh.identity(other))
        #expect(tree.kind(node) == fresh.kind(other))
        #expect(tree.rawAllocation(node) == fresh.rawAllocation(other))
        #expect(tree.rawLogical(node) == fresh.rawLogical(other))
        #expect(tree.linkCount(node) == fresh.linkCount(other))
        #expect(tree.isShared(node) == fresh.isShared(other))
        #expect(tree.hasUnseenNames(node) == fresh.hasUnseenNames(other))
        #expect(tree.containsSharedFiles(node) == fresh.containsSharedFiles(other))
        #expect(tree.containsOnlineOnly(node) == fresh.containsOnlineOnly(other))
        #expect(tree.subfolderCount(node) == fresh.subfolderCount(other))
    }
}

@Suite struct RefreshTests {
    @Test(arguments: ["A", "B"]) func links(side: String) throws {
        let fixture = try Fixture()
        let source = side == "A" ? "B/two.txt" : "A/one.bin"
        let target = side == "A" ? "A/one.bin" : "B/two.txt"
        try fixture.file(source, 8192)
        try fixture.folder(side)
        let gate = Gate()
        let scanner = ScanCore.Scanner(workers: 2, resultSlots: 1, probe: gate.probe)
        var tree = fixture.scan()
        for add in [true, false] {
            let before = tree.rows, folder = try #require(tree.find(side))
            if add { try fixture.link(source, target) }
            else { try FileManager.default.removeItem(atPath: fixture.root + "/" + target) }
            let result = scanner.refresh(folder, in: tree, home: home)
            #expect(result !== tree && tree.rows == before)
            try compare(result, fixture.scan())
            tree = result
        }
        #expect(gate.visits.allSatisfy { $0 == fixture.root || $0 == fixture.root + "/" + side })
    }

    @Test(arguments: [1, 128]) func newSharedFiles(count: Int) throws {
        let fixture = try Fixture()
        try fixture.folder("A")
        for i in 0..<count { try fixture.file("B/\(i).txt", 17) }
        let scanner = ScanCore.Scanner(workers: 2)
        let old = scanner.scan(fixture.root, home: home)
        for i in 0..<count { try fixture.link("B/\(i).txt", "A/\(i).bin") }
        let folder = try #require(old.find("A"))
        let start = ContinuousClock.now
        let result = scanner.refresh(folder, in: old, home: home)
        print("Refresh with \(count) newly shared files took \(start.duration(to: .now))")
        try compare(result, fixture.scan())
    }

    @Test func replacedGoneAndRoot() throws {
        let fixture = try Fixture()
        try fixture.file("a/box/x.dat", 23)
        try fixture.file("b/keep.txt", 11)
        let scanner = ScanCore.Scanner()
        let old = fixture.scan(), box = try #require(old.find("a/box"))
        try FileManager.default.removeItem(atPath: fixture.root + "/a/box")
        try compare(scanner.refresh(box, in: old, home: home), fixture.scan())
        try fixture.file("a/box/deep/new.log", 17)
        try compare(scanner.refresh(box, in: old, home: home), fixture.scan())
        try fixture.file("b/root", 9)
        try compare(scanner.refresh(0, in: old, home: home), fixture.scan())
        #expect(old.logicalSize(0) == 34)
    }

    @Test func parentAndFailures() throws {
        var fs = Script()
        fs.add("/r", Item(2))
        fs.add("/r/p", Item(3))
        fs.add("/r/p/box", Item(4))
        fs.add("/r/p/box/x", Item(5, bytes: 8))
        let old = fs.scan("/r", home: home), box = try #require(old.find("p/box"))
        for (call, code) in [(Call(.list, "/r/p", 2), EIO), (Call(.open, "/r/p"), EACCES),
                              (Call(.open, "/r/p/box"), EMFILE)] {
            var bad = Script()
            bad.objects = fs.objects
            bad.children = fs.children
            bad.errors[call] = code
            let failed = ScanCore.Scanner(fs: bad, resultSlots: 1).refresh(box, in: old, home: home)
            #expect(failed.state == .failed && failed.eventCounts == [Code(errno: code): 1])
        }
        for path in ["/r", "/r/p"] {
            var bad = Script()
            bad.objects = fs.objects
            bad.children = fs.children
            bad.objects[path] = Item(50)
            let failed = ScanCore.Scanner(fs: bad, resultSlots: 1).refresh(box, in: old, home: home)
            #expect(failed.state == .failed && failed.eventCounts == [.changed: 1])
        }
        #expect(old.logicalSize(0) == 8 && old.state == .complete)
    }

    @Test func partialBranchMatchesFreshScan() throws {
        func fixture() -> Script {
            var fs = Script()
            fs.add("/r", Item(2))
            fs.add("/r/a", Item(3))
            fs.add("/r/a/one", Item(4, bytes: 5))
            fs.add("/r/a/locked", Item(5))
            fs.errors[Call(.open, "/r/a/locked")] = EACCES
            return fs
        }
        let old = fixture().scan("/r", home: home)
        let folder = try #require(old.find("a"))
        func changed(_ error: Call?) -> Script {
            var fs = fixture()
            fs.add("/r/a/two", Item(6, bytes: 7))
            var mount = Item(7), incomplete = Item(8, bytes: 0)
            mount.mount = 1
            incomplete.missing = .allocation
            fs.add("/r/a/mount", mount)
            fs.add("/r/a/incomplete", incomplete)
            if let error { fs.errors[error] = error.op == .open ? EACCES : ENOTCONN }
            return fs
        }
        for error: Call? in [nil, Call(.open, "/r/a"), Call(.list, "/r/a", 2)] {
            let result = ScanCore.Scanner(fs: changed(error), resultSlots: 1).refresh(folder, in: old, home: home)
            try compare(result, changed(error).scan("/r", home: home))
            #expect(result.state == .partial)
            if error?.op == .open {
                let selected = try #require(result.find("a"))
                #expect(result.status(selected) == "unknown")
            } else {
                #expect(result.logicalSize(0) == 12)
            }
        }
    }

    @Test func cappedLogKeepsOnlySurvivingCounts() throws {
        var fs = Script()
        fs.add("/r", Item(2))
        fs.add("/r/a", Item(3))
        fs.add("/r/b", Item(4))
        let old = fs.scan("/r", home: home)
        let a = try #require(old.find("a")), b = try #require(old.find("b"))
        for _ in 0..<65_536 { old.record(Event(node: a, stage: .entry, code: .io)) }
        old.record(Event(node: a, stage: .entry, code: .denied))
        old.record(Event(node: b, stage: .entry, code: .denied))
        old.flags[b].formUnion([.partial, .upward])
        #expect(old.events.count == 65_536)
        var changed = fs
        var file = Item(5, bytes: 13)
        file.missing = .allocation
        changed.add("/r/b/new", file)
        let full = ScanCore.Scanner(fs: changed, resultSlots: 1).refresh(b, in: old, home: home)
        #expect(full.state == .partial && full.events.count == 65_536)
        #expect(full.eventCounts == [.io: 65_536, .denied: 1, .missingMetadata: 1])
        let scanner = ScanCore.Scanner(fs: fs, resultSlots: 1)
        let first = scanner.refresh(a, in: old, home: home)
        #expect(first.state == .partial && first.eventCounts == [.denied: 1])
        #expect(first.events.isEmpty && !first.isComplete(0).logical)
        let second = scanner.refresh(try #require(first.find("b")), in: first, home: home)
        try compare(second, fs.scan("/r", home: home))
    }

    @Test func warningAndEventLifetime() throws {
        var fs = Script()
        fs.add("/r", Item(2))
        fs.add("/r/target", Item(3))
        fs.add("/r/target/sub", Item(4))
        var remote = Item(5, bytes: 17, allocated: 0)
        remote.flags = datalessFlag
        fs.add("/r/target/sub/online", remote)
        fs.add("/r/keep", Item(6))
        fs.errors[Call(.open, "/r/keep")] = EACCES
        let old = fs.scan("/r", home: home)
        let target = try #require(old.find("target"))
        #expect(old.containsOnlineOnly(0) && old.containsOnlineOnly(target) && old.onlineBytes == 17)
        fs.children["/r/target"] = []
        let result = ScanCore.Scanner(fs: fs, resultSlots: 1).refresh(target, in: old, home: home)
        #expect(result.state == .partial && result.eventCounts == [.denied: 1])
        #expect(result.events.first?.node == result.find("keep"))
        #expect(!result.containsOnlineOnly(0) && result.onlineBytes == 0)
        #expect(old.containsOnlineOnly(0) && old.onlineBytes == 17)
    }

    @Test func reusedIdentityAndLateParentChange() throws {
        var fs = Script()
        fs.add("/r", Item(2))
        fs.add("/r/box", Item(3))
        fs.add("/r/outside", Item(4, bytes: 17))
        let old = fs.scan("/r", home: home), box = try #require(old.find("box"))
        var changed = Script()
        changed.add("/r", Item(2))
        changed.add("/r/box", Item(3))
        changed.replacements[Call(.lookup, "/r", 4)] = Item(50)
        let late = ScanCore.Scanner(fs: changed, resultSlots: 1).refresh(box, in: old, home: home)
        #expect(late.state == .failed && late.eventCounts == [.changed: 1])
        fs.objects["/r/outside"] = Item(10, bytes: 17)
        fs.add("/r/box/reused", Item(4, bytes: 7))
        let conflict = ScanCore.Scanner(fs: fs, resultSlots: 1).refresh(box, in: old, home: home)
        #expect(conflict.state == .failed && conflict.eventCounts == [.changed: 1])
        #expect(old.logicalSize(0) == 17)
    }

    @Test func limitAndCancel() throws {
        let fixture = try Fixture()
        try fixture.folder("target")
        try fixture.file("keep", 1)
        let old = fixture.scan(), target = try #require(old.find("target"))
        let scanner = ScanCore.Scanner(workers: 1, resultSlots: 1, entryLimit: 3)
        try fixture.file("target/first", 2)
        try compare(scanner.refresh(target, in: old, home: home), fixture.scan())
        try fixture.file("target/next", 3)
        let limited = scanner.refresh(target, in: old, home: home)
        #expect(limited.state == .failed && limited.eventCounts == [.resourceLimit: 1])
        let cancelled = scanner.refresh(target, in: old, home: home) { _ in scanner.cancel() }
        #expect(cancelled.state == .cancelled)
        #expect(old.entryCount == 2 && old.logicalSize(0) == 1)
    }
}

@Test func accountRefresh() throws {
    func script(_ id: UInt32) -> Script {
        var fs = Script()
        fs.add("/fixture", Item(2, account: 0))
        fs.add("/fixture/sub", Item(3, account: 501))
        fs.add("/fixture/sub/a.bin", Item(4, bytes: 10, allocated: 8192, account: id))
        fs.add("/fixture/b.txt", Item(5, bytes: 11, account: 501))
        fs.add("/fixture/c.bin", Item(6, bytes: 12))
        return fs
    }
    let before = script(502), after = script(501)
    let tree = before.scan("/fixture", home: home)
    #expect(tree.state == .complete && tree.accountID(0) == 0)
    #expect(tree.accounts.map(\.id) == [502, 501, AccountTotal.unknown])
    #expect(tree.containsOtherAccount(0, than: 501))
    let unknown = try #require(tree.find("c.bin"))
    #expect(tree.accountID(unknown) == nil && tree.isComplete(unknown).allocation && tree.isComplete(unknown).logical)
    #expect(!before.trace.calls.contains { $0.op == .lookup && $0.path.hasSuffix(".bin") })
    let scanner = ScanCore.Scanner(fs: after, workers: 1, resultSlots: nil)
    let result = scanner.refresh(try #require(tree.find("sub")), in: tree, home: home)
    try compare(result, script(501).scan("/fixture", home: home))
    #expect(!result.containsOtherAccount(0, than: 501))
    #expect(result.accounts.first?.names == 2 && result.accounts.first?.allocated == 12288)
    #expect(result.accounts.first?.logical == 21)
    for snapshot in [tree, result] {
        #expect(snapshot.accounts.reduce(0) { $0 + $1.names } == snapshot.fileCount)
        #expect(snapshot.accounts.reduce(0) { $0 + $1.allocated } == snapshot.types.reduce(0) { $0 + $1.allocated })
        #expect(snapshot.accounts.reduce(0) { $0 + $1.logical } == snapshot.types.reduce(0) { $0 + $1.logical })
    }
}

@Test func manyAccounts() throws {
    var fs = Script()
    fs.add("/fixture", Item(2))
    for uid: UInt32 in 501...800 { fs.add("/fixture/\(uid)", Item(UInt64(uid), bytes: 1, account: uid)) }
    let tree = fs.scan("/fixture")
    #expect(tree.accounts.map(\.id) == Array(501...800))
    let last = try #require(tree.find("800"))
    #expect(tree.accountID(last) == 800)
}

@Test func diskAccountsAndSharedNames() throws {
    let fixture = try Fixture()
    try fixture.file("a.bin", 8192)
    try fixture.link("a.bin", "b.txt")
    let tree = fixture.scan()
    #expect(tree.nodes.allSatisfy { tree.accountID($0) == getuid() })
    let total = try #require(tree.accounts.first)
    #expect(tree.accounts.count == 1 && total.names == 2 && total.id == getuid())
    #expect(total.allocated == tree.rawAllocation(1) && total.logical == 16384)
}
