// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Interface
import ScanCore
import Treemap
import UniformTypeIdentifiers

/// Values derived once from a finished scan, off the main thread.
struct Totals: Sendable {
    /// Per node: files and folders inside it, and the latest change anywhere inside it.
    let files: [UInt32], folders: [UInt32], changed: [UInt32]

    init(_ tree: Tree) {
        let count = tree.nodes.count
        var files = [UInt32](repeating: 0, count: count), folders = files, changed = files
        // A parent is always stored before its children.
        for node in tree.nodes.reversed() {
            let i = Int(node), kind = tree.kind(node)
            changed[i] = max(changed[i], tree.modified(node))
            guard let parent = tree.parent(of: node).map(Int.init) else { continue }
            files[parent] += files[i] + (kind == .file ? 1 : 0)
            folders[parent] += folders[i] + (kind == .directory ? 1 : 0)
            changed[parent] = max(changed[parent], changed[i])
        }
        (self.files, self.folders, self.changed) = (files, folders, changed)
    }
}

/// A row of the file type list or the owner list.
@MainActor protocol TotalRow: Sendable {
    var title: String { get }
    var summary: String { get }
    var files: Int { get }
    var bytes: UInt64 { get }
    var color: UInt32 { get }
    /// False when some file here has no known size.
    var isComplete: Bool { get }
}

/// What one account owns. macOS records the owner, not who installed something.
struct OwnerGroup: TotalRow {
    let account: UInt32, files: Int, bytes: UInt64, isComplete: Bool
    var title: String { Owners.name(account) }
    var summary: String { "" }
    var color: UInt32 { 0 }

    nonisolated static func list(_ accounts: [AccountTotal], metric: Metric) -> [OwnerGroup] {
        accounts.map { OwnerGroup(account: $0.id, files: $0.names, bytes: metric == .allocated ? $0.allocated : $0.logical,
                                  isComplete: metric == .allocated ? $0.completeA : $0.completeL) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.account < $1.account }
    }
}

@MainActor enum Owners {
    private static var names: [UInt32: String] = [0: "System", AccountTotal.unknown: "Unknown"]
    /// The full name from the account database, else the short name, else the number.
    static func name(_ id: UInt32) -> String {
        if let known = names[id] { return known }
        let entry = getpwuid(id)?.pointee
        let name = [entry?.pw_gecos, entry?.pw_name].lazy.compactMap { $0.map { String(cString: $0) } }.first { !$0.isEmpty } ?? String(id)
        names[id] = name
        return name
    }
    /// Whether different people own the home folders here. Reads only the owner of each folder in /Users.
    static let severalPeople = Set(((try? FileManager.default.contentsOfDirectory(atPath: "/Users")) ?? []).compactMap { name in
        var info = stat()
        return lstat("/Users/" + name, &info) == 0 && info.st_uid >= 501 ? info.st_uid : nil
    }).count > 1
    static var isShown: Bool { Preferences.shared.showsOwners ?? severalPeople }
    /// Accounts for people start at 501.
    static func isAnotherPerson(_ id: UInt32, than me: UInt32 = getuid()) -> Bool { id >= 501 && id != me }
}

/// One row of the file type list. Suffixes that differ only in case share a row.
struct TypeGroup: TotalRow {
    var suffix: String, files = 0, bytes: UInt64 = 0, color: UInt32 = 0, isComplete = true
    nonisolated var title: String { suffix.isEmpty ? "(none)" : "." + suffix }
    var summary: String {
        suffix.isEmpty ? "No extension" : UTType(filenameExtension: suffix)?.localizedDescription ?? "\(suffix.uppercased()) file"
    }
}

struct TypeTable: Sendable {
    var groups: [TypeGroup] = []
    /// Per entry of `tree.types`: its row in `groups`, and its color for the map.
    var row: [Int] = [], colors: [UInt32] = []

