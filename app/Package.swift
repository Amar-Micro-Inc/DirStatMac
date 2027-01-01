// swift-tools-version:6.4
// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

let core = Target.Dependency.product(name: "ScanCore", package: "DirStatMac")
let package = Package(
    name: "DirStatMacApp",
    platforms: [.macOS("27.0")],
    dependencies: [.package(name: "DirStatMac", path: "..")],
    targets: [
        .target(name: "Treemap", dependencies: [core]),
        .target(name: "Interface"),
        .target(name: "Advice", dependencies: [core]),
        .target(name: "Trash", dependencies: [core]),
        .executableTarget(name: "DirStatMac", dependencies: [core, "Treemap", "Interface", "Advice", "Trash"]),
        .testTarget(name: "TreemapTests", dependencies: ["Treemap", core]),
        .testTarget(name: "InterfaceTests", dependencies: ["Interface"]),
        .testTarget(name: "AdviceTests", dependencies: ["Advice", core]),
        .testTarget(name: "TrashTests", dependencies: ["Trash", core]),
        .testTarget(name: "WindowTests", dependencies: ["DirStatMac", "Treemap", "Interface", "Trash", core]),
    ]
)
