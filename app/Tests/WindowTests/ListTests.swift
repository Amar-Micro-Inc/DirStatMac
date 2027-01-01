// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Interface
import Testing
import Treemap
@testable import ScanCore
@testable import DirStatMac

private func sampleTree(_ path: String = "/Example") -> Tree {
    let tree = Tree()
    tree.rootPath = path
    tree.volumes = [1]
    tree.state = .complete
    add(tree, "", parent: Tree.none, kind: .directory)
    return tree
}

@discardableResult private func add(_ tree: Tree, _ name: String, parent: NodeID = 0, kind: Kind = .file,
                                    flags: NodeFlags = [], physical: UInt64 = 1, logical: UInt64 = 1,
                                    owner: UInt32 = 0, number: UInt64? = nil) -> NodeID {
    let id = UInt64(tree.nodes.count + 1)
    return Array(name.utf8).withUnsafeBytes {
        tree.append(name: $0, parent: parent, flags: NodeFlags(kind: kind, volume: 0).union(flags),
                    fileID: number ?? id, allocated: physical, logical: logical, modified: 1_700_000_000 + UInt32(id), account: owner)!
    }
}

private func finished(_ tree: Tree, admin: Bool = false) -> Report {
    tree.settle()
    return Report(tree, metric: .allocated, palette: Treemap.palette, administrator: admin)
}

@Test func listRanking() throws {
    let tree = sampleTree()
    let dir = add(tree, "Café", kind: .directory)
    let sparse = add(tree, "CAFÉ.mov", parent: dir, physical: 0, logical: 5000)
    let unknown = add(tree, "cafe", flags: [.noAllocation, .noLogical], physical: 8000, logical: 8000)
    let link = add(tree, "a", physical: 2000, logical: 2000, number: 9000)
    let alias = add(tree, "b", physical: 2000, logical: 2000, number: 9000)
    tree.linkCounts = [link: 2, alias: 2]
    for i in 1...101 { add(tree, "File-\(i)", physical: UInt64(i), logical: UInt64(i), owner: 4_000_000_000) }
    var report = finished(tree)
    let names = try #require(SearchNames(tree))
    #expect(names.matches("", in: report).rows.isEmpty)
    #expect(names.matches("caFÉ", in: report).rows == [dir, sparse, unknown])
    let physical = FileResults.largest(in: report).rows
    #expect(physical.count == 100 && physical.first == link)
    #expect(!physical.contains(alias) && !physical.contains(sparse) && !physical.contains(unknown))
    report.metric = .logical
    let logical = FileResults.largest(in: report).rows
    #expect(logical.prefix(2) == [sparse, link] && !logical.contains(alias) && !logical.contains(unknown))
    let filtered = Report(report, onlyOwnedBy: 0, palette: [1]) { tree, account in
        let part = tree.owned(by: account)
        return (part.tree, part.original)
    }
    #expect(FileResults.largest(in: filtered).rows.map(filtered.original) == [sparse, link])
}

@Test func millionNames() throws {
    let tree = sampleTree()
    for i in 1...1_300_000 {
        add(tree, "Example-\(i).txt", physical: UInt64(i % 20_000))
    }
    let report = finished(tree)
    let start = ContinuousClock.now
    let index = try #require(SearchNames(tree))
    let ready = ContinuousClock.now
    let narrow = index.matches("PLE-1300000", in: report).rows
    let next = ContinuousClock.now
    let broad = index.matches("EXAMPLE", in: report)
    let rows = broad.rows
    print("LISTS 1,300,000 entries. Index \(ready - start), narrow \(next - ready), all \(ContinuousClock.now - next)")
    #expect(narrow == [1_300_000])
    #expect(broad.count == 1_300_000 && rows.count == 10_000)
    #expect(rows.first == 19_999 && tree.allocation(rows.last!) == 19_846)
}

