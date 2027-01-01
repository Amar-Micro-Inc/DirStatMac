// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Interface
import ScanCore
import SwiftUI
import Trash

/// The only way to the Trash: reads the items again, shows Before You Delete, asks, moves, and reports.
@MainActor @Observable final class TrashSheet {
    enum Stage {
        case checking, refused(TrashRefusal), ready(TrashPlan, [Fact]), moving, finished([TrashOutcome])
        /// Not movable as this account. An administrator can, after the same warnings.
        case elevate([AdminTrash.Item], [Fact])
    }
    /// Moves items as administrator and says what became of each, or nil when the password was refused.
    /// `stop` ends the password request, and lets no further item start once one is under way.
    typealias Elevated = (run: @Sendable ([AdminTrash.Item]) -> [TrashOutcome]?, stop: @Sendable () -> Void)
    @ObservationIgnored private let elevated: Elevated?
    /// In administrator mode nothing is asked. The one exception is what macOS or a whole account needs: that is shown first.
    @ObservationIgnored private let asks: Bool
    fileprivate let isAdministrator: Bool
    @ObservationIgnored private let tree: Tree
    private(set) var stage = Stage.checking { didSet { fit() } }
    let name: String
    /// The selection in the full scan.
    let originals: [NodeID]
    /// Closed to read the changed items again.
    private(set) var needsUpdate = false
    /// How much of the window the facts really take, and how much they need before they scroll.
    fileprivate(set) var factsHeight: CGFloat = 0
    private(set) var factsNeed: CGFloat = 0
    /// Moving is refused while they are not on screen.
    var factsAreShown: Bool { window.sheetParent != nil && window.isVisible && factsNeed > 0 && factsHeight >= min(factsNeed, 300) - 1 }
    @ObservationIgnored private let trash: Trash
    @ObservationIgnored private let onClose: ([TrashOutcome]) -> Void
    @ObservationIgnored private var outcomes: [TrashOutcome] = []
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var wantsToClose = false
    @ObservationIgnored private var isElevating = false
    @ObservationIgnored private(set) var window: NSWindow!

    init(_ nodes: [NodeID], in report: Report, home: String, trash: Trash = Trash(), elevated: Elevated? = nil, isAdministrator: Bool = false, onClose: @escaping ([TrashOutcome]) -> Void) {
        (self.trash, self.onClose, self.elevated, self.isAdministrator) = (trash, onClose, elevated, isAdministrator)
        tree = report.fullTree
        asks = !isAdministrator || nodes.contains { Advice.isVital(report.fullTree.path(report.original($0)), home: home) }
        name = nodes.count == 1 ? "“\(FactPane.name(nodes, in: report))”" : FactPane.name(nodes, in: report)
        originals = nodes.map(report.original)
        let content = NSHostingController(rootView: TrashView(sheet: self))
        content.sizingOptions = []
        window = NSWindow(contentViewController: content)
        window.title = "Move to Trash"
        fit()
        let tree = report.fullTree, originals = originals
        Task { [weak self] in
            async let facts = FactPane.facts(about: nodes, in: report, home: home)
            let plan = await blocking { () -> Result<TrashPlan, TrashRefusal> in
                do throws(TrashRefusal) { return .success(try trash.prepare(originals, in: tree, home: home)) }
                catch { return .failure(error) }
            }
            let found = await facts
            guard let self, !isClosed else { return }
            switch plan {
            case .success(let plan):
                let list = NSHostingController(rootView: list(found, plan))
                factsNeed = list.sizeThatFits(in: NSSize(width: 10_000, height: 10_000)).height
                stage = .ready(plan, found)
                if !asks { begin() }
            case .failure(let refusal):
                // One item already in this account's own Trash stops the whole selection, wherever in it that item is.
                if let own = originals.map(tree.path).first(where: { AdminTrash.isInOwnTrash($0, home: home) }) { return stage = .refused(.alreadyInTrash(own)) }
                // What this account may not move, an administrator may. The warnings are the same, and the choice is theirs.
                guard elevated != nil, let why = refusal.administratorNote(home: home), let items = await blocking({ AdminTrash.items(originals, in: tree) }),
                      !isClosed else { return stage = .refused(refusal) }
                let facts = [Fact(.caution, "Needs an administrator", why + (isAdministrator ? " DirStatMac will move it to your Trash as administrator." : " DirStatMac will ask for an administrator password and move it to your Trash."))] + found
                let list = NSHostingController(rootView: list(facts, count: items.count, first: items[0].path))
                factsNeed = list.sizeThatFits(in: NSSize(width: 10_000, height: 10_000)).height
                stage = .elevate(items, facts)
                if !asks { begin() }
            }
        }
    }

    /// Asks first, so that the warnings never read like a refusal.
    fileprivate func list(_ facts: [Fact], _ plan: TrashPlan) -> FactList { list(facts, count: plan.items.count, first: plan.items[0].path) }
    fileprivate func list(_ facts: [Fact], count: Int, first: String) -> FactList {
        // A folder and something inside it are one move.
        let name = count == 1 ? "“\(first.pathParts.last ?? "")”" : "\(count) items"
        return FactList(heading: "Move \(name) to the Trash?", title: "Before you delete, read this:", facts: facts)
    }

