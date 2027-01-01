// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
import Advice
@testable import ScanCore

private let home = "/Users/Alex"

@discardableResult
private func add(_ name: String, to tree: Tree, under parent: NodeID = 0, kind: Kind = .file,
                 flags: NodeFlags = [], account: UInt32? = nil) -> NodeID {
    name.utf8CString.withUnsafeBytes {
        tree.append(name: UnsafeRawBufferPointer(rebasing: $0.dropLast()), parent: parent,
                    flags: NodeFlags(kind: kind, volume: 0).union(flags), fileID: UInt64(tree.entryCount + 1),
                    allocated: 0, logical: 0, modified: 0, account: account)!
    }
}

private func fixture(_ path: String = "/Projects") -> Tree {
    let tree = Tree()
    tree.rootPath = path
    tree.state = .complete
    tree.volumes = [1]
    add("", to: tree, under: Tree.none, kind: .directory)
    return tree
}

private func titles(_ tree: Tree, _ nodes: [NodeID] = [0]) -> [String] {
    facts(about: nodes, in: tree, home: home).map(\.title)
}

@Test func locations() {
    for (path, title) in [
        ("/", "Top of a disk"), ("/Volumes/Work", "Top of a disk"),
        ("/System/Volumes/Data", "Top of a disk"), ("/System/Library", "System location"),
        ("/usr/bin", "System location"), ("/private/etc", "System location"),
        ("/Applications/X.APP/Contents", "Application"), ("/Downloads/X.app", "Application"),
        ("/SYSTEM/Volumes/DATA/users/alex/", "Home folder"),
        ("/Users/Other/Library/Containers/app", "App data"),
        ("/Volumes/Work/Pictures/X.photoslibrary/database", "Photos library"),
        ("/Projects/tool/.build/debug", "Possible build files"),
        ("/Volumes/Work/.Trashes/501", "Already in Trash")
    ] {
        #expect(titles(fixture(path)).contains(title), "\(path)")
    }
    for (path, title) in [
        ("Library/Application Support/X", "App data"), ("Library/Preferences/x.plist", "App data"),
        ("Library/Mail/V10", "Mail or Messages"), ("Library/Messages", "Mail or Messages"),
        ("Library/Caches/X", "Cached files"), ("Library/Logs", "Logs"),
        ("Library/Developer/Xcode/DerivedData/X", "Possible build files"),
        ("Library/CloudStorage/GoogleDrive-example", "Likely synced folder"),
        ("Library/CloudStorage/Other", "Likely synced folder"),
        ("Library/Mobile Documents/x", "Likely synced folder"),
        ("Dropbox/foo", "Likely synced folder"), ("Google Drive", "Likely synced folder")
    ] {
        #expect(titles(fixture("/System/Volumes/Data/USERS/ALEX/" + path)).contains(title), "\(path)")
    }
}

@Test func boundariesAndFallback() {
    for path in ["/Systematic", "/Volumes/Disk/a", "/LibraryBooks", home + "/Dropbox2",
                 home + "/Library/CloudStorage.old", home + "/Library/Mailbox", "/Projects/X.app.zip"] {
        let tree = fixture(path)
        let leaf = add("file", to: tree)
        #expect(titles(tree, [leaf]).first == "What wasn’t checked", "\(path)")
        #expect(titles(tree, []).isEmpty)
    }
}

@Test func descendantWarningsAreLocalAndOrdered() {
    let tree = fixture(home + "/Library")
    let folder = add("CloudStorage", to: tree, kind: .directory)
    let app = add("Work.app", to: tree, under: folder, kind: .directory)
    add("x", to: tree, under: app, flags: .dataless)
    add("y", to: tree, under: app, flags: .dataless)
    let other = add("other", to: tree)
    tree.settle()
    let result = facts(about: [folder, app], in: tree, home: home)
    #expect(result.map(\.title) == ["Application", "Likely synced folder", "Online-only items",
                                  "Space is not freed yet"])
    #expect(result.map(\.level) == result.map(\.level).sorted())
    #expect(titles(tree, [other]).first == "What wasn’t checked")
}

