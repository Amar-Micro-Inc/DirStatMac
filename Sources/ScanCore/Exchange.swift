// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Synchronization

final class Job: Sendable {
    let generation: Int
    /// Not known to be on a local disk, so it may block for a long time.
    let remote: Bool
    let targets: [Target]
    let setup: (@Sendable () -> Void)?

    init(generation: Int, remote: Bool, targets: [Target] = [], setup: (@Sendable () -> Void)? = nil) {
        self.generation = generation
        self.remote = remote
        self.targets = targets
        self.setup = setup
    }
}

/// Carries one setup result back to the coordinator, guarded by the exchange lock.
private final class Box<T: Sendable>: @unchecked Sendable { var value: T? }

/// The only state shared between the coordinator and workers. Jobs, results and threads are all capped.
final class Exchange: @unchecked Sendable {  // fields after the locks are guarded by `mutex`
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let workReady = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private let slotFree = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private let changed = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private var conditions: [UnsafeMutablePointer<pthread_cond_t>] { [workReady, slotFree, changed] }

    /// Read without the lock between filesystem calls; written only with it.
    private let generation = Atomic<Int>(0)
    private let paused = Atomic<Bool>(false)

    private let slots: Int, remoteLimit: Int
    private var jobs: [Job] = [], results: [Batch] = [], spare: [Batch] = []
    private var idle = 0, remoteBusy = 0, started = 0, stopping = false, policyError: Int32 = 0

    init(slots: Int, workers: Int) {
        self.slots = slots
        remoteLimit = max(1, workers - 1)  // one worker always stays available for local disks
        pthread_mutex_init(mutex, nil)
        for condition in conditions { pthread_cond_init(condition, nil) }
    }

    deinit {
        for condition in conditions { pthread_cond_destroy(condition); condition.deallocate() }
        pthread_mutex_destroy(mutex); mutex.deallocate()
    }

    private func locked<T>(_ body: () -> T) -> T {
        pthread_mutex_lock(mutex); defer { pthread_mutex_unlock(mutex) }
        return body()
    }
    private func live(_ generation: Int) -> Bool { !stopping && self.generation.load(ordering: .relaxed) == generation }
    private func isPaused() -> Bool { paused.load(ordering: .relaxed) }
    private func capacity(remote: Bool) -> Int {
        let free = idle - jobs.count
        return max(0, remote ? min(free, remoteLimit - remoteBusy - jobs.count(where: \.remote)) : free)
    }

    // MARK: Worker side

    func workerStarted(policyError error: Int32) {
        locked { started += 1; if error != 0 { policyError = error }; pthread_cond_signal(changed) }
    }

    func nextJob(after finished: Job?) -> Job? {
        locked {
            idle += 1
            if finished?.remote == true { remoteBusy -= 1 }
            pthread_cond_signal(changed)
            while jobs.isEmpty && !stopping { pthread_cond_wait(workReady, mutex) }
            guard !stopping else { return nil }
            idle -= 1
            let job = jobs.removeFirst()
            if job.remote { remoteBusy += 1 }
            return job
        }
    }

    /// Checked before every filesystem call.
    func isRunning(_ generation: Int) -> Bool { self.generation.load(ordering: .relaxed) == generation && !isPaused() }

    /// Returns false if the scan was cancelled.
    func waitWhilePaused(_ generation: Int) -> Bool {
        locked { while isPaused() && live(generation) { pthread_cond_wait(workReady, mutex) }; return live(generation) }
    }

    /// Hands over `batch` once a result slot is free and replaces it with an empty one.
    /// Returns false, with `batch` emptied, if the scan was cancelled.
    func publish(_ batch: inout Batch) -> Bool {
        guard !batch.sections.isEmpty else { return true }
        let generation = batch.generation  // once handed over, the batch belongs to another thread
        let replacement: Batch?? = locked {
            while results.count >= slots && live(generation) { pthread_cond_wait(slotFree, mutex) }
            guard live(generation) else { return nil }
            results.append(batch)
            pthread_cond_signal(changed)
            return .some(spare.popLast())
        }
        guard let replacement else { batch.reset(); return false }
        let next = replacement ?? Batch()
        next.generation = generation
        batch = next
        return true
    }

