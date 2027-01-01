// SPDX-License-Identifier: GPL-3.0-or-later
// Distributed WITHOUT ANY WARRANTY; see LICENSE for details.
// Copyright © WinDirStat Team
// Copyright © 2026 Amar Micro Inc. (translation to Swift and changes, December 2026)
// From windirstat/Controls/TreeMapLayout.cpp and TreeMap.cpp at revision
// e7ab3ba7a3e8285abf054610e02113606b4bf5f0. Translated to Swift and changed.
import ScanCore

struct Rect {
    var left, top, right, bottom: Int
    var width: Int { right - left }
    var height: Int { bottom - top }
}

/// Walks the visible part of a tree and collects the tiles to draw.
struct Layout {
    private struct Folder { var node: NodeID, rect: Rect, surface: Surface, ridge: Double }
    private typealias Child = (weight: Double, node: NodeID)

    let tree: Tree, metric: Metric, colors: [UInt32]
    private(set) var tiles: [Tile] = [], rects: [Rect] = [], slots: [UInt32] = []
    private var folders: [Folder] = []

    let disk: DiskLayout

    init(tree: Tree, metric: Metric, colors: [UInt32], disk: DiskLayout = DiskLayout()) {
        (self.tree, self.metric, self.colors, self.disk) = (tree, metric, colors, disk)
    }

    private func weight(_ node: NodeID) -> UInt64 { (metric == .allocated ? tree.allocation(node) : tree.logicalSize(node)) ?? 0 }

    /// False when cancelled or when there is nothing to show.
    mutating func run(_ root: NodeID, _ bounds: Rect, _ isCancelled: () -> Bool) -> Bool {
        guard tree.nodes.contains(root), weight(root) > 0 || !disk.rows.isEmpty else { return false }
        slots = [UInt32](repeating: 0, count: tree.nodes.count + disk.rows.count)
        place(root, bounds, Surface(), ridge: Shading.height * Shading.scale)

        var children: [Child] = []
        while let folder = folders.popLast() {
            if isCancelled() { return false }
            children.removeAll(keepingCapacity: true)
            var total = 0.0, seen = 0
            if folder.node == 0 || !tree.nodes.contains(folder.node) {
                for (i, row) in disk.rows.enumerated() where row.parent == folder.node && row.bytes > 0 {
                    children.append((Double(row.bytes), NodeID(tree.nodes.count + i)))
                    total += Double(row.bytes)
                }
            }
            if tree.nodes.contains(folder.node) {
                for node in tree.children(of: folder.node) {
                    seen += 1
                    if seen & 0xFFFF == 0, isCancelled() { return false }
                    let size = Double(folder.node == 0 ? disk.estimates[node] ?? weight(node) : weight(node))
                    if size > 0 { children.append((size, node)); total += size }
                }
            }
            children.sort { $0.weight != $1.weight ? $0.weight > $1.weight : $0.node < $1.node }
            arrange(children, total: total, in: folder)
        }
        return true
    }

    /// Fills rows with children, largest first, until the next one would become too narrow.
    private mutating func arrange(_ children: [Child], total: Double, in folder: Folder) {
        let bounds = folder.rect, horizontal = bounds.width >= bounds.height
        let long = Double(max(bounds.width, bounds.height)), short = Double(min(bounds.width, bounds.height))
        let (start, end) = horizontal ? (bounds.left, bounds.right) : (bounds.top, bounds.bottom)
        let last = horizontal ? bounds.bottom : bounds.right
        var top = Double(horizontal ? bounds.top : bounds.left), first = 0
        while first < children.count {
            var rowWeight = 0.0, next = first
            while next < children.count {
                let weight = children[next].weight, fraction = (rowWeight + weight) / total
                // The first child always fits. Saying so here keeps the loop moving whatever the rounding.
                if next > first, weight / total * (long / short) / fraction / fraction < 0.4 { break }
                rowWeight += weight
                next += 1
            }
            // The last row and the last child of each row take the pixels lost to rounding.
            let nextTop = top + rowWeight / total * short
            let rowTop = Int(top), rowBottom = next == children.count ? last : Int(nextTop)
            if rowBottom > rowTop {
                var left = Double(start)
                for i in first..<next {
                    let nextLeft = left + children[i].weight / rowWeight * Double(end - start)
                    let a = Int(left), b = i + 1 == next ? end : Int(nextLeft)
                    if b > a {
                        let rect = horizontal ? Rect(left: a, top: rowTop, right: b, bottom: rowBottom)
                            : Rect(left: rowTop, top: a, right: rowBottom, bottom: b)
                        var surface = folder.surface
                        surface.addRidge(rect, height: folder.ridge)
                        place(children[i].node, rect, surface, ridge: folder.ridge * Shading.scale)
                    }
                    left = nextLeft
                }
            }
            (top, first) = (nextTop, next)
        }
    }

    /// `ridge` is the height for the children of `node`.
    private mutating func place(_ node: NodeID, _ rect: Rect, _ surface: Surface, ridge: Double) {
        rects.append(rect)
        slots[Int(node)] = UInt32(rects.count)
        if tree.nodes.contains(node) {
            if let type = tree.typeIndex(node) {
                tiles.append(Tile(node: node, color: colors[type], rect: rect, surface: surface))
                return
            }
        } else if let color = disk.rows[Int(node) - tree.nodes.count].color {
            tiles.append(Tile(node: node, color: color, rect: rect, surface: surface))
            return
        }
        folders.append(Folder(node: node, rect: rect, surface: surface, ridge: ridge))
    }
}
