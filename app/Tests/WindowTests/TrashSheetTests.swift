// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import DirStatMac
@testable import ScanCore
@testable import Trash

/// Files move to a temporary folder. The real Trash is never used.
@MainActor private func withTrash(_ body: @MainActor (WindowController, URL, URL) async throws -> Void) async throws {
    let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString)
    let data = root.appending(path: "data"), bin = root.appending(path: "bin"), fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    for name in ["old/deep", "keep"] { try fm.createDirectory(at: data.appending(path: name), withIntermediateDirectories: true) }
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    for name in ["old/deep/a.bin", "old/b.txt", "keep/c.txt"] { try Data(repeating: 1, count: 50_000).write(to: data.appending(path: name)) }
    let main = WindowController()
    main.makeTrash = {
        Trash { source in
            let destination = bin.appending(path: source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
    }
    main.scan(data.path)
    try await wait { !main.busy && main.report != nil }
    try await body(main, data, bin)
    main.window!.close()
}

@MainActor private func select(_ path: String, _ main: WindowController) throws {
    let tree = main.report!.tree
    main.lists.choose(.all, selecting: [try #require(tree.nodes.first { tree.path($0).hasSuffix(path) })])
}

extension Window {
    @Test func trashShowsFactsThenMovesThenRefreshes() async throws {
        try await withTrash { main, data, bin in
            func exists(_ url: URL, _ name: String) -> Bool { FileManager.default.fileExists(atPath: url.appending(path: name).path) }
            try select("/old", main)
            main.moveToTrash(nil)
            let first = try #require(main.trashSheet)
            #expect(main.busy && main.window!.attachedSheet === first.window)
            // Asking again, or moving before the facts are shown, does nothing.
            first.move()
            main.moveToTrash(nil)
            #expect(main.trashSheet === first)
            try await wait { if case .ready = first.stage { true } else { false } }
            guard case .ready(let plan, let facts) = first.stage else { return }
            #expect(!facts.isEmpty && plan.items.count == 1 && plan.items[0].files == 2 && plan.items[0].folders == 1)
            #expect(plan.summary.hasPrefix("2 files and 2 folders, using "))
            // On screen in full, not only loaded.
            let list = NSHostingController(rootView: FactList(heading: "Move “old” to the Trash?", title: "Before you delete, read this:", facts: facts))
            let needed = list.sizeThatFits(in: NSSize(width: 10_000, height: 10_000)).height
            try await wait { first.factsAreShown }
            #expect(first.factsHeight >= min(needed, 480) - 1 && first.window.contentLayoutRect.height > first.factsHeight + 60)
            try await snapshotSheet(first, "SNAPSHOT_TRASH")
            // Cancel moves nothing and reads nothing again.
            let tree = main.report!.tree
            first.close()
            #expect(!main.busy && main.window!.attachedSheet == nil && exists(data, "old") && main.report!.tree === tree)

            main.moveToTrash(nil)
            let second = try #require(main.trashSheet)
            try await wait { if case .ready = second.stage { true } else { false } }
            try await wait { second.factsAreShown }
            second.move()
            try await wait { main.trashSheet == nil && !main.busy }
            #expect(!exists(data, "old") && exists(bin, "old/deep/a.bin") && exists(data, "keep/c.txt"))
            #expect(!main.report!.tree.nodes.contains { main.report!.tree.displayName($0) == "old" })
        }
    }

    @Test func trashRefusesWhatChanged() async throws {
        try await withTrash { main, data, bin in
            try select("/old", main)
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { if case .ready = sheet.stage { true } else { false } }
            try Data([1]).write(to: data.appending(path: "old/deep/new"))
            try await wait { sheet.factsAreShown }
            sheet.move()
            try await wait { if case .finished = sheet.stage { true } else { false } }
            guard case .finished(let outcomes) = sheet.stage else { return }
            #expect(outcomes.count == 1 && outcomes[0].problem?.contains("changed") == true)
            #expect(FileManager.default.fileExists(atPath: data.appending(path: "old/b.txt").path))
            // The folder is read again, so the next look is up to date.
            sheet.close()
            try await wait { !main.busy && main.report!.tree.nodes.contains { main.report!.tree.displayName($0) == "new" } }
            main.lists.choose(.all, selecting: [0])
            main.moveToTrash(nil)
            let whole = try #require(main.trashSheet)
            try await wait { if case .refused = whole.stage { true } else { false } }
            // Closing the window ends the sheet too.
            main.clearScan(nil)
            #expect(!main.busy && main.window!.attachedSheet == nil && main.report == nil)
        }
    }

    @Test(arguments: ["clear", "quit", "quit after a wrong move"]) func nothingInterruptsAMove(action: String) async throws {
        try await withTrash { main, data, bin in
            let wrong = action.hasSuffix("move")
            let gate = DispatchSemaphore(value: 0), started = Atomic(false)
            main.makeTrash = { Trash { source in
                started.store(true, ordering: .relaxed)
                _ = gate.wait(timeout: .now() + 10)
                let destination = bin.appending(path: source.lastPathComponent)
                try FileManager.default.moveItem(at: source, to: destination)
                return wrong ? data : destination
            } }
            let tree = main.report!.tree
            main.lists.choose(.all, selecting: tree.nodes.filter { ["old", "keep"].contains(tree.displayName($0)) })
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { sheet.factsAreShown }
            sheet.move()
            #expect(sheet.isMoving)
            try await wait { started.load(ordering: .relaxed) }
            var mayQuit: Bool?
            if action == "clear" { main.clearScan(nil) } else {
                sheet.whenMoved = { mayQuit = $0 }
                sheet.close()
            }
            #expect(main.trashSheet === sheet && main.busy && main.report != nil)
            gate.signal()
            if action == "clear" { gate.signal() }
            try await wait { !sheet.isMoving }
            if action != "clear" {
                guard case .finished(let outcomes) = sheet.stage else { Issue.record("No report"); return }
                #expect(mayQuit == !wrong && main.window!.attachedSheet === sheet.window)
                #expect(outcomes.title == (wrong ? "The move could not be confirmed" : "1 of 2 items were moved to the Trash"))
                #expect(outcomes.compactMap(\.problem).count == (wrong ? 2 : 1) && outcomes.compactMap(\.success).count == (wrong ? 0 : 1))
                sheet.close()
            }
            try await wait { !main.busy }
            #expect(main.window!.attachedSheet == nil)
        }
    }

    /// Scan Everyone's Files also shows this account's own files, and those can be moved like any other.
    @Test(arguments: [false, true]) func trashAfterEveryonesScan(_ private: Bool) async throws {
        try await withTrash { main, data, bin in
            let tree = main.report!.tree, keep = data.appending(path: "keep").path
            main.full = Report(tree, metric: .allocated, palette: [1], administrator: true)
            main.show(main.full)
            try select("/old", main)
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { sheet.factsAreShown }
            guard case .ready(_, let facts) = sheet.stage else { return }
            #expect(!facts.contains { $0.title == "Administrator access" })
            // Reading the folder again as this account would now lose what the administrator could see.
            if `private` { chmod(keep, 0) }
            defer { chmod(keep, 0o700) }
            sheet.move()
            try await wait { main.trashSheet == nil && !main.busy }
            #expect(FileManager.default.fileExists(atPath: bin.appending(path: "old/b.txt").path))
            #expect(main.full?.administrator == true && main.report?.administrator == true && (main.full?.tree === tree) == `private`)
            #expect(main.status.stringValue.contains("could not be read again") == `private`)
            // The note survives looking at other rows.
            try select("/keep", main)
            #expect(main.status.stringValue.contains("List out of date") == `private`)
        }
    }

    @Test func changedItemsCanBeReadAgain() async throws {
        try await withTrash { main, data, _ in
            try Data([1]).write(to: data.appending(path: "old/new"))
            try select("/old", main)
            main.moveToTrash(nil)
            let first = try #require(main.trashSheet)
            try await wait { if case .refused(.changed) = first.stage { true } else { false } }
            try await snapshotSheet(first, "SNAPSHOT_REFUSED")
            first.update()
            try await wait { !main.busy && main.report!.tree.nodes.contains { main.report!.tree.displayName($0) == "new" } }
            try select("/old", main)
            main.moveToTrash(nil)
            let second = try #require(main.trashSheet)
            try await wait { second.factsAreShown }
            second.close()
        }
    }

    /// A made-up folder stands in for the Trash. Tests never look at the real one.
    @Test func trashLine() async throws {
        try await withTrash { main, _, bin in
            var opened: URL?
            main.open = { opened = $0 }
            var title: String { main.trashTitle }
            func item() -> NSToolbarItem? { main.window!.toolbar!.items.first { $0.itemIdentifier.rawValue == "Trash" } }
            #expect(title.isEmpty && item()?.label == "Trash")
            main.watchTrash(bin.path)
            try await wait { title == "Trash: empty" && item()?.label == title }
            // Moving something there shows at once.
            try select("/old", main)
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { sheet.factsAreShown }
            sheet.move()
            try await wait { main.trashSheet == nil && title.hasPrefix("Trash: 1") }
            main.window!.orderFrontRegardless()
            main.showTrash()
            #expect(main.advice.title.hasPrefix("4 items, using 1") && main.advice.facts.first?.title == "Emptying may free this space")
            main.advice.action?.run()
            #expect(opened?.path(percentEncoded: false) == bin.path + "/")
            #expect(main.advice.title.isEmpty)
            // Once dismissed, a new reading does not bring the pop-up back.
            main.watchTrash(bin.path)
            try await Task.sleep(for: .milliseconds(300))
            #expect(main.advice.action == nil && main.advice.title.isEmpty)
            try await snapshot(main, "SNAPSHOT_TRASH_LINE")
            // One file is not empty, Finder's own note is, and a folder that can't be opened makes the size a minimum.
            let fm = FileManager.default, lone = bin.appending(path: "old/deep")
            try fm.removeItem(at: bin.appending(path: "old/b.txt"))
            try fm.moveItem(at: lone.appending(path: "a.bin"), to: bin.appending(path: "one.bin"))
            chmod(lone.path, 0)
            main.watchTrash(bin.path)
            try await wait { title.hasPrefix("Trash: ≥") }
            main.showTrash()
            #expect(main.advice.title.hasPrefix("At least 3 items"))
            chmod(lone.path, 0o700)
            try fm.removeItem(at: bin.appending(path: "old"))
            main.watchTrash(bin.path)
            try await wait { title.hasPrefix("Trash: 5") }
            try fm.moveItem(at: bin.appending(path: "one.bin"), to: bin.appending(path: ".DS_Store"))
            // Asking three times while one reading runs gives one more reading, not two.
            var done = main.trashReadings
            for _ in 0..<3 { main.watchTrash(bin.path) }
            try await wait { main.trashReadings == done + 2 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(main.trashReadings == done + 2 && title == "Trash: empty")
            // One item that can't be read is not a refusal of the whole Trash.
            try Data(repeating: 1, count: 50_000).write(to: bin.appending(path: "kept.bin"))
            try fm.createDirectory(at: bin.appending(path: "locked"), withIntermediateDirectories: false)
            chmod(bin.appending(path: "locked").path, 0)
            done = main.trashReadings
            main.watchTrash(bin.path)
            try await wait { main.trashReadings == done + 1 }
            #expect(title.hasPrefix("Trash: ≥ 1"))
            chmod(bin.appending(path: "locked").path, 0o700)
            // No folder at all is an empty Trash.
            try fm.removeItem(at: bin)
            done = main.trashReadings
            main.watchTrash(bin.path)
            try await wait { main.trashReadings == done + 1 }
            #expect(title == "Trash: empty")
            try fm.createDirectory(at: bin, withIntermediateDirectories: false)
            // Where macOS refuses, it says so and what to do.
            chmod(bin.path, 0)
            defer { chmod(bin.path, 0o700) }
            main.watchTrash(bin.path)
            try await wait { title == "Trash: can’t look" }
            main.showTrash()
            #expect(main.advice.title == "Size unknown" && main.advice.facts.first?.detail.contains("Full Disk Access") == true)
            try await wait { !main.busy }
        }
    }

    /// A menu opened on earlier rows, or a choice of person still being prepared, never leads to the Trash.
    @Test func trashNeedsTheRowsOnScreen() async throws {
        try await withTrash { main, _, _ in
            let menu = NSMenu()
            try select("/old", main)
            main.menuWillOpen(menu)
            main.show(main.report)
            try select("/keep", main)
            main.moveToTrash(nil)
            #expect(main.trashSheet == nil)
            main.menuDidClose(menu)
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

            let gate = DispatchSemaphore(value: 0), filter = main.ownerFilter
            main.ownerFilter = { _ = gate.wait(timeout: .now() + 10); return filter($0, $1) }
            main.filter(by: getuid())
            main.moveToTrash(nil)
            #expect(main.trashSheet == nil)
            gate.signal()
            try await wait { main.report?.whole != nil }
            try select("/keep", main)
            main.moveToTrash(nil)
            try #require(main.trashSheet).close()
            #expect(!main.busy)
        }
    }

    @Test func factsMustBeOnScreen() async throws {
        try await withTrash { main, data, _ in
            try select("/old", main)
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { sheet.factsAreShown }
            // Squeezed out of sight, the button and the command stop working.
            sheet.window.setContentSize(NSSize(width: 400, height: 90))
            try await wait { !sheet.factsAreShown }
            sheet.move()
            #expect(!sheet.isMoving && FileManager.default.fileExists(atPath: data.appending(path: "old").path))
            sheet.close()
        }
    }

    @Test func helpHasText() {
        #expect(Set(Help.topics.map(\.id)).count == Help.topics.count)
        #expect(Help.topics.allSatisfy { !$0.parts.isEmpty && NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil })
    }
}

@MainActor private func snapshotSheet(_ sheet: TrashSheet, _ variable: String) async throws {
    guard let file = ProcessInfo.processInfo.environment[variable] else { return }
    try await Task.sleep(for: .seconds(1))
    try Process.run(URL(filePath: "/usr/sbin/screencapture"), arguments: ["-x", "-o", "-l", "\(sheet.window.windowNumber)", file]).waitUntilExit()
}

extension Window {
    /// A folder closed by its own permissions stands in for a refusal. Tests cannot make macOS's privacy refusal, so that one is written into a tree.
    @Test func blockedFoldersAreSaidOutLoud() async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString), fm = FileManager.default
        let closed = ["Documents", ".Trash", "Work/inner", "Private"]
        for name in closed + ["Open"] { try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
        try Data(repeating: 1, count: 9000).write(to: root.appending(path: "Open/file"))
        for name in closed { chmod(root.appending(path: name).path, 0) }
        defer {
            for name in closed { chmod(root.appending(path: name).path, 0o700) }
            try? fm.removeItem(at: root)
        }
        let main = WindowController()
        var opened: URL?
        main.open = { opened = $0 }
        #expect(main.blocked.isHidden)
        // Outside the home folder, a refusal is not this bar's business.
        main.scan(root.path)
        try await wait { !main.busy && main.report != nil }
        #expect(main.blocked.isHidden)
        main.home = root.path
        main.scan(root.path)
        try await wait { !main.busy && main.report != nil && !main.blocked.isHidden }
        let tree = main.report!.tree, text = main.blockedText.stringValue
        // A refusal deeper down does not blame the folder above it, and permissions are not blamed on privacy settings.
        var found = WindowController.blockedFolders(in: tree, home: root.path)
        #expect(found.privacy.isEmpty && Set(found.locked) == ["Documents", "the Trash", "Private"])
        #expect(WindowController.blockedFolders(in: tree, home: "/System/Volumes/Data" + root.path).locked.isEmpty)
        #expect(main.blockedButton.isHidden && text.contains("Get Info") && !text.contains("Full Disk Access"))
        main.window!.layoutIfNeeded()
        #expect(main.lists.view.convert(main.lists.view.bounds, to: nil).maxY <= main.blocked.convert(main.blocked.bounds, to: nil).minY + 1 && main.blocked.frame.height > 20)
        // Looking at another person's files, the bar is not about them.
        main.ownerFilter = { tree, _ in (tree, Array(tree.nodes)) }
        main.filter(by: getuid() + 1)
        try await wait { main.report?.whole != nil }
        #expect(main.blocked.isHidden)
        main.filter(by: nil)
        try await wait { main.report?.whole == nil && !main.blocked.isHidden }

        // macOS's own refusal, as it would be recorded.
        let node = try #require(tree.nodes.first { tree.path($0) == root.path + "/Open" })
        tree.record(Event(node: node, stage: .open, code: .denied, errno: EPERM))
        found = WindowController.blockedFolders(in: tree, home: root.path)
        #expect(found.privacy == ["Open"] && found.locked.count == 3)
        let both = WindowController.blockedText(found)
        #expect(both.contains("out of Open in") && both.contains("Full Disk Access") && both.contains("Get Info"))
        #expect(WindowController.blockedText((["A", "B", "C", "D", "E"], [])).contains("A, B, C, and 2 more"))
        main.show(main.report)
        #expect(!main.blockedButton.isHidden && main.blockedText.stringValue == both)
        try await snapshot(main, "SNAPSHOT_BLOCKED")
        main.blockedButton.sendAction(main.blockedButton.action, to: main.blockedButton.target)
        #expect(opened?.scheme == "x-apple.systempreferences")
        main.clearScan(nil)
        #expect(main.blocked.isHidden)
        main.window!.close()
    }
}

extension Window {
    /// After Scan Everyone's Files, the app reads its own account's refused folders again itself.
    /// A local scan labelled as the administrator's stands in, with permissions in place of macOS's privacy refusal.
    @Test(arguments: [false, true]) func ownFoldersAreFilledIn(_ homeLosesDetail: Bool) async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString), fm = FileManager.default
        // The home folder is one level down, so reading it again is a real merge. One file has a second name outside it.
        func path(_ name: String) -> String { root.appending(path: "home/" + name).path }
        for name in ["Documents", "Other", "Kept"] {
            try fm.createDirectory(atPath: path(name), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 9000).write(to: URL(filePath: path(name + "/file")))
        }
        try fm.linkItem(atPath: path("Other/file"), toPath: root.appending(path: "outside").path)
        chmod(path("Documents"), 0)
        defer {
            for name in ["Documents", "Kept"] { chmod(path(name), 0o700) }
            try? fm.removeItem(at: root)
        }
        let main = WindowController()
        main.home = root.appending(path: "home").path
        main.scan(root.path)
        try await wait { !main.busy && main.report != nil }
        let tree = main.report!.tree
        func find(_ name: String, _ tree: Tree) -> NodeID? { tree.nodes.first { tree.path($0) == path(name) } }
        // As macOS would record its refusal of the helper. The folder closed by permissions plays the one the helper could not read.
        tree.record(Event(node: try #require(find("Other", tree)), stage: .open, code: .denied, errno: EPERM))
        let found = WindowController.blockedFolders(in: tree, home: main.home)
        #expect(found.privacy == ["Other"] && found.locked == ["Documents"])
        main.full = Report(tree, metric: .allocated, palette: [1], administrator: true)
        main.show(main.full)
        #expect(!main.blocked.isHidden)
        // The app can read what the helper could not. In one case it can no longer read something the helper could.
        chmod(path("Documents"), 0o700)
        if homeLosesDetail { chmod(path("Kept"), 0) }
        main.fillIn()
        #expect(main.busy && main.blocked.isHidden)
        try await wait { !main.busy && main.filling == nil }
        let now = try #require(main.full?.tree)
        #expect(main.full?.administrator == true && now !== tree && find("Documents/file", now) != nil)
        let kept = try #require(find("Kept", now))
        #expect(find("Kept/file", now) != nil && now.status(kept) == "ok")
        // Read whole, the home folder has no refusal left. Read in parts, the one written in by hand stays.
        #expect(main.blocked.isHidden == !homeLosesDetail && !main.status.stringValue.contains("out of date"))
        // Merged, it adds up like a scan made in one go, with the file of two names counted once.
        if !homeLosesDetail {
            let fresh = Scanner(workers: 1).scan(root.path, home: main.home)
            #expect(now.allocation(0) == fresh.allocation(0) && now.fileCount == fresh.fileCount && now.accounts == fresh.accounts)
        }
        // Nothing left to fill in means nothing is read.
        if !homeLosesDetail {
            main.fillIn()
            #expect(!main.busy && main.filling == nil)
        }
        main.window!.close()
    }
}

extension Window {
    /// A normal scan reads what a cloud folder holds on this disk. Results from Scan Everyone's Files leave cloud folders out,
    /// and reading this account's folders again afterwards must not go into them either.
    @Test func cloudFoldersInNormalScansOnly() async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString), fm = FileManager.default
        func path(_ name: String) -> String { root.appending(path: "home/" + name).path }
        for name in ["Library/CloudStorage/Drive", "Documents", "Other"] {
            try fm.createDirectory(atPath: path(name), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 9000).write(to: URL(filePath: path(name + "/file")))
        }
        defer { try? fm.removeItem(at: root) }
        let main = WindowController()
        main.home = root.appending(path: "home").path
        main.scan(root.path)
        try await wait { !main.busy && main.report != nil }
        func find(_ name: String, _ tree: Tree) -> NodeID? { tree.nodes.first { tree.path($0) == path(name) } }
        let normal = main.report!.tree
        #expect(find("Library/CloudStorage/Drive/file", normal) != nil && normal.eventCounts.isEmpty)
        // The administrator's scan, with macOS's refusal at one folder written in.
        let tree = Scanner(workers: 1).scan(root.path, home: main.home)
        #expect(find("Library/CloudStorage/Drive", tree) == nil && tree.eventCounts == [.cloudExcluded: 1])
        tree.record(Event(node: try #require(find("Other", tree)), stage: .open, code: .denied, errno: EPERM))
        main.full = Report(tree, metric: .allocated, palette: [1], administrator: true)
        main.show(main.full)
        main.fillIn()
        try await wait { !main.busy && main.filling == nil }
        let now = try #require(main.full?.tree), cloud = try #require(find("Library/CloudStorage", now))
        #expect(now !== tree && now.isExcluded(cloud) && find("Library/CloudStorage/Drive", now) == nil && find("Documents/file", now) != nil)
        #expect(main.report?.gap(cloud) == .cloud)
        main.window!.close()
    }
}

extension Window {
    /// What this account may not move is offered to an administrator, after the same warnings. The move itself runs here
    /// as the real steps into a made-up Trash, with no password and no administrator.
    @Test(arguments: ["moved", "declined"]) func administratorMovesWhatTheAccountCannot(_ answer: String) async throws {
        try await withTrash { main, data, bin in
            let asked = Mutex(0), closed = data.appending(path: "old/deep").path
            let stopped = Mutex(0)
            main.elevate = (run: { items in
                asked.withLock { $0 += 1 }
                if answer == "declined" { return nil }
                // An administrator can read what the account could not.
                chmod(closed, 0o700)
                return AdminTrash.outcomes(items, AdminTrash.move(items, trash: bin.path, owner: getuid()), failure: "")
            }, stop: { stopped.withLock { $0 += 1 } })
            // Closed to this account after the scan, as another person's folder would be.
            chmod(closed, 0)
            defer { chmod(closed, 0o700) }
            try select("/old", main)
            main.moveToTrash(nil)
            let sheet = try #require(main.trashSheet)
            try await wait { if case .elevate = sheet.stage { true } else { false } }
            guard case .elevate(let items, let facts) = sheet.stage else { return }
            #expect(items.count == 1 && items[0].inside == 3 && facts.first?.title == "Needs an administrator")
            // Nothing happens before the warnings are on screen and the button is pressed.
            #expect(asked.withLock { $0 } == 0)
            try await wait { sheet.factsAreShown }
            try await snapshotSheet(sheet, "SNAPSHOT_ELEVATE")
            var mayQuit: Bool?
            sheet.whenMoved = { mayQuit = $0 }
            sheet.move()
            // Closing while it is under way reaches the request, and the sheet stays to say what happened.
            sheet.close()
            #expect(stopped.withLock { $0 } == 1 && main.trashSheet === sheet)
            if answer == "declined" {
                // A refused password leaves the question open and the folder in place, and a waiting Quit is called off.
                // Cancel was pressed while the password was asked for, so the sheet goes when the answer is no.
                try await wait { asked.withLock { $0 } == 1 && main.trashSheet == nil }
                #expect(mayQuit == false && FileManager.default.fileExists(atPath: data.appending(path: "old").path))
                try await wait { !main.busy }
            } else {
                try await wait { main.trashSheet == nil && !main.busy }
                #expect(FileManager.default.fileExists(atPath: bin.appending(path: "old/b.txt").path))
                #expect(!FileManager.default.fileExists(atPath: data.appending(path: "old").path))
                #expect(!main.report!.tree.nodes.contains { main.report!.tree.displayName($0) == "old" })
            }
        }
    }
}

extension Window {
    /// Administrator mode asks nothing, but a system location is still shown first. These made-up folders are below /private, which is one.
    @Test func administratorModeAsksForSystemLocations() async throws {
        try await withTrash { main, data, _ in
            let report = main.report!, node = try #require(report.tree.nodes.first { report.tree.path($0) == data.path + "/old" })
            let sheet = TrashSheet([node], in: report, home: main.home, trash: main.makeTrash(), isAdministrator: true) { _ in }
            try await wait { if case .checking = sheet.stage { false } else { true } }
            try await Task.sleep(for: .milliseconds(100))
            guard case .ready = sheet.stage else { Issue.record("Not asked"); return }
            #expect(FileManager.default.fileExists(atPath: data.path + "/old"))
            sheet.close()
        }
    }
}

extension Window {
    /// In administrator mode a refusal by macOS is tried again as administrator, and that answer counts, whatever it is.
    /// A move that could not be confirmed is never tried again.
    @Test(arguments: [true, false]) func onlyRefusalsAreTriedAgain(_ isDenied: Bool) async throws {
        try await withTrash { main, data, _ in
            let report = main.report!, node = try #require(report.tree.nodes.first { report.tree.path($0) == data.path + "/old" }), asked = Mutex(0)
            let trash = Trash(mover: { source in
                if isDenied { throw CocoaError(.fileWriteNoPermission) }
                // Says it moved something, but the item is still there.
                return source
            })
            let sheet = TrashSheet([node], in: report, home: main.home, trash: trash, elevated: (run: { items in
                asked.withLock { $0 += 1 }
                // The connection ended before the answer came.
                return AdminTrash.outcomes(items, [], failure: "")
            }, stop: {}), isAdministrator: true) { _ in }
            main.window!.beginSheet(sheet.window, completionHandler: nil)
            try await wait { sheet.factsAreShown }
            sheet.move()
            try await wait { if case .finished = sheet.stage { true } else { false } }
            guard case .finished(let outcomes) = sheet.stage else { return }
            #expect(outcomes.count == 1 && asked.withLock { $0 } == (isDenied ? 1 : 0))
            #expect(outcomes[0].problem?.contains(isDenied ? "It is not known" : "Something else may have been moved") == true)
            sheet.close()
        }
    }
}

extension Window {
    /// Another account's Trash and this account's own, selected together in either order: nothing moves.
    @Test(arguments: [false, true]) func ownTrashStopsAMixedSelection(_ ownFirst: Bool) async throws {
        try await withTrash { main, data, _ in
            let fm = FileManager.default, asked = Mutex(0)
            for name in ["me", "her"] {
                try fm.createDirectory(at: data.appending(path: name + "/.Trash"), withIntermediateDirectories: true)
                try Data([1]).write(to: data.appending(path: name + "/.Trash/x"))
            }
            let tree = Scanner(workers: 1).scan(data.path, home: ""), report = Report(tree, metric: .allocated, palette: [1], administrator: true)
            let nodes = try ["me", "her"].map { name in try #require(tree.nodes.first { tree.path($0) == data.path + "/" + name + "/.Trash/x" }) }
            let sheet = TrashSheet(ownFirst ? nodes : nodes.reversed(), in: report, home: data.path + "/me", trash: main.makeTrash(),
                                   elevated: (run: { _ in asked.withLock { $0 += 1 }; return nil }, stop: {}), isAdministrator: true) { _ in }
            try await wait { if case .checking = sheet.stage { false } else { true } }
            guard case .refused(.alreadyInTrash(let path)) = sheet.stage else { Issue.record("Not refused"); return }
            #expect(path == data.path + "/me/.Trash/x" && asked.withLock { $0 } == 0)
            sheet.close()
        }
    }
}
