// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import ScanCore

/// Moving to the Trash what only an administrator may move. The app asks, and a copy of it running as administrator does the work.
/// It refuses nothing by a rule of its own: the warnings were shown, and the choice is the administrator's.
/// It only makes sure that what it moves is what was shown, and reports what macOS itself would not allow.
public enum AdminTrash {
    /// One selected file or folder, as the scan knew it.
    public struct Item: Codable, Sendable, Equatable {
        public var node: NodeID, path: String, isFolder: Bool
        var volume: UInt64, file: UInt64, parentVolume: UInt64, parentFile: UInt64
        /// Everything inside a folder, at any depth.
        public var inside: Int
        /// A fingerprint of everything the scan saw inside a folder. Empty for a file, and for a folder the scan never listed.
        var digest = ""
        /// Folders inside it that the scan did not read in full, by their path below the item. Nothing is known or compared about what they hold.
        var opaque: [String] = []
    }
    /// What became of an item, and the name it has in the Trash. No problem means it was moved.
    public struct Outcome: Codable, Sendable, Equatable {
        public var problem: String?
        public var name: String?
    }

    /// Names, kinds, identities and owners of everything below `node`, and the length and date of every file,
    /// in an order that does not depend on how it was read. A folder that was not read in full is named and not entered:
    /// the scan tells which those are, and the check afterwards is given the same list.
    static func digest(of node: NodeID, in tree: Tree, skipping given: Set<String>? = nil) -> (count: Int, text: String, opaque: [String]) {
        var hash = SHA256(), count = 0, opaque = [String](), pending: [(NodeID, [UInt8])] = [(node, [])]
        // Checking afterwards, every folder that was read before must be read again. One that cannot be listed now looks empty,
        // and empty is not the same as unchanged.
        var isSound = given == nil || tree.status(node) == "ok"
        while let (folder, prefix) = pending.popLast() {
            for child in tree.children(of: folder).map({ ($0, tree.rawName($0)) }).sorted(by: { $0.1.lexicographicallyPrecedes($1.1) }) {
                count += 1
                let path = prefix + child.1, id = tree.identity(child.0), kind = tree.kind(child.0)
                hash.update(data: path + [0])
                var values = [UInt64(kind.rawValue), id?.volume ?? 0, id?.fileID ?? 0, UInt64(tree.accountID(child.0) ?? .max)]
                if kind == .file { values += [tree.rawLogical(child.0) ?? .max, UInt64(tree.modified(child.0))] }
                for value in values { withUnsafeBytes(of: value.littleEndian) { hash.update(bufferPointer: $0) } }
                guard kind == .directory else { continue }
                let name = path.map { String(format: "%02x", $0) }.joined()
                if given?.contains(name) ?? (tree.status(child.0) != "ok") { opaque.append(name); continue }
                if tree.status(child.0) != "ok" { isSound = false }
                pending.append((child.0, path + [47]))
            }
        }
        return (count, isSound ? hash.finalize().map { String(format: "%02x", $0) }.joined() : "", opaque)
    }

    /// Whether this is in somebody else's Trash, which only an administrator can clear. What is in one's own is for Finder to empty.
    public static func isInAnothersTrash(_ path: String, home: String) -> Bool { path.pathParts.contains(".Trash") && !isInOwnTrash(path, home: home) }
    public static func isInOwnTrash(_ path: String, home: String) -> Bool {
        var parts = path.pathParts[...]
        if parts.starts(with: ["System", "Volumes", "Data"]) { parts = parts.dropFirst(3) }
        return parts.starts(with: home.pathParts + [".Trash"])
    }

    /// A whole Trash stands for what is in it. The folder itself stays where its owner's account expects it.
    static func unwrapped(_ nodes: [NodeID], in tree: Tree) -> [NodeID] {
        nodes.flatMap { node in
            tree.nodes.contains(node) && tree.kind(node) == .directory && tree.path(node).pathParts.last == ".Trash"
                ? tree.children(of: node).filter { tree.displayName($0) != ".DS_Store" } : [node]
        }
    }

    /// The selection without anything that lies inside another selected folder. Nil when the scan lacks what is needed to recognize an item again.
    /// Reads the whole of each folder in the tree, so it belongs off the main thread.
    public static func items(_ nodes: [NodeID], in tree: Tree) -> [Item]? {
        let nodes = unwrapped(nodes, in: tree), all = Set(nodes)
        var seen = Set<NodeID>(), items = [Item]()
        outer: for node in nodes where node != 0 && tree.nodes.contains(node) && seen.insert(node).inserted {
            var cursor = node
            while let parent = tree.parent(of: cursor) {
                if all.contains(parent) { continue outer }
                cursor = parent
            }
            guard let id = tree.identity(node), let parent = tree.parent(of: node).flatMap(tree.identity),
                  String(validating: tree.relativePath(node), as: UTF8.self) != nil else { return nil }
            let inside = digest(of: node, in: tree), isListed = tree.kind(node) == .directory && tree.status(node) == "ok"
            items.append(Item(node: node, path: tree.path(node), isFolder: tree.kind(node) == .directory, volume: id.volume, file: id.fileID,
                              parentVolume: parent.volume, parentFile: parent.fileID, inside: inside.count,
                              digest: isListed ? inside.text : "", opaque: isListed ? inside.opaque : []))
        }
        return items.isEmpty ? nil : items
    }

