// swift-tools-version:6.4
// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "DirStatMac",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ScanCore", targets: ["ScanCore"]),
        .executable(name: "dirstatmac", targets: ["dirstatmac"]),
    ],
    targets: [
        .target(name: "ScanCore"),
        .executableTarget(name: "dirstatmac", dependencies: ["ScanCore"]),
        .testTarget(name: "ScanCoreTests", dependencies: ["ScanCore"]),
        .testTarget(name: "CommandTests", dependencies: ["dirstatmac", "ScanCore"]),
    ]
)
