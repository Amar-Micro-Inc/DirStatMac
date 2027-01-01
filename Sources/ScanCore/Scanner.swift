// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

public struct Progress: Sendable {
    public var entries = 0
    /// Sum of reported sizes so far. Counts every name of a hard-linked file until the scan settles.
    public var provisionalBytes: UInt64 = 0
    /// Folders found or read since the last report that had any. A folder read again reports none.
    public var folders: LiveChange?
}

/// Runs one scan at a time on a fixed set of threads that outlive each scan, so blocked calls stay counted.
public final class Scanner: Sendable {
    private let exchange: Exchange
    private let entryLimit: Int
    public let workers: Int

    /// The default entry limit keeps the tree within about a quarter of physical memory.
    public convenience init(workers: Int = 4) { self.init(workers: workers, resultSlots: nil) }
    /// One that also reads cloud folders: what they hold on this disk, never what is only online.
    public convenience init(workers: Int, entersCloud: Bool) { self.init(fs: Disk(), workers: workers, resultSlots: nil, entersCloud: entersCloud) }
    private let entersCloud: Bool

    private let fs: any FileSystem
    private final class Start { let run: () -> Void; init(_ run: @escaping () -> Void) { self.run = run } }

    convenience init(workers: Int = 4, resultSlots: Int?, entryLimit: Int? = nil, probe: (@Sendable (String) -> Void)? = nil) {
        self.init(fs: Disk(), workers: workers, resultSlots: resultSlots, entryLimit: entryLimit, probe: probe)
    }

    init(fs: some FileSystem, workers: Int = 4, resultSlots: Int?, entryLimit: Int? = nil, entersCloud: Bool = false, probe: (@Sendable (String) -> Void)? = nil) {
        self.entersCloud = entersCloud
        self.workers = max(1, min(workers, 32))
        var memory: UInt64 = 0, size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &memory, &size, nil, 0)
        self.entryLimit = min(Tree.limit, entryLimit ?? max(1_000_000, Int(memory / 4 / 100)))
        exchange = Exchange(slots: max(1, resultSlots ?? self.workers * 2), workers: self.workers)
        self.fs = fs
        for _ in 0..<self.workers {
            var thread: pthread_t?
            let start = Unmanaged.passRetained(Start { [exchange] in work(exchange, fs, probe: probe) })
            let result = pthread_create(&thread, nil, { Unmanaged<Start>.fromOpaque($0).takeRetainedValue().run(); return nil }, start.toOpaque())
            if result == 0 { pthread_detach(thread!) } else { start.release(); exchange.workerStarted(policyError: result) }
        }
    }

    deinit { exchange.stop() }

    /// Safe from any thread. The running scan returns promptly, even if workers are blocked.
    public func cancel() { exchange.invalidate() }
    /// Cancels for good, even a scan that has not begun yet. Later scans on this scanner return cancelled.
    public func stop() { exchange.stop(); exchange.invalidate() }
    public func pause() { exchange.setPaused(true) }
    public func resume() { exchange.setPaused(false) }

    /// Rebuild a folder in a separate snapshot. Node IDs belong to one snapshot only.
    public func refresh(_ folder: NodeID, in tree: Tree, home: String, progress: ((Progress) -> Void)? = nil) -> Tree {
        guard tree.nodes.contains(folder), tree.kind(folder) == .directory else { return failed(.changed) }
        if folder == 0 { return scan(tree.rootPath, home: home, progress: progress) }
        guard tree.state == .complete || tree.state == .partial,
              // Results relayed from an administrator carry no home. They skip cloud folders in every account by name.
              tree.scanHome == home || tree.scanHome.isEmpty else { return failed(.changed) }
        return run(tree.rootPath, home, Refresh(old: tree, folder: folder), progress)
    }

    private func failed(_ failure: Failure) -> Tree {
        let tree = Tree()
        tree.fail(failure)
        if failure.code == .cancelled { tree.state = .cancelled }
        return tree
    }

    /// Blocks the calling thread, which must not be the main thread of an app. Never touches the disk on that thread.
    public func scan(_ root: String, home: String, progress: ((Progress) -> Void)? = nil) -> Tree {
        run(root, home, nil, progress)
    }

    private func onWorker<T: Sendable>(_ generation: Int, _ work: @escaping @Sendable (any FileSystem) throws(Failure) -> T) throws(Failure) -> T {
        let result = exchange.perform(generation) { [fs] () -> Result<T, Failure> in
            do throws(Failure) { return .success(try work(fs.session(generation))) }
            catch { return .failure(error) }
        }
        guard let result else { throw .cancelled }
        return try result.get()
    }

    private func run(_ root: String, _ home: String, _ refresh: Refresh?, _ progress: ((Progress) -> Void)?) -> Tree {
        let generation = exchange.invalidate(), tree = Tree()
        let policy = exchange.awaitWorkers(workers)
        guard policy == 0 else { return failed(Failure(stage: .policy, code: .policy, errno: policy)) }
        let live: @Sendable () -> Bool = { [exchange] in exchange.waitWhilePaused(generation) }
        do throws(Failure) {
            let scope = try onWorker(generation) { [entersCloud] session throws(Failure) in
                let scope = try Scope(root, home: home, entersCloud: entersCloud, fs: session, isLive: live)
                try refresh?.verify(scope, on: session, live: live)
                return scope
            }
            tree.scanHome = home
            tree.rootPath = scope.rootPath
            var coordinator = Coordinator(tree: tree, exchange: exchange, scope: scope, generation: generation, workers: workers, entryLimit: entryLimit)
            var affected = Set<Identity>()
            if let refresh {
                let parent = try refresh.retain(in: tree, limit: entryLimit, affected: &affected, live: live)
                coordinator.prepare(refresh, parent: parent)
            } else { coordinator.start(reportsFolders: progress != nil) }
            let start = tree.nodes.upperBound
            coordinator.run(progress)
            if let refresh {
                guard exchange.isLive(generation) else { return failed(.cancelled) }
                if let failure = coordinator.stopReason {
                    exchange.invalidate(ifCurrent: generation)
                    return failed(failure)
                }
                try onWorker(generation) { [affected] session throws(Failure) in
                    try refresh.reconcile(tree, from: start, affected: affected, scope: scope, on: session, live: live)
                    try refresh.verify(scope, on: session, live: live)
                }
            }
            coordinator.finish()
            return tree
        } catch { return failed(error) }
    }
}

