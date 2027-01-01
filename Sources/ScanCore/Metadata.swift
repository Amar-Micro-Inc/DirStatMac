// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

/// A filesystem object. `volume` holds both words of the real filesystem ID.
public struct Identity: Hashable, Sendable {
    public var volume: UInt64
    public var fileID: UInt64
    public init(volume: UInt64, fileID: UInt64) { (self.volume, self.fileID) = (volume, fileID) }
}

public enum Kind: UInt32, Sendable { case unknown, file, directory, symlink, special }

public enum Stage: String, Sendable { case policy, lookup, open, identity, list, entry, merge, refresh, control }

public enum Code: String, Sendable {
    case policy, denied, vanished, disconnected, io, volumeExcluded, cloudExcluded, selectedLink, datalessDir, unsafeScope
    case changed, missingMetadata, invalidRecord, resourceLimit, overflow, cancelled

    init(errno code: Int32) {
        self = switch code {
        case EACCES, EPERM: .denied
        case ENOENT: .vanished
        case ENOTCONN, ENXIO, ENODEV, ESTALE, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH: .disconnected
        case EMFILE, ENFILE, ENOMEM: .resourceLimit
        default: .io
        }
    }
}

struct Failure: Error { var stage: Stage, code: Code, errno: Int32?, missing: Missing = [] }

let datalessFlag = UInt32(bitPattern: 0x4000_0000)  // SF_DATALESS

/// Stops this thread, or the whole process, from ever downloading online-only items.
/// Returns 0 or an errno value. Call before the first filesystem access.
public func forbidDownloads(wholeProcess: Bool) -> Int32 {
    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                   wholeProcess ? IOPOL_SCOPE_PROCESS : IOPOL_SCOPE_THREAD,
                   IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 ? 0 : errno
}

/// Walks one packed attribute record. Every read is bounds-checked against the record.
struct Record {
    let bytes: UnsafeRawBufferPointer
    let returned: attribute_set_t
    private(set) var offset = 4 + MemoryLayout<attribute_set_t>.size
    private(set) var valid = true

    /// Nil for a truncated record, or one with attributes nobody asked for, whose layout would be unknown.
    init?(_ bytes: UnsafeRawBufferPointer, answering request: attrlist) {
        guard bytes.count >= 4 + MemoryLayout<attribute_set_t>.size else { return nil }
        self.bytes = bytes
        returned = bytes.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
        guard returned.commonattr & ~request.commonattr == 0, returned.dirattr & ~request.dirattr == 0,
              returned.fileattr & ~request.fileattr == 0, returned.forkattr & ~request.forkattr == 0,
              returned.volattr == 0 else { return nil }
    }

    /// Nil when the attribute was not returned. Attributes must be taken in kernel packing order.
    mutating func take<T: BitwiseCopyable>(_ mask: UInt32, _ bit: UInt32, as type: T.Type) -> T? {
        guard mask & bit != 0 else { return nil }
        guard offset + MemoryLayout<T>.size <= bytes.count else { valid = false; return nil }
        defer { offset += MemoryLayout<T>.size }
        return bytes.loadUnaligned(fromByteOffset: offset, as: type)
    }

    /// Takes the reference only. Its bytes follow all fixed fields, so they are checked by `name(_:)` at the end.
    mutating func takeNameReference() -> (base: Int, reference: attrreference_t)? {
        let base = offset
        return take(returned.commonattr, UInt32(ATTR_CMN_NAME), as: attrreference_t.self).map { (base, $0) }
    }

    /// Name is the only variable field. Allow up to seven trailing alignment bytes.
    /// The name without its terminating zero, if it is one ordinary path component lying after every fixed field.
    func name(_ item: (base: Int, reference: attrreference_t)) -> UnsafeRawBufferPointer? {
        let start = item.base + Int(item.reference.attr_dataoffset), end = start + Int(item.reference.attr_length) - 1
        guard valid, start >= offset, end > start, end < bytes.count, bytes.count - end <= 8, bytes[end] == 0 else { return nil }
        let name = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
        guard memchr(name.baseAddress!, 0, name.count) == nil, memchr(name.baseAddress!, 0x2F, name.count) == nil,
              !(name[0] == 0x2E && (name.count == 1 || name.count == 2 && name[1] == 0x2E)) else { return nil }
        return name
    }
}

private let fileAttributes = UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_ALLOCSIZE) | UInt32(ATTR_FILE_DATALENGTH)

