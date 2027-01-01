// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import ScanCore
import Synchronization
import Testing
@testable import Trash

private final class Fixture: Sendable {
    let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString)
    var fm: FileManager { .default }
    var home: String { root.path }
    func url(_ name: String) -> URL { root.appending(path: name, directoryHint: .notDirectory) }
    func folder(_ name: String) throws { try fm.createDirectory(at: url(name), withIntermediateDirectories: true) }
    func write(_ name: String, _ value: UInt8 = 1) throws { try Data(repeating: value, count: 8192).write(to: url(name)) }
    func rename(_ a: String, _ b: String) throws { try fm.moveItem(at: url(a), to: url(b)) }
    func link(_ a: String, _ b: String) throws { try fm.linkItem(at: url(a), to: url(b)) }
    func symlink(_ a: String, _ b: String) throws { try fm.createSymbolicLink(at: url(b), withDestinationURL: url(a)) }
    func scan() -> Tree { ScanCore.Scanner().scan(home, home: home) }
    func node(_ name: String, _ tree: Tree) throws -> NodeID {
        try #require(tree.nodes.first { tree.path($0) == url(name).path })
    }
    func plan(_ trash: Trash, _ names: [String], in old: Tree? = nil) throws -> TrashPlan {
        let tree = old ?? scan()
        return try trash.prepare(names.map { try node($0, tree) }, in: tree, home: home)
    }
    func move(_ source: URL) throws -> URL {
        let destination = url("bin/" + source.lastPathComponent)
        try fm.moveItem(at: source, to: destination)
        return destination
    }
    var trash: Trash { Trash(mover: move) }

    init() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try folder("bin")
        try folder("box")
        try write("box/file")
        try write("other")
    }
    deinit { try? fm.removeItem(at: root) }
}

/// Without Full Disk Access the app cannot look inside the Trash.
@Test func unreadableTrash() throws {
    let f = try Fixture()
    try f.symlink("other", "link")
    defer { chmod(f.url("bin").path, 0o700) }
    for name in ["box", "link", "other"] {
        let trash = Trash { source in
            chmod(f.url("bin").path, 0o700)
            let destination = try f.move(source)
            chmod(f.url("bin").path, 0)
            #expect(!f.fm.isReadableFile(atPath: destination.path))
            return destination
        }
        let plan = try f.plan(trash, [name])
        guard case .moved = trash.move(plan)[0] else { Issue.record("\(name) was moved but reported otherwise"); continue }
        chmod(f.url("bin").path, 0o700)
    }
}

@Test func ownFolderCalledUsers() throws {
    let home = "/Users/example"
    try Selection.check(home + "/Projects/users/data", home: home)
    try Selection.check(home + "/Projects/users", home: home)
    for path in ["/Users/other", "/Users/other/Library", "/Volumes/Backup/Users/example", home, home + "/Documents"] {
        #expect(throws: TrashRefusal.protected(path)) { try Selection.check(path, home: home) }
    }
}

@Test func earlyRefusals() throws {
    let f = try Fixture(), trash = f.trash, tree = f.scan()
    #expect(throws: TrashRefusal.nothing) { try trash.prepare([], in: tree, home: f.home) }
    #expect(throws: TrashRefusal.wholeScan) { try trash.prepare([0], in: tree, home: f.home) }
    #expect(throws: TrashRefusal.unfinished) { try trash.prepare([.max], in: tree, home: f.home) }
    for state in [ScanState.failed, .cancelled, .stale] {
        tree.state = state
        #expect(throws: TrashRefusal.unfinished) { try f.plan(trash, ["box"], in: tree) }
    }
    tree.state = .partial
    _ = try f.plan(trash, ["box"], in: tree)
    let box = try f.node("box", tree)
    for flag in [NodeFlags.excluded, .unlisted, .incompleteA, .incompleteL, .partial, .unknownBelow, .noFlags] {
        tree.flags[box].insert(flag)
        #expect(throws: TrashRefusal.notFullyRead(f.url("box").path)) { try f.plan(trash, ["box"], in: tree) }
        tree.flags[box].remove(flag)
    }
    for flag in [NodeFlags.dataless, .onlineBelow] {
        tree.flags[box].insert(flag)
        #expect(throws: TrashRefusal.onlineOnly(f.url("box").path)) { try f.plan(trash, ["box"], in: tree) }
        tree.flags[box].remove(flag)
    }
    tree.volumes.append(0)
    tree.flags[box] = tree.flags[box].on(volume: 1)
    #expect(throws: TrashRefusal.protected(f.url("box").path)) { try f.plan(trash, ["box"], in: tree) }
}

