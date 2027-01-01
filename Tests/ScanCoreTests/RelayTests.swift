// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Dispatch
import class Foundation.FileHandle
import class Foundation.Process
import class Foundation.Thread
import struct Foundation.URL
import Testing
@testable import ScanCore

func sockets() -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    return (pair[0], pair[1])
}

/// Sends on a thread of its own, as the helper would, and reads the other end.
func transfer<T>(_ tree: Tree, read: (Int32) throws -> T) rethrows -> T {
    let (writer, reader) = sockets(), done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let sent = Relay.send(tree, to: writer)
        close(writer)
        #expect(sent)
        done.signal()
    }
    defer { close(reader); done.wait() }
    return try read(reader)
}

func startupDisk() -> Script {
    var fs = Script()
    fs.add("/System", Item(2))
    fs.add("/System/Volumes", Item(3))
    fs.add("/System/Volumes/Data", Item(4, 2))
    return fs
}

private func synthetic(_ count: Int, depth: Bool = false, settle: Bool = true) -> Tree {
    let t = Tree()
    t.rootPath = "/"
    t.volumes = [1]
    for i in 0...count {
        let file = i > 0 && !depth
        let name = i == 0 ? "" : depth ? "a" : "item-\(i).bin"
        Array(name.utf8).withUnsafeBytes {
            _ = t.append(name: $0, parent: i == 0 ? Tree.none : depth ? UInt32(i - 1) : 0,
                         flags: NodeFlags(kind: file ? .file : .directory, volume: 0), fileID: UInt64(i + 1),
                         allocated: file ? 4096 : 0, logical: file ? 500 : 0, modified: 42, account: 501)
        }
    }
    if settle { t.settle() }
    t.state = .complete
    return t
}

/// Everything the app reads from a tree.
func expectSame(_ a: Tree, _ b: Tree) {
    #expect(a.nodes == b.nodes && a.volumes == b.volumes && a.rootPath == b.rootPath && a.state == b.state)
    guard a.nodes == b.nodes else { return }
    #expect(a.accounts == b.accounts && a.owners == b.owners && a.linkCounts == b.linkCounts)
    #expect(a.eventCounts == b.eventCounts && a.omitted == b.omitted)
    #expect(String(reflecting: a.events) == String(reflecting: b.events))
    #expect(String(reflecting: a.types) == String(reflecting: b.types))
    #expect(a.onlineBytes == b.onlineBytes && a.onlineComplete == b.onlineComplete)
    let different = a.nodes.first { id in
        !(a.parent[id] == b.parent[id] && a.name(id).elementsEqual(b.name(id)) && a.identity(id) == b.identity(id)
            && a.flags[id] == b.flags[id] && a.modified(id) == b.modified(id) && a.accountID(id) == b.accountID(id)
            && a.allocation(id) == b.allocation(id) && a.logicalSize(id) == b.logicalSize(id)
            && a.subfolderCount(id) == b.subfolderCount(id) && a.children(of: id).elementsEqual(b.children(of: id))
            && a.containsOtherAccount(id, than: 501) == b.containsOtherAccount(id, than: 501))
    }
    #expect(different == nil)
}