    init() {}
    init(_ tree: Tree, metric: Metric, palette: [UInt32]) {
        var found: [String: Int] = [:], unsorted: [TypeGroup] = [], member: [Int] = []
        for type in tree.types {
            let suffix = String(decoding: type.suffix, as: UTF8.self).lowercased()
            let index = found[suffix] ?? unsorted.count
            if index == unsorted.count { found[suffix] = index; unsorted.append(TypeGroup(suffix: suffix)) }
            unsorted[index].files += type.names
            unsorted[index].bytes &+= metric == .allocated ? type.allocated : type.logical
            if !(metric == .allocated ? type.completeA : type.completeL) { unsorted[index].isComplete = false }
            member.append(index)
        }
        let order = unsorted.indices.sorted {
            let (a, b) = (unsorted[$0], unsorted[$1])
            return a.bytes != b.bytes ? a.bytes > b.bytes : a.suffix < b.suffix
        }
        var rank = [Int](repeating: 0, count: unsorted.count)
        for (position, index) in order.enumerated() {
            rank[index] = position
            unsorted[index].color = palette[min(position, palette.count - 1)]
            groups.append(unsorted[index])
        }
        row = member.map { rank[$0] }
        colors = row.map { groups[$0].color }
    }
}

/// Reduces a tree to one account's files, and gives each remaining item's place in the full one.
typealias OwnerFilter = @Sendable (Tree, UInt32) -> (tree: Tree, original: [NodeID])

/// Why a row has no size, or not all of it. Each reason has its own words, icon and color,
/// so that what was left out by choice never reads like what cannot be read at all. The words claim no more than is known.
enum Gap: Sendable, Equatable {
    case virtual, volume, view, network, cloud, onlineOnly, blocked, locked, link, unverified, unreadable, stopped, unchecked, partly, incomplete

    var words: String {
        switch self {
        case .virtual: "virtual, uses no disk space"
        case .volume: "separate volume, skipped"
        case .view: "mounted view, skipped"
        case .network: "network disk, skipped"
        case .cloud: "cloud folder, skipped"
        case .onlineOnly: "online only, contents unavailable"
        case .blocked: "no access, blocked by macOS"
        case .locked: "no access, permissions"
        case .link: "reached through a link, skipped"
        case .unverified: "could not verify folder, skipped"
        case .unreadable: "could not be read"
        case .stopped: "scan stopped before this was read"
        case .unchecked: "could not be checked"
        case .partly: "only partly read"
        case .incomplete: "details missing"
        }
    }
    private var look: (symbol: String, color: NSColor) {
        switch self {
        case .virtual: ("cube.transparent", .systemGray)
        case .volume: ("externaldrive", .systemTeal)
        case .view: ("rectangle.on.rectangle", .systemTeal)
        case .network: ("network", .systemTeal)
        case .cloud: ("icloud", .systemBlue)
        case .onlineOnly: ("icloud.and.arrow.down", .systemBlue)
        case .blocked: ("lock.fill", .systemRed)
        case .locked: ("lock.fill", .systemOrange)
        case .link: ("arrowshape.turn.up.right", .systemGray)
        case .unverified: ("questionmark.diamond", .systemYellow)
        case .unreadable: ("exclamationmark.triangle.fill", .systemYellow)
        case .stopped: ("stop.circle", .systemGray)
        case .unchecked: ("questionmark.circle", .systemGray)
        case .partly: ("folder.badge.questionmark", .systemYellow)
        case .incomplete: ("exclamationmark.circle", .systemYellow)
        }
    }
    @MainActor private static var icons: [Gap: NSImage] = [:]
    @MainActor var icon: NSImage? {
        if let known = Self.icons[self] { return known }
        let image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: words)?.withSymbolConfiguration(.init(paletteColors: [look.color]))
        Self.icons[self] = image
        return image
    }

    /// What kind of place another file system is. Only those macOS makes up out of nothing are called virtual.
    static func place(type: String, isLocal: Bool) -> Gap {
        ["devfs", "autofs", "fdesc", "procfs", "volfs"].contains(type) ? .virtual : type == "nullfs" ? .view : isLocal ? .volume : .network
    }

    /// What the scan noted about each folder itself. Notes about single items inside it say nothing about the folder.
    static func find(in tree: Tree) -> [NodeID: Gap] {
        var found: [NodeID: Gap] = [:], mounts: [String: Gap]?
        for event in tree.events where event.name.isEmpty && event.stage != .entry {
            guard let node = event.node, found[node] == nil, tree.nodes.contains(node) else { continue }
            found[node] = switch event.code {
            case .cancelled: .stopped
            case .volumeExcluded:
                {
                    if mounts == nil { mounts = Self.mounts() }
                    return mounts?[tree.path(node)] ?? .volume
                }()
            case .cloudExcluded: .cloud
            case .datalessDir: .onlineOnly
            // "Not permitted" comes from macOS itself: a privacy setting, system protection or security software.
            case .denied: event.errno == EPERM ? .blocked : .locked
            case .selectedLink: .link
            case .unsafeScope: .unverified
            default: .unreadable
            }
        }
        return found
    }

    /// The table macOS already holds. Nothing on any disk is touched, and nothing is waited for.
    private static func mounts() -> [String: Gap] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        var found: [String: Gap] = [:]
        func text<T>(_ field: inout T) -> String { withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        for var mount in UnsafeBufferPointer(start: list, count: Int(max(0, count))) {
            found[text(&mount.f_mntonname)] = place(type: text(&mount.f_fstypename), isLocal: mount.f_flags & UInt32(MNT_LOCAL) != 0)
        }
        return found
    }
}

