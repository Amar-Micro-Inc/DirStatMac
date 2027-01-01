// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Testing
@testable import ScanCore

private let home = "/Users/test", dataPath = "/System/Volumes/Data"
private let cloud = home + "/Library/CloudStorage", mobile = home + "/Library/Mobile Documents"
private let drive = cloud + "/Drive", cache = home + "/Library/Application Support/Google/DriveFS"

private func household(_ prefix: String = "") -> Script {
    var fs = Script()
    if !prefix.isEmpty {
        fs.add("/System", Item(20))
        fs.add("/System/Volumes", Item(21))
        fs.add(dataPath, Item(22, 2))
    }
    for (i, path) in ["/Users", home, home + "/Library", cloud, mobile, drive,
                      home + "/Library/Application Support", home + "/Library/Application Support/Google", cache,
                      home + "/Desktop", home + "/Documents", home + "/Mirror"].enumerated() {
        fs.add(prefix + path, Item(UInt64(i + 2), 2))
    }
    for (i, path) in [home + "/Desktop/a", home + "/Documents/b", home + "/Mirror/c", cache + "/cache"].enumerated() {
        fs.add(prefix + path, Item(UInt64(i + 30), 2, bytes: UInt64(i + 1)))
    }
    fs.add(prefix + mobile + "/note", Item(40, 2, bytes: 7))
    fs.add(prefix + drive + "/local.bin", Item(41, 2, bytes: 5, allocated: 8192))
    var remote = Item(42, 2, bytes: 11, allocated: 0), folder = Item(43, 2)
    remote.flags = datalessFlag
    folder.flags = datalessFlag
    fs.add(prefix + drive + "/remote.bin", remote)
    fs.add(prefix + drive + "/offline", folder)
    return fs
}

extension Trace {
    func untouched(_ paths: [String]) -> Bool {
        !calls.contains { call in
            (call.op == .open || call.op == .list) && paths.contains { call.path == $0 || call.path.hasPrefix($0 + "/") }
        }
    }
}

@Suite struct ScriptedHome {
    /// Asked to, a scan reads what cloud folders hold on this disk. A folder that exists only online is still never opened.
    @Test(arguments: [1, 8]) func cloudFoldersOnRequest(workers: Int) {
        for (root, prefix) in [(home, ""), ("/Users", ""), (dataPath + home, dataPath)] {
            let fs = household(prefix)
            let tree = ScanCore.Scanner(fs: fs, workers: workers, resultSlots: 2, entersCloud: true).scan(root, home: home)
            let base = root == "/Users" ? "test/" : ""
            #expect(tree.eventCounts == [.datalessDir: 1] && tree.state == .partial, "\(root)")
            #expect(tree.find(base + "Library/CloudStorage/Drive/local.bin") != nil && tree.find(base + "Library/Mobile Documents/note") != nil)
            // The online-only file is listed with its length and uses no space. The online-only folder is named and not entered.
            let remote = tree.find(base + "Library/CloudStorage/Drive/remote.bin"), offline = tree.find(base + "Library/CloudStorage/Drive/offline")
            #expect(remote.map { tree.rawAllocation($0) } == 0 && offline.map(tree.isExcluded) == true)
            #expect(tree.fileCount == 7 && tree.onlineBytes == 11 && tree.containsOnlineOnly(0))
            #expect(fs.trace.untouched([prefix + drive + "/offline"]))
            // Each folder is confirmed by path just before it is opened, so one that went online only while waiting is caught.
            #expect(fs.trace.calls.contains(Call(.lookup, prefix + drive)))
        }
        // A second name for the cloud folder is skipped, so nothing is counted twice or offered under an unknown path.
        var fs = household()
        fs.add(home + "/Alias", fs.objects[cloud]!)
        fs.children[home + "/Alias"] = fs.children[cloud]
        for (name, item) in fs.children[drive]! { fs.objects[home + "/Alias/Drive/" + name] = item }
        fs.objects[home + "/Alias/Drive"] = fs.objects[drive]
        fs.children[home + "/Alias/Drive"] = fs.children[drive]
        let tree = ScanCore.Scanner(fs: fs, workers: workers, resultSlots: 2, entersCloud: true).scan(home, home: home)
        #expect(tree.eventCounts == [.datalessDir: 1, .cloudExcluded: 1] && tree.fileCount == 7)
        #expect(tree.find("Alias").map(tree.isExcluded) == true && fs.trace.untouched([home + "/Alias"]))
    }