@Suite struct RelayTests {
    @Test func entryChecks() throws {
        let path = "/private/tmp/dirstatmac.Abc123/scan", valid = ["helper", path, "501", "77", "9"]
        func check(_ args: [String], policy: Bool = true, readback: Bool = true,
                   euid: uid_t = 0, peer: Helper.Recipient? = .init(uid: 501, pid: 77, version: 9), connected: Bool = true) -> [String] {
            var calls = [String]()
            let (writer, reader) = sockets()
            defer { close(writer); close(reader) }
            _ = Helper.authorize(policy: { calls.append("policy"); return policy },
                                 readback: { calls.append("read"); return readback },
                                 arguments: { calls.append("args"); return args },
                                 effective: { calls.append("uid"); return euid },
                                 connect: { _ in calls.append("connect"); return connected ? dup(writer) : -1 },
                                 peer: { _ in calls.append("peer"); return peer },
                                 run: { _ in calls.append("scan") })
            return calls
        }
        let start = ["policy", "read", "args"], connected = start + ["uid", "connect", "peer"]
        #expect(check(valid, policy: false) == ["policy"])
        #expect(check(valid, readback: false) == ["policy", "read"])
        #expect(check(valid, euid: 501) == start + ["uid"])
        #expect(check(valid, connected: false) == start + ["uid", "connect"])
        #expect(check(valid, peer: nil) == connected)
        #expect(check(valid, peer: .init(uid: 502, pid: 77, version: 9)) == connected)
        #expect(check(valid, peer: .init(uid: 501, pid: 78, version: 9)) == connected)
        #expect(check(valid, peer: .init(uid: 501, pid: 77, version: 10)) == connected)
        #expect(check(valid) == connected + ["scan"])
        for args in [[], ["helper", path], ["helper", path, "501"], valid.dropLast(), valid + ["/"], valid + ["export"]] {
            #expect(check(args) == start)
        }
        for bad in ["0", "-1", "+1", "0501", "", " 501", "4294967295", "4294967296", "501\n"] {
            #expect(check(["helper", path, bad, "77", "9"]) == start)
        }
        for bad in ["0", "1", "-5", "077", "", "7 7", "99999999999"] { #expect(check(["helper", path, "501", bad, "9"]) == start) }
        for bad in ["-1", "09", "", "9 ", "4294967296"] { #expect(check(["helper", path, "501", "77", bad]) == start) }
        for bad in ["/", path + "/..", String(repeating: "x", count: 120), "/tmp/a", " /'\n$", "/private/tmp/dirstatmac.abc/../scan"] {
            #expect(check(["helper", bad, "501", "77", "9"]) == start)
        }
        let (a, b) = sockets()
        defer { close(a); close(b) }
        let own = Helper.recipient(a)
        #expect(Helper.recipient(-1) == nil && own?.uid == getuid() && own?.pid == getpid())
        // Another process at the far end must be recognised as someone else.
        let child = Process(), (near, far) = sockets(), handle = FileHandle(fileDescriptor: far, closeOnDealloc: true)
        defer { close(near) }
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "echo; read wait"]
        child.standardInput = handle
        child.standardOutput = handle
        try child.run()
        try handle.close()
        var byte: UInt8 = 0
        #expect(read(near, &byte, 1) == 1)
        let other = Helper.recipient(near)
        #expect(other?.uid == getuid() && other?.pid == child.processIdentifier && other?.version != own?.version)
        #expect(write(near, "\n", 1) == 1)
        child.waitUntilExit()
        #expect(!Relay.send(Tree(policyFailure: EPERM), to: a))
        var fs = startupDisk()
        fs.policy = EPERM
        let failed = fs.scan("/", workers: 2)
        #expect(failed.state == .failed && fs.trace.calls.allSatisfy { $0.op == .policy })
    }

    @Test func scriptRoundTrip() throws {
        var fs = startupDisk()
        var remote = Item(5, 2, bytes: 99, allocated: 0, account: 501)
        remote.flags = datalessFlag
        fs.add("/System/Volumes/Data/remote.txt", remote)
        var missing = Item(6, bytes: 1)
        missing.missing = [.allocation, .fileID, .links, .flags]
        fs.add("/unknown", missing)
        var skip = Item(7)
        skip.mount = 1
        fs.add("/other", skip)
        fs.add("/A.txt", Item(8, bytes: 10, account: 501))
        fs.add("/B.TXT", Item(8, bytes: 10, account: 502))
        let t = fs.scan("/")
        try #require(t.nodes.count == 9 && t.state == .partial)
        let a = try #require(t.nodes.first { t.path($0) == "/A.txt" })
        let b = try #require(t.nodes.first { t.path($0) == "/B.TXT" })
        // Script emits one link and no mtime. Supply the remaining observations explicitly.
        let raw = Tree()
        raw.rootPath = "/"
        raw.volumes = t.volumes
        var types = [UInt32](repeating: Tree.none, count: t.types.count)
        for id in t.nodes { _ = t.copyNode(id, parent: t.parent[id], into: raw, types: &types) }
        raw.linkCounts[a] = 3
        raw.modified[b] = .max
        raw.nameOffset[b] = [UInt8(255), 10, 46, 84, 88, 84].withUnsafeBytes { raw.names.append($0)! }
        t.copyEvents(into: raw, map: Array(t.nodes))
        raw.record(Event(node: 0, name: [255], stage: .entry, code: .denied, errno: EPERM))
        raw.settle()
        raw.state = .partial
        let copy = try transfer(raw) { try Relay.receive(from: $0) { _ in } }
        expectSame(raw, copy)
        let left = raw.owned(by: 501), right = copy.owned(by: 501)
        #expect(left.original == right.original)
        expectSame(left.tree, right.tree)
    }

    #if !DEBUG
    @Test func million() throws {
        let tree = synthetic(1_000_000)
        let size = transfer(tree) { fd in
            var bytes = [UInt8](repeating: 0, count: 65536), size = 0
            while true {
                let n = recv(fd, &bytes, 65536, 0)
                if n <= 0 { return size }
                size += n
            }
        }
        let start = ContinuousClock.now
        let received = try transfer(tree) { try Relay.receive(from: $0) { _ in } }
        let time = start.duration(to: .now)
        print("Relay million: \(size) bytes, \(time) send + receive")
        #expect(size == 60_888_973)
        #expect(received.entryCount == 1_000_000 && received.allocation(0) == 4_096_000_000)
    }
    #endif
}

extension RelayTests {
    @Test func progressAndDisconnect() throws {
        let (a, b) = sockets()
        defer { close(a) }
        #expect(Relay.send(Progress(entries: 1, provisionalBytes: .max), to: a))
        #expect(Relay.send(synthetic(1), to: a))
        var updates = [Progress]()
        _ = try Relay.receive(from: b) { updates.append($0) }
        #expect(updates.count == 1 && updates.first?.entries == 1 && updates.first?.provisionalBytes == .max)
        close(b)
        #expect(!Relay.send(Progress(), to: a))
        let (c, d) = sockets()
        close(c)
        defer { close(d) }
        #expect(!Relay.send(synthetic(1), to: d))
    }

