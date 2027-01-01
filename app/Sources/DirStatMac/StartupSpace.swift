// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import Foundation
import ScanCore
import Synchronization
import Treemap

/// APFS reports usage for each volume, even those without a mount point.
struct StartupSpace: Sendable, Equatable {
    struct Volume: Decodable, Sendable, Equatable {
        let DeviceIdentifier: String
        let CapacityInUse: UInt64?
        let Roles: [String]
        let Name: String?

        var label: String {
            let name = Roles.first ?? Name ?? DeviceIdentifier
            return name == "System" || name == "Data" ? "\(name) (\(DeviceIdentifier))" : name
        }

        func matchesSystem(_ root: String) -> Bool {
            guard Roles.contains("System") else { return false }
            // Sealed snapshots mount as diskNsMsK over System volume diskNsM.
            let prefix = DeviceIdentifier + "s"
            return root == DeviceIdentifier || (root.hasPrefix(prefix) && UInt(root.dropFirst(prefix.count)) != nil)
        }
    }
    private struct Container: Decodable { let Volumes: [Volume], CapacityCeiling: UInt64?, CapacityFree: UInt64? }
    private struct Listing: Decodable { let Containers: [Container] }

    let snapshots: Snapshots?
    /// macOS's own estimate of what it could clear for important writes, beyond free space. Overlaps everything else.
    private(set) var reclaimable: UInt64?
    /// What macOS says is available for important use on Data, as it reports it. A reading of its own, not a sum.
    private(set) var available: UInt64?
    private(set) var name = "Startup Disk"
    private(set) var capacity: UInt64?, free: UInt64?
    let measured: UInt64?
    private(set) var system: UInt64?, data: UInt64?
    /// The volumes that share the disk with System and Data.
    private(set) var separate: [Volume]?

    init(measured: UInt64?, plist: Data?, root: String, writable: String, snapshots: Snapshots? = nil) {
        self.measured = measured
        self.snapshots = snapshots
        guard let plist, let listing = try? PropertyListDecoder().decode(Listing.self, from: plist) else { return }
        for container in listing.Containers {
            let volumes = container.Volumes
            guard let user = volumes.first(where: { $0.DeviceIdentifier == writable && $0.Roles.contains("Data") }) else { continue }
            data = user.CapacityInUse
            guard let os = volumes.first(where: { $0.matchesSystem(root) }) else { return }
            if let title = os.Name, !title.isEmpty { name = title }
            capacity = container.CapacityCeiling
            free = container.CapacityFree
            system = os.CapacityInUse
            separate = volumes.filter { $0.DeviceIdentifier != writable && $0.DeviceIdentifier != os.DeviceIdentifier }
            return
        }
    }

    /// What macOS last listed for the disk. It serves a caller that must not wait for the tool.
    private static let lastListing = Mutex<Data?>(nil)

    /// Never on the main thread. Uses the cached mount table and never traverses a mount.
    /// `fresh` asks macOS again, which can take seconds. Otherwise the last reading serves as it is and nothing is run:
    /// a scan shows its results at once, and a fresh reading follows.
    static func read(measured: UInt64?, fresh: Bool) -> StartupSpace {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        defer { Darwin.free(mounts) }
        var root = "", writable = ""
        func string<T>(_ field: inout T) -> String {
            withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        for var mount in UnsafeBufferPointer(start: mounts, count: Int(count)) {
            let path = string(&mount.f_mntonname)
            guard path == "/" || path == "/System/Volumes/Data" else { continue }
            let device = String(string(&mount.f_mntfromname).split(separator: "/").last ?? "")
            if path == "/" { root = device } else { writable = device }
        }
        let plist = fresh ? listing(["list", "-plist"]) : lastListing.withLock { $0 }
        if fresh { lastListing.withLock { $0 = plist } }
        var space = StartupSpace(measured: measured, plist: plist, root: root, writable: writable,
                                 snapshots: fresh ? Snapshots.read() : Snapshots.known())
        let url = URL(filePath: "/System/Volumes/Data", directoryHint: .isDirectory)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage, available >= 0 {
            // A reading in its own right, whether or not it is more than what is free.
            space.available = UInt64(available)
            if let free = values.volumeAvailableCapacity, free >= 0, available > free { space.reclaimable = UInt64(available - Int64(free)) }
        }
        return space
    }

    static func listing(_ arguments: [String]) -> Data? { run("/usr/sbin/diskutil", ["apfs"] + arguments) }

    /// What one of macOS's own tools prints, or nil without a good answer in ten seconds.
    static func run(_ tool: String, _ arguments: [String]) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // Without an answer in time, the disk rows are left out. Even a process that cannot be ended is not waited for.
        let answer = Mutex<Data?>(nil), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let result = try? pipe.fileHandleForReading.readToEnd()
            process.waitUntilExit()
            if process.terminationStatus == 0 { answer.withLock { $0 = result } }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { process.terminate(); return nil }
        return answer.withLock { $0 }
    }