@Test func protectedPaths() {
    for path in ["/", "/Volumes", "/Volumes/Test", "/System/a", "/usr/lib", "/bin", "/sbin/a", "/private",
                 "/private/etc/a", "/private/var/db", "/private/tmp", "/Library", "/Applications", "/Users",
                 "/users/test", "/Users/test/Documents", "/Users/Test/Library", "/Users/Test/Downloads",
                 "/custom", "/custom/home", "/custom/home/Desktop", "/Volumes/Test/Users/Test/Music"] {
        #expect(throws: TrashRefusal.protected(path)) { try Selection.check(path, home: "/custom/home") }
    }
    for path in ["/Users/Test/LIBRARY/Cloudstorage/a", "/test/library/MOBILE DOCUMENTS", "/Library/CloudStorage"] {
        #expect(throws: TrashRefusal.cloud(path)) { try Selection.check(path, home: "") }
    }
    for path in ["/Users/Test/.Trash/a", "/Volumes/Test/.Trashes/1", "/any/.TRASH"] {
        #expect(throws: TrashRefusal.alreadyInTrash(path)) { try Selection.check(path, home: "") }
    }
}

@Test func unsafeDescendant() throws {
    let f = try Fixture(), trash = f.trash, tree = f.scan()
    try f.folder("box/.Trash")
    #expect(throws: TrashRefusal.alreadyInTrash(f.url("box/.Trash").path)) { try f.plan(trash, ["box"]) }
    try f.folder("box/LiBrArY/CLOUDSTORAGE")
    #expect(throws: TrashRefusal.cloud(f.url("box").path)) { try f.plan(trash, ["box"], in: tree) }
    #expect(throws: TrashRefusal.notFullyRead(f.url("box").path)) { try f.plan(trash, ["box"]) }
}

@Test func freshCountsAndNestedLinks() throws {
    let f = try Fixture(), trash = f.trash, old = f.scan()
    try f.folder("box/sub")
    try f.link("box/file", "box/sub/inner")
    try f.link("box/file", "outside")
    try f.link("box/file", "unselected")
    try f.write("box/.hidden")
    let tree = f.scan()
    let plan = try f.plan(trash, ["box/file", "box", "box", "outside"])
    #expect(plan.items.count == 2)
    #expect(plan.items[0].files == 3)
    #expect(plan.items[0].folders == 1)
    #expect(plan.items[1].bytes == 0)
    let bytes = try #require(tree.allocation(try f.node("box", tree)))
    #expect(plan.items[0].bytes == bytes)
    // The warnings from an older scan would not describe this folder.
    #expect(throws: TrashRefusal.changed(f.url("box").path)) { try f.plan(trash, ["box"], in: old) }
    for outcome in trash.move(plan) {
        guard case .moved = outcome else { Issue.record("Unexpected \(outcome)"); continue }
    }
    #expect(f.fm.fileExists(atPath: f.url("unselected").path))
}

