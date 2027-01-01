// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Synchronization
import class ScanCore.LiveFolders
import struct ScanCore.Progress

/// One scan's counters. Sample even when the scanner is silent so a stall shows zero.
@MainActor final class ScanProgress {
    let path: String, refreshing: Bool
    let folders: LiveFolders
    var space: StartupSpace?
    var disk: Bool { path == "/" }
    var name: String { disk ? space?.name ?? "Startup Disk" : path }
    private let previous: Int
    private nonisolated let latest = Mutex((0, UInt64(0)))
    private var samples: [(time: Double, count: Int)] = []
    private var started = 0.0
    private(set) var rate = 0
    private(set) var percent: Int?
    private(set) var title = "", details = ""
    private var entries = 0, bytes: UInt64 = 0

    init(_ path: String, refreshing: Bool, previous: Int = 0, folders: LiveFolders = LiveFolders()) {
        self.path = path
        self.folders = folders
        self.refreshing = refreshing
        self.previous = previous
    }

    var count: Int { latest.withLock { $0.0 } }

    func start(at now: Double) {
        started = now
        samples = [(now, 0)]
    }

    nonisolated func record(_ progress: Progress) {
        latest.withLock { $0 = (progress.entries, progress.provisionalBytes) }
        if let change = progress.folders { folders.apply(change) }
    }

    func sample(at now: Double, paused: Bool) {
        if paused {
            samples.removeAll()
            rate = 0
        } else {
            (entries, bytes) = latest.withLock { $0 }
            // Keep the sample just before the one-second boundary.
            while samples.count > 1 && samples[1].time <= now - 1 { samples.removeFirst() }
            if let first = samples.first, now > first.time {
                rate = Int((Double(entries - first.count) / (now - first.time)).rounded())
            }
            if samples.last?.time != now { samples.append((now, entries)) }
        }
        // Snapshots are no files. Until macOS has said what they hold, there is no honest share to show.
        let total = disk ? (space?.snapshotsKnown == true ? space?.files : nil) ?? 0 : UInt64(previous)
        let found = disk ? bytes : UInt64(entries)
        percent = total > 0 ? Int(min(99, 100 * Double(found) / Double(total))) : nil
        let action = paused ? "Paused" : refreshing ? "Refreshing" : "Scanning"
        title = "\(action) \(name)"
        if let percent { title += disk ? "  ·  about \(percent)% of the space files use" : "  ·  about \(percent)%" }
        details = "\(entries.formatted()) \(entries == 1 ? "item" : "items")  ·  \(rate.formatted()) per second  ·  \(Format.size(bytes)) found"
    }

    func ready(at now: Double) -> Bool { !refreshing && now >= started + 0.3 }
}

/// Mounted only while the map is empty. Expose the whole readout as one accessible group.
@MainActor final class ProgressBlock {
    let heading = NSTextField(labelWithString: ""), details = NSTextField(labelWithString: "")
    let bar = NSProgressIndicator()
    let view: NSStackView

    init(in map: MapView) {
        view = NSStackView(views: [heading, bar, details])
        view.orientation = .vertical
        view.alignment = .centerX
        view.spacing = 10
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        details.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        details.textColor = .secondaryLabelColor
        bar.style = .bar
        bar.isDisplayedWhenStopped = true
        for label in [heading, details] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        map.setAccessibilityElement(false)
        map.addSubview(view)
        let width = view.widthAnchor.constraint(equalToConstant: 500)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: map.centerXAnchor),
            view.centerYAnchor.constraint(equalTo: map.centerYAnchor),
            width,
            view.widthAnchor.constraint(lessThanOrEqualTo: map.widthAnchor, constant: -24),
            heading.widthAnchor.constraint(equalTo: view.widthAnchor),
            details.widthAnchor.constraint(equalTo: view.widthAnchor),
            bar.widthAnchor.constraint(equalTo: view.widthAnchor)
        ])
    }

    func show(_ scan: ScanProgress, paused: Bool) {
        heading.stringValue = scan.title
        details.stringValue = scan.details
        view.setAccessibilityLabel(scan.title + ", " + scan.details)
        bar.isIndeterminate = scan.percent == nil
        if let percent = scan.percent { bar.doubleValue = Double(percent) }
        if bar.isIndeterminate && !paused && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            bar.startAnimation(nil)
        } else { bar.stopAnimation(nil) }
    }

    func remove() {
        bar.stopAnimation(nil)
        view.superview?.setAccessibilityElement(true)
        view.removeFromSuperview()
    }
}
