// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Interface
import SwiftUI
import Treemap

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var main: WindowController!
    private var settings: NSWindow?
    private(set) var updates: Updates?
    private let people = NSMenuItem(title: "Show Files Of", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        main = WindowController()
        updates = Updates()
        NSApp.mainMenu = menu()
        main.showWindow(nil)
        main.watchTrash(NSHomeDirectory() + "/.Trash")
        NSApp.activate()
        // For development: a folder given on the command line is scanned at once.
        if let path = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("/") }) { main.scan(path) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    /// A move under way ends and is checked first. If something went wrong, the app stays open to say so.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let sheet = main.trashSheet, sheet.isMoving else { return .terminateNow }
        sheet.whenMoved = { sender.reply(toApplicationShouldTerminate: $0) }
        sheet.close()
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { main.clearScan(nil); main.administrator.turnOff() }

    @objc private func showAbout(_ sender: Any?) { About.show() }
    @objc private func showHelp(_ sender: Any?) { Help.show() }
    @objc private func showLicense(_ sender: Any?) { About.showLicense() }

    @objc private func showSettings(_ sender: Any?) {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(preferences: .shared, standardPalette: Treemap.palette, showsOwnersByDefault: Owners.severalPeople,
                checksForUpdates: updates.map { updates in Binding { updates.isAutomatic } set: { updates.isAutomatic = $0 } })))
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            settings = window
        }
        settings?.makeKeyAndOrderFront(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        people.isHidden = !Owners.isShown
        main.totals.fill(people.submenu!)
    }

    func menu() -> NSMenu {
        let bar = NSMenu()
        @discardableResult func add(_ title: String, _ items: [(String, Selector?, String, AnyObject?)]) -> NSMenu {
            let menu = NSMenu(title: title)
            for (name, action, key, target) in items {
                if name.isEmpty { menu.addItem(.separator()) } else { menu.addItem(withTitle: name, action: action, keyEquivalent: key).target = target }
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            bar.addItem(item)
            return menu
        }
        typealias W = WindowController
        let update = updates.map { [("Check for Updates…", Updates.action, "", $0.controller as AnyObject?)] as [(String, Selector?, String, AnyObject?)] } ?? []
        add("DirStatMac", [("About DirStatMac", #selector(showAbout), "", self)] + update + [("License and Credits…", #selector(showLicense), "", self), ("", nil, "", nil),
                           ("Settings…", #selector(showSettings), ",", self), ("", nil, "", nil),
                           ("Hide DirStatMac", #selector(NSApplication.hide), "h", nil), ("Quit DirStatMac", #selector(NSApplication.terminate), "q", nil)])
        let file = add("File", [("Open Folder…", #selector(W.chooseFolder), "o", main), ("Scan From Here", #selector(W.scanFromHere), "", main), (WindowController.administratorTitle, #selector(W.scanEveryone), "", main),
                     ("Clear Scan", #selector(W.clearScan), "", main), ("Rescan", #selector(W.rescan), "r", main), ("Refresh This Folder", #selector(W.refreshFolder), "R", main), ("", nil, "", nil),
                     ("Pause Scan", #selector(W.togglePause), "p", main), ("Stop Scan", #selector(W.stopScan), ".", main), ("", nil, "", nil),
                     ("Before You Delete…", #selector(W.showAdvice), "i", main), ("Reveal in Finder", #selector(W.revealInFinder), "e", main), ("Quick Look", #selector(W.previewSelection), " ", main),
                     ("Move to Trash…", #selector(W.moveToTrash), "\u{8}", main), ("", nil, "", nil),
                     ("Close Window", #selector(NSWindow.performClose), "w", nil)])
        file.item(withTitle: "Quick Look")?.keyEquivalentModifierMask = []
        add("Edit", [("Find…", #selector(W.search), "f", main), ("Cut", #selector(NSText.cut(_:)), "x", nil), ("Paste", #selector(NSText.paste(_:)), "v", nil),
                     ("Copy Path", #selector(W.copyPath), "c", main), ("Select All", #selector(NSText.selectAll), "a", nil)])
        let view = add("View", [("All Files", #selector(W.allFiles), "1", main), ("Largest Files", #selector(W.largestFiles), "2", main),
                     ("Search", #selector(W.search), "3", main), ("Disk", #selector(W.toggleDisk), "4", main), ("Show in All Files", #selector(W.showInTree), "t", main),
                     ("Select Enclosing Folder", #selector(W.enclosing), "\u{F700}", main), ("", nil, "", nil),
                     ("Show File Types", #selector(W.toggleTypes), "", main), ("Show Map", #selector(W.toggleMap), "", main), ("", nil, "", nil),
                     ("Zoom In", #selector(W.zoomIn(_:)), "+", main), ("Zoom Out", #selector(W.zoomOut), "-", main), ("Whole Map", #selector(W.resetZoom), "0", main), ("", nil, "", nil),
                     ("Show Owners", #selector(W.toggleOwners), "u", main)])
        people.submenu = NSMenu()
        view.addItem(people)
        view.delegate = self
        add("Window", [("Minimize", #selector(NSWindow.performMiniaturize), "m", nil)])
        add("Help", [("DirStatMac Help", #selector(showHelp), "?", self)])
        return bar
    }
}