@Test func missingContents() {
    for flag: NodeFlags in [.unfinished, .excluded, .partial, .unlisted] {
        let tree = fixture()
        let folder = add("a", to: tree, kind: .directory)
        add("b", to: tree, under: folder, kind: .directory, flags: [flag, .incompleteA])
        tree.settle()
        #expect(titles(tree, [folder]).contains("Incomplete scan information"))
    }
    let tree = fixture()
    tree.state = .cancelled
    #expect(titles(tree).prefix(2) == ["Whole scan", "Incomplete scan information"])
}

@Test func multipleNames() {
    let tree = fixture()
    let a = add("a", to: tree), b = add("b", to: tree)
    tree.fileID[b] = tree.fileID[a]
    tree.linkCounts[a] = 2
    #expect(titles(tree, [a]).contains("More than one name"))
    tree.settle()
    #expect(tree.isShared(b))
    for selection in [[a], [b], [a, b]] {
        #expect(titles(tree, selection).filter { $0 == "More than one name" }.count == 1)
    }
    let outside = fixture()
    let file = add("x", to: outside)
    outside.linkCounts[file] = 2
    outside.settle()
    #expect(facts(about: [file], in: outside, home: home).first?.detail.contains("more names") == true)
}

@Test func trashAndCustomHome() {
    let tree = fixture("/Volumes/Work/Alex/.Trash")
    let result = facts(about: [0], in: tree, home: "/Volumes/Work/Alex")
    #expect(result.filter { $0.title.contains("Trash") }.count == 1)
    let custom = fixture("/Volumes/Work/Alex/Library/CloudStorage")
    #expect(facts(about: [0], in: custom, home: "/Volumes/Work/Alex").contains { $0.title == "Likely synced folder" })
}

@Test func millionEntries() {
    let tree = fixture(home + "/Library/Developer/Xcode/DerivedData/Project/Build/Products/Debug/Example.app/Contents/Resources")
    let folder = add("folder", to: tree, kind: .directory)
    add("hidden", to: tree, under: folder, flags: [.partial, .noFlags], account: 0)
    for _ in 1..<1_000_000 { add("file", to: tree, under: folder) }
    let settlement = ContinuousClock().measure { tree.settle() }
    print("Million-entry settlement took \(settlement)")
    let elapsed = ContinuousClock().measure {
        for _ in 0..<20 {
            let result = titles(tree, [folder])
            #expect(result.contains("System owner"))
            #expect(!result.contains { $0.hasPrefix("Only some") })
            #expect(result.contains("Incomplete scan information"))
        }
    }
    print("Million-entry folder, mean of 20 checks: \(elapsed / 20)")
}

@Test func risksBeyondBudget() {
    let tree = fixture()
    let top = add("large", to: tree, kind: .directory)
    let deep = add("Hidden.app", to: tree, under: top, kind: .directory)
    let deeper = add("sub", to: tree, under: deep, kind: .directory)
    add("remote", to: tree, under: deeper, flags: .dataless)
    tree.linkCounts[add("shared", to: tree, under: deeper)] = 2
    let files = (0..<150).map { _ in add("file", to: tree, under: top) }
    let other = add("other", to: tree, kind: .directory)
    tree.settle()
    let result = facts(about: [top], in: tree, home: home, limit: 1)
    #expect(result.map(\.title).prefix(3) == ["Only some folders checked", "Online-only items", "More than one name"])
    #expect(result.first?.detail.contains("too many folders") == true)
    #expect(titles(tree, [other]).first == "What wasn’t checked")
    #expect(facts(about: files, in: tree, home: home, limit: 128).first?.detail.contains("selected items") == true)
}