/// What must be known about a directory before it may be opened or listed.
struct ObjectInfo {
    var account: UInt32?
    var identity: Identity?
    var type: UInt32?
    var flags: UInt32?
    var missingID: Missing = .fileID
    var links: UInt32?, allocated: UInt64?, logical: UInt64?

    /// Returns what a scan needs, or explains why this object may not be opened or listed.
    func approve(_ stage: Stage) throws(Failure) -> (identity: Identity, flags: UInt32) {
        guard let identity, let type, let flags else {
            var missing = Missing()
            if self.identity == nil { missing.formUnion(missingID) }
            if self.type == nil { missing.insert(.type) }
            if self.flags == nil { missing.insert(.flags) }
            throw Failure(stage: stage, code: .missingMetadata, errno: nil, missing: missing)
        }
        guard type == VDIR.rawValue else { throw Failure(stage: stage, code: .io, errno: ENOTDIR) }
        guard flags & datalessFlag == 0 else { throw Failure(stage: stage, code: .datalessDir, errno: nil) }
        return (identity, flags)
    }

    static func at(_ path: UnsafePointer<CChar>, on fs: some FileSystem, file: Bool = false) throws(Failure) -> ObjectInfo {
        try read(stage: .lookup, file: file) { fs.attributes(path, -1, $0, $1, $2) }
    }

    static func of(descriptor: Int32, on fs: some FileSystem) throws(Failure) -> ObjectInfo {
        try read(stage: .identity) { fs.attributes(nil, descriptor, $0, $1, $2) }
    }

    private static func read(
        stage: Stage, file: Bool = false, _ call: (UnsafeMutablePointer<attrlist>, UnsafeMutableRawPointer, Int) -> Int32
    ) throws(Failure) -> ObjectInfo {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_OWNERID) | UInt32(ATTR_CMN_FLAGS) | UInt32(ATTR_CMN_FILEID)
        request.forkattr = UInt32(ATTR_CMNEXT_REALFSID)
        if file { request.fileattr = fileAttributes }
        var storage = InlineArray<16, UInt64>(repeating: 0)
        var span = storage.mutableSpan
        let result: Result<ObjectInfo, Failure> = span.withUnsafeMutableBytes { buffer in
            guard call(&request, buffer.baseAddress!, buffer.count) == 0 else {
                return .failure(Failure(stage: stage, code: Code(errno: errno), errno: errno))
            }
            let length = Int(buffer.loadUnaligned(as: UInt32.self))
            guard length <= buffer.count, var record = Record(UnsafeRawBufferPointer(rebasing: buffer[..<length]), answering: request) else {
                return .failure(Failure(stage: stage, code: .invalidRecord, errno: nil))
            }
            let common = record.returned.commonattr
            let type = record.take(common, UInt32(ATTR_CMN_OBJTYPE), as: UInt32.self)
            let account = record.take(common, UInt32(ATTR_CMN_OWNERID), as: UInt32.self)
            let flags = record.take(common, UInt32(ATTR_CMN_FLAGS), as: UInt32.self)
            let fileID = record.take(common, UInt32(ATTR_CMN_FILEID), as: UInt64.self)
            let links = record.take(record.returned.fileattr, UInt32(ATTR_FILE_LINKCOUNT), as: UInt32.self)
            let allocated = record.take(record.returned.fileattr, UInt32(ATTR_FILE_ALLOCSIZE), as: UInt64.self)
            let logical = record.take(record.returned.fileattr, UInt32(ATTR_FILE_DATALENGTH), as: UInt64.self)
            let volume = record.take(record.returned.forkattr, UInt32(ATTR_CMNEXT_REALFSID), as: UInt64.self)
            guard record.valid else { return .failure(Failure(stage: stage, code: .invalidRecord, errno: nil)) }
            let identity = if let volume, let fileID { Identity(volume: volume, fileID: fileID) } else { nil as Identity? }
            var missing = Missing()
            if fileID == nil { missing.insert(.fileID) }
            if volume == nil { missing.insert(.volume) }
            return .success(ObjectInfo(account: account, identity: identity, type: type, flags: flags, missingID: missing, links: links, allocated: allocated, logical: logical))
        }
        return try result.get()
    }
}

/// One listed entry in transit from a worker to the coordinator.
struct Entry {
    var fileID: UInt64 = 0, allocated: UInt64 = 0, logical: UInt64 = 0
    var nameStart: UInt32 = 0, nameLength: UInt16 = 0
    var kind = Kind.unknown
    var flags: UInt32 = 0, links: UInt32 = 0, modified: UInt32 = 0
    var account: UInt32?
    var isMount: Bool?
    var missing = Missing()
}

