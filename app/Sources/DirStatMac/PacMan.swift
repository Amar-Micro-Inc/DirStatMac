// SPDX-License-Identifier: GPL-3.0-or-later
// Distributed WITHOUT ANY WARRANTY; see LICENSE for details.
// Copyright © WinDirStat Team
// Copyright © 2026 Amar Micro Inc. (translation to Swift and changes, December 2026)
// From windirstat/Controls/PacMan.cpp and PacMan.h at revision
// e7ab3ba7a3e8285abf054610e02113606b4bf5f0. Translated to Swift and changed.
import AppKit

/// Runs to and fro in a row while anything in its folder is still being read, and dozes off when nothing happens.
struct PacMan {
    private static let idleDelay = 0.75, mouthsPerSecond = 3.0, pointsPerSecond = 90.0
    private var lastUpdate = 0.0, lastDraw = 0.0
    /// Both go from 0 to 1 and back.
    private var position = 0.0, aperture = 0.0
    private var toTheRight = true, opening = true
    private(set) var isMoving = false

    /// Something was read.
    mutating func wake(at now: Double) {
        lastUpdate = now
        if !isMoving { lastDraw = now }
        isMoving = true
    }

    mutating func draw(in area: NSRect, at now: Double, frozen: Bool) {
        // A pause is not idleness, and nothing jumps when it ends.
        if frozen { (lastUpdate, lastDraw) = (now, now) }
        if now - lastUpdate > Self.idleDelay { isMoving = false }
        let rect = area.insetBy(dx: 6, dy: 2), size = min(rect.width, rect.height)
        guard size > 4 else { return }
        if isMoving {
            Self.advance(&position, &toTheRight, by: Self.pointsPerSecond * (now - lastDraw) / area.width)
            Self.advance(&aperture, &opening, by: Self.mouthsPerSecond * (now - lastDraw))
        }
        lastDraw = now

        let center = NSPoint(x: rect.minX + size / 2 + position * (rect.width - size), y: rect.midY)
        let half = aperture * 45, ahead = toTheRight ? 0.0 : 180
        let body = NSBezierPath()
        body.move(to: center)
        body.appendArc(withCenter: center, radius: size / 2, startAngle: ahead + half, endAngle: ahead + 360 - half)
        body.close()
        NSColor(srgbRed: 0xFC / 255, green: 0xC9 / 255, blue: 0x2F / 255, alpha: 1).setFill()
        body.fill()
        NSColor.black.setStroke()
        body.lineWidth = 0.75
        body.stroke()
        guard !isMoving else { return }
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: size / 2), .foregroundColor: NSColor.labelColor]
        for step in 1...3 { "z".draw(at: NSPoint(x: center.x + size * (Double(step) / 3 - 0.1), y: center.y + size * (Double(step) / 9 - 0.3)), withAttributes: style) }
    }

    private static func advance(_ value: inout Double, _ up: inout Bool, by step: Double) {
        // Unfold a round trip onto 0..<2, then reflect its second half.
        let trip = ((up ? value : 2 - value) + max(step, 0)).truncatingRemainder(dividingBy: 2)
        up = trip <= 1
        value = up ? trip : 2 - trip
    }
}

@MainActor final class PacCell: NSView {
    /// Kept by folder, because rows move and cells are used again.
    final class State { var pac = PacMan(), isFrozen = false }
    private var state = State()
    init(_ id: NSUserInterfaceItemIdentifier) { super.init(frame: .zero); identifier = id }
    required init?(coder: NSCoder) { nil }

    func show(_ state: State, jobs: UInt32) {
        self.state = state
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Being read, \(jobs.formatted()) \(jobs == 1 ? "folder" : "folders") to go")
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        state.pac.draw(in: bounds, at: ProcessInfo.processInfo.systemUptime, frozen: state.isFrozen)
    }
}