/// Owns the tree during a scan. Performs no filesystem access itself.
private struct Coordinator {
    let tree: Tree, exchange: Exchange, scope: Scope, generation: Int, workers: Int, entryLimit: Int

    /// Directories waiting to be read, linked through the tree itself.
    var pending = Tree.none, pendingCount = 0, outstanding = 0
    var counters = Progress()
    /// Only for someone who watches.
    private var live: Tally?, gain = Tally.Gain()
    /// Startup disk: folders being entered through a verified link, those already read, and the Data volume kept for last.
    var crossing: [NodeID: Identity] = [:], reached: Set<Identity> = [], dataNode = Tree.none, dataPending = false

    init(tree: Tree, exchange: Exchange, scope: Scope, generation: Int, workers: Int, entryLimit: Int) {
        (self.tree, self.exchange, self.scope) = (tree, exchange, scope)
        (self.generation, self.workers, self.entryLimit) = (generation, workers, entryLimit)
    }

    private var refreshParent = Tree.none, selectedName: [UInt8] = []

    private(set) var stopReason: Failure?

    // A failed parent listing cannot establish whether the selection vanished.
    // Inside the selection use normal partial-scan semantics.
    private mutating func abortRefresh(_ failure: Failure, at node: NodeID) -> Bool {
        guard refreshParent != Tree.none, node == refreshParent || failure.code == .resourceLimit else { return false }
        stopReason = failure
        return true
    }

    mutating func prepare(_ refresh: Refresh, parent: NodeID) {
        refreshParent = parent
        if scope.dataRoot != nil {
            let targets = Set(scope.crossings.values)
            for node in tree.nodes where tree.kind(node) == .directory {
                guard let id = tree.identity(node) else { continue }
                if id == scope.dataRoot { dataNode = node }
                if targets.contains(id) && !tree.isExcluded(node) { reached.insert(id) }
            }
        }
        guard !refresh.old.isExcluded(refresh.folder) else { return }
        selectedName = Array(refresh.old.name(refresh.folder))
        enqueue(parent)
    }

    mutating func start(reportsFolders: Bool) {
        if reportsFolders { live = Tally() }
        live?.found(UnsafeRawBufferPointer(start: nil, count: 0), in: Tree.none)
        _ = tree.append(name: UnsafeRawBufferPointer(start: nil, count: 0), parent: Tree.none,
                        flags: NodeFlags(kind: .directory, volume: volume(scope.root.volume)), fileID: scope.root.fileID,
                        allocated: 0, logical: 0, modified: 0, account: scope.rootAccount)
        enqueue(0)
        gain = Tally.Gain()
    }

