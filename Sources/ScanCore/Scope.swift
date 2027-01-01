// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

extension String {
    /// Splits at the slash byte. As Characters, a slash and a combining mark after it are one and don't match "/".
    public var pathParts: [Substring] { utf8.split(separator: UInt8(ascii: "/")).map { Substring($0) } }

    /// Whether this path is `folder` or below it.
    func isWithin(_ folder: String) -> Bool { pathParts.starts(with: folder.pathParts) }
}

/// Setup walks from the root without resolving links. Check cancellation before each call.
private struct Resolver<FS: FileSystem> {
    let fs: FS
    let live: () -> Bool

    func check() throws(Failure) {
        guard live() else { throw Failure(stage: .control, code: .cancelled, errno: nil) }
    }

    func directory(_ path: String) throws(Failure) -> Identity {
        try resolve(path, selected: false, excluding: []).identity
    }

    func resolve(_ path: String, selected: Bool, excluding ids: Set<Identity>,
                 probingHome home: String = "") throws(Failure) -> (identity: Identity, account: UInt32?) {
        var prefix = ""
        var result: (Identity, UInt32?)?
        for part in path.pathParts {
            guard part != ".." && part != "." else { throw .unsafe }
            prefix += "/" + part
            try check()
            let info = try ObjectInfo.at(prefix, on: fs)
            if info.type == VLNK.rawValue {
                let homeLink = home.isWithin(prefix)
                throw Failure(stage: .lookup, code: selected || homeLink ? .selectedLink : .unsafeScope, errno: nil)
            }
            let id = try info.approve(.lookup).identity
            if ids.contains(id) { throw Failure(stage: .lookup, code: .cloudExcluded, errno: nil) }
            result = (id, info.account)
        }
        if let result { return result }
        try check()
        let info = try ObjectInfo.at("/", on: fs)
        return (try info.approve(.lookup).identity, info.account)
    }
}

struct Scope: Sendable {
    static let dataPath = "/System/Volumes/Data"
    private static let cloudFolders = ["/Library/CloudStorage", "/Library/Mobile Documents"]

    var rootAccount: UInt32?
    var rootPath: String, root: Identity, remote: Bool
    var systemVolume: UInt64
    var dataRoot: Identity?, crossings: [[UInt8]: Identity] = [:], unsafeCrossings: [[UInt8]: Failure] = [:]
    private var cloudIdentities: Set<Identity> = [], cloudPaths: Set<[UInt8]> = []
    var protectsCloud: Bool { !cloudPaths.isEmpty }

    /// Cloud folders are read like any other when this is set: sizes of what is on this disk, nothing downloaded,
    /// and no folder that exists only online is ever opened.
    private(set) var entersCloud = false

