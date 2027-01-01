// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import ScanCore

func runCommand(policy: () -> Int32 = { forbidDownloads(wholeProcess: true) },
                account: () -> String? = { getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } },
                scan: (String) -> Tree, output: (Tree) -> Void) -> Int32 {
    let error = policy()
    let tree: Tree
    if error != 0 {
        tree = Tree(policyFailure: error)
    } else {
        guard let home = account(), !home.isEmpty else { stop("Could not find the home folder") }
        tree = scan(home)
    }
    output(tree)
    return switch tree.state {
    case .complete: 0
    case .partial, .stale: 3
    case .cancelled: 4
    case .failed: 1
    }
}
