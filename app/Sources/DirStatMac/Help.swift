// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Help in a window of its own. Works offline and opens no web page.
@MainActor enum Help {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: HelpView()))
            window.title = "DirStatMac Help"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 760, height: 560))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
    }

    struct Topic: Identifiable, Hashable {
        let id: String, symbol: String, parts: [Part]
    }
    struct Part: Hashable {
        let title: String, text: String
        init(_ title: String, _ text: String) { (self.title, self.text) = (title, text) }
    }

    static let topics = [
        Topic(id: "Start here", symbol: "play.circle", parts: [
            Part("Find what fills your disk", "An empty list offers three places to start: the whole disk, the whole disk as administrator, or a folder. Click the button beside one. The list at the top shows folders. Sort it by Size Proportion to see the largest first. Open the largest one, then the largest inside it, until you reach something you recognize."),
            Part("Read the map", "A rectangle is a file, and the bigger it is, the bigger the file. For a whole disk, the map also shows free space, snapshots, other volumes and unaccounted space. Click a file to find it in the list. Click one of the other areas to open the Disk page at its details. Colors show file types, listed at the right. If the map or the types are hidden, turn them on in the View menu."),
            Part("Zoom", "Choose Zoom Map to This Folder from a folder’s shortcut menu to fill the map with it. View > Whole Map goes back."),
            Part("Scan one folder", "Choose File > Open Folder… for a folder or another disk. DirStatMac stays on that disk. For a folder already in the list, choose Scan From Here from its shortcut menu. Refresh This Folder reads it again and keeps the rest."),
        ]),
        Topic(id: "Before you delete", symbol: "trash", parts: [
            Part("Look first", "Select something and choose Before You Delete. It says what macOS, your apps, other people or your cloud storage might lose. It never says that something is safe to delete, because DirStatMac cannot know that."),
            Part("Move to Trash", "DirStatMac reads the items again, shows Before You Delete, and asks. Return means Cancel. In administrator mode it asks only for system locations and whole home folders. You can put things back from the Trash in Finder until you empty it."),
            Part("Why space may not come back", "Space is only freed when you empty the Trash. Even then, a file can have other names, copies can share space, and local backups can keep old versions for a while."),
            Part("See the Trash", "The Trash button in the toolbar shows how much your Trash holds. Click it for the details, then Open Trash in Finder to empty it. If it says it can’t look, turn on Full Disk Access."),
            Part("Other people’s files and system files", "If your account may not move something, DirStatMac offers Move as Admin. It shows the same warnings, asks for an administrator password and moves the item to your own Trash. That also turns on administrator mode. Another account’s Trash can be cleared the same way: move what is in it to yours, then empty yours. It refuses nothing itself. If macOS protects an item even from an administrator, it says so."),
            Part("What it does not move without a password", "Parts of macOS, home folders and their standard folders, cloud folders, items stored online only, and folders your account cannot read completely. For these it offers Move as Admin."),
        ]),
        Topic(id: "Sizes", symbol: "ruler", parts: [
            Part("Physical and logical size", "Physical size is the space used on this disk. Logical size is the length of the file. They differ for online-only, compressed and partly empty files. Choose which one to use in Settings."),
            Part("Rows without a size", "A row that could not be measured says why after its name, with an icon of its own. Some are skipped by choice: a separate volume, a network disk or a cloud folder, which you can scan on their own. Some cannot be read: a virtual folder such as /dev uses no disk space, and an online-only folder does not give out its contents. No access means macOS or the folder’s permissions kept DirStatMac out. Only partly read means its size is a minimum."),
            Part("Signs in the lists", "≥ means at least this much, because something inside could not be read. ≈ marks an estimate. A blank means unknown, not zero."),
            Part("Files with several names", "A file can appear in several places and use its space once. DirStatMac counts its physical size once and marks every name as shared."),
        ]),
        Topic(id: "Unaccounted Space", symbol: "questionmark.circle", parts: [
            Part("The Disk page", "After a scan of the whole startup disk by physical size, choose View > Disk, or click the Disk button at the bottom right. It shows the disk as a sum in which every part is counted once: the files the scan measured, snapshots, unaccounted space, other volumes and free space. Each line says whether the scan measured it or macOS reported it. Below the sum, the page lists what must not be added to it, such as the space macOS may reclaim. Click Files, or press Esc, to go back to the lists and the map as you left them."),
            Part("What it is", "The space macOS reports as used by its system and by your data on the startup disk, minus what only snapshots hold and everything the scan could read. It is a difference, not a list of files. The Disk page shows the calculation in bytes and lists the folders the scan was refused at. It never assigns the difference to those folders, because what they hold is unknown."),
            Part("Snapshots", "Time Machine and other snapshots keep the contents of files as they were, even after you delete them. So deleting a file may free nothing until the snapshots that hold it are gone. The Disk page shows what macOS reports for all snapshots together and for each one. They form a timeline, oldest to newest. Click one snapshot, then another, to see the figure for everything between them. Single figures do not add up, because snapshots share contents. These are macOS’s figures, not a promise of what deleting would free. macOS removes Time Machine snapshots by itself as they age or when space runs low."),
            Part("Other causes", "Shared file blocks, disk bookkeeping and changes during a scan also affect the difference."),
            Part("Usual reasons", "Private folders of other accounts and folders macOS protects. After Scan as Administrator, cloud folders too, because that scan skips them."),
            Part("Full Disk Access", "Without it, macOS keeps DirStatMac out of your Desktop, Documents, Downloads and Trash. When macOS refuses one of them, a yellow bar at the top of the window says so. The bar also names a folder that is locked by its own permissions, which Full Disk Access does not change. Turn on DirStatMac in System Settings > Privacy & Security > Full Disk Access, then reopen it. If it is already on and the bar still shows, remove DirStatMac from that list and add it again."),
            Part("Administrator mode", "Choose Scan as Administrator to start it. macOS asks for the password once. A purple bar then shows that the mode is on, until you click Turn Off or quit. Scans, refreshes and moves to the Trash need no further password, and moving to the Trash asks no question outside system locations and whole home folders. DirStatMac can then also measure other accounts’ folders. To measure everyone’s Desktop, Documents, Downloads and Trash as well, DirStatMac needs Full Disk Access. An administrator password alone does not open those. It only reads details such as names, sizes, owners and dates. The names become visible to you."),
        ]),
        Topic(id: "Cloud storage", symbol: "icloud", parts: [
            Part("What a scan shows", "A normal scan measures what iCloud Drive and apps such as Google Drive keep on this disk. Physical Size is the space used here. Logical Size also counts what is stored online only, so a cloud folder can show a small physical size and a very large logical one."),
            Part("What it never does", "It turns off downloading before it reads anything, and it does not open a folder that macOS reports as online only. Those rows say “online only, contents unavailable”. It reads names and sizes, never what is inside a file."),
            Part("If the disk keeps filling up", "Cloud apps keep copies of files you open. Scan again later and compare the cloud folder’s Physical Size, and the app’s own data under Library > Application Support. Scan as Administrator skips cloud folders."),
        ]),
        Topic(id: "People", symbol: "person.2", parts: [
            Part("Who owns what", "Turn on Owners above the list to see who owns each file and folder. Owners at the right shows totals for each person, and System for macOS."),
            Part("One person’s files", "Pick a name above the list at the right. Folders then show only that person’s files. Deleting a folder still deletes everything in it."),
        ]),
        Topic(id: "Privacy", symbol: "hand.raised", parts: [
            Part("What it reads", "Details such as names, sizes, dates and owners. A scan never reads what is inside your files. Quick Look does, for the file you ask to see. Results stay in memory and are gone when you quit."),
            Part("What it sends", Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil ? "Nothing. DirStatMac does not use the internet."
                : "Nothing about you or your files. Checking for updates asks Amar Micro’s website for the newest version. As with any web page, the website sees your internet address, and which versions of DirStatMac and its updater, Sparkle, ask. You choose in Settings whether that happens by itself."),
        ]),
    ]
}

/// Not @State: its macro ships only with Xcode, and this builds with the Command Line Tools.
@MainActor @Observable private final class Choice { var topic: String? = Help.topics[0].id }

private struct HelpView: View {
    @Bindable var choice = Choice()

    var body: some View {
        NavigationSplitView {
            List(Help.topics, selection: $choice.topic) { Label($0.id, systemImage: $0.symbol) }
                .navigationSplitViewColumnWidth(200)
        } detail: {
            ScrollView {
                if let topic = Help.topics.first(where: { $0.id == choice.topic }) {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(topic.id).font(.largeTitle).bold()
                        ForEach(topic.parts, id: \.self) { part in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(part.title).font(.title3).bold()
                                Text(part.text).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
            }
        }
    }
}
