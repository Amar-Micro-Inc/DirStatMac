// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import DirStatMac

struct DiskImagesTests {
    private typealias Location = DiskImages.Location
    private let developer = "/Applications/Example.app/Contents/Developer"
    private let mounts: [String: Location] = ["/": .startupDisk, "/System/Volumes/Data": .startupDisk,
        "/Volumes/Local": .otherDisk, "/Volumes/Local/Remote": .network, "/Volumes/.timemachine/example": .network,
        "/Volumes/Local/Virtual": .unknown]

    private func plist(_ entries: [(String, String)]) throws -> Data {
        let images: [[String: Any]] = entries.map { path, point in
            ["image-path": path, "system-entities": point.isEmpty ? [] : [["mount-point": point]]]
        }
        return try PropertyListSerialization.data(fromPropertyList: ["images": images], format: .binary, options: 0)
    }

    @Test func backingMountControlsEveryLookup() throws {
        let data = try plist([
            ("/Volumes/.timemachine/example/archive.sparsebundle", "/Volumes/Backups of Example"),
            ("/Volumes/Local/Remote/image.dmg", "/Volumes/Local"),
            ("/Volumes/Local/Virtual/unknown.dmg", ""),
            ("/Volumes/Detached/missing.dmg", ""),
            ("/Volumes/Local/empty.dmg", "/Volumes/Local/Remote"),
            ("/Example/vanished.dmg", "/System/Developer"),
            ("/Example/local.sparsebundle", "/Volumes/Example"),
            ("/Example/Library/CloudStorage/provider/cloud.dmg", ""),
            ("/Example/sample.dmg", "/Volumes/Sample"),
            ("/Example/sample.dmg", "/Volumes/Second")
        ])
        var probes = Set<String>()
        let inventory = try #require(DiskImages.read(run: { tool, _ in
            #expect(tool != "/usr/bin/xcrun")
            return tool == "/usr/bin/hdiutil" ? data : nil
        }, mounts: { mounts }, allocation: { path in
            #expect(probes.insert(path).inserted)
            if path.hasSuffix("empty.dmg") { return 0 }
            return path.hasSuffix("sample.dmg") ? 4096 : nil
        }))
        #expect(probes == ["/Volumes/Local/empty.dmg", "/Example/vanished.dmg", "/Example/sample.dmg"])
        #expect(inventory.items.count == 9)
        let rows = Dictionary(uniqueKeysWithValues: inventory.items.map { ($0.id, $0) })
        let backup = try #require(inventory.items.first { $0.kind == .backup })
        #expect(backup.location == .network && backup.allocated == nil)
        #expect(rows["/Volumes/Local/Remote/image.dmg"]?.location == .network)
        #expect(rows["/Volumes/Local/empty.dmg"]?.location == .otherDisk)
        #expect(rows["/Volumes/Local/empty.dmg"]?.allocated == 0)
        #expect(rows["/Example/vanished.dmg"]?.kind == .developer && rows["/Example/vanished.dmg"]?.allocated == nil)
        #expect(rows["/Example/sample.dmg"]?.name == "Sample" && rows["/Example/sample.dmg"]?.allocated == 4096)
        #expect(rows["/Volumes/Detached/missing.dmg"]?.name == "missing.dmg")
        #expect(inventory.items.allSatisfy { !$0.isDeletableInXcode })
    }

    @Test func simulatorMatching() throws {
        let asset = "/Example/ExampleSimulatorRuntime/Example.asset/AssetData"
        let data = try plist([(asset + "/Restore/disk.dmg", "/Volumes/Mounted"), ("/Example/direct.dmg", ""),
                              (asset + "2/unrelated.dmg", "")])
        let json = Data(#"""
        {
          "a":{"path":"/Example/direct.dmg","version":"1.0","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-1-0","deletable":false},
          "b":{"path":"/Example/ExampleSimulatorRuntime/Example.asset/AssetData","state":"Unusable","deletable":false},
          "c":{"path":"/Example/ExampleSimulatorRuntime/Example.asset/AssetData","state":"Ready","version":"2.1","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.watchOS-2-1","deletable":true,"sizeBytes":999999},
          "d":{"path":"/Example/unattached.dmg","deletable":true}
        }
        """#.utf8)
        let result = try #require(DiskImages.read(run: { tool, arguments in
            switch tool {
            case "/usr/bin/hdiutil": return data
            case "/usr/bin/xcode-select": return Data((developer + "\n").utf8)
            case "/usr/bin/xcrun":
                #expect(arguments == ["simctl", "runtime", "list", "-j"])
                return json
            default: Issue.record("Unexpected tool"); return nil
            }
        }, mounts: { mounts }, allocation: { _ in 8192 }))
        #expect(result.items.count == 3)
        let watch = try #require(result.items.first { $0.name == "watchOS 2.1 Simulator" })
        #expect(watch.kind == .simulator && watch.isDeletableInXcode && watch.allocated == 8192)
        #expect(result.items.contains { $0.name == "iOS 1.0 Simulator" && !$0.isDeletableInXcode })
        #expect(result.items.filter(\.isDeletableInXcode).count == 1)
    }

    @Test func noDeveloperToolsPrompt() throws {
        let data = try plist([("/Example/absent.dmg", "/Library/Developer/CoreSimulator/Volumes/Example")])
        for selected in ["/Library/Developer/CommandLineTools", developer, "/Volumes/Local/Remote/Example.app/Contents/Developer"] {
            let result = try #require(DiskImages.read(run: { tool, _ in
                #expect(tool != "/usr/bin/xcrun")
                return tool == "/usr/bin/hdiutil" ? data : Data(selected.utf8)
            }, mounts: { mounts }, allocation: { path in
                #expect(!path.hasPrefix("/Volumes/"))
                return nil
            }))
            #expect(result.items.first?.kind == .simulator && result.items.first?.allocated == nil)
        }
    }

    @Test func optionalToolsCanFail() throws {
        let data = try plist([("/Example/tool.dmg", "/System/Developer"), ("/Example/ordinary.sparsebundle", "")])
        for response: Data? in [nil, Data("invalid".utf8)] {
            let result = try #require(DiskImages.read(run: { tool, _ in
                if tool == "/usr/bin/hdiutil" { return data }
                if tool == "/usr/bin/xcode-select" { return Data(developer.utf8) }
                return response
            }, mounts: { mounts }, allocation: { _ in 2048 }))
            #expect(result.items.count == 2)
            #expect(result.items.contains { $0.kind == .developer && $0.allocated == 2048 })
            #expect(result.items.contains { $0.kind == .other && $0.allocated == nil })
        }
    }

    @Test func mountBoundaries() {
        func locate(_ path: String) -> Location { DiskImages.location(of: path, mounts: mounts) }
        var nested = mounts
        nested["/Volumes/Local/Remote/Inner"] = .otherDisk
        #expect(DiskImages.location(of: "/Volumes/Local/Remote/Inner/a", mounts: nested) == .network)
        #expect(locate("/Volumes/Local/Remote2/a") == .otherDisk)
        #expect(locate("/System/Volumes/Data/Volumes/LOCAL/remote/a") == .network)
        #expect(locate("/System/Volumes/Data/Example/a") == .startupDisk)
        for path in ["relative", "/Volumes/Local/../Remote/a", "/Volumes/Local//a", "/Example/a\0b"] {
            #expect(locate(path) == .unknown)
        }
        #expect(DiskImages.location(of: "/Example/a", mounts: [:]) == .unknown)
    }

    @Test func failedAndEmptyListings() throws {
        func read(_ data: Data?) -> DiskImages? {
            DiskImages.read(run: { _, _ in data }, mounts: { [:] }, allocation: { _ in Issue.record("Unexpected lookup"); return nil })
        }
        #expect(read(nil) == nil && read(Data()) == nil)
        #expect(try read(plist([]))?.items.isEmpty == true)
    }
}
