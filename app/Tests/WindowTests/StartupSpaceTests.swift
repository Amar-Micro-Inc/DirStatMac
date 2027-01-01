// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Treemap
import Interface
import Testing
@testable import DirStatMac
@testable import ScanCore

func usage(_ measured: UInt64?, system: UInt64? = 12_000_000_000, root: String = "disk3s1s1", free: UInt64? = 29_000_000_000, recovery: UInt64? = 1_000_000_000, snapshots: Snapshots? = nil) -> StartupSpace {
    func volume(_ id: String, _ role: String, _ size: UInt64?) -> [String: Any] {
        var values: [String: Any] = ["DeviceIdentifier": id, "Roles": [role], "Name": "Example HD"]
        values["CapacityInUse"] = size
        return values
    }
    let volumes = [volume("disk3s11", "System", 42), volume("disk3s1", "System", system),
                   volume("disk3s5", "Data", 108_000_000_000), volume("disk3s2", "Preboot", 8_000_000_000),
                   volume("disk3s3", "Recovery", recovery), volume("disk3s6", "VM", 2_000_000_000)]
    var container: [String: Any] = ["Volumes": volumes, "CapacityCeiling": 160_000_000_042]
    container["CapacityFree"] = free
    let containers = [["Volumes": [volume("disk2s1", "Recovery", 99)]], container]
    let plist = try! PropertyListSerialization.data(fromPropertyList: ["Containers": containers], format: .binary, options: 0)
    return StartupSpace(measured: measured, plist: plist, root: root, writable: "disk3s5", snapshots: snapshots)
}

@MainActor @Test func volumeFigures() {
    let space = usage(99_000_000_000)
    #expect(space.difference == 21_000_000_000)
    #expect(space.equation.hasSuffix("\(12_000_000_000.formatted()) + \(108_000_000_000.formatted()) − \(99_000_000_000.formatted()) = \(21_000_000_000.formatted()) bytes"))
    #expect(space.title == "About 21 GB unaccounted for")
    #expect(usage(120_000_000_000, root: "disk3s1").difference == 0)
    let negative = usage(121_000_000_000)
    #expect(space.snapshotSpace == .unavailable)
    #expect(negative.difference == -1_000_000_000 && negative.title.contains("exceeds"))
    for unavailable in [usage(nil), usage(1, system: nil), usage(1, system: .max), usage(1, root: "disk9s1"),
                        StartupSpace(measured: 10, plist: Data(), root: "", writable: "")] {
        #expect(unavailable.difference == nil && unavailable.title.contains("unknown"))
    }
}

/// Three snapshots. 1 and 2 share 5 GB that neither holds alone.
let sharing: Snapshots.Size = { first, last in
    [1: [1: 1, 2: 8, 3: 12], 2: [2: 2, 3: 6], 3: [3: 4]][first]?[last].map { $0 * 1_000_000_000 }
}
func snapshots(_ size: @escaping Snapshots.Size = sharing) -> Snapshots? {
    let items: [[String: Any]] = [["SnapshotName": "other", "SnapshotXID": 3],
                                  ["SnapshotName": "com.apple.TimeMachine.2026-01-02-030405.local", "SnapshotXID": 1],
                                  ["SnapshotName": "com.apple.TimeMachine.example.local", "SnapshotXID": 2]]
    return Snapshots(plist: try! PropertyListSerialization.data(fromPropertyList: ["Snapshots": items], format: .binary, options: 0), size: size)
}

@Test func snapshotGroups() throws {
    let found = try #require(snapshots())
    #expect(found.items.map(\.id) == [1, 2, 3] && found.held == 12_000_000_000)
    #expect(found.items.map(\.isBackup) == [true, true, false])
    #expect(found.items[0].label.contains("2026") && found.items[1].label.contains("example") && found.items[2].label == "other")
    let unknown = snapshots { _, _ in nil }
    #expect(unknown?.items.count == 3 && unknown?.held == nil)
    #expect(Snapshots(plist: nil, size: sharing) == nil && Snapshots(plist: Data(), size: sharing) == nil)
    // A listing that names a snapshot twice is not trusted, and an empty one holds nothing.
    let twice = [["SnapshotName": "a", "SnapshotXID": 1], ["SnapshotName": "b", "SnapshotXID": 1]] as [[String: Any]]
    #expect(Snapshots(plist: try PropertyListSerialization.data(fromPropertyList: ["Snapshots": twice], format: .binary, options: 0), size: sharing) == nil)
    let empty = Snapshots(plist: try PropertyListSerialization.data(fromPropertyList: ["Snapshots": [[String: Any]]()], format: .binary, options: 0), size: { _, _ in nil })
    #expect(empty?.held == 0)
    // Names only by macOS's own mark beside the exact name, and nothing else. A size of zero says nothing.
    let listing = Data("Snapshots for disk /:\ncom.apple.TimeMachine.example.local (dataless)\nother\nunlisted (dataless)\nother (dataless) \n".utf8)
    #expect(Snapshots.namesOnly(listing, among: found.items) == ["com.apple.TimeMachine.example.local"])
    #expect(Snapshots.namesOnly(nil, among: found.items).isEmpty && found.namesOnly.isEmpty)
}