    // MARK: Coordinator side

    /// Waits until every worker is protected from downloads. Returns an errno value on failure.
    func awaitWorkers(_ count: Int) -> Int32 {
        locked { while started < count { pthread_cond_wait(changed, mutex) }; return policyError }
    }

    /// Runs setup on a worker, so a blocked lookup counts against the thread limit. Nil means cancelled.
    func perform<T: Sendable>(_ generation: Int, _ body: @escaping @Sendable () -> T) -> T? {
        let box = Box<T>()
        let job = Job(generation: generation, remote: true) { [self] in
            let value = body()
            locked { box.value = value; pthread_cond_signal(changed) }
        }
        return locked {
            while live(generation) && (isPaused() || capacity(remote: true) == 0) { pthread_cond_wait(changed, mutex) }
            guard live(generation) else { return nil }
            jobs.append(job)
            pthread_cond_signal(workReady)
            while live(generation) && box.value == nil { pthread_cond_wait(changed, mutex) }
            return live(generation) ? box.value : nil
        }
    }

    /// Waits for results, or for a free worker when there is work to hand out.
    /// Returns how many jobs may be submitted now. Nil means cancelled.
    func collect(_ generation: Int, hasWork: Bool, remote: Bool, into batches: inout [Batch]) -> Int? {
        locked {
            while live(generation) && results.isEmpty && !(hasWork && !isPaused() && capacity(remote: remote) > 0) {
                pthread_cond_wait(changed, mutex)
            }
            guard live(generation) else { return nil }
            swap(&results, &batches)
            pthread_cond_broadcast(slotFree)
            return isPaused() ? 0 : capacity(remote: remote)
        }
    }

    func recycle(_ batches: inout [Batch]) {
        for batch in batches { batch.reset() }
        locked { spare.append(contentsOf: batches.prefix(max(0, slots - spare.count))) }
        batches.removeAll(keepingCapacity: true)
    }

    func submit(_ job: Job) -> Bool {
        locked {
            guard live(job.generation), !isPaused() else { return false }
            jobs.append(job)
            pthread_cond_signal(workReady)
            return true
        }
    }
    func isLive(_ generation: Int) -> Bool { locked { live(generation) } }

    // MARK: Control, from any thread

    /// Starts a new generation. Work from earlier ones is discarded, even if it is still blocked in a system call.
    @discardableResult
    func invalidate(ifCurrent expected: Int? = nil) -> Int {
        locked {
            if let expected, !live(expected) { return generation.load(ordering: .relaxed) }
            let next = generation.add(1, ordering: .relaxed).newValue
            jobs.removeAll(); results.removeAll(); paused.store(false, ordering: .relaxed)
            wakeAll()
            return next
        }
    }

    func setPaused(_ value: Bool) { locked { paused.store(value, ordering: .relaxed); wakeAll() } }
    func stop() { locked { stopping = true; wakeAll() } }
    private func wakeAll() { for condition in conditions { pthread_cond_broadcast(condition) } }
}

/// The body of every worker thread. `probe` lets tests stop or observe a worker before each directory.
func work(_ exchange: Exchange, _ fs: some FileSystem, probe: (@Sendable (String) -> Void)?) {
    let error = fs.workerPolicy()
    exchange.workerStarted(policyError: error)
    guard error == 0 else { return }
    let reader = DirectoryReader(exchange, fs)
    var batch = Batch(), last: Job?
    while let job = exchange.nextJob(after: last) {
        last = job
        job.setup?()
        batch.generation = job.generation
        for target in job.targets {
            if let probe { probe(String(decoding: target.path.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)) }
            guard reader.read(target, into: &batch) else { break }
        }
        _ = exchange.publish(&batch)
    }
}
