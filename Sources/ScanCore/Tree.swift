// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later

/// A growable array in fixed chunks: growing never copies, so memory never briefly doubles.
struct Column<T: BitwiseCopyable>: ~Copyable {
    private static var shift: Int { 16 }
    private var chunks: [UnsafeMutablePointer<T>] = []
    private(set) var count = 0

    deinit { for chunk in chunks { chunk.deallocate() } }

    mutating func append(_ value: T) {
        let index = count & (1 << Self.shift - 1)
        if index == 0 { chunks.append(.allocate(capacity: 1 << Self.shift)) }
        (chunks[count >> Self.shift] + index).initialize(to: value)
        count += 1
    }

    private func address(_ index: UInt32) -> UnsafeMutablePointer<T> {
        precondition(Int(index) < count, "index past the end")
        return chunks[Int(index) >> Self.shift] + (Int(index) & (1 << Self.shift - 1))
    }
    subscript(index: UInt32) -> T {
        get { address(index).pointee }
        set { address(index).pointee = newValue }
    }
}

/// Name bytes, each preceded by a two-byte length. A name never spans two chunks.
final class NameArena {
    private static var chunkSize: Int { 1 << 20 }
    private var chunks: [UnsafeMutableRawPointer] = []
    private var used = NameArena.chunkSize

    deinit { for chunk in chunks { chunk.deallocate() } }

    /// Nil when four gigabytes of names are already stored.
    func append(_ name: UnsafeRawBufferPointer) -> UInt32? {
        let size = name.count + 2
        if used + size > Self.chunkSize {
            guard chunks.count < 4096 else { return nil }
            chunks.append(.allocate(byteCount: Self.chunkSize, alignment: 8))
            used = 0
        }
        let base = chunks.last! + used
        base.storeBytes(of: UInt16(name.count), as: UInt16.self)
        if let bytes = name.baseAddress { (base + 2).copyMemory(from: bytes, byteCount: name.count) }
        defer { used += size }
        return UInt32((chunks.count - 1) * Self.chunkSize + used)
    }

    subscript(offset: UInt32) -> UnsafeRawBufferPointer {
        let base = chunks[Int(offset) / Self.chunkSize] + Int(offset) % Self.chunkSize
        return UnsafeRawBufferPointer(start: base + 2, count: Int(base.loadUnaligned(as: UInt16.self)))
    }
}

public typealias NodeID = UInt32

struct NodeFlags: OptionSet, BitwiseCopyable {
    var rawValue: UInt32
    static let dataless = NodeFlags(rawValue: 1 << 3), shared = NodeFlags(rawValue: 1 << 4)
    /// Another name of the same file carries its allocation.
    static let uncharged = NodeFlags(rawValue: 1 << 5), unseen = NodeFlags(rawValue: 1 << 6)
    /// Some part of this value or subtotal is missing.
    static let incompleteA = NodeFlags(rawValue: 1 << 7), incompleteL = NodeFlags(rawValue: 1 << 8)
    /// There is no usable value at all: it was not reported, or a sum overflowed.
    static let noAllocation = NodeFlags(rawValue: 1 << 9), noLogical = NodeFlags(rawValue: 1 << 10)
    static let noFileID = NodeFlags(rawValue: 1 << 11), noFlags = NodeFlags(rawValue: 1 << 12)
    static let excluded = NodeFlags(rawValue: 1 << 13), unlisted = NodeFlags(rawValue: 1 << 14), partial = NodeFlags(rawValue: 1 << 15)
    /// Queued or being read. Still set when a scan stops early.
    static let verifyMount = NodeFlags(rawValue: 1 << 17)
    static let unfinished = NodeFlags(rawValue: 1 << 16)
    static let onlineBelow = NodeFlags(rawValue: 1 << 18), sharedBelow = NodeFlags(rawValue: 1 << 19)
    static let unknownBelow = NodeFlags(rawValue: 1 << 20)
    static let systemBelow = NodeFlags(rawValue: 1 << 21)
    static let below: NodeFlags = [.onlineBelow, .sharedBelow, .unknownBelow, .systemBelow]
    static let upward: NodeFlags = [.incompleteA, .incompleteL]

    var kind: Kind { Kind(rawValue: rawValue & 7)! }
    var volume: Int { Int(rawValue >> 24) }
    func on(volume: Int) -> NodeFlags { NodeFlags(rawValue: rawValue & 0x00FF_FFFF | UInt32(volume) << 24) }