@Test(arguments: ["swap", "parent", "hidden", "edit", "vanish", "symlink", "rename", "size", "swapChild"])
func changedAfterConfirmation(_ change: String) throws {
    let f = try Fixture()
    let trash = Trash { _ in Issue.record("Unexpected move"); return nil }
    let name = ["hidden", "edit", "rename", "swapChild"].contains(change) ? "box" : "box/file"
    let plan = try f.plan(trash, [name])
    switch change {
    case "swap", "swapChild":
        try f.rename("box/file", "old")
        try f.rename("other", "box/file")
    case "parent":
        try f.rename("box", "old")
        try f.folder("box")
        try f.rename("old/file", "box/file")
    case "hidden": try f.write("box/.new")
    case "edit":
        let handle = try FileHandle(forWritingTo: f.url("box/file"))
        try handle.write(contentsOf: Data([9]))
        try handle.close()
    case "vanish": try f.rename("box/file", "away")
    case "symlink":
        try f.rename("box/file", "away")
        try f.symlink("away", "box/file")
    case "rename": try f.rename("box/file", "box/renamed")
    default: try Data([1]).write(to: f.url("box/file"))
    }
    guard case .refused(_, .changed(let path)) = trash.move(plan).first else { Issue.record("Expected refusal"); return }
    #expect(path == f.url(name).path)
}

@Test func changedBeforeConfirmation() throws {
    let f = try Fixture(), tree = f.scan(), trash = f.trash
    try f.rename("box", "away")
    try f.folder("box")
    try f.link("away/file", "box/file")
    for name in ["box", "box/file"] {
        #expect(throws: TrashRefusal.changed(f.url(name).path)) { try f.plan(trash, [name], in: tree) }
    }
}

@Test func oddNamesAndSymlink() throws {
    let f = try Fixture(), trash = f.trash
    let names = ["line\nbreak", "\u{301}mark", "a\u{301}", "link"]
    for name in names.dropLast() { try f.write(name) }
    try f.symlink("box", "link")
    let plan = try f.plan(trash, names)
    for result in trash.move(plan) {
        guard case .moved = result else { Issue.record("Unexpected \(result)"); continue }
    }
    #expect(try f.fm.destinationOfSymbolicLink(atPath: f.url("bin/link").path) == f.url("box").path)
    #expect(f.fm.fileExists(atPath: f.url("box/file").path))
}