    /// The window follows its text. Left alone it keeps its first height and squeezes the facts out of sight.
    private func fit() {
        guard let content = window?.contentViewController as? NSHostingController<TrashView> else { return }
        content.view.layoutSubtreeIfNeeded()
        window.setContentSize(content.sizeThatFits(in: NSSize(width: 10_000, height: 760)))
    }

    /// Only from the button under the facts.
    func move() { if factsAreShown { begin() } }

    private func begin() {
        if case .elevate(let items, let facts) = stage, let elevated {
            isElevating = true
            stage = .moving
            Task {
                // A refused password changes nothing, and the question is still there. Quit, if it was waiting, is called off.
                let answer = await blocking({ elevated.run(items) })
                isElevating = false
                guard let result = answer else {
                    stage = .elevate(items, facts)
                    whenMoved?(false)
                    whenMoved = nil
                    // Cancelled while the password was being asked for: the sheet goes, as it was told to.
                    if wantsToClose { close() }
                    return
                }
                outcomes = result
                stage = .finished(result)
                whenMoved?(!result.contains { if case .moved = $0 { false } else { true } })
                whenMoved = nil
                if !result.contains(where: { if case .moved = $0 { false } else { true } }) { close() }
            }
            return
        }
        guard case .ready(let plan, _) = stage else { return }
        stage = .moving
        Task { [trash] in
            outcomes = await blocking { trash.move(plan) }
            await retry()
            let isDone = outcomes.allSatisfy { if case .moved = $0 { true } else { false } }
            stage = .finished(outcomes)
            whenMoved?(!outcomes.contains { if case .moved = $0 { false } else if case .notTried = $0 { false } else { true } })
            whenMoved = nil
            if isDone { close() }
        }
    }

    /// In administrator mode, what this account turned out not to be allowed to move is moved as administrator.
    private func retry() async {
        guard isAdministrator, let elevated, !wantsToClose else { return }
        // Only what certainly stayed where it was. A move that could not be confirmed is never tried again.
        let left = outcomes.compactMap { switch $0 { case .denied(let item, _), .refused(let item, .notFullyRead): item.node; default: nil } }
        guard !left.isEmpty, let items = await blocking({ [tree] in AdminTrash.items(left, in: tree) }), !wantsToClose else { return }
        isElevating = true
        let answer = await blocking { elevated.run(items) } ?? []
        isElevating = false
        // Whatever came of it is the answer, also when that is not known.
        for outcome in answer { if let index = outcomes.firstIndex(where: { $0.item.node == outcome.item.node }) { outcomes[index] = outcome } }
    }

    func update() {
        needsUpdate = true
        close()
    }

    var isMoving: Bool { if case .moving = stage { true } else { false } }
    /// Told once the move under way has ended, and whether there is no problem left to read about.
    @ObservationIgnored var whenMoved: ((Bool) -> Void)?

    /// While moving, this stops before the next item and the sheet stays to say what happened.
    func close() {
        trash.cancel()
        if isMoving {
            wantsToClose = true
            // Only a request that is really under way is told to stop. A stop kept for later would end the next one.
            if isElevating { elevated?.stop() }
            return
        }
        guard !isClosed else { return }
        isClosed = true
        window.sheetParent?.endSheet(window)
        onClose(outcomes)
        // The window's content holds this object, which holds the window.
        window.contentViewController = nil
    }
}

/// Runs work that waits for the disk on a thread of its own.
private func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { done in Thread.detachNewThread { done.resume(returning: work()) } }
}

extension TrashRefusal {
    /// Why an administrator is needed, for the refusals an administrator can overrule.
    func administratorNote(home: String) -> String? {
        switch self {
        case .notFullyRead: "Your account can’t open or change this."
        case .protected: "macOS or someone’s account may need this."
        case .cloud: "This is in a cloud folder, so deleting it can also delete it online and on other devices."
        case .onlineOnly: "This is stored online only, so deleting it may remove the only copy."
        case .alreadyInTrash(let path) where AdminTrash.isInAnothersTrash(path, home: home): "This is in another account’s Trash, which you can’t empty in Finder."
        default: nil
        }
    }
    var text: String {
        switch self {
        case .nothing: "Nothing is selected."
        case .wholeScan: "This is the folder you scanned. Select something inside it, or scan the folder it is in."
        case .unfinished: "The scan was stopped before it finished. Choose Rescan, then try again."
        case .protected(let path): "macOS or someone’s account needs this folder. You can still open it and move things inside it.\n\(path)"
        case .cloud(let path): "This is in a cloud folder, where deleting can also remove it from your online account and other devices. Use Finder or the cloud app instead.\n\(path)"
        case .onlineOnly(let path): "This is stored online only, so removing it would free almost nothing here and might delete the only copy.\n\(path)"
        case .notFullyRead(let path): "Your account can’t open everything in here, so DirStatMac can’t tell you what you would lose. Part of it may belong to someone else, or macOS may protect it.\n\(path)"
        case .changed(let path): "Something in here changed after the scan, so the size and warnings are out of date. Once the list is updated, you can try again.\n\(path)"
        case .alreadyInTrash(let path): "This is already in the Trash. Emptying the Trash in Finder may free its space.\n\(path)"
        case .cancelled: "Cancelled. Nothing was moved."
        }
    }
}