    init(rawValue: UInt32) { self.rawValue = rawValue }
    init(kind: Kind, volume: Int) { rawValue = kind.rawValue | UInt32(volume) << 24 }
    init(missing: Missing, kind: Kind) {
        self = []
        if missing.contains(.flags) { insert(.noFlags) }
        if missing.contains(.logical) { formUnion([.noLogical, .incompleteL]) }
        if missing.contains(.allocation) { formUnion([.noAllocation, .incompleteA]) }
        if missing.contains(.fileID) { insert(.noFileID); if kind == .file { insert(.incompleteA) } }
    }
}

public struct Event: Sendable {
    public var node: NodeID?
    /// Set when the entry itself could not be stored; `node` is then its parent.
    public var name: [UInt8] = []
    public var stage: Stage, code: Code, errno: Int32? = nil
    public var fields: [String] = []
}

public struct TypeTotal: Sendable {
    public var suffix: [UInt8]
    public var names = 0, allocated: UInt64 = 0, logical: UInt64 = 0
    public var completeA = true, completeL = true
}

/// What one macOS account owns in a finished scan.
public struct AccountTotal: Sendable, Equatable {
    /// Bucket for files with no reported UID. The node accessor returns nil.
    public static let unknown = UInt32.max
    public var id: UInt32, names = 0, allocated: UInt64 = 0, logical: UInt64 = 0
    public var completeA = true, completeL = true
    public init(id: UInt32) { self.id = id }
}

public enum ScanState: String, Sendable { case complete, partial, failed, cancelled, stale }

/// The scan result. The coordinator is its only writer; it is read-only once a scan returns.
public final class Tree: @unchecked Sendable {
    static let none = UInt32.max
    static let limit = Int(UInt32.max) - 1

    var fileID = Column<UInt64>(), allocated = Column<UInt64>(), logical = Column<UInt64>()
    var parent = Column<UInt32>(), firstChild = Column<UInt32>(), nextSibling = Column<UInt32>()
    var nameOffset = Column<UInt32>(), modified = Column<UInt32>(), flags = Column<NodeFlags>()
    /// Type index for a file; index into `pendingNext` for a directory.
    var detail = Column<UInt32>()
    var pendingNext = Column<UInt32>()
    var names = NameArena()
    /// Only files with more than one name, or 0 where the count is unknown.
    var linkCounts: [NodeID: UInt32] = [:]
    var volumes: [UInt64] = []
    private var typeIndex: [UInt64: UInt32] = [:]

    // One byte per item, with a sparse fallback beyond 254 distinct UIDs.
    private var accountSlot = Column<UInt8>()
    private var accountIDs = [AccountTotal.unknown]
    private var slots: [UInt32: Int] = [:], extraSlots: [NodeID: Int] = [:]
    public private(set) var accounts: [AccountTotal] = []

    // Per directory: 0 for no personal UID, 1 for several, otherwise the sole UID.
    private var person = Column<UInt32>()

    private func systemOwner(_ index: Int) -> Bool { accountIDs[index] < 501 }

    private func personalID(_ index: Int) -> UInt32 {
        index == 0 || systemOwner(index) ? 0 : accountIDs[index]
    }

    private func slot(for id: UInt32?, node: NodeID) -> UInt8 {
        guard let id, id != AccountTotal.unknown else { return 0 }
        if accountIDs.count > 1 && accountIDs[1] == id { return 1 }
        let slot: Int
        if let found = slots[id] { slot = found }
        else { slot = accountIDs.count; slots[id] = slot; accountIDs.append(id) }
        if slot >= 255 { extraSlots[node] = slot; return 255 }
        return UInt8(slot)
    }

    private func slot(_ node: NodeID) -> Int {
        let index = accountSlot[node]
        return index == 255 ? extraSlots[node]! : Int(index)
    }

    func updateAccount(_ id: UInt32?, at node: NodeID) {
        accountSlot[node] = slot(for: id, node: node)
    }

    public func accountID(_ node: NodeID) -> UInt32? {
        let index = slot(node)
        return index == 0 ? nil : accountIDs[index]
    }

    public func containsSystemOwner(_ node: NodeID) -> Bool {
        flags[node].contains(.systemBelow) || systemOwner(slot(node))
    }

    public func containsOtherAccount(_ node: NodeID, than account: UInt32) -> Bool {
        let id = kind(node) == .directory ? person[detail[node]] : personalID(slot(node))
        return id == 1 || id != 0 && id != account
    }

