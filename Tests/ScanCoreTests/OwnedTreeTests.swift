// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Testing
@testable import ScanCore

@Suite(.serialized) struct OwnedTreeTests {
    @Test func partition() throws {
        var fs = Script()
        fs.add("/r", Item(2, account: 0))
        fs.add("/r/other", Item(3, account: 501))
        fs.add("/r/other/b.txt", Item(4, bytes: 11, account: 502))
        fs.add("/r/empty", Item(5, account: 501))
        fs.add("/r/shared", Item(6, account: 502))
        var online = Item(7, bytes: 12, allocated: 0, account: 501)
        online.flags = datalessFlag
        fs.add("/r/shared/a.bin", online)
        fs.add("/r/shared/deep", Item(8, account: 502))
        fs.add("/r/shared/deep/c.dat", Item(9, bytes: 13))
        let full = fs.scan("/r"), calls = fs.trace.calls
        #expect(full.state == .complete && full.accounts.count == 3)
        var bytes: UInt64 = 0, logical: UInt64 = 0, names = 0
        for account in full.accounts {
            let view = full.owned(by: account.id), tree = view.tree
            #expect(tree.accounts == [account])
            #expect(tree.allocation(0) == account.allocated && tree.logicalSize(0) == account.logical)
            #expect(tree.fileCount == account.names && tree.types.count == 1)
            bytes += try #require(tree.allocation(0))
            logical += try #require(tree.logicalSize(0))
            names += tree.fileCount
            #expect(view.original.count == tree.nodes.count)
            for node in tree.nodes {
                let source = view.original[Int(node)]
                #expect(tree.path(node) == full.path(source) && tree.identity(node) == full.identity(source))
                #expect(tree.accountID(node) == full.accountID(source))
            }
        }
        #expect(bytes == full.allocation(0) && logical == full.logicalSize(0) && names == full.fileCount)
        let mine = full.owned(by: 501).tree
        #expect(mine.find("other") == nil && mine.find("empty") != nil && mine.find("shared/deep") == nil)
        #expect(mine.onlineBytes == 12 && mine.types.first?.suffix == Array("bin".utf8))
        let shared = try #require(mine.find("shared"))
        #expect(!mine.isComplete(shared).allocation && !mine.isComplete(0).logical && !mine.onlineComplete)
        let nobody = full.owned(by: 999)
        #expect(nobody.original == [0] && nobody.tree.allocation(0) == 0 && !nobody.tree.isComplete(0).allocation)
        #expect(fs.trace.calls == calls && full.isComplete(0).allocation)
    }

    @Test func unreadable() throws {
        var fs = Script()
        fs.add("/r", Item(2))
        fs.add("/r/sub", Item(3, account: 502))
        fs.add("/r/sub/a", Item(4, bytes: 5, account: 501))
        fs.add("/r/sub/hidden", Item(5, account: 502))
        fs.add("/r/sub/hidden/private", Item(6, account: 502))
        fs.errors[Call(.open, "/r/sub/hidden/private")] = EACCES
        let full = fs.scan("/r")
        let mine = full.owned(by: 501).tree, theirs = full.owned(by: 502).tree
        let sub = try #require(mine.find("sub"))
        #expect(mine.find("sub/hidden") == nil && mine.logicalSize(sub) == 5)
        #expect(!mine.isComplete(sub).logical && !mine.isComplete(0).allocation)
        let blocked = try #require(theirs.find("sub/hidden/private"))
        #expect(theirs.events.first?.node == blocked && theirs.allocation(blocked) == nil)
        #expect(theirs.fileCount == 0 && !theirs.isComplete(0).logical)
    }

    @Test func sharedNames() throws {
        let fixture = try Fixture()
        try fixture.file("a.bin", 8192)
        try fixture.link("a.bin", "sub/b.txt")
        try fixture.link("a.bin", "c.txt")
        let full = fixture.scan()
        let tree = full.owned(by: getuid()).tree
        #expect(tree.rows == full.rows && tree.accounts == full.accounts)
        #expect(tree.fileCount == 3 && tree.owners.count == 3 && tree.logicalSize(0) == 24576)
        #expect(full.owned(by: getuid() + 1).original == [0])
    }

    @Test func differentOwnersAcrossNames() {
        let full = Tree()
        full.volumes = [1]
        full.state = .complete
        for (i, name) in ["", "a", "b", "c", "d"].enumerated() {
            let node = Array(name.utf8).withUnsafeBytes {
                full.append(name: $0, parent: i == 0 ? Tree.none : 0,
                            flags: NodeFlags(kind: i == 0 ? .directory : .file, volume: 0),
                            fileID: i == 0 ? 1 : 2, allocated: i == 0 ? 0 : 4096, logical: 0,
                            modified: 0, account: i <= 2 ? 501 : nil)!
            }
            if i > 0 { full.linkCounts[node] = 4 }
        }
        full.settle()
        for total in full.accounts {
            let view = full.owned(by: total.id)
            #expect(view.tree.accounts == [total] && view.tree.allocation(0) == total.allocated)
            #expect(view.tree.hasUnseenNames(1))
        }
    }

    #if !DEBUG
    @Test func millionEntries() { measure(100) }
    @Test func millionHalf() { measure(50) }
    @Test func millionMost() { measure(99) }

    private func measure(_ percent: Int) {
        let full = Tree()
        full.volumes = [1]
        full.state = .complete
        for i in 0...1_000_000 {
            let directory = i % 100 == 0
            Array("file-\(i).bin".utf8).withUnsafeBytes { name in
                _ = full.append(name: name, parent: i == 0 ? Tree.none : NodeID(directory ? 0 : i - i % 100),
                                flags: NodeFlags(kind: directory ? .directory : .file, volume: 0),
                                fileID: UInt64(i), allocated: directory ? 0 : 4096, logical: directory ? 0 : 42,
                                modified: 0, account: i % 100 < percent ? 501 : 502)
            }
        }
        full.settle()
        func peak() -> Int {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return usage.ru_maxrss
        }
        let before = peak(), start = ContinuousClock.now
        let view = full.owned(by: 501)
        let elapsed = start.duration(to: .now)
        print("million entries \(percent)%: \(elapsed), peak RSS increase \(peak() - before) bytes")
        #expect(view.original.count == 10_000 * percent + 1)
        #expect(view.tree.accounts == full.accounts.filter { $0.id == 501 })
    }
    #endif
}
