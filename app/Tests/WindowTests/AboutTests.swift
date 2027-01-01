// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Testing
@testable import DirStatMac

extension Window {
    /// What the GPL asks an interactive program to show, and the files the License window reads.
    @Test @MainActor func aboutShowsNotices() async throws {
        let app = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let logo = try #require(NSImage(contentsOf: app.appending(path: "Resources/AmarLogo.svg")))
        let credits = About.credits(logo: logo)
        for words in ["Jacques Amar", "© WinDirStat Team", "General Public License", "no warranty"] { #expect(credits.string.contains(words)) }
        #expect(credits.containsAttachments)
        let notice = try String(contentsOf: app.appending(path: "../NOTICE.md"), encoding: .utf8)
        #expect(notice.contains("© 2026 Amar Micro Inc.") && notice.contains("© WinDirStat Team") && notice.contains("WITHOUT ANY\nWARRANTY"))
        #expect(try String(contentsOf: app.appending(path: "../LICENSE"), encoding: .utf8).contains("Version 3, 29 June 2007"))
        guard let file = ProcessInfo.processInfo.environment["SNAPSHOT_ABOUT"] else { return }
        let before = Set(NSApplication.shared.windows.map(\.windowNumber))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationName: "DirStatMac", .applicationVersion: "1.0.0", .version: "2026.1230.1010",
            .init(rawValue: "Copyright"): "© 2026 Amar Micro Inc.", .applicationIcon: NSImage(contentsOfFile: app.path + "/../Development/DirStatMac.app/Contents/Resources/DirStatMac.icns")!])
        try await Task.sleep(for: .seconds(1))
        let panel = try #require(NSApp.windows.first { !before.contains($0.windowNumber) && $0.isVisible })
        try Process.run(URL(filePath: "/usr/sbin/screencapture"), arguments: ["-x", "-o", "-l", "\(panel.windowNumber)", file]).waitUntilExit()
        panel.close()
    }
}