    @Test func detailCapAndOverflow() throws {
        var fs = startupDisk()
        fs.add("/a", Item(5, bytes: .max, allocated: .max))
        fs.add("/b", Item(6, bytes: 1, allocated: 1))
        fs.children["/"]! += (0..<65_538).map { i in
            var bad = Item(UInt64(i + 10))
            bad.error = EACCES
            return ("bad\(i)", bad)
        }
        let original = fs.scan("/")
        #expect(original.events.count == 65_536 && original.eventCounts[.overflow] == 2)
        #expect(original.omitted.values.reduce(0, +) == 4)
        let copy = try transfer(original) { try Relay.receive(from: $0) { _ in } }
        #expect(copy.eventCounts == original.eventCounts && copy.omitted == original.omitted)
        #expect(copy.events.count == 65_536 && copy.events.last?.name == original.events.last?.name)
        #expect(copy.allocation(0) == nil && copy.logicalSize(0) == nil)
    }

    @Test func malformed() throws {
        func encoded(_ t: Tree) -> [UInt8] {
            transfer(t) { fd in
                var bytes = [UInt8](repeating: 0, count: 4096)
                let n = recv(fd, &bytes, 4096, MSG_WAITALL)
                return Array(bytes.prefix(n))
            }
        }
        func reject(_ bytes: [UInt8]) {
            let (a, b) = sockets()
            defer { close(a); close(b) }
            bytes.withUnsafeBytes { p in
                if !p.isEmpty { #expect(send(a, p.baseAddress!, p.count, MSG_NOSIGNAL) == p.count) }
            }
            shutdown(a, SHUT_WR)
            #expect(throws: RelayError.self) { try Relay.receive(from: b) { _ in } }
        }
        let bytes = encoded(synthetic(2))
        for end in bytes.indices { reject(Array(bytes.prefix(end))) }
        reject(bytes + bytes.suffix(14))
        reject(bytes + [0])
        // 17-byte header, root, then two 46-byte nodes with 10-byte names.
        let first = 17 + 46, second = first + 56
        for (offset, value) in [(3, 2), (4, 0), (7, 255), (8, 3), (17, 0), (21, 1),
                                (first, 1), (first + 4, 7), (first + 6, 128), (first + 7, 1),
                                (first + 45, 255), (first + 46, 0), (first + 47, 47), (second, 1),
                                (bytes.count - 14, 3), (bytes.count - 1, 1)] {
            var bad = bytes
            bad[offset] = UInt8(value)
            reject(bad)
        }
        let event = synthetic(1)
        event.record(Event(node: 0, stage: .entry, code: .denied))
        event.state = .partial
        let detail = encoded(event)
        for index in [1, 5, 6, 10, 11] {
            var bad = detail
            bad[second + index] = 255
            reject(bad)
        }
        #expect(throws: RelayError.tooLarge) {
            try transfer(synthetic(1025, depth: true)) { try Relay.receive(from: $0) { _ in } }
        }
    }

