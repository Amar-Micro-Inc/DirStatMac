// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Interface
import ScanCore
import Treemap

/// The upper right pane: a switch and a filter by person above the file types and the owners.
@MainActor final class TotalsPane: NSObject {
    let types = TypePane([.suffix, .color, .summary, .bytes, .share, .files], label: "File Types", autosave: "FileTypes")
    let owners = TypePane([.owner, .bytes, .share, .files], label: "Owners", autosave: "Owners")
    let view = NSView()
    private var underChoice: [NSLayoutConstraint] = [], atTop: [NSLayoutConstraint] = []
    let choice = NSSegmentedControl(labels: ["Types", "Owners"], trackingMode: .selectOne, target: nil, action: nil)
    let person = NSPopUpButton()
    var onChoose: ((UInt32?) -> Void)?
    private var people: [OwnerGroup] = [], account: UInt32?

    override init() {
        super.init()
        choice.target = self
        choice.action = #selector(switchList)
        // A fixed size, because the system one can outgrow the control.
        (choice.font, person.font) = (.systemFont(ofSize: 12), .systemFont(ofSize: 12))
        choice.selectedSegment = 0
        choice.setAccessibilityLabel("Totals by")
        person.setAccessibilityLabel("Show Files Of")
        // A long name is cut off before it widens the pane.
        person.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        owners.onSelect = { [weak self] row in
            guard let self else { return }
            let chosen = row.map { self.people[$0].account }
            // Files without a reported owner have a row, but belong to nobody who could be chosen.
            if chosen == AccountTotal.unknown { mark(account) } else { onChoose?(chosen) }
        }
        for part in [choice, person, types.scroll, owners.scroll] { part.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(part) }
        NSLayoutConstraint.activate([choice.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 18), choice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
                                     person.centerYAnchor.constraint(equalTo: choice.centerYAnchor), person.leadingAnchor.constraint(equalTo: choice.trailingAnchor, constant: 8),
                                     person.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -6)]
            + [types.scroll, owners.scroll].flatMap { [
                $0.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                $0.leadingAnchor.constraint(equalTo: view.leadingAnchor), $0.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ] })
        // In line with the larger choice of lists beside it.
        underChoice = [types, owners].map { $0.scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 36) }
        atTop = [types, owners].map { $0.scroll.topAnchor.constraint(equalTo: view.topAnchor) }
        showOwners(Owners.isShown)
    }

    /// Without owners there is nothing to switch, so the types get the whole pane.
    func showOwners(_ isShown: Bool) {
        (choice.isHidden, person.isHidden) = (!isShown, !isShown)
        if !isShown { choice.selectedSegment = 0 }
        NSLayoutConstraint.deactivate(isShown ? atTop : underChoice)
        NSLayoutConstraint.activate(isShown ? underChoice : atTop)
        switchList()
    }

    /// The owners always come from the full scan, so that another person is one click away.
    func show(_ report: Report?, full: Report?, account: UInt32?) {
        types.show(report?.types.groups ?? [])
        show(full?.owners ?? [], account: account)
    }

    func show(_ people: [OwnerGroup], account: UInt32?) {
        self.people = people
        owners.show(people)
        mark(account)
    }

    /// Shows the choice without reporting it back as a user choice.
    func mark(_ account: UInt32?) {
        self.account = account
        owners.select(people.firstIndex { $0.account == account })
        fill(person.menu!)
        person.select(person.menu!.items.first { $0.representedObject as? UInt32 == account })
        person.toolTip = "Show Files Of: \(account.map(Owners.name) ?? "All")"
    }

    /// "All", then the owners by size. During a scan the chosen person is the only one known.
    func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        let accounts = people.map(\.account).filter { $0 != AccountTotal.unknown }
        for id in [nil] + accounts + (account.map { accounts.contains($0) ? [] : [$0] } ?? []) as [UInt32?] {
            let item = NSMenuItem(title: id.map(Owners.name) ?? "All", action: #selector(choosePerson), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = id == account ? .on : .off
            menu.addItem(item)
        }
    }
    @objc private func choosePerson(_ item: NSMenuItem) { onChoose?(item.representedObject as? UInt32) }

    @objc func switchList() {
        types.scroll.isHidden = choice.selectedSegment != 0
        owners.scroll.isHidden = !types.scroll.isHidden
    }
}