    /// By the System and Data volumes, which a scan reads as one.
    var used: UInt64? {
        guard let system, let data else { return nil }
        let (sum, overflow) = system.addingReportingOverflow(data)
        return overflow ? nil : sum
    }

    /// What macOS reports as held by the snapshots of Data alone, once checked.
    enum Held: Equatable, Sendable {
        case known(UInt64)
        /// macOS gave no answer, or none for the volume to check it against. Whatever snapshots hold stays in the difference.
        case unavailable
        /// More than the volume they are on uses. Treated like no answer.
        case invalid
    }
    var snapshotSpace: Held {
        guard let reported = snapshots?.held, let data else { return .unavailable }
        return reported <= data ? .known(reported) : .invalid
    }
    var snapshotsKnown: Bool { if case .known = snapshotSpace { true } else { false } }
    /// The one figure that the rows, the progress, the status line and the Disk page all subtract.
    var held: UInt64 { if case .known(let bytes) = snapshotSpace { bytes } else { 0 } }

    /// What is left for the current files.
    var files: UInt64? { used.map { $0 - held } }

    /// The same, less what the scan found. Negative when the scan found more than is left.
    var difference: Int64? {
        guard let files, let measured, let scan = Int64(exactly: measured), let files = Int64(exactly: files) else { return nil }
        return files - scan
    }

    func disk(for tree: Tree) -> Disk? {
        guard let capacity, capacity > 0, let free, free <= capacity,
              let used, let files, let separate, let difference, let measured else { return nil }
        guard used <= capacity - free else { return nil }
        var disk = Disk(capacity: capacity, free: free, first: NodeID(tree.nodes.count))
        if difference > 0 {
            disk.add(.unaccounted, "Unaccounted Space", "questionmark.circle", UInt64(difference), Part.unaccounted.color)
        } else if difference < 0 {
            // Shared extents cannot be attributed to individual files. Round cumulative
            // shares so the displayed top level accounts for exactly what is left to the files.
            disk.scale = Double(files) / Double(measured)
            var sum: UInt64 = 0, previous: UInt64 = 0
            for node in tree.children(of: 0) {
                guard let size = tree.allocation(node) else { continue }
                sum += size
                let end = UInt64(UInt128(sum) * UInt128(files) / UInt128(measured))
                disk.layout.estimates[node] = end - previous
                previous = end
            }
        }
        if held > 0 { disk.add(.snapshots, "Snapshots", "clock.arrow.circlepath", held, Part.snapshots.color) }
        let others = capacity - free - used
        if others > 0 {
            let group = disk.next
            // Without rows inside, the group is a tile itself.
            let shares = volumes.flatMap { $0.fits ? $0 : nil }
            disk.add(.volumes, "Other Volumes", "square.stack.3d.up", others, shares == nil ? Part.volumes.color : nil)
            for row in shares?.rows ?? [] {
                // A volume without a figure has no size to draw. Its share is in the row for the rest.
                if let bytes = row.bytes { disk.add(.volume(row.id), row.name, "internaldrive", bytes, 0x3F4E66, parent: group) }
            }
            if let shares, shares.rest > 0 { disk.add(.unlisted, shares.restName, "square.grid.2x2", shares.rest, 0x4A4E58, parent: group) }
        }
        disk.add(.free, "Free Space", "circle", free, Part.free.color)
        return disk
    }