/// The bar shows a share only against a checked figure. A snapshot answer that cannot be right is no figure.
@MainActor @Test func progressNeedsCheckedFigures() {
    for (space, percent) in [(usage(nil, snapshots: snapshots { _, _ in UInt64.max }), nil), (usage(nil), nil), (usage(nil, system: nil, snapshots: snapshots()), nil),
                             (usage(nil, snapshots: snapshots()), 50)] as [(StartupSpace, Int?)] {
        let scan = ScanProgress("/", refreshing: false)
        scan.space = space
        scan.start(at: 0)
        scan.record(.init(entries: 10, provisionalBytes: 54_000_000_000))
        scan.sample(at: 1, paused: false)
        #expect(scan.percent == percent)
    }
}

/// The reading a scan ends with runs no tool, so a tool that hangs cannot hold the results back.
@Test func quickReadingAsksNothing() {
    let start = ContinuousClock.now
    _ = StartupSpace.read(measured: 1, fresh: false)
    #expect(ContinuousClock.now - start < .milliseconds(500))
}

/// The other volumes come from one checked breakdown, for the list, the map and the Disk page alike.
@MainActor @Test func volumeShares() throws {
    let fits = try #require(usage(1, free: 28_000_000_000).volumes)
    #expect(fits.fits && fits.total == 12_000_000_042 && fits.rest == 1_000_000_000 && fits.rows.map(\.bytes) == [42, 8_000_000_000, 1_000_000_000, 2_000_000_000])
    #expect(fits.restName == "Not Listed by macOS")
    // 10 GB left for volumes that report 11: none is drawn by itself, and the group is a tile of its own.
    let tight = usage(1, free: 30_000_000_000), shares = try #require(tight.volumes)
    #expect(!shares.fits && shares.rest == 0 && shares.rows.count == 4)
    let disk = try #require(tight.disk(for: example().tree)), group = try #require(disk.row(.volumes))
    #expect(disk.children(group).isEmpty && disk.layout.rows[Int(group - disk.first)].color != nil)
    #expect(try #require(usage(1).disk(for: example().tree)).layout.rows.first { $0.bytes == 11_000_000_042 }?.color == nil)
    // A volume without a figure keeps its name. Its share is in the rest, which then says so.
    let silent = try #require(usage(1, recovery: nil).volumes)
    #expect(silent.fits && silent.rows.map(\.bytes) == [42, 8_000_000_000, nil, 2_000_000_000] && silent.rest == 1_000_000_000 && silent.restName == "Not Reported by macOS")
    let rows = try #require(usage(1, recovery: nil).disk(for: example().tree))
    #expect(rows.children(try #require(rows.row(.volumes))).count == 4 && rows.row(.volume("disk3s3")) == nil)
    #expect(usage(1, system: nil).volumes == nil)
}

/// APFS itself, read only. Takes a few seconds, so only with REAL_DISK=yes.
@Test(.enabled(if: ProcessInfo.processInfo.environment["REAL_DISK"] == "yes")) func realSnapshots() throws {
    let found = try #require(Snapshots.read()), held = try #require(found.held)
    print("SNAPSHOTS \(found.items.count) hold \(held)")
    guard let last = found.items.last else { return }
    // A question about one snapshot is part of the question about all of them.
    #expect(try #require(Snapshots.size(first: last.id, last: last.id)) <= held)
    // The quick answer reuses that reading while the list is the same.
    let start = ContinuousClock.now
    #expect(Snapshots.known() == found && ContinuousClock.now - start < .seconds(1))
    print("NAMES ONLY \(found.namesOnly.count)")
    #expect(found.namesOnly.isSubset(of: Set(found.items.map(\.SnapshotName))))
}

