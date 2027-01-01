// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Interface
import ScanCore

/// The "All Files" list: folders and files with their sizes.
@MainActor final class TreePane: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Column: String, CaseIterable {
        case name, proportion, percentage, physical, logical, items, files, folders, changed, owner

        /// Titles, widths and initial visibility follow WinDirStat.
        var title: String {
            switch self {
            case .name: "Name"; case .proportion: "Size Proportion"; case .percentage: "Percentage"
            case .physical: "Physical Size"; case .logical: "Logical Size"; case .items: "Items"
            case .files: "Files"; case .folders: "Folders"; case .changed: "Last Change"; case .owner: "Owner"
            }
        }
        var width: CGFloat { switch self { case .name: 250; case .proportion: 135; case .changed, .owner: 120; default: 90 } }
        var startsHidden: Bool { self == .items || self == .folders || self == .owner }
        var startsAscending: Bool { self == .name || self == .changed || self == .owner }
        var isNumber: Bool { ![.name, .proportion, .changed, .owner].contains(self) }
        var id: NSUserInterfaceItemIdentifier { .init(rawValue) }
    }

    final class Outline: NSOutlineView {
        /// A place to start has no other columns to leave room for, and its button must be in reach.
        override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
            var frame = super.frameOfCell(atColumn: column, row: row)
            guard (delegate as? TreePane)?.showsStart == true, tableColumns[column] === outlineTableColumn else { return frame }
            // Never wider than the smallest window shows. Large text is cut short rather than the button lost.
            frame.size.width = min(26 * Preferences.shared.fontSize + 60, 420)
            return frame
        }
        override func keyDown(with event: NSEvent) {
            if [36, 76].contains(event.keyCode), let item = item(atRow: selectedRow) {
                if let pane = delegate as? TreePane, pane.begin(item) || pane.activate(item) { return }
                if isItemExpanded(item) { collapseItem(item) } else { expandItem(item) }
            } else { super.keyDown(with: event) }
        }
    }

    let outline = Outline(), scroll = NSScrollView()
    var onSelect: (([NodeID]) -> Void)?
    /// A click or Return on a row that is a part of the disk and no file.
    var onActivate: ((NodeID) -> Void)?
    private var report: Report?
    /// The rows of an empty list. It then looks like the top of the file system, and each row is a place to start.
    enum Start: NodeID, CaseIterable {
        case disk = 1, administrator, folder

        @MainActor var row: (title: String, detail: String, button: String, symbol: String, color: NSColor) {
            switch self {
            case .disk: (FileManager.default.displayName(atPath: "/"), "What your account can see on this disk", "Scan", "internaldrive", .controlAccentColor)
            case .administrator: ("Scan as Administrator", "Shows all users’ files, with one password", "Scan", "person.2.badge.key", Bar.administrator)
            case .folder: ("A Folder or Another Disk", "Just the place you choose", "Choose…", "folder", .controlAccentColor)
            }
        }
    }
    var onStart: ((Start) -> Void)?
    var isStart = false { didSet { if isStart != oldValue { reloadStart() } } }
    fileprivate var showsStart: Bool { isStart && report == nil && scanning == nil }
    /// Also after another text size was chosen.
    func reloadStart() {
        outline.reloadData()
        guard showsStart else { return outline.sizeFileRows() }
        outline.rowHeight = 2.8 * Preferences.shared.fontSize
        outline.expandItem(item(0))
        // Return then scans the disk.
        select([Start.disk.rawValue])
    }
    fileprivate func begin(_ value: Any) -> Bool {
        guard showsStart, let start = Start(rawValue: node(value)) else { return false }
        onStart?(start)
        return true
    }
    @objc private func pressed(_ button: NSButton) { if let start = Start(rawValue: NodeID(button.tag)) { onStart?(start) } }

    private var scanning: (name: String, disk: Bool, rows: LiveRows)?
    /// Folders opened during a scan, to be open in its results too.
    private var opened: [[[UInt8]]] = []
    private var animation: Timer?

    func scanning(_ scan: ScanProgress, paused: Bool) {
        let rows = scanning.flatMap { $0.rows.folders === scan.folders ? $0.rows : nil } ?? LiveRows(scan.folders)
        rows.isPaused = paused
        scanning = (scan.name, scan.disk, rows)
        opened = []
        _ = rows.update()
        reloadLive()
        outline.scrollColumnToVisible(outline.column(withIdentifier: Column.name.id))
        guard animation == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.animate() } }
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
    }

    /// Shows what was found since the last time, in its new order.
    func updateLive() {
        guard let rows = scanning?.rows, rows.update() else { return }
        rows.took(ContinuousClock().measure { reloadLive() })
    }

    private func reloadLive() {
        guard let rows = scanning?.rows else { return }
        let selection = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0).map(node) }
        isRevealing = true
        outline.reloadData()
        isRevealing = false
        if !rows.hasOpened, !rows.children(0, outline.sortDescriptors.first).isEmpty {
            rows.hasOpened = true
            outline.expandItem(item(0))
        }
        select(selection)
    }

    private func animate() {
        let column = outline.column(withIdentifier: Column.proportion.id), visible = outline.rows(in: outline.visibleRect)
        guard column >= 0 else { return }
        for row in visible.lowerBound..<visible.upperBound { (outline.view(atColumn: column, row: row, makeIfNecessary: false) as? PacCell)?.needsDisplay = true }
    }

    private func endLive() {
        animation?.invalidate()
        animation = nil
        guard let rows = scanning?.rows else { return }
        opened = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) }.filter(outline.isItemExpanded).map(node).filter { $0 != 0 }.map(rows.folders.path)
        scanning = nil
    }
    private func reopen(in tree: Tree) {
        for path in opened {
            var folder: NodeID? = 0
            for name in path { folder = folder.flatMap { folder in tree.children(of: folder).first { tree.rawName($0) == name } } }
            if let folder { outline.expandItem(item(folder)) }
        }
        opened = []
    }
    private var sorted: [NodeID: [NodeID]] = [:]
    private var isRevealing = false

    override init() {
        super.init()
        for column in Column.allCases { outline.addFileColumn(column) }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.dataSource = self
        outline.delegate = self
        outline.allowsMultipleSelection = true
        outline.configure(in: scroll, label: "All Files")
        outline.autosaveName = "AllFiles"
        outline.autosaveTableColumns = true
        outline.sortDescriptors = [NSSortDescriptor(key: Column.proportion.rawValue, ascending: false)]
        outline.target = self
        outline.action = #selector(clicked)
        outline.doubleAction = #selector(doubleClicked)
    }

    func showOwners(_ isShown: Bool) {
        let column = outline.tableColumn(withIdentifier: Column.owner.id)!
        // Beside the name when it appears, because the last column can be out of view.
        if isShown && column.isHidden { outline.moveColumn(outline.column(withIdentifier: column.identifier), toColumn: 1) }
        column.isHidden = !isShown
        if !isShown && outline.sortDescriptors.first?.key == Column.owner.rawValue {
            outline.sortDescriptors = [NSSortDescriptor(key: Column.proportion.rawValue, ascending: false)]
        }
    }

    /// Shows a scan. Pass the same tree again after a metric or appearance change to keep the open folders,
    /// or say where to find the old items in a refreshed one.
    func show(_ new: Report?, places: Places? = nil) {
        let same = new != nil && new?.tree === report?.tree
        let selection = selected, position = scroll.contentView.bounds.origin
        let open = places == nil ? [] : (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) }.filter(outline.isItemExpanded).map(node)
        endLive()
        report = new
        sorted.removeAll()
        isRevealing = true
        outline.reloadData()
        isRevealing = false
        // Only after reloading: a new height lays out rows at once, and the old ones no longer exist.
        outline.sizeFileRows()
        if same { return select(selection) }
        if let new { outline.expandItem(item(0)); reopen(in: new.tree) } else { reloadStart() }
        guard let places else { return }
        for folder in open.compactMap({ places[$0] }) { outline.expandItem(item(folder)) }
        select(selection.compactMap { places[$0] })
        outline.scroll(position)
    }

    // MARK: Selection

    private func item(_ node: NodeID) -> NSNumber { NSNumber(value: node) }
    private func node(_ item: Any) -> NodeID { (item as! NSNumber).uint32Value }
    var selected: [NodeID] { report == nil ? [] : outline.selectedRowIndexes.compactMap { outline.item(atRow: $0).map(node) } }
    /// The row under a context click, or the whole selection when the click is inside it.
    var targets: [NodeID] {
        let row = outline.clickedRow
        return report == nil || row < 0 || outline.isRowSelected(row) ? selected : [node(outline.item(atRow: row)!)]
    }

    /// Scrolls to an item in the list and returns where its row is.
    func show(_ node: NodeID) -> NSRect {
        let row = outline.row(forItem: item(node))
        outline.scrollRowToVisible(row)
        return outline.rect(ofRow: row).intersection(outline.visibleRect)
    }

    private func select(_ nodes: [NodeID], extending: Bool = false) {
        isRevealing = true
        outline.selectRowIndexes(IndexSet(nodes.map { outline.row(forItem: item($0)) }.filter { $0 >= 0 }), byExtendingSelection: extending)
        isRevealing = false
    }

    /// Opens every folder above the item, selects it and scrolls to it.
    func reveal(_ node: NodeID, extending: Bool = false) {
        guard let report else { return }
        for folder in report.ancestors(of: node) { outline.expandItem(item(folder)) }
        let row = outline.row(forItem: item(node))
        if extending && outline.isRowSelected(row) { outline.deselectRow(row) } else {
            select([node], extending: extending)
            outline.scrollRowToVisible(row)
            onSelect?(selected)
        }
    }

    func reveal(_ nodes: [NodeID]) {
        guard let report else { return }
        for folder in Set(nodes.flatMap(report.ancestors)).sorted() { outline.expandItem(item(folder)) }
        select(nodes)
        if outline.selectedRow >= 0 { outline.scrollRowToVisible(outline.selectedRow) }
        onSelect?(selected)
    }

    /// True when the row was a part of the disk, which has its details elsewhere.
    func activate(_ item: Any) -> Bool {
        guard let report, scanning == nil, !report.tree.nodes.contains(node(item)) else { return false }
        onActivate?(node(item))
        return true
    }
    @objc private func clicked() {
        if outline.clickedRow >= 0, let clicked = outline.item(atRow: outline.clickedRow) { _ = activate(clicked) }
    }

    /// Selects without scrolling.
    func restore(_ nodes: [NodeID]) {
        select(nodes)
        onSelect?(selected)
    }

    @objc private func doubleClicked() {
        guard outline.clickedRow >= 0, let clicked = outline.item(atRow: outline.clickedRow), !begin(clicked), !activate(clicked) else { return }
        if outline.isItemExpanded(clicked) { outline.collapseItem(clicked) } else { outline.expandItem(clicked) }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { if !isRevealing { onSelect?(selected) } }

    /// AppKit lists the columns in a menu on the headers. The names must stay, and Owners has its own switch.
    func outlineView(_ view: NSOutlineView, userCanChangeVisibilityOf column: NSTableColumn) -> Bool { column !== view.outlineTableColumn && column.identifier != Column.owner.id }

    /// Double-clicking the edge of a header.
    func outlineView(_ view: NSOutlineView, sizeToFitWidthOfColumn column: Int) -> CGFloat { view.fittingWidth(ofColumn: column) }

    // MARK: Rows

    private func children(_ node: NodeID) -> [NodeID] {
        if let scanning { return scanning.rows.children(node, outline.sortDescriptors.first) }
        if let known = sorted[node] { return known }
        guard let report else { return showsStart && node == 0 ? Start.allCases.map(\.rawValue) : [] }
        let tree = report.tree, order = outline.sortDescriptors.first
        let ascending = order?.ascending ?? false
        var rows = tree.nodes.contains(node) ? Array(tree.children(of: node)) : []
        if let disk = report.disk, node == 0 || node >= disk.first { rows += disk.children(node) }
        func real(_ id: NodeID) -> Bool { tree.nodes.contains(id) }
        func sort<T: Comparable>(by key: (NodeID) -> T) {
            let keyed = rows.map { ($0, key($0)) }
            rows = keyed.sorted { $0.1 != $1.1 ? ($0.1 < $1.1) == ascending : $0.0 < $1.0 }.map(\.0)
        }
        /// Unknown sizes sort below zero.
        func known(_ size: UInt64?) -> Double { size.map(Double.init) ?? -1 }
        switch order?.key.flatMap(Column.init) ?? .proportion {
        case .name, .owner:
            let byName = order?.key == Column.name.rawValue
            let keyed = rows.map { ($0, byName ? report.name($0) : (real($0) ? tree.accountID($0).map(Owners.name) ?? "" : "")) }
            rows = keyed.sorted {
                let result = $0.1.localizedStandardCompare($1.1)
                return result == .orderedSame ? $0.0 < $1.0 : (result == .orderedAscending) == ascending
            }.map(\.0)
        case .proportion, .percentage: sort { known(report.size($0)) }
        case .physical: sort { known(report.physical($0)) }
        case .logical: sort { real($0) ? known(tree.logicalSize($0)) : -1 }
        case .items: sort { real($0) ? report.totals.files[Int($0)] + report.totals.folders[Int($0)] : 0 }
        case .files: sort { real($0) ? report.totals.files[Int($0)] : 0 }
        case .folders: sort { real($0) ? report.totals.folders[Int($0)] : 0 }
        case .changed: sort { real($0) ? report.totals.changed[Int($0)] : 0 }
        }
        sorted[node] = rows
        return rows
    }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem parent: Any?) -> Int {
        report == nil && scanning == nil && !showsStart ? 0 : parent.map { children(node($0)).count } ?? 1
    }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem parent: Any?) -> Any {
        item(parent.map { children(node($0))[index] } ?? 0)
    }
    func outlineView(_ view: NSOutlineView, isItemExpandable value: Any) -> Bool {
        if let folders = scanning?.rows.folders { return !folders.isEmpty && folders.hasChildren(node(value)) }
        guard let report else { return showsStart && node(value) == 0 }
        let id = node(value)
        if id == 0 && report.disk != nil { return true }
        if report.tree.nodes.contains(id) { return report.tree.children(of: id).contains { _ in true } }
        return report.disk?.children(id).isEmpty == false
    }

    func outlineView(_ view: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        if showsStart { return reloadStart() }
        if let rows = scanning?.rows { rows.sort(); return reloadLive() }
        let selection = selected
        sorted.removeAll()
        view.reloadData()
        select(selection)
    }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item value: Any) -> NSView? {
        guard let column = column.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
        if let scanning {
            let id = node(value)
            guard column == .name, id == 0 else { return scanning.rows.folders.isEmpty ? nil : scanning.rows.cell(column, id, in: view) }
            let cell = TextCell(column.id, hasImage: true)
            let icon = NSImage(systemSymbolName: scanning.disk ? "internaldrive" : "folder", accessibilityDescription: nil)
            cell.show(scanning.name + (scanning.rows.isPaused ? " — Paused" : " — Scanning…"), image: icon, alignment: .left, dimmed: false)
            return cell
        }
        guard let report else {
            guard showsStart, column == .name else { return nil }
            if let start = Start(rawValue: node(value)) { return StartCell(start, target: self, action: #selector(pressed)) }
            let cell = TextCell(column.id, hasImage: true)
            cell.show("This Mac — choose one of three", image: NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil))
            return cell
        }
        let node = node(value)
        if column == .proportion {
            if report.unknownDisk { return nil }
            let bar = view.makeView(withIdentifier: column.id, owner: nil) as? BarCell ?? BarCell(column.id)
            bar.show(parentShare: report.share(node, of: report.parent(node) ?? node), totalShare: report.share(node, of: 0), depth: view.level(forItem: value))
            return bar
        }
        return view.fileCell(column, node, report)
    }
}