struct Missing: OptionSet, Sendable {
    var rawValue: UInt8 = 0
    static let fileID = Missing(rawValue: 1), allocation = Missing(rawValue: 2), logical = Missing(rawValue: 4)
    static let links = Missing(rawValue: 8), flags = Missing(rawValue: 16), type = Missing(rawValue: 32), volume = Missing(rawValue: 64)

    /// Sorted field names, as exported.
    var names: [String] {
        [(Missing.allocation, "allocation"), (.fileID, "fileID"), (.flags, "flags"), (.links, "links"), (.logical, "logical"), (.volume, "realFSID"), (.type, "type")]
            .filter { contains($0.0) }.map(\.1)
    }
}

/// Results from one or more directories. Reused, so its storage is allocated only a few times per scan.
final class Batch: @unchecked Sendable {  // owned by exactly one thread at a time, handed over under the exchange lock
    /// Entries and failures belong to the section whose end first passes them.
    struct Section { var node: UInt32, entryEnd: Int, failureEnd: Int, finished: Bool, failure: Failure? }

    var generation = 0
    var entries: [Entry] = [], names: [UInt8] = [], sections: [Section] = [], failures: [(name: Range<Int>, failure: Failure)] = []

    /// Checked after every record, so a batch never exceeds these by more than one name.
    var isFull: Bool { entries.count + failures.count >= 512 || names.count >= 32 * 1024 }

    func close(_ node: UInt32, finished: Bool = true, failure: Failure? = nil) {
        sections.append(.init(node: node, entryEnd: entries.count, failureEnd: failures.count, finished: finished, failure: failure))
    }
    func reset() {
        entries.removeAll(keepingCapacity: true); names.removeAll(keepingCapacity: true)
        sections.removeAll(keepingCapacity: true); failures.removeAll(keepingCapacity: true)
    }
}

/// A directory approved for opening.
struct Target: Sendable {
    var node: UInt32
    var path: [CChar]
    var expected: Identity
    /// Confirm by path before opening: a bulk record cannot reveal a firmlink or covered directory.
    var verifyFirst: Bool
    var reached: Set<Identity>
}

