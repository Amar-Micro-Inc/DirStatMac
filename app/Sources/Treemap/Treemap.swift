// SPDX-License-Identifier: GPL-3.0-or-later
// Distributed WITHOUT ANY WARRANTY; see LICENSE for details.
// Copyright © WinDirStat Team
// Copyright © 2026 Amar Micro Inc. (translation to Swift and changes, December 2026)
// From windirstat/Controls/TreeMap.cpp, TreeMap.h and TreeMapLayout.cpp at revision
// e7ab3ba7a3e8285abf054610e02113606b4bf5f0. Translated to Swift and changed.
import CoreGraphics
import Dispatch
import Foundation
import ScanCore

public enum Metric: Sendable { case allocated, logical }

/// Extra rows follow the scan's node IDs. Only the root layout includes them.
public struct DiskLayout: Sendable {
    public struct Row: Sendable {
        public let parent: NodeID, bytes: UInt64, color: UInt32?
        public init(parent: NodeID, bytes: UInt64, color: UInt32?) {
            (self.parent, self.bytes, self.color) = (parent, bytes, color)
        }
    }
    public var rows: [Row] = []
    public var estimates: [NodeID: UInt64] = [:]
    public init() {}
}

/// One finished map: an image plus what is needed to find items in it. Immutable, so it can be built off the main thread.
public struct Treemap: Sendable {
    public let root: NodeID
    public let metric: Metric
    public let width: Int, height: Int
    /// Nil when cancelled, and when `root` has no size to show.
    public let image: CGImage?

    /// The item at each pixel, row by row.
    private let hits: [NodeID]
    /// Rectangles of all items with pixels, and for each node its position there plus one, or 0.
    private let rects: [Rect], slots: [UInt32]

    /// `colors` holds one 0xRRGGBB value per entry of `tree.types`. Sizes are in pixels.
    public init(tree: Tree, root: NodeID, metric: Metric, width: Int, height: Int, colors: [UInt32], disk: DiskLayout = DiskLayout(), isCancelled: () -> Bool = { false }) {
        (self.root, self.metric, self.width, self.height) = (root, metric, width, height)
        var layout = Layout(tree: tree, metric: metric, colors: colors, disk: root == 0 && metric == .allocated ? disk : DiskLayout())
        var hits: [NodeID] = []
        if width > 0, height > 0, layout.run(root, Rect(left: 0, top: 0, right: width, bottom: height), isCancelled) {
            hits = [NodeID](repeating: 0, count: width * height)
            image = Self.render(layout.tiles, width: width, height: height, hits: &hits, isCancelled)
        } else {
            image = nil
        }
        (self.hits, rects, slots) = image == nil ? ([], [], []) : (hits, layout.rects, layout.slots)
    }

    /// The file or childless folder at a pixel, with the origin at the top left.
    public func item(atX x: Int, y: Int) -> NodeID? {
        !hits.isEmpty && x >= 0 && x < width && y >= 0 && y < height ? hits[y * width + x] : nil
    }

    /// Pixel rectangle of any item inside `root`, origin at the top left. Nil if it has no area.
    public func rectangle(of node: NodeID, in tree: Tree) -> CGRect? {
        guard node < slots.count, slots[Int(node)] > 0 else { return nil }
        let r = rects[Int(slots[Int(node)]) - 1]
        return CGRect(x: r.left, y: r.top, width: r.width, height: r.height)
    }

    /// The palette seeds by rank, largest type first, normalized as WinDirStat does. The last one covers all later ranks.
    public static let palette: [UInt32] = [
        0x0000FF, 0xFF0000, 0x00FF00, 0xFFFF00, 0x00FFFF, 0xFF00FF, 0xFFAA00, 0x0055FF, 0xFF0055,
        0x55FF00, 0xAA00FF, 0x00FF55, 0xFF00AA, 0x00AAFF, 0xFF5500, 0x00FFAA, 0x5500FF, 0xFFFFFF,
    ].map { (seed: UInt32) in
        let (r, g, b) = channels(seed) { Double($0) / 255 }
        let factor = 3 * Shading.paletteBrightness / (r + g + b)
        return pack(Int(r * factor * 255), Int(g * factor * 255), Int(b * factor * 255)) & 0xFFFFFF
    }

    /// A shaded sample of one color for the file type list.
    public static func swatch(_ color: UInt32, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let rect = Rect(left: 0, top: 0, right: width, bottom: height)
        var surface = Surface()
        surface.addRidge(rect, height: Shading.height * Shading.scale)
        return bitmap(width: width, height: height) { pixels in
            Tile(node: 0, color: color, rect: rect, surface: surface).draw(into: pixels, stride: width)
            return true
        }
    }

    private static func render(_ tiles: [Tile], width: Int, height: Int, hits: inout [NodeID], _ isCancelled: () -> Bool) -> CGImage? {
        bitmap(width: width, height: height) { pixels in
            hits.withUnsafeMutableBufferPointer { hits in
                // Tiles never overlap, so threads never write the same pixel.
                nonisolated(unsafe) let pixels = pixels, hits = hits.baseAddress!
                let chunk = 1024, round = 64 * chunk
                for start in stride(from: 0, to: tiles.count, by: round) {
                    if isCancelled() { return false }
                    let end = min(start + round, tiles.count)
                    DispatchQueue.concurrentPerform(iterations: (end - start + chunk - 1) / chunk) { part in
                        let first = start + part * chunk
                        for i in first..<min(first + chunk, end) {
                            tiles[i].draw(into: pixels, stride: width)
                            for y in tiles[i].rect.top..<tiles[i].rect.bottom {
                                (hits + y * width + tiles[i].rect.left).update(repeating: tiles[i].node, count: tiles[i].rect.width)
                            }
                        }
                    }
                }
                return !isCancelled()
            }
        }
    }

    private static func bitmap(width: Int, height: Int, draw: (UnsafeMutablePointer<UInt32>) -> Bool) -> CGImage? {
        guard let data = CFDataCreateMutable(nil, 0) else { return nil }
        CFDataSetLength(data, width * height * 4)
        guard let bytes = CFDataGetMutableBytePtr(data),
              draw(UnsafeMutableRawPointer(bytes).assumingMemoryBound(to: UInt32.self)),
              let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: data) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
