// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

public enum RelayError: Error { case disconnected, invalid, tooLarge }

/// One scan per connected stream: the app sends what it wants, and gets progress and a tree. The final send closes the write half.
/// Sends switch the dedicated writer to nonblocking mode. The reader stays blocking.
/// Fixed-width little endian, never Swift object representations.
public enum Relay {
    private static let progressTag: UInt32 = 0x0150444D, treeTag: UInt32 = 0x0154444D
    private static let endTag: UInt32 = 0x0145444D, foldersTag: UInt32 = 0x0146444D
    private static let stages: [Stage] = [.lookup, .open, .identity, .list, .entry, .merge]
    private static let codes: [Code] = [.denied, .vanished, .disconnected, .io, .volumeExcluded,
        .cloudExcluded, .selectedLink, .datalessDir, .unsafeScope, .changed, .missingMetadata,
        .invalidRecord, .resourceLimit]
    private static let fields = Dictionary(uniqueKeysWithValues: (UInt8(0)...127).map { (Missing(rawValue: $0).names, $0) })
    private static let budget: Int = {
        var memory: UInt64 = 0, size = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &memory, &size, nil, 0) == 0 else { return 128 << 20 }
        return min(8 << 30, Int(memory / 8))
    }()
    private static let limit = budget / 128
    package static func scanner() -> Scanner { Scanner(workers: 4, resultSlots: nil, entryLimit: limit) }

    public static func send(_ progress: Progress, to socket: Int32) -> Bool {
        guard let count = UInt32(exactly: progress.entries), fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var packet = InlineArray<16, UInt8>(repeating: 0)
        var span = packet.mutableSpan
        return span.withUnsafeMutableBytes {
            $0.storeBytes(of: progressTag.littleEndian, as: UInt32.self)
            $0.storeBytes(of: count.littleEndian, toByteOffset: 4, as: UInt32.self)
            $0.storeBytes(of: progress.provisionalBytes.littleEndian, toByteOffset: 8, as: UInt64.self)
            return writeAll(socket, UnsafeRawBufferPointer($0))
        } && progress.folders.map { send($0, to: socket) } ?? true
    }

    /// Follows the progress it belongs to.
    private static func send(_ change: LiveChange, to socket: Int32) -> Bool {
        let b = Buffer(socket)
        b.put(foldersTag); b.put(UInt32(change.parents.count)); b.put(UInt32(change.totals.count))
        for (i, parent) in change.parents.enumerated() {
            let name = change.name(i)
            guard name.count <= 1023, b.space(6 + name.count) else { return false }
            b.put(parent)
            name.withUnsafeBytes { b.name($0) }
        }
        for (id, total) in change.totals {
            guard b.space(24) else { return false }
            b.put(id); b.put(total.bytes); b.put(total.files); b.put(total.folders); b.put(total.jobs)
        }
        return b.flush()
    }
    /// `known` is the number of folders reported so far, and `remaining` the room left for their names.
    private static func receiveFolders(_ b: Buffer, known: inout UInt32, remaining: inout Int) throws(RelayError) -> LiveChange {
        let folders: UInt32 = try b.get(), totals: UInt32 = try b.get()
        guard Int(known) + Int(folders) <= limit + 1 else { throw .tooLarge }
        var change = LiveChange()
        for _ in 0..<folders {
            let parent: UInt32 = try b.get(), name = try b.component(optional: known == 0)
            guard known == 0 ? parent == Tree.none && name.isEmpty : parent < known else { throw .invalid }
            remaining -= name.count
            guard remaining >= 0 else { throw .tooLarge }
            change.add(name, in: parent)
            known += 1
        }
        guard totals <= known else { throw .invalid }
        for _ in 0..<totals {
            let id: UInt32 = try b.get()
            guard id < known else { throw .invalid }
            change.totals.append((id, LiveTotal(bytes: try b.get(), files: try b.get(), folders: try b.get(), jobs: try b.get())))
        }
        return change
    }

    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0, deadline: ContinuousClock.Instant?
        while offset < bytes.count {
            let n = Darwin.send(fd, bytes.baseAddress! + offset, bytes.count - offset, MSG_NOSIGNAL)
            if n > 0 { offset += n; deadline = nil; continue }
            guard n < 0 && (errno == EAGAIN || errno == EINTR) else { return false }
            let stop = deadline ?? .now + .seconds(30)
            deadline = stop
            let remaining = ContinuousClock.now.duration(to: stop).components
            let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            guard ms > 0 else { return false }
            var pending = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pending, 1, Int32(ms))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0, pending.revents == POLLOUT else { return false }
        }
        return true
    }

    private static let observations: NodeFlags = [.dataless, .noFlags, .noFileID, .noAllocation,
        .noLogical, .excluded, .unlisted, .partial, .unfinished, .verifyMount]
    private static let status: NodeFlags = [.excluded, .unlisted, .partial]

    /// What the app asks for: a scan of the folder at `path`, or one folder of an earlier result read again.
    /// The earlier result goes along, because only the copy can check today what it says about files with several names.
    public struct Order: Sendable {
        public let path: String, folder: NodeID, tree: Tree?
        public init(_ path: String) { (self.path, folder, tree) = (path, 0, nil) }
        /// Reading the top again is a whole scan.
        public init(refreshing folder: NodeID, in tree: Tree) { (path, self.folder, self.tree) = (tree.rootPath, folder, folder == 0 ? nil : tree) }
    }

    /// The app's side of one scan.
    public static func perform(_ order: Order, over socket: Int32, progress: (Progress) -> Void) throws(RelayError) -> Tree {
        // Sending never blocks, and receiving always does.
        guard send(order, to: socket), fcntl(socket, F_SETFL, 0) == 0 else { throw .disconnected }
        return try receive(from: socket, root: order.path, progress: progress)
    }
    static func send(_ order: Order, to socket: Int32) -> Bool {
        let path = Array(order.path.utf8), b = Buffer(socket)
        guard path.first == 47, path.count <= 16_384, !path.contains(0), fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }
        path.withUnsafeBytes { b.name($0) }
        b.put(UInt8(order.tree == nil ? 0 : 1)); b.put(order.folder)
        return order.tree.map { put($0, b) } ?? true && b.flush()
    }
    static func order(from socket: Int32) throws(RelayError) -> Order {
        guard fcntl(socket, F_SETFL, 0) == 0 else { throw .disconnected }
        let b = Buffer(socket), count = Int(try b.get() as UInt16)
        guard count <= 16_384 else { throw .tooLarge }
        try b.require(count)
        let bytes = UnsafeRawBufferPointer(rebasing: b.bytes[b.cursor..<b.cursor + count])
        guard let path = String(validating: bytes, as: UTF8.self), path.utf8.first == 47, !path.utf8.contains(0) else { throw .invalid }
        b.cursor += count
        let refreshes: UInt8 = try b.get(), folder: UInt32 = try b.get()
        guard refreshes == 1 else {
            guard refreshes == 0, folder == 0, b.cursor == b.end else { throw .invalid }
            return Order(path)
        }
        let tree = try receive(b, root: path) { _ in }
        guard b.cursor == b.end, folder != 0, tree.nodes.contains(folder), tree.kind(folder) == .directory else { throw .invalid }
        return Order(refreshing: folder, in: tree)
    }

    public static func send(_ tree: Tree, to socket: Int32) -> Bool {
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let b = Buffer(socket)
        return put(tree, b) && b.flush() && shutdown(socket, SHUT_WR) == 0
    }

    private static func put(_ tree: Tree, _ b: Buffer) -> Bool {
        guard !tree.isEmpty, tree.state == .complete || tree.state == .partial, (1...2).contains(tree.volumes.count), b.space(64) else { return false }
        b.put(treeTag)
        b.put(UInt32(tree.nodes.count))
        b.put(UInt8(tree.volumes.count))
        for volume in tree.volumes { b.put(volume) }
        for id in tree.nodes {
            let name = tree.name(id)
            guard name.count <= 1023, b.space(46 + name.count) else { return false }
            let flags = tree.flags[id], file = flags.kind == .file
            var source = flags.intersection(observations)
            if !file { source.subtract([.noAllocation, .noLogical]) }
            b.put(tree.parent[id])
            b.put(source.rawValue | flags.rawValue & 0xff00_0007)
            b.put(tree.fileID[id])
            b.put(file ? tree.allocated[id] : 0)
            b.put(file ? tree.logical[id] : 0)
            b.put(tree.modified[id])
            b.put(tree.accountID(id) ?? AccountTotal.unknown)
            b.put(tree.linkCounts[id] ?? 1)
            b.name(name)
        }
        // Settlement recreates overflow details and omissions, in order.
        for event in tree.events where event.code != .overflow {
            guard let node = event.node, let stage = stages.firstIndex(of: event.stage),
                  let code = codes.firstIndex(of: event.code), let mask = fields[event.fields],
                  event.name.count <= 1023, b.space(14 + event.name.count) else { return false }
            b.put(UInt8(1)); b.put(node); b.put(UInt8(stage)); b.put(UInt8(code))
            b.put(event.errno ?? 0); b.put(mask)
            event.name.withUnsafeBytes { b.name($0) }
        }
        for (group, count) in tree.omitted where group.code != .overflow {
            guard let code = codes.firstIndex(of: group.code), let n = UInt32(exactly: count), b.space(10) else { return false }
            b.put(UInt8(2)); b.put(group.folder); b.put(UInt8(code)); b.put(n)
        }
        guard b.space(14), let total = UInt32(exactly: tree.eventCounts.values.reduce(0, +)) else { return false }
        b.put(UInt8(0)); b.put(endTag); b.put(UInt32(tree.nodes.count)); b.put(total)
        b.put(UInt8(tree.state == .complete ? 0 : 1))
        return true
    }

    public static func receive(from socket: Int32, root: String = "/", progress: (Progress) -> Void) throws(RelayError) -> Tree {
        let b = Buffer(socket), tree = try receive(b, root: root, progress: progress)
        guard try b.finished() else { throw .invalid }
        return tree
    }

    private static func receive(_ b: Buffer, root: String, progress: (Progress) -> Void) throws(RelayError) -> Tree {
        var last = Progress(), reports = 0, known: UInt32 = 0, names = budget, expectsFolders = false
        while true {
            let tag: UInt32 = try b.get()
            if tag == treeTag { break }
            if tag == foldersTag {
                // One list for each report at most.
                guard expectsFolders else { throw .invalid }
                expectsFolders = false
                var update = last
                update.folders = try receiveFolders(b, known: &known, remaining: &names)
                progress(update)
                continue
            }
            guard tag == progressTag else { throw .invalid }
            let entries = Int(try b.get() as UInt32), bytes: UInt64 = try b.get()
            reports += 1
            expectsFolders = true
            guard entries <= limit, reports <= 2 * limit else { throw .tooLarge }
            guard entries >= last.entries, bytes >= last.provisionalBytes else { throw .invalid }
            last = Progress(entries: entries, provisionalBytes: bytes)
            progress(last)
        }
        let count: UInt32 = try b.get(), volumes: UInt8 = try b.get()
        guard count > last.entries, (1...2).contains(volumes) else { throw .invalid }
        guard count <= limit + 1 else { throw .tooLarge }
        let tree = Tree()
        tree.rootPath = root
        for _ in 0..<volumes {
            let volume: UInt64 = try b.get()
            guard !tree.volumes.contains(volume) else { throw .invalid }
            tree.volumes.append(volume)
        }
        var remaining = budget - Int(count) * 64, accounts = Set<UInt32>()
        var hasIssues = false
        for id in 0..<count {
            try readNode(b, tree, id, &remaining, &accounts)
            if !tree.flags[id].isDisjoint(with: status) { hasIssues = true }
        }
        var omitted = false, events = 0
        while true {
            let tag: UInt8 = try b.get()
            if tag == 0 { break }
            let node: UInt32 = try b.get()
            guard node < count else { throw .invalid }
            switch tag {
            case 1:
                guard !omitted, events < 65_536 else { throw .invalid }
                let stage = Int(try b.get() as UInt8), code = Int(try b.get() as UInt8)
                let error: Int32 = try b.get(), mask: UInt8 = try b.get()
                let name = try b.component(optional: true)
                guard stages.indices.contains(stage), codes.indices.contains(code), mask < 128,
                      error >= 0, error <= ELAST, mask == 0 || codes[code] == .missingMetadata,
                      name.isEmpty || (stages[stage] == .entry && tree.kind(node) == .directory) else { throw .invalid }
                remaining -= 192 + name.count
                guard remaining >= 0 else { throw .tooLarge }
                tree.record(Event(node: node, name: Array(name), stage: stages[stage], code: codes[code],
                                  errno: error == 0 ? nil : error, fields: Missing(rawValue: mask).names))
                events += 1
            case 2:
                let code = Int(try b.get() as UInt8), n = Int(try b.get() as UInt32)
                // A folder read again can leave fewer details than fit, with others still only counted.
                guard tree.kind(node) == .directory,
                      codes.indices.contains(code), n > 0,
                      tree.omitted[.init(folder: node, code: codes[code])] == nil else { throw .invalid }
                remaining -= 128
                events += n
                guard remaining >= 0, events <= Int(UInt32.max), tree.omitted.count < 1_000_000 else { throw .tooLarge }
                omitted = true
                tree.recordOmitted(codes[code], in: node, count: n)
            default: throw .invalid
            }
        }
        guard try b.get() == endTag, try b.get() == count else { throw .invalid }
        let total: UInt32 = try b.get(), state: UInt8 = try b.get()
        guard state == (total == 0 ? 0 : 1), total >= events, !hasIssues || events > 0 else { throw .invalid }
        tree.settle()
        guard tree.eventCounts.values.reduce(0, +) == total else { throw .invalid }
        tree.state = state == 0 ? .complete : .partial
        return tree
    }

    private static func readNode(_ b: Buffer, _ tree: Tree, _ id: NodeID,
                                 _ remaining: inout Int, _ accounts: inout Set<UInt32>) throws(RelayError) {
        let parent: UInt32 = try b.get(), raw: UInt32 = try b.get()
        let fileID: UInt64 = try b.get(), allocation: UInt64 = try b.get(), logical: UInt64 = try b.get()
        let modified: UInt32 = try b.get(), uid: UInt32 = try b.get(), links: UInt32 = try b.get()
        let name = try b.component(optional: id == 0)
        var flags = NodeFlags(rawValue: raw)
        guard let kind = Kind(rawValue: raw & 7), flags.volume < tree.volumes.count,
              raw & ~(observations.rawValue | 0xff00_0007) == 0,
              !flags.contains([.noFlags, .dataless]),
              !flags.contains(.noAllocation) || allocation == 0,
              !flags.contains(.noLogical) || logical == 0 else { throw .invalid }
        let directory = kind == .directory, file = kind == .file
        guard file || (allocation == 0 && logical == 0 && links == 1 && flags.isDisjoint(with: [.noAllocation, .noLogical])),
              directory || flags.isDisjoint(with: [.unfinished]),
              directory || kind == .unknown || flags.isDisjoint(with: [.excluded, .unlisted, .verifyMount]),
              kind != .unknown || !flags.isDisjoint(with: [.excluded, .unlisted]),
              !flags.contains([.excluded, .unlisted]),
              !directory || !flags.contains(.dataless) || flags.contains(.excluded),
              !directory || flags.isDisjoint(with: [.noFileID, .noFlags]) || !flags.isDisjoint(with: [.unlisted, .excluded]),
              !flags.contains(.unfinished) || !flags.isDisjoint(with: [.partial, .unlisted]),
              !file || flags.isDisjoint(with: [.noFileID, .noFlags, .noLogical, .noAllocation]) || flags.contains(.partial) else { throw .invalid }

        // Borrow the unused queue slot for depth and path length until settle resets it.
        var route: UInt32 = 0
        if id == 0 {
            guard parent == Tree.none, name.isEmpty, directory, flags.volume == 0,
                  flags.isDisjoint(with: [.noFileID, .noFlags, .verifyMount, .dataless]) else { throw .invalid }
        } else {
            guard parent < id, tree.kind(parent) == .directory,
                  tree.flags[parent].isDisjoint(with: [.excluded, .unlisted, .noFileID, .noFlags]) else { throw .invalid }
            let previous = tree.pendingNext[tree.detail[parent]]
            let length = (previous & 0xffff) + UInt32(name.count) + 1
            guard previous >> 16 < 1024, length <= 16_384 else { throw .tooLarge }
            route = ((previous >> 16) + 1) << 16 | length
        }
        if directory || kind == .unknown {
            if !flags.isDisjoint(with: status) { flags.formUnion(.upward) }
        } else {
            if flags.contains(.noAllocation) || file && flags.contains(.noFileID) { flags.insert(.incompleteA) }
            if flags.contains(.noLogical) { flags.insert(.incompleteL) }
        }
        if accounts.insert(uid).inserted { remaining -= 256 }
        guard accounts.count <= 65_536 else { throw .tooLarge }
        if accounts.count >= 255 { remaining -= 64 }
        remaining -= name.count + 2
        if links != 1 { remaining -= 320 }
        guard remaining >= 0 else { throw .tooLarge }
        let types = tree.types.count
        guard tree.append(name: name, parent: parent, flags: flags, fileID: fileID,
                          allocated: allocation, logical: logical, modified: modified,
                          account: uid == AccountTotal.unknown ? nil : uid) != nil else { throw .tooLarge }
        if directory { tree.pendingNext[tree.detail[id]] = route }
        if links != 1 { tree.linkCounts[id] = links }
        if tree.types.count != types {
            remaining -= 192 + name.count
            guard remaining >= 0, types < 1_000_000 else { throw .tooLarge }
        }
    }

    /// Used in one direction only. Returned name bytes live until the next read.
    private final class Buffer {
        let socket: Int32
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
        var cursor = 0, end = 0
        init(_ socket: Int32) { self.socket = socket }
        deinit { bytes.deallocate() }

        func flush() -> Bool {
            defer { cursor = 0 }
            return writeAll(socket, UnsafeRawBufferPointer(rebasing: bytes[..<cursor]))
        }
        func space(_ n: Int) -> Bool { cursor + n <= bytes.count || flush() }
        func put<T: FixedWidthInteger & BitwiseCopyable>(_ value: T) {
            bytes.storeBytes(of: value.littleEndian, toByteOffset: cursor, as: T.self)
            cursor += MemoryLayout<T>.size
        }
        func name(_ value: UnsafeRawBufferPointer) {
            put(UInt16(value.count))
            if let base = value.baseAddress { memcpy(bytes.baseAddress! + cursor, base, value.count) }
            cursor += value.count
        }

        func refill() throws(RelayError) -> Bool {
            end -= cursor
            if end > 0 { memmove(bytes.baseAddress!, bytes.baseAddress! + cursor, end) }
            cursor = 0
            while true {
                let n = recv(socket, bytes.baseAddress! + end, bytes.count - end, 0)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw .disconnected }
                end += n
                return n != 0
            }
        }
        func finished() throws(RelayError) -> Bool {
            guard cursor == end else { return false }
            return try !refill()
        }
        func require(_ n: Int) throws(RelayError) {
            while end - cursor < n {
                guard try refill() else { throw .disconnected }
            }
        }
        func get<T: FixedWidthInteger & BitwiseCopyable>() throws(RelayError) -> T {
            try require(MemoryLayout<T>.size)
            defer { cursor += MemoryLayout<T>.size }
            return T(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: T.self))
        }
        func component(optional: Bool) throws(RelayError) -> UnsafeRawBufferPointer {
            let n = Int(try get() as UInt16)
            guard n <= 1023 else { throw .tooLarge }
            try require(n)
            let p = bytes.baseAddress! + cursor
            guard optional || n > 0, memchr(p, 0, n) == nil, memchr(p, 47, n) == nil,
                  !(n <= 2 && n > 0 && bytes[cursor] == 46 && bytes[cursor + n - 1] == 46) else { throw .invalid }
            cursor += n
            return UnsafeRawBufferPointer(start: p, count: n)
        }
    }
}