@Test func invalidUTF8IsNeverReplaced() throws {
    let f = try Fixture()
    var bytes = Array((f.home + "/box/").utf8CString.dropLast()) + [-1, 0]
    let fd = open(&bytes, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    if fd >= 0 {
        close(fd)
        defer { _ = unlink(&bytes) }
        #expect(throws: TrashRefusal.self) { try f.plan(f.trash, ["box"]) }
    } else {
        #expect(errno == EILSEQ || errno == EINVAL)
    }
}

@Test func unavailableAndUnverified() throws {
    let f = try Fixture()
    let error = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unavailable"])
    let trash = Trash { _ in throw error }
    guard case .failed(_, "Unavailable") = trash.move(try f.plan(trash, ["other"])).first else {
        Issue.record("Missing system reason"); return
    }
    #expect(f.fm.fileExists(atPath: f.url("other").path))
    let unknown = Trash { source in _ = try f.move(source); return nil }
    guard case .failed = unknown.move(try f.plan(unknown, ["other"])).first else { Issue.record("Unverified"); return }
}

@Test(arguments: [false, true])
func lateSwap(_ occupied: Bool) throws {
    let f = try Fixture()
    let trash = Trash { source in
        try f.rename("other", "saved")
        try f.rename("box/file", "other")
        let destination = try f.move(source)
        if occupied { try f.write("other", 7) }
        return destination
    }
    guard case .failed(_, let message) = trash.move(try f.plan(trash, ["other"])).first else {
        Issue.record("Late swap was missed"); return
    }
    // Nothing is guessed or moved again. The confirmed file is untouched and the user is told where to look.
    #expect(message.contains("“other”") && f.fm.fileExists(atPath: f.url("bin/other").path) && f.fm.fileExists(atPath: f.url("saved").path))
    if occupied { #expect(try Data(contentsOf: f.url("other")).first == 7) }
}

/// The confirmed file is parked under a folder and name that end like the Trash.
@Test func lateSwapWithMatchingEnding() throws {
    let f = try Fixture()
    try f.folder("elsewhere/bin")
    let trash = Trash { source in
        try f.rename("other", "elsewhere/bin/other")
        try f.rename("box/file", "other")
        return try f.move(source)
    }
    guard case .failed = trash.move(try f.plan(trash, ["other"])).first else { Issue.record("Late swap was missed"); return }
    #expect(f.fm.fileExists(atPath: f.url("elsewhere/bin/other").path))
}

/// The warnings come from the scan, so nothing may have been added since.
@Test(arguments: ["add", "remove", "replace", "link"])
func changedSinceTheScan(_ change: String) throws {
    let f = try Fixture()
    try f.write("box/second")
    let tree = f.scan()
    switch change {
    case "add": try f.folder("box/Photos.photoslibrary")
    case "remove": try f.rename("box/second", "away")
    case "replace": try f.rename("box/second", "away"); try f.write("box/second")
    default: try f.link("box/second", "outside")
    }
    #expect(throws: TrashRefusal.changed(f.url("box").path)) { try f.plan(f.trash, ["box"], in: tree) }
    _ = try f.plan(f.trash, ["box"])
}

/// Only an administrator can give a file away, so the scan is changed instead.
@Test(arguments: ["box", "box/file", "other"])
func ownerChangedSinceTheScan(_ name: String) throws {
    let f = try Fixture()
    let tree = f.scan()
    let node = try f.node(name, tree)
    tree.updateAccount(12_345, at: node)
    let selected = name == "other" ? name : "box"
    #expect(throws: TrashRefusal.changed(f.url(selected).path)) { try f.plan(f.trash, [selected], in: tree) }
}

/// Two folders hold a name each for the same file. Swapped at the last moment, the other name goes to the Trash and the confirmed one stays.
/// Closing the folder afterwards must not hide that.
@Test(arguments: [false, true]) func lateSwapOfFoldersWithTheSameLink(_ closed: Bool) throws {
    let f = try Fixture()
    try f.folder("twin")
    try f.link("box/file", "twin/file")
    defer { chmod(f.url("twin").path, 0o700) }
    let trash = Trash { source in
        try f.rename("box", "aside")
        try f.rename("twin", "box")
        try f.rename("aside", "twin")
        let destination = try f.move(source)
        if closed { chmod(f.url("twin").path, 0) }
        return destination
    }
    guard case .failed = trash.move(try f.plan(trash, ["box/file"]))[0] else { Issue.record("The wrong name was moved, and it was reported as done"); return }
    // The confirmed name is still in its folder, which now has the other path.
    chmod(f.url("twin").path, 0o700)
    #expect(f.fm.fileExists(atPath: f.url("twin/file").path) && !f.fm.fileExists(atPath: f.url("box/file").path))
}

/// A link put where the folder was must not be followed, even to look.
@Test func parentReplacedByALink() throws {
    let f = try Fixture()
    try f.folder("elsewhere")
    try f.write("elsewhere/file")
    let trash = Trash { _ in Issue.record("Unexpected move"); return nil }
    let plan = try f.plan(trash, ["box/file"])
    try f.rename("box", "away")
    try f.symlink("elsewhere", "box")
    guard case .refused(_, .changed) = trash.move(plan)[0] else { Issue.record("Followed a link"); return }
    #expect(Inspection.openDirectory(f.url("box").path, expected: nil) == nil && !Inspection.isDenied(f.url("box").path))
}

/// A folder this account cannot open did not change, so updating the list would not help.
@Test func noAccessIsNotAChange() throws {
    let f = try Fixture(), tree = f.scan(), plan = try f.plan(f.trash, ["box/file"])
    chmod(f.url("box").path, 0)
    defer { chmod(f.url("box").path, 0o700) }
    #expect(throws: TrashRefusal.notFullyRead(f.url("box/file").path)) { try f.plan(f.trash, ["box/file"], in: tree) }
    guard case .refused(_, .notFullyRead) = f.trash.move(plan)[0] else { Issue.record("Wrong reason"); return }
}

@Test func linkOrOwnerChangedDuringTheRead() throws {
    let f = try Fixture(), tree = f.scan(), file = try f.node("box/file", tree)
    func agrees() throws -> Bool { Trash.agrees(try #require(Inspection.read(f.url("box/file").path, parent: nil)), with: file, in: tree) }
    #expect(try agrees())
    try f.link("box/file", "outside")
    #expect(try !agrees())
    try f.fm.removeItem(at: f.url("outside"))
    #expect(try agrees())
    tree.updateAccount(12_345, at: file)
    #expect(try !agrees())
}

/// macOS may name the same place in other words, and that is still the right move.
@Test(arguments: ["alias", "accent", "case", "renamed"])
func destinationSpelling(_ kind: String) throws {
    let f = try Fixture()
    try f.write("caf\u{e9}")
    let trash = Trash { source in
        let moved = try f.move(source)
        switch kind {
        case "alias": return URL(filePath: String(moved.path.dropFirst("/private".count)))
        case "accent": return f.url("bin/cafe\u{301}")
        case "case": return f.url("bin/CAF\u{c9}")
        default:
            try f.rename("bin/caf\u{e9}", "bin/caf\u{e9} 2")
            return f.url("bin/caf\u{e9} 2")
        }
    }
    let result = trash.move(try f.plan(trash, ["caf\u{e9}"]))[0]
    // Another case is the same file only where the disk says so, which this one may or may not.
    let foldsCase = f.fm.fileExists(atPath: f.url("BIN").path)
    if case .moved = result { #expect(kind != "case" || foldsCase) } else { #expect(kind == "case" && !foldsCase, "\(result)") }
}

@Test func stopBetweenItems() throws {
    let f = try Fixture()
    let current = Mutex<Trash?>(nil)
    let trash = Trash { source in
        let result = try f.move(source)
        current.withLock { $0?.cancel(); $0 = nil }
        return result
    }
    current.withLock { $0 = trash }
    let plan = try f.plan(trash, ["other", "box"])
    let result = trash.move(plan)
    guard case .moved = result[0], case .notTried = result[1] else { Issue.record("Stop was ignored"); return }
    #expect(f.fm.fileExists(atPath: f.url("box/file").path))
    #expect(throws: TrashRefusal.cancelled) { try f.plan(trash, ["box"]) }
}

@Test func preflightEntireSelection() throws {
    let f = try Fixture()
    try f.folder("Desktop")
    let trash = Trash(lookup: { _, _ in Issue.record("Early disk read"); return nil },
                      mover: { _ in Issue.record("Unexpected move"); return nil })
    #expect(throws: TrashRefusal.protected(f.url("Desktop").path)) { try f.plan(trash, ["other", "Desktop"]) }
}

@Test func finalCheck() throws {
    let f = try Fixture()
    let reads = Mutex(0)
    let trash = Trash(lookup: { path, parent in
        let count = reads.withLock { $0 += 1; return $0 }
        if count == 3 {
            do {
                try f.rename("other", "old")
                try f.rename("box/file", "other")
            } catch { Issue.record(error) }
        }
        return Inspection.read(path, parent: parent)
    }, mover: { _ in Issue.record("Missed last swap"); return nil })
    let plan = try f.plan(trash, ["other"])
    guard case .refused(_, .changed) = trash.move(plan).first else { Issue.record("Unexpected outcome"); return }
    #expect(reads.withLock { $0 } == 3)
}

@Test func concurrentStopDuringPrepare() throws {
    let f = try Fixture()
    let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let trash = Trash(lookup: { path, parent in
        started.signal()
        _ = resume.wait(timeout: .now() + 5)
        return Inspection.read(path, parent: parent)
    }, mover: { _ in Issue.record("Unexpected move"); return nil })
    DispatchQueue.global().async {
        if started.wait(timeout: .now() + 5) == .success { trash.cancel() }
        resume.signal()
    }
    #expect(throws: TrashRefusal.cancelled) { try f.plan(trash, ["box"]) }
}

/// The administrator's move, run here as an ordinary account into a made-up Trash. The steps are the same.
@Test func administratorMove() throws {
    let f = try Fixture()
    try f.folder("box/sub")
    try f.write("box/sub/deep")
    try f.write("bin/other")
    let tree = f.scan()
    func items(_ names: [String]) throws -> [AdminTrash.Item] { try #require(AdminTrash.items(try names.map { try f.node($0, tree) }, in: tree)) }
    func move(_ names: [String]) throws -> [String?] { AdminTrash.move(try items(names), trash: f.url("bin").path, owner: getuid()).map(\.problem) }
    // A folder and something inside it are one move. The scanned folder itself is not an item.
    let chosen = try items(["box", "box/file", "other"])
    #expect(chosen.map(\.path) == [f.url("box").path, f.url("other").path] && chosen[0].inside == 3 && chosen[1].inside == 0)
    #expect(AdminTrash.items([0], in: tree) == nil)
    // Changed since the scan, it stays where it is. One item swapped for another, so that the count is the same, is a change too.
    try f.write("box/sub/new")
    #expect(try move(["box"]).first??.contains("changed after the scan") == true && f.fm.fileExists(atPath: f.url("box/file").path))
    try f.fm.removeItem(at: f.url("box/sub/new"))
    try f.rename("box/sub/deep", "aside")
    try f.write("box/sub/deep", 9)
    #expect(try move(["box"]).first??.contains("changed after the scan") == true && f.fm.fileExists(atPath: f.url("box/file").path))
    try f.fm.removeItem(at: f.url("box/sub/deep"))
    try f.rename("aside", "box/sub/deep")
    try f.rename("other", "kept")
    try f.write("other", 7)
    #expect(try move(["other"]).first??.contains("changed after the scan") == true && f.fm.fileExists(atPath: f.url("other").path))
    try f.fm.removeItem(at: f.url("other"))
    try f.rename("kept", "other")
    // Moved whole, and a name already in the Trash keeps its place.
    // Told to stop after the first item, it starts no other, and says nothing about what it did not start.
    var wanted = 1, answers = [AdminTrash.Outcome]()
    AdminTrash.move(try items(["box", "other"]), trash: f.url("bin").path, owner: getuid(), isWanted: { wanted -= 1; return wanted >= 0 }) { answers.append($0) }
    #expect(answers.count == 1 && answers[0].problem == nil && answers[0].name == "box" && f.fm.fileExists(atPath: f.url("other").path))
    let partial = AdminTrash.outcomes(try items(["box", "other", "bin"]), answers, failure: "")
    guard case .moved = partial[0], case .failed(_, let unknown) = partial[1], case .notTried = partial[2] else { Issue.record("Wrong report"); return }
    #expect(unknown.contains("not known"))
    #expect(try move(["other"]) == [nil])
    #expect(f.fm.fileExists(atPath: f.url("bin/box/sub/deep").path) && !f.fm.fileExists(atPath: f.url("box").path))
    // A Trash that is not there is not made up, and nothing is moved.
    try f.write("late")
    let late = f.scan(), one = try #require(AdminTrash.items([try f.node("late", late)], in: late))
    #expect(AdminTrash.move(one, trash: f.url("fresh").path, owner: getuid()).first?.problem?.contains("Trash could not be opened") == true)
    #expect(f.fm.fileExists(atPath: f.url("late").path) && !f.fm.fileExists(atPath: f.url("fresh").path))
    // A file edited in place inside the folder is a change, though every name and object is the same.
    try f.folder("edited")
    try f.write("edited/note")
    let before = f.scan(), folder = try #require(AdminTrash.items([try f.node("edited", before)], in: before))
    let handle = try FileHandle(forWritingTo: f.url("edited/note"))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([9]))
    try handle.close()
    #expect(AdminTrash.move(folder, trash: f.url("bin").path, owner: getuid()).first?.problem?.contains("changed after the scan") == true)
    // A folder the scan could not look into is named and left out of the comparison, and what else is there is still compared.
    try f.folder("mixed/shut")
    try f.write("mixed/shut/inner")
    try f.write("mixed/seen")
    chmod(f.url("mixed/shut").path, 0)
    let partly = f.scan(), mixed = try #require(AdminTrash.items([try f.node("mixed", partly)], in: partly))
    chmod(f.url("mixed/shut").path, 0o700)
    #expect(mixed[0].inside == 2)
    try f.write("mixed/added")
    #expect(AdminTrash.move(mixed, trash: f.url("bin").path, owner: getuid()).first?.problem?.contains("changed after the scan") == true)
    try f.fm.removeItem(at: f.url("mixed/added"))
    // A folder the scan had read, which cannot be read now, is not taken for an empty one.
    try f.folder("mixed/open")
    let third = f.scan(), readable = try #require(AdminTrash.items([try f.node("mixed", third)], in: third))
    try f.write("mixed/open/new")
    chmod(f.url("mixed/open").path, 0)
    #expect(AdminTrash.move(readable, trash: f.url("bin").path, owner: getuid()).first?.problem?.contains("changed after the scan") == true)
    chmod(f.url("mixed/open").path, 0o700)
    try f.fm.removeItem(at: f.url("mixed/open"))
    let moved = AdminTrash.move(mixed, trash: f.url("bin").path, owner: getuid())
    #expect(moved.first?.problem == nil && f.fm.fileExists(atPath: f.url("bin/mixed/shut/inner").path))
    let names = try f.fm.contentsOfDirectory(atPath: f.url("bin").path)
    #expect(names.count == 4 && names.contains("mixed") && names.contains("other") && names.contains { $0.hasPrefix("other ") })
    // The report names the item that got another name in the Trash.
    let renamed = AdminTrash.outcomes(try #require(AdminTrash.items([try f.node("other", tree)], in: tree)), [AdminTrash.Outcome(name: "other 1.2.3")], failure: "")
    guard case .moved(let shown) = renamed[0] else { Issue.record("Wrong report"); return }
    #expect(shown.path.contains("In the Trash as “other 1.2.3”"))
    #expect(try Data(contentsOf: f.url("bin/other")).first == 1)
    // A Trash that belongs to someone else, or is a link, is not used.
    let again = f.scan(), bin = try #require(AdminTrash.items([try f.node("bin", again)], in: again))
    #expect(AdminTrash.move(bin, trash: f.url("bin").path, owner: getuid() + 1).first?.problem?.contains("Trash could not be opened") == true)
    try f.symlink("bin", "link")
    #expect(AdminTrash.move(bin, trash: f.url("link").path, owner: getuid()).first?.problem?.contains("Trash could not be opened") == true)
    #expect(f.fm.fileExists(atPath: f.url("bin").path))
    // What macOS refuses is reported as that.
    try f.folder("locked/inner")
    let last = f.scan(), inner = try #require(AdminTrash.items([try f.node("locked/inner", last)], in: last))
    chmod(f.url("locked").path, 0o500)
    defer { chmod(f.url("locked").path, 0o700) }
    #expect(AdminTrash.move(inner, trash: f.url("bin").path, owner: getuid()).first?.problem?.contains("macOS did not allow it") == true)
    let report = AdminTrash.outcomes(inner, nil, failure: "x")
    guard case .failed(_, "x") = report[0] else { Issue.record("Wrong report"); return }
}

@Test func whoseTrash() {
    for path in ["/Users/b/.Trash", "/Users/b/.Trash/x", "/System/Volumes/Data/Users/b/.Trash/x"] { #expect(AdminTrash.isInAnothersTrash(path, home: "/Users/a")) }
    for path in ["/Users/a/.Trash", "/Users/a/.Trash/x", "/System/Volumes/Data/Users/a/.Trash/x", "/Users/b/x"] { #expect(!AdminTrash.isInAnothersTrash(path, home: "/Users/a")) }
}
