// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Synchronization

/// The local snapshots of the Data volume, oldest first, and what APFS reports as their private size.
struct Snapshots: Sendable, Equatable {
    struct Item: Decodable, Sendable, Identifiable, Equatable {
        let SnapshotName: String, SnapshotXID: UInt64
        var id: UInt64 { SnapshotXID }
        var isBackup: Bool { SnapshotName.hasPrefix("com.apple.TimeMachine.") }

        /// Time Machine puts the local date in the name.
        var label: String {
            let parts = SnapshotName.split(separator: ".")
            let reader = DateFormatter()
            reader.locale = Locale(identifier: "en_US_POSIX")
            reader.dateFormat = "yyyy-MM-dd-HHmmss"
            guard isBackup, parts.count > 3, let date = reader.date(from: String(parts[3])) else { return SnapshotName }
            return date.formatted(date: .abbreviated, time: .shortened)
        }
    }
    private struct Listing: Decodable { let Snapshots: [Item] }

    let items: [Item]
    /// As APFS reported it for all of them together. Nil when it did not answer. Not yet checked against the volume.
    let held: UInt64?
    /// The names of those that macOS itself marks as keeping no file contents. Absence of the mark proves nothing.
    var namesOnly: Set<String> = []

    typealias Size = @Sendable (_ first: UInt64, _ last: UInt64) -> UInt64?

    /// Nil for a listing that cannot be read or names a snapshot twice.
    static func items(_ plist: Data?) -> [Item]? {
        guard let plist, let found = try? PropertyListDecoder().decode(Listing.self, from: plist).Snapshots,
              Set(found.map(\.id)).count == found.count else { return nil }
        return found.sorted { $0.id < $1.id }
    }

    init(items: [Item], held: UInt64?) { (self.items, self.held) = (items, held) }

    init?(plist: Data?, size: Size) {
        guard let items = Self.items(plist) else { return nil }
        self.init(items: items, held: items.isEmpty ? 0 : size(items.first!.id, items.last!.id))
    }

    /// The question Disk Utility asks APFS for its "private size". It only reads and needs no permission.
    /// Apple does not document it, so a refusal means unknown and never zero.
    @Sendable static func size(first: UInt64, last: UInt64) -> UInt64? {
        var question = (first: first, last: last, bytes: UInt64(0))
        return fsctl("/System/Volumes/Data", 0xC018_4A13, &question, 0) == 0 ? question.bytes : nil
    }

    // MARK: Reading

    private final class Reading: Sendable {
        let done = DispatchGroup(), result = Mutex<Snapshots?>(nil)
    }
    /// One question to APFS at a time, whoever asks.
    private static let queue = DispatchQueue(label: "com.amar.dirstatmac.snapshots", qos: .utility)
    private struct State { var latest: Snapshots?, reading: Reading? }
    private static let state = Mutex(State())

    private static func list() -> [Item]? { items(StartupSpace.listing(["listSnapshots", "-plist", "/System/Volumes/Data"])) }

    /// Only the mark itself counts, beside a name that is in the list. A size of zero is no sign of it.
    static func namesOnly(_ listing: Data?, among items: [Item]) -> Set<String> {
        let mark = " (dataless)", names = Set(items.map(\.SnapshotName))
        let lines = String(decoding: listing ?? Data(), as: UTF8.self).split(separator: "\n")
        return Set(lines.filter { $0.hasSuffix(mark) }.map { String($0.dropLast(mark.count)) }).intersection(names)
    }

    /// A new reading, which takes seconds. Callers that arrive while one is under way share its answer.
    static func read() -> Snapshots? {
        let reading = state.withLock { (current: inout State) -> Reading in
            if let reading = current.reading { return reading }
            let reading = Reading()
            current.reading = reading
            reading.done.enter()
            queue.async {
                var value = list().map { Snapshots(items: $0, held: $0.isEmpty ? 0 : size(first: $0.first!.id, last: $0.last!.id)) }
                // A snapshot that came or went meanwhile makes the size an answer about another list.
                if let sized = value, !sized.items.isEmpty {
                    let after = list()
                    if after != sized.items { value = after.map { Snapshots(items: $0, held: $0.isEmpty ? 0 : nil) } }
                }
                if let listed = value, !listed.items.isEmpty {
                    value?.namesOnly = namesOnly(StartupSpace.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"]), among: listed.items)
                }
                state.withLock { (current: inout State) in
                    current.reading = nil
                    if let value { current.latest = value }
                }
                reading.result.withLock { $0 = value }
                reading.done.leave()
            }
            return reading
        }
        guard reading.done.wait(timeout: .now() + 30) == .success else { return nil }
        return reading.result.withLock { $0 }
    }

    /// At once and without asking macOS anything: the last reading, which serves until a new one arrives.
    static func known() -> Snapshots? { state.withLock { $0.latest } }

    /// For the list on the Disk page. A question that was cancelled while it waited is never put to APFS.
    @Sendable static func ask(first: UInt64, last: UInt64) async -> UInt64? {
        let cancelled = Mutex(false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async { done.resume(returning: cancelled.withLock { $0 } ? nil : size(first: first, last: last)) }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }
}