    /// After Scan Everyone's Files, one folder can be read again as the signed-in user.
    @Test func refreshAfterRelay() throws {
        var fs = startupDisk()
        for (i, path) in ["/Users", "/Users/me", "/Users/me/box", "/Users/me/box/sub", "/Users/me/box/sub/locked"].enumerated() { fs.add(path, Item(UInt64(i + 10))) }
        for (i, path) in ["/Users/me/box/sub/a", "/Users/me/box/sub/b"].enumerated() { fs.add(path, Item(UInt64(i + 20), bytes: 5)) }
        fs.errors[Call(.open, "/Users/me/box/sub/locked")] = EACCES
        let old = try transfer(fs.scan("/", home: "/private/var/root")) { try Relay.receive(from: $0) { _ in } }
        let box = try #require(old.find("Users/me/box"))
        #expect(old.eventCounts == [.denied: 1])
        func refresh(_ fs: Script) -> Tree {
            var fs = fs
            // Errors are set for the first call, so each reading starts a new record.
            fs.trace = Trace()
            return ScanCore.Scanner(fs: fs, resultSlots: 1).refresh(box, in: old, home: "/Users/me")
        }

        var moved = fs
        moved.children["/Users/me/box/sub"]!.removeAll { $0.0 == "a" }
        let result = refresh(moved)
        #expect(result.state == .partial && result.find("Users/me/box/sub/a") == nil && result.find("Users/me/box/sub/b") != nil)
        #expect(!result.losesDetail(from: old))
        // The same number of refusals, but one now hides a whole folder.
        var hidden = fs
        hidden.errors[Call(.open, "/Users/me/box/sub")] = EACCES
        #expect(refresh(hidden).eventCounts == old.eventCounts && refresh(hidden).losesDetail(from: old))
        // One unreadable name before and one after, in the same folder, but the second hides a measured folder.
        var first = fs, lost = Item(30, bytes: 5)
        lost.error = EIO
        first.add("/Users/me/box/sub/big", Item(31))
        first.add("/Users/me/box/sub/big/file", Item(32, bytes: 9))
        var second = first, rotated = first
        first.trace = Trace()
        first.add("/Users/me/box/sub/tmp", lost)
        var big = Item(31)
        big.error = EIO
        second.children["/Users/me/box/sub"]!.removeAll { $0.0 == "big" }
        second.children["/Users/me/box/sub"]!.append(("big", big))
        let earlier = try transfer(first.scan("/", home: "/private/var/root")) { try Relay.receive(from: $0) { _ in } }
        second.trace = Trace()
        let later = ScanCore.Scanner(fs: second, resultSlots: 1).refresh(try #require(earlier.find("Users/me/box")), in: earlier, home: "/Users/me")
        #expect(earlier.find("Users/me/box/sub/big/file") != nil && later.find("Users/me/box/sub/big") == nil)
        #expect(later.state == .partial && later.events.count == earlier.events.count && later.losesDetail(from: earlier))
        // The refused folder gets a new name, and a measured folder takes its old one and is refused too.
        rotated.trace = Trace()
        let whole = try transfer(rotated.scan("/", home: "/private/var/root")) { try Relay.receive(from: $0) { _ in } }
        #expect(whole.eventCounts == [.denied: 1] && whole.find("Users/me/box/sub/big/file") != nil)
        rotated.children["/Users/me/box/sub"]!.removeAll { ["big", "locked"].contains($0.0) }
        for (name, id) in [("c", 14), ("locked", 31)] {
            rotated.add("/Users/me/box/sub/" + name, Item(UInt64(id)))
            rotated.errors[Call(.open, "/Users/me/box/sub/" + name)] = EACCES
        }
        rotated.trace = Trace()
        let turned = ScanCore.Scanner(fs: rotated, resultSlots: 1).refresh(try #require(whole.find("Users/me/box")), in: whole, home: "/Users/me")
        #expect(turned.find("Users/me/box/sub/c") != nil && turned.find("Users/me/box/sub/locked/file") == nil && turned.losesDetail(from: whole))
        // A renamed folder with the same refused folder inside is no loss.
        var renamed = fs
        renamed.children["/Users/me/box"] = [("other", Item(13))]
        for (name, item) in fs.children["/Users/me/box/sub"]! { renamed.add("/Users/me/box/other/" + name, item) }
        renamed.objects["/Users/me/box/other"] = Item(13)
        renamed.errors[Call(.open, "/Users/me/box/other/locked")] = EACCES
        let moved2 = refresh(renamed)
        #expect(moved2.find("Users/me/box/other/b") != nil && !moved2.losesDetail(from: old))
        // Sizes without flags no longer say whether a file is stored online only.
        var plain = moved, bare = Item(21, bytes: 5)
        bare.missing = .flags
        plain.children["/Users/me/box/sub"]!.removeAll { $0.0 == "b" }
        plain.children["/Users/me/box/sub"]!.append(("b", bare))
        #expect(refresh(plain).losesDetail(from: old))
        // A gap that is not about permission counts too.
        var broken = moved
        broken.errors[Call(.open, "/Users/me/box/sub/locked")] = nil
        broken.errors[Call(.list, "/Users/me/box/sub")] = EIO
        #expect(refresh(broken).losesDetail(from: old))
    }

    @Test func blockedWorkerExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets(), fs = startupDisk()
            guard Helper.watch(a) else { _exit(2) }
            let call = Call(.list, "/")
            fs.trace.hold(call)
            DispatchQueue.global().async {
                guard fs.trace.wait(call) else { _exit(3) }
                close(b)
            }
            _ = ScanCore.Scanner(fs: fs, workers: 1, resultSlots: 1).scan("/", home: "/absent")
            _exit(4)
        }
    }

