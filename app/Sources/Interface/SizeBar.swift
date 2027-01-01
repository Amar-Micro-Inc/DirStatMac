// SPDX-License-Identifier: GPL-3.0-or-later
// Distributed WITHOUT ANY WARRANTY; see LICENSE for details.
// Copyright © WinDirStat Team
// Copyright © 2026 Amar Micro Inc. (translation to Swift and changes, December 2026)
// Translated from DrawSubItem and GetPercentageColor in windirstat/Item.Extended.cpp and the colors in Options.h,
// e7ab3ba7a3e8285abf054610e02113606b4bf5f0. AppKit points, cached sRGB colors.
import AppKit

@MainActor public enum SizeBar {
    private static let cycle: [UInt32] = [
        0x40408C, 0x8C4040, 0x408C40, 0x8C8C40, 0x0000FF, 0xFF0000, 0x00FF00, 0xFFFF00
    ]
    private static let lightColors = cycle.map { Colors($0, dark: false) }
    private static let darkColors = cycle.map { Colors($0, dark: true) }

    private struct Colors {
        let track, border, parent, parentGlow, total, totalGlow, edge: NSColor

        init(_ base: UInt32, dark: Bool) {
            func blend(_ a: UInt32, _ b: UInt32, _ amount: Double) -> UInt32 {
                func channel(_ shift: Int) -> UInt32 {
                    let x = Double(a >> shift & 255), y = Double(b >> shift & 255)
                    return UInt32((x + (y - x) * amount).rounded()) << shift
                }
                return channel(16) | channel(8) | channel(0)
            }
            let white: UInt32 = 0xFFFFFF
            let toward = dark ? white : 0
            let background = dark ? blend(0x282828, white, 0.10) : blend(0xE1E1E1, 0, 0.06)
            let subtree = blend(background, base, dark ? 0.68 : 0.48)
            let absolute = blend(base, toward, dark ? 0.12 : 0.10)
            track = NSColor(rgb: background)
            border = NSColor(rgb: blend(background, toward, 0.18))
            parent = NSColor(rgb: subtree)
            parentGlow = NSColor(rgb: blend(subtree, white, dark ? 0.18 : 0.30))
            total = NSColor(rgb: absolute)
            totalGlow = NSColor(rgb: blend(absolute, white, dark ? 0.16 : 0.26))
            edge = NSColor(rgb: blend(absolute, 0, dark ? 0.18 : 0.12))
        }
    }

    /// Draws into the current graphics context. Fractions are 0 to 1; depth sets color and indent.
    public static func draw(in rect: NSRect, parentShare: Double, totalShare: Double, depth: Int, dark: Bool) {
        let level = max(0, depth)
        let indent = CGFloat(level) * 16
        guard rect.size.width > indent + 4, rect.size.height > 8,
              let context = NSGraphicsContext.current else { return }
        var track = rect.insetBy(dx: 2, dy: 4)
        track.origin.x += indent
        track.size.width -= indent
        let colors = (dark ? darkColors : lightColors)[level % cycle.count]
        let cg = context.cgContext
        cg.saveGState()
        defer { cg.restoreGState() }

        func rounded(_ box: CGRect, _ fill: NSColor, glow: NSColor? = nil) {
            let radius = min(1.5, box.width / 2, box.height / 2)
            cg.setFillColor(fill.cgColor)
            cg.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
            cg.fillPath()
            if let glow, box.height >= 3, box.width > 2 {
                cg.setFillColor(glow.cgColor)
                cg.fill(CGRect(x: box.minX + 1, y: context.isFlipped ? box.minY : box.maxY - 1,
                               width: box.width - 2, height: 1))
            }
        }
        rounded(track, colors.border)
        guard track.width > 2, track.height > 2 else { return }
        let inner = track.insetBy(dx: 1, dy: 1)
        rounded(inner, colors.track)
        func width(_ share: Double) -> CGFloat {
            guard share.isFinite else { return 0 }
            return min(inner.width, (inner.width * min(1, max(0, share))).rounded())
        }
        var parent = inner
        parent.size.width = width(parentShare)
        guard parent.width > 0 else { return }
        rounded(parent, colors.parent, glow: colors.parentGlow)
        if parent.width < inner.width {
            cg.setFillColor(colors.border.cgColor)
            cg.fill(CGRect(x: parent.maxX, y: inner.minY, width: 1, height: inner.height))
        }
        guard inner.height > 4 else { return }
        var total = inner.insetBy(dx: 0, dy: 2)
        total.size.width = min(parent.width, width(totalShare))
        guard total.width > 0 else { return }
        rounded(total, colors.total, glow: colors.totalGlow)
        if total.height > 2 {
            cg.setFillColor(colors.edge.cgColor)
            cg.fill(CGRect(x: total.maxX - 1, y: total.minY + 1, width: 1, height: total.height - 2))
        }
    }
}
