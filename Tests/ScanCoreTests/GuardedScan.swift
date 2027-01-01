// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Synchronization
import Testing
@testable import ScanCore

/// Independent path check at the last boundary before open. One worker so a refusal
/// cannot race another open. The scan thread may return as soon as cancel is called.
private final class OpenGuard: Sendable {
    /// The known cloud folders and other volumes, each ending in a slash. Compared as bytes.
    private let denied: [String]
    private struct State {
        var opens = 0, refusals = 0, refused = ""
        weak var scanner: ScanCore.Scanner?
    }
    private let state = Mutex(State())

    init(home: String, mounts: [String] = []) {
        // Every folder on Data has two paths, whichever one the system lists.
        let data = "/system/volumes/data"
        let cloud = ["cloudstorage", "mobile documents"].map { home.lowercased() + "/library/" + $0 }
        let volumes = mounts.map { $0.lowercased() }.filter { !["/", data].contains($0) }
        denied = (cloud + volumes).flatMap { path in
            let familiar = path.utf8.starts(with: (data + "/").utf8) ? String(path.dropFirst(data.count)) : path
            return [familiar + "/", data + familiar + "/"]
        }
    }

    /// The first path that was refused.
    var refused: String { state.withLock { $0.refused } }
    var isReleased: Bool { state.withLock { $0.scanner == nil } }
    var counts: (opens: Int, refusals: Int) { state.withLock { ($0.opens, $0.refusals) } }

    func scan(_ path: String, home: String, on fs: some FileSystem) -> Tree {
        let scanner = ScanCore.Scanner(fs: Guarded(base: fs, gate: self), workers: 1, resultSlots: nil)
        state.withLock { $0.scanner = scanner }
        return scanner.scan(path, home: home)
    }

    func allow(_ path: UnsafePointer<CChar>) -> Bool {
        let name = String(cString: path).lowercased()
        let parts = name.unicodeScalars.split(separator: "/").map { String($0) }
        let cloud = zip(parts, parts.dropFirst()).contains { $0 == "library" && ["cloudstorage", "mobile documents"].contains($1) }
        let blocked = cloud || denied.contains { (name + "/").utf8.starts(with: $0.utf8) }
        return state.withLock {
            if blocked || $0.refusals > 0 {
                if $0.refusals == 0 { $0.refused = name }
                $0.refusals += 1
                $0.scanner?.cancel()
                return false
            }
            $0.opens += 1
            return true
        }
    }
}

