// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Quartz
import ScanCore

extension Report {
    func canPreview(_ nodes: [NodeID]) -> Bool {
        guard !administrator, !nodes.isEmpty else { return false }
        let tree = fullTree
        return nodes.allSatisfy { id in
            guard self.tree.nodes.contains(id) else { return false }
            let node = original(id)
            guard tree.kind(node) == .file, tree.identity(node) != nil else { return false }
            for step in sequence(first: node, next: tree.parent) {
                if tree.isExcluded(step) || tree.isDataless(step) != false { return false }
            }
            return !tree.path(node).lowercased().pathParts.dropLast().contains {
                ["cloudstorage", "mobile documents", "dropbox", "icloud drive", "google drive", "googledrive"].contains($0)
                    || $0.hasPrefix("onedrive")
            }
        }
    }

    /// Called only on request. Recheck the parent and file identities without following links or opening contents.
    func previewURLs(_ nodes: [NodeID]) -> [URL] {
        guard canPreview(nodes), forbidDownloads(wholeProcess: false) == 0 else { return [] }
        var urls = [URL]()
        for id in nodes {
            let node = original(id), path = fullTree.path(node)
            guard !Task.isCancelled, let parent = fullTree.parent(of: node).flatMap(fullTree.identity),
                  let current = Inspection.read(path, parent: parent), current.kind == .file, !current.onlineOnly,
                  current.identity == fullTree.identity(node) else { return [] }
            urls.append(URL(filePath: path, directoryHint: .notDirectory))
        }
        return urls
    }
}

@MainActor final class Preview: NSObject, @preconcurrency QLPreviewPanelDataSource {
    private var work: Task<Void, Never>?
    private(set) var urls = [URL]()
    weak var panel: QLPreviewPanel?
    var present: () -> Void = { QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil) }

    func stop() {
        work?.cancel()
        panel?.orderOut(nil)
        urls.removeAll()
    }

    func toggle(_ report: Report, _ nodes: [NodeID]) {
        let visible = panel?.isVisible == true
        stop()
        guard !visible else { return }
        work = Task { [weak self] in
            let check = Task.detached { report.previewURLs(nodes) }
            let items = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
            guard !Task.isCancelled, !items.isEmpty, let self else { return }
            urls = items
            present()
            panel?.reloadData()
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        urls.indices.contains(index) ? urls[index] as NSURL : nil
    }
}

extension WindowController {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { MainActor.assumeIsolated { !preview.urls.isEmpty } }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            preview.panel = panel
            panel.dataSource = preview
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            preview.panel = nil
        }
    }
}
