// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ScanCore

private extension Array where Element == UInt8 {
    mutating func put<T: BitwiseCopyable>(_ value: T) {
        Swift.withUnsafeBytes(of: value) { append(contentsOf: $0) }
    }
}

/// Supplies kernel fields, never scanner decisions. A nil name denotes individual metadata.
struct Item: Sendable {
    var id: UInt64
    var volume: UInt64
    var length: UInt64?
    var allocation: UInt64
    var account: UInt32?
    var flags: UInt32 = 0
    var mount: UInt32? = 0
    var missing: Missing = []
    var link = false, noVolume = false
    var error: Int32 = 0

    init(_ id: UInt64, _ volume: UInt64 = 1, bytes: UInt64? = nil, allocated: UInt64 = 4096, account: UInt32? = nil) {
        self.account = account
        (self.id, self.volume, length, allocation) = (id, volume, bytes, allocated)
    }

    func record(_ name: String? = nil) -> [UInt8] {
        var masks = attribute_set_t(), fields = [UInt8]()
        masks.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        if error != 0 { masks.commonattr |= UInt32(ATTR_CMN_ERROR); fields.put(error) }
        let reference = fields.count
        if name != nil { masks.commonattr |= UInt32(ATTR_CMN_NAME); fields.put(attrreference_t()) }
        if error == 0 {
            if !missing.contains(.type) {
                masks.commonattr |= UInt32(ATTR_CMN_OBJTYPE)
                fields.put(link ? VLNK.rawValue : length == nil ? VDIR.rawValue : VREG.rawValue)
            }
            if let account { masks.commonattr |= UInt32(ATTR_CMN_OWNERID); fields.put(account) }
            if !missing.contains(.flags) { masks.commonattr |= UInt32(ATTR_CMN_FLAGS); fields.put(flags) }
            if !missing.contains(.fileID) { masks.commonattr |= UInt32(ATTR_CMN_FILEID); fields.put(id) }
            if name == nil {
                if !noVolume { masks.forkattr = UInt32(ATTR_CMNEXT_REALFSID); fields.put(volume) }
            } else if let length {
                if !missing.contains(.links) { masks.fileattr |= UInt32(ATTR_FILE_LINKCOUNT); fields.put(UInt32(1)) }
                if !missing.contains(.allocation) { masks.fileattr |= UInt32(ATTR_FILE_ALLOCSIZE); fields.put(allocation) }
                if !missing.contains(.logical) { masks.fileattr |= UInt32(ATTR_FILE_DATALENGTH); fields.put(length) }
            } else if let mount { masks.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS); fields.put(mount) }
        }
        if let name {
            let ref = attrreference_t(attr_dataoffset: Int32(fields.count - reference), attr_length: UInt32(name.utf8.count + 1))
            fields.withUnsafeMutableBytes { $0.storeBytes(of: ref, toByteOffset: reference, as: attrreference_t.self) }
            fields += Array(name.utf8) + [0]
        }
        var bytes = [UInt8]()
        bytes.put(UInt32(4 + MemoryLayout<attribute_set_t>.size + fields.count))
        bytes.put(masks)
        return bytes + fields
    }
}

enum Op: Hashable { case progress, policy, lookup, volume, mapping, open, identity, list, close }
struct Call: Hashable, Sendable {
    let op: Op, path: String, ordinal: Int, generation: Int
    init(_ op: Op, _ path: String, _ ordinal: Int = 1, generation: Int = 1) {
        (self.op, self.path, self.ordinal, self.generation) = (op, path, ordinal, generation)
    }
}

final class Trace: @unchecked Sendable {
    private let lock = NSCondition()
    private var history: [(Call, UInt64, Bool)] = []
    private var held: Call?
    private var handles: [Int32: (String, Item, Int)] = [:]
    private var next: Int32 = 1

    func hold(_ call: Call?) { lock.withLock { held = call; lock.broadcast() } }
    func wait(_ call: Call, returned: Bool = false) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        return lock.withLock {
            while !history.contains(where: { $0.0 == call && $0.2 == returned }) {
                if !lock.wait(until: deadline) { return false }
            }
            return true
        }
    }
    var calls: [Call] { lock.withLock { history.filter { !$0.2 }.map(\.0) } }
    var balanced: Bool { lock.withLock { handles.isEmpty && history.count == 2 * history.filter { $0.2 }.count } }

    func run<T>(_ op: Op, _ path: String, _ generation: Int, _ body: (Call) -> T) -> T {
        let thread = pthread_mach_thread_np(pthread_self())
        let call = lock.withLock {
            let index = history.count { !$0.2 && $0.0.op == op && $0.0.path == path && $0.0.generation == generation }
            let call = Call(op, path, index + 1, generation: generation)
            history.append((call, UInt64(thread), false))
            lock.broadcast()
            let deadline = Date().addingTimeInterval(5)
            while held == call {
                if !lock.wait(until: deadline) { Issue.record("script timed out"); break }
            }
            return call
        }
        let value = body(call), saved = errno
        lock.withLock { history.append((call, UInt64(thread), true)); lock.broadcast() }
        errno = saved
        return value
    }
    func bind(_ path: String, _ item: Item) -> Int32 {
        lock.withLock { defer { next += 1 }; handles[next] = (path, item, 0); return next }
    }
    func handle(_ fd: Int32, advance: Bool = false) -> (String, Item, Int) {
        lock.withLock { defer { if advance { handles[fd]!.2 += 1 } }; return handles[fd]! }
    }
    func close(_ fd: Int32) { lock.withLock { handles[fd] = nil } }
}