@MainActor @Test func snapshotSpace() throws {
    let space = usage(99_000_000_000, snapshots: snapshots())
    #expect(space.snapshotSpace == .known(12_000_000_000) && space.files == 108_000_000_000 && space.difference == 9_000_000_000)
    #expect(space.equation.contains("− snapshots −") && space.equation.contains(12_000_000_000.formatted()))
    // No answer, and more than the Data volume itself uses: both stay part of the difference, and every figure agrees on that.
    for (bytes, state) in [(nil, .unavailable), (108_000_000_001, .invalid), (.max, .invalid)] as [(UInt64?, StartupSpace.Held)] {
        let odd = usage(99_000_000_000, snapshots: snapshots { _, _ in bytes })
        #expect(odd.snapshotSpace == state && odd.held == 0 && odd.files == 120_000_000_000 && odd.difference == 21_000_000_000)
        #expect(!odd.equation.contains("snapshots"))
    }
    // All of Data in snapshots is possible, and zero is a figure, not a failure.
    #expect(usage(1, snapshots: snapshots { _, _ in 108_000_000_000 }).files == 12_000_000_000)
    #expect(usage(1, snapshots: snapshots { _, _ in 0 }).snapshotSpace == .known(0))
    // The same list with another size is another reading.
    #expect(usage(1, snapshots: snapshots()) != usage(1, snapshots: snapshots { _, _ in 5 }))
    #expect(usage(1, snapshots: snapshots()) == usage(1, snapshots: snapshots()))
}

@MainActor private func details(_ report: Report, stopped: Bool = false) -> DiskDetails {
    DiskDetails(space: report.space!, folders: report.blockedFolders, administrator: report.administrator, denied: report.deniedAccess,
                stopped: stopped, scanned: nil, read: nil)
}

/// The parts on the Disk page add up to the disk, each byte once, whatever the scan found.
@MainActor @Test func ledger() throws {
    for report in [example(), example(admin: true), example(amount: 54_000_000_000), example(amount: 80_000_000_001),
                   example(snapshots: snapshots()), example(amount: 45_000_000_000, snapshots: snapshots()), example(amount: 42_000_000_000, snapshots: snapshots())] {
        let page = details(report), lines = try #require(page.lines), space = page.space
        #expect(lines.map(\.bytes).reduce(0, +) == 160_000_000_042)
        #expect(Set(lines.map(\.id)).count == lines.count && lines.first?.id == .files && lines.last?.id == .free)
        let difference = try #require(space.difference)
        #expect(lines.contains { $0.id == .unaccounted } == (difference > 0))
        #expect(lines.contains { $0.id == .snapshots } == (space.held > 0))
        // When the scan found more than macOS reports, the line shows macOS's figure and says so.
        #expect(lines[0].bytes == (difference < 0 ? space.files : space.measured))
        #expect(lines[0].source.contains("The scan measured") == (difference < 0))
        // The picture of the subtraction shows every amount as it is, on a scale that holds them all.
        let steps = try #require(page.steps), used = try #require(space.used), measured = try #require(space.measured)
        #expect(steps.rows.map(\.length) == [used, measured, space.snapshotsKnown ? space.held : nil, difference.magnitude])
        #expect(steps.rows.allSatisfy { $0.start + ($0.length ?? 0) <= steps.total } && steps.total == max(used, measured + space.held))
        #expect(steps.rows[3].name == (difference < 0 ? "Scan exceeds use by" : "Left over"))
        #expect(steps.rows[3].start + difference.magnitude == (difference < 0 ? measured + space.held : used))
    }
    // 120 in use, 12 in snapshots, 130 scanned: 108 is left for files, the scan shows as 130, and the difference is 22 too many.
    let over = details(example(amount: 64_000_000_000, snapshots: snapshots()))
    #expect(over.space.difference == -22_000_000_000 && over.lines?[0].bytes == 108_000_000_000)
    #expect(over.lines?[0].source == "Left for files by macOS’s figures. The scan measured \(Format.size(130_000_000_000)).")
    #expect(over.steps?.rows.map(\.length) == [120_000_000_000, 130_000_000_000, 12_000_000_000, 22_000_000_000] && over.steps?.total == 142_000_000_000)
    #expect(over.insight.contains("\(Format.size(22_000_000_000)) more than macOS’s figures leave"))
    // A sum that balances says nothing about what was not read, and no missing part is put where there is no room for it.
    let even = details(example(amount: 54_000_000_000), stopped: true)
    #expect(even.insight == "The measured totals balance. The scan was stopped early. What snapshots hold is not known.")
    #expect(even.notes.map(\.detail) == ["Files it did not reach are not counted.", "macOS did not say how much space snapshots hold. Whatever they hold could not be taken into account."])
    #expect(details(example()).notes.last?.detail.hasSuffix("is part of Unaccounted Space.") == true)
    #expect(details(example(snapshots: snapshots { _, _ in nil })).steps?.rows[2].length == nil)
    #expect(details(example()).notes.map(\.title) == ["To measure more", "Snapshot space not reported"])
    #expect(details(example(admin: true, snapshots: snapshots()), stopped: true).notes.map(\.title) == ["The scan was stopped early", "Cloud folders skipped"])
    #expect(details(Report(example().tree, metric: .allocated, palette: Treemap.palette) { usage($0, system: nil) }).lines == nil)
}