/// A folder that holds a whole app is not the same as a part of an app.
@Test func appInside() {
    let tree = fixture(home + "/Developer")
    let old = add("old", to: tree, kind: .directory), previous = add("previous", to: tree, under: old, kind: .directory)
    let app = add("Tool.app", to: tree, under: previous, kind: .directory), part = add("Contents", to: tree, under: app, kind: .directory)
    tree.settle()
    let inside = facts(about: [old], in: tree, home: home)
    #expect(inside.map(\.title) == ["Contains an app", "Space is not freed yet"] && inside[0].level == .caution)
    #expect(inside[0].detail.contains("“Tool.app”"))
    for node in [app, part] { #expect(facts(about: [node], in: tree, home: home).first?.level == .stop) }
    // Many files beside the app do not use up the check.
    for _ in 0..<300 { add("file", to: tree, under: old) }
    tree.settle()
    #expect(facts(about: [old], in: tree, home: home, limit: 8).map(\.title) == ["Contains an app", "Space is not freed yet"])
    #expect(titles(tree, [old, app]).filter { $0.contains("pp") } == ["Application"])
}

@Test func anotherAccount() {
    let tree = fixture("/Users/Shared")
    let group = add("games", to: tree, kind: .directory, account: 501)
    var parent = group
    for _ in 0..<150 { parent = add("sub", to: tree, under: parent, kind: .directory) }
    let leaf = add("game", to: tree, under: parent, account: 502)
    let system = add("service", to: tree, account: 500)
    tree.settle()
    func warnings(_ nodes: [NodeID], _ account: UInt32) -> [Fact] {
        facts(about: nodes, in: tree, home: home, account: account).filter { $0.title == "Another account" }
    }
    for user: UInt32 in [501, 502] {
        let warning = warnings([group], user)
        #expect(warning.count == 1 && warning.first?.level == .caution)
    }
    #expect(warnings([leaf], 502).isEmpty && warnings([system], 501).isEmpty)
    #expect(warnings([leaf, group], 501).count == 1)
    #expect(warnings(Array(repeating: system, count: 150) + [leaf], 501).count == 1)
    for path in ["/Users/Other/file", "/System/Volumes/Data/Users/Other"] {
        #expect(titles(fixture(path)).contains("Another account"))
    }
    #expect(!titles(fixture(home + "/file")).contains("Another account"))
}

@Test func systemOwner() {
    let tree = fixture("/Applications")
    let games = add("Games", to: tree, kind: .directory, account: 501)
    var parent = games
    for _ in 0..<150 { parent = add("sub", to: tree, under: parent, kind: .directory) }
    let game = add("Game", to: tree, under: parent, account: 0)
    let service = add("Service", to: tree, kind: .directory, account: 500)
    let mine = add("Mine", to: tree, account: 501)
    let unknown = add("Unknown", to: tree)
    tree.settle()
    for nodes in [[game], [service], [games], [game, service], Array(repeating: mine, count: 150) + [game]] {
        let result = facts(about: nodes, in: tree, home: home, account: 501)
        #expect(result.filter { $0.title == "System owner" && $0.level == .caution }.count == 1)
        #expect(!result.contains { $0.title == "Another account" })
    }
    #expect(!titles(tree, [mine, unknown]).contains("System owner"))
    #expect(!tree.owned(by: 501).tree.containsSystemOwner(0))
}

@Test func vitalLocations() {
    for path in ["/", "/Library/Fonts", "/private/var/db", "/usr/local", "/System/Volumes/Data/Library", "/Volumes/Disk", "/Users", "/Users/b", "/Users/a", "/Users/b/Library", "/Applications", "/Other/me", "/Other/me/Library"] { #expect(isVital(path, home: "/Other/me")) }
    for path in ["/Users/a/Library/Caches", "/Applications/A.app", "/Volumes/Disk/a", "/System/Volumes/Data/Users/a/Movies", "/opt", "/Users/a/Downloads", "/Other/me/Documents", "/Users/Shared"] { #expect(!isVital(path, home: "/Other/me")) }
}