/// A column title in the user's text size. macOS puts its own small font back whenever it shows a header.
final class HeaderCell: NSTableHeaderCell {
    override var font: NSFont? {
        get { .systemFont(ofSize: Preferences.shared.fontSize, weight: .medium) }
        set { _ = newValue; super.font = font }
    }
}

extension NSTableColumn {
    convenience init(_ id: String, title: String) {
        self.init(identifier: .init(id))
        headerCell = HeaderCell()
        self.title = title
    }
}

extension NSTableView {
    func configure(in scroll: NSScrollView, label: String) {
        style = .fullWidth
        columnAutoresizingStyle = .noColumnAutoresizing
        setAccessibilityLabel(label)
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        sizeHeader()
    }

    func sizeFileRows() {
        rowHeight = max(Preferences.shared.fontSize * 1.6, Preferences.shared.iconSize + 2)
    }

    /// Makes room for titles as large as the text below them. Needs the columns.
    func sizeHeader() {
        guard let headerView else { return }
        headerView.frame.size.height = max(ceil(Preferences.shared.fontSize * 1.8), tableColumns[0].headerCell.cellSize.height)
        headerView.needsDisplay = true
        enclosingScrollView?.tile()
    }

    func addFileColumn(_ column: TreePane.Column) {
        let item = NSTableColumn(column.rawValue, title: column.title)
        item.width = column.width
        item.isHidden = column.startsHidden
        item.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: column.startsAscending)
        if column.isNumber { item.headerCell.alignment = .right }
        addTableColumn(item)
    }

    func fileCell(_ column: TreePane.Column, _ node: NodeID, _ report: Report) -> NSView? {
        let tree = report.tree, i = Int(node)
        let cell = makeView(withIdentifier: column.id, owner: nil) as? TextCell ?? TextCell(column.id, hasImage: column == .name)
        let real = tree.nodes.contains(node), rootDisk = node == 0 && report.disk != nil
        let isFolder = real && tree.kind(node) == .directory
        let gap = report.gap(node)
        var image: NSImage?
        /// Blank for disk rows and folders never listed, and a minimum when anything below it was not.
        func count(_ value: @autoclosure () -> UInt32) -> String {
            guard isFolder, !["excluded", "unknown"].contains(tree.status(node)) else { return "" }
            let complete = tree.isComplete(node)
            return (complete.allocation || complete.logical ? "" : "≥ ") + value().formatted()
        }
        let text: String
        switch column {
        case .name:
            if let disk = report.disk, !real || rootDisk {
                let symbol = rootDisk ? "internaldrive" : disk.labels[i - Int(disk.first)].icon
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                text = report.name(node)
            } else {
                // A row that could not be measured says why, in words and with an icon of its own.
                image = gap?.icon ?? Icons.icon(node, in: tree)
                let notes = [Icons.isTrash(node, in: tree) ? "Trash" : nil, gap?.words, gap == nil && tree.isShared(node) ? "shared" : nil].compactMap { $0 }
                text = report.name(node) + (notes.isEmpty ? "" : " — " + notes.joined(separator: ", "))
            }
        case .percentage:
            text = report.unknownDisk || report.size(node) == nil ? "" : Format.percent(report.share(node, of: 0))
        case .physical:
            if real && tree.kind(node) == .symlink { text = "" }
            // A missing value is a blank, and every known one stays.
            else if real, report.physical(node) == nil { text = "" }
            else if report.disk?.layout.estimates[node] != nil { text = "≈ " + Format.size(report.physical(node)) }
            else { text = Format.size(report.physical(node), complete: !real || rootDisk || tree.isComplete(node).allocation) }
        case .logical:
            text = !real || tree.kind(node) == .symlink || tree.logicalSize(node) == nil ? ""
                : Format.size(tree.logicalSize(node), complete: tree.isComplete(node).logical)
        case .items: text = count(report.totals.files[i] + report.totals.folders[i])
        case .files: text = count(report.totals.files[i])
        case .folders: text = count(report.totals.folders[i])
        case .changed: text = real ? Format.date(report.totals.changed[i]) : ""
        case .owner: text = real ? tree.accountID(node).map(Owners.name) ?? "" : ""
        case .proportion: return nil
        }
        cell.show(text, image: image, alignment: column.isNumber ? .right : .left, dimmed: gap != nil && report.physical(node) == nil && tree.logicalSize(node) == nil)
        return cell
    }
}

