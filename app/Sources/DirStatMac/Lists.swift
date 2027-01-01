// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ScanCore

@MainActor final class Lists: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Mode: Int, CaseIterable {
        case all, largest, search
        var look: (symbol: String, color: NSColor) {
            switch self {
            case .all: ("list.bullet.indent", .systemBlue)
            case .largest: ("chart.bar.fill", .systemOrange)
            case .search: ("magnifyingglass", .systemGreen)
            }
        }
    }
    final class Table: NSTableView {
        override func keyDown(with event: NSEvent) {
            if [36, 76].contains(event.keyCode), selectedRow >= 0 { sendAction(doubleAction, to: target) }
            else { super.keyDown(with: event) }
        }
    }

    let tree = TreePane(), view = NSView(), table = Table()
    let choice = NSSegmentedControl(labels: ["All Files", "Largest Files", "Search"], trackingMode: .selectOne, target: nil, action: nil)
    /// Shows who owns each item. The same setting as Show Owners in the View menu.
    let owners = NSButton(checkboxWithTitle: "Owners", target: nil, action: nil)
    let field = NSSearchField(), count = NSTextField(labelWithString: "")
    private let scroll = NSScrollView(), searchBar = NSStackView()
    private var report: Report?
    private var indexing: Task<Void, Never>?, work: Task<Void, Never>?
    private var index: SearchNames?, pending: [NodeID]?
    private var syncing = false
    private(set) var mode = Mode.all
    private(set) var rows = [NodeID]()
    var onSelect: (([NodeID]) -> Void)?
    var active: NSTableView { mode == .all ? tree.outline : table }
    var selected: [NodeID] { mode == .all ? tree.selected : table.selectedRowIndexes.map { rows[$0] } }
    var targets: [NodeID] {
        if mode == .all { return tree.targets }
        let row = table.clickedRow
        return rows.indices.contains(row) && !table.isRowSelected(row) ? [rows[row]] : selected
    }

    override init() {
        super.init()
        choice.target = self
        choice.action = #selector(change)
        choice.isEnabled = false
        choice.controlSize = .large
        choice.font = .systemFont(ofSize: 14)
        markChoice()
        choice.setAccessibilityLabel("File list")
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "File or folder name"
        field.setAccessibilityLabel("Search names")
        field.delegate = self
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        searchBar.addArrangedSubview(field)
        searchBar.addArrangedSubview(count)
        searchBar.isHidden = true
        owners.font = choice.font
        owners.toolTip = "Show who owns each file and folder"
        let header = NSStackView(views: [NSStackView(views: [choice, owners]), searchBar])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        for part in [header, tree.scroll, scroll] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            searchBar.widthAnchor.constraint(equalTo: header.widthAnchor)
        ] + [tree.scroll, scroll].flatMap { [
            $0.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            $0.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            $0.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            $0.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ] })
        tree.onSelect = { [weak self] nodes in if self?.mode == .all { self?.onSelect?(nodes) } }
        scroll.isHidden = true
        table.addFileColumn(.name)
        table.tableColumns[0].width = 180
        let folder = NSTableColumn("folder", title: "Folder")
        folder.width = 155
        folder.sortDescriptorPrototype = NSSortDescriptor(key: "folder", ascending: true)
        table.addTableColumn(folder)
        for key in [TreePane.Column.owner, .physical, .logical, .changed] { table.addFileColumn(key) }
        table.configure(in: scroll, label: "Results")
        table.allowsMultipleSelection = true
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(open)
        showOwners(Owners.isShown)
    }

    func showOwners(_ isShown: Bool) {
        owners.state = isShown ? .on : .off
        tree.showOwners(isShown)
        table.tableColumn(withIdentifier: TreePane.Column.owner.id)!.isHidden = !isShown
    }

    @objc private func change() { choose(Mode(rawValue: choice.selectedSegment)!) }
    @objc private func open() { if !selected.isEmpty { choose(.all) } }

    func choose(_ next: Mode, selecting nodes: [NodeID]? = nil) {
        guard report != nil else { return }
        let keep = nodes ?? selected
        if mode != next {
            mode = next
            updateVisibility()
            if next == .all {
                work?.cancel()
                replace([], keeping: [])
                tree.reveal(keep)
            } else {
                resetSort()
                reload(keeping: keep)
            }
        } else if next == .all, nodes != nil { tree.reveal(keep) }
        view.window?.makeFirstResponder(next == .search ? field : active)
    }

    /// Each list has an icon in its own color. The chosen one is filled with that color, dark enough for
    /// macOS's white text, and its icon follows the text, which turns dark when the window is inactive.
    private func markChoice() {
        choice.selectedSegment = mode.rawValue
        choice.selectedSegmentBezelColor = mode.look.color.blended(withFraction: 0.35, of: .black)
        for each in Mode.allCases {
            var style = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            if each != mode { style = style.applying(.init(paletteColors: [each.look.color])) }
            choice.setImage(NSImage(systemSymbolName: each.look.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(style), forSegment: each.rawValue)
        }
    }

    private func updateVisibility() {
        markChoice()
        tree.scroll.isHidden = mode != .all
        scroll.isHidden = mode == .all
        searchBar.isHidden = mode != .search
        table.setAccessibilityLabel(choice.label(forSegment: mode.rawValue))
        view.window?.recalculateKeyViewLoop()
    }

    func show(_ new: Report?, places: Places? = nil) {
        let same = new != nil && new?.tree === report?.tree
        let keep = same ? selected : selected.compactMap { places?[$0] }
        let reset = new?.metric != report?.metric
        if !same {
            indexing?.cancel()
            work?.cancel()
            index = nil
            pending = nil
            replace([], keeping: [])
            if let tree = new?.tree {
                indexing = Task(priority: .utility) { [weak self] in
                    let names = await SearchNames.build(tree)
                    guard !Task.isCancelled, let self else { return }
                    index = names
                    if mode == .search, let pending { reload(keeping: pending) }
                }
            }
        }
        report = new
        choice.isEnabled = new != nil
        if new == nil {
            field.stringValue = ""
            mode = .all
            updateVisibility()
        }
        tree.show(new, places: places)
        table.sizeFileRows()
        if mode != .all {
            let resetOrder = reset || !Owners.isShown && table.sortDescriptors.first?.key == "owner"
            if same && !resetOrder {
                if !rows.isEmpty { replace(rows, keeping: keep) }
                return
            }
            if resetOrder { resetSort() }
            reload(keeping: keep)
        }
    }

    func controlTextDidChange(_ obj: Notification) { reload(keeping: []) }

    private var sizeColumn: String { report?.metric == .logical ? "logical" : "physical" }

    private func resetSort() {
        syncing = true
        table.sortDescriptors = [NSSortDescriptor(key: sizeColumn, ascending: false)]
        syncing = false
    }

    private func reload(keeping nodes: [NodeID]) {
        guard let report, mode != .all else { return }
        work?.cancel()
        replace([], keeping: [])
        onSelect?([])
        let search = mode == .search, text = field.stringValue
        pending = nil
        count.stringValue = ""
        if search && text.isEmpty { return }
        count.stringValue = "Searching…"
        if search && index == nil { pending = nodes; return }
        let names = search ? index : nil
        work = Task { [weak self] in
            let (rows, total) = await FileResults.fetch(report, names, text)
            guard !Task.isCancelled, let self else { return }
            count.stringValue = total > rows.count ? "Top 10,000 of \(total.formatted())" : "\(total.formatted()) found"
            replace(rows, keeping: nodes)
            if let order = table.sortDescriptors.first, order.key != sizeColumn || order.ascending { sort() }
            onSelect?(selected)
        }
    }

    private func replace(_ new: [NodeID], keeping nodes: [NodeID]) {
        syncing = true
        rows = new
        table.reloadData()
        let keep = Set(nodes)
        table.selectRowIndexes(IndexSet(rows.indices.filter { keep.contains(rows[$0]) }), byExtendingSelection: false)
        if table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
        syncing = false
    }

    private func sort() {
        guard let report, !rows.isEmpty, let sort = table.sortDescriptors.first else { return }
        let key = sort.key ?? "name", ascending = sort.ascending, input = rows
        let owners = key == "owner" ? Dictionary(uniqueKeysWithValues: report.tree.accounts.map { ($0.id, Owners.name($0.id)) }) : [:]
        work?.cancel()
        work = Task { [weak self] in
            let ordered = await report.ordered(input, by: key, ascending: ascending, owners: owners)
            guard !Task.isCancelled, let self else { return }
            replace(ordered, keeping: selected)
            onSelect?(selected)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ view: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) { if !syncing { sort() } }
    func tableView(_ view: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat { view.fittingWidth(ofColumn: column) }
    func tableViewSelectionDidChange(_ notification: Notification) { if !syncing { onSelect?(selected) } }
    func tableView(_ view: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let report, let id = column?.identifier else { return nil }
        let node = rows[row]
        if let key = TreePane.Column(rawValue: id.rawValue) { return view.fileCell(key, node, report) }
        let cell = view.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(id)
        cell.show(report.tree.path(report.tree.parent(of: node)!))
        return cell
    }
}