    @Test(arguments: [1, 8], [false, true])
    func exclusions(workers: Int, reverse: Bool) {
        for prefix in ["", dataPath] {
            var fs = household(prefix)
            fs.reversed = reverse
            let tree = fs.scan(prefix + home, workers: workers, home: home)
            #expect(tree.state == .partial && tree.eventCounts == [.cloudExcluded: 2])
            #expect(tree.allocation(0) == 16384 && tree.logicalSize(0) == 10 && tree.fileCount == 4)
            #expect(tree.events.allSatisfy { $0.stage == .lookup && tree.allocation($0.node!) == nil && tree.isExcluded($0.node!) })
            #expect(fs.trace.untouched([prefix + cloud, prefix + mobile]))
            #expect(fs.trace.calls.filter { $0.op == .open && $0.path == prefix + cache }.count == 1)
        }
    }

    @Test func cloudIdentityAndMisleadingBulk() {
        for stale in [false, true] {
            var fs = household()
            let alias = home + "/alias"
            fs.add(alias, stale ? Item(500, 2) : fs.objects[cloud]!)
            fs.objects[alias] = fs.objects[cloud]
            let tree = fs.scan(home, home: home)
            #expect(tree.eventCounts == (stale ? [.cloudExcluded: 2, .changed: 1] : [.cloudExcluded: 3]))
            #expect(fs.trace.untouched([alias, cloud, mobile]))
        }
    }

    @Test func unidentifiedAliasFailsClosed() {
        for both in [false, true] {
            var fs = both ? startupWithHome() : household()
            let alias = home + "/alias"
            fs.add(alias, fs.objects[cloud]!)
            fs.add(alias + "/Drive", fs.objects[drive]!)
            fs.errors[Call(.lookup, cloud)] = EACCES
            if both { fs.errors[Call(.lookup, dataPath + cloud)] = EPERM }
            let tree = fs.scan(home, home: home)
            #expect(tree.state == .failed && tree.eventCounts == [.unsafeScope: 1])
            #expect(tree.events.first?.errno == (both ? EPERM : EACCES))
            #expect(!fs.trace.calls.contains { $0.op == .open || $0.op == .list })
        }
    }

    @Test func selectedLinkOutsideHome() {
        var fs = Script()
        var link = Item(2)
        link.link = true
        fs.add("/tmp", link)
        let tree = fs.scan("/tmp/child", home: home)
        #expect(tree.state == .failed && tree.eventCounts == [.selectedLink: 1])
        #expect(!fs.trace.calls.contains { $0.path == "/tmp/child" || $0.op == .open })
    }

    @Test func ancestorSwapped() {
        let library = home + "/Library"
        var swap = household()
        swap.replacements[Call(.lookup, library, 3)] = swap.objects[cloud]
        let tree = swap.scan(home, home: home)
        #expect(tree.eventCounts == [.changed: 1] && tree.logicalSize(0) == 6)
        #expect(swap.trace.untouched([library]))
    }

    @Test func rejectedComponents() {
        for path in [home, home + "/Library", drive] {
            for link in [true, false] {
                var fs = household()
                fs.objects[path]!.link = link
                fs.objects[path]!.flags = link ? 0 : datalessFlag
                let tree = fs.scan(drive, home: home)
                #expect(tree.state == .failed && tree.eventCounts == [link ? .selectedLink : .datalessDir: 1])
                #expect(!fs.trace.calls.contains { $0.op == .open || $0.path.hasPrefix(path + "/") })
            }
        }
    }

    @Test func selectedProvider() {
        for evicted in [false, true] {
            var fs = household()
            if evicted {
                fs.children[drive]![0].1.flags = datalessFlag
                fs.children[drive]![0].1.allocation = 0
            }
            let tree = fs.scan(drive, home: home)
            #expect(tree.eventCounts == [.datalessDir: 1] && tree.logicalSize(0) == 16)
            #expect(tree.allocation(0) == (evicted ? 0 : 8192) && tree.onlineBytes == (evicted ? 16 : 11))
            #expect(fs.trace.untouched([drive + "/offline", mobile, cache]))
        }
    }
}

