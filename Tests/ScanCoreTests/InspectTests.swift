// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore
import Testing

@Test func inspectPinnedParent() throws {
    let fm = FileManager.default
    let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let file = root.appending(path: "file"), link = root.appending(path: "link")
    try Data([1]).write(to: file)
    try fm.createSymbolicLink(at: link, withDestinationURL: root)
    let tree = ScanCore.Scanner().scan(root.path, home: root.path)
    try #require(tree.state == .complete, "\(tree.events)")
    let parent = try #require(tree.identity(0))
    let actual = try #require(Inspection.read(file.path, parent: parent))
    #expect(actual.logical == 1)
    #expect(actual.identity == tree.identity(try #require(tree.children(of: 0).first { tree.path($0) == file.path })))
    #expect(Inspection.read(link.path, parent: parent)?.kind == .symlink)
    #expect(Inspection.read(link.path + "/file", parent: parent) == nil)
    #expect(Inspection.read(file.path, parent: actual.identity) == nil)
    #expect(Inspection.read(root.path, parent: nil)?.identity == parent)
}
