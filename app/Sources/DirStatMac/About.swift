// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// The About panel, and the notices that the GPL asks an interactive program to show.
@MainActor enum About {
    private static var license: NSWindow?

    static func show() {
        let logo = Bundle.main.url(forResource: "AmarLogo", withExtension: "svg").flatMap(NSImage.init(contentsOf:))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits(logo: logo)])
    }

    static func credits(logo: NSImage?) -> NSAttributedString {
        let text = NSMutableAttributedString()
        if let logo, logo.size.width > 0 {
            logo.size = NSSize(width: 80, height: 80 * logo.size.height / logo.size.width)
            logo.accessibilityDescription = "Amar Micro Inc."
            let attachment = NSTextAttachment()
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: logo)
            text.append(NSAttributedString(attachment: attachment))
            text.append(NSAttributedString(string: "\n"))
        }
        // The panel's own size. The small system font can be larger, and then the text scrolls.
        let words = NSMutableAttributedString(string: """
            Developed by Jacques Amar
            Based on WinDirStat, © WinDirStat Team

            Free software with absolutely no warranty,
            under the GNU General Public License 3 or later.
            See License and Credits in the DirStatMac menu.
            """, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        words.addAttribute(.link, value: URL(string: "https://windirstat.net")!, range: (words.string as NSString).range(of: "WinDirStat"))
        text.append(words)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    static func showLicense() {
        if license == nil {
            let text = ["NOTICE", "LICENSE", "Sparkle-LICENSE"].compactMap { name in
                Bundle.main.url(forResource: name, withExtension: "md").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            }.joined(separator: "\n\n")
            let scroll = NSTextView.scrollableTextView(), view = scroll.documentView as! NSTextView
            view.isEditable = false
            view.font = .systemFont(ofSize: NSFont.systemFontSize)
            view.textContainerInset = NSSize(width: 12, height: 12)
            view.string = text.isEmpty ? "DirStatMac is free software under the GNU General Public License, version 3 or later: https://www.gnu.org/licenses/gpl-3.0.html" : text
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
            window.title = "License and Credits"
            window.contentView = scroll
            window.isReleasedWhenClosed = false
            window.center()
            license = window
        }
        license?.makeKeyAndOrderFront(nil)
    }
}