    @Test func stoppedReaderExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, _) = sockets()
            guard Helper.watch(a) else { _exit(2) }
            alarm(35)
            let t = synthetic(20_000)
            let start = ContinuousClock.now
            guard !Relay.send(t, to: a), start.duration(to: .now) >= .seconds(29),
                  start.duration(to: .now) < .seconds(32) else { _exit(3) }
            _exit(1)
        }
    }

    @Test func duringTransferExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets()
            guard Helper.watch(a) else { _exit(2) }
            alarm(5)
            DispatchQueue.global().async {
                var byte: UInt8 = 0
                guard recv(b, &byte, 1, 0) == 1 else { _exit(3) }
                close(b)
            }
            _ = Relay.send(synthetic(20_000), to: a)
            pause()
        }
    }
}

extension RelayTests {
    @Test func processPolicy() async {
        await #expect(processExitsWith: .success) {
            guard forbidDownloads(wholeProcess: true) == 0,
                  getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF else { _exit(2) }
            _exit(0)
        }
    }

    @Test func startupExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets()
            close(b)
            guard Helper.watch(a) else { _exit(2) }
            alarm(3)
            pause()
        }
    }

    @Test func fullSlotExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets(), exchange = Exchange(slots: 1, workers: 1)
            guard Helper.watch(a) else { _exit(2) }
            alarm(3)
            var batch = Batch()
            batch.close(0)
            guard exchange.publish(&batch) else { _exit(3) }
            batch.close(1)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { close(b) }
            _ = exchange.publish(&batch)
            _exit(4)
        }
    }

    @Test func settlementExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets()
            guard Helper.watch(a) else { _exit(2) }
            alarm(5)
            let tree = synthetic(300_000, settle: false)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1)) { close(b) }
            tree.settle()
            pause()
        }
    }

    @Test func afterTerminalExit() async {
        await #expect(processExitsWith: .exitCode(1)) {
            let (a, b) = sockets()
            guard Helper.watch(a) else { _exit(2) }
            alarm(3)
            guard Relay.send(synthetic(1), to: a),
                  (try? Relay.receive(from: b) { _ in })?.entryCount == 1 else { _exit(3) }
            close(b)
            pause()
        }
    }
}