/// Everything the three panes share about one finished scan.
struct Report: Sendable {
    let tree: Tree, totals: Totals
    var metric: Metric, types: TypeTable

    let administrator: Bool
    private let gaps: [NodeID: Gap]
    /// Why this row has no size or only part of one. The lists and the status line ask here, so they always agree.
    func gap(_ node: NodeID) -> Gap? {
        guard tree.nodes.contains(node) else { return nil }
        // A file is never listed. What it can lack is a detail, such as one of its sizes.
        if tree.kind(node) != .directory && tree.kind(node) != .unknown {
            let complete = tree.isComplete(node)
            return tree.status(node) != "ok" || tree.kind(node) == .file && !(complete.allocation && complete.logical) ? .incomplete : nil
        }
        switch tree.status(node) {
        case "ok": return nil
        // Listed in part, so it has a size, which is a minimum.
        case "partial": return tree.isUnfinished(node) ? .stopped : .partly
        // Never listed. Without a note of its own, a stop explains it, or nothing does.
        default: return gaps[node] ?? (tree.isUnfinished(node) ? .stopped : .unchecked)
        }
    }
    private(set) var deniedAccess: Bool
    private(set) var space: StartupSpace?
    private var container: Disk?

    init(_ tree: Tree, metric: Metric, palette: [UInt32], administrator: Bool = false, findsBlocked: Bool = true, readSpace: ((UInt64?) -> StartupSpace)? = nil) {
        self.administrator = administrator
        deniedAccess = administrator && tree.eventCounts[.denied] != nil && tree.events.contains {
            $0.code == .denied && $0.stage != .entry && $0.name.isEmpty && $0.node.map { tree.kind($0) == .directory } == true
        }
        if tree.rootPath == "/", !tree.isEmpty {
            let measured = tree.allocation(0) ?? (tree.entryCount == 0 ? 0 : nil)
            space = readSpace?(measured) ?? StartupSpace(measured: measured, plist: nil, root: "", writable: "")
            container = space?.disk(for: tree)
        }
        (self.tree, self.metric) = (tree, metric)
        gaps = Gap.find(in: tree)
        totals = Totals(tree)
        types = TypeTable(tree, metric: metric, palette: palette)
        if findsBlocked { blockedFolders = findBlocked() }
    }