private struct Guarded<Base: FileSystem>: FileSystem {
    let base: Base, gate: OpenGuard
    func session(_ generation: Int) -> Self { Self(base: base.session(generation), gate: gate) }
    func workerPolicy() -> Int32 { base.workerPolicy() }
    func cwd() throws(Failure) -> String { try base.cwd() }
    func volume(_ path: String) throws(Failure) -> statfs { try base.volume(path) }
    func mappings(_ next: () throws(Failure) -> Void, line: (String) throws(Failure) -> Void) throws(Failure) {
        try base.mappings(next, line: line)
    }
    func attributes(_ path: UnsafePointer<CChar>?, _ fd: Int32, _ request: UnsafeMutablePointer<attrlist>,
                    _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int32 {
        base.attributes(path, fd, request, buffer, size)
    }
    func openDirectory(_ path: UnsafePointer<CChar>) -> Int32 {
        guard gate.allow(path) else { errno = EPERM; return -1 }
        return base.openDirectory(path)
    }
    func bulk(_ fd: Int32, _ request: inout attrlist, _ buffer: UnsafeMutableRawBufferPointer) -> Int32 {
        base.bulk(fd, &request, buffer)
    }
    func closeDirectory(_ fd: Int32) { base.closeDirectory(fd) }
}

@Test(arguments: ["/Users/test", "/Users/other", "/Users/\u{301}other", "/private/var/root", "/old/home"]) func guardCancelsBeforeOpen(home: String) {
    for prefix in ["", "/System/Volumes/Data"] {
        for folder in ["CloudStorage", "Mobile Documents"] {
            for suffix in ["", "/child"] {
                var fs = Script()
                let path = prefix + home + "/Library/" + folder + suffix
                var current = ""
                for (index, part) in path.pathParts.enumerated() {
                    current += "/" + part
                    fs.add(current, Item(UInt64(index + 2)))
                }
                let gate = OpenGuard(home: "/Users/test")
                let tree = gate.scan(path, home: "/Users/test", on: fs)
                #expect(tree.state == .cancelled)
                #expect(gate.counts.opens == 0 && gate.counts.refusals == 1)
                #expect(!fs.trace.calls.contains { $0.op == .open })
            }
        }
    }
}

@Test func guardRefusesOtherVolumes() {
    let mounts = ["/", "/dev", "/System/Volumes/Data", "/System/Volumes/Preboot", "/Volumes/Backup", "/System/Volumes/Data/Users/test/Mount"]
    for path in ["/dev", "/System/Volumes/Preboot/child", "/Volumes/Backup", "/System/Volumes/Data/Volumes/Backup/child",
                 "/Users/test/Mount", "/System/Volumes/Data/Users/test/Mount/\u{301}child"] {
        let gate = OpenGuard(home: "/Users/test", mounts: mounts)
        #expect(!gate.allow(path) && gate.counts == (0, 1) && gate.refused == path.lowercased())
    }
    let gate = OpenGuard(home: "/Users/test", mounts: mounts)
    for path in ["/", "/Volumes", "/System/Volumes", "/System/Volumes/Data/Users", "/System/Volumes/Recovery", "/Users/test/dev"] {
        #expect(gate.allow(path))
    }
}

/// The mounted volumes, from the system's own list. Doesn't touch the volumes.
private func mountPoints() -> [String] {
    var list: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&list, MNT_NOWAIT)
    return (0..<Int(count)).map { index in
        withUnsafeBytes(of: list![index].f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// Root's own home, seen by a scan of the whole disk as administrator, and a home kept somewhere else.
@Test(arguments: ["/private/var/root", "/old/home"], ["CloudStorage", "Mobile Documents", "cloudstorage"])
func cloudFoldersOutsideUsersAreSkipped(home: String, folder: String) {
    var fs = Script(), current = ""
    let top = "/" + home.pathParts[0]
    for (index, part) in (home + "/Library/" + folder).pathParts.enumerated() {
        current += "/" + part
        fs.add(current, Item(UInt64(index + 2)))
    }
    fs.add(home + "/Library/CloudStorageBackup", Item(50))
    let tree = fs.scan(top, home: "/var/root")
    #expect(tree.eventCounts[.cloudExcluded] == 1)
    let opened = Set(fs.trace.calls.filter { $0.op == .open }.map(\.path))
    #expect(!opened.contains(current) && opened.contains(home + "/Library/CloudStorageBackup"))
}

/// The scanner holds the guard, so the guard must not hold the scanner.
@Test func guardReleasesItsScanner() {
    var fs = Script()
    fs.add("/fixture", Item(2))
    let gate = OpenGuard(home: "/Users/test")
    #expect(gate.scan("/fixture", home: "/Users/test", on: fs).state == .complete)
    #expect(gate.counts == (1, 0) && gate.isReleased)
}

/// A slash and a combining mark after it are one Character, which must not hide a cloud folder.
@Test(arguments: ["CloudStorage", "Mobile Documents"]) func combiningMarkCannotHideACloudFolder(folder: String) {
    for root in ["/Users", "/System/Volumes/Data/Users"] {
        for home in ["/Users/test", "/Users/\u{301}other"] {
            var fs = Script(), current = ""
            for (index, part) in (root + "/\u{301}other/Library/" + folder).pathParts.enumerated() {
                current += "/" + part
                fs.add(current, Item(UInt64(index + 2)))
            }
            let gate = OpenGuard(home: "/Users/test")
            let tree = gate.scan(root, home: home, on: fs)
            #expect(gate.counts == (3, 0))
            #expect(tree.eventCounts[.cloudExcluded] == 1)
            #expect(!fs.trace.calls.contains { $0.op == .open && $0.path.hasSuffix(folder) })
        }
    }
}

@Test func guardedLocalFixture() throws {
    let fixture = try Fixture()
    try fixture.file("Library/CloudStorageBackup/item", 3)
    let gate = OpenGuard(home: fixture.root)
    let tree = gate.scan(fixture.root, home: fixture.root, on: Disk())
    #expect(tree.state == .complete && tree.logicalSize(0) == 3)
    #expect(gate.counts.opens == 3 && gate.counts.refusals == 0)
}

/// Real scans, only when asked: the home folder, or the whole startup disk.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DIRSTATMAC_GUARDED_HOME"] == "yes"))
func guardedHomeScan() throws { try guardedScan(wholeDisk: false) }

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIRSTATMAC_GUARDED_DISK"] == "yes"))
func guardedDiskScan() throws { try guardedScan(wholeDisk: true) }

private func guardedScan(wholeDisk: Bool) throws {
    try #require(forbidDownloads(wholeProcess: true) == 0)
    let account = try #require(getpwuid(getuid()))
    let home = String(cString: account.pointee.pw_dir)
    try #require(home.hasPrefix("/Users/") && home.split(separator: "/").count == 2)
    let mounts = mountPoints()
    try #require(mounts.contains("/") && mounts.count > 1)
    let gate = OpenGuard(home: home, mounts: mounts)
    let start = ContinuousClock.now
    let tree = gate.scan(wholeDisk ? "/" : home, home: home, on: Disk())
    let counts = gate.counts
    print("opens=\(counts.opens) refusals=\(counts.refusals) state=\(tree.state) entries=\(tree.entryCount) events=\(tree.eventCounts) allocated=\(tree.allocation(0) ?? 0) time=\(start.duration(to: .now))")
    for (group, count) in deniedCounts(tree).sorted(by: { $0.key < $1.key }) {
        print("denied \(group.debugDescription) \(count)")
    }
    #expect(counts.refusals == 0 && counts.opens > 0, "refused \(gate.refused)")
    #expect(tree.state == .complete || tree.state == .partial)
    if wholeDisk { expectSame(tree, try transfer(tree) { try Relay.receive(from: $0) { _ in } }) }
}

private func deniedCounts(_ tree: Tree) -> [String: Int] {
    var groups: [String: Int] = [:]
    func add(_ node: NodeID, _ count: Int) {
        let folder = tree.kind(node) == .directory ? node : tree.parent(of: node) ?? 0
        let group = tree.chain(folder).prefix(2).map(tree.displayName).joined(separator: "/")
        groups[group.isEmpty ? "." : group, default: 0] += count
    }
    for event in tree.events where event.code == .denied { add(event.node ?? 0, 1) }
    for (group, count) in tree.omitted where group.code == .denied { add(group.folder, count) }
    return groups
}

@Test func deniedGroupsStopAtTwoFolders() throws {
    var fs = Script()
    for (index, path) in ["/fixture", "/fixture/A", "/fixture/A/B", "/fixture/A/B/C", "/fixture/A/B/D"].enumerated() {
        fs.add(path, Item(UInt64(index + 2)))
        if index > 2 { fs.errors[Call(.open, path)] = EACCES }
    }
    var file = Item(10, bytes: 1)
    file.error = EPERM
    fs.add("/fixture/A/private", file)
    let tree = fs.scan("/fixture")
    tree.recordOmitted(.denied, in: try #require(tree.find("A/B/C")), count: 3)
    #expect(deniedCounts(tree) == ["A": 1, "A/B": 5])
}
