// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Interface
import ScanCore
import SwiftUI

/// "Before You Delete": a pop-up beside the selection with what the scan knows about deleting it.
/// Any future command that deletes must show these facts first.
@MainActor final class FactPane: NSObject, NSPopoverDelegate {
    private(set) var title = ""
    private(set) var facts: [Fact] = []
    private(set) var action: FactList.Action?
    private var working: Task<Void, Never>?
    let popover = NSPopover()
    private let content = NSHostingController(rootView: FactList(heading: "", title: "", facts: []))

    override init() {
        super.init()
        popover.delegate = self
        popover.behavior = .transient
        content.sizingOptions = []
        popover.contentViewController = content
    }

    func close() {
        working?.cancel()
        popover.close()
        if !title.isEmpty { content.rootView = FactList(heading: "", title: "", facts: []) }
        (title, facts, action) = ("", [], nil)
    }

    func show(_ nodes: [NodeID], in report: Report, home: String, beside rect: NSRect, of view: NSView) {
        close()
        guard !nodes.isEmpty, nodes.allSatisfy(report.tree.nodes.contains) else { return }
        working = Task { [weak self] in
            let access = report.administrator ? [Fact(.caution, "Administrator access",
                "DirStatMac measured this selection with administrator permission. Your account may not have access to it.")] : []
            let found = access + (await Self.facts(about: nodes, in: report, home: home))
            guard !Task.isCancelled, let self else { return }
            present("Before You Delete", Self.name(nodes, in: report), found, beside: rect, of: view)
        }
    }

    static func name(_ nodes: [NodeID], in report: Report) -> String {
        nodes.count == 1 ? report.tree.displayName(nodes[0]) : "\(nodes.count) items"
    }

    /// Everything to know before deleting. Deleting ignores the person filter, so this does too.
    static func facts(about nodes: [NodeID], in report: Report, home: String) async -> [Fact] {
        await Task.detached(priority: .userInitiated) {
            let hidden = nodes.contains(where: report.hidesPart) ? [Fact(.caution, "More than you see here",
                "\(nodes.count == 1 ? "This" : "A selected") folder also holds items that the filter is hiding. Deleting it deletes those too.")] : []
            return hidden + Advice.facts(about: nodes.map(report.original), in: report.fullTree, home: home)
        }.value
    }

    /// Under a toolbar button, or beside `view` when the toolbar does not show it.
    func present(_ heading: String, _ title: String, _ facts: [Fact], under item: NSToolbarItem?, or view: NSView, action: FactList.Action?) {
        fill(heading, title, facts, action)
        if let item, item.isVisible { popover.show(relativeTo: item) } else { popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY) }
    }

    func present(_ heading: String, _ title: String, _ facts: [Fact], beside rect: NSRect, of view: NSView) {
        fill(heading, title, facts, nil)
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    /// New text for an open pop-up that has a button. Once dismissed, nothing brings it back.
    func update(_ heading: String, _ title: String, _ facts: [Fact]) {
        guard popover.isShown, content.rootView.heading == heading, let action else { return }
        (self.title, self.facts) = (title, facts)
        content.rootView = FactList(heading: heading, title: title, facts: facts, action: action)
        popover.contentSize = content.sizeThatFits(in: NSSize(width: 10_000, height: 640))
    }

    /// A click elsewhere dismisses it without `close`. Opening another one first also ends here, with that one already on screen.
    func popoverDidClose(_ notification: Notification) {
        if !popover.isShown { (title, facts, action) = ("", [], nil) }
    }

    private func fill(_ heading: String, _ title: String, _ facts: [Fact], _ action: FactList.Action?) {
        close()
        (self.title, self.facts, self.action) = (title, facts, action)
        // Measured before it opens, so it is never shorter than its text.
        content.rootView = FactList(heading: heading, title: title, facts: facts, action: action)
        popover.contentSize = content.sizeThatFits(in: NSSize(width: 10_000, height: 640))
    }
}

struct FactList: View {
    let heading: String
    let title: String, facts: [Fact]
    typealias Action = (title: String, run: () -> Void)
    var action: Action?

    /// As tall as its text, and scrolling only when that would not fit in the height offered.
    var body: some View {
        ViewThatFits(in: .vertical) {
            list
            ScrollView { list }
        }
        .frame(width: 26 * Preferences.shared.fontSize + 40)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading).font(.headline).lineLimit(2).truncationMode(.middle)
            Text(title).lineLimit(2).truncationMode(.middle)
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fact.title).bold()
                        Text(fact.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } icon: { icon(fact.level) }
                .accessibilityElement(children: .combine)
            }
            if let action { Button(action.title, action: action.run) }
        }
        .font(.system(size: Preferences.shared.fontSize))
        .textSelection(.enabled)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func icon(_ level: Fact.Level) -> some View {
        let (name, color, spoken) = switch level {
        case .stop: ("xmark.octagon.fill", Color.red, "Stop")
        case .caution: ("exclamationmark.triangle.fill", Color.orange, "Caution")
        case .note: ("info.circle", Color.secondary, "Note")
        }
        return Image(systemName: name).foregroundStyle(color).accessibilityLabel(spoken)
    }
}
