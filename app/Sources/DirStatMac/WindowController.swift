// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Interface
import ScanCore
import SwiftUI
import Synchronization
import Trash
import class ScanCore.Scanner
import struct ScanCore.Progress
import Treemap

/// The main window. Holds the one selection, zoom level and highlighted type that all three panes follow.
@MainActor final class WindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, NSMenuDelegate, NSToolbarDelegate {
    var files: TreePane { lists.tree }
    let lists = Lists(), totals = TotalsPane(), map = MapView(frame: .zero), advice = FactPane()
    var types: TypePane { totals.types }
    let status = NSTextField(labelWithString: "")
    let spaceButton = NSButton(title: "", target: nil, action: #selector(toggleDisk))
    /// The second view of a whole-disk scan. It takes the place of the panes while it shows.
    let page = NSHostingView(rootView: DiskPage())
    var isDiskShown: Bool { !page.isHidden }
    private var openings = 0, section = DiskPage.Section.top, marked: Part?
    private var scanned: Date?, spaceRead: Date?
    /// The files last selected in the tree that shows. Selecting a part of the disk does not replace them.
    /// Numbers mean other files in another tree, so they never outlive theirs.
    private var chosenFiles: [NodeID] = []
    private let panes = NSSplitView(), upper = NSSplitView()
    private let defaults: UserDefaults
    let preview = Preview()
    private lazy var collapseSpace = spaceButton.widthAnchor.constraint(equalToConstant: 0)
    /// Shown across the top when macOS keeps the scan out of folders in this account's own home.
    private(set) lazy var blocked = Bar("exclamationmark.triangle.fill", "Caution", .systemOrange, fill: .systemYellow.withAlphaComponent(0.25), [blockedText, blockedButton])
    let blockedText = NSTextField(wrappingLabelWithString: "")
    private(set) lazy var blockedButton = NSButton(title: "Open Privacy Settings…", target: self, action: #selector(openPrivacy))
    static let administratorTitle = "Scan as Administrator (show all users’ files)"
    /// Shown across the top for as long as the app can act as administrator.
    private(set) lazy var modeBar: Bar = {
        let text = NSTextField(labelWithString: "Administrator Mode")
        text.font = .boldSystemFont(ofSize: 13)
        let note = NSTextField(labelWithString: "Everyone’s files, no more questions")
        note.font = .systemFont(ofSize: 12)
        modeOff.font = note.font
        note.lineBreakMode = .byTruncatingTail
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        note.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for label in [text, note] { label.textColor = .white }
        let bar = Bar("person.2.badge.key.fill", nil, .white, fill: Bar.administrator, [text, modeHelp, note, modeOff])
        // Light buttons on the dark band, also in light mode.
        bar.appearance = NSAppearance(named: .darkAqua)
        return bar
    }()
    private(set) lazy var modeHelp: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(explainMode))
        button.bezelStyle = .helpButton
        button.controlSize = .small
        button.setAccessibilityLabel("What administrator mode means")
        return button
    }()
    private(set) lazy var modeOff = NSButton(title: "Turn Off", target: self, action: #selector(leaveMode))
    /// What the panes show: the full scan, or one person's part of it.
    private(set) var report: Report? {
        didSet {
            if report?.tree !== oldValue?.tree { chosenFiles = [] }
            updateStart()
        }
    }
    private(set) var zoom: NodeID = 0
    var full: Report? {
        didSet {
            // The figures shown with a new scan may be the last reading's. The time shows once they are read again.
            if full?.tree !== oldValue?.tree { (scanned, spaceRead) = (Date(), nil) }
            updateStart()
        }
    }
    private(set) var account: UInt32?
    var ownerFilter: OwnerFilter = { let part = $0.owned(by: $1); return (part.tree, part.original) }
    private(set) var scanner: Scanner? { didSet { updateStart() } }
    private(set) var path: String?, isPaused = false, isStopped = false
    private var scanID = 0
    private var filtering: Task<Void, Never>?
    var home = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? ""

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "DirStatMac"
        window.minSize = NSSize(width: 640, height: 520)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("Main")
        buildPanes(in: window)
        let toolbar = NSToolbar(identifier: "Main")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        connectPanes()
        window.focusOrder = { [weak self] in
            guard let self, !panes.isHidden else { return self.map { [$0.page] } ?? [] }
            return [lists.field, lists.active, types.table, totals.owners.table, map].filter { !$0.isHiddenOrHasHiddenAncestor }
        }
        observePreferences()
    }
    required init?(coder: NSCoder) { nil }