    // MARK: Between the app and its copy. A length, then JSON.

    private static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress! + done, bytes.count - done, MSG_NOSIGNAL)
                if n > 0 { done += n } else if !(n < 0 && errno == EINTR) { return false }
            }
            return true
        }
    }
    private static func read(_ count: Int, from fd: Int32) -> Data? {
        var data = Data(count: count), done = 0
        let complete = data.withUnsafeMutableBytes { bytes in
            while done < count {
                let n = recv(fd, bytes.baseAddress! + done, count - done, 0)
                if n > 0 { done += n } else if !(n < 0 && errno == EINTR) { return false }
            }
            return true
        }
        return complete ? data : nil
    }
    static func send<T: Encodable>(_ value: T, to fd: Int32) -> Bool {
        guard let body = try? JSONEncoder().encode(value), body.count <= 16 << 20 else { return false }
        return write(withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body, to: fd)
    }
    static func receive<T: Decodable>(_ type: T.Type, from fd: Int32) -> T? {
        guard let head = read(4, from: fd) else { return nil }
        let count = Int(head.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard count <= 16 << 20, let body = read(count, from: fd) else { return nil }
        return try? JSONDecoder().decode(type, from: body)
    }

    /// The app's side: sends the items and collects what became of each, one answer per item as it is finished.
    /// Fewer answers than items means the connection ended first.
    public static func ask(_ items: [Item], over fd: Int32) -> [Outcome] {
        // The descriptor arrives ready for a scan's messages, which never block on sending.
        guard fcntl(fd, F_SETFL, 0) == 0, send(items, to: fd) else { return [] }
        var outcomes = [Outcome]()
        while outcomes.count < items.count, let next = receive(Outcome.self, from: fd) { outcomes.append(next) }
        return outcomes
    }

    /// The administrator's side. The Trash is that of the person at the other end of the connection.
    /// It answers after every item. The app says "no more" by closing its half of the connection, or by going away:
    /// either way no further item is started, and the answers already on their way still arrive.
    public static func serve(_ fd: Int32) {
        var uid = uid_t.max, gid = gid_t.max
        guard fcntl(fd, F_SETFL, 0) == 0, getpeereid(fd, &uid, &gid) == 0, uid != 0, let home = getpwuid(uid)?.pointee.pw_dir,
              let items = receive([Item].self, from: fd) else { return }
        move(items, trash: String(cString: home) + "/.Trash", owner: uid, isWanted: {
            var byte: UInt8 = 0
            return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) != 0
        }) { _ = send($0, to: fd) }
    }

    public static func move(_ items: [Item], trash: String, owner: uid_t) -> [Outcome] {
        var outcomes = [Outcome]()
        move(items, trash: trash, owner: owner, isWanted: { true }) { outcomes.append($0) }
        return outcomes
    }

    /// Moves each item into `trash` by renaming it, which neither copies nor follows a link. An item under way is always finished and checked.
    static func move(_ items: [Item], trash: String, owner: uid_t, isWanted: () -> Bool, done: (Outcome) -> Void) {
        func refuseAll(_ reason: String) { for _ in items where isWanted() { done(Outcome(problem: reason)) } }
        guard forbidDownloads(wholeProcess: false) == 0 else { return refuseAll("Could not turn off downloading, so nothing was touched.") }
        // The Trash is reached through the folder that holds it, with no link anywhere on the way, and must belong to the person asking.
        let parts = trash.pathParts
        guard trash.utf8.first == 47, let leaf = parts.last.map(String.init), !parts.contains(where: { $0 == "." || $0 == ".." }) else { return refuseAll("Your Trash could not be opened, so nothing was moved.") }
        let home = open("/" + parts.dropLast().joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        defer { if home >= 0 { close(home) } }
        // A Trash that does not exist is not made here: macOS makes it the first time anything is put in the Trash.
        let bin = home < 0 ? -1 : openat(home, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var place = stat()
        defer { if bin >= 0 { close(bin) } }
        guard bin >= 0, fstat(bin, &place) == 0, place.st_uid == owner else { return refuseAll("Your Trash could not be opened, so nothing was moved.") }
        /// Whether the name still leads to the folder held open. Someone could have put another in its place.
        func isLive() -> Bool {
            var now = stat()
            return fstatat(home, leaf, &now, AT_SYMLINK_NOFOLLOW) == 0 && now.st_dev == place.st_dev && now.st_ino == place.st_ino
        }
        for item in items {
            guard isWanted() else { return }
            guard isLive() else { done(Outcome(problem: "Your Trash folder was replaced while this was going on, so nothing more was moved.")); continue }
            done(move(item, into: bin, on: place.st_dev, isLive: isLive))
        }
    }

    private static func move(_ item: Item, into bin: Int32, on disk: dev_t, isLive: () -> Bool) -> Outcome {
        func refused(_ problem: String) -> Outcome { Outcome(problem: problem) }
        let parts = item.path.pathParts
        guard item.path.utf8.first == 47, let leaf = parts.last.map(String.init), !parts.contains(where: { $0 == "." || $0 == ".." }) else { return refused("This is not a place that can be moved.") }
        let identity = Identity(volume: item.volume, fileID: item.file), folder = "/" + parts.dropLast().joined(separator: "/")
        // The folder it is in is opened without following links and must be the one that was scanned.
        guard let parent = Inspection.openDirectory(folder, expected: Identity(volume: item.parentVolume, fileID: item.parentFile)) else {
            return refused(Inspection.isDenied(folder) ? "macOS did not allow access to the folder it is in." : "The folder it is in changed after the scan. Rescan and try again.")
        }
        defer { close(parent) }
        // Held open from here on, so that the very object that was checked can be recognized wherever it ends up.
        let pin = openat(parent, leaf, O_EVTONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
        defer { if pin >= 0 { close(pin) } }
        var held = stat()
        func isSame() -> Bool {
            guard let now = Inspection.read(leaf, in: parent) else { return false }
            return now.identity == identity && (now.kind == Kind.directory) == item.isFolder
        }
        guard pin >= 0, fstat(pin, &held) == 0, Inspection.identity(of: pin) == identity, isSame() else { return refused("This changed after the scan. Rescan and try again.") }
        guard held.st_dev == disk else { return refused("This is on another disk than your Trash. Moving it there would mean copying it, which DirStatMac does not do.") }
        if item.isFolder, !item.digest.isEmpty {
            // The warnings described what the scan saw. A folder that holds anything else now is not what was confirmed.
            let tree = ScanCore.Scanner(workers: 2).scan(item.path, home: "/private/var/root")
            let now = tree.isEmpty ? "" : digest(of: 0, in: tree, skipping: Set(item.opaque)).text
            guard !now.isEmpty, tree.identity(0) == identity, now == item.digest else {
                return refused("What is inside changed after the scan. Rescan and try again.")
            }
        }
        // A name already in the Trash is kept, and this one gets the time added.
        var name = leaf, taken = stat()
        if fstatat(bin, name, &taken, AT_SYMLINK_NOFOLLOW) == 0 {
            name = leaf + " " + Date().formatted(.dateTime.hour().minute().second()).replacingOccurrences(of: "/", with: ".").replacingOccurrences(of: ":", with: ".")
        }
        guard isLive(), isSame() else { return refused("This changed after the scan. Rescan and try again.") }
        guard renameatx_np(parent, leaf, bin, name, UInt32(RENAME_EXCL)) == 0 else {
            let reason = switch errno {
            case EPERM, EACCES, EROFS: "macOS did not allow it. It protects this item, even from an administrator."
            case EBUSY: "It is in use, so macOS did not allow it."
            case EEXIST: "Something with the same name appeared in the Trash at that moment. Try again."
            default: String(cString: strerror(errno))
            }
            return refused(reason)
        }
        // What arrived must be the object held open, in the Trash that was opened, and its old name must be gone or name something else.
        var arrived = stat(), left = stat()
        let isThere = fstatat(bin, name, &arrived, AT_SYMLINK_NOFOLLOW) == 0 && arrived.st_dev == held.st_dev && arrived.st_ino == held.st_ino
        let isGone = fstatat(parent, leaf, &left, AT_SYMLINK_NOFOLLOW) == 0 ? left.st_dev != held.st_dev || left.st_ino != held.st_ino : errno == ENOENT
        guard isThere, isGone, isLive() else {
            return Outcome(problem: "Something else may have been moved in its place, because this changed at the last moment. Look for “\(name)” in your Trash.", name: name)
        }
        return Outcome(name: name)
    }

    /// The same report the Trash gives for moves made as the user. A missing answer means the connection ended:
    /// the first such item may or may not have been moved, and the ones after it were not started.
    public static func outcomes(_ items: [Item], _ replies: [Outcome]?, failure: String) -> [TrashOutcome] {
        items.enumerated().map { index, item in
            let shown = TrashItem(node: item.node, path: item.path, isFolder: item.isFolder, files: 0, folders: 0, bytes: 0)
            guard let replies else { return .failed(shown, failure) }
            guard index < replies.count else {
                return index == replies.count ? .failed(shown, "It is not known whether this was moved. Look in your Trash before trying again.") : .notTried(shown)
            }
            if let problem = replies[index].problem { return .failed(shown, problem) }
            // A name that was taken in the Trash got the time added. The report says which.
            guard let name = replies[index].name, name != item.path.pathParts.last.map(String.init) else { return .moved(shown) }
            return .moved(TrashItem(node: item.node, path: item.path + "\nIn the Trash as “\(name)”.", isFolder: item.isFolder, files: 0, folders: 0, bytes: 0))
        }
    }
}