    /// The full scan behind a report that shows one person's files. A folder may hold more than is shown here,
    /// so everything that acts on an item goes through `original` and `fullTree`.
    struct Whole: Sendable { let account: UInt32, tree: Tree, totals: Totals, original: [NodeID] }
    private(set) var whole: Whole?

    init(_ full: Report, onlyOwnedBy account: UInt32, palette: [UInt32], filter: OwnerFilter) {
        let (tree, original) = filter(full.tree, account)
        // The paths come from the full scan, so they are found once it is known.
        self.init(tree, metric: full.metric, palette: palette, administrator: full.administrator, findsBlocked: false)
        deniedAccess = full.deniedAccess
        space = full.space
        whole = Whole(account: account, tree: full.tree, totals: full.totals, original: original)
        blockedFolders = findBlocked()
    }
    var fullTree: Tree { whole?.tree ?? tree }
    func original(_ node: NodeID) -> NodeID { whole?.original[Int(node)] ?? node }
    func hidesPart(of node: NodeID) -> Bool {
        guard let whole else { return false }
        // Counted here because the totals leave out links and special files.
        func size(_ root: NodeID, _ tree: Tree) -> Int {
            var pending = [root], count = 0
            while let next = pending.popLast() {
                count += 1
                pending.append(contentsOf: tree.children(of: next))
            }
            return count
        }
        return size(node, tree) != size(original(node), whole.tree)
    }

    var owners: [OwnerGroup] { OwnerGroup.list(tree.accounts, metric: metric) }
    /// New figures from macOS for the same scan.
    mutating func update(_ fresh: StartupSpace) {
        space = fresh
        container = whole == nil ? fresh.disk(for: tree) : nil
    }

    struct BlockedFolders {
        struct Row: Identifiable {
            let id: NodeID
            let path: String
            let reason: Gap
        }
        let rows: [Row]
        let incomplete: Bool
    }

    /// Found once, with the report, which is made away from the main thread.
    private(set) var blockedFolders = BlockedFolders(rows: [], incomplete: false)
    private func findBlocked() -> BlockedFolders {
        let rows = gaps.compactMap { node, reason -> BlockedFolders.Row? in
            guard reason == .blocked || reason == .locked, tree.kind(node) == .directory else { return nil }
            return .init(id: node, path: fullTree.path(original(node)), reason: reason)
        }.sorted { $0.path < $1.path }
        let recorded = tree.events.count { $0.code == .denied }
        return BlockedFolders(rows: rows, incomplete: tree.state == .cancelled || recorded < tree.eventCounts[.denied, default: 0])
    }

    var showsDisk: Bool { space != nil && whole == nil && metric == .allocated }
    var disk: Disk? { showsDisk ? container : nil }
    var unknownDisk: Bool { showsDisk && disk == nil }

    @MainActor func name(_ node: NodeID) -> String {
        if node == 0, let space {
            if let whole { return "Owned by " + Owners.name(whole.account) }
            return disk == nil ? "Measured files" : space.name
        }
        if let disk, node >= disk.first { return disk.labels[Int(node - disk.first)].name }
        return tree.displayName(node)
    }

    func parent(_ node: NodeID) -> NodeID? {
        if let disk, node >= disk.first { return disk.layout.rows[Int(node - disk.first)].parent }
        return tree.parent(of: node)
    }

    func physical(_ node: NodeID) -> UInt64? {
        if let disk {
            if node == 0 { return disk.capacity }
            if node >= disk.first { return disk.layout.rows[Int(node - disk.first)].bytes }
            if let estimate = disk.layout.estimates[node] { return estimate }
        }
        return tree.allocation(node)
    }

    func size(_ node: NodeID) -> UInt64? { metric == .allocated ? physical(node) : tree.logicalSize(node) }