fileprivate struct TrashView: View {
    let sheet: TrashSheet

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch sheet.stage {
            case .checking: working("Reading \(sheet.name) again…")
            case .moving: working("Moving to the Trash…")
            case .refused(let reason): message("\(sheet.name) \(sheet.originals.count == 1 ? "was" : "were") not moved", reason.text)
            case .ready(let plan, let facts):
                sheet.list(facts, plan)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheet.factsHeight = $0 }
                Divider()
                summary(plan)
            case .elevate(let items, let facts):
                sheet.list(facts, count: items.count, first: items[0].path)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheet.factsHeight = $0 }
                Divider()
                paths(items.map(\.path), title: items.count == 1 && !items[0].isFolder ? "1 file" : "\(items.reduce(0) { $0 + $1.inside + 1 }.formatted()) items in all, as scanned",
                      note: "It goes to your own Trash. Emptying the Trash may ask for the password again.")
            case .finished(let outcomes): message(outcomes.title, (outcomes.compactMap(\.problem) + outcomes.compactMap(\.success)).joined(separator: "\n\n"))
            }
            HStack {
                Spacer()
                // Return means the safe choice.
                Button(isOver ? "Close" : "Cancel") { sheet.close() }.keyboardShortcut(.defaultAction)
                if case .refused(.changed) = sheet.stage { Button("Update List") { sheet.update() } }
                if case .ready = sheet.stage { Button("Move to Trash", role: .destructive) { sheet.move() }.disabled(!sheet.factsAreShown) }
                if case .elevate = sheet.stage { Button(sheet.isAdministrator ? "Move to Trash" : "Move as Admin…", role: .destructive) { sheet.move() }.disabled(!sheet.factsAreShown) }
            }
            .padding(14)
        }
        .font(.system(size: Preferences.shared.fontSize))
        .frame(width: 26 * Preferences.shared.fontSize + 40)
        .onExitCommand { sheet.close() }
    }

    private var isOver: Bool {
        switch sheet.stage { case .refused, .finished: true; default: false }
    }
    private func working(_ text: String) -> some View {
        HStack(spacing: 10) { ProgressView().controlSize(.small); Text(text).lineLimit(2).truncationMode(.middle) }.padding(14)
    }
    private func message(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            scrolling { Text(detail).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(14)
    }
    /// As tall as its content up to a limit, so that the buttons stay in reach.
    private func scrolling(_ content: () -> some View) -> some View {
        let content = content().frame(maxWidth: .infinity, alignment: .leading)
        return AtMost(height: 200) { ViewThatFits(in: .vertical) { content; ScrollView { content } } }
    }
    private func summary(_ plan: TrashPlan) -> some View {
        paths(plan.items.map(\.path), title: plan.summary, note: "You can put it back from the Trash until you empty it.")
    }
    private func paths(_ paths: [String], title: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).bold()
            scrolling {
                LazyVStack(alignment: .leading) {
                    ForEach(Array(paths.enumerated()), id: \.offset) { Text($1).lineLimit(1).truncationMode(.middle).help($1).foregroundStyle(.secondary) }
                }
            }
            Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
    }
}

/// Limits the height without filling it, as a frame would.
private struct AtMost: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: min(proposal.height ?? height, height)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension TrashPlan {
    @MainActor var summary: String {
        let files = items.reduce(0) { $0 + $1.files }, folders = items.reduce(0) { $0 + $1.folders + ($1.isFolder ? 1 : 0) }
        let bytes = items.reduce(0) { $0 + $1.bytes }
        let parts = [(files, "file"), (folders, "folder")].filter { $0.0 > 0 }.map { "\($0.formatted()) \($1)\($0 == 1 ? "" : "s")" }
        return parts.joined(separator: " and ") + ", using " + Format.size(bytes)
    }
}

extension [TrashOutcome] {
    var title: String {
        let moved = count { $0.problem == nil }
        if moved == 0 { return contains { if case .failed = $0 { true } else { false } } ? "The move could not be confirmed" : "Nothing was moved" }
        return "\(moved) of \(count) items were moved to the Trash"
    }
}

extension TrashOutcome {
    /// Nil when the item was moved.
    var problem: String? {
        switch self {
        case .moved: nil
        case .refused(_, let refusal): refusal.text
        case .failed(let item, let reason), .denied(let item, let reason): "\(item.path)\n\(reason)"
        case .notTried(let item): "\(item.path)\nStopped before this one."
        }
    }
    var success: String? { if case .moved(let item) = self { "\(item.path)\nMoved to the Trash." } else { nil } }
}