    var scanHome = ""
    public internal(set) var rootPath = ""
    public internal(set) var state = ScanState.failed
    // Refresh replaces whole folders. Beyond the detail cap only the folder
    // and code are needed to subtract the replaced branch's counts.
    struct EventGroup: Hashable { let folder: NodeID, code: Code }
    private(set) var omitted: [EventGroup: Int] = [:]
    /// Up to 65,536 details. Counts include events whose details were dropped.
    public private(set) var events: [Event] = []
    public private(set) var eventCounts: [Code: Int] = [:]
    public internal(set) var types: [TypeTotal] = []
    public internal(set) var fileCount = 0, directoryCount = 0
    public internal(set) var onlineBytes: UInt64 = 0, onlineComplete = true
    public internal(set) var owners: [NodeID: NodeID] = [:]

    func record(_ event: Event) {
        if events.count < 65_536 {
            events.append(event)
            eventCounts[event.code, default: 0] += 1
        } else {
            let node = event.node ?? 0
            let folder = kind(node) == .directory ? node : parent[node]
            recordOmitted(event.code, in: folder, count: 1)
        }
    }

    func recordOmitted(_ code: Code, in folder: NodeID, count: Int) {
        omitted[EventGroup(folder: folder, code: code), default: 0] += count
        eventCounts[code, default: 0] += count
    }

    func fail(_ failure: Failure) {
        record(Event(stage: failure.stage, code: failure.code, errno: failure.errno, fields: failure.missing.names))
        state = .failed
    }

    init() {}
    /// The result of a scan that could not be protected from downloading files, so was never started.
    public init(policyFailure errno: Int32) { fail(Failure(stage: .policy, code: .policy, errno: errno)) }

    public var isEmpty: Bool { flags.count == 0 }
    public var entryCount: Int { max(0, flags.count - 1) }
    public var nodes: Range<NodeID> { 0..<NodeID(flags.count) }

    /// Nil when a storage limit is reached. A snapshot copy can reuse both
    /// indices, in which case it never needs to read the name bytes.
    @inline(__always)
    func append(name: @autoclosure () -> UnsafeRawBufferPointer, parent: NodeID, flags: NodeFlags, fileID: UInt64,
                allocated: UInt64, logical: UInt64, modified: UInt32, account: UInt32? = nil,
                existingName: UInt32? = nil, existingType: UInt32? = nil) -> NodeID? {
        guard self.flags.count < Self.limit, let offset = existingName ?? names.append(name()) else { return nil }
        let node = NodeID(self.flags.count)
        accountSlot.append(slot(for: account, node: node))
        self.flags.append(flags); self.fileID.append(fileID); self.allocated.append(allocated); self.logical.append(logical)
        self.modified.append(modified); self.parent.append(parent); firstChild.append(Self.none); nameOffset.append(offset)
        if parent == Self.none { nextSibling.append(Self.none) }
        else { nextSibling.append(firstChild[parent]); firstChild[parent] = node }
        if flags.kind == .directory {
            person.append(personalID(slot(node)))
            detail.append(UInt32(pendingNext.count)); pendingNext.append(Self.none)
            if parent != Self.none { directoryCount += 1 }
        } else if flags.kind == .file {
            detail.append(existingType ?? type(of: name())); fileCount += 1
        } else { detail.append(Self.none) }
        return node
    }