    /// The volumes beside System and Data, checked against what the disk has left for them. The list and the Disk page both use it.
    struct Shares: Equatable {
        let total: UInt64
        struct Row: Equatable { let id: String, name: String, bytes: UInt64? }
        let rows: [Row]
        /// False when macOS's figures for the single volumes come to more than the group. Then none of them is drawn.
        let fits: Bool
        /// What the listed figures leave of the group.
        let rest: UInt64
        var restName: String { rows.contains { $0.bytes == nil } ? "Not Reported by macOS" : "Not Listed by macOS" }
    }
    var volumes: Shares? {
        guard let capacity, let free, let used, let separate, free <= capacity, used <= capacity - free else { return nil }
        let total = capacity - free - used
        var listed: UInt64? = 0
        for bytes in separate.compactMap(\.CapacityInUse) {
            listed = listed.flatMap { let (sum, overflow) = $0.addingReportingOverflow(bytes); return overflow ? nil : sum }
        }
        let fits = listed.map { $0 <= total } ?? false
        return Shares(total: total, rows: separate.map { .init(id: $0.DeviceIdentifier, name: $0.label, bytes: $0.CapacityInUse) }, fits: fits, rest: fits ? total - listed! : 0)
    }

    @MainActor var title: String {
        guard let difference else { return "Unaccounted Space: unknown size" }
        if difference == 0 { return "No difference in size" }
        return difference < 0 ? "Scan exceeds use by about \(Self.rounded(difference.magnitude))" : "About \(Self.rounded(difference.magnitude)) unaccounted for"
    }
    @MainActor static func rounded(_ amount: UInt64) -> String {
        amount >= 1_000_000_000 ? "\((Double(amount) / 1e9).formatted(.number.precision(.fractionLength(0)))) GB" : Format.size(amount)
    }

    /// The subtraction in bytes, with its sign.
    var equation: String {
        guard let system, let data, let measured, let difference else { return "System + Data − scanned files\nSome figures are unavailable." }
        let known = snapshotsKnown
        return "System + Data \(known ? "− snapshots " : "")− scanned files\n" +
            "\(system.formatted()) + \(data.formatted()) \(known ? "− \(held.formatted()) " : "")− \(measured.formatted()) = \(difference.formatted()) bytes"
    }
}

/// A row that is not a file: a part of the disk that macOS reports.
enum Part: Hashable, Sendable {
    case files, snapshots, unaccounted, volumes, volume(String), unlisted, free

    var color: UInt32 {
        switch self {
        case .files: 0x4F8FD9
        case .snapshots: 0x6B5A7D
        case .unaccounted: 0x4A5159
        case .volumes, .volume, .unlisted: 0x3F4E66
        case .free: 0xA4A6A9
        }
    }
}

struct Disk: Sendable {
    let capacity: UInt64, free: UInt64, first: NodeID
    var scale = 1.0
    var layout = DiskLayout()
    var labels: [(name: String, icon: String)] = []
    /// What each row is. Its number can change whenever macOS's figures are read again.
    private(set) var parts: [Part] = []
    var freeRow: NodeID { next - 1 }
    var next: NodeID { first + NodeID(labels.count) }

    mutating func add(_ part: Part, _ name: String, _ icon: String, _ bytes: UInt64, _ color: UInt32?, parent: NodeID = 0) {
        layout.rows.append(.init(parent: parent, bytes: bytes, color: color))
        labels.append((name, icon))
        parts.append(part)
    }

    func part(_ row: NodeID) -> Part? { row >= first && row < next ? parts[Int(row - first)] : nil }
    func row(_ part: Part) -> NodeID? { parts.firstIndex(of: part).map { first + NodeID($0) } }

    func children(_ parent: NodeID) -> [NodeID] {
        (first..<next).filter { layout.rows[Int($0 - first)].parent == parent }
    }
}