/// Runs work on a thread of its own. A task could wait for seconds while other tests keep the shared threads busy.
struct Job<T: Sendable>: Sendable {
    private let results: AsyncStream<T>
    init(_ work: @escaping @Sendable () -> T) {
        let (stream, continuation) = AsyncStream<T>.makeStream()
        results = stream
        Thread.detachNewThread { continuation.yield(work()); continuation.finish() }
    }
    var value: T { get async { await results.first { _ in true }! } }
}

struct Script: FileSystem {
    var trace = Trace()
    var generation = 0, reversed = false, marked = true
    var policy: Int32 = 0
    var objects = ["/": Item(1)]
    var children: [String: [(String, Item)]] = [:]
    var errors: [Call: Int32] = [:], replacements: [Call: Item] = [:]
    var malformed: [String: [UInt8]] = [:]
    var lines: [String] = []

    mutating func add(_ path: String, _ item: Item) {
        objects[path] = item
        let slash = path.utf8.lastIndex(of: UInt8(ascii: "/"))!
        let parent = slash == path.startIndex ? "/" : String(path[..<slash])
        children[parent, default: []].append((String(path[path.utf8.index(after: slash)...]), item))
    }
    func scan(_ path: String, workers: Int = 1, home: String = "/absent") -> Tree {
        let tree = ScanCore.Scanner(fs: self, workers: workers, resultSlots: 2).scan(path, home: home)
        #expect(trace.balanced)
        return tree
    }
    func session(_ generation: Int) -> Self { var copy = self; copy.generation = generation; return copy }
    func workerPolicy() -> Int32 { trace.run(.policy, "", generation) { _ in policy } }
    func cwd() throws(Failure) -> String { throw .unsafe }
    func volume(_ path: String) throws(Failure) -> statfs {
        let error = trace.run(.volume, path, generation) { errors[$0] }
        if let error { throw .lookupError(error) }
        var info = statfs()
        info.f_flags = UInt32(MNT_LOCAL)
        if marked { info.f_flags_ext = UInt32(MNT_EXT_ROOT_DATA_VOL) }
        return info
    }
    func mappings(_ next: () throws(Failure) -> Void, line: (String) throws(Failure) -> Void) throws(Failure) {
        for index in 0...lines.count {
            try next()
            let error = trace.run(.mapping, "", generation) { errors[$0] }
            if let error { throw .lookupError(error) }
            if index < lines.count { try line(lines[index]) }
        }
    }
    func attributes(_ path: UnsafePointer<CChar>?, _ fd: Int32, _ request: UnsafeMutablePointer<attrlist>,
                    _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int32 {
        let name = path.map(String.init(cString:)) ?? trace.handle(fd).0
        return trace.run(path == nil ? .identity : .lookup, name, generation) { call in
            if let error = errors[call] { errno = error; return -1 }
            guard let item = replacements[call] ?? (path == nil ? trace.handle(fd).1 : objects[name]) else {
                errno = ENOENT; return -1
            }
            UnsafeMutableRawBufferPointer(start: buffer, count: size).copyBytes(from: item.record())
            return 0
        }
    }
    func openDirectory(_ path: UnsafePointer<CChar>) -> Int32 {
        let name = String(cString: path)
        return trace.run(.open, name, generation) { call in
            if let error = errors[call] { errno = error; return -1 }
            guard let item = replacements[call] ?? objects[name] else {
                Issue.record("unexpected open \(name)"); errno = ENOENT; return -1
            }
            return trace.bind(name, item)
        }
    }
    func bulk(_ fd: Int32, _ request: inout attrlist, _ buffer: UnsafeMutableRawBufferPointer) -> Int32 {
        let (path, _, page) = trace.handle(fd, advance: true)
        return trace.run(.list, path, generation) { call in
            if let error = errors[call] { errno = error; return -1 }
            if let bytes = malformed[path], page == 0 { buffer.copyBytes(from: bytes); return 1 }
            let items = children[path] ?? []
            let rows = items.dropFirst(page * 512).prefix(512)
            var offset = 0
            for (name, item) in reversed ? Array(rows.reversed()) : Array(rows) {
                let bytes = item.record(name)
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset...]).copyBytes(from: bytes)
                offset += bytes.count
            }
            return Int32(rows.count)
        }
    }
    func closeDirectory(_ fd: Int32) { trace.run(.close, trace.handle(fd).0, generation) { _ in trace.close(fd) } }
}
