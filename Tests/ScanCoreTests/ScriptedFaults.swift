// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Testing
@testable import ScanCore

private let root = "/test", box = root + "/box"
private func fixture(_ missing: Missing = [], error: Int32 = 0) -> Script {
    var fs = Script()
    fs.add(root, Item(2))
    fs.add(root + "/keep", Item(3, bytes: 3))
    fs.add(box, Item(4))
    var item = Item(5, bytes: 5, allocated: 8192)
    item.missing = missing
    item.error = error
    fs.add(box + "/item", item)
    return fs
}

private func partial(_ tree: Tree, _ code: Code, _ stage: Stage, a: UInt64 = 4096, l: UInt64 = 3) {
    #expect(tree.state == .partial && tree.eventCounts == [code: 1])
    #expect(tree.events.first?.stage == stage)
    #expect(tree.allocation(0) == a && tree.logicalSize(0) == l)
    #expect(!tree.isComplete(0).allocation && !tree.isComplete(0).logical)
}

@Suite struct ScriptedFaults {
    @Test(arguments: [1, 8]) func policyBarrier(workers: Int) {
        var fs = fixture()
        fs.policy = EPERM
        for tree in [Tree(policyFailure: EACCES), fs.scan(root, workers: workers)] {
            #expect(tree.state == .failed && tree.isEmpty && tree.eventCounts == [.policy: 1])
            #expect(tree.events.first?.stage == .policy)
        }
        #expect(fs.trace.calls.count == workers && fs.trace.calls.allSatisfy { $0.op == .policy })
    }

    @Test(arguments: [1, 8]) func errors(workers: Int) {
        var denied = fixture()
        denied.errors[Call(.lookup, root)] = EACCES
        let failed = denied.scan(root, workers: workers)
        #expect(failed.isEmpty && failed.state == .failed && failed.eventCounts == [.denied: 1])
        #expect(denied.trace.untouched([root]))
        let cases: [(Op, Int32, Code, Stage)] = [
            (.open, EACCES, .denied, .open), (.open, EPERM, .denied, .open),
            (.open, EMFILE, .resourceLimit, .open), (.lookup, ENOENT, .vanished, .lookup),
            (.list, ENOTCONN, .disconnected, .list), (.list, EIO, .io, .list),
            (.list, ENOTSUP, .io, .list)
        ]
        for (op, number, code, stage) in cases {
            var fs = fixture()
            fs.errors[Call(op, box)] = number
            let tree = fs.scan(root, workers: workers)
            partial(tree, code, stage)
            #expect(tree.events.first?.errno == number && tree.find("box").map(tree.allocation) == .some(nil))
        }
        for number in [EACCES, ENOENT, EIO] {
            let tree = fixture(error: number).scan(root, workers: workers)
            partial(tree, Code(errno: number), .entry)
            #expect(tree.events.first?.name == Array("item".utf8) && tree.events.first?.errno == number)
        }
    }

    @Test func repeatedDisconnects() {
        var fs = fixture()
        for i in 0..<11 {
            let path = root + "/extra\(i)"
            fs.add(path, Item(UInt64(10 + i)))
            fs.errors[Call(.list, path)] = ENOTCONN
        }
        let tree = fs.scan(root, workers: 8)
        #expect(tree.eventCounts == [.disconnected: 11] && Set(tree.events.map(\.node)).count == 11)
        #expect(tree.allocation(0) == 12288 && tree.logicalSize(0) == 8)
    }

    @Test func descriptorAndPreflight() {
        for op in [Op.lookup, .identity] {
            for missing: Missing in [.type, .fileID, .flags, []] {
                var fs = fixture(), info = Item(4)
                info.missing = missing
                if missing.isEmpty { info.volume += 1 << 32 }
                fs.replacements[Call(op, box)] = info
                let code: Code = missing.isEmpty ? (op == .lookup ? .volumeExcluded : .changed) : .missingMetadata
                partial(fs.scan(root), code, op == .lookup ? .lookup : .identity)
                #expect(!fs.trace.calls.contains(Call(.list, box)))
                #expect(fs.trace.calls.contains(Call(.open, box)) == (op == .identity))
            }
        }
        var fs = fixture()
        fs.objects[box]!.flags = datalessFlag
        partial(fs.scan(root), .datalessDir, .lookup)
        #expect(fs.trace.untouched([box]))
    }

    @Test func missingFields() {
        for missing: Missing in [.fileID, .allocation, .logical, [.allocation, .logical], .links, .flags] {
            let tree = fixture(missing).scan(root)
            let a = missing.isDisjoint(with: [.allocation, .fileID]), l = !missing.contains(.logical)
            #expect(tree.state == .partial && tree.eventCounts == [.missingMetadata: 1])
            #expect(tree.events.first?.fields == missing.names && tree.events.first?.stage == .entry)
            #expect(tree.allocation(0) == (a ? 12288 : 4096) && tree.logicalSize(0) == (l ? 8 : 3))
            #expect(tree.isComplete(0).allocation == a && tree.isComplete(0).logical == l)
            #expect(tree.onlineComplete == (missing != .flags))
        }
    }

