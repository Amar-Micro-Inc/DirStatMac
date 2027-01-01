// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Foundation
import Interface
import ScanCore
import SwiftUI
import Testing
import Treemap
@testable import DirStatMac

/// Small known folder: big/{a.BIN 400 KB, b.bin 200 KB, deep/c.txt 100 KB}, d.txt 50 KB, none 10 KB, empty/.
@MainActor func withFixture<T>(_ body: (String) async throws -> T) async throws -> T {
    // The scanner refuses paths that go through a link, and /var is one.
    let temporary = realpath(NSTemporaryDirectory(), nil)!
    defer { free(temporary) }
    let root = URL(filePath: String(cString: temporary)).appending(path: "dirstatmac-window-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in ["big/deep", "empty"] { try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
    for (name, size) in [("big/a.BIN", 400), ("big/b.bin", 200), ("big/deep/c.txt", 100), ("d.txt", 50), ("none", 10)] {
        try Data(repeating: 7, count: size * 1000).write(to: root.appending(path: name))
    }
    return try await body(root.path)
}

private func node(_ path: String, _ tree: Tree) -> NodeID { tree.nodes.first { String(decoding: tree.relativePath($0), as: UTF8.self) == path }! }

@MainActor func wait(_ condition: () -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(10)
    while !condition() {
        try #require(ContinuousClock.now < limit, "timed out")
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func forgetLayout() {
    for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSSplitView Subview Frames ") || key.hasPrefix("NSTableView ") {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// For looking at the result: SNAPSHOT=file.png keeps a picture of the window, in dark mode with SNAPSHOT_DARK=yes.
@MainActor func snapshot(_ main: WindowController, _ variable: String) async throws {
    guard let file = ProcessInfo.processInfo.environment[variable] else { return }
    if ProcessInfo.processInfo.environment["SNAPSHOT_DARK"] != nil { main.window!.appearance = NSAppearance(named: .darkAqua) }
    main.window!.orderFrontRegardless()
    try await Task.sleep(for: .seconds(1))
    try Process.run(URL(filePath: "/usr/sbin/screencapture"), arguments: ["-x", "-o", "-l", "\(main.window!.windowNumber)", file]).waitUntilExit()
    // The tool can report success and write nothing.
    #expect(FileManager.default.fileExists(atPath: file))
}

@MainActor @Test func totalsAndTypes() async throws {
    try await withFixture { path in
        let tree = Scanner(workers: 2).scan(path, home: NSHomeDirectory())
        let report = Report(tree, metric: .logical, palette: [1, 2])
        #expect(report.totals.files[0] == 5 && report.totals.folders[0] == 3)
        let big = Int(node("big", tree))
        #expect(report.totals.files[big] == 3 && report.totals.folders[big] == 1)
        #expect(report.totals.changed[0] == tree.nodes.map { tree.modified($0) }.max())
        // Case-only variants share a row; colors follow size, and the last one repeats.
        #expect(report.types.groups.map(\.suffix) == ["bin", "txt", ""])
        #expect(report.types.groups.map(\.bytes) == [600_000, 150_000, 10_000])
        #expect(report.types.groups.map(\.files) == [2, 2, 1])
        #expect(report.types.groups.map(\.color) == [1, 2, 2])
        #expect(report.ancestors(of: node("big/deep/c.txt", tree)) == [0, node("big", tree), node("big/deep", tree)])
    }
}

private let sampleOwners = [owned(501, 3, 100, 900), owned(0, 9, 500, 500), owned(4_000_000_000, 7, 300, 100)]
private func owned(_ id: UInt32, _ names: Int, _ allocated: UInt64, _ logical: UInt64) -> AccountTotal {
    var total = AccountTotal(id: id)
    (total.names, total.allocated, total.logical) = (names, allocated, logical)
    return total
}

@MainActor @Test func ownersAreNamedAndOrdered() {
    #expect(OwnerGroup.list(sampleOwners, metric: .allocated).map(\.account) == [0, 4_000_000_000, 501])
    #expect(OwnerGroup.list(sampleOwners, metric: .logical).map(\.bytes) == [900, 500, 100])
    #expect(Owners.name(0) == "System" && Owners.name(4_000_000_000) == "4000000000")
    #expect(!Owners.name(getuid()).isEmpty && Owners.name(getuid()) != String(getuid()))
    #expect(Owners.isAnotherPerson(502, than: 501) && !Owners.isAnotherPerson(501, than: 501) && !Owners.isAnotherPerson(0, than: 501))
}

@MainActor @Test func unknownOwnersAreListedButNotOffered() {
    #expect(Owners.name(AccountTotal.unknown) == "Unknown")
    let totals = TotalsPane()
    var choices: [UInt32?] = []
    totals.onChoose = { choices.append($0) }
    totals.show(OwnerGroup.list(sampleOwners + [owned(AccountTotal.unknown, 1, 50, 50)], metric: .allocated), account: 0)
    #expect(totals.owners.table.numberOfRows == 4 && totals.person.itemTitles == ["All", "System", "4000000000", Owners.name(501)])
    #expect(totals.person.titleOfSelectedItem == "System")
    totals.owners.table.selectRowIndexes([3], byExtendingSelection: false)
    #expect(choices.isEmpty && totals.owners.table.selectedRow == 0)
    totals.owners.table.selectRowIndexes([1], byExtendingSelection: false)
    #expect(choices == [4_000_000_000])
}

@MainActor @Suite(.serialized) struct Window {
    @Test func ownersSwitchAndColumn() async throws {
        try await withFixture { path in
            forgetLayout()
            let saved = Preferences.shared.showsOwners
            Preferences.shared.showsOwners = true
            defer { Preferences.shared.showsOwners = saved }
            let main = WindowController(), totals = main.totals
            #expect(!totals.types.scroll.isHidden && totals.owners.scroll.isHidden)
            main.scan(path)
            try await wait { main.report != nil && main.map.map != nil }
            totals.choice.selectedSegment = 1
            totals.switchList()
            #expect(totals.types.scroll.isHidden && !totals.owners.scroll.isHidden)

            let list = totals.owners
            list.show(OwnerGroup.list(sampleOwners, metric: .allocated))
            @MainActor func text(_ column: Int) -> [String] {
                (0..<list.table.numberOfRows).map { (list.table.view(atColumn: column, row: $0, makeIfNecessary: true) as! TextCell).textField!.stringValue }
            }
            #expect(list.table.tableColumns.map(\.title) == ["Owned by", "Bytes", "% Bytes", "Files"])
            #expect(text(0)[...1] == ["System", "4000000000"] && text(3) == ["9", "7", "3"])
            #expect(text(2) == [500, 300, 100].map { Format.percent($0 / 900) })
            list.table.sortDescriptors = [NSSortDescriptor(key: "Files", ascending: true)]
            #expect(text(3) == ["3", "7", "9"])

            // Beside the name from the start. The other columns can be turned on or off from the headers.
            let outline = main.files.outline, owner = outline.tableColumn(withIdentifier: TreePane.Column.owner.id)!
            #expect(!owner.isHidden && outline.column(withIdentifier: owner.identifier) == 1 && main.lists.owners.state == .on)
            #expect(outline.tableColumns.filter { !main.files.outlineView(outline, userCanChangeVisibilityOf: $0) }.map(\.title) == ["Name", "Owner"])
            let click = NSEvent.mouseEvent(with: .rightMouseDown, location: outline.headerView!.convert(NSPoint(x: 20, y: 5), to: nil), modifierFlags: [], timestamp: 0,
                                           windowNumber: main.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let listed = outline.headerView!.menu(for: click)!.items.map(\.title)
            #expect(TreePane.Column.allCases.allSatisfy { listed.contains($0.title) })
            outline.sortDescriptors = [NSSortDescriptor(key: "owner", ascending: true)]
            #expect(outline.numberOfRows == 5)
            let me = Owners.name(getuid()), mine = main.report!.owners, at = outline.column(withIdentifier: owner.identifier)
            #expect((0..<5).allSatisfy { (outline.view(atColumn: at, row: $0, makeIfNecessary: true) as! TextCell).textField!.stringValue == me })
            #expect(mine.map(\.title) == [me] && mine.first?.files == 5 && mine.first?.bytes == main.report!.size(0))
            #expect(!main.status.stringValue.contains("owned by"))
            try await snapshot(main, "SNAPSHOT_OWNERS")

            // One command hides all of it, gives the space to the types, and brings it back.
            let height = totals.types.scroll.frame.height
            let box = main.lists.owners
            box.sendAction(box.action, to: box.target)
            try await wait { totals.choice.isHidden }
            #expect(box.state == .off)
            main.window!.layoutIfNeeded()
            #expect(owner.isHidden && !totals.types.scroll.isHidden && totals.owners.scroll.isHidden)
            #expect(totals.types.scroll.frame.height > height + 20 && outline.sortDescriptors.first?.key == "proportion")
            try await snapshot(main, "SNAPSHOT_HIDDEN")
            main.toggleOwners(nil)
            try await wait { !totals.choice.isHidden && !owner.isHidden && box.state == .on }
        }
    }

    /// The filter here is a scan of a second folder that lacks the "hidden" files, so every wrong use of its items shows as a wrong path.
    /// The real filter on a real folder with several owners: REAL_OWNERS=/Applications.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REAL_OWNERS"] != nil))
    func realOwners() async throws {
        let saved = Preferences.shared.showsOwners
        Preferences.shared.showsOwners = true
        defer { Preferences.shared.showsOwners = saved }
        forgetLayout()
        let main = WindowController()
        main.scan(ProcessInfo.processInfo.environment["REAL_OWNERS"]!)
        try await wait { main.report != nil && main.map.map != nil }
        let full = main.report!
        var bytes: UInt64 = 0, files = 0
        for owner in full.owners {
            let start = ContinuousClock.now
            main.filter(by: owner.account)
            try await wait { main.report?.whole?.account == owner.account }
            let part = main.report!
            print("OWNER \(owner.title): \(part.tree.fileCount) files, \(Format.size(part.size(0))), \(ContinuousClock.now - start)")
            #expect(part.tree.fileCount == owner.files && part.size(0) == owner.bytes)
            #expect(part.tree.nodes.allSatisfy { part.tree.relativePath($0) == full.tree.relativePath(part.original($0)) })
            bytes += part.size(0) ?? 0
            files += part.tree.fileCount
        }
        #expect(bytes == full.size(0) && files == full.tree.fileCount)
        if let other = full.owners.first(where: { Owners.isAnotherPerson($0.account) }) {
            main.filter(by: other.account)
            try await wait { main.report?.whole?.account == other.account }
            let tree = main.report!.tree
            main.files.reveal(tree.children(of: 0).max { tree.allocation($0) ?? 0 < tree.allocation($1) ?? 0 }!)
            main.window!.orderFrontRegardless()
            main.advice.popover.behavior = .applicationDefined
            main.showAdvice(nil)
            try await wait { main.advice.popover.isShown }
            print("ADVICE \(main.advice.title): \(main.advice.facts.map(\.title))")
            try await snapshot(main, "SNAPSHOT_REAL")
        }
    }

    @Test func filterIsForDisplayOnly() async throws {
        try await withFixture { path in try await withFixture { part in
            for name in ["big/a.BIN", "big/b.bin", "none"] { try FileManager.default.removeItem(atPath: part + "/" + name) }
            let filter: OwnerFilter = { full, _ in
                let tree = Scanner(workers: 1).scan(part, home: NSHomeDirectory())
                let places = Dictionary(uniqueKeysWithValues: full.nodes.map { (full.relativePath($0), $0) })
                return (tree, tree.nodes.map { places[tree.relativePath($0)]! })
            }
            forgetLayout()
            let saved = Preferences.shared.showsOwners
            Preferences.shared.showsOwners = true
            defer { Preferences.shared.showsOwners = saved }
            let main = WindowController(), totals = main.totals, me = getuid(), name = Owners.name(me)
            main.ownerFilter = filter
            main.scan(path)
            try await wait { main.report != nil && main.map.map != nil }
            let full = main.report!
            // The whole name fits at the default width.
            main.window!.layoutIfNeeded()
            #expect(totals.person.frame.width >= totals.person.intrinsicContentSize.width - 1)
            main.files.reveal(node("big/deep/c.txt", full.tree))
            main.map.onZoomIn?(node("big/deep/c.txt", full.tree))
            #expect(totals.person.itemTitles == ["All", name] && totals.person.titleOfSelectedItem == "All")

            // Choosing from the menu filters all panes and keeps the place.
            totals.person.menu!.performActionForItem(at: 1)
            try await wait { main.report?.whole != nil }
            let shown = main.report!.tree
            #expect(shown.fileCount == 2 && main.full!.tree === full.tree && totals.person.titleOfSelectedItem == name)
            #expect(main.files.selected == [node("big/deep/c.txt", shown)] && main.zoom == node("big", shown))
            #expect(main.types.table.numberOfRows == 1 && totals.owners.table.numberOfRows == 1 && totals.owners.table.selectedRow == 0)
            #expect(main.status.stringValue.hasPrefix("Only files owned by \(name)") && main.status.stringValue.contains(path + "/big/deep/c.txt"))

            // Actions and advice use the item in the full scan, and hidden files are named first.
            let warning = "This folder also holds items that the filter is hiding. Deleting it deletes those too."
            main.showAdvice(nil)
            try await wait { main.advice.title == "c.txt" }
            #expect(!main.advice.facts.contains { $0.detail == warning })
            main.files.reveal(node("big", shown))
            main.showAdvice(nil)
            try await wait { main.advice.title == "big" }
            #expect(main.advice.facts.first?.detail == warning)
            #expect(Array(main.advice.facts.dropFirst()) == Advice.facts(about: [node("big", full.tree)], in: full.tree, home: NSHomeDirectory()))
            main.files.reveal(node("big/deep", shown))
            main.showAdvice(nil)
            try await wait { main.advice.title == "deep" }
            #expect(!main.advice.facts.contains { $0.detail == warning })
            #expect(main.urls(main.files.selected).map { $0.path(percentEncoded: false) } == [path + "/big/deep"])
            main.files.reveal(node("big", shown))
            main.showAdvice(nil)
            try await wait { main.advice.title == "big" }
            try await snapshot(main, "SNAPSHOT_FILTER")

            // Refresh reads the real folder, then filters again.
            try Data(repeating: 7, count: 5000).write(to: URL(filePath: path + "/big/new.txt"))
            main.refresh(node("big", shown))
            try await wait { main.scanner == nil && main.report!.tree !== shown }
            #expect(main.full!.tree.rootPath == path && main.full!.tree.logicalSize(0) == 765_000)
            #expect(main.report!.fullTree === main.full!.tree && main.report!.tree.fileCount == 2)
            #expect(main.files.selected == [node("big", main.report!.tree)])

            // A late result for a choice that has changed is ignored. The owner list makes the same choice as the menu.
            main.filter(by: nil)
            #expect(main.report!.whole == nil && totals.person.titleOfSelectedItem == "All" && totals.owners.table.selectedRow == -1)
            main.filter(by: me)
            main.filter(by: nil)
            try await Task.sleep(for: .milliseconds(300))
            #expect(main.report!.whole == nil && !main.status.stringValue.hasPrefix("Only"))
            totals.owners.table.selectRowIndexes([0], byExtendingSelection: false)
            #expect(main.account == me)
            try await wait { main.report?.whole != nil }

            // A new scan keeps a person who owns something there, and drops one who does not.
            main.scan(path)
            #expect(totals.person.titleOfSelectedItem == name)
            try await wait { main.report != nil }
            #expect(main.report!.whole?.account == me)
            try await snapshot(main, "SNAPSHOT_FILTER_WIDE")
            main.filter(by: 4_000_000_000)
            main.scan(path)
            try await wait { main.report != nil }
            #expect(main.account == nil && main.report!.whole == nil)

            // Hiding owners returns to everything.
            main.filter(by: me)
            try await wait { main.report?.whole != nil }
            main.toggleOwners(nil)
            try await wait { totals.person.isHidden }
            #expect(main.account == nil && main.report!.whole == nil)
        } }
    }

    @Test func refreshKeepsThePlace() async throws {
        try await withFixture { path in
            let main = WindowController(), outline = main.files.outline
            main.scan(path)
            try await wait { main.report != nil }
            let old = main.report!.tree, folder = node("big", old)
            main.files.reveal(node("big/deep/c.txt", old))
            main.map.onZoomIn?(node("big/deep/c.txt", old))
            let rows = outline.numberOfRows
            try FileManager.default.removeItem(atPath: path + "/big/a.BIN")
            try Data(repeating: 7, count: 5000).write(to: URL(filePath: path + "/big/new.txt"))
            main.refresh(folder)
            #expect(main.report?.tree === old)
            try await wait { main.scanner == nil }
            let new = main.report!.tree
            try #require(new !== old, "\(main.status.stringValue)")
            #expect(new.logicalSize(0) == 365_000)
            #expect(outline.numberOfRows == rows)
            #expect(main.files.selected == [node("big/deep/c.txt", new)])
            #expect(main.zoom == node("big", new))

            // A refresh that is stopped, and one whose parent folder is gone, both leave the results alone.
            main.refresh(0)
            main.stopScan(nil)
            try await wait { main.scanner == nil }
            #expect(main.report!.tree === new && main.status.stringValue.hasPrefix("Not refreshed"))
            try FileManager.default.removeItem(atPath: path + "/big")
            main.refresh(node("big/deep", new))
            try await wait { main.scanner == nil }
            #expect(main.report!.tree === new && main.status.stringValue.hasPrefix("Not refreshed"))

            // Refreshing the missing folder itself removes it, and the map shows what is left.
            main.refresh(node("big", new))
            try await wait { main.scanner == nil }
            #expect(main.report!.tree !== new && main.report!.tree.logicalSize(0) == 60_000 && main.files.selected.isEmpty && main.zoom == 0)
        }
    }

    /// The indent of a deep row can be wider than the column itself, and any row on screen can be the widest.
    /// In every table, with and without a scan. The rows begin below the header, whatever its height.
    @Test func headersFollowTheTextSize() async throws {
        try await withFixture { path in
            forgetLayout()
            let old = Preferences.shared.fontSize
            defer { Preferences.shared.fontSize = old }
            let main = WindowController()
            let tables: [NSTableView] = [main.files.outline, main.lists.table, main.types.table, main.totals.owners.table]
            @MainActor func check(_ size: Double) async throws {
                Preferences.shared.fontSize = size
                try await wait { tables.allSatisfy { $0.headerView!.frame.height == max(ceil(size * 1.8), $0.tableColumns[0].headerCell.cellSize.height) } }
                main.window!.layoutIfNeeded()
                for table in tables {
                    #expect(table.tableColumns.allSatisfy { $0.headerCell.font!.pointSize == CGFloat(size) })
                    let header = table.headerView!, clip = table.enclosingScrollView!.contentView
                    #expect(header.frame.height >= table.tableColumns[0].headerCell.cellSize.height)
                    #expect(header.superview!.frame.height == header.frame.height && clip.contentInsets.top + clip.frame.minY >= header.frame.height)
                }
            }
            for size in [9, 28, 12] as [Double] { try await check(size) }
            main.scan(path)
            try await wait { main.report != nil && main.map.map != nil }
            for size in [28, 12, 20] as [Double] { try await check(size) }
            try await snapshot(main, "SNAPSHOT_HEADERS")
        }
    }

    @Test func fitsLongNamesInDeepFolders() async throws {
        try await withFixture { path in
            forgetLayout()
            let name = String(repeating: "W", count: 100)
            try Data([7]).write(to: URL(filePath: path + "/big/deep/" + name))
            let main = WindowController(), outline = main.files.outline
            main.scan(path)
            try await wait { main.report != nil }
            let file = node("big/deep/" + name, main.report!.tree)
            main.files.reveal(file)
            main.window!.layoutIfNeeded()
            let row = outline.row(forItem: NSNumber(value: file))
            for start in [30, 90, 2000] as [CGFloat] {
                outline.tableColumns[0].width = start
                outline.tableColumns[0].width = main.files.outlineView(outline, sizeToFitWidthOfColumn: 0)
                outline.layoutSubtreeIfNeeded()
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true)!
                #expect(abs(outline.frameOfCell(atColumn: 0, row: row).size.width - cell.fittingSize.width) <= 1)
            }
        }
    }

    @Test func panesFollowOneSelection() async throws {
        try await withFixture { path in
            forgetLayout()
            let main = WindowController()
            // Halves, then three quarters and one quarter.
            let whole = main.window!.contentView!.bounds
            #expect(abs(main.lists.view.frame.height - main.map.frame.height) < 4)
            #expect(abs(main.files.scroll.frame.width - whole.width * 0.75) < 4)
            main.scan(path)
            try await wait { main.report != nil && main.map.map != nil }
            let report = main.report!, tree = report.tree, outline = main.files.outline
            #expect(outline.numberOfRows == 5)

            // Size order, then the same rows by name.
            @MainActor func names() -> [String] { (0..<outline.numberOfRows).map { tree.displayName((outline.item(atRow: $0) as! NSNumber).uint32Value) } }
            #expect(names().dropFirst() == ["big", "d.txt", "none", "empty"])
            outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
            #expect(names().dropFirst() == ["big", "d.txt", "empty", "none"])

            // Double-clicking a header's edge fits the header and the text below it, however narrow the column was.
            for table in [outline, main.types.table] {
                for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                    let old = column.width
                    let fit = { table === outline ? main.files.outlineView(outline, sizeToFitWidthOfColumn: index) : main.types.tableView(table, sizeToFitWidthOfColumn: index) }
                    column.width = 30
                    let width = fit()
                    #expect(width > column.headerCell.cellSize.width)
                    column.width = width
                    #expect(fit() == width)
                    if let cell = table.view(atColumn: index, row: 0, makeIfNecessary: true) as? TextCell {
                        table.layoutSubtreeIfNeeded()
                        #expect(cell.frame.width >= cell.fittingSize.width)
                    }
                    if ProcessInfo.processInfo.environment["SNAPSHOT_FIT"] == nil { column.width = old }
                }
            }
            try await snapshot(main, "SNAPSHOT_FIT")

            // Clicking the map opens the folders above the file, selects it, and picks its type.
            let file = node("big/deep/c.txt", tree)
            main.map.onSelect?(file, false)
            #expect(main.files.selected == [file])
            #expect(main.types.table.selectedRow == 1)
            // The window may still be settling its size, which draws the map again.
            try await wait {
                guard let map = main.map.map, let outlined = main.map.chosen.path?.boundingBox, let hit = map.rectangle(of: file, in: tree) else { return false }
                return abs(outlined.width * CGFloat(map.width) / main.map.bounds.width - hit.width) < 1
            }

            // Command-click adds, and a second one removes.
            let other = node("d.txt", tree)
            main.map.onSelect?(other, true)
            #expect(Set(main.files.selected) == [file, other])
            main.map.onSelect?(other, true)
            #expect(main.files.selected == [file])

            // The advice takes no room in the window: it pops up on demand and goes away with the selection.
            #expect(!main.advice.popover.isShown && main.advice.title.isEmpty)
            main.showAdvice(nil)
            try await wait { main.advice.title == "c.txt" }
            #expect(main.totals.view.superview!.subviews.count == 2)
            // The test process is never the active app, where a transient pop-up closes at once.
            main.window!.orderFrontRegardless()
            main.advice.popover.behavior = .applicationDefined
            main.showAdvice(nil)
            try await wait { main.advice.popover.isShown }
            // It opens exactly as tall as its text: offering more height changes nothing.
            let shown = try #require(main.advice.popover.contentViewController as? any Measurable)
            #expect(main.advice.popover.contentSize.height > 60)
            // macOS may round the pop-up up to a whole point, never down.
            let fits = shown.sizeThatFits(in: NSSize(width: 10_000, height: 5_000)), size = main.advice.popover.contentSize
            #expect(fits.width == size.width && (0..<1).contains(size.height - fits.height))
            #expect(abs(main.advice.popover.contentViewController!.view.frame.height - main.advice.popover.contentSize.height) < 1)
            try await snapshot(main, "SNAPSHOT_ADVICE")
            main.files.reveal(other)
            #expect(main.advice.title.isEmpty)
            try await wait { !main.advice.popover.isShown }
            main.files.reveal(file)

            // Zoom moves one folder at a time and stops at both ends.
            for expected in [node("big", tree), node("big/deep", tree), node("big/deep", tree)] { main.map.onZoomIn?(file); #expect(main.zoom == expected) }
            for expected in [node("big", tree), 0, 0] { main.map.onZoomOut?(); #expect(main.zoom == expected) }

            // A metric change keeps the selection and the open folders.
            let rows = outline.numberOfRows
            Preferences.shared.usesLogicalSize.toggle()
            defer { Preferences.shared.usesLogicalSize.toggle() }
            try await wait { main.report!.metric == (Preferences.shared.usesLogicalSize ? .logical : .allocated) }
            #expect(main.files.selected == [file] && outline.numberOfRows == rows)

            main.types.onSelect?(0)
            try await wait { main.map.types.path?.isEmpty == false }
            try await snapshot(main, "SNAPSHOT")
        }
    }

    @Test func stopAndFailedScansLeaveAUsableWindow() async throws {
        let main = WindowController()
        main.scan("/nonexistent-\(UUID())")
        try await wait { main.scanner == nil }
        #expect(main.report == nil && main.files.isStart)
        try await withFixture { path in
            main.scan(path)
            main.scan(path)
            try await wait { main.report != nil }
            #expect(main.report!.tree.state != .cancelled)
        }
    }
}

@MainActor private protocol Measurable { func sizeThatFits(in size: CGSize) -> CGSize }
extension NSHostingController: Measurable {}

extension Window {
    @Test func folderProgress() async throws {
        try await withFixture { path in
            let main = WindowController(), outline = main.files.outline
            var time = 0.0
            main.now = { time }
            main.scan(path)
            #expect(outline.numberOfRows == 1 && main.block == nil)
            let row = try #require(outline.item(atRow: 0))
            let name = main.files.outlineView(outline, viewFor: outline.outlineTableColumn, item: row) as? TextCell
            #expect(name?.textField?.stringValue == path + " — Scanning…")
            let changed = outline.tableColumn(withIdentifier: TreePane.Column.changed.id)
            #expect(main.files.outlineView(outline, viewFor: changed, item: row) == nil)
            #expect(main.progress?.percent == nil)
            try await wait { !main.busy }
            #expect(main.progress == nil && main.block == nil && main.report != nil)
            main.rescan(nil)
            #expect(main.progress?.percent == 0)
            time = 1
            main.updateProgress()
            #expect(main.block?.heading.stringValue.contains("about ") == true)
            main.togglePause(nil)
            #expect(main.block?.heading.stringValue.hasPrefix("Paused") == true)
            let frozen = main.block?.bar.doubleValue
            time = 3
            main.updateProgress()
            #expect(main.block?.bar.doubleValue == frozen && main.progress?.rate == 0)
            main.togglePause(nil)
            try await wait { !main.busy }
            let old = try #require(main.report?.tree)
            main.refresh(0)
            time = 4
            main.updateProgress()
            #expect(main.report?.tree === old && main.block == nil)
            #expect(main.status.stringValue.contains("per second") && main.status.stringValue.contains("about "))
            main.stopScan(nil)
            try await wait { !main.busy }
            #expect(main.progress == nil && main.report?.tree === old)
            main.scan(path + "/missing")
            time = 5
            main.updateProgress()
            #expect(main.block?.bar.isIndeterminate == true)
            try await wait { !main.busy }
            #expect(main.block == nil && main.progress == nil && main.files.isStart)
            main.scan(path)
            time = 6
            main.updateProgress()
            let block = try #require(main.block)
            main.window!.close()
            #expect(main.progress == nil && main.block == nil && block.view.superview == nil)
            #expect(main.files.isStart && !main.busy)
        }
    }
}