    init(_ requested: String, home: String, entersCloud: Bool = false, fs: some FileSystem, isLive: @escaping () -> Bool) throws(Failure) {
        self.entersCloud = entersCloud
        let resolver = Resolver(fs: fs, live: isLive)
        try resolver.check()
        guard !requested.isEmpty else { throw .lookupError(ENOENT) }
        let path = requested.utf8.first == UInt8(ascii: "/") ? requested : try fs.cwd() + "/" + requested
        let rootPath = "/" + path.pathParts.filter { $0 != "." }.joined(separator: "/")
        self.rootPath = rootPath
        let physical = rootPath.isWithin(Self.dataPath)
        let familiar = physical ? String(rootPath.dropFirst(Self.dataPath.count)) : rootPath
        // A root within another home gets the same alias probes as our own.
        let parts = familiar.pathParts
        let inUsers = parts.count >= 2 && parts[0] == "Users"
        let home = inUsers && !familiar.isWithin(home) ? "/Users/" + parts[1] : home
        // Reject ambiguous case variants of a home route on case-insensitive volumes.
        let lower = rootPath.lowercased()
        for route in [home, Self.dataPath + home] where !home.isEmpty {
            if route.lowercased().isWithin(lower) && !route.isWithin(rootPath)
                || lower.isWithin(route.lowercased()) && !rootPath.isWithin(route) { throw .unsafe }
        }
        let descendant = !home.isEmpty && familiar != home && familiar.isWithin(home)
        let chosen = Self.cloudFolders.contains { familiar.isWithin(home + $0) }
        if chosen && requested != rootPath && requested != rootPath + "/" {
            throw Failure(stage: .lookup, code: .cloudExcluded, errno: nil)
        }

        // For a selected descendant, identify aliases before probing past them. For a
        // wider scan, validate the root and startup pair before probing into the home.
        func discover() throws(Failure) -> (Set<Identity>, Set<[UInt8]>) {
            var ids = Set<Identity>(), paths = Set<[UInt8]>()
            for suffix in Self.cloudFolders where !chosen {
                let folder = home + suffix
                let routes = [folder, Self.dataPath + folder]
                guard descendant || routes.contains(where: { $0.isWithin(rootPath) }) else { continue }
                var found = false, failure: Failure?
                for route in routes {
                    paths.insert(Array(route.utf8))
                    do throws(Failure) {
                        // A wide walk cannot reach a linked home. Skip just that
                        // route, still failing closed on links below the home.
                        let base = route == folder ? home : Self.dataPath + home
                        ids.insert(try resolver.resolve(route, selected: false, excluding: [],
                                                        probingHome: descendant ? "" : base).identity)
                        found = true
                    } catch {
                        if error.code == .cancelled { throw error }
                        // One that exists only online is left for the scan to name and skip.
                        if error.code != .vanished && error.code != .selectedLink && error.code != .datalessDir { failure = error }
                    }
                }
                // Path checks alone cannot recognize a second name for an unidentified folder.
                if !found, let failure { throw Failure(stage: .lookup, code: .unsafeScope, errno: failure.errno) }
            }
            return (ids, paths)
        }
        if descendant { (cloudIdentities, cloudPaths) = try discover() }
        (root, rootAccount) = try resolver.resolve(rootPath, selected: true, excluding: cloudIdentities)
        try resolver.check()
        remote = try fs.volume(rootPath).f_flags & UInt32(MNT_LOCAL) == 0
        systemVolume = rootPath == "/" ? root.volume : try resolver.directory("/").volume
        if rootPath == "/" { try loadCrossings(resolver) }
        if !descendant { (cloudIdentities, cloudPaths) = try discover() }
        // A mapped entry's listing can carry the System volume ID instead of Data's.
        for (path, target) in crossings where cloudIdentities.contains(target) {
            unsafeCrossings[path] = Failure(stage: .lookup, code: .cloudExcluded, errno: nil)
        }
        guard !cloudIdentities.contains(root) else { throw Failure(stage: .lookup, code: .cloudExcluded, errno: nil) }
    }

    private mutating func loadCrossings<FS>(_ resolver: Resolver<FS>) throws(Failure) {
        let data = try resolver.directory(Self.dataPath)
        try resolver.check()
        guard data.volume != root.volume,
              try resolver.fs.volume(Self.dataPath).f_flags_ext & UInt32(MNT_EXT_ROOT_DATA_VOL) != 0 else { throw .unsafe }
        dataRoot = data
        var seen = Set<Identity>()
        try resolver.check()
        try resolver.fs.mappings(resolver.check) { (line: String) throws(Failure) in
            let parts = line.split { $0 == "\t" || $0 == "\n" }
            guard parts.count == 2, parts[0].first == "/", parts[1].first != "/" else { throw .unsafe }
            let path = Array(parts[0].utf8)
            func look(_ path: String) -> Result<Identity, Failure> {
                do throws(Failure) { return .success(try resolver.directory(path)) }
                catch { return .failure(error) }
            }
            let near = look(String(parts[0])), far = look(Self.dataPath + "/" + parts[1])
            switch (near, far) {
            case (.failure(let a), .failure(let b)) where a.code == .vanished && b.code == .vanished: break
            case (.success(let a), .success(let b)) where a == b && a.volume == data.volume:
                guard seen.insert(a).inserted, crossings[path] == nil else { throw .unsafe }
                crossings[path] = a
            case (.failure(let error), _), (_, .failure(let error)):
                unsafeCrossings[path] = error.code == .vanished ? .unsafe : error
            default: unsafeCrossings[path] = .unsafe
            }
        }
    }

    func cloudVeto(_ identity: Identity?, name: UnsafeRawBufferPointer, path: () -> [UInt8]) -> Code? {
        // Entered only by its standard path. A second name for the same folder would count everything twice
        // and offer its files under a path that no other check knows as cloud storage.
        if let identity, cloudIdentities.contains(identity) { return entersCloud && cloudPaths.contains(path()) ? nil : .cloudExcluded }
        if entersCloud { return nil }
        // Wider roots can encounter homes not known at setup, such as root's in /private/var
        // or one restored elsewhere. Skip these two names in any folder called Library.
        guard name.count == "CloudStorage".utf8.count || name.count == "Mobile Documents".utf8.count else { return nil }
        let leaf = String(decoding: name, as: UTF8.self).lowercased()
        guard leaf == "cloudstorage" || leaf == "mobile documents" else { return nil }
        let bytes = path()
        if cloudPaths.contains(bytes) { return .cloudExcluded }
        return String(decoding: bytes, as: UTF8.self).lowercased().pathParts.dropLast().last == "library" ? .cloudExcluded : nil
    }
}