    @Test func invalidRecords() {
        let valid = Item(9, bytes: 5).record("name")
        for offset in [0, 4, 24, valid.count - 1] {
            var bytes = valid, fs = fixture()
            bytes[offset] = 255
            fs.malformed[box] = bytes
            let tree = fs.scan(root)
            #expect(tree.events.count == 1, "invalid field at offset \(offset)")
            partial(tree, .invalidRecord, .list)
        }
        for length: UInt32 in [0, 8, 65537] {
            var fs = fixture()
            fs.malformed[box] = withUnsafeBytes(of: length) { Array($0) }
            let tree = fs.scan(root)
            partial(tree, .invalidRecord, .list)
        }
    }

    @Test func entryLimit() {
        let fs = fixture()
        let tree = Scanner(fs: fs, workers: 1, resultSlots: 1, entryLimit: 2).scan(root, home: "/absent")
        partial(tree, .resourceLimit, .merge)
    }

    @Test(arguments: [1, 8]) func blockedCancellation(workers: Int) async throws {
        for call in [Call(.lookup, root), Call(.list, box)] {
            let fs = fixture(), scanner = Scanner(fs: fs, workers: workers, resultSlots: 2)
            fs.trace.hold(call)
            defer { fs.trace.hold(nil) }
            let task = Job { scanner.scan(root, home: "/absent") }
            try #require(fs.trace.wait(call))
            scanner.cancel()
            let tree = await task.value
            #expect(tree.state == .cancelled && tree.eventCounts == [.cancelled: 1])
            if call.op == .list {
                #expect(tree.allocation(0) == 4096 && tree.logicalSize(0) == 3 && !tree.isComplete(0).logical)
            }
            let rows = tree.rows
            fs.trace.hold(nil)
            try #require(fs.trace.wait(call, returned: true))
            if call.op == .list { try #require(fs.trace.wait(Call(.close, box), returned: true)) }
            let next = scanner.scan(root, home: "/absent")
            #expect(next.state == .complete && tree.rows == rows && fs.trace.balanced)
            let old = fs.trace.calls.filter { $0.generation == 1 && $0.op != .close }
            #expect(old.last == call)
        }
    }
}

extension ScriptedFaults {
    @Test func pausePublishesBeforeLateError() async throws {
        var fs = fixture()
        fs.errors[Call(.list, box, 2)] = EIO
        let scanner = Scanner(fs: fs, workers: 1, resultSlots: 2)
        let trace = fs.trace
        fs.trace.hold(Call(.list, box))
        defer { fs.trace.hold(nil); scanner.resume() }
        let task = Job {
            scanner.scan(root, home: "/absent") { if $0.entries == 3 { trace.run(.progress, box, 1) { _ in } } }
        }
        try #require(fs.trace.wait(Call(.list, box)))
        scanner.pause()
        fs.trace.hold(nil)
        try #require(trace.wait(Call(.progress, box)))
        #expect(!fs.trace.calls.contains(Call(.list, box, 2)))
        scanner.resume()
        partial(await task.value, .io, .list, a: 12288, l: 8)
        #expect(fs.trace.balanced)
    }

    @Test func missingRealVolume() {
        var fs = fixture()
        fs.objects[box]!.noVolume = true
        let tree = fs.scan(root)
        partial(tree, .missingMetadata, .lookup)
        #expect(tree.events.first?.fields == ["realFSID"])
    }

    @Test func cancelAtFinalMerge() {
        let fs = fixture(), scanner = Scanner(fs: fs, workers: 1, resultSlots: 2)
        let tree = scanner.scan(root, home: "/absent") { if $0.entries == 3 { scanner.cancel() } }
        #expect(tree.state == .cancelled && tree.fileCount == 2 && tree.allocation(0) == 12288)
        #expect(!tree.isComplete(0).logical && !tree.isComplete(0).allocation)
    }
}

extension ScriptedFaults {
    @Test(arguments: [1, 8], [false, true])
    func twoFullSlots(workers: Int, cancel: Bool) {
        var fs = Script()
        fs.add(root, Item(2))
        for i in 0..<1536 { fs.add(root + "/f\(i)", Item(UInt64(3 + i), bytes: 1)) }
        let scanner = Scanner(fs: fs, workers: workers, resultSlots: 2)
        var held = false, resumed = false
        let tree = scanner.scan(root, home: "/absent") { progress in
            if !held {
                held = true
                // This coordinator cannot collect yet. Each preceding 512-record page
                // had to publish before the worker could ask for page three.
                #expect(fs.trace.wait(Call(.list, root, 3), returned: true))
                #expect(!fs.trace.calls.contains(Call(.list, root, 4)))
                if cancel { scanner.cancel() } else { scanner.pause() }
            } else if !resumed && progress.entries == 1536 {
                #expect(!fs.trace.calls.contains(Call(.list, root, 4)))
                resumed = true
                scanner.resume()
            }
        }
        if cancel {
            #expect(tree.state == .cancelled && tree.entryCount == 0)
            #expect(fs.trace.wait(Call(.close, root), returned: true))
        } else {
            #expect(resumed && tree.state == .complete && tree.logicalSize(0) == 1536)
            #expect(tree.allocation(0) == 1536 * 4096)
        }
        #expect(fs.trace.balanced)
    }
}
