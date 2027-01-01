// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ScanCore
import Synchronization
import Testing
@testable import DirStatMac

@MainActor @Test func pacManRunsAndDozes() {
    let area = NSRect(x: 0, y: 0, width: 135, height: 20)
    let image = NSImage(size: area.size, flipped: false) { _ in
        var pac = PacMan()
        pac.wake(at: 10)
        pac.draw(in: area, at: 10, frozen: false)
        #expect(pac.isMoving)
        pac.draw(in: area, at: 10.7, frozen: false)
        #expect(pac.isMoving)
        // A pause does not count as idle.
        pac.draw(in: area, at: 20, frozen: true)
        #expect(pac.isMoving)
        pac.draw(in: area, at: 21, frozen: false)
        #expect(!pac.isMoving)
        pac.wake(at: 30)
        pac.draw(in: area, at: 30, frozen: false)
        return pac.isMoving
    }
    #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
}

extension Window {
    /// Held in the middle of a scan: the top folder was listed, and nothing in it was read yet.
    @Test func foldersShowWhileScanning() async throws {
        try await withFixture { path in
            let gate = DispatchSemaphore(value: 0), isHeld = Atomic(true)
            defer { gate.signal() }
            let folders = LiveFolders()
            Thread.detachNewThread {
                _ = Scanner(workers: 1).scan(path, home: "/nobody") {
                    if let change = $0.folders { folders.apply(change) }
                    // Folders are reported ten times a second, so the next report has them all.
                    if $0.entries == 0 { Thread.sleep(forTimeInterval: 0.15) }
                    if $0.entries > 0, isHeld.exchange(false, ordering: .relaxed) { _ = gate.wait(timeout: .now() + 20) }
                }
            }
            try await wait { !folders.isEmpty && folders.hasChildren(0) }
            let pane = TreePane(), outline = pane.outline
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = pane.scroll
            defer { window.close() }
            @MainActor func cell(_ column: TreePane.Column, _ row: Int) -> NSView? {
                pane.outlineView(outline, viewFor: outline.tableColumn(withIdentifier: column.id), item: outline.item(atRow: row)!)
            }
            @MainActor func isEaten(_ row: Int) -> Bool { cell(.proportion, row) is PacCell }
            @MainActor func names() -> [String] { (1..<outline.numberOfRows).map { (cell(.name, $0) as! TextCell).textField!.stringValue } }
            outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
            let scan = ScanProgress(path, refreshing: false, folders: folders)
            pane.scanning(scan, paused: false)
            #expect((cell(.name, 0) as? TextCell)?.textField?.stringValue == path + " — Scanning…")
            #expect(names() == ["big", "empty"] && isEaten(0) && isEaten(1) && isEaten(2))
            #expect((cell(.files, 0) as? TextCell)?.textField?.stringValue == "2")
            // Closing the top stays closed when more arrives.
            outline.collapseItem(outline.item(atRow: 0))
            gate.signal()
            try await wait { folders.total(0).jobs == 0 }
            pane.updateLive()
            #expect(outline.numberOfRows == 1)
            outline.expandItem(outline.item(atRow: 0))
            #expect(names() == ["big", "empty"] && cell(.proportion, 1) is BarCell && cell(.logical, 1) == nil)
            #expect((cell(.files, 1) as? TextCell)?.textField?.stringValue == "3")
            outline.sortDescriptors = [NSSortDescriptor(key: "physical", ascending: true)]
            #expect(names() == ["empty", "big"])
            // What was opened during the scan is open in the results.
            outline.expandItem(outline.item(atRow: 2))
            #expect(names() == ["empty", "big", "deep"])
            pane.show(nil)
            let tree = Scanner(workers: 1).scan(path, home: "/nobody")
            pane.show(Report(tree, metric: .allocated, palette: [0]))
            let big = try #require(tree.nodes.first { tree.displayName($0) == "big" })
            #expect(outline.isItemExpanded(NSNumber(value: big)))
        }
    }

    /// For looking at a real scan under way: SNAPSHOT_LIVE=file.png.
    @Test func liveScanPicture() async throws {
        guard ProcessInfo.processInfo.environment["SNAPSHOT_LIVE"] != nil else { return }
        let main = WindowController()
        defer { main.stopScan(nil); main.window?.orderOut(nil) }
        main.window!.setContentSize(NSSize(width: 1200, height: 760))
        main.window!.orderFrontRegardless()
        main.scan("/System/Library")
        try await wait { main.progress?.count ?? 0 > 60_000 }
        let outline = main.files.outline
        outline.expandItem(outline.item(atRow: 1))
        try await snapshot(main, "SNAPSHOT_LIVE")
        #expect(main.busy)
    }
}
