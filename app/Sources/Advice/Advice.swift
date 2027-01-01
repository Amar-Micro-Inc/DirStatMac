// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import ScanCore

/// One thing to know before deleting the selected items.
public struct Fact: Sendable, Equatable {
    /// `stop`: macOS or an app depends on it. `caution`: data or space may not behave as expected. `note`: useful to know.
    public enum Level: Int, Sendable, Comparable {
        case stop, caution, note
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    public let level: Level, title: String, detail: String
    public init(_ level: Level, _ title: String, _ detail: String) { (self.level, self.title, self.detail) = (level, title, detail) }
}

/// What the scan can tell about deleting `nodes`, most serious first. Reads only the finished tree, never the disk.
/// Can take a moment for a very large selection, so keep it off the main thread.
public func facts(about nodes: [NodeID], in tree: Tree, home: String, account: UInt32 = getuid(), limit: Int = 50_000) -> [Fact] {
    guard !nodes.isEmpty else { return [] }
    let deadline = ContinuousClock.now + .milliseconds(300)
    var causes = Set<Cause>(), nestedApp: String?
    let user = components(home)

    // Check ownership for every selection, even if the budget runs out.
    for node in nodes where tree.nodes.contains(node) {
        if tree.containsOtherAccount(node, than: account) { causes.insert(.otherAccount) }
        if tree.containsSystemOwner(node) { causes.insert(.systemOwner) }
    }

    // Selected items come first and share the budget with the folders inside them.
    // It bounds the work spent on details that ScanCore doesn't total per directory.
    var queue = Array(nodes.prefix(limit))
    if nodes.count > limit { causes.insert(.limited) }
    var index = 0, remaining = limit - queue.count
    while index < queue.count {
        if index > 0 && ContinuousClock.now >= deadline {
            causes.insert(index < nodes.count ? .limited : .locations)
            break
        }
        let node = queue[index]
        index += 1
        guard tree.nodes.contains(node) else { causes.insert(.unknown); continue }
        if node == 0 {
            causes.insert(.scan)
            if tree.state != .complete { causes.insert(.unknown) }
        }
        let complete = tree.isComplete(node), online = tree.isDataless(node)
        if !complete.allocation || !complete.logical || tree.status(node) != "ok" || online == nil || tree.containsMissingMetadata(node) {
            causes.insert(.unknown)
        }
        if tree.containsOnlineOnly(node) { causes.insert(.online) }
        if tree.containsSharedFiles(node) { causes.insert(.names) }
        if tree.kind(node) == .file {
            let count = tree.linkCount(node)
            if tree.hasUnseenNames(node) { causes.insert(.unseen) }
            if (count ?? 0) > 1 { causes.insert(.names) }
            if count == nil { causes.insert(.unknown) }
        }
        let path = components(tree.path(node))
        check(path, home: user, causes: &causes)
        // An app inside the selection goes as a whole. Only a selection inside an app, or an app itself, can break one.
        if index <= nodes.count {
            if path.contains(where: { $0.hasSuffix(".app") }) { causes.insert(.app) }
        } else if path.last?.hasSuffix(".app") == true {
            causes.insert(.nestedApp)
            nestedApp = nestedApp ?? tree.displayName(node)
            // Its insides go with it.
            continue
        }
        // Only subfolder names can add a nested location warning. A large
        // flat folder needs no walk, even if it has millions of files.
        var folders = tree.subfolderCount(node)
        guard folders > 0 else { continue }
        for child in tree.children(of: node) where tree.kind(child) == .directory {
            guard remaining > 0 else { causes.insert(.locations); break }
            remaining -= 1
            queue.append(child)
            folders -= 1
            if folders == 0 { break }
        }
    }
    if causes.contains(.limited) { causes.remove(.locations) }
    if causes.contains(.unseen) { causes.remove(.names) }
    if causes.isEmpty { causes.insert(.unchecked) }
    if causes.contains(.app) { causes.remove(.nestedApp) }
    causes.insert(causes.contains(.inTrash) ? .space : .trash)
    return Cause.allCases.filter { causes.contains($0) }.map { $0.fact(app: nestedApp ?? "") }
}

/// Whether an item lies where macOS keeps its own files or apps share theirs, or is a whole disk, a whole home folder
/// or its Library, or the folder that holds all homes or apps.
public func isVital(_ path: String, home: String) -> Bool {
    let parts = components(path), home = components(home)
    var causes = Set<Cause>()
    check(parts, home: home, causes: &causes)
    if !causes.isDisjoint(with: [.system, .volume, .home]) || parts == ["users"] || parts == ["applications"] { return true }
    return parts.last == "library" && (parts.dropLast() == home || parts.first == "users" && parts.count == 3)
}

private typealias Path = ArraySlice<Substring>

private func components(_ path: String) -> Path {
    let parts = path.lowercased().pathParts[...]
    return parts.starts(with: ["system", "volumes", "data"]) ? parts.dropFirst(3) : parts
}

private func check(_ path: Path, home: Path, causes: inout Set<Cause>) {
    let first = path.first
    if path.isEmpty || (first == "volumes" && path.count == 2) { causes.insert(.volume) }
    if let first, ["system", "bin", "sbin", "usr", "etc", "var", "private", "dev", "library"].contains(first) {
        causes.insert(.system)
    }
    if path.contains(where: { $0.hasSuffix(".photoslibrary") }) { causes.insert(.photos) }
    if path.contains(".build") || path.contains("deriveddata") || path.contains("build") { causes.insert(.build) }
    if path.contains(".trash") || path.contains(".trashes") { causes.insert(.inTrash) }

    let local: Path
    if !home.isEmpty && path.starts(with: home) {
        local = path.dropFirst(home.count)
    } else if first == "users", path.count >= 2, path.dropFirst().first != "shared" {
        causes.insert(.otherAccount)
        local = path.dropFirst(2)
    } else if first == "library" {
        local = path
    } else { return }
    if local.isEmpty { causes.insert(.home) }
    switch local.first {
    case "dropbox", "google drive", "googledrive", "onedrive", "icloud drive": causes.insert(.sync)
    case "library":
        switch local.dropFirst().first {
        case "cloudstorage", "mobile documents": causes.insert(.sync)
        case "application support", "containers", "group containers", "preferences": causes.insert(.data)
        case "mail", "messages": causes.insert(.messages)
        case "caches": causes.insert(.cache)
        case "logs": causes.insert(.logs)
        default: break
        }
    default: break
    }
}

private enum Cause: CaseIterable {
    case volume, home, scan, system, app, data, messages, photos
    case nestedApp, systemOwner, otherAccount, unknown, limited, locations, sync, online, unseen, names, inTrash
    case cache, logs, build, unchecked, space, trash