extension NSTableView {
    /// Wide enough for the whole header with its sort arrow, and for the text in the rows on screen.
    func fittingWidth(ofColumn index: Int) -> CGFloat {
        let column = tableColumns[index], rows = rows(in: visibleRect)
        return (rows.lowerBound..<rows.upperBound).reduce(ceil(column.headerCell.cellSize.width) + 20) { widest, row in
            guard let cell = view(atColumn: index, row: row, makeIfNecessary: true) as? TextCell else { return widest }
            // What the column adds around a cell, such as the indent of a nested folder. An indent wider than the
            // column makes this width negative, and only `size` keeps the sign.
            return max(widest, ceil(cell.fittingSize.width + column.width - frameOfCell(atColumn: index, row: row).size.width))
        }
    }
}

/// A text cell with an optional icon, sized by the user's settings.
@MainActor final class TextCell: NSTableCellView {
    private let label = NSTextField(labelWithString: ""), icon = NSImageView()
    private let iconWidth: NSLayoutConstraint

    init(_ id: NSUserInterfaceItemIdentifier, hasImage: Bool = false) {
        iconWidth = icon.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: .zero)
        identifier = id
        label.lineBreakMode = .byTruncatingMiddle
        textField = label
        icon.imageScaling = .scaleProportionallyUpOrDown
        for view in [icon, label] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidth, icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: hasImage ? 4 : 0),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func show(_ text: String, image: NSImage? = nil, alignment: NSTextAlignment = .left, dimmed: Bool = false) {
        label.stringValue = text
        label.font = .monospacedDigitSystemFont(ofSize: Preferences.shared.fontSize, weight: .regular)
        label.alignment = alignment
        label.textColor = dimmed ? .secondaryLabelColor : .labelColor
        icon.image = image
        iconWidth.constant = image == nil ? 0 : Preferences.shared.iconSize
    }
}

