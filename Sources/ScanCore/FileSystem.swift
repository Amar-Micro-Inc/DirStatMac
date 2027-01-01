// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

/// Raw calls only. The same parser, scope checks and worker loop run against scripted records.
protocol FileSystem: Sendable {
    func workerPolicy() -> Int32
    func session(_ generation: Int) -> Self
    func cwd() throws(Failure) -> String
    func volume(_ path: String) throws(Failure) -> statfs
    func mappings(_ next: () throws(Failure) -> Void, line: (String) throws(Failure) -> Void) throws(Failure)
    func attributes(_ path: UnsafePointer<CChar>?, _ fd: Int32, _ request: UnsafeMutablePointer<attrlist>,
                    _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int32
    func openDirectory(_ path: UnsafePointer<CChar>) -> Int32
    func bulk(_ fd: Int32, _ request: inout attrlist, _ buffer: UnsafeMutableRawBufferPointer) -> Int32
    func closeDirectory(_ fd: Int32)
}

struct Disk: FileSystem {
    func workerPolicy() -> Int32 { forbidDownloads(wholeProcess: false) }
    func session(_ generation: Int) -> Self { self }

    func cwd() throws(Failure) -> String {
        guard let path = getcwd(nil, 0) else { throw .lookupError(errno) }
        defer { free(path) }
        return String(cString: path)
    }

    func volume(_ path: String) throws(Failure) -> statfs {
        var info = statfs()
        guard statfs(path, &info) == 0 else { throw .lookupError(errno) }
        return info
    }

    func mappings(_ next: () throws(Failure) -> Void, line: (String) throws(Failure) -> Void) throws(Failure) {
        guard let file = fopen("/usr/share/firmlinks", "r") else { throw .lookupError(errno) }
        var bytes: UnsafeMutablePointer<CChar>?, size = 0
        defer { free(bytes); fclose(file) }
        while true {
            try next()
            let count = getline(&bytes, &size, file)
            if count < 0 {
                guard feof(file) != 0 && ferror(file) == 0 else { throw .lookupError(errno == 0 ? EIO : errno) }
                return
            }
            let value = String(cString: bytes!)
            guard value.utf8.count == count else { throw .unsafe }
            try line(value)
        }
    }

    func attributes(_ path: UnsafePointer<CChar>?, _ fd: Int32, _ request: UnsafeMutablePointer<attrlist>,
                    _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int32 {
        let options = UInt32(FSOPT_ATTR_CMN_EXTENDED)
        if let path { return getattrlist(path, request, buffer, size, options | UInt32(FSOPT_NOFOLLOW)) }
        return fgetattrlist(fd, request, buffer, size, options)
    }

    func openDirectory(_ path: UnsafePointer<CChar>) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    }
    func bulk(_ fd: Int32, _ request: inout attrlist, _ buffer: UnsafeMutableRawBufferPointer) -> Int32 {
        getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, 0)
    }
    func closeDirectory(_ fd: Int32) { close(fd) }
}

extension Failure {
    static func lookupError(_ number: Int32) -> Self { Failure(stage: .lookup, code: Code(errno: number), errno: number) }
    static let unsafe = Failure(stage: .lookup, code: .unsafeScope, errno: nil)
}