    /// Files are typed by the exact bytes after the last dot. Grouping by case is left to display.
    private func type(of name: UnsafeRawBufferPointer) -> UInt32 {
        let start = name.lastIndex(of: 0x2E).map { $0 + 1 } ?? name.count
        let suffix = UnsafeRawBufferPointer(rebasing: name[start...])
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in suffix { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        while let found = typeIndex[hash] {
            if types[Int(found)].suffix.elementsEqual(suffix) { return found }
            hash &+= 1
        }
        let index = UInt32(types.count)
        types.append(TypeTotal(suffix: Array(suffix)))
        typeIndex[hash] = index
        return index
    }

    // MARK: Reading

    public func kind(_ node: NodeID) -> Kind { flags[node].kind }
    public func parent(of node: NodeID) -> NodeID? { node == 0 ? nil : parent[node] }
    /// Valid only while the tree exists, so it stays inside this module.
    func name(_ node: NodeID) -> UnsafeRawBufferPointer { names[nameOffset[node]] }
    /// The exact name on the disk. Two spellings that look the same are different names here.
    public func rawName(_ node: NodeID) -> [UInt8] { Array(name(node)) }
    public func modified(_ node: NodeID) -> UInt32 { modified[node] }
    public func isDataless(_ node: NodeID) -> Bool? { flags[node].contains(.noFlags) ? nil : flags[node].contains(.dataless) }
    public func containsOnlineOnly(_ node: NodeID) -> Bool { !flags[node].isDisjoint(with: [.dataless, .onlineBelow]) }
    public func containsSharedFiles(_ node: NodeID) -> Bool { !flags[node].isDisjoint(with: [.shared, .sharedBelow]) }
    public func containsMissingMetadata(_ node: NodeID) -> Bool { flags[node].contains(.unknownBelow) }
    /// Once settled, the queue slot holds the number of immediate subfolders.
    public func subfolderCount(_ node: NodeID) -> Int { kind(node) == .directory ? Int(pendingNext[detail[node]]) : 0 }
    public func isShared(_ node: NodeID) -> Bool { flags[node].contains(.shared) }
    public func hasUnseenNames(_ node: NodeID) -> Bool { flags[node].contains(.unseen) }
    public func isExcluded(_ node: NodeID) -> Bool { flags[node].contains(.excluded) }
    /// A folder the scan was stopped before or in the middle of.
    public func isUnfinished(_ node: NodeID) -> Bool { flags[node].contains(.unfinished) }
    public func linkCount(_ node: NodeID) -> UInt32? { linkCounts[node].map { $0 == 0 ? nil : $0 } ?? 1 }

    public func identity(_ node: NodeID) -> Identity? {
        let f = flags[node]
        return f.contains(.noFileID) ? nil : Identity(volume: volumes[f.volume], fileID: fileID[node])
    }

    public func status(_ node: NodeID) -> String {
        let f = flags[node]
        return f.contains(.excluded) ? "excluded" : f.contains(.unlisted) ? "unknown" : f.contains(.partial) ? "partial" : "ok"
    }

    /// Reported values for one file, before any hard-link charging.
    public func rawAllocation(_ node: NodeID) -> UInt64? { flags[node].contains(.noAllocation) ? nil : allocated[node] }
    public func rawLogical(_ node: NodeID) -> UInt64? { flags[node].contains(.noLogical) ? nil : logical[node] }

    /// Contribution of a file, or known subtotal of a directory. Nil when nothing is known.
    public func allocation(_ node: NodeID) -> UInt64? {
        let f = flags[node]
        // Without an identity a file may be another name for one already counted.
        return !hasTotal(f) || f.contains(.noAllocation) || f.contains(.noFileID) && f.kind == .file ? nil : f.contains(.uncharged) ? 0 : allocated[node]
    }
    public func logicalSize(_ node: NodeID) -> UInt64? { !hasTotal(flags[node]) || flags[node].contains(.noLogical) ? nil : logical[node] }
    private func hasTotal(_ f: NodeFlags) -> Bool { f.kind == .file || f.kind == .directory && f.isDisjoint(with: [.excluded, .unlisted]) }
    public func isComplete(_ node: NodeID) -> (allocation: Bool, logical: Bool) {
        (!flags[node].contains(.incompleteA), !flags[node].contains(.incompleteL))
    }

    public func children(of node: NodeID) -> some Sequence<NodeID> {
        sequence(state: firstChild[node]) { [self] next in
            guard next != Self.none else { return nil }
            defer { next = nextSibling[next] }
            return next
        }
    }

    /// Path below the root, as raw bytes. Empty for the root.
    public func relativePath(_ node: NodeID) -> [UInt8] {
        var path: [UInt8] = []
        for step in chain(node) {
            if !path.isEmpty { path.append(0x2F) }
            path.append(contentsOf: name(step))
        }
        return path
    }

    public func path(_ node: NodeID) -> String { String(decoding: absolutePath(node), as: UTF8.self) }
    func absolutePath(_ node: NodeID) -> [UInt8] {
        let relative = relativePath(node)
        return Array(rootPath.utf8) + (relative.isEmpty || rootPath == "/" ? [] : [0x2F]) + relative
    }

    func chain(_ node: NodeID) -> [NodeID] {
        var chain: [NodeID] = [], next = node
        while next != 0 { chain.append(next); next = parent[next] }
        return chain.reversed()
    }

    // MARK: Accounting

    /// Whole relative paths in unsigned byte order, separators included, without building them.
    func precedes(_ a: NodeID, _ b: NodeID) -> Bool {
        let x = chain(a), y = chain(b)
        for (depth, pair) in zip(x, y).enumerated() where pair.0 != pair.1 {
            let p = name(pair.0), q = name(pair.1), common = min(p.count, q.count)
            for i in 0..<common where p[i] != q[i] { return p[i] < q[i] }
            /// The byte that follows a component: a separator, or nothing at the end of the path.
            func after(_ name: UnsafeRawBufferPointer, last: Bool) -> Int { name.count > common ? Int(name[common]) : last ? -1 : 0x2F }
            let r = after(p, last: depth == x.count - 1), s = after(q, last: depth == y.count - 1)
            if r != s { return r < s }
        }
        return x.count < y.count
    }

    /// Marks unread folders, settles hard-link owners, then sums every directory once from the leaves up.
    func settle() {
        chargeSharedFilesOnce()
        var totals = accountIDs.map(AccountTotal.init)
        for slot in 0..<UInt32(pendingNext.count) { pendingNext[slot] = 0 }
        // A parent is always stored before its children, so one reverse pass suffices.
        for node in nodes.reversed() {
            var f = flags[node]
            if f.contains(.unfinished) {
                f.formUnion([firstChild[node] == Self.none ? .unlisted : .partial, .incompleteA, .incompleteL])
                flags[node] = f
            }
            let a = allocation(node), l = logicalSize(node)
            let index = slot(node)
            if f.kind == .file {
                let type = Int(detail[node])
                totals[index].names += 1
                if a == nil || !add(a!, to: &totals[index].allocated) { totals[index].completeA = false }
                if l == nil || !add(l!, to: &totals[index].logical) { totals[index].completeL = false }
                types[type].names += 1
                if a == nil || !add(a!, to: &types[type].allocated) { types[type].completeA = false }
                if l == nil || !add(l!, to: &types[type].logical) { types[type].completeL = false }
                if f.contains(.noFlags) || f.contains(.dataless) && (l == nil || !add(l!, to: &onlineBytes)) { onlineComplete = false }
            } else if !f.isDisjoint(with: [.excluded, .unlisted, .partial]) { onlineComplete = false }

            guard node != 0 else { break }
            let up = parent[node]
            let uid = f.kind == .directory ? person[detail[node]] : personalID(index)
            if uid != 0 {
                let directory = detail[up], previous = person[directory]
                if previous != uid { person[directory] = previous == 0 ? uid : 1 }
            }
            var lost = f.intersection([.upward, .below])
            if systemOwner(index) { lost.insert(.systemBelow) }
            if f.contains(.dataless) { lost.insert(.onlineBelow) }
            if f.contains(.shared) { lost.insert(.sharedBelow) }
            if !f.isDisjoint(with: [.partial, .noFlags]) { lost.insert(.unknownBelow) }
            // An overflowed sum has no usable value here or in any folder above.
            if f.kind == .directory {
                pendingNext[detail[up]] += 1
                lost.formUnion(f.intersection([.noAllocation, .noLogical]))
            }
            if let a, !add(a, to: &allocated[up]) { lost.formUnion([.noAllocation, .incompleteA]); record(Event(node: up, stage: .merge, code: .overflow)) }
            if let l, !add(l, to: &logical[up]) { lost.formUnion([.noLogical, .incompleteL]); record(Event(node: up, stage: .merge, code: .overflow)) }
            flags[up].formUnion(lost)
        }
        accounts = totals.filter { $0.names > 0 }.sorted {
            $0.allocated == $1.allocated ? $0.id < $1.id : $0.allocated > $1.allocated
        }
    }

    private func chargeSharedFilesOnce() {
        guard !linkCounts.isEmpty else { return }
        var groups: [Identity: (owner: NodeID, names: UInt32, links: UInt32)] = [:]
        for (node, links) in linkCounts {
            guard let id = identity(node) else {
                if links > 1 { flags[node].insert(.shared) }
                continue
            }
            groups[id] = groups[id].map { (precedes(node, $0.owner) ? node : $0.owner, $0.names + 1, max($0.links, links)) } ?? (node, 1, links)
        }
        // A file read before its second name appeared reported one link, so check those too.
        let sharedIDs = Set(groups.keys.map(\.fileID))
        for node in nodes where flags[node].kind == .file && sharedIDs.contains(fileID[node]) && linkCounts[node] == nil {
            guard let id = identity(node), let group = groups[id] else { continue }
            groups[id] = (precedes(node, group.owner) ? node : group.owner, group.names + 1, group.links)
            linkCounts[node] = 1
        }
        for node in linkCounts.keys {
            guard let id = identity(node), let group = groups[id], group.names > 1 || group.links > 1 else { continue }
            owners[node] = group.owner
            flags[node].insert(.shared)
            if group.links > group.names { flags[node].insert(.unseen) }
            if node != group.owner { flags[node].insert(.uncharged) }
        }
    }

    private func add(_ value: UInt64, to total: inout UInt64) -> Bool {
        let (sum, overflow) = total.addingReportingOverflow(value)
        if !overflow { total = sum }
        return !overflow
    }
}