    mutating func run(_ progress: ((Progress) -> Void)?) {
        var batches: [Batch] = []
        while stopReason == nil && (pendingCount > 0 || outstanding > 0 || dataPending) {
            if pendingCount == 0 && outstanding == 0 {
                // Everything reachable by a familiar path is done; read what only the Data volume shows.
                enqueue(dataNode)
                dataPending = false
            }
            guard let free = exchange.collect(generation, hasWork: pendingCount > 0, remote: scope.remote, into: &batches) else { break }
            for batch in batches where stopReason == nil && exchange.isLive(generation) { merge(batch) }
            exchange.recycle(&batches)
            for _ in 0..<free where stopReason == nil && pendingCount > 0 { dispatch() }
            if let progress, exchange.isLive(generation) {
                counters.folders = live?.take(now: pendingCount == 0)
                progress(counters)
            }
        }
    }

    func finish() {
        var cancelled = !exchange.isLive(generation)
        if scope.dataRoot != nil && dataNode == Tree.none && stopReason == nil && !cancelled {
            skip(0, Failure(stage: .lookup, code: .unsafeScope, errno: nil), as: .partial)
        }
        tree.settle()
        // Totals take a moment on a large tree; a cancel during that time still counts.
        cancelled = cancelled || !exchange.isLive(generation)
        if cancelled {
            tree.record(Event(node: 0, stage: .control, code: .cancelled))
            tree.flags[0].formUnion(.upward)
        } else if stopReason != nil { exchange.invalidate(ifCurrent: generation) }
        tree.state = cancelled ? .cancelled : tree.eventCounts.isEmpty ? .complete : .partial
    }

    /// A scan meets very few volumes: the root's own and, for the startup disk, its Data volume.
    private func volume(_ id: UInt64) -> Int {
        if let index = tree.volumes.firstIndex(of: id) { return index }
        tree.volumes.append(id)
        return tree.volumes.count - 1
    }

    private mutating func enqueue(_ node: NodeID) {
        tree.flags[node].insert(.unfinished)
        tree.pendingNext[tree.detail[node]] = pending
        pending = node
        pendingCount += 1
        // The Data volume was counted when it was found, or it would look finished while it waits.
        if node != dataNode { countJob(node) }
    }

    private mutating func countJob(_ node: NodeID) {
        let index = tree.detail[node]
        live?.add(Tally.Gain(jobs: 1), to: index)
        gain.jobs += 1
    }

    /// Adds what was gained in a folder to it and to every folder above it.
    private mutating func spreadGain(from node: NodeID) {
        defer { gain = Tally.Gain() }
        guard live != nil else { return }
        var next = node
        while next != Tree.none {
            let index = tree.detail[next]
            live!.add(gain, to: index)
            next = tree.parent[next]
        }
    }

    private mutating func dispatch() {
        var targets: [Target] = [], next = pending
        let count = max(1, min(16, pendingCount / (workers * 2)))
        targets.reserveCapacity(count)
        for _ in 0..<count {
            let node = next, identity = tree.identity(node)!
            next = tree.pendingNext[tree.detail[node]]
            targets.append(Target(node: node, path: tree.absolutePath(node).map { CChar(bitPattern: $0) } + [0], expected: identity,
                                  verifyFirst: node == refreshParent || node == 0 || scope.protectsCloud || scope.entersCloud || scope.dataRoot != nil || identity.volume == scope.systemVolume || tree.flags[node].contains(.verifyMount),
                                  reached: dataNode != Tree.none && !dataPending ? reached : []))
        }
        if exchange.submit(Job(generation: generation, remote: scope.remote, targets: targets)) {
            pending = next
            pendingCount -= targets.count
            outstanding += targets.count
        }
    }

    private mutating func merge(_ batch: Batch) {
        batch.names.withUnsafeBytes { names in
            var entry = 0, failure = 0
            for section in batch.sections {
                let hasOutput = entry < section.entryEnd
                while entry < section.entryEnd && stopReason == nil { add(batch.entries[entry], names, to: section.node); entry += 1 }
                guard stopReason == nil else { return }
                while failure < section.failureEnd {
                    let item = batch.failures[failure]
                    failure += 1
                    if section.node == refreshParent && !item.name.isEmpty && !names[item.name].elementsEqual(selectedName) { continue }
                    if abortRefresh(item.failure, at: section.node) { return }
                    tree.record(Event(node: section.node, name: Array(names[item.name]), stage: item.failure.stage, code: item.failure.code, errno: item.failure.errno))
                    tree.flags[section.node].formUnion([.partial, .incompleteA, .incompleteL])
                }
                // Once any of it is shown at its familiar path, the Data volume pass must not show it again.
                if let identity = crossing[section.node], hasOutput || section.finished && section.failure == nil {
                    reached.insert(identity)
                }
                if let failure = section.failure, abortRefresh(failure, at: section.node) { return }
                if section.finished { finish(section) }
                spreadGain(from: section.node)
            }
        }
    }