/// Lists directories with bulk metadata calls. Each worker owns one.
struct DirectoryReader<FS: FileSystem>: ~Copyable {
    let filesystem: FS
    private let exchange: Exchange
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)

    init(_ exchange: Exchange, _ filesystem: FS) { self.exchange = exchange; self.filesystem = filesystem }
    deinit { buffer.deallocate() }

    /// Appends results to `batch`, publishing it whenever it fills. Returns false if the scan was cancelled.
    func read(_ target: Target, into batch: inout Batch) -> Bool {
        do throws(Failure) { return try list(target, into: &batch) }
        catch { batch.close(target.node, failure: error); return true }
    }

    /// Called before every filesystem call. While paused, hands over what is ready and waits here.
    private func proceed(_ batch: inout Batch, listing node: UInt32? = nil) -> Bool {
        if exchange.isRunning(batch.generation) { return true }
        if let node { batch.close(node, finished: false) }
        let generation = batch.generation
        return exchange.publish(&batch) && exchange.waitWhilePaused(generation)
    }

    private func list(_ target: Target, into batch: inout Batch) throws(Failure) -> Bool {
        guard proceed(&batch) else { return false }
        let fs = filesystem.session(batch.generation)
        if target.verifyFirst {
            let info = try ObjectInfo.at(target.path, on: fs)
            if let identity = info.identity, identity != target.expected {
                throw Failure(stage: .lookup, code: identity.volume == target.expected.volume ? .changed : .volumeExcluded, errno: nil)
            }
            _ = try info.approve(.lookup)
            // Nothing may come between this look and the open. A pause here could let the folder go online only unseen.
        }
        let descriptor = fs.openDirectory(target.path)
        guard descriptor >= 0 else { throw Failure(stage: .open, code: Code(errno: errno), errno: errno) }
        defer { fs.closeDirectory(descriptor) }
        guard proceed(&batch) else { return false }
        guard try ObjectInfo.of(descriptor: descriptor, on: fs).approve(.identity).identity == target.expected else {
            throw Failure(stage: .identity, code: .changed, errno: nil)
        }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_OWNERID) | UInt32(ATTR_CMN_FLAGS) | UInt32(ATTR_CMN_FILEID)
        request.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        request.fileattr = fileAttributes
        while true {
            guard proceed(&batch, listing: target.node) else { return false }
            let count = fs.bulk(descriptor, &request, buffer)
            if count == 0 { batch.close(target.node); return true }
            if count < 0 { throw Failure(stage: .list, code: Code(errno: errno), errno: errno) }
            var start = 0
            for _ in 0..<count {
                let length = start + 4 <= buffer.count ? Int(buffer.loadUnaligned(fromByteOffset: start, as: UInt32.self)) : 0
                let previous = batch.entries.count
                guard length > 0, start + length <= buffer.count,
                      var record = Record(UnsafeRawBufferPointer(rebasing: buffer[start..<(start + length)]), answering: request),
                      append(&record, to: batch)
                else { throw Failure(stage: .list, code: .invalidRecord, errno: nil) }
                start += length
                if !target.reached.isEmpty, batch.entries.count > previous, let entry = batch.entries.last, entry.kind == .directory,
                   !entry.missing.contains(.fileID),
                   target.reached.contains(Identity(volume: target.expected.volume, fileID: entry.fileID)) {
                    // A stale bulk ID must never silently hide a different physical subtree.
                    let range = Int(entry.nameStart)..<batch.names.count
                    var path = target.path
                    path[path.count - 1] = 47
                    path += batch.names[range].map(CChar.init(bitPattern:))
                    path.append(0)
                    batch.entries.removeLast()
                    guard exchange.isRunning(batch.generation) || exchange.waitWhilePaused(batch.generation) else { return false }
                    do throws(Failure) {
                        let id = try ObjectInfo.at(path, on: fs).approve(.lookup).identity
                        guard id == Identity(volume: target.expected.volume, fileID: entry.fileID) else {
                            throw Failure(stage: .lookup, code: .changed, errno: nil)
                        }
                        batch.names.removeSubrange(range)
                    } catch { batch.failures.append((range, error)) }
                }
                if batch.isFull {
                    batch.close(target.node, finished: false)
                    guard exchange.publish(&batch) else { return false }
                }
            }
        }
    }

    /// Returns false for a malformed record.
    private func append(_ record: inout Record, to batch: Batch) -> Bool {
        let common = record.returned.commonattr, file = record.returned.fileattr
        var entry = Entry()
        let error = Int32(bitPattern: record.take(common, UInt32(ATTR_CMN_ERROR), as: UInt32.self) ?? 0)
        let reference = record.takeNameReference()
        let type = record.take(common, UInt32(ATTR_CMN_OBJTYPE), as: UInt32.self)
        if let time = record.take(common, UInt32(ATTR_CMN_MODTIME), as: timespec.self) { entry.modified = UInt32(clamping: time.tv_sec) }
        entry.account = record.take(common, UInt32(ATTR_CMN_OWNERID), as: UInt32.self)
        let flags = record.take(common, UInt32(ATTR_CMN_FLAGS), as: UInt32.self)
        let fileID = record.take(common, UInt32(ATTR_CMN_FILEID), as: UInt64.self)
        entry.isMount = record.take(record.returned.dirattr, UInt32(ATTR_DIR_MOUNTSTATUS), as: UInt32.self).map { $0 != 0 }
        let links = record.take(file, UInt32(ATTR_FILE_LINKCOUNT), as: UInt32.self)
        let allocated = record.take(file, UInt32(ATTR_FILE_ALLOCSIZE), as: UInt64.self)
        let logical = record.take(file, UInt32(ATTR_FILE_DATALENGTH), as: UInt64.self)

        let name = reference.flatMap { record.name($0) }
        guard record.valid, name != nil || reference == nil && error != 0 else { return false }
        let start = batch.names.count
        if let name { batch.names.append(contentsOf: name) }
        if error != 0 {
            batch.failures.append((start..<batch.names.count, Failure(stage: .entry, code: Code(errno: error), errno: error)))
            return true
        }
        entry.nameStart = UInt32(start)
        entry.nameLength = UInt16(batch.names.count - start)
        entry.kind = switch type { case nil: .unknown; case VREG.rawValue: .file; case VDIR.rawValue: .directory; case VLNK.rawValue: .symlink; default: .special }
        if type == nil { entry.missing.insert(.type) }
        if let flags { entry.flags = flags } else { entry.missing.insert(.flags) }
        if let fileID { entry.fileID = fileID } else { entry.missing.insert(.fileID) }
        if entry.kind == .file {
            if let links { entry.links = links } else { entry.missing.insert(.links) }
            if let allocated { entry.allocated = allocated } else { entry.missing.insert(.allocation) }
            if let logical { entry.logical = logical } else { entry.missing.insert(.logical) }
        }
        batch.entries.append(entry)
        return true
    }
}