extension RelayTests {
    /// What the app asks for arrives whole, and a folder read again elsewhere is the same as one read again here.
    @Test func ordersOverTheSocket() throws {
        var fs = startupDisk()
        for (i, path) in ["/Users", "/Users/me", "/Users/me/box"].enumerated() { fs.add(path, Item(UInt64(i + 10))) }
        fs.add("/Users/me/box/a", Item(20, bytes: 5))
        let old = fs.scan("/", home: ""), box = try #require(old.find("Users/me/box"))
        func ask(_ order: Relay.Order) throws -> Relay.Order {
            let (app, copy) = sockets(), sent = DispatchSemaphore(value: 0)
            Thread.detachNewThread { #expect(Relay.send(order, to: app)); sent.signal() }
            defer { sent.wait(); close(app); close(copy) }
            return try Relay.order(from: copy)
        }
        let whole = try ask(Relay.Order("/Volumes/é x")), top = try ask(Relay.Order(refreshing: 0, in: old))
        #expect(whole.path == "/Volumes/é x" && whole.tree == nil && top.path == "/" && top.tree == nil)
        let part = try ask(Relay.Order(refreshing: box, in: old))
        #expect(part.folder == box && part.path == "/")
        expectSame(try #require(part.tree), old)
        let (app, copy) = sockets()
        defer { close(copy) }
        #expect(!Relay.send(Relay.Order("relative"), to: app) && !Relay.send(Relay.Order("/a\0b"), to: app))
        // A file is no folder to read again.
        #expect(Relay.send(Relay.Order(refreshing: try #require(old.find("Users/me/box/a")), in: old), to: app))
        #expect(throws: RelayError.self) { try Relay.order(from: copy) }
        close(app)
        #expect(throws: RelayError.self) { try Relay.order(from: copy) }
    }

    /// The copy that stays starts one job per request, and ends at the first thing it does not understand or when the app goes.
    @Test func attending() throws {
        let path = "/private/tmp/dirstatmac.Abc123/scan"
        func attend(_ send: (Int32) -> Void) -> [String] {
            let (app, copy) = sockets()
            defer { close(copy) }
            #expect(Helper.isAlive(app))
            send(app)
            close(app)
            var started = [String]()
            Helper.attend(copy) { started.append("\($0) \($1)"); return true }
            return started
        }
        #expect(attend { _ in } == [])
        #expect(attend { _ = Helper.order(.scan, at: path, over: $0) && Helper.order(.trash, at: path, over: $0) } == ["scan \(path)", "trash \(path)"])
        #expect(attend { _ = Helper.order(.scan, at: "/tmp/other", over: $0) } == [])
        for bad in [[UInt8(9)] + path.utf8, [1] + [UInt8](repeating: 47, count: path.utf8.count)] {
            #expect(attend { _ = Darwin.send($0, bad, bad.count, 0); _ = Helper.order(.scan, at: path, over: $0) } == [])
        }
        // The connection is made without blocking, and orders come whenever the app has one. In between, the copy waits.
        let (late, waiting) = sockets(), ended = DispatchSemaphore(value: 0)
        #expect(fcntl(waiting, F_SETFL, O_NONBLOCK) == 0)
        nonisolated(unsafe) var jobs = 0
        Thread.detachNewThread { Helper.attend(waiting) { _, _ in jobs += 1; return true }; ended.signal() }
        for _ in 0..<2 {
            #expect(ended.wait(timeout: .now() + 0.1) == .timedOut)
            #expect(Helper.isAlive(late) && Helper.order(.scan, at: path, over: late))
        }
        #expect(ended.wait(timeout: .now() + 0.1) == .timedOut)
        close(late)
        ended.wait()
        close(waiting)
        #expect(jobs == 2)
        let (app, copy) = sockets()
        close(copy)
        #expect(!Helper.isAlive(app) && !Helper.order(.scan, at: path, over: app))
        close(app)
    }

    /// Details that no longer fit are only counted. Reading a folder again can free room without bringing them back.
    @Test func countedWithoutAFullList() throws {
        let tree = synthetic(3, settle: false)
        tree.record(Event(node: 0, stage: .list, code: .denied))
        tree.flags[0].insert(.partial)
        tree.recordOmitted(.denied, in: 0, count: 4)
        tree.settle()
        tree.state = .partial
        let copy = try transfer(tree) { try Relay.receive(from: $0) { _ in } }
        #expect(copy.eventCounts == tree.eventCounts && copy.omitted == tree.omitted && copy.events.count == tree.events.count)
    }
}
