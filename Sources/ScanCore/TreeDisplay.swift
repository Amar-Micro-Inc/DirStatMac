// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
// Read-only accessors for the window. Owned by the app side.

extension Tree {
    /// Position in `types`. Nil for anything but a file.
    public func typeIndex(_ node: NodeID) -> Int? { kind(node) == .file ? Int(detail[node]) : nil }

    /// The last path component, for display. The root shows its whole path.
    public func displayName(_ node: NodeID) -> String {
        node == 0 ? rootPath : String(decoding: name(node), as: UTF8.self)
    }
}