private func example(_ path: String = "/", amount: UInt64 = 33_000_000_000, state: ScanState = .complete, admin: Bool = false, snapshots: Snapshots? = nil) -> Report {
    let tree = Tree()
    tree.rootPath = path
    tree.volumes = [1]
    tree.state = state
    let rows: [(String, NodeID, UInt64)] = [
        ("", Tree.none, 0), ("Applications", 0, 0), ("Users", 0, 0),
        ("Editor.app", 1, 42_000_000_000), ("Tools.pkg", 1, 24_000_000_000), ("Example.mov", 2, amount)
    ]
    for (i, row) in rows.enumerated() {
        _ = Array(row.0.utf8).withUnsafeBytes {
            tree.append(name: $0, parent: row.1, flags: NodeFlags(kind: i < 3 ? .directory : .file, volume: 0),
                        fileID: UInt64(i + 1), allocated: row.2, logical: row.2, modified: 0, account: i == 5 ? 501 : 0)
        }
    }
    tree.settle()
    return Report(tree, metric: .allocated, palette: Treemap.palette, administrator: admin) { usage($0, snapshots: snapshots) }
}

@MainActor @Test func wholeScanOnly() {
    #expect(example("/Applications").space == nil)
    #expect(example("/", state: .cancelled).space != nil)
    let full = example("/")
    let filtered = Report(full, onlyOwnedBy: 501, palette: [0]) { tree, id in
        let part = tree.owned(by: id)
        return (part.tree, part.original)
    }
    #expect(filtered.tree.allocation(0) == 33_000_000_000)
    #expect(filtered.space?.difference == 21_000_000_000)
}

/// Not performClick: it stops the run loop that drives async tests, and the process then exits early with status 0.
@MainActor private func press(_ button: NSButton) { button.sendAction(button.action, to: button.target) }

extension Window {
    /// The whole startup disk, only when asked: REAL_DISK=yes. Skips cloud folders like any scan.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REAL_DISK"] == "yes"))
    @MainActor func realDisk() async throws {
        let main = WindowController(), start = ContinuousClock.now
        main.window!.orderFrontRegardless()
        main.scan("/")
        while main.scanner != nil && ContinuousClock.now - start < .seconds(90) { try await Task.sleep(for: .milliseconds(20)) }
        let took = ContinuousClock.now - start
        let report = try #require(main.report), space = try #require(report.space)
        print("DISK \(took) \(report.tree.entryCount) \(report.tree.state) \(report.tree.eventCounts)\n\(space.title)\n\(space.equation)\n\(space.snapshotSpace)")
        #expect(space.difference != nil)
        while main.map.map == nil && ContinuousClock.now - start < .seconds(120) { try await Task.sleep(for: .milliseconds(20)) }
        print("MAP after \(ContinuousClock.now - start - took)")
        #expect(main.map.map != nil)
        // The scan showed its results with the sizes it had. A new reading follows by itself.
        // Only that reading gives the page a time, so a figure left from before the scan does not pass for it.
        while main.disk?.read == nil && ContinuousClock.now - start < .seconds(160) { try await Task.sleep(for: .milliseconds(50)) }
        print("AFTER \(main.report?.space?.equation ?? "")")
        #expect(main.disk?.read != nil && main.report?.space?.snapshots != nil && main.report?.space?.snapshotsKnown == true)
        press(main.spaceButton)
        #expect(main.isDiskShown)
        try await snapshot(main, "SNAPSHOT_DISK")
    }

