// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import Testing
import Treemap

/// Scans a temporary folder of sparse files, then removes it.
private func scan(_ files: [String: Int], prepare: (String) throws -> Void = { _ in }) throws -> Tree {
    // The scanner refuses links in the path, and /var is one.
    let temporary = try #require(realpath(NSTemporaryDirectory(), nil))
    defer { free(temporary) }
    let folder = String(cString: temporary) + "/treemap-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer {
        _ = chmod(folder + "/locked", 0o700)
        try? FileManager.default.removeItem(atPath: folder)
    }
    for (name, size) in files {
        let url = URL(filePath: folder).appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        try #require(truncate(url.path, off_t(size)) == 0)
    }
    try prepare(folder)
    let tree = ScanCore.Scanner(workers: 2).scan(folder, home: "/nonexistent")
    try #require(!tree.isEmpty, "\(tree.eventCounts)")
    return tree
}

private func map(_ tree: Tree, root: NodeID = 0, _ metric: Metric = .logical, _ width: Int = 300, _ height: Int = 200,
                 cancelled: () -> Bool = { false }) -> Treemap {
    Treemap(tree: tree, root: root, metric: metric, width: width, height: height,
            colors: tree.types.indices.map { Treemap.palette[min($0, Treemap.palette.count - 1)] }, isCancelled: cancelled)
}

private func find(_ name: String, in tree: Tree) throws -> NodeID {
    try #require(tree.nodes.first { String(decoding: tree.relativePath($0), as: UTF8.self) == name })
}

private func pixels(_ image: CGImage) throws -> [UInt32] {
    let data = try #require(image.dataProvider?.data as Data?)
    return data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
}

private func light(_ pixel: UInt32) -> UInt32 { (pixel >> 16 & 0xFF) + (pixel >> 8 & 0xFF) + (pixel & 0xFF) }

/// Every pixel belongs to exactly one file, inside all its parents, and hit testing agrees with the rectangles.
private func check(_ map: Treemap, _ tree: Tree) throws {
    let bounds = CGRect(x: 0, y: 0, width: map.width, height: map.height)
    #expect(map.rectangle(of: map.root, in: tree) == bounds)
    var owner = [NodeID?](repeating: nil, count: map.width * map.height), overlaps = 0, outside = 0
    for node in tree.nodes {
        guard let r = map.rectangle(of: node, in: tree) else { continue }
        #expect(r.width >= 1 && r.height >= 1)
        if node != map.root, let parent = tree.parent(of: node), map.rectangle(of: parent, in: tree)?.contains(r) != true { outside += 1 }
        guard tree.kind(node) == .file else { continue }
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) {
                if owner[y * map.width + x] != nil { overlaps += 1 }
                owner[y * map.width + x] = node
            }
        }
    }
    #expect(overlaps == 0 && outside == 0)
    let found = (0..<owner.count).map { map.item(atX: $0 % map.width, y: $0 / map.width) }
    #expect(!owner.contains(nil) && found == owner)
    let image = try #require(map.image)
    #expect(image.width == map.width && image.height == map.height)
    #expect(try pixels(image).allSatisfy { light($0) > 0 })
}

private let mixed: [String: Int] = {
    var files = ["empty.txt": 0, "a/empty": 0, "big.bin": 900_000]
    for i in 1...60 { files["a/\(i).t\(i % 7)"] = i * i * 100; files["b/c\(i % 5)/\(i).x"] = 200_000 / i }
    return files
}()