private let nested = "/System/Library/Target"
private func startup() -> Script {
    var fs = Script()
    fs.lines = ["/Users\tUsers\n", nested + "\tSystem/Library/Target\n", "/Absent\tAbsent\n"]
    fs.add("/System", Item(2))
    fs.add("/System/Volumes", Item(3))
    fs.add("/System/Library", Item(4))
    fs.add(dataPath, Item(5, 2))
    fs.add(dataPath + "/System", Item(6, 2))
    fs.add(dataPath + "/System/Library", Item(7, 2))
    for prefix in ["", dataPath] {
        fs.add(prefix + "/Users", Item(8, 2))
        fs.add(prefix + "/Users/home", Item(9, 2))
        fs.add(prefix + "/Users/home/a", Item(10, 2, bytes: 1))
        fs.add(prefix + nested, Item(11, 2))
        fs.add(prefix + nested + "/b", Item(12, 2, bytes: 2))
    }
    fs.add(dataPath + "/System/Library/sibling", Item(13, 2, bytes: 4))
    var foreign = Item(14, 3)
    foreign.mount = 1
    fs.add(dataPath + "/X", foreign)
    fs.add(dataPath + "/X/foreign", Item(15, 3, bytes: 8))
    return fs
}

private func verify(_ tree: Tree, _ bytes: UInt64 = 7) {
    #expect(tree.state == .partial && tree.logicalSize(0) == bytes)
    #expect(tree.allocation(0) == (bytes == 7 ? 12288 : 8192))
    let ids = tree.nodes.filter { tree.kind($0) == .directory }.compactMap(tree.identity)
    #expect(ids.count == Set(ids).count)
}

@Suite struct ScriptedStartup {
    @Test(arguments: [1, 8], [false, true])
    func traversal(workers: Int, reverse: Bool) {
        for root in ["/", dataPath] {
            var fs = startup()
            fs.reversed = reverse
            fs.children["/System/Volumes"]![0].1.missing = [.fileID, .flags]
            fs.children["/System/Library"]![0].1.mount = 1
            fs.children[dataPath]![2].1.mount = nil
            let tree = fs.scan(root, workers: workers)
            verify(tree)
            #expect(tree.eventCounts == [.volumeExcluded: 1] && tree.fileCount == 3)
            #expect(tree.find("Users/home/a") != nil && tree.find("System/Library/Target/b") != nil)
            #expect(fs.trace.untouched([dataPath + "/X"]))
            if root == "/" { #expect(fs.trace.untouched([dataPath + "/Users", dataPath + nested])) }
        }
    }

    @Test func recovery() {
        for both in [false, true] {
            var fs = startup()
            fs.errors[Call(.open, nested)] = EACCES
            if both { fs.errors[Call(.open, dataPath + nested)] = EPERM }
            let tree = fs.scan("/", workers: 8)
            verify(tree, both ? 5 : 7)
            #expect(tree.eventCounts == [.volumeExcluded: 1, .denied: both ? 2 : 1])
            #expect(tree.events.contains { $0.stage == .open && $0.errno == EACCES && tree.path($0.node!) == nested })
        }
    }

    @Test func mappingDeniedOrMismatched() {
        for denied in [false, true] {
            var fs = startup()
            if denied { fs.errors[Call(.lookup, nested)] = EACCES }
            else { fs.objects[nested]!.volume += 1 << 32 }
            let tree = fs.scan("/")
            verify(tree)
            #expect(tree.eventCounts == [.volumeExcluded: 1, denied ? .denied : .unsafeScope: 1])
            #expect(fs.trace.untouched([nested]))
        }
    }

    @Test func invalidPairOrStream() {
        for fault in 0...4 {
            var fs = startup()
            switch fault {
            case 0: fs.marked = false
            case 1: fs.objects[dataPath]!.volume = 1
            case 2: fs.objects[dataPath]!.missing = .fileID
            case 3: fs.errors[Call(.mapping, "", 2)] = EIO
            default: fs.lines.append("/Users\tUsers\n")
            }
            let tree = fs.scan("/")
            #expect(tree.state == .failed && tree.events.count == 1)
            #expect(!fs.trace.calls.contains { $0.op == .open })
        }
    }

    @Test func lateFailureDoesNotReplay() {
        var fs = startup()
        fs.errors[Call(.list, nested, 2)] = EIO
        let tree = fs.scan("/")
        verify(tree)
        #expect(tree.eventCounts == [.volumeExcluded: 1, .io: 1])
        #expect(fs.trace.untouched([dataPath + nested]))
    }
}

extension ScriptedHome {
    @Test func selectedAliasStopsBeforeChild() {
        var fs = household()
        let alias = home + "/other"
        fs.add(alias, fs.objects[cloud]!)
        fs.add(alias + "/Drive", fs.objects[drive]!)
        let tree = fs.scan(alias + "/Drive", home: home)
        #expect(tree.state == .failed && tree.eventCounts == [.cloudExcluded: 1])
        #expect(!fs.trace.calls.contains { $0.path.hasPrefix(alias + "/") || $0.op == .open })
    }

