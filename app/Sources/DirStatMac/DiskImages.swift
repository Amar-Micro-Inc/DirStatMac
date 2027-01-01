// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore

/// Attached images explain existing disk usage. Never add these amounts to the scan.
struct DiskImages: Sendable {
    enum Kind: Sendable { case simulator, backup, developer, other }
    enum Location: Sendable { case startupDisk, otherDisk, network, unknown }

    struct Item: Sendable, Identifiable {
        let id: String
        let name: String
        let kind: Kind
        let location: Location
        let allocated: UInt64?
        let isDeletableInXcode: Bool
    }
    let items: [Item]

    /// Call off the main thread in the user process. The inventory works without Xcode.
    static func read() -> DiskImages? {
        guard geteuid() != 0, forbidDownloads(wholeProcess: false) == 0 else { return nil }
        return read(run: StartupSpace.run, mounts: mountTable, allocation: allocation)
    }

    private struct Listing: Decodable {
        struct Entity: Decodable {
            let mount: String?
            enum CodingKeys: String, CodingKey { case mount = "mount-point" }
        }
        struct Image: Decodable {
            let path: String?
            let entities: [Entity]?
            enum CodingKeys: String, CodingKey {
                case path = "image-path", entities = "system-entities"
            }
            var points: [String] { entities?.compactMap(\.mount) ?? [] }
        }
        let images: [Image]
    }

    private struct Runtime: Decodable {
        let path: String?
        let runtimeIdentifier: String?
        let version: String?
        let deletable: Bool?
        let state: String?

        // Some listings name the enclosing asset instead of its disk image.
        func matches(_ image: String) -> Bool {
            guard let path else { return false }
            return image == path || (path.hasSuffix("/AssetData") && image.hasPrefix(path + "/Restore/"))
        }

        var name: String? {
            guard let version, !version.isEmpty,
                  let platform = runtimeIdentifier?.split(separator: ".").last?.split(separator: "-").first else { return nil }
            return "\(platform) \(version) Simulator"
        }
    }

    private static func allocation(_ path: String) -> UInt64? {
        guard let info = Inspection.read(path, parent: nil), info.kind == .file, !info.onlineOnly else { return nil }
        return info.allocated
    }

    /// Classify the backing path, never the volume mounted from the image.
    static func read(run: (String, [String]) -> Data?, mounts: () -> [String: Location],
                     allocation: (String) -> UInt64?) -> DiskImages? {
        guard let data = run("/usr/bin/hdiutil", ["info", "-plist"]),
              let listing = try? PropertyListDecoder().decode(Listing.self, from: data) else { return nil }
        if listing.images.isEmpty { return DiskImages(items: []) }
        var runtimes: [Runtime] = []
        // xcrun can offer to install tools. Check the selected full Xcode first.
        if let selected = run("/usr/bin/xcode-select", ["-p"]),
           let tool = String(data: selected, encoding: .utf8).map({ $0.trimmingCharacters(in: .newlines) + "/usr/bin/simctl" }),
           tool.hasSuffix(".app/Contents/Developer/usr/bin/simctl"),
           localFile(tool, at: location(of: tool, mounts: mounts()), allocation: allocation) != nil,
           let json = run("/usr/bin/xcrun", ["simctl", "runtime", "list", "-j"]),
           let records = try? JSONDecoder().decode([String: Runtime].self, from: json) {
            runtimes = records.keys.sorted().compactMap { records[$0] }
        }
        let table = mounts()
        var items: [Item] = [], seen = Set<String>()
        for image in listing.images {
            guard let path = image.path, path.hasPrefix("/"), !path.pathParts.isEmpty, seen.insert(path).inserted else { continue }
            let points = image.points
            let matches = runtimes.filter { $0.matches(path) }
            let runtime = matches.first { $0.state == "Ready" } ?? matches.first
            let kind: Kind
            if runtime != nil || path.contains("SimulatorRuntime/") || path.contains("/CoreSimulator/Images/")
                || points.contains(where: { $0.hasPrefix("/Library/Developer/CoreSimulator/") }) {
                kind = .simulator
            } else if path.contains("/Volumes/.timemachine/") || path.hasSuffix(".backupbundle")
                        || points.contains(where: { $0.hasPrefix("/Volumes/Backups of ") || $0.hasPrefix("/Volumes/.timemachine/") }) {
                kind = .backup
            } else if points.contains("/System/Developer") || path.contains("/DeveloperDiskImages/") {
                kind = .developer
            } else {
                kind = .other
            }
            let name = runtime?.name ?? String(points.last?.pathParts.last ?? path.pathParts.last ?? "")
            let location = location(of: path, mounts: table)
            let bytes = localFile(path, at: location, allocation: allocation)
            items.append(Item(id: path, name: name, kind: kind, location: location, allocated: bytes,
                              isDeletableInXcode: runtime?.deletable == true))
        }
        return DiskImages(items: items.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name })
    }

    private static func localFile(_ path: String, at location: Location, allocation: (String) -> UInt64?) -> UInt64? {
        switch location {
        case .network, .unknown: return nil
        case .startupDisk, .otherDisk:
            let lower = path.lowercased()
            guard !lower.hasSuffix(".sparsebundle"), !lower.hasSuffix(".backupbundle"),
                  !lower.contains("/library/cloudstorage/"), !lower.contains("/library/mobile documents/") else { return nil }
            return allocation(path)
        }
    }

    /// Match whole components, including the second spelling through the Data volume.
    /// No URL resolution, symlink expansion or filesystem calls to determine the mount.
    static func location(of path: String, mounts: [String: Location]) -> Location {
        func parts(_ path: String) -> ArraySlice<Substring> {
            let components = path.lowercased().pathParts[...]
            return components.starts(with: ["system", "volumes", "data"]) ? components.dropFirst(3) : components
        }
        let key = parts(path)
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.contains("//"),
              !key.contains(where: { $0 == "." || $0 == ".." }) else { return .unknown }
        var depth = -1, result = Location.unknown
        for (point, location) in mounts {
            let prefix = parts(point)
            guard key.starts(with: prefix) else { continue }
            // Even a local mount nested in a share would need a network lookup to reach it.
            if location == .network { return .network }
            if prefix.count > depth { (depth, result) = (prefix.count, location) }
            else if prefix.count == depth && location != result { result = .unknown }
        }
        // A detached share can leave its path in the image listing.
        if depth < 2 && key.first == "volumes" { return .unknown }
        return result
    }

    private static func mountTable() -> [String: Location] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        func text<T>(_ field: inout T) -> String {
            withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        var table: [String: Location] = [:]
        for var mount in UnsafeBufferPointer(start: list, count: Int(max(count, 0))) {
            let point = text(&mount.f_mntonname), type = text(&mount.f_fstypename)
            let local = mount.f_flags & UInt32(MNT_LOCAL) != 0
            switch Gap.place(type: type, isLocal: local) {
            case .network: table[point] = .network
            case .volume: table[point] = point == "/" || point == "/System/Volumes/Data" ? .startupDisk : .otherDisk
            default: table[point] = .unknown
            }
        }
        return table
    }
}