    /// WinDirStat's arrangement: files at upper left, types at upper right, map below.
    private func buildPanes(in window: NSWindow) {
        let main = panes
        upper.isVertical = true
        for split in [upper, main] { split.dividerStyle = .thin }
        upper.addArrangedSubview(lists.view)
        upper.addArrangedSubview(totals.view)
        main.addArrangedSubview(upper)
        main.addArrangedSubview(map)

        status.lineBreakMode = .byTruncatingMiddle
        status.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spaceButton.target = self
        spaceButton.controlSize = .small
        // A filled button with a picture, so that it reads as a button and not as more status text.
        spaceButton.bezelStyle = .push
        spaceButton.bezelColor = .controlAccentColor
        spaceButton.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        spaceButton.imagePosition = .imageLeading
        spaceButton.isHidden = true
        // The status text takes the spare width.
        spaceButton.setContentHuggingPriority(.required, for: .horizontal)
        let content = window.contentView!
        blockedText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Long folder names never take the window. The whole text is in the tooltip.
        (blockedText.maximumNumberOfLines, blockedText.lineBreakMode) = (3, .byTruncatingTail)
        // Hidden bars take no room, and with none of them the panes start at the top.
        let bars = NSStackView(views: [modeBar, blocked])
        bars.orientation = .vertical
        bars.spacing = 0
        (modeBar.isHidden, blocked.isHidden) = (true, true)
        let none = bars.heightAnchor.constraint(equalToConstant: 0)
        none.priority = .init(600)
        // The page takes the room the panes have. Its own contents never size the window.
        page.sizingOptions = []
        page.isHidden = true
        for view in [bars, main, page, status, spaceButton] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            bars.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor), bars.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bars.trailingAnchor.constraint(equalTo: content.trailingAnchor), none,
            modeBar.widthAnchor.constraint(equalTo: bars.widthAnchor), blocked.widthAnchor.constraint(equalTo: bars.widthAnchor),
            main.topAnchor.constraint(equalTo: bars.bottomAnchor), main.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            main.trailingAnchor.constraint(equalTo: content.trailingAnchor), main.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -5),
            page.topAnchor.constraint(equalTo: main.topAnchor), page.bottomAnchor.constraint(equalTo: main.bottomAnchor),
            page.leadingAnchor.constraint(equalTo: main.leadingAnchor), page.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8), status.trailingAnchor.constraint(equalTo: spaceButton.leadingAnchor),
            spaceButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            spaceButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8), collapseSpace,
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),
        ])
        for (view, width, height) in [(lists.view, 330, 160), (totals.view, 160, 120), (map, 220, 100)] as [(NSView, CGFloat, CGFloat)] {
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
        }
        window.layoutIfNeeded()
        main.setPosition(main.bounds.height * 0.5, ofDividerAt: 0)
        upper.setPosition(upper.bounds.width * 0.75, ofDividerAt: 0)
        // Naming a split view restores its saved layout, and saves every later one. Doing it earlier would save an unsized window.
        for split in [upper, main] {
            if defaults.bool(forKey: hiddenKey(split)) { split.arrangedSubviews[1].isHidden = true }
            else { split.autosaveName = split === main ? "Main" : "Upper" }
        }
        updateStart()
    }

    private func hiddenKey(_ split: NSSplitView) -> String { split === panes ? "HideMap" : "HideTypes" }

    private func setHidden(_ hidden: Bool, _ split: NSSplitView) {
        let key = hiddenKey(split) + "Fraction"
        let last = split === panes ? map : totals.view
        guard last.isHidden != hidden else { return }
        window?.layoutIfNeeded()
        let size = split.isVertical ? split.bounds.width : split.bounds.height
        if hidden {
            let first = split.arrangedSubviews[0].frame
            if size > 0 { defaults.set((split.isVertical ? first.width : first.height) / size, forKey: key) }
            split.autosaveName = nil
            last.isHidden = true
        } else {
            last.isHidden = false
            split.autosaveName = split === panes ? "Main" : "Upper"
            window?.layoutIfNeeded()
            split.setPosition(size * defaults.double(forKey: key), ofDividerAt: 0)
        }
        window?.layoutIfNeeded()
        window?.recalculateKeyViewLoop()
    }

    @objc func toggleTypes(_ sender: Any?) { toggle(upper) }
    @objc func toggleMap(_ sender: Any?) { toggle(panes) }
    private func toggle(_ split: NSSplitView) {
        let key = hiddenKey(split), hide = !defaults.bool(forKey: key)
        defaults.set(hide, forKey: key)
        setHidden(hide, split)
        if hide && !panes.isHidden { window?.makeFirstResponder(lists.active) }
    }

    @objc func allFiles(_ sender: Any?) { showFiles(); lists.choose(.all) }
    @objc func largestFiles(_ sender: Any?) { showFiles(); lists.choose(.largest) }
    @objc func search(_ sender: Any?) { showFiles(); lists.choose(.search) }
    @objc func showInTree(_ sender: Any?) { lists.choose(.all, selecting: targets) }
    @objc func enclosing(_ sender: Any?) {
        if let parent = targets.first.flatMap({ report?.parent($0) }) { lists.choose(.all, selecting: [parent]) }
    }

    /// With nothing to show and nothing running, the list offers the scans to start with.
    private func updateStart() {
        let isEmpty = report == nil && full == nil && scanner == nil && session == nil
        guard files.isStart != isEmpty else { return }
        files.isStart = isEmpty
        if isEmpty && status.stringValue.isEmpty { status.stringValue = Self.welcome }
        else if !isEmpty && status.stringValue == Self.welcome { status.stringValue = "" }
        window?.makeFirstResponder(files.outline)
    }
    private static let welcome = "Scanning never changes your files or downloads anything from the cloud."

    private func connectPanes() {
        lists.onSelect = { [weak self] nodes in self?.selected(nodes) }
        files.onStart = { [weak self] in
            switch $0 { case .disk: self?.scanDisk(nil); case .administrator: self?.scanEveryone(nil); case .folder: self?.chooseFolder(nil) }
        }
        lists.owners.target = self
        lists.owners.action = #selector(toggleOwners)
        totals.onChoose = { [weak self] account in self?.filter(by: account) }
        types.onSelect = { [weak self] group in self?.map.highlight(group) }
        map.onOpen = { [weak self] id in self?.lists.choose(.all, selecting: [id]) }
        files.onActivate = { [weak self] row in self?.openDisk(at: row, fromList: true) }
        map.onSelect = { [weak self] node, extending in
            guard let self else { return }
            // A part of the disk is no file to select. Its details are on the Disk page.
            if report?.disk?.part(node) != nil { return openDisk(at: node, fromList: false) }
            if lists.mode == .all { files.reveal(node, extending: extending) }
            else if let row = lists.rows.firstIndex(of: node) {
                let table = lists.table
                if extending && table.isRowSelected(row) { table.deselectRow(row) }
                else { table.selectRowIndexes([row], byExtendingSelection: extending) }
                table.scrollRowToVisible(row)
            } else { lists.choose(.all, selecting: (extending ? lists.selected : []) + [node]) }
        }
        map.onHover = { [weak self] node in self?.describe(node) }
        map.onZoomIn = { [weak self] node in self?.zoomIn(toward: node) }
        map.onZoomOut = { [weak self] in self?.zoomOut(nil) }
        for view in [files.outline, lists.table, map] as [NSView] { view.menu = contextMenu() }
    }

    // MARK: Scanning

    var connection = ScanConnection.live
    private var session: ScanSession? { didSet { updateStart() } }
    var busy: Bool { scanner != nil || session != nil || trashSheet != nil }

    let administrator = AdministratorMode()
    /// What the bar says is what counts. If the copy running as administrator is gone, the next job asks for the password again.
    private var isAdministrator: Bool { !modeBar.isHidden }
    private var refreshesAsAdministrator = false
    /// The bar follows whether that copy is really there.
    private func updateMode() {
        modeBar.isHidden = !administrator.isOn
        window?.toolbar?.validateVisibleItems()
    }
    @objc func leaveMode(_ sender: Any?) {
        // Work under way keeps its own connection and ends first.
        guard !busy else { return NSSound.beep() }
        administrator.turnOff()
        updateMode()
    }
    @objc func explainMode() {
        advice.present("Administrator Mode", "On until you turn it off or quit", [
            Fact(.caution, "Everyone’s files are visible", "Names, sizes, owners and dates in other people’s private folders show here. File contents are not read."),
            Fact(.caution, "Deleting asks nothing", "Move to Trash moves the item at once, whoever owns it. Only for system locations and whole home folders does it show the warnings first. Before You Delete still shows them for anything."),
            Fact(.note, "It goes to your Trash", "You can get it back until you empty the Trash. If macOS protects an item even from an administrator, DirStatMac says so."),
            Fact(.note, "Cloud folders are skipped", "A scan in this mode leaves out standard cloud storage folders. Choose Scan From Here on one to measure it."),
        ], beside: modeHelp.bounds, of: modeHelp)
    }

    @objc func scanEveryone(_ sender: Any?) { administer("/") }

    /// Scans a folder as administrator, or reads one folder of the results again. The password is asked for only the first time.
    private func administer(_ root: String, refreshing folder: NodeID? = nil) {
        guard !busy else { return }
        let session = ScanSession(), connection = connection, metric = metric, palette = palette, administrator = administrator
        let old = folder == nil ? nil : full?.tree
        let order = folder.flatMap { folder in old.map { Relay.Order(refreshing: folder, in: $0) } } ?? Relay.Order(root)
        filling = nil
        refreshesAsAdministrator = folder != nil
        self.session = session
        scanID += 1
        let id = scanID
        isPaused = false
        isStopped = false
        status.stringValue = administrator.isOn ? "" : "Waiting for your password…"
        window?.toolbar?.validateVisibleItems()
        let scan = prepare(root, refreshing: folder != nil)
        Thread.detachNewThread { [weak self] in
            do {
                let tree = try administrator.run(.scan, session, connection, authorized: {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        updateMode()
                        guard id == scanID, self.session != nil else { return }
                        if folder == nil {
                            filtering?.cancel()
                            earlier = (report, full)
                            full = nil
                            show(nil)
                        }
                        begin(scan)
                    }
                }, exchange: { try connection.receive($0, order, scan.record) })
                guard tree.rootPath == order.path, !tree.isEmpty, tree.state == .complete || tree.state == .partial else {
                    throw ScanSession.Failure.connection
                }
                // Never trade what was known for less.
                let isUsable = old.map { !tree.losesDetail(from: $0) } ?? true
                let result = isUsable ? Report(tree, metric: metric, palette: palette, administrator: true, readSpace: { connection.readSpace($0, false) }) : nil
                Task { @MainActor [weak self] in
                    guard let self, id == scanID else { return }
                    self.session = nil
                    updateMode()
                    if folder == nil {
                        path = root
                        window?.title = root == "/" ? "Everyone’s Files" : root
                        // Who owns what is the point of this scan. The checkbox can still turn it off.
                        if !Owners.isShown { Preferences.shared.showsOwners = true }
                    }
                    finished(tree, result, id, refreshing: folder != nil)
                    if folder == nil { fillIn() }
                }
            } catch {
                let message = switch error {
                case ScanSession.Failure.declined: "Scan cancelled."
                case ScanSession.Failure.launch: "Couldn’t start the scan."
                case ScanSession.Failure.timeout: "The scan didn’t start in time."
                default: "Couldn’t get the scan results."
                }
                Task { @MainActor [weak self] in self?.endAdministering(message, id, refreshing: folder != nil) }
            }
        }
    }

    private func endAdministering(_ message: String, _ id: Int, refreshing: Bool) {
        updateMode()
        guard id == scanID else { return }
        session = nil
        endProgress()
        if refreshing { isStale = true }
        if let earlier {
            full = earlier.full
            show(earlier.report)
            self.earlier = nil
            // The scan may have interrupted a person filter that was still being prepared.
            applyFilter()
        }
        status.stringValue = message + (report == nil ? "" : " Showing earlier results.")
        window?.toolbar?.validateVisibleItems()
    }

    @objc func clearScan(_ sender: Any?) {
        guard trashSheet?.isMoving != true else { return }
        scanID += 1
        scanner?.stop()
        scanner = nil
        session?.stop()
        session = nil
        if let sheet = trashSheet {
            trashSheet = nil
            sheet.close()
        }
        isPaused = false
        isStopped = false
        endProgress()
        earlier = nil
        history.removeAll()
        account = nil
        filtering?.cancel()
        filling = nil
        full = nil
        isStale = false
        path = nil
        show(nil)
        window?.title = "DirStatMac"
        status.stringValue = ""
        window?.toolbar?.validateVisibleItems()
    }

    @objc func scanDisk(_ sender: Any?) { if !busy { scan("/") } }

    @objc func chooseFolder(_ sender: Any?) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.prompt = "Scan"
        panel.message = "Choose a folder or disk to measure. DirStatMac only reads sizes and never changes your files."
        panel.beginSheetModal(for: window!) { [weak self] answer in
            if answer == .OK, let url = panel.url { self?.scan(url.path) }
        }
    }

    func scan(_ path: String) {
        guard session == nil else { return }
        // In administrator mode everything is read as administrator.
        if isAdministrator { return administer("/" + path.pathParts.filter { $0 != "." }.joined(separator: "/")) }
        self.path = path
        filtering?.cancel()
        filling = nil
        full = nil
        show(nil)
        window?.title = path
        run(path, refreshing: false) { [home] in $0.scan(path, home: home, progress: $1) }
    }

    // MARK: Trash

    /// This account's Trash, measured on its own so that it shows whatever was scanned. Nothing is read until the app says where it is.
    private var trashPath: String?, trashRead = 0, isMeasuringTrash = false, trashIsDue = false
    private var trashFacts: (title: String, facts: [Fact]) = ("", [])
    /// Under the Trash button in the toolbar. Empty until the app says where the Trash is.
    private(set) var trashTitle = "" { didSet { trashItem?.label = trashTitle } }
    private weak var trashItem: NSToolbarItem?
    /// Readings finished so far.
    private(set) var trashReadings = 0
    private lazy var trashScanner = Scanner(workers: 2)
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// A disk that does not answer is given up on.
    var trashLimit = Duration.seconds(20)

    func watchTrash(_ path: String) {
        trashPath = path
        measureTrash()
    }

    /// Reads sizes only, like any scan. One reading at a time, and a request during one is answered by one more afterwards.
    private func measureTrash() {
        guard let path = trashPath else { return }
        if isMeasuringTrash { return trashIsDue = true }
        isMeasuringTrash = true
        // Finder is in reach before the first size is known.
        if trashTitle.isEmpty { setTrash("measuring…", "Measuring…", nil) }
        trashRead += 1
        let id = trashRead, scanner = trashScanner, home = home
        Task { [weak self, trashLimit] in
            try? await Task.sleep(for: trashLimit)
            if let self, id == trashRead, isMeasuringTrash { scanner.cancel() }
        }
        Thread.detachNewThread { [weak self] in
            let tree = scanner.scan(path, home: home)
            Task { @MainActor [weak self] in self?.measuredTrash(tree) }
        }
    }

    private func measuredTrash(_ tree: Tree) {
        isMeasuringTrash = false
        trashReadings += 1
        // Refused at the Trash itself. One item in it that can't be read only makes the size a minimum.
        let isDenied = tree.events.contains { $0.code == .denied && ($0.node ?? 0) == 0 && $0.name.isEmpty }
        let inside = tree.isEmpty ? [] : Array(tree.children(of: 0)), isComplete = tree.state == .complete
        // No folder yet means nothing was ever put there. Finder keeps a note of its own in it.
        let isBare = tree.isEmpty ? tree.events.first?.code == .vanished
            : isComplete && inside.allSatisfy { tree.kind($0) == .file && tree.displayName($0) == ".DS_Store" }
        let bytes = tree.isEmpty || tree.state == .cancelled || tree.state == .failed ? nil : tree.allocation(0)
        if isDenied {
            setTrash("can’t look", "Size unknown", Fact(.caution, "macOS doesn’t let DirStatMac look",
                "Turn on DirStatMac in System Settings → Privacy & Security → Full Disk Access, then reopen it."))
        } else if isBare {
            setTrash("empty", "Empty", nil)
        } else if let bytes {
            let size = Format.size(bytes, complete: isComplete && tree.isComplete(0).allocation), items = tree.entryCount
            setTrash(size, "\(isComplete ? "" : "At least ")\(items.formatted()) \(items == 1 ? "item" : "items"), using \(size)",
                      Fact(.note, "Emptying may free this space", "Empty the Trash in Finder. A file that also has a name outside the Trash keeps its space. DirStatMac never empties it."))
        } else {
            setTrash("couldn’t read", "Size unknown", Fact(.caution, "Couldn’t read the Trash", "It took too long or could not be read just now. Open it in Finder to see what it holds."))
        }
        if trashIsDue {
            trashIsDue = false
            measureTrash()
        }
    }

    private func setTrash(_ short: String, _ title: String, _ fact: Fact?) {
        trashTitle = "Trash: " + short
        trashFacts = (title, (fact.map { [$0] } ?? []) + [Fact(.note, "Only this account on this disk",
            "Other disks, other accounts and iCloud Drive keep a Trash of their own. Those are not counted here.")])
        window?.toolbar?.validateVisibleItems()
        advice.update("Trash", trashFacts.title, trashFacts.facts)
    }

    @objc func showTrash() {
        guard let path = trashPath else { return }
        advice.present("Trash", trashFacts.title, trashFacts.facts, under: trashItem, or: status,
                       action: ("Open Trash in Finder", { [weak self] in self?.advice.close(); self?.open(URL(filePath: path, directoryHint: .isDirectory)) }))
    }
    func windowDidBecomeKey(_ notification: Notification) {
        measureTrash()
        refreshSpace()
    }

    /// Free space changes without a scan, for instance when the Trash is emptied. The rows that come from macOS's own
    /// figures follow it. What the scan measured stays as it was.
    private var spaceReading = 0
    func refreshSpace() {
        guard !busy, let full, let space = full.space else { return }
        spaceReading += 1
        if isDiskShown { refreshImages() }
        let read = connection.readSpace, tree = full.tree, reading = spaceReading
        Task.detached { [weak self] in
            let fresh = read(space.measured, true)
            await self?.spaceChanged(to: fresh, from: space, for: tree, reading: reading)
        }
    }
    private func spaceChanged(to fresh: StartupSpace, from old: StartupSpace, for tree: Tree, reading: Int) {
        // Only the newest reading counts, whichever comes back first.
        guard reading == spaceReading, !busy, full?.tree === tree else { return }
        spaceRead = Date()
        // Any figure counts, not only those that change the wording.
        guard fresh != old else { return updateSpace() }
        full?.update(fresh)
        guard var report, report.fullTree === tree else { return }
        // The rows for parts of the disk are numbered in order, and a part can come or go.
        let before = report.disk, selection = lists.selected
        report.update(fresh)
        self.report = report
        updateSpace()
        lists.show(report)
        if lists.mode == .all, selection.contains(where: { before?.part($0) != nil }) {
            files.restore(selection.compactMap { row in before?.part(row).map { report.disk?.row($0) } ?? row })
        }
        map.show(report, zoom: zoom)
        selected(lists.selected)
    }

    private(set) var trashSheet: TrashSheet?
    var makeTrash: () -> Trash = { Trash() }
    /// Moves what this account may not, through a copy of the app running as administrator.
    lazy var elevate: TrashSheet.Elevated? = {
        // A stop can come before the request has begun, and must still count.
        let current = Mutex<(session: ScanSession?, isStopped: Bool)>((nil, false)), connection = connection, administrator = administrator
        return (run: { items in
            let session = ScanSession()
            let isStopped = current.withLock { state in
                state.session = session
                defer { state.isStopped = false }
                return state.isStopped
            }
            defer { current.withLock { $0.session = nil } }
            if isStopped { return nil }
            do {
                let replies = try administrator.run(.trash, session, connection) { AdminTrash.ask(items, over: $0) }
                return AdminTrash.outcomes(items, replies, failure: "")
            } catch ScanSession.Failure.declined {
                return nil
            } catch {
                return AdminTrash.outcomes(items, nil, failure: "Couldn’t start as administrator, so nothing was moved.")
            }
        }, stop: {
            current.withLock { state -> ScanSession? in
                if state.session == nil { state.isStopped = true }
                return state.session
            }?.finishUp()
        })
    }()

    /// Always goes through Before You Delete, except in administrator mode.
    @objc func moveToTrash(_ sender: Any?) {
        guard canTrash, let report, let window else { return }
        advice.close()
        preview.stop()
        let sheet = TrashSheet(targets, in: report, home: home, trash: makeTrash(), elevated: elevate, isAdministrator: isAdministrator) { [weak self] in self?.trashed($0) }
        frozen = nil
        trashSheet = sheet
        window.beginSheet(sheet.window)
        window.toolbar?.validateVisibleItems()
    }
    private var canTrash: Bool { !busy && isCurrent && !targets.isEmpty && !(window?.firstResponder is NSTextView) }

    /// Reads the smallest folder that held everything that was moved or had changed.
    private func trashed(_ outcomes: [TrashOutcome]) {
        guard let sheet = trashSheet else { return }
        trashSheet = nil
        // A password given for the move turned the mode on.
        updateMode()
        measureTrash()
        window?.toolbar?.validateVisibleItems()
        guard let tree = full?.tree else { return }
        let parents = sheet.needsUpdate ? sheet.originals.compactMap(tree.parent) : outcomes.compactMap {
            // A failed move may still have changed the folder.
            if case .notTried = $0 { nil } else { tree.parent(of: $0.item.node) }
        }
        guard var folder = parents.first else { return }
        func holds(_ node: NodeID) -> Bool { sequence(first: node, next: tree.parent).contains(folder) }
        while !parents.allSatisfy(holds), let up = tree.parent(of: folder) { folder = up }
        refresh(original: folder)
    }

    // MARK: Filling in after Scan as Administrator

    /// Paths still to be read as this account. Nil when nothing is being filled in.
    private(set) var filling: [String]?
    private var isFillingHome = false

    /// Without Full Disk Access, macOS can keep even an administrator out of this account's own folders.
    /// What it was refused in this account's own home, the app reads again itself. First the whole home folder,
    /// which is one pass. Where that would lose something only the administrator could see, the usual folders one by one.
    func fillIn() {
        guard let tree = full?.tree, full?.administrator == true, !Self.blockedFolders(in: tree, home: home).privacy.isEmpty else { return }
        filling = [home] + ["Desktop", "Documents", "Downloads", ".Trash"].map { home + "/" + $0 }
        updateBlocked()
        nextFill()
    }

    private func nextFill() {
        while let path = filling?.first, let tree = full?.tree, !busy {
            filling?.removeFirst()
            // Step by step from the scanned folder, which need not be the top of the disk.
            let parts = path.pathParts, top = tree.rootPath.pathParts
            var node: NodeID? = parts.starts(with: top) ? 0 : nil
            for part in parts.dropFirst(top.count) { node = node.flatMap { folder in tree.children(of: folder).first { tree.rawName($0).elementsEqual(part.utf8) } } }
            guard let node, tree.kind(node) == .directory else { continue }
            let isNeeded = path == home ? !Self.blockedFolders(in: tree, home: home).privacy.isEmpty : tree.status(node) != "ok"
            if isNeeded {
                isFillingHome = path == home
                return refresh(original: node, asSelf: true)
            }
        }
        if filling?.isEmpty == true {
            filling = nil
            updateBlocked()
            describe(nil)
        }
    }

    /// Reads one folder again. The old results stay in use until the new ones are ready.
    func refresh(_ folder: NodeID) {
        guard !busy, let report, !report.administrator || isAdministrator, report.tree.nodes.contains(folder), isCurrent else { return }
        refresh(original: report.original(folder))
    }

    private func refresh(original folder: NodeID, asSelf: Bool = false) {
        guard !busy, let full else { return }
        let tree = full.tree
        // What an administrator read is read again as one, as long as that needs no password.
        if !asSelf && full.administrator && isAdministrator { return administer(tree.path(folder), refreshing: folder) }
        run(tree.path(folder), refreshing: true) { [home] in $0.refresh(folder, in: tree, home: home, progress: $1) }
    }

    private func run(_ root: String, refreshing: Bool, _ work: @escaping @Sendable (Scanner, @escaping (Progress) -> Void) -> Tree) {
        scanner?.stop()
        scanID += 1
        // Cloud folders are part of a normal scan: what they hold on this disk, never what is only online.
        // Results from Scan as Administrator leave them out, and so does every later reading of those results.
        let id = scanID, scanner = Scanner(workers: Preferences.shared.workers, entersCloud: !(refreshing && full?.administrator == true))
        (self.scanner, isPaused, isStopped) = (scanner, false, false)
        window?.toolbar?.validateVisibleItems()
        let scan = prepare(root, refreshing: refreshing)
        begin(scan)
        // Only a folder can be read again after Scan as Administrator, and only as this account.
        let metric = metric, palette = palette, everyone = refreshing && full?.administrator == true ? full?.tree : nil
        // A scan blocks its thread, so it gets one of its own.
        Thread.detachNewThread { [weak self] in
            let tree = work(scanner, scan.record)
            // A stopped scan still shows what it found, but never replaces complete results.
            let isUsable = !tree.isEmpty && !(refreshing && (tree.state == .cancelled || tree.state == .failed))
                // Never trade what an administrator could read for less.
                && everyone.map { !tree.losesDetail(from: $0) } ?? true
            // The scan does not wait for the snapshots to be sized again. A new reading follows once it is shown.
            let report = isUsable ? Report(tree, metric: metric, palette: palette, administrator: everyone != nil, readSpace: { StartupSpace.read(measured: $0, fresh: false) }) : nil
            Task { @MainActor [weak self] in self?.finished(tree, report, id, refreshing: refreshing) }
        }
    }

    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private var history: [String: Int] = [:]
    private var earlier: (report: Report?, full: Report?)?
    private var ticking: Task<Void, Never>?
    private(set) var progress: ScanProgress?
    private(set) var block: ProgressBlock?

    // Start reading usage before launching the worker or asking for a password.
    private func prepare(_ root: String, refreshing: Bool) -> ScanProgress {
        let scan = ScanProgress(root, refreshing: refreshing, previous: history[root] ?? 0)
        if scan.disk {
            let read = connection.readSpace
            Task.detached { [weak self] in
                let space = read(nil, true)
                await self?.received(space, for: scan)
            }
        }
        return scan
    }

    private func begin(_ scan: ScanProgress) {
        endProgress()
        showFiles()
        progress = scan
        scan.start(at: now())
        if !scan.refreshing { setHidden(false, panes); files.scanning(scan, paused: false) }
        updateProgress()
        ticking = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.updateProgress()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func received(_ space: StartupSpace, for scan: ScanProgress) {
        scan.space = space
        guard progress === scan else { return }
        if !scan.refreshing { files.scanning(scan, paused: isPaused) }
        updateProgress()
    }

    func updateProgress() {
        guard let progress else { return }
        let time = now()
        progress.sample(at: time, paused: isPaused)
        files.updateLive()
        if progress.ready(at: time) {
            if block == nil { block = ProgressBlock(in: map) }
            block?.show(progress, paused: isPaused)
            status.stringValue = ""
        } else {
            status.stringValue = progress.refreshing ? progress.title + "  ·  " + progress.details : ""
        }
    }

    private func endProgress() {
        ticking?.cancel()
        ticking = nil
        block?.remove()
        block = nil
        if let progress, !progress.refreshing { files.show(nil); setHidden(defaults.bool(forKey: hiddenKey(panes)), panes) }
        progress = nil
        isPaused = false
    }

    private func finished(_ tree: Tree, _ report: Report?, _ id: Int, refreshing: Bool) {
        guard id == scanID else { return }
        scanner = nil
        earlier = nil
        if let progress, !progress.disk, !isStopped, tree.state == .complete || tree.state == .partial {
            history[progress.path] = refreshing ? progress.count : max(0, tree.nodes.count - 1)
        }
        endProgress()
        window?.toolbar?.validateVisibleItems()
        // A stop can arrive just before the scan starts or just after it ends, and still counts for a refresh.
        guard let report, !(refreshing && isStopped) else {
            // A reading that would not add anything is skipped quietly, and the next one is tried.
            if filling != nil {
                // Stopped: nothing more is read, and the bar says what is still missing.
                if isStopped { filling = [] }
                status.stringValue = ""
                return nextFill()
            }
            // A folder that was not read again may still show what has been moved.
            if refreshing { isStale = true }
            if refreshing && !isStopped && full?.administrator == true {
                return status.stringValue = "The list is out of date, because part of it could not be read again. Choose Rescan."
            }
            let event = tree.events.first
            let reason = switch isStopped ? .cancelled : event?.code {
            case .selectedLink: "its path goes through a link. Choose the real folder instead."
            case .cloudExcluded: "it leads into a cloud folder. Choose that cloud folder itself to scan it."
            case .datalessDir: "it exists only online."
            case .denied: "macOS did not allow access."
            case .cancelled: "it was stopped."
            case .changed: "it changed or was replaced. Rescan instead."
            default: event?.errno.map { String(cString: strerror($0)) } ?? "it could not be read safely."
            }
            return status.stringValue = refreshing ? "Not refreshed, showing the earlier results: \(reason)" : "Not scanned: \(reason)"
        }
        full = report
        // Only a whole scan settles it. A refresh of another folder leaves the first as it was.
        if !refreshing { isStale = false }
        if let account, !tree.accounts.contains(where: { $0.id == account && $0.names > 0 }) { self.account = nil }
        applyFilter()
        // The whole home folder was read, so its folders need no turn of their own.
        if isFillingHome { (filling, isFillingHome) = ([], false) }
        nextFill()
        refreshSpace()
    }

    // MARK: Filter by person

    func filter(by account: UInt32?) {
        guard account != self.account else { return }
        self.account = account
        totals.mark(account)
        applyFilter()
    }

    /// The panes keep what they show until the filtered tree is ready.
    private func applyFilter() {
        filtering?.cancel()
        guard let full else { return }
        guard let account else { return present(full) }
        if !busy { status.stringValue = "Finding files owned by \(Owners.name(account))…" }
        let palette = palette, filter = ownerFilter
        filtering = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let report = await Task.detached(priority: .userInitiated) { Report(full, onlyOwnedBy: account, palette: palette, filter: filter) }.value
            guard !Task.isCancelled, let self, self.account == account, self.full?.tree === full.tree else { return }
            present(report)
        }
    }

    private func present(_ report: Report) {
        show(report, places: self.report.map { Places(from: $0.tree, to: report.tree) })
        // The metric may have changed in the meantime.
        preferencesChanged()
    }
    /// False for a moment after a refresh or another choice of person, while the panes still show what was there before.
    private var isCurrent: Bool { report != nil && report?.fullTree === full?.tree && report?.whole?.account == account }

    @objc func rescan(_ sender: Any?) {
        guard !busy, let path else { return }
        if full?.administrator == true { administer(path) } else { scan(path) }
    }
    @objc func stopScan(_ sender: Any?) {
        guard scanner != nil || session != nil else { return }
        isStopped = true
        scanner?.stop()
        if let session {
            scanID += 1
            session.stop()
            endAdministering("Scan stopped.", scanID, refreshing: refreshesAsAdministrator)
        } else {
            endProgress()
            status.stringValue = "Stopping…"
            window?.toolbar?.validateVisibleItems()
        }
    }
    @objc func togglePause(_ sender: Any?) {
        guard let scanner, !isStopped else { return }
        isPaused.toggle()
        if isPaused { scanner.pause() } else { scanner.resume() }
        if let progress, !progress.refreshing { files.scanning(progress, paused: isPaused) }
        updateProgress()
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: Shared state

    private var metric: Metric { Preferences.shared.usesLogicalSize ? .logical : .allocated }
    private var palette: [UInt32] { Preferences.shared.palette.flatMap { $0.isEmpty ? nil : $0 } ?? Treemap.palette }

    // MARK: Files and Disk

    private var hasDisk: Bool { report?.showsDisk == true }

    /// The attached disk images, read when the Disk page opens and again with macOS's figures while it shows.
    var readImages: @Sendable () -> DiskImages? = DiskImages.read
    private var images: DiskImages??
    private var imageReading = 0
    private func refreshImages() {
        imageReading += 1
        let read = readImages, reading = imageReading
        Task.detached { [weak self] in
            let found = read()
            await self?.imagesRead(found, reading)
        }
    }
    private func imagesRead(_ found: DiskImages?, _ reading: Int) {
        guard reading == imageReading else { return }
        images = .some(found)
        if isDiskShown { updateSpace() }
    }
    var disk: DiskDetails? {
        guard let report, report.showsDisk, let space = report.space else { return nil }
        return DiskDetails(space: space, folders: report.blockedFolders, administrator: report.administrator, denied: report.deniedAccess,
                           stopped: report.tree.state == .cancelled, scanned: scanned, read: spaceRead, images: images)
    }

    @objc func toggleDisk(_ sender: Any?) { if isDiskShown { showFiles() } else { showDisk() } }

    /// Opens the Disk page at the part a row or a tile stands for.
    private func openDisk(at row: NodeID, fromList: Bool) {
        guard let part = report?.disk?.part(row) else { return }
        // The click selected the row. The files chosen before stay chosen.
        if fromList { files.restore(chosenFiles.filter { report?.tree.nodes.contains($0) == true }) }
        showDisk(DiskPage.Section(part), marking: part)
    }

    func showDisk(_ section: DiskPage.Section = .top, marking part: Part? = nil) {
        guard !busy, hasDisk else { return }
        advice.close()
        preview.stop()
        (self.section, marked, openings) = (section, part, openings + 1)
        (page.isHidden, panes.isHidden) = (false, true)
        refreshImages()
        updateSpace()
        window?.makeFirstResponder(page)
        window?.toolbar?.validateVisibleItems()
    }

    /// Back to the lists and the map, as they were left.
    func showFiles() {
        guard isDiskShown else { return }
        (page.isHidden, panes.isHidden) = (true, false)
        page.rootView = DiskPage()
        updateSpace()
        window?.makeFirstResponder(lists.active)
        window?.toolbar?.validateVisibleItems()
        describe(nil)
    }

    func show(_ report: Report?, places: Places? = nil) {
        // After a refresh or a new filter the map stays where it was, or goes to the nearest folder that still has a size.
        let shown = self.report?.ancestors(of: zoom) ?? []
        zoom = (shown + [zoom]).last { places?[$0].flatMap { report?.size($0) } ?? 0 > 0 }.flatMap { places?[$0] } ?? 0
        preview.stop()
        self.report = report
        // A menu that is still open was about the earlier rows. It must not act on new ones.
        if frozen != nil { frozen = [] }
        updateSpace()
        updateBlocked()
        lists.show(report, places: places)
        totals.show(report, full: full, account: account)
        map.select(lists.selected)
        map.highlight(nil)
        map.show(report, zoom: zoom)
        advice.close()
        describe(nil)
    }

    /// The folders at the top of `home` that this account was refused at. Refusals deeper down are left to the rows themselves.
    /// macOS answers "not permitted" for its privacy settings and "permission denied" for a folder's own permissions.
    static func blockedFolders(in tree: Tree, home: String) -> (privacy: [String], locked: [String]) {
        var found: (privacy: [String], locked: [String]) = ([], [])
        let base = home.pathParts, data = "/System/Volumes/Data".pathParts
        for event in tree.events where event.code == .denied && event.name.isEmpty {
            guard let node = event.node, tree.kind(node) == .directory else { continue }
            // The same home has a second path through the Data volume.
            var path = tree.path(node).pathParts[...]
            if path.starts(with: data) { path = path.dropFirst(data.count) }
            guard !base.isEmpty, path.count == base.count + 1, path.starts(with: base) else { continue }
            let name = path.last! == ".Trash" ? "the Trash" : String(path.last!)
            if (found.privacy + found.locked).contains(name) { continue }
            if event.errno == EPERM { found.privacy.append(name) } else { found.locked.append(name) }
        }
        return found
    }

    /// Each kind of refusal gets its own advice.
    static func blockedText(_ found: (privacy: [String], locked: [String])) -> String {
        func list(_ names: [String]) -> String {
            (names.prefix(3) + (names.count > 3 ? ["\(names.count - 3) more"] : [])).formatted(.list(type: .and))
        }
        var parts = [String]()
        if !found.privacy.isEmpty {
            parts.append("macOS is keeping DirStatMac out of \(list(found.privacy)) in your home folder. Turn on Full Disk Access for DirStatMac, reopen it and scan again. If it is already on, remove DirStatMac from that list and add it again.")
        }
        if !found.locked.isEmpty {
            parts.append("Your account can’t open \(list(found.locked)) in your home folder. Check the permissions in Finder with Get Info.")
        }
        return parts.joined(separator: " ")
    }

    private func updateBlocked() {
        // Not while this account's folders are still being filled in, nor while looking at another person's files.
        let isOwn = filling == nil && report.map { $0.whole.map { $0.account == getuid() } ?? true } ?? false
        let found = isOwn ? Self.blockedFolders(in: report!.fullTree, home: home) : (privacy: [], locked: [])
        let isClear = found.privacy.isEmpty && found.locked.isEmpty
        blocked.isHidden = isClear
        blockedText.stringValue = Self.blockedText(found)
        blockedText.toolTip = blockedText.stringValue
        blockedButton.isHidden = found.privacy.isEmpty
    }
    @objc private func openPrivacy() { open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!) }

    private func updateSpace() {
        spaceButton.isHidden = report?.showsDisk != true
        collapseSpace.isActive = spaceButton.isHidden
        guard let report, let space = report.space, hasDisk else { return showFiles() }
        if isDiskShown, let disk {
            page.rootView = DiskPage(details: disk, section: section, marked: marked, opening: openings, back: { [weak self] in self?.showFiles() }, openDiskUtility: {
                NSWorkspace.shared.open(URL(filePath: "/System/Applications/Utilities/Disk Utility.app", directoryHint: .isDirectory))
            })
        }
        spaceButton.title = isDiskShown ? "Back to Files" : "Disk: " + (report.unknownDisk ? "Unaccounted Space: unknown size" : space.title)
        spaceButton.toolTip = isDiskShown ? nil : "Snapshots, other volumes, free space and what is unaccounted for"
    }

    private func selected(_ nodes: [NodeID]) {
        preview.stop()
        map.highlight(nil)
        map.select(nodes)
        let type = report.flatMap { report in
            nodes.lazy.filter(report.tree.nodes.contains).compactMap(report.tree.typeIndex).first.map { report.types.row[$0] }
        }
        types.select(type)
        advice.close()
        // Nothing selected is a choice too. Only a part of the disk leaves the earlier files chosen.
        if let report, nodes.allSatisfy(report.tree.nodes.contains) { chosenFiles = nodes }
        describe(nil)
        window?.toolbar?.validateVisibleItems()
    }

    /// The status line shows the hovered item, or else the selection, or else the whole scan.
    /// After a folder could not be read again. Stays in the status line until the next whole scan.
    private var isStale = false

    private func describe(_ hovered: NodeID?) {
        guard !busy, let report else { return }
        let tree = report.tree, chosen = lists.selected
        let filter = (isStale ? "List out of date, choose Rescan  —  " : "") + (report.whole.map { "Only files owned by \(Owners.name($0.account))  —  " } ?? "")
        if hovered == nil && chosen.count > 1 { return status.stringValue = filter + "\(chosen.count) items selected" }
        let node = hovered ?? chosen.first ?? 0
        if node == 0, report.showsDisk, let space = report.space {
            var text = Format.size(space.measured) + " measured"
            if let disk = report.disk, let difference = space.difference {
                text = Format.size(disk.capacity) + " disk   ·   " + text
                text += "   ·   " + (space.held > 0 ? Format.size(space.held) + " in snapshots   ·   " : "")
                text += (difference < 0 ? "scan exceeds use by " + Format.size(difference.magnitude) : Format.size(UInt64(difference)) + " unaccounted for") + "   ·   " + Format.size(disk.free) + " free"
                if difference < 0 { text += "   ·   Folder shares are estimates" }
            } else { text += "   ·   Unaccounted Space: unknown size" }
            if tree.state == .cancelled { text += ". Stopped early." }
            if report.deniedAccess { text += " Some folders were blocked." }
            return status.stringValue = filter + text
        }
        if !tree.nodes.contains(node) {
            let hint = hovered == nil ? "Press Return for details." : "Click for details."
            return status.stringValue = filter + report.name(node) + " — " + Format.size(report.size(node)) + "   ·   " + hint
        }
        let complete = tree.isComplete(node)
        let size = report.metric == .allocated ? Format.size(tree.allocation(node), complete: complete.allocation)
                                               : Format.size(tree.logicalSize(node), complete: complete.logical)
        // A row without a size says why instead.
        let gap = report.gap(node), known = report.metric == .allocated ? tree.allocation(node) : tree.logicalSize(node)
        var text = filter + "\(report.fullTree.path(report.original(node)))  —  " + (known == nil ? gap?.words ?? size : size + (gap.map { ", " + $0.words } ?? ""))
        if Owners.isShown, let owner = tree.accountID(node), Owners.isAnotherPerson(owner) { text += ", owned by \(Owners.name(owner))" }
        if node == 0 {
            let missed = report.fullTree.eventCounts.values.reduce(0, +)
            text += ", \(tree.fileCount.formatted()) files"
            if report.fullTree.state == .cancelled { text += ". Stopped early." }
            else if missed > 0 { text += ". \(missed.formatted()) \(missed == 1 ? "issue" : "issues") while reading. The rows say where." }
        }
        if node == 0 && report.deniedAccess { text += " macOS blocked some folders even with administrator permission." }
        status.stringValue = text
    }

    private func observePreferences() {
        withObservationTracking {
            let p = Preferences.shared
            _ = (p.fontSize, p.iconSize, p.theme, p.usesLogicalSize, p.palette, p.showsOwners)
        } onChange: { [weak self] in
            Task { @MainActor in self?.preferencesChanged(); self?.observePreferences() }
        }
        applyTheme()
    }

    private func applyTheme() {
        NSApp.appearance = switch Preferences.shared.theme { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
    }

    private func preferencesChanged() {
        applyTheme()
        for table in [lists.tree.outline, lists.table, totals.types.table, totals.owners.table] { table.sizeHeader() }
        if totals.choice.isHidden == Owners.isShown {
            totals.showOwners(Owners.isShown)
            lists.showOwners(Owners.isShown)
            if !Owners.isShown { filter(by: nil) }
        }
        full?.metric = metric
        guard var report else { return files.isStart ? files.reloadStart() : () }
        report.metric = metric
        report.types = TypeTable(report.tree, metric: metric, palette: palette)
        preview.stop()
        self.report = report
        updateSpace()
        lists.show(report)
        totals.show(report, full: full, account: account)
        map.show(report, zoom: zoom)
        selected(lists.selected)
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: Zoom

    /// Goes one folder down toward the item, as WinDirStat does.
    private func zoomIn(toward node: NodeID) {
        guard let report else { return }
        guard report.tree.nodes.contains(node) else { return }
        let path = report.ancestors(of: node) + (report.tree.kind(node) == .directory ? [node] : [])
        guard let here = path.firstIndex(of: zoom), here + 1 < path.count else { return }
        setZoom(path[here + 1])
    }
    private func setZoom(_ node: NodeID) {
        guard let report, (report.size(node) ?? 0) > 0 else { return }
        zoom = node
        map.show(report, zoom: node)
        window?.toolbar?.validateVisibleItems()
    }
    @objc func zoomIn(_ sender: Any?) { if let node = targets.first { zoomIn(toward: node) } }
    @objc func zoomOut(_ sender: Any?) { if let parent = report?.tree.parent(of: zoom) { setZoom(parent) } }
    @objc func resetZoom(_ sender: Any?) { setZoom(0) }

    @objc func toggleOwners(_ sender: Any?) { Preferences.shared.showsOwners = !Owners.isShown }

    @objc func showAdvice(_ sender: Any?) {
        let nodes = targets
        guard let report, let first = nodes.first else { return }
        let view = lists.active
        let rect: NSRect
        if lists.mode == .all { rect = files.show(first) }
        else if let row = lists.rows.firstIndex(of: first) {
            view.scrollRowToVisible(row)
            rect = view.rect(ofRow: row).intersection(view.visibleRect)
        } else { return }
        advice.show(nodes, in: report, home: home, beside: rect, of: view)
    }

    // MARK: Actions on items

    /// What a shortcut menu was opened on. The list may be sorted again while the menu is open.
    private var frozen: [NodeID]?
    func menuWillOpen(_ menu: NSMenu) { frozen = lists.targets }
    func menuDidClose(_ menu: NSMenu) {
        // The chosen command runs just after this.
        DispatchQueue.main.async { [weak self] in self?.frozen = nil }
    }

    private var targets: [NodeID] {
        let nodes = frozen ?? lists.targets
        guard !isDiskShown, let report, nodes.allSatisfy(report.tree.nodes.contains) else { return [] }
        return nodes
    }
    func urls(_ nodes: [NodeID]) -> [URL] {
        guard let report, nodes.allSatisfy(report.tree.nodes.contains) else { return [] }
        return nodes.map { URL(filePath: report.fullTree.path(report.original($0)), directoryHint: .inferFromPath) }
    }

    @objc func previewSelection(_ sender: Any?) {
        guard let report, canPreview else { return }
        preview.toggle(report, targets)
    }
    var canPreview: Bool {
        guard let report, !busy, !(window?.firstResponder is NSTextView) else { return false }
        return report.canPreview(targets)
    }

    private var canShare: Bool { report?.administrator == false && !targets.isEmpty }
    var reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    var copyPaths: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
    @objc func revealInFinder(_ sender: Any?) {
        if canShare { reveal(urls(targets)) }
    }
    /// On the Disk page the same key copies the text that is selected there.
    private var copiesText: Bool { isDiskShown && NSApp.target(forAction: #selector(NSText.copy(_:)), to: nil, from: nil) != nil }
    @objc func copyPath(_ sender: Any?) {
        if isDiskShown { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender); return }
        if let editor = lists.field.currentEditor(), lists.table.clickedRow < 0 { return editor.copy(sender) }
        guard canShare else { return }
        copyPaths(urls(targets).map { $0.path(percentEncoded: false) }.joined(separator: "\n"))
    }
    @objc func zoomToItem(_ sender: Any?) {
        if let folder = targetFolder { setZoom(folder) }
    }
    @objc func refreshFolder(_ sender: Any?) { if let folder = targetFolder { refresh(folder) } }
    /// A whole scan of just this folder. Works on a skipped one too, such as another disk or a cloud folder.
    @objc func scanFromHere(_ sender: Any?) { if canScanFromHere, let report { scan(report.fullTree.path(report.original(targets[0]))) } }
    private var canScanFromHere: Bool { !busy && targets.count == 1 && report?.tree.kind(targets[0]) == .directory }
    /// The first target, or the folder that holds it.
    private var targetFolder: NodeID? {
        guard let node = targets.first, let tree = report?.tree else { return nil }
        return tree.kind(node) == .directory ? node : tree.parent(of: node)
    }
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        for (title, action) in [("Scan From Here", #selector(scanFromHere)), ("Before You Delete…", #selector(showAdvice)), ("Reveal in Finder", #selector(revealInFinder)), ("Copy Path", #selector(copyPath)),
                                ("Quick Look", #selector(previewSelection)), ("Move to Trash…", #selector(moveToTrash)), ("Show in All Files", #selector(showInTree)), ("Select Enclosing Folder", #selector(enclosing)),
                                ("Zoom Map to This Folder", #selector(zoomToItem)), ("Refresh This Folder", #selector(refreshFolder))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }

    private func isEnabled(_ action: Selector?) -> Bool {
        // The Disk page has no files to act on.
        if isDiskShown, [#selector(zoomOut), #selector(resetZoom), #selector(toggleMap), #selector(toggleTypes), #selector(toggleOwners)].contains(action) { return false }
        if isDiskShown, action == #selector(copyPath) { return copiesText }
        return switch action {
        case #selector(toggleDisk): !busy && hasDisk
        case #selector(allFiles), #selector(largestFiles), #selector(search): report != nil
        case #selector(showTrash): trashPath != nil
        case #selector(showInTree): lists.mode != .all && !targets.isEmpty
        case #selector(enclosing): targets.first.flatMap { report?.parent($0) } != nil
        case #selector(previewSelection): canPreview
        case #selector(moveToTrash): canTrash
        case #selector(toggleMap): progress?.refreshing != false
        case #selector(chooseFolder), #selector(scanEveryone): !busy
        case #selector(scanFromHere): canScanFromHere
        case #selector(clearScan): trashSheet == nil && (report != nil || busy || path != nil)
        case #selector(rescan): path != nil && !busy
        case #selector(stopScan): scanner != nil || session != nil
        case #selector(togglePause): scanner != nil && !isStopped
        case #selector(zoomOut), #selector(resetZoom): report != nil && zoom != 0
        case #selector(zoomIn(_:)): !targets.isEmpty
        case #selector(refreshFolder): !busy && report.map { !$0.administrator || isAdministrator } == true && isCurrent && targetFolder.map { !report!.fullTree.isExcluded(report!.original($0)) } ?? false
        case #selector(revealInFinder): canShare
        case #selector(copyPath): lists.field.currentEditor() != nil || canShare
        case #selector(showAdvice), #selector(zoomToItem): report != nil && !targets.isEmpty
        default: true
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(togglePause) { item.title = isPaused ? "Resume Scan" : "Pause Scan" }
        if item.action == #selector(toggleOwners) { item.state = Owners.isShown ? .on : .off }
        if item.action == #selector(toggleMap) { item.state = map.isHidden ? .off : .on }
        if item.action == #selector(toggleDisk) { item.state = isDiskShown ? .on : .off }
        if item.action == #selector(copyPath) { item.title = isDiskShown ? "Copy" : "Copy Path" }
        if item.action == #selector(toggleTypes) { item.state = totals.view.isHidden ? .off : .on }
        if let index = [#selector(allFiles), #selector(largestFiles), #selector(search)].firstIndex(where: { $0 == item.action }) {
            item.state = lists.mode.rawValue == index && item.keyEquivalent != "f" && !isDiskShown ? .on : .off
        }
        return isEnabled(item.action)
    }

    // MARK: Toolbar

    private static let buttons: [(id: String, symbol: String, action: Selector)] = [
        ("Open", "folder", #selector(chooseFolder)), ("Rescan", "arrow.clockwise", #selector(rescan)),
        ("Pause", "playpause", #selector(togglePause)), ("Stop", "stop.fill", #selector(stopScan)),
        ("Zoom In", "plus.magnifyingglass", #selector(zoomIn(_:))), ("Zoom Out", "minus.magnifyingglass", #selector(zoomOut)),
        ("Before You Delete", "questionmark.circle", #selector(showAdvice)), ("Reveal", "arrow.right.circle", #selector(revealInFinder)),
        ("Disk", "internaldrive", #selector(toggleDisk)), ("Trash", "trash", #selector(showTrash)),
    ]
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.buttons.map { .init($0.id) } + [.space, .flexibleSpace] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.buttons.map { .init($0.id) } }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        guard let button = Self.buttons.first(where: { $0.id == id.rawValue }) else { return nil }
        let item = ActionItem(itemIdentifier: id)
        item.label = button.id
        item.toolTip = button.id
        if button.action == #selector(showTrash) {
            trashItem = item
            // The last button is the first to go when the window is narrow. This one stays.
            item.visibilityPriority = .high
            if !trashTitle.isEmpty { item.label = trashTitle }
            item.toolTip = "How much your Trash holds"
        }
        if button.action == #selector(toggleDisk) { item.toolTip = "The whole disk: snapshots, other volumes, free space and what is unaccounted for" }
        item.image = NSImage(systemSymbolName: button.symbol, accessibilityDescription: button.id)
        item.target = self
        item.action = button.action
        item.isBordered = true
        item.isOn = { [weak self] in self?.isEnabled(button.action) ?? false }
        return item
    }

    func windowWillClose(_ notification: Notification) {
        clearScan(nil)
        administrator.turnOff()
        updateMode()
    }
}

/// A colored band across the top of the window: a symbol, then what it says and offers.
@MainActor final class Bar: NSView {
    /// Dark enough for white text in light and dark mode alike.
    static let administrator = NSColor(srgbRed: 0.44, green: 0.18, blue: 0.66, alpha: 1)
    private let fill: NSColor

    init(_ symbol: String, _ spoken: String?, _ color: NSColor, fill: NSColor, _ views: [NSView]) {
        self.fill = fill
        super.init(frame: .zero)
        let sign = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: spoken)!)
        sign.contentTintColor = color
        let row = NSStackView(views: [sign] + views)
        for view in [sign] + views where view is NSImageView || view is NSButton { view.setContentHuggingPriority(.required, for: .horizontal) }
        row.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.topAnchor.constraint(equalTo: topAnchor, constant: 6), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
                                     row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)]
            // Nothing squeezes a bar: whatever it says is there in full.
            + views.map { $0.heightAnchor.constraint(lessThanOrEqualTo: row.heightAnchor) })
        for view in views { view.setContentCompressionResistancePriority(.required, for: .vertical) }
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
    }
}

@MainActor private final class ActionItem: NSToolbarItem {
    var isOn: (() -> Bool)?
    override func validate() { isEnabled = isOn?() ?? false }
}

/// Keep Tab between the visible panes even when macOS skips controls in its default key loop.
@MainActor private final class MainWindow: NSWindow {
    var focusOrder: (() -> [NSView])?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .option, .control]),
           let views = focusOrder?(), let current = views.firstIndex(where: {
               $0 === firstResponder || ($0 as? NSSearchField)?.currentEditor() === firstResponder
           }) {
            let step = event.modifierFlags.contains(.shift) ? -1 : 1
            makeFirstResponder(views[(current + step + views.count) % views.count])
        } else { super.sendEvent(event) }
    }
}
