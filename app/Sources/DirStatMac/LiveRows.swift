// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ScanCore

/// The rows of the All Files list while a scan runs: every folder found so far, growing and changing places.
@MainActor final class LiveRows {
    let folders: LiveFolders
    private var sorted: [UInt32: [UInt32]] = [:], byName: [UInt32: [UInt32]] = [:], shown = -1, rest = ContinuousClock.now
    private var pacs: [UInt32: (state: PacCell.State, seen: LiveTotal)] = [:]
    var isPaused = false { didSet { for pac in pacs.values { pac.state.isFrozen = isPaused } } }
    /// The root opens by itself once, and stays closed if the user closes it.
    var hasOpened = false

    init(_ folders: LiveFolders) { self.folders = folders }

    /// False when there is nothing new since the last time.
    func update() -> Bool {
        let version = folders.version
        guard version != shown, ContinuousClock.now >= rest else { return false }
        shown = version
        sorted.removeAll(keepingCapacity: true)
        return true
    }
    func sort() { sorted.removeAll(); byName.removeAll() }
    /// With very many folders in one place, showing them takes a while. The window then gets most of the time.
    func took(_ time: Duration) { if time > .milliseconds(50) { rest = .now + time * 10 } }

    func children(_ id: UInt32, _ order: NSSortDescriptor?) -> [UInt32] {
        if let known = sorted[id] { return known }
        guard !folders.isEmpty else { return [] }
        let ascending = order?.ascending ?? false, column = order?.key.flatMap(TreePane.Column.init) ?? .proportion
        var rows = folders.children(id)
        func sort(_ key: (LiveTotal) -> UInt64) {
            rows.sort { key($0.total) != key($1.total) ? (key($0.total) < key($1.total)) == ascending : $0.id < $1.id }
        }
        switch column {
        case .name:
            // Names stay as they are, so only new folders change this order.
            if let known = byName[id], known.count == rows.count { sorted[id] = known; return known }
            rows = rows.map { ($0, folders.name($0.id)) }.sorted {
                let result = $0.1.localizedStandardCompare($1.1)
                return result == .orderedSame ? $0.0.id < $1.0.id : (result == .orderedAscending) == ascending
            }.map(\.0)
        case .files: sort { UInt64($0.files) }
        case .folders: sort { UInt64($0.folders) }
        case .items: sort { UInt64($0.files) + UInt64($0.folders) }
        // The rest is not known before the end.
        case .proportion, .percentage, .physical, .logical, .changed, .owner: sort(\.bytes)
        }
        let ids = rows.map(\.id)
        sorted[id] = ids
        if column == .name { byName[id] = ids }
        return ids
    }

    /// Everything but the name of the root.
    func cell(_ column: TreePane.Column, _ id: UInt32, in view: NSOutlineView) -> NSView? {
        let total = folders.total(id)
        if column == .proportion {
            if total.jobs > 0 { return pacMan(id, total, in: view) }
            // As in WinDirStat, shares appear once everything beside the folder was read too.
            guard let parent = folders.parent(id).map(folders.total), parent.jobs == 0 else { return nil }
            let bar = view.makeView(withIdentifier: column.id, owner: nil) as? BarCell ?? BarCell(column.id)
            bar.show(parentShare: share(total, of: parent), totalShare: share(total, of: folders.total(0)), depth: view.level(forItem: NSNumber(value: id)))
            return bar
        }
        let text: String
        switch column {
        case .name: text = folders.name(id)
        case .percentage: text = Format.percent(share(total, of: folders.total(0)))
        case .physical: text = Format.size(total.bytes)
        case .files: text = total.files.formatted()
        case .folders: text = total.folders.formatted()
        case .items: text = (UInt64(total.files) + UInt64(total.folders)).formatted()
        case .logical, .changed, .owner, .proportion: return nil
        }
        let cell = view.makeView(withIdentifier: column.id, owner: nil) as? TextCell ?? TextCell(column.id, hasImage: column == .name)
        cell.show(text, image: column == .name ? Icons.icon(.directory, named: text) : nil, alignment: column.isNumber ? .right : .left)
        return cell
    }

    private func share(_ part: LiveTotal, of whole: LiveTotal) -> Double { whole.bytes == 0 ? 0 : min(Double(part.bytes) / Double(whole.bytes), 1) }

    private static let pacID = NSUserInterfaceItemIdentifier("pacman")
    private func pacMan(_ id: UInt32, _ total: LiveTotal, in view: NSOutlineView) -> PacCell {
        let known = pacs[id], state = known?.state ?? PacCell.State()
        if known?.seen != total { state.pac.wake(at: ProcessInfo.processInfo.systemUptime) }
        state.isFrozen = isPaused
        pacs[id] = (state, total)
        let cell = view.makeView(withIdentifier: Self.pacID, owner: nil) as? PacCell ?? PacCell(Self.pacID)
        cell.show(state, jobs: total.jobs)
        return cell
    }
}
