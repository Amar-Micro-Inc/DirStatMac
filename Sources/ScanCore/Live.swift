// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Synchronization

/// What one folder holds so far, everything below it included, and how many folders there are still to be read.
public struct LiveTotal: Sendable, Equatable {
    public internal(set) var bytes: UInt64 = 0, files: UInt32 = 0, folders: UInt32 = 0, jobs: UInt32 = 0
}

/// What a running scan found since the last report. Folders are numbered in the order they are found, from 0 for the root.
public struct LiveChange: Sendable {
    /// New folders. The name of each ends where the next one starts.
    var parents: [UInt32] = [], names: [UInt8] = [], ends: [Int] = []
    var totals: [(id: UInt32, total: LiveTotal)] = []

    mutating func add(_ name: UnsafeRawBufferPointer, in parent: UInt32) {
        parents.append(parent)
        names.append(contentsOf: name)
        ends.append(names.count)
    }
    func name(_ index: Int) -> ArraySlice<UInt8> { names[(index == 0 ? 0 : ends[index - 1])..<ends[index]] }
}

/// The scanner's side: running totals for every folder. A folder's number is its place among the tree's directories.
struct Tally {
    /// What one batch adds, kept until it is spread over the folder and all those above it.
    struct Gain { var bytes: UInt64 = 0, files = 0, folders = 0, jobs = 0 }
    private var totals: [LiveTotal] = [], isChanged: [Bool] = [], change = LiveChange()
    private var sent = ContinuousClock.now - .seconds(1)

    mutating func found(_ name: UnsafeRawBufferPointer, in parent: UInt32) {
        change.add(name, in: parent)
        totals.append(LiveTotal())
        isChanged.append(false)
    }

    mutating func add(_ gain: Gain, to index: UInt32) {
        let i = Int(index)
        totals[i].bytes &+= gain.bytes
        totals[i].files &+= UInt32(truncatingIfNeeded: gain.files)
        totals[i].folders &+= UInt32(truncatingIfNeeded: gain.folders)
        totals[i].jobs &+= UInt32(truncatingIfNeeded: gain.jobs)
        guard !isChanged[i] else { return }
        isChanged[i] = true
        change.totals.append((index, LiveTotal()))
    }

    /// Ten times a second is plenty to look at. `now` is for when the scan may be about to wait for a slow folder.
    mutating func take(now: Bool) -> LiveChange? {
        guard !change.totals.isEmpty else { return nil }
        let time = ContinuousClock.now
        guard now || time - sent >= .milliseconds(100) else { return nil }
        sent = time
        for i in change.totals.indices {
            let index = Int(change.totals[i].id)
            change.totals[i].total = totals[index]
            isChanged[index] = false
        }
        defer { change = LiveChange() }
        return change
    }
}

/// The window's side: the folders found so far. Written by the thread that scans and read by the one that draws.
public final class LiveFolders: Sendable {
    private struct State {
        var parent: [UInt32] = [], firstChild: [UInt32] = [], nextSibling: [UInt32] = []
        var names: [UInt8] = [], ends: [Int] = [], totals: [LiveTotal] = [], version = 0
        func name(_ id: UInt32) -> ArraySlice<UInt8> { names[(id == 0 ? 0 : ends[Int(id) - 1])..<ends[Int(id)]] }
    }
    private let state = Mutex(State())
    public init() {}

    public func apply(_ change: LiveChange) {
        state.withLock { state in
            let base = state.names.count
            state.names += change.names
            for (parent, end) in zip(change.parents, change.ends) {
                let id = UInt32(state.parent.count)
                state.parent.append(parent)
                state.ends.append(base + end)
                state.firstChild.append(Tree.none)
                state.totals.append(LiveTotal())
                if parent == Tree.none { state.nextSibling.append(Tree.none) } else {
                    state.nextSibling.append(state.firstChild[Int(parent)])
                    state.firstChild[Int(parent)] = id
                }
            }
            for (id, total) in change.totals { state.totals[Int(id)] = total }
            state.version += 1
        }
    }

    /// Goes up with every change.
    public var version: Int { state.withLock { $0.version } }
    public var isEmpty: Bool { state.withLock { $0.parent.isEmpty } }
    public func total(_ id: UInt32) -> LiveTotal { state.withLock { $0.totals[Int(id)] } }
    public func name(_ id: UInt32) -> String { state.withLock { String(decoding: $0.name(id), as: UTF8.self) } }
    public func parent(_ id: UInt32) -> UInt32? { id == 0 ? nil : state.withLock { $0.parent[Int(id)] } }
    public func hasChildren(_ id: UInt32) -> Bool { state.withLock { $0.firstChild[Int(id)] != Tree.none } }
    public func children(_ id: UInt32) -> [(id: UInt32, total: LiveTotal)] {
        state.withLock { state in
            var rows: [(id: UInt32, total: LiveTotal)] = [], next = state.firstChild[Int(id)]
            while next != Tree.none { rows.append((next, state.totals[Int(next)])); next = state.nextSibling[Int(next)] }
            return rows
        }
    }
    /// The names from the root down, to find the same folder in the finished tree.
    public func path(_ id: UInt32) -> [[UInt8]] {
        state.withLock { state in
            var path: [[UInt8]] = [], id = id
            while id != 0 { path.append(Array(state.name(id))); id = state.parent[Int(id)] }
            return path.reversed()
        }
    }
}
