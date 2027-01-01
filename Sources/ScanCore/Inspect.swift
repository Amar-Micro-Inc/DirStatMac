// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

/// A single metadata read relative to a pinned directory. Recheck on the calling
/// thread with downloads disabled, even when the caller isn't a scanner worker.
public struct Inspection: Sendable, Equatable {
    public let identity: Identity, kind: Kind, onlineOnly: Bool
    public let allocated: UInt64, logical: UInt64, links: UInt32, owner: UInt32?
    private let seconds: Int, nanos: Int, type: UInt32

    /// Caller owns the descriptor. Check for an online-only directory before
    /// opening it, then check the actual descriptor before using it.
    public static func openDirectory(_ path: String, expected: Identity?) -> Int32? {
        var status = stat()
        guard forbidDownloads(wholeProcess: false) == 0, path.utf8.first == 47, !path.utf8.contains(0),
              fstatat(AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              status.st_flags & datalessFlag == 0 else { return nil }
        let fd = Disk().openDirectory(path)
        guard fd >= 0 else { return nil }
        guard let info = try? ObjectInfo.of(descriptor: fd, on: Disk()).approve(.identity),
              expected == nil || info.identity == expected else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Whether this account is refused at a folder or on the way to it. Follows no links.
    public static func isDenied(_ folder: String) -> Bool {
        var status = stat()
        guard forbidDownloads(wholeProcess: false) == 0 else { return false }
        if fstatat(AT_FDCWD, folder, &status, AT_SYMLINK_NOFOLLOW_ANY) != 0 { return errno == EACCES || errno == EPERM }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_flags & datalessFlag == 0 else { return false }
        let fd = Disk().openDirectory(folder)
        if fd >= 0 { close(fd); return false }
        return errno == EACCES || errno == EPERM
    }

    /// What an open descriptor of any kind holds.
    public static func identity(of descriptor: Int32) -> Identity? {
        (try? ObjectInfo.of(descriptor: descriptor, on: Disk()))?.identity
    }

    public static func read(_ path: String, parent: Identity?) -> Inspection? {
        let parts = path.pathParts
        guard path.utf8.first == 47, let leaf = parts.last, !path.utf8.contains(0),
              !parts.contains(where: { $0 == "." || $0 == ".." }),
              let fd = openDirectory("/" + parts.dropLast().joined(separator: "/"), expected: parent) else { return nil }
        defer { close(fd) }
        return read(String(leaf), in: fd)
    }

    public static func read(_ leaf: String, in fd: Int32) -> Inspection? {
        guard forbidDownloads(wholeProcess: false) == 0, !leaf.utf8.contains(47), !leaf.utf8.contains(0),
              !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME | ATTR_CMN_OWNERID | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        request.fileattr = UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        request.forkattr = UInt32(ATTR_CMNEXT_REALFSID)
        var storage = InlineArray<160, UInt64>(repeating: 0)
        var span = storage.mutableSpan
        return span.withUnsafeMutableBytes { buffer in
            guard getattrlistat(fd, leaf, &request, buffer.baseAddress!, buffer.count,
                                UInt(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
            let length = Int(buffer.loadUnaligned(as: UInt32.self))
            guard length <= buffer.count,
                  var record = Record(UnsafeRawBufferPointer(rebasing: buffer[..<length]), answering: request) else { return nil }
            let common = record.returned.commonattr, file = record.returned.fileattr
            guard let ref = record.takeNameReference(),
                  let type = record.take(common, UInt32(ATTR_CMN_OBJTYPE), as: UInt32.self),
                  let time = record.take(common, UInt32(ATTR_CMN_MODTIME), as: timespec.self) else { return nil }
            // Taken in the order macOS stores them. Some disks report no owner, and the scan then has none either.
            let owner = record.take(common, UInt32(ATTR_CMN_OWNERID), as: UInt32.self)
            guard let flags = record.take(common, UInt32(ATTR_CMN_FLAGS), as: UInt32.self),
                  let id = record.take(common, UInt32(ATTR_CMN_FILEID), as: UInt64.self) else { return nil }
            let links = record.take(file, UInt32(ATTR_FILE_LINKCOUNT), as: UInt32.self)
            let allocated = record.take(file, UInt32(ATTR_FILE_ALLOCSIZE), as: UInt64.self)
            let logical = record.take(file, UInt32(ATTR_FILE_DATALENGTH), as: UInt64.self)
            guard let volume = record.take(record.returned.forkattr, UInt32(ATTR_CMNEXT_REALFSID), as: UInt64.self),
                  let name = record.name(ref), name.elementsEqual(leaf.utf8) else { return nil }
            let kind: Kind = switch type {
            case VREG.rawValue: .file
            case VDIR.rawValue: .directory
            case VLNK.rawValue: .symlink
            default: .special
            }
            guard kind == .directory || (links != nil && allocated != nil && logical != nil) else { return nil }
            return Inspection(identity: Identity(volume: volume, fileID: id), kind: kind,
                              onlineOnly: flags & datalessFlag != 0, allocated: allocated ?? 0,
                              logical: logical ?? 0, links: links ?? 0, owner: owner,
                              seconds: time.tv_sec, nanos: time.tv_nsec, type: type)
        }
    }
}