/// A list of totals. For file types it doubles as the map's color legend.
@MainActor final class TypePane: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum Column: String {
        case suffix = "Extension", owner = "Owned by", color = "Color", summary = "Description", bytes = "Bytes", share = "% Bytes", files = "Files"
        var width: CGFloat { switch self { case .suffix: 70; case .color: 40; case .summary: 150; case .owner: 90; case .bytes: 75; default: 55 } }
        var isNumber: Bool { self == .bytes || self == .share || self == .files }
        var startsAscending: Bool { self == .suffix || self == .owner || self == .summary || self == .share }
    }

    let table = NSTableView(), scroll = NSScrollView()
    var onSelect: ((Int?) -> Void)?
    private var groups: [any TotalRow] = [], order: [Int] = [], total: UInt64 = 0
    private var isSyncing = false

    init(_ columns: [Column], label: String, autosave: String) {
        super.init()
        for column in columns {
            let item = NSTableColumn(column.rawValue, title: column.rawValue)
            item.width = column.width
            item.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: column.startsAscending)
            if column.isNumber { item.headerCell.alignment = .right }
            table.addTableColumn(item)
        }
        table.dataSource = self
        table.delegate = self
        table.configure(in: scroll, label: label)
        table.autosaveName = autosave
        table.autosaveTableColumns = true
        table.sortDescriptors = [NSSortDescriptor(key: Column.bytes.rawValue, ascending: false)]
    }

    func show(_ rows: [any TotalRow]) {
        groups = rows
        total = groups.reduce(0) { $0 &+ $1.bytes }
        sort()
        table.rowHeight = Preferences.shared.fontSize * 1.6
    }

    /// Selects a type without reporting it back as a user choice.
    func select(_ group: Int?) {
        isSyncing = true
        defer { isSyncing = false }
        guard let group, let row = order.firstIndex(of: group) else { return table.deselectAll(nil) }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func sort() {
        let chosen = table.selectedRow >= 0 && table.selectedRow < order.count ? order[table.selectedRow] : nil
        let first = table.sortDescriptors.first, ascending = first?.ascending ?? false
        // `groups` is already in descending size order, which also settles ties.
        func by<T: Comparable>(_ key: (any TotalRow) -> T) -> [Int] {
            let keys = groups.map(key)
            return groups.indices.sorted { keys[$0] != keys[$1] ? (keys[$0] < keys[$1]) == ascending : $0 < $1 }
        }
        order = switch first?.key.flatMap(Column.init) ?? .bytes {
        case .suffix, .owner: by { $0.title }
        case .summary: by { $0.summary }
        case .files: by { $0.files }
        case .color, .bytes, .share: by { $0.bytes }
        }
        table.reloadData()
        select(chosen.flatMap { groups.indices.contains($0) ? $0 : nil })
    }

    func numberOfRows(in tableView: NSTableView) -> Int { order.count }
    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat { tableView.fittingWidth(ofColumn: column) }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) { sort() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isSyncing { onSelect?(table.selectedRow >= 0 ? order[table.selectedRow] : nil) }
    }

    func tableView(_ view: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier, let column = Column(rawValue: id.rawValue) else { return nil }
        let group = groups[order[row]]
        if column == .color {
            let cell = view.makeView(withIdentifier: id, owner: nil) as? NSImageView ?? NSImageView()
            cell.identifier = id
            cell.imageScaling = .scaleAxesIndependently
            cell.image = Treemap.swatch(group.color, width: 64, height: 28).map { NSImage(cgImage: $0, size: NSSize(width: 32, height: 14)) }
            cell.setAccessibilityLabel("Map color for \(group.title)")
            return cell
        }
        let cell = view.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(id)
        let text = switch column {
        case .suffix, .owner: group.title
        case .summary: group.summary
        case .bytes: Format.size(group.bytes, complete: group.isComplete)
        case .share: total == 0 ? "" : Format.percent(Double(group.bytes) / Double(total))
        case .files: group.files.formatted()
        case .color: ""
        }
        cell.show(text, alignment: column.isNumber ? .right : .left)
        return cell
    }
}