    func share(_ node: NodeID, of whole: NodeID) -> Double {
        guard let part = size(node) else { return 0 }
        // Inside an estimated top-level folder the relative weights are still the measured ones.
        if let disk, !disk.layout.estimates.isEmpty, node != 0, node < disk.first {
            if whole != 0 {
                guard let parent = tree.allocation(whole), parent > 0 else { return 0 }
                return Double(part) / Double(parent)
            }
            if tree.parent(of: node) != 0 { return Double(part) * disk.scale / Double(disk.capacity) }
        }
        guard let total = size(whole), total > 0 else { return 0 }
        return Double(part) / Double(total)
    }

    /// Ancestors from the root down, without the node itself.
    func ancestors(of node: NodeID) -> [NodeID] {
        Array(sequence(first: node) { parent($0) }.dropFirst()).reversed()
    }
}

/// Finds items of one scan in a later one by path.
@MainActor final class Places {
    private let old: Tree, new: Tree
    private var found: [NodeID: NodeID] = [0: 0], names: [NodeID: [String: NodeID]] = [:]
    init(from old: Tree, to new: Tree) { (self.old, self.new) = (old, new) }

    subscript(node: NodeID) -> NodeID? {
        if let known = found[node] { return known }
        guard old.nodes.contains(node), let parent = old.parent(of: node).flatMap({ self[$0] }) else { return nil }
        if names[parent] == nil { names[parent] = Dictionary(new.children(of: parent).map { (new.displayName($0), $0) }) { first, _ in first } }
        let match = names[parent]![old.displayName(node)]
        found[node] = match
        return match
    }
}

@MainActor enum Format {
    private static let bytes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
    static func size(_ value: UInt64?, complete: Bool = true) -> String {
        value.map { (complete ? "" : "≥ ") + bytes.string(fromByteCount: Int64(clamping: $0)) } ?? "unknown"
    }
    static func percent(_ share: Double) -> String { share.formatted(.percent.precision(.fractionLength(1))) }
    static func date(_ seconds: UInt32) -> String { seconds == 0 ? "" : dates.string(from: Date(timeIntervalSince1970: Double(seconds))) }
}

/// Generic icons by type. Never asks for a specific file's icon, which could read or download it.
@MainActor enum Icons {
    private static var cache: [String: NSImage] = [:]
    /// The folder macOS keeps deleted items in: one in each home folder and one at the top of other disks.
    static func isTrash(_ node: NodeID, in tree: Tree) -> Bool {
        // The scanned folder shows its whole path, so the last part is what counts.
        tree.kind(node) == .directory && [".trash", ".trashes"].contains(tree.path(node).pathParts.last?.lowercased() ?? "")
    }
    private static let trash = NSImage(systemSymbolName: "trash.fill", accessibilityDescription: "Trash")?
        .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))

    static func icon(_ node: NodeID, in tree: Tree) -> NSImage {
        if isTrash(node, in: tree), let trash { return trash }
        return icon(tree.kind(node), named: tree.displayName(node))
    }
    static func icon(_ kind: Kind, named name: String) -> NSImage {
        let suffix = (name as NSString).pathExtension.lowercased()
        let isPackage = kind == .directory && ["app", "bundle", "framework", "photoslibrary", "plugin"].contains(suffix)
        let key = switch kind { case .directory: isPackage ? "package." + suffix : "folder"; case .symlink: "link"; case .file: "file." + suffix; default: "other" }
        if let known = cache[key] { return known }
        let type: UTType = switch kind {
        case .directory: isPackage ? UTType(filenameExtension: suffix, conformingTo: .package) ?? .package : .folder
        case .symlink: .symbolicLink
        case .file: UTType(filenameExtension: suffix) ?? .data
        default: .item
        }
        let image = NSWorkspace.shared.icon(for: type)
        cache[key] = image
        return image
    }
}