    /// Text taller than the limit scrolls instead of being cut off.
    @Test @MainActor func longTextScrolls() async throws {
        let main = WindowController(), button = main.spaceButton
        defer { main.window!.orderOut(nil) }
        main.window!.orderFrontRegardless()
        main.show(example("/"))
        main.window!.layoutIfNeeded()
        main.advice.popover.behavior = .applicationDefined
        let facts = (0..<40).map { Fact(.note, "Fact \($0)", "Some detail") }
        main.advice.present("Heading", "Title", facts, beside: button.bounds, of: button)
        #expect(main.advice.popover.contentSize.height == 640)
        let view = main.advice.popover.contentViewController!.view
        func scroller(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroller).first }
        try await wait { scroller(view)?.documentView?.frame.height ?? 0 > 1000 }
        #expect(scroller(view)!.contentView.bounds.height <= 640)
    }

    /// The numbers of the files chosen in one scan mean other files in the next. They never come back as a selection there.
    @Test @MainActor func selectionStaysWithItsScan() async throws {
        let main = WindowController(), window = main.window!
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()
        main.show(example())
        main.files.reveal(1)
        #expect(main.files.selected == [1])
        // The scan goes, and another one comes whose row 1 is some other file.
        main.show(nil)
        let next = example(admin: true, snapshots: snapshots()), row = try #require(next.disk?.row(.snapshots))
        main.show(next)
        #expect(main.files.selected.isEmpty)
        main.files.reveal(row)
        #expect(main.files.activate(NSNumber(value: row)) && main.isDiskShown)
        main.showFiles()
        #expect(main.files.selected.isEmpty)
    }

    @Test @MainActor func spaceButton() async throws {
        let main = WindowController(), window = main.window!
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        let width = main.status.frame.width
        #expect(main.spaceButton.isHidden)
        main.show(example("/"))
        window.layoutIfNeeded()
        #expect(!main.spaceButton.isHidden && main.spaceButton.title == "Disk: About 21 GB unaccounted for")
        #expect(main.status.frame.width < width)
        #expect(main.spaceButton.frame.width == main.spaceButton.intrinsicContentSize.width)
        #expect(main.spaceButton.frame.maxX == window.contentView!.bounds.maxX - 8)
        main.readImages = {
            let rows: [(String, DiskImages.Kind, DiskImages.Location, UInt64?)] = [
                ("Small", .simulator, .startupDisk, 2), ("Backup", .backup, .network, nil), ("Elsewhere", .simulator, .otherDisk, 50), ("Large", .simulator, .startupDisk, 9)]
            return DiskImages(items: rows.map { DiskImages.Item(id: "/" + $0.0, name: $0.0, kind: $0.1, location: $0.2, allocated: $0.3, isDeletableInXcode: false) })
        }
        // The button opens the Disk page in place of the panes, and brings them back.
        main.files.reveal(1)
        press(main.spaceButton)
        #expect(main.isDiskShown && main.spaceButton.title == "Back to Files" && main.files.outline.isHiddenOrHasHiddenAncestor)
        #expect(main.page.rootView.details?.notes.first?.detail.contains("Scan as Administrator") == true)
        #expect(window.firstResponder === main.page)
        for action in [#selector(WindowController.moveToTrash), #selector(WindowController.revealInFinder), #selector(WindowController.zoomIn(_:)), #selector(WindowController.toggleMap)] {
            #expect(!main.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        // The disk images arrive by themselves, sorted by kind, and only space on this disk gets a bar.
        #expect(main.page.rootView.details?.images == nil)
        try await wait { main.page.rootView.details?.images != nil }
        let groups = try #require(main.page.rootView.details?.images??.groups)
        #expect(groups.map(\.kind) == [.simulator, .backup] && groups[0].items.map(\.name) == ["Large", "Small", "Elsewhere"])
        #expect(groups[0].items.map(\.shown) == [9, 2, nil] && groups[0].items[2].words == "on another disk, " + Format.size(50))
        #expect(groups[1].items[0].shown == nil && groups[1].items[0].words == "on a network, not measured")
        // No answer from macOS is not an empty list.
        main.readImages = { nil }
        main.showFiles()
        main.showDisk()
        try await wait { main.page.rootView.details?.images.map { $0 == nil } == true }
        press(main.spaceButton)
        #expect(!main.isDiskShown && main.page.rootView.details == nil && main.files.selected == [1] && !main.files.outline.isHiddenOrHasHiddenAncestor)
        // A list from the View menu also leads back.
        main.toggleDisk(nil)
        main.largestFiles(nil)
        #expect(!main.isDiskShown && main.lists.mode == .largest)
        main.allFiles(nil)
        // Nothing to show it for: the page goes with the scan.
        main.showDisk(.snapshots)
        #expect(main.isDiskShown && main.page.rootView.section == .snapshots)
        main.show(example("/Applications"))
        window.layoutIfNeeded()
        #expect(main.spaceButton.isHidden)
        #expect(!main.isDiskShown)
        #expect(main.status.frame.width == width)
    }
}