@Test func previewPolicy() {
    let tree = sampleTree()
    let folder = add(tree, "Folder", kind: .directory)
    let file = add(tree, "Local", parent: folder)
    let skip = add(tree, "Excluded", kind: .directory, flags: .excluded)
    let blocked = [folder, add(tree, "Link", kind: .symlink), add(tree, "Pipe", kind: .special),
                   add(tree, "Online", flags: .dataless), add(tree, "Unknown", flags: .noFlags),
                   add(tree, "Hidden", parent: skip), add(tree, "Skip", flags: .excluded)]
    let report = finished(tree)
    #expect(report.canPreview([file]))
    for id in blocked { #expect(!report.canPreview([file, id])) }
    #expect(!Report(tree, metric: .logical, palette: [1], administrator: true).canPreview([file]))
    for path in ["/Example/Library/Mobile Documents/Test", "/Example/Library/cloudstorage", "/Example/Dropbox"] {
        let cloud = sampleTree(path)
        let id = add(cloud, "Local")
        #expect(!finished(cloud).canPreview([id]))
    }
}

extension Window {
    @Test func listNavigation() async throws {
        let tree = sampleTree()
        let folder = add(tree, "Projects", kind: .directory)
        for (i, name) in ["Harbor.mov", "Forest.mov", "Sunrise.jpg", "Lake.mov", "Meadow.mov", "City.mov",
                           "River.mov", "Sketch.pdf", "Bridge.mov", "Market.mov", "Street.mov", "Island.mov"].enumerated() {
            let amount = UInt64(12 - i) * 8_000_000
            add(tree, name, parent: folder, physical: amount, logical: amount + 2048)
        }
        let main = WindowController(), lists = main.lists, table = lists.table, window = main.window!
        defer { window.orderOut(nil); main.clearScan(nil) }
        main.show(finished(tree))
        window.setContentSize(.init(width: 1320, height: 780))
        window.orderFrontRegardless()
        let app = AppDelegate()
        app.main = main
        let menu = app.menu(), view = try #require(menu.item(withTitle: "View")?.submenu)
        for (index, title) in ["All Files", "Largest Files", "Search"].enumerated() {
            #expect(view.item(withTitle: title)?.keyEquivalent == String(index + 1))
        }
        #expect(menu.item(withTitle: "Edit")?.submenu?.item(withTitle: "Find…")?.keyEquivalent == "f")
        #expect(menu.item(withTitle: "File")?.submenu?.item(withTitle: "Quick Look")?.keyEquivalentModifierMask == [])
        #expect(view.item(withTitle: "Select Enclosing Folder")?.keyEquivalent == "\u{F700}")
        try await snapshot(main, "SNAPSHOT_LIST_ALL")
        lists.choice.selectedSegment = 1
        lists.choice.sendAction(lists.choice.action, to: lists.choice.target)
        try await wait { lists.rows.count == 12 }
        table.selectRowIndexes([0], byExtendingSelection: false)
        try await wait { main.map.chosen.path != nil }
        #expect(main.status.stringValue.contains("Harbor.mov") && main.types.table.selectedRow >= 0)
        #expect(main.urls(lists.targets).first?.path == "/Example/Projects/Harbor.mov")
        #expect(table.menu?.item(withTitle: "Show in All Files") != nil)
        #expect(table.tableColumn(withIdentifier: TreePane.Column.owner.id)?.isHidden == !Owners.isShown)
        var copied = "", revealed = [URL]()
        main.copyPaths = { copied = $0 }
        main.reveal = { revealed = $0 }
        for title in ["Reveal in Finder", "Copy Path"] {
            let command = try #require(table.menu?.item(withTitle: title))
            #expect(main.validateMenuItem(command))
            NSApp.sendAction(command.action!, to: command.target, from: command)
        }
        #expect(copied == "/Example/Projects/Harbor.mov" && revealed == main.urls([2]))
        #expect(main.canPreview && main.preview.urls.isEmpty)
        main.showAdvice(nil)
        try await wait { main.advice.title == "Harbor.mov" }
        main.advice.close()
        for column in table.tableColumns {
            for ascending in [true, false] {
                table.sortDescriptors = [NSSortDescriptor(key: column.identifier.rawValue, ascending: ascending)]
                let key = column.identifier.rawValue
                let expected: NodeID?
                switch key {
                case "name": expected = ascending ? 10 : 4
                case "physical", "logical": expected = ascending ? 13 : 2
                case "changed": expected = ascending ? 2 : 13
                default: expected = lists.rows.first
                }
                try await wait { lists.rows.first == expected }
                #expect(lists.selected == [2] && lists.rows.count == 12)
            }
        }
        main.enclosing(nil)
        #expect(lists.mode == .all && main.files.selected == [folder])
        main.search(nil)
        #expect(lists.rows.isEmpty && lists.field.currentEditor() != nil)
        for text in ["river", "city", "MOV"] {
            lists.field.stringValue = text
            lists.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        try await wait { lists.rows.count == 10 }
        table.selectRowIndexes([1], byExtendingSelection: false)
        window.makeFirstResponder(table)
        try await snapshot(main, "SNAPSHOT_LISTS")
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
        try await snapshot(main, "SNAPSHOT_LISTS_SMALL")
        table.sendAction(table.doubleAction, to: table.target)
        #expect(lists.mode == .all && main.files.selected == [3])
        main.largestFiles(nil)
        try await wait { lists.rows.count == 12 }
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        main.showInTree(nil)
        #expect(Set(main.files.selected) == [2, 3])
        main.clearScan(nil)
        #expect(lists.rows.isEmpty && lists.field.stringValue.isEmpty && main.files.isStart)
    }
}

extension Window {
    @Test func paneVisibility() throws {
        let name = UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let main = WindowController(defaults: defaults)
        let report = finished(sampleTree())
        main.show(report)
        let window = main.window!
        window.layoutIfNeeded()
        let width = main.lists.view.frame.width, height = main.lists.view.frame.height
        let item = NSMenuItem(title: "Show Map", action: #selector(WindowController.toggleMap), keyEquivalent: "")
        #expect(main.validateMenuItem(item) && item.state == .on)
        main.toggleMap(nil)
        main.toggleTypes(nil)
        #expect(main.validateMenuItem(item) && item.state == .off)
        #expect(main.lists.view.frame.width > width && main.lists.view.frame.height > height)
        let again = WindowController(defaults: defaults)
        again.show(report)
        #expect(again.map.isHidden && again.totals.view.isHidden)
        main.toggleMap(nil)
        main.toggleTypes(nil)
        #expect(abs(main.lists.view.frame.width - width) <= 2)
        #expect(abs(main.lists.view.frame.height - height) <= 2)
    }

    @Test func listRefreshAndKeyboard() async throws {
        try await withFixture { path in
            let main = WindowController(), window = main.window!, lists = main.lists
            defer { main.clearScan(nil); window.orderOut(nil) }
            window.orderFrontRegardless()
            main.scan(path)
            try await wait { main.report != nil }
            main.largestFiles(nil)
            try await wait { lists.rows.count == 5 }
            let report = try #require(main.report)
            let first = lists.rows[0]
            let urls = await Task.detached { report.previewURLs([first]) }.value
            #expect(urls == main.urls([first]) && !urls.isEmpty)
            main.map.onSelect?(first, false)
            #expect(lists.selected == [first])
            var requests = 0
            main.preview.present = { requests += 1 }
            let quickLook = try #require(lists.table.menu?.item(withTitle: "Quick Look"))
            #expect(main.validateMenuItem(quickLook) && requests == 0)
            lists.table.selectRowIndexes([0, 1], byExtendingSelection: false)
            NSApp.sendAction(quickLook.action!, to: quickLook.target, from: quickLook)
            try await wait { requests == 1 }
            #expect(main.preview.numberOfPreviewItems(in: nil) == 2)
            #expect((main.preview.previewPanel(nil, previewItemAt: 0) as? URL) == urls.first)
            lists.table.selectRowIndexes([0], byExtendingSelection: false)
            #expect(main.preview.urls.isEmpty)
            let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
            lists.table.keyDown(with: enter)
            #expect(lists.mode == .all && main.files.selected == [first])
            main.enclosing(nil)
            let outline = main.files.outline, folder = outline.item(atRow: outline.selectedRow)!
            outline.keyDown(with: enter)
            #expect(!outline.isItemExpanded(folder))
            outline.keyDown(with: enter)
            #expect(outline.isItemExpanded(folder))
            main.search(nil)
            let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
            for pane in [lists.table, main.types.table, main.map] as [NSView] {
                window.sendEvent(tab)
                #expect(window.firstResponder === pane)
            }
            try await wait { main.map.map != nil }
            let right = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)!
            main.map.keyDown(with: right)
            #expect(!lists.selected.isEmpty)
            main.largestFiles(nil)
            try await wait { lists.rows.count == 5 }
            lists.table.selectRowIndexes([0], byExtendingSelection: false)
            try Data([1]).write(to: URL(filePath: path).appending(path: "extra"))
            main.refresh(0)
            try await wait { main.scanner == nil && lists.rows.count == 6 }
            #expect(main.urls(lists.selected) == urls)
            try FileManager.default.moveItem(at: urls[0], to: URL(filePath: path).appending(path: "renamed"))
            try FileManager.default.createSymbolicLink(at: urls[0], withDestinationURL: URL(filePath: path).appending(path: "extra"))
            let replaced = await Task.detached { report.previewURLs([first]) }.value
            #expect(replaced.isEmpty)
            main.scan(path)
            #expect(lists.rows.isEmpty && lists.mode == .all)
            try await wait { main.scanner == nil }
        }
    }
}

extension Window {
    @Test func listUpdates() async throws {
        let tree = sampleTree()
        let sparse = add(tree, "Part zero", physical: 0, logical: 20_000)
        for i in 1...10_001 { add(tree, "Part \(i)", physical: UInt64(i), logical: UInt64(i), owner: 4_000_000_000) }
        var report = finished(tree)
        let main = WindowController(), lists = main.lists
        defer { main.clearScan(nil) }
        main.show(report)
        main.largestFiles(nil)
        try await wait { lists.rows.count == 100 }
        #expect(!lists.rows.contains(sparse))
        report.metric = .logical
        main.show(report)
        try await wait { lists.rows.first == sparse }
        #expect(lists.table.sortDescriptors.first?.key == "logical")
        main.search(nil)
        lists.field.stringValue = "part"
        lists.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        try await wait { lists.rows.count == 10_000 }
        #expect(lists.count.stringValue.contains(10_002.formatted()) && lists.rows.first == sparse)
        let filtered = Report(report, onlyOwnedBy: 0, palette: [1], filter: main.ownerFilter)
        main.show(filtered, places: Places(from: tree, to: filtered.tree))
        try await wait { lists.rows.count == 1 }
        #expect(main.urls(lists.rows).first?.lastPathComponent == "Part zero")
        main.show(report)
        lists.field.stringValue = ""
        lists.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(lists.rows.isEmpty)
        main.clearScan(nil)
        await Task.yield()
        #expect(lists.rows.isEmpty && main.map.map == nil)
    }
}

@MainActor @Test func trashRowStandsOut() throws {
    let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in [".Trash", "plain"] { try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
    try Data([1]).write(to: root.appending(path: "plain/.trash"))
    let tree = Scanner(workers: 1).scan(root.path, home: "/nonexistent"), report = Report(tree, metric: .allocated, palette: [1])
    func find(_ path: String) -> NodeID { tree.nodes.first { tree.path($0) == root.path + path }! }
    let table = NSTableView()
    func name(_ node: NodeID) -> String { (table.fileCell(.name, node, report) as! TextCell).textField!.stringValue }
    // Only a folder by that name is a Trash.
    #expect(name(find("/.Trash")) == ".Trash — Trash" && name(find("/plain")) == "plain" && name(find("/plain/.trash")) == ".trash")
    #expect(Icons.icon(find("/.Trash"), in: tree) !== Icons.icon(find("/plain"), in: tree))
    #expect(Icons.icon(find("/.Trash"), in: tree).accessibilityDescription == "Trash")
}

@MainActor @Test func rowsWithoutASizeSayWhy() throws {
    // Folders in the states the scanner leaves them in: never listed, with or without a note, and listed in part.
    let tree = Tree()
    tree.rootPath = "/Example"
    tree.volumes = [1]
    func add(_ name: String, _ flags: NodeFlags = [], file: Bool = false, in folder: NodeID = 0) -> NodeID {
        Array(name.utf8).withUnsafeBytes {
            tree.append(name: $0, parent: name.isEmpty ? Tree.none : folder, flags: NodeFlags(kind: file ? .file : .directory, volume: 0).union(flags),
                        fileID: UInt64(tree.entryCount + 2), allocated: file ? 4096 : 0, logical: file ? 100 : 0, modified: 0, account: getuid())!
        }
    }
    _ = add("")
    let noted: [(String, Stage, Code, Int32?, Gap)] = [
        ("cloud", .open, .cloudExcluded, nil, .cloud), ("online", .lookup, .datalessDir, nil, .onlineOnly), ("mounted", .lookup, .volumeExcluded, nil, .volume),
        ("guarded", .open, .denied, EPERM, .blocked), ("closed", .open, .denied, EACCES, .locked), ("linked", .lookup, .selectedLink, nil, .link),
        ("doubtful", .lookup, .unsafeScope, nil, .unverified), ("broken", .list, .io, EIO, .unreadable),
    ]
    for (name, stage, code, number, _) in noted {
        let node = add(name, [.cloudExcluded, .datalessDir, .volumeExcluded].contains(code) ? .excluded : .unlisted)
        tree.record(Event(node: node, stage: stage, code: code, errno: number))
    }
    // An item inside could not be read, then the folder's own listing failed. The folder's failure is the reason.
    let mixed = add("mixed", .unlisted)
    tree.record(Event(node: mixed, stage: .entry, code: .denied, errno: EACCES))
    tree.record(Event(node: mixed, stage: .list, code: .io, errno: EIO))
    // Still waiting when the scan was stopped, which is noted on the scanned folder only.
    let waiting = add("waiting", [.unlisted, .unfinished]), cut = add("cut", [.partial, .unfinished, .upward])
    _ = add("measured.bin", file: true, in: cut)
    tree.record(Event(node: 0, stage: .control, code: .cancelled))
    // No note at all, and a folder where only one named item failed.
    let silent = add("silent", .unlisted), partly = add("partly", [.partial, .upward])
    tree.record(Event(node: partly, name: Array("item".utf8), stage: .entry, code: .denied, errno: EACCES))
    let plain = add("plain"), whole = add("whole.bin", file: true), odd = add("odd.bin", [.noAllocation, .partial], file: true)
    tree.settle()
    tree.state = .cancelled
    let report = Report(tree, metric: .allocated, palette: [1]), table = NSTableView()
    func cell(_ node: NodeID, _ column: TreePane.Column = .name) -> String { (table.fileCell(column, node, report) as! TextCell).textField!.stringValue }
    func named(_ name: String) -> NodeID { tree.children(of: 0).first { tree.displayName($0) == name }! }
    for (name, _, _, _, gap) in noted {
        #expect(report.gap(named(name)) == gap && cell(named(name)) == name + " — " + gap.words, "\(name)")
        #expect(cell(named(name), .physical) == "" && cell(named(name), .logical) == "", "\(name)")
        #expect(gap.icon != nil && gap.icon !== Icons.icon(plain, in: tree))
    }
    #expect(report.gap(mixed) == .unreadable && report.gap(waiting) == .stopped && report.gap(cut) == .stopped)
    // Stopped in the middle, it keeps what it had counted.
    #expect(tree.status(cut) == "partial" && cell(cut, .physical) == "≥ " + Format.size(4096) && cell(cut) == "cut — " + Gap.stopped.words)
    #expect(report.gap(silent) == .unchecked && report.gap(partly) == .partly && report.gap(plain) == nil && report.gap(whole) == nil)
    // What is known stays on screen, and only what is missing is blank.
    #expect(cell(partly) == "partly — only partly read" && cell(partly, .physical).hasPrefix("≥"))
    #expect(report.gap(odd) == .incomplete && cell(odd, .physical) == "" && cell(odd, .logical) == Format.size(100))
    #expect(cell(plain) == "plain" && !cell(whole, .physical).isEmpty)
    #expect(!(0..<tree.entryCount + 1).contains { cell(NodeID($0), .physical) == "unknown" || cell(NodeID($0), .logical) == "unknown" })
    let folders = report.blockedFolders
    #expect(folders.incomplete)
    #expect(folders.rows.map(\.path) == ["/Example/closed", "/Example/guarded"])
    #expect(folders.rows.map(\.reason) == [.locked, .blocked])
    // What another file system is decides its words, and none claims more than is known.
    #expect(Gap.place(type: "devfs", isLocal: true) == .virtual && Gap.place(type: "apfs", isLocal: true) == .volume)
    #expect(Gap.place(type: "nullfs", isLocal: true) == .view && Gap.place(type: "smbfs", isLocal: false) == .network)
    let all: [Gap] = [.virtual, .volume, .view, .network, .cloud, .onlineOnly, .blocked, .locked, .link, .unverified, .unreadable, .stopped, .unchecked, .partly, .incomplete]
    #expect(Set(all.map(\.words)).count == all.count && !all.contains { $0.words.contains("not scanned") || $0.words.contains("not measured") })
}