    @Test func positiveDatalessAllocation() {
        var fs = household()
        fs.children[drive]![1].1.allocation = 4096
        let tree = fs.scan(drive, home: home)
        #expect(tree.allocation(0) == 12288 && tree.onlineBytes == 11 && tree.logicalSize(0) == 16)
    }
}

extension ScriptedStartup {
    @Test func staleSuppressionCandidate() {
        var fs = startup()
        fs.add(dataPath + "/other", Item(8, 2))
        fs.objects[dataPath + "/other"] = Item(100, 2)
        let tree = fs.scan("/")
        verify(tree)
        #expect(tree.eventCounts == [.volumeExcluded: 1, .changed: 1])
        #expect(tree.events.contains { $0.name == Array("other".utf8) && $0.stage == .lookup })
    }

    @Test func cancelledBeforeAndAfterDataReservation() async throws {
        for path in ["/", dataPath] {
            let fs = startup(), scanner = Scanner(fs: fs, workers: 1, resultSlots: 2)
            let call = Call(.list, path)
            fs.trace.hold(call)
            defer { fs.trace.hold(nil) }
            let task = Job { scanner.scan("/", home: "/absent") }
            try #require(fs.trace.wait(call))
            scanner.cancel()
            let tree = await task.value
            #expect(tree.state == .cancelled && tree.eventCounts == [.cancelled: 1])
            if path == dataPath {
                let node = try #require(tree.find(String(dataPath.dropFirst())))
                #expect(tree.allocation(node) == nil && tree.status(node) == "unknown")
            }
            fs.trace.hold(nil)
            #expect(fs.trace.wait(Call(.close, path), returned: true))
        }
    }
}

extension ScriptedStartup {
    @Test(arguments: [1, 8]) func homeOnStartupVolume(workers: Int) {
        let fs = startupWithHome()
        let tree = fs.scan("/", workers: workers, home: home)
        #expect(tree.eventCounts == [.volumeExcluded: 1, .cloudExcluded: 2])
        #expect(tree.allocation(0) == 28672 && tree.logicalSize(0) == 17 && tree.fileCount == 7)
        #expect(fs.trace.untouched([cloud, mobile, dataPath + "/Users"]))
    }
}

private func startupWithHome() -> Script {
    var fs = startup()
    let family = household()
    for (path, item) in family.objects where path.hasPrefix(home) {
        var shifted = item
        shifted.id += 100
        for prefix in ["", dataPath] { fs.add(prefix + path, shifted) }
    }
    return fs
}

extension ScriptedStartup {
    @Test(arguments: [1, 8]) func alternateDiscovery(workers: Int) {
        for denied in ["", dataPath] {
            for root in [home, dataPath + home, "/"] {
                var fs = startupWithHome()
                for prefix in ["", dataPath] {
                    fs.add(prefix + home + "/alias", fs.objects[cloud]!)
                    fs.add(prefix + home + "/alias/Drive", fs.objects[drive]!)
                }
                fs.errors[Call(.lookup, denied + cloud)] = EACCES
                fs.errors[Call(.lookup, denied + mobile)] = ENOENT
                let tree = fs.scan(root, workers: workers, home: home)
                #expect(tree.state == .partial && tree.eventCounts[.cloudExcluded] == 3)
                #expect(tree.logicalSize(0) == (root == "/" ? 17 : 10))
                for prefix in ["", dataPath] {
                    #expect(fs.trace.calls.contains(Call(.lookup, prefix + cloud)))
                    #expect(fs.trace.untouched([prefix + cloud, prefix + mobile, prefix + home + "/alias"]))
                }
            }
        }
    }

    @Test func mappedCloudAlias() {
        var fs = startupWithHome()
        fs.lines.append("/Alias\tAlias\n")
        for prefix in ["", dataPath] { fs.add(prefix + "/Alias", fs.objects[cloud]!) }
        fs.errors[Call(.lookup, cloud)] = EACCES
        let tree = fs.scan("/", home: home)
        #expect(tree.eventCounts == [.volumeExcluded: 1, .cloudExcluded: 4])
        #expect(fs.trace.untouched(["/Alias", dataPath + "/Alias", cloud, dataPath + cloud]))
    }

    @Test func missingMappings() {
        for missing in ["/Users", nested, ""] {
            var fs = startup()
            fs.lines.removeAll { missing.isEmpty || $0.hasPrefix(missing + "\t") }
            let tree = fs.scan("/")
            verify(tree)
            #expect(tree.eventCounts == [.volumeExcluded: missing.isEmpty ? 3 : 2])
            for path in ["/Users", nested] where missing.isEmpty || missing == path {
                #expect(fs.trace.untouched([path]))
                #expect(fs.trace.calls.contains(Call(.list, dataPath + path)))
            }
        }
        var fs = startup()
        fs.errors[Call(.mapping, "")] = ENOENT
        let tree = fs.scan("/")
        #expect(tree.state == .failed && tree.eventCounts == [.vanished: 1])
        #expect(!fs.trace.calls.contains { $0.op == .open })
    }