@MainActor @Test func diskAccounting() throws {
    for report in [example(), example(state: .cancelled), example(admin: true), example(amount: 54_000_000_000), example(amount: 80_000_000_001),
                   example(snapshots: snapshots()), example(amount: 45_000_000_000, snapshots: snapshots())] {
        let disk = try #require(report.disk), files = try #require(report.space?.files)
        let rows = Array(report.tree.children(of: 0)) + disk.children(0)
        #expect(report.size(0) == 160_000_000_042)
        #expect(rows.compactMap(report.size).reduce(0, +) == disk.capacity)
        #expect(abs(rows.map { report.share($0, of: 0) }.reduce(0, +) - 1) < 1e-12)
        let measured = report.tree.allocation(0)!
        #expect(report.types.groups.map(\.bytes).reduce(0, +) == measured)
        #expect(report.owners.map(\.bytes).reduce(0, +) == measured)
        #expect(report.totals.files[0] == 3)
        #expect(rows.map(report.name).contains("Unaccounted Space") == (measured < files))
        #expect(disk.row(.snapshots).flatMap(report.size) == (files < 120_000_000_000 ? 12_000_000_000 : nil))
        #expect(abs(report.share(3, of: 1) - 42.0 / 66.0) < 1e-12)
        #expect(disk.layout.estimates.isEmpty == (measured <= files))
        let group = try #require(rows.first { report.name($0) == "Other Volumes" })
        #expect(disk.children(group).compactMap(report.size).reduce(0, +) == report.size(group))
    }
}

extension Window {
    @Test func emptyStoppedDisk() throws {
        let tree = Tree()
        tree.volumes = [1]
        tree.state = .cancelled
        tree.rootPath = "/"
        var flags = NodeFlags(kind: .directory, volume: 0)
        flags.insert(.unfinished)
        _ = tree.append(name: UnsafeRawBufferPointer(start: nil, count: 0), parent: Tree.none, flags: flags,
                        fileID: 1, allocated: 0, logical: 0, modified: 0, account: 0)
        tree.settle()
        let report = Report(tree, metric: .allocated, palette: Treemap.palette) { usage($0, free: 28_000_000_000) }
        let disk = try #require(report.disk)
        let missing = try #require(disk.row(.unaccounted))
        #expect(report.size(missing) == 120_000_000_000)
        #expect(disk.children(0).compactMap(report.size).reduce(0, +) == disk.capacity)
        let group = try #require(disk.children(0).first { report.name($0) == "Other Volumes" })
        #expect(disk.children(group).map(report.name).last == "Not Listed by macOS" && disk.part(disk.children(group).last!) == .unlisted)
        #expect(disk.children(group).compactMap(report.size).reduce(0, +) == report.size(group))
        let map = Treemap(tree: tree, root: 0, metric: .allocated, width: 320, height: 200, colors: [], disk: disk.layout)
        #expect(map.item(atX: 160, y: 100) == missing)
        for free: UInt64? in [nil, .max] {
            let invalid = Report(tree, metric: .allocated, palette: Treemap.palette) { usage($0, free: free) }
            #expect(invalid.unknownDisk)
        }
        // Volumes that claim more than is left for them are not listed. The rest of the disk still shows and still adds up.
        let tight = try #require(Report(tree, metric: .allocated, palette: Treemap.palette) { usage($0, free: 30_000_000_000) }.disk)
        #expect(tight.children(try #require(tight.row(.volumes))).isEmpty && tight.layout.rows.filter { $0.parent == 0 }.map(\.bytes).reduce(0, +) == tight.capacity)
    }