    func fact(app: String) -> Fact {
        switch self {
        case .volume: Fact(.stop, "Top of a disk", "This path looks like the top of a disk. Deleting its contents could erase an entire volume.")
        case .home: Fact(.stop, "Home folder", "This looks like a whole account’s folder, including personal files and settings.")
        case .scan: Fact(.stop, "Whole scan", "The selection includes the folder you scanned and everything inside it, even items missing from the results.")
        case .system: Fact(.stop, "System location", "macOS or several apps may rely on files here. Removing them could stop the Mac or an app from working.")
        case .app: Fact(.stop, "Application", "Removing part of an app can break it. To remove the whole app, check whether it needs its own uninstaller.")
        case .data: Fact(.stop, "App data", "These folders can hold saved work, accounts or settings. Removing them may reset an app or erase your work.")
        case .messages: Fact(.stop, "Mail or Messages", "You may lose conversations or attachments. Review them in the app first.")
        case .photos: Fact(.stop, "Photos library", "This library may hold original photos and videos. Removing parts can damage the library.")
        case .nestedApp: Fact(.caution, "Contains an app", "“\(app)” is in here and would be deleted too. Check that this is not the copy you use.")
        case .systemOwner: Fact(.caution, "System owner", "A system account owns at least one item here. An installer may have put it there. Check whether macOS or an app needs it before deleting it.")
        case .otherAccount: Fact(.caution, "Another account", "An item or its home folder belongs to another account on this Mac. Ask that person first.")
        case .unknown: Fact(.caution, "Incomplete scan information", "Some contents or details are unknown. The list or size may leave things out.")
        case .limited: Fact(.caution, "Only some items checked", "Some selected items were skipped. Check smaller groups for sensitive locations, online-only items and files with several names.")
        case .locations: Fact(.caution, "Only some folders checked", "There are too many folders to check them all. Look for apps, Photos libraries and synced folders yourself.")
        case .sync: Fact(.caution, "Likely synced folder", "Deleting here may also remove the item from your online account and every synced device.")
        case .online: Fact(.caution, "Online-only items", "These may use almost no space here. Deleting them may free very little and remove the only copy.")
        case .unseen: Fact(.caution, "More than one name", "A file reported more names than the scan found. Its space stays in use until the last name is gone.")
        case .names: Fact(.caution, "More than one name", "A file has several names. Any name left inside or outside this selection keeps its space in use.")
        case .inTrash: Fact(.caution, "Already in Trash", "Files here still use space. Emptying the Trash permanently removes everything in it.")
        case .cache: Fact(.note, "Cached files", "Apps often rebuild these files. That can take time or another download.")
        case .logs: Fact(.note, "Logs", "Apps may start new logs, but old records that could help diagnose problems may be lost.")
        case .build: Fact(.note, "Possible build files", "Developer tools often recreate these files. Rebuilding can take time or require downloads.")
        case .unchecked: Fact(.note, "What wasn’t checked", "The scan didn’t check who needs these files or whether you have a backup.")
        case .space: Fact(.note, "You may recover less space", "Copies can share space. Local backups may keep old versions until your Mac needs the space.")
        case .trash: Fact(.note, "Space is not freed yet", "Emptying the Trash may free it. You can get back less than shown, because copies and local backups may share the space.")
        }
    }
}