    @Test func changedStartupAncestors() {
        let baseline = startup()
        _ = baseline.scan("/")
        for ancestor in ["/System/Library", "/System/Volumes"] {
            var fs = startup()
            // Earlier lookups belong to pair validation, mappings and cloud discovery.
            let last = baseline.trace.calls.last { $0.op == .lookup && $0.path == ancestor }!
            fs.replacements[last] = Item(999)
            let tree = fs.scan("/")
            #expect(tree.state == .partial && tree.eventCounts[.changed] == 1)
            #expect(fs.trace.untouched([ancestor]))
            if ancestor == "/System/Library" {
                verify(tree)
                #expect(fs.trace.calls.contains(Call(.list, dataPath + nested)))
            } else {
                #expect(tree.eventCounts[.unsafeScope] == 1 && tree.logicalSize(0) == 3)
            }
        }
    }
}

@Suite struct RefreshScope {
    @Test func exclusionsAndAliases() throws {
        var fs = household()
        fs.add(home + "/Documents/alias", fs.objects[cloud]!)
        let scanner = ScanCore.Scanner(fs: fs, resultSlots: 1)
        let old = scanner.scan(home, home: home)
        for path in ["Library/CloudStorage", "Library", "Documents", "Desktop"] {
            let node = try #require(old.find(path))
            let result = scanner.refresh(node, in: old, home: home)
            #expect(result !== old && result.rows == old.rows)
            #expect(result.eventCounts == [.cloudExcluded: 3])
            #expect(result.events.allSatisfy { result.isExcluded($0.node!) })
        }
        #expect(fs.trace.untouched([cloud, mobile, home + "/Documents/alias"]))
    }

    @Test func startupRoutes() throws {
        let scanner = ScanCore.Scanner(fs: startup(), resultSlots: 1)
        let old = scanner.scan("/", home: home)
        for path in ["Users", "Users/home", "System", "System/Volumes/Data", "System/Volumes/Data/System"] {
            let node = try #require(old.find(path))
            let result = scanner.refresh(node, in: old, home: home)
            #expect(result.rows == old.rows, "\(path)")
        }
    }
}

@Test(arguments: ["/", "/Users", dataPath, dataPath + "/Users", "/Users/home"])
func otherHomes(root: String) {
    var fs = startupWithHome()
    var blocked = [String]()
    for prefix in ["", dataPath] {
        let library = prefix + "/Users/home/Library"
        fs.add(library, Item(501, 2))
        for (index, name) in ["CloudStorage", "Mobile Documents"].enumerated() {
            let path = library + "/" + name
            fs.add(path, Item(UInt64(502 + index), 2))
            blocked.append(path)
        }
        fs.add(library + "/CloudStorageBackup", Item(504, 2))
    }
    let tree = fs.scan(root, workers: 4, home: home)
    #expect(tree.eventCounts[.cloudExcluded] == (root == "/Users/home" ? 2 : 4))
    #expect(fs.trace.untouched(blocked))
    #expect(fs.trace.calls.contains { $0.op == .list && $0.path.hasSuffix("/CloudStorageBackup") })
}

@Test func otherHomeDirectChoiceAndAlias() {
    var fs = household()
    fs.add(home + "/alias", fs.objects[cloud]!)
    let tree = fs.scan(home, home: "/Users/other")
    #expect(tree.eventCounts == [.cloudExcluded: 3])
    #expect(fs.trace.untouched([home + "/alias", cloud, mobile]))
    let direct = household().scan(mobile, home: "/Users/other")
    #expect(direct.state == .complete && direct.logicalSize(0) == 7)
}

@Test(arguments: ["/", "/Users"]) func administratorHome(root: String) {
    var fs = startupWithHome()
    var link = Item(601)
    link.link = true
    fs.add("/var", link)
    let tree = fs.scan(root, home: "/var/root")
    #expect(tree.state == .partial && tree.eventCounts[.cloudExcluded] == 2)
    #expect(fs.trace.untouched([cloud, mobile, dataPath + cloud, dataPath + mobile]))
    #expect(!fs.trace.calls.contains { $0.path.hasPrefix("/var/") })
    #expect(fs.scan("/var/root", home: "/var/root").eventCounts == [.selectedLink: 1])
}
