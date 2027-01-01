// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import ScanCore

func size(_ bytes: UInt64) -> String {
    var value = Double(bytes), unit = 0
    let units = ["B", "KB", "MB", "GB", "TB", "PB"]
    while value >= 1000 && unit < units.count - 1 { value /= 1000; unit += 1 }
    return unit == 0 ? "\(bytes) B" : "\((value * 10).rounded() / 10) \(units[unit])"
}

private func pad(_ text: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - text.count)) + text }

func report(_ tree: Tree, top: Int, elapsed: Duration) {
    guard !tree.isEmpty else {
        let event = tree.events.first
        if event?.code == .selectedLink { return print("The selected path contains a symbolic link. Use the full path to its destination.") }
        if event?.code == .cloudExcluded { return print("This leads to a cloud folder. To scan it, give its own full path.") }
        return print("Scan failed: \(event?.code.rawValue ?? "unknown")\(event?.errno.map { " (\(String(cString: strerror($0))))" } ?? "")")
    }
    let complete = tree.isComplete(0)
    func total(_ value: UInt64?, _ complete: Bool) -> String { value.map { (complete ? "" : "at least ") + size($0) } ?? "unknown size" }
    print("\(printable(tree.rootPath)): \(total(tree.allocation(0), complete.allocation)) on disk, \(total(tree.logicalSize(0), complete.logical)) logical")
    print("\(tree.fileCount) files, \(tree.directoryCount) folders, \(tree.state.rawValue), \(elapsed.formatted)")
    if tree.onlineBytes > 0 { print("Online only: \(tree.onlineComplete ? "" : "at least ")\(size(tree.onlineBytes)), not on this Mac") }

    func list(_ title: String, _ nodes: [NodeID]) {
        guard !nodes.isEmpty else { return }
        print("\n\(title)")
        for node in nodes {
            print("\(pad(size(tree.allocation(node) ?? 0), 10))  \(printable(tree.path(node)))\(tree.isShared(node) ? "  (shared by hard links)" : "")")
        }
    }
    list("Largest items here", largest(top, of: tree, in: tree.children(of: 0)) )
    list("Largest files", largest(top, of: tree, in: tree.nodes.lazy.filter { tree.kind($0) == .file }))

    guard !tree.events.isEmpty else { return }
    print("\nNot fully measured: " + tree.eventCounts.map { "\($0.value) \($0.key.rawValue)" }.sorted().joined(separator: ", "))
    // Cloud folders first: they are the ones the user can choose to scan.
    for event in (tree.events.filter { $0.code == .cloudExcluded } + tree.events.filter { $0.code != .cloudExcluded }).prefix(top) {
        print("  \(event.code.rawValue): \(printable(event.node.map(tree.path) ?? tree.rootPath))")
    }
}

/// File names may contain control characters, which could disguise terminal output.
private func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? "\u{FFFD}" : $0 }))
}

private func largest(_ count: Int, of tree: Tree, in nodes: some Sequence<NodeID>) -> [NodeID] {
    guard count > 0 else { return [] }
    return nodes.compactMap { node in tree.allocation(node).map { (node, $0) } }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(count).map(\.0)
}

private extension Duration {
    var formatted: String { "\((Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15).rounded() / 1000) s" }
}