@Test(arguments: [(300, 200), (200, 300), (128, 128), (1, 1), (1, 500), (500, 1), (3, 2), (2000, 3), (3, 2000)])
func tilesPartitionTheMap(width: Int, height: Int) throws {
    let tree = try scan(mixed)
    let map = map(tree, .logical, width, height)
    try check(map, tree)
    for (x, y) in [(-1, 0), (0, -1), (width, 0), (0, height)] { #expect(map.item(atX: x, y: y) == nil) }
    for node in try [find("empty.txt", in: tree), find("a/empty", in: tree)] { #expect(map.rectangle(of: node, in: tree) == nil) }
}

@Test func subfolderAndFileCanBeTheRoot() throws {
    let tree = try scan(mixed)
    for name in ["b", "big.bin"] {
        let root = try find(name, in: tree)
        let map = map(tree, root: root)
        try check(map, tree)
        #expect(map.rectangle(of: 0, in: tree) == nil)
    }
}

@Test func areasFollowSizes() throws {
    let tree = try scan(mixed), map = map(tree, .logical, 1000, 700)
    let scale = Double(1000 * 700) / Double(try #require(tree.logicalSize(0)))
    for node in tree.nodes {
        guard let r = map.rectangle(of: node, in: tree) else { continue }
        // Each level may move an edge by one pixel.
        let expected = Double(tree.logicalSize(node)!) * scale
        #expect(abs(r.width * r.height - expected) <= 3 * (r.width + r.height) + 9)
    }
}

@Test func equalSizesKeepTheScanOrder() throws {
    let tree = try scan(["a": 1000, "b": 1000, "c": 1000, "d": 1000]), map = map(tree, .logical, 400, 100)
    let order = [50, 150, 250, 350].compactMap { map.item(atX: $0, y: 50) }
    #expect(order.count == 4 && order == order.sorted())
}

@Test func onlyOneNameOfAHardLinkHasAllocatedArea() throws {
    let tree = try scan([:]) { folder in
        try Data(repeating: 1, count: 40_000).write(to: URL(filePath: folder + "/a"))
        try Data(repeating: 1, count: 40_000).write(to: URL(filePath: folder + "/z"))
        try FileManager.default.linkItem(atPath: folder + "/a", toPath: folder + "/b")
    }
    let (a, b) = try (find("a", in: tree), find("b", in: tree))
    let allocated = map(tree, .allocated), logical = map(tree)
    try check(allocated, tree)
    try check(logical, tree)
    #expect(allocated.rectangle(of: a, in: tree) != nil && allocated.rectangle(of: b, in: tree) == nil)
    #expect(logical.rectangle(of: b, in: tree) != nil)
}

@Test func unknownSizesHaveNoArea() throws {
    let tree = try scan(["seen/a": 5000, "locked/b": 5000]) { #expect(chmod($0 + "/locked", 0) == 0) }
    let map = map(tree), locked = try find("locked", in: tree)
    #expect(tree.logicalSize(locked) == nil && map.rectangle(of: locked, in: tree) == nil)
    try check(map, tree)
}

@Test func emptyInputsHaveNoMap() throws {
    let empty = try scan(["zero": 0, "folder/zero": 0]), full = try scan(["a": 1])
    for map in [map(empty), map(full, .logical, 0, 10), map(full, .logical, 10, -1), map(full, root: 99),
                map(Tree(policyFailure: 1))] {
        #expect(map.image == nil && map.item(atX: 0, y: 0) == nil && map.rectangle(of: 0, in: full) == nil)
    }
}

@Test func deepTreesFit() throws {
    let tree = try scan(["a": 10, String(repeating: "d/", count: 300) + "f": 1000])
    try check(map(tree), tree)
}

@Test func cancellationLeavesNoMap() throws {
    let tree = try scan(mixed)
    var polls = 0
    _ = map(tree) { polls += 1; return false }
    #expect(polls > 2)
    for stop in 1...polls {
        var count = 0
        let map = map(tree) { count += 1; return count >= stop }
        #expect(map.image == nil && map.item(atX: 0, y: 0) == nil && count == stop)
    }
}

@Test func lightComesFromTheUpperLeft() throws {
    let swatch = try pixels(#require(Treemap.swatch(Treemap.palette[0], width: 40, height: 40)))
    for i in 0..<20 { #expect(light(swatch[i * 40 + i]) > light(swatch[(39 - i) * 40 + 39 - i])) }
    #expect(Treemap.swatch(0, width: 0, height: 4) == nil)

    let tree = try scan(["a": 1000, "b": 1000]), map = map(tree, .logical, 400, 200)
    let image = try pixels(#require(map.image))
    for x in [0, 200] { #expect(light(image[20 * 400 + x + 20]) > light(image[179 * 400 + x + 179])) }
    // A tile below the root is lit like a sample of the same size.
    let sample = try pixels(#require(Treemap.swatch(Treemap.palette[0], width: 200, height: 200)))
    for y in 0..<200 { #expect(image[y * 400..<y * 400 + 200] == sample[y * 200..<y * 200 + 200]) }
}

/// The expected values come from upstream's own MakeBrightColor, ArrangeRows, AddRidge and DrawCushion, compiled as C++.
@Test func matchesWinDirStat() throws {
    #expect(Treemap.palette == [
        0x6565FF, 0xFF6565, 0x65FF65, 0xE5E500, 0x00E5E5, 0xE500E5, 0xFFC10A, 0x2C9EFF, 0xFF2C9E,
        0x9EFF2C, 0xC10AFF, 0x2CFF9E, 0xFF0AC1, 0x0AC1FF, 0xFF9E2C, 0x0AFFC1, 0x9E2CFF, 0x999999,
    ])
    var files: [String: Int] = [:]
    for i in 1...60 { files["a/\(i)"] = i * i * 100; files["b/\(i)"] = 200_000 / i }
    let map = Treemap(tree: try scan(files), root: 0, metric: .logical, width: 300, height: 200, colors: [Treemap.palette[6]])
    let hash = try pixels(#require(map.image)).reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1 & 0xFFFFFF)) &* 0x100_0000_01b3 }
    #expect(hash == 11_064_779_011_329_387_156)
}

/// Set TREEMAP_FOLDER to time a real folder, and TREEMAP_PNG to keep its picture.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TREEMAP_FOLDER"] != nil))
func timing() throws {
    let environment = ProcessInfo.processInfo.environment
    let tree = ScanCore.Scanner(workers: 4).scan(environment["TREEMAP_FOLDER"]!, home: "/nonexistent")
    let ranks = tree.types.indices.sorted { tree.types[$0].allocated > tree.types[$1].allocated }
    var colors = [UInt32](repeating: Treemap.palette.last!, count: ranks.count)
    for (rank, type) in ranks.enumerated() where rank < Treemap.palette.count { colors[type] = Treemap.palette[rank] }
    for (width, height) in [(1600, 700), (2000, 1000), (3200, 1400)] {
        var map: Treemap?
        let times = (0..<9).map { _ in
            ContinuousClock().measure {
                map = Treemap(tree: tree, root: 0, metric: .allocated, width: width, height: height, colors: colors)
            } / .milliseconds(1)
        }.sorted()
        let tiles = tree.nodes.count { tree.kind($0) == .file && map!.rectangle(of: $0, in: tree) != nil }
        print("\(width)x\(height), \(tree.fileCount) files, \(tiles) tiles: median \(times[4]) ms, slowest \(times[8]) ms")
        if width == 1600, let path = environment["TREEMAP_PNG"] {
            let file = try #require(CGImageDestinationCreateWithURL(URL(filePath: path) as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(file, map!.image!, nil)
            #expect(CGImageDestinationFinalize(file))
        }
    }
}