/// One place to start: what it is, what it shows, and its own button at the end.
@MainActor final class StartCell: NSTableCellView {
    let button: NSButton

    init(_ start: TreePane.Start, target: AnyObject, action: Selector) {
        let row = start.row, size = Preferences.shared.fontSize
        button = NSButton(title: row.button, target: target, action: action)
        super.init(frame: .zero)
        button.tag = Int(start.rawValue)
        button.font = .systemFont(ofSize: 13)
        button.setAccessibilityLabel(row.button + ": " + row.title)
        let title = NSTextField(labelWithString: row.title), detail = NSTextField(labelWithString: row.detail)
        title.font = .systemFont(ofSize: size, weight: .semibold)
        detail.font = .systemFont(ofSize: size - 1)
        detail.textColor = .secondaryLabelColor
        textField = title
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 1.5 * size, weight: .regular).applying(.init(paletteColors: [row.color])))
        let icon = NSImageView(image: image ?? NSImage())
        for label in [title, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for view in [icon, text, button] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view); view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), icon.widthAnchor.constraint(equalToConstant: 2.4 * size),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), text.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8),
            // The buttons line up, so the three rows read as three choices of one kind.
            button.trailingAnchor.constraint(equalTo: trailingAnchor), button.widthAnchor.constraint(equalToConstant: 84),
        ])
    }
    required init?(coder: NSCoder) { nil }
}

@MainActor final class BarCell: NSView {
    private var parentShare = 0.0, totalShare = 0.0, depth = 0
    init(_ id: NSUserInterfaceItemIdentifier) { super.init(frame: .zero); identifier = id }
    required init?(coder: NSCoder) { nil }

    func show(parentShare: Double, totalShare: Double, depth: Int) {
        (self.parentShare, self.totalShare, self.depth) = (parentShare, totalShare, depth)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("\(Format.percent(parentShare)) of its folder, \(Format.percent(totalShare)) of the scan")
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        SizeBar.draw(in: bounds, parentShare: parentShare, totalShare: totalShare, depth: depth,
                     dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }
}