    @Test func wholeDiskWindow() async throws {
        let saved = Preferences.shared.showsOwners
        Preferences.shared.showsOwners = false
        defer { Preferences.shared.showsOwners = saved }
        let main = WindowController(), window = main.window!, outline = main.files.outline
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()
        let report = example(), tree = report.tree, disk = try #require(report.disk)
        main.show(report)
        window.layoutIfNeeded()
        try await wait { main.map.map != nil }
        let map = try #require(main.map.map)
        let rows = (0..<outline.numberOfRows).map { (outline.item(atRow: $0) as! NSNumber).uint32Value }
        #expect(rows.map(report.name) == ["Example HD", "Applications", "Users", "Free Space", "Unaccounted Space", "Other Volumes"])
        #expect(main.status.stringValue.contains("21 GB unaccounted for"))
        // Free space changes without a scan. Coming back to the window reads macOS's figures again and nothing else.
        defer { main.full = nil }
        main.full = report
        main.connection.readSpace = { measured, _ in usage(measured, free: 28_000_000_000) }
        main.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        try await wait { main.report?.disk?.free == 28_000_000_000 }
        #expect(main.report?.tree === tree && main.full?.disk?.free == 28_000_000_000 && main.report?.space?.measured == report.space?.measured)
        main.connection.readSpace = { measured, _ in usage(measured) }
        main.refreshSpace()
        try await wait { main.report?.disk?.free == disk.free }
        let free = rows[3], missing = rows[4], group = rows[5]
        for node in rows.dropFirst() {
            let rect = try #require(map.rectangle(of: node, in: tree))
            let area = rect.width * rect.height / CGFloat(map.width * map.height)
            #expect(abs(area - report.share(node, of: 0)) < 0.005)
            let hit = try #require(map.item(atX: Int(rect.midX), y: Int(rect.midY)))
            #expect(hit == node || report.parent(hit) == node)
        }
        // These areas are shaded like files, lighter toward the upper left, and framed.
        try await wait { main.map.frames.path != nil }
        let picture = NSBitmapImageRep(cgImage: try #require(map.image))
        for node in [rows[3], rows[4]] {
            let rect = try #require(map.rectangle(of: node, in: tree))
            func light(_ part: CGFloat) -> CGFloat {
                picture.colorAt(x: Int(rect.minX + rect.width * part), y: Int(rect.minY + rect.height * part))?.brightnessComponent ?? 0
            }
            #expect(light(0.25) > light(0.75) && light(0.5) > light(0.9))
            let x = (rect.minX * main.map.bounds.width / CGFloat(map.width)) + 1
            let y = rect.midY * main.map.bounds.height / CGFloat(map.height)
            let frame = try #require(main.map.frames.path).copy(strokingWithWidth: 2, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
            #expect(frame.contains(CGPoint(x: x, y: y)))
        }
        for column in [TreePane.Column.files, .logical, .changed, .owner, .folders, .items] {
            let cell = main.files.outlineView(outline, viewFor: outline.tableColumn(withIdentifier: column.id), item: NSNumber(value: free)) as? TextCell
            #expect(cell?.textField?.stringValue == "")
        }
        outline.expandItem(NSNumber(value: group))
        #expect(outline.numberOfRows == rows.count + disk.children(group).count)
        try await snapshot(main, "SNAPSHOT_WHOLE")
        outline.selectRowIndexes([3], byExtendingSelection: false)
        let rect = try #require(map.rectangle(of: free, in: tree))
        try await wait {
            guard let path = main.map.chosen.path else { return false }
            return abs(path.boundingBox.width * CGFloat(map.width) / main.map.bounds.width - rect.width) < 1
        }
        // A click on a part of the disk opens its details and leaves the selection alone.
        let tile = try #require(map.rectangle(of: missing, in: tree))
        let point = main.map.convert(NSPoint(x: tile.midX * main.map.bounds.width / CGFloat(map.width),
                                             y: tile.midY * main.map.bounds.height / CGFloat(map.height)), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        main.map.mouseDown(with: click)
        #expect(main.isDiskShown && main.page.rootView.section == .unaccounted && main.files.selected == [free])
        main.showFiles()
        #expect(main.files.selected == [free] && !main.advice.popover.isShown)
        main.map.onHover?(missing)
        #expect(main.status.stringValue.hasSuffix("Click for details."))
        // In the list, arrowing onto such a row only selects it. Return or a click opens the page, and the files chosen before stay chosen.
        main.files.reveal(1)
        main.files.reveal(missing)
        #expect(!main.isDiskShown && main.files.selected == [missing] && main.status.stringValue.hasSuffix("Press Return for details."))
        #expect(main.files.activate(NSNumber(value: missing)))
        #expect(main.isDiskShown && main.files.selected == [1])
        main.showFiles()
        #expect(!main.files.activate(NSNumber(value: 1)) && !main.isDiskShown)
        // A single volume's row opens the page with that volume marked.
        #expect(main.files.activate(NSNumber(value: disk.children(group)[0])))
        #expect(main.isDiskShown && main.page.rootView.section == .volumes && main.page.rootView.marked == .volume("disk3s11"))
        main.showFiles()
        // No selection is a choice too: nothing comes back afterwards.
        main.files.outline.deselectAll(nil)
        #expect(main.files.activate(NSNumber(value: missing)) && main.files.selected.isEmpty)
        main.showFiles()
        // New figures can take a row away. A selected part is found again by what it is, never by its place.
        main.files.reveal(free)
        main.connection.readSpace = { _, _ in usage(120_000_000_000) }
        main.refreshSpace()
        try await wait { main.report?.disk?.row(.unaccounted) == nil }
        #expect(main.files.selected == [try #require(main.report?.disk?.row(.free))] && main.files.selected != [free])
        main.connection.readSpace = { _, _ in usage(99_000_000_000) }
        main.refreshSpace()
        try await wait { main.report?.disk?.row(.unaccounted) == missing }
        #expect(main.files.selected == [free])
        for selection in [[free], [group], [disk.children(group)[0]], [1, missing]] {
            for (index, id) in selection.enumerated() { main.files.reveal(id, extending: index > 0) }
            for action in [#selector(WindowController.showAdvice), #selector(WindowController.revealInFinder),
                           #selector(WindowController.copyPath), #selector(WindowController.refreshFolder),
                           #selector(WindowController.zoomIn), #selector(WindowController.zoomToItem)] {
                #expect(!main.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
            }
            main.showAdvice(nil)
            #expect(main.advice.facts.isEmpty)
        }
        main.files.reveal(1)
        main.zoomToItem(nil)
        try await wait { main.map.map?.root == 1 }
        #expect(main.map.map?.rectangle(of: free, in: tree) == nil)
        main.files.reveal(free)
        // Use the refresh merge with a replacement folder built entirely in memory.
        let updated = Tree(), replacement = example(amount: 13_000_000_000).tree
        updated.rootPath = "/"
        updated.state = .complete
        var affected = Set<Identity>()
        let parent = try Refresh(old: tree, folder: 2).retain(in: updated, limit: 100, affected: &affected, live: { true })
        var types = [UInt32](repeating: Tree.none, count: replacement.types.count)
        let folder = try #require(replacement.copyNode(2, parent: parent, into: updated, types: &types))
        _ = replacement.copyNode(5, parent: folder, into: updated, types: &types)
        updated.settle()
        let refreshed = Report(updated, metric: .allocated, palette: Treemap.palette) { usage($0) }
        main.show(refreshed, places: Places(from: tree, to: refreshed.tree))
        #expect(main.files.selected.isEmpty)
        #expect(main.spaceButton.title == "Disk: About 41 GB unaccounted for")
        #expect(refreshed.size(refreshed.disk!.first) == 41_000_000_000)
        for column in TreePane.Column.allCases {
            outline.sortDescriptors = [NSSortDescriptor(key: column.rawValue, ascending: true)]
            #expect(outline.numberOfRows >= 6)
        }
    }

    /// The Snapshots row leads to their list, and a scan that found too much says by how much.
    @Test func snapshotRow() async throws {
        let main = WindowController(), report = example(snapshots: snapshots())
        defer { main.window!.orderOut(nil) }
        main.window!.orderFrontRegardless()
        main.show(report)
        main.window!.layoutIfNeeded()
        #expect(main.status.stringValue.contains(Format.size(12_000_000_000) + " in snapshots"))
        let row = try #require(report.disk?.row(.snapshots))
        #expect(main.files.activate(NSNumber(value: row)))
        #expect(main.isDiskShown && main.page.rootView.section == .snapshots)
        try await snapshot(main, "SNAPSHOT_DISK_PAGE")
        main.showFiles()
        main.show(example(amount: 80_000_000_001))
        #expect(main.status.stringValue.contains("scan exceeds use by") && main.spaceButton.title.contains("Scan exceeds use"))
    }

    @Test func diskModes() throws {
        let main = WindowController()
        var report = example(state: .cancelled)
        main.show(report)
        #expect(main.status.stringValue.contains("Stopped early"))
        let filtered = Report(report, onlyOwnedBy: 0, palette: Treemap.palette) { tree, id in
            let part = tree.owned(by: id)
            return (part.tree, part.original)
        }
        main.show(filtered)
        #expect(filtered.size(0) == 66_000_000_000)
        #expect(filtered.name(0) == "Owned by System" && filtered.disk == nil)
        #expect(main.spaceButton.isHidden)
        report.metric = .logical
        main.show(report)
        #expect(report.name(0) == "Measured files" && report.disk == nil)
        #expect(main.files.outline.numberOfRows == 3)
        let unknown = Report(report.tree, metric: .allocated, palette: Treemap.palette) { usage($0, system: nil) }
        main.show(unknown)
        #expect(main.status.stringValue.contains("Unaccounted Space: unknown size"))
        let outline = main.files.outline
        let cell = main.files.outlineView(outline, viewFor: outline.tableColumn(withIdentifier: TreePane.Column.percentage.id), item: NSNumber(value: 0)) as? TextCell
        #expect(cell?.textField?.stringValue == "")
    }
}