    private mutating func finish(_ section: Batch.Section) {
        let node = section.node
        outstanding -= 1
        gain.jobs -= 1
        tree.flags[node].remove(.unfinished)
        let linked = crossing.removeValue(forKey: node)
        guard let failure = section.failure else { return }
        // The Data volume pass may still show this folder, so only one of the two rows may claim its identity.
        if linked != nil && tree.firstChild[node] == Tree.none { tree.flags[node].insert(.noFileID) }
        skip(node, failure, as: failure.code == .datalessDir || failure.code == .volumeExcluded ? .excluded : tree.firstChild[node] == Tree.none ? .unlisted : .partial)
    }

    private func move(_ node: NodeID, to identity: Identity) {
        tree.fileID[node] = identity.fileID
        tree.flags[node] = tree.flags[node].on(volume: volume(identity.volume))
    }

    private func skip(_ node: NodeID, _ failure: Failure, as status: NodeFlags) {
        tree.flags[node].formUnion([status, .incompleteA, .incompleteL])
        tree.record(Event(node: node, stage: failure.stage, code: failure.code, errno: failure.errno, fields: failure.missing.names))
    }

    private mutating func add(_ entry: Entry, _ names: UnsafeRawBufferPointer, to parent: NodeID) {
        let name = UnsafeRawBufferPointer(rebasing: names[Int(entry.nameStart)..<Int(entry.nameStart) + Int(entry.nameLength)])
        // Relist the verified parent to distinguish a vanished folder from
        // an inaccessible one. Siblings stay exactly as previously measured.
        if parent == refreshParent && !name.elementsEqual(selectedName) { return }
        let volume = tree.flags[parent].volume
        let identity = entry.missing.contains(.fileID) ? nil : Identity(volume: tree.volumes[volume], fileID: entry.fileID)

        var flags = NodeFlags(kind: entry.kind, volume: volume)
        if entry.flags & datalessFlag != 0 { flags.insert(.dataless) }
        if !entry.missing.isEmpty { flags.formUnion(NodeFlags(missing: entry.missing, kind: entry.kind)) }
        guard tree.entryCount < entryLimit,
              let node = tree.append(name: name, parent: parent, flags: flags, fileID: entry.fileID, allocated: entry.allocated,
                                     logical: entry.logical, modified: entry.modified, account: entry.account) else {
            stopReason = .limit
            return skip(parent, .limit, as: .partial)
        }
        counters.entries += 1
        let (total, overflow) = counters.provisionalBytes.addingReportingOverflow(entry.allocated)
        counters.provisionalBytes = overflow ? .max : total
        gain.bytes &+= entry.allocated
        if entry.kind == .directory {
            gain.folders += 1
            let index = tree.detail[parent]
            live?.found(name, in: index)
        } else if entry.kind == .file { gain.files += 1 }
        guard entry.kind == .directory || entry.kind == .unknown else {
            if entry.links > 1 || entry.missing.contains(.links) { tree.linkCounts[node] = entry.links }
            if !entry.missing.isEmpty {
                tree.flags[node].insert(.partial)
                tree.record(Event(node: node, stage: .entry, code: .missingMetadata, fields: entry.missing.names))
            }
            return
        }

        // Decide from the listing alone whether this directory may be opened.
        func exclude(_ code: Code) { skip(node, Failure(stage: .lookup, code: code, errno: nil), as: .excluded) }
        if flags.contains(.dataless) { return exclude(.datalessDir) }
        if let data = scope.dataRoot, entry.kind == .directory, name.elementsEqual("Data".utf8), tree.path(node) == Scope.dataPath {
            move(node, to: data)
            // Its identity was verified during setup, whatever this listing left out.
            tree.flags[node].subtract([.noFileID, .noFlags])
            tree.flags[node].insert(.unfinished)
            dataNode = node
            dataPending = true
            countJob(node)
            return
        }
        if let code = scope.cloudVeto(identity, name: name, path: { tree.absolutePath(node) }) { return exclude(code) }
        if scope.dataRoot != nil && entry.kind == .directory {
            let path = tree.absolutePath(node)
            if let failure = scope.unsafeCrossings[path] { return skip(node, failure, as: .excluded) }
            if let target = scope.crossings[path] {
                crossing[node] = target
                move(node, to: target)
                tree.flags[node].subtract([.noFileID, .noFlags])
                return enqueue(node)
            }
        }
        if entry.isMount == true { return exclude(.volumeExcluded) }
        if entry.isMount == nil { tree.flags[node].insert(.verifyMount) }
        if !entry.missing.isEmpty || entry.kind == .unknown {
            return skip(node, Failure(stage: .entry, code: .missingMetadata, errno: nil, missing: entry.missing), as: .unlisted)
        }
        enqueue(node)
    }
}
