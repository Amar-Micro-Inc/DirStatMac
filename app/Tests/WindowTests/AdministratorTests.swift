// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Advice
import AppKit
import Interface
import Synchronization
import Testing
@testable import Trash
@testable import DirStatMac
@testable import ScanCore

private func sample(_ code: Code = .denied, unfinished: Bool = false) -> Tree {
    let tree = Tree()
    tree.rootPath = "/"
    tree.state = .partial
    tree.volumes = [1]
    for (i, name) in ["", "Users", NSUserName(), "mine.txt", "other.txt", "Cloud"].enumerated() {
        let file = i == 3 || i == 4
        var flags = NodeFlags(kind: file ? .file : .directory, volume: 0)
        if i == 5 { flags.insert(.excluded) }
        if i == 1 && unfinished { flags.insert(.unfinished) }
        _ = Array(name.utf8).withUnsafeBytes {
            tree.append(name: $0, parent: [Tree.none, 0, 1, 2, 1, 0][i], flags: flags,
                        fileID: UInt64(i + 1), allocated: file ? 4096 : 0, logical: file ? 100 : 0,
                        modified: 0, account: i == 4 ? getuid() + 1 : getuid())
        }
    }
    tree.record(Event(node: 1, stage: .list, code: code))
    tree.record(Event(node: 5, stage: .open, code: .cloudExcluded))
    tree.settle()
    return tree
}

private func client(_ path: String) -> Int32 {
    var info = stat()
    #expect(stat((path as NSString).deletingLastPathComponent, &info) == 0 && info.st_mode & 0o777 == 0o700)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = try! ScanSession.address(path)
    let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    } }
    #expect(result == 0)
    return fd
}

/// The copy that stays, played by a connection that is simply left open, and jobs that connect and say nothing.
private func simulated(_ tree: Tree) -> ScanConnection {
    ScanConnection(launch: { path, _ in _ = client(path); return .allowed }, order: { _, path, _ in close(client(path)); return true }, accepts: { _ in true },
        receive: { _, _, _ in tree }, readSpace: { measured, _ in StartupSpace(measured: measured, plist: nil, root: "", writable: "") })
}

@MainActor private func windowForTest(_ connection: ScanConnection) -> WindowController {
    let main = WindowController()
    main.connection = connection
    return main
}

@MainActor @Test func launchData() throws {
    // Syntax only. Never execute the script.
    let script = try #require(NSAppleScript(source: Administrator.source))
    var error: NSDictionary?
    #expect(script.compileAndReturnError(&error))
    #expect(error == nil)
    let rule = "identifier \"example\" and anchor apple generic"
    let path = "/A 'quote' \"\\\n$(example); &/DirStatMac.app"
    let args = try #require(Administrator.arguments(app: path, requirement: rule, socket: "/socket", uid: 501))
    #expect(args == [path, rule, "/socket", "501", String(getpid()), String(try #require(Administrator.processVersion())), Administrator.command])
    #expect(Administrator.source.contains("administrator privileges") && Administrator.command.contains("MacOS/DirStatMac\" --administrator \"$3\""))
    #expect(!Administrator.source.contains(path))
    // The helper reads the version from the socket. Both must see the same number.
    var pair: [Int32] = [-1, -1], token = audit_token_t(), size = socklen_t(MemoryLayout<audit_token_t>.size)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer { pair.forEach { close($0) } }
    #expect(getsockopt(pair[0], SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0)
    #expect(token.val.7 == Administrator.processVersion())
    for (text, answer) in [("0:9: execution error: User canceled. (-128)\n", true), ("error (-60006)", true),
                           ("a (-128) b (1)", false), ("", false)] {
        #expect(Administrator.declined(text) == answer)
    }
    for bad in ["", rule + "\n", "a\0b"] { #expect(Administrator.arguments(app: path, requirement: bad, socket: "", uid: 501) == nil) }
    #expect(Administrator.arguments(app: path, requirement: rule, socket: "", uid: 0) == nil)
    // The exact program that is running, here this test.
    let own = try #require(Administrator.ownRequirement())
    #expect(own.hasPrefix("cdhash H\"") && own.utf8.count == 50 && Administrator.arguments(app: path, requirement: own, socket: "", uid: 501) != nil)
    #expect(throws: ScanSession.Failure.self) { try ScanSession.address(String(repeating: "a", count: 104)) }
    #expect(throws: ScanSession.Failure.self) { try ScanSession.address("a\0b") }
}

/// The real launch path without the administrator clause, so no password is ever requested.
private let ordinary = Administrator.source.replacingOccurrences(of: Administrator.privileged, with: "")

private func rootFolders() throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: "/private/tmp").filter { $0.hasPrefix("dirstatmac-root.") })
}

/// A made-up app signed without a certificate stands in. macOS then knows it by its exact contents.
@Test func launchRunsOnlyTheExactApp() async throws {
    try #require(!ordinary.contains("administrator") && ordinary != Administrator.source)
    let before = try rootFolders(), fm = FileManager.default
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("é 'q' \"$(x)\\ \(UUID().uuidString)")
    let app = folder.appendingPathComponent("Example.app"), program = app.appendingPathComponent("Contents/MacOS/DirStatMac")
    try fm.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let result = folder.appendingPathComponent("result")
    let quoted = "'" + result.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > \(quoted)\n".utf8).write(to: program)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
    try Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleExecutable</key><string>DirStatMac</string>
        <key>CFBundleIdentifier</key><string>example.launch-test</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
        """.utf8).write(to: app.appendingPathComponent("Contents/Info.plist"))
    func codesign(_ arguments: [String]) throws -> String {
        let tool = Process(), output = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        tool.arguments = arguments
        (tool.standardOutput, tool.standardError) = (output, output)
        try tool.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        tool.waitUntilExit()
        return text
    }
    _ = try codesign(["--force", "--sign", "-", app.path])
    let rule = try #require(try codesign(["-d", "-r-", app.path]).split(separator: "\n").compactMap { line in
        line.range(of: "designated => ").map { String(line[$0.upperBound...]) }
    }.first)
    func launch(_ rule: String, _ socket: String = "/a 'socket'") -> Authorization {
        Administrator.launch(socket, ScanSession(), app: app.path, requirement: rule, source: ordinary)
    }
    // Another build does not fit, such as this test program, and neither does another app's rule, however valid.
    #expect(launch(try #require(Administrator.ownRequirement()), "/rejected") == .failed)
    #expect(launch("identifier \"com.apple.Finder\" and anchor apple", "/rejected") == .failed)
    #expect(!fm.fileExists(atPath: result.path))
    try #require(try rootFolders() == before)
    #expect(launch(rule) == .allowed)
    let expected = "--administrator\n/a 'socket'\n\(getuid())\n\(getpid())\n\(try #require(Administrator.processVersion()))\n"
    for _ in 0..<100 where (try? String(contentsOf: result, encoding: .utf8)) != expected { try await Task.sleep(for: .milliseconds(50)) }
    #expect(try String(contentsOf: result, encoding: .utf8) == expected)
    for _ in 0..<100 where try rootFolders() != before { try await Task.sleep(for: .milliseconds(50)) }
    #expect(try rootFolders() == before)
    // Changed after signing, it no longer is that app. Nor is a link to it, or a program that is a link.
    try fm.removeItem(at: result)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/extra"))
    #expect(launch(rule) == .failed)
    try fm.removeItem(at: app.appendingPathComponent("Contents/MacOS/extra"))
    #expect(launch(rule) == .allowed)
    for _ in 0..<100 where !fm.fileExists(atPath: result.path) { try await Task.sleep(for: .milliseconds(50)) }
    try fm.removeItem(at: result)
    let real = folder.appendingPathComponent("real")
    try fm.moveItem(at: program, to: real)
    try fm.createSymbolicLink(at: program, withDestinationURL: real)
    #expect(launch(rule) == .failed)
    try await Task.sleep(for: .milliseconds(300))
    #expect(!fm.fileExists(atPath: result.path))
    for _ in 0..<100 where try rootFolders() != before { try await Task.sleep(for: .milliseconds(50)) }
    #expect(try rootFolders() == before)
    // A checking tool that cannot be started stops everything. It never counts as a pass.
    let shell = Process(), broken = Administrator.command.replacingOccurrences(of: "/usr/bin/codesign", with: "/usr/bin/no-such-tool")
    try fm.removeItem(at: program)
    try fm.moveItem(at: real, to: program)
    #expect(broken != Administrator.command)
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = ["-c", broken, "sh", app.path, rule, "/s", "1", "2", "3"]
    shell.standardError = FileHandle.nullDevice
    try shell.run()
    shell.waitUntilExit()
    #expect(shell.terminationStatus == 126)
    try await Task.sleep(for: .milliseconds(300))
    #expect(!fm.fileExists(atPath: result.path))
    #expect(try rootFolders() == before)
    let stopped = ScanSession()
    stopped.stop()
    #expect(Administrator.launch("/s", stopped, app: app.path, requirement: rule, source: ordinary) == .failed)
}

/// Asked to finish up before anything is connected, the request ends. Once connected, only the app's sending half closes,
/// so that the answer to what is under way still arrives.
@Test func finishingUpKeepsTheAnswer() throws {
    let early = ScanSession()
    early.finishUp()
    #expect(throws: ScanSession.Failure.self) { try early.run(ScanConnection(launch: { _, _ in .allowed }, accepts: { _ in true }), launch: { _, _ in .allowed }) { _ in 0 } }
    let session = ScanSession(), heard = Mutex(""), done = DispatchSemaphore(value: 0)
    let connection = ScanConnection(launch: { _, _ in .failed }, accepts: { _ in true })
    let answer = try session.run(connection, launch: { path, _ in
        // The other end, as the copy would be: it notices the end of what the app sends, then still answers.
        Thread.detachNewThread {
            let fd = client(path)
            var byte: UInt8 = 0
            let end = recv(fd, &byte, 1, 0)
            heard.withLock { $0 = end == 0 ? "end" : "data" }
            _ = send(fd, "k", 1, 0)
            close(fd)
            done.signal()
        }
        return .allowed
    }) { fd -> UInt8 in
        session.finishUp()
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 1 ? byte : 0
    }
    _ = done.wait(timeout: .now() + 5)
    #expect(answer == UInt8(ascii: "k") && heard.withLock { $0 } == "end")
}

@Test func rejectsPeersAndCleansUp() {
    let address = Mutex(""), checked = Mutex(false)
    let connection = ScanConnection(launch: { path, _ in
        address.withLock { $0 = path }
        close(client(path))
        return .allowed
    }, accepts: { fd in
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
        checked.withLock { $0 = true }
        return false
    }, timeout: .milliseconds(200))
    #expect(throws: ScanSession.Failure.timeout) { try ScanSession().run(connection, launch: connection.launch) { _ in Issue.record("Unverified peer") } }
    #expect(checked.withLock { $0 })
    let directory = address.withLock { ($0 as NSString).deletingLastPathComponent }
    #expect(!FileManager.default.fileExists(atPath: directory))
}

extension Window {
    @Test func everyoneActions() async throws {
        let p = Preferences.shared, owners = p.showsOwners, logical = p.usesLogicalSize
        p.showsOwners = true
        defer { p.showsOwners = owners; p.usesLogicalSize = logical }
        let tree = sample(), main = windowForTest(simulated(tree)), window = main.window!
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        main.scanEveryone(nil)
        try await wait { !main.busy && main.map.map != nil }
        #expect(main.full?.administrator == true && main.report?.deniedAccess == true)
        #expect(main.status.stringValue.contains("blocked"))
        #expect(main.report?.space?.measured == 8192)
        let button = main.spaceButton
        button.sendAction(button.action, to: button.target)
        #expect(main.isDiskShown && main.disk?.notes.contains { $0.detail.contains("even with Full Disk Access") } == true)
        // The Disk page has no files, so nothing acts on the selection behind it.
        #expect(!main.validateMenuItem(NSMenuItem(title: "", action: #selector(WindowController.showAdvice), keyEquivalent: "")))
        button.sendAction(button.action, to: button.target)
        #expect(!main.isDiskShown)
        main.files.reveal(1)
        for menu in [main.files.outline.menu!, main.map.menu!] {
            for item in menu.items where ["Reveal in Finder", "Copy Path"].contains(item.title) {
                #expect(!main.validateMenuItem(item))
            }
        }
        let refresh = NSMenuItem(title: "", action: #selector(WindowController.refreshFolder), keyEquivalent: "R")
        // One folder can be read again for as long as that needs no password.
        #expect(main.validateMenuItem(refresh) && !main.modeBar.isHidden)
        main.leaveMode(nil)
        #expect(!main.validateMenuItem(refresh) && main.modeBar.isHidden)
        main.refreshFolder(nil)
        main.refresh(0)
        #expect(!main.busy && main.full?.tree === tree)
        main.filter(by: getuid())
        try await wait { main.report?.whole != nil }
        p.usesLogicalSize.toggle()
        try await wait { main.report?.metric == (logical ? .allocated : .logical) }
        let shown = try #require(main.report)
        #expect(shown.administrator && shown.deniedAccess && shown.space?.measured == 8192)
        #expect(!main.validateMenuItem(refresh))
        main.files.reveal(try #require(shown.tree.nodes.first { shown.original($0) == 2 }))
        main.showAdvice(nil)
        try await wait { !main.advice.facts.isEmpty }
        #expect(main.advice.facts.first?.title == "Administrator access")
        #expect(Array(main.advice.facts.dropFirst()) == Advice.facts(about: [2], in: tree, home: NSHomeDirectory(), account: getuid()))
        let asked = Mutex(false)
        main.connection.launch = { _, _ in asked.withLock { $0 = true }; return .declined }
        main.rescan(nil)
        try await wait { !main.busy }
        #expect(asked.withLock { $0 } && main.report?.tree === shown.tree && main.full?.tree === tree)
        #expect(main.status.stringValue.contains("earlier results"))
        main.clearScan(nil)
        #expect(main.path == nil && main.full == nil && main.report == nil && main.account == nil)
        #expect(main.files.isStart && main.types.table.numberOfRows == 0 && main.totals.owners.table.numberOfRows == 0)
        #expect(main.map.map == nil && main.map.layer?.contents == nil && main.advice.facts.isEmpty && button.isHidden)
    }

    @Test func partialWithoutDenialAndClose() async throws {
        let main = windowForTest(simulated(sample(.changed)))
        main.window!.orderFrontRegardless()
        let saved = Preferences.shared.showsOwners
        defer { Preferences.shared.showsOwners = saved }
        Preferences.shared.showsOwners = false
        main.scanEveryone(nil)
        try await wait { main.report != nil }
        // Scanning everyone shows who owns what, even when it was turned off.
        try await wait { main.lists.owners.state == .on && !main.totals.person.isHidden }
        #expect(main.status.stringValue.lowercased().contains("unaccounted space"))
        #expect(main.disk?.notes.contains { $0.detail.contains("Full Disk Access") } == false)
        #expect(!Report(sample(), metric: .logical, palette: [0]).deniedAccess)
        main.filter(by: getuid())
        main.window!.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(main.report == nil && main.full == nil && main.map.map == nil && main.advice.facts.isEmpty)
    }

    @Test func stopWhileAuthorizing() async throws {
        let gate = DispatchSemaphore(value: 0), pending = Mutex("")
        let main = windowForTest(ScanConnection(launch: { path, _ in
            pending.withLock { $0 = path }
            _ = gate.wait(timeout: .now() + 5)
            return .allowed
        }, accepts: { _ in Issue.record("Obsolete request"); return false }, readSpace: { measured, _ in usage(measured) }))
        main.scanEveryone(nil)
        try await wait { pending.withLock { !$0.isEmpty } }
        #expect(main.busy && main.scanner == nil)
        #expect(main.status.stringValue == "Waiting for your password…" && main.progress == nil)
        for action in [#selector(WindowController.chooseFolder), #selector(WindowController.togglePause),
                       #selector(WindowController.scanEveryone), #selector(WindowController.rescan)] {
            #expect(!main.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        main.togglePause(nil)
        #expect(!main.isPaused)
        main.stopScan(nil)
        main.stopScan(nil)
        #expect(!main.busy && !FileManager.default.fileExists(atPath: pending.withLock { $0 }))
        let next = sample(.changed)
        main.connection = simulated(next)
        main.scanEveryone(nil)
        try await wait { main.full?.tree === next }
        gate.signal()
        try await wait { !FileManager.default.fileExists(atPath: pending.withLock { ($0 as NSString).deletingLastPathComponent }) }
        #expect(main.full?.tree === next && !main.busy)
    }

    @Test(arguments: ["stop", "close", "quit"]) func stopEndsThePasswordRequest(action: String) async throws {
        let state = Mutex((path: "", result: Authorization?.none))
        let ready = NSTemporaryDirectory() + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: ready) }
        let main = windowForTest(ScanConnection(launch: { path, session in
            state.withLock { $0.path = path }
            let result = Administrator.launch(path, session, app: "/usr/bin/true", requirement: "anchor apple", source: """
                do shell script "/usr/bin/touch '\(ready)'"
                delay 60
                """)
            state.withLock { $0.result = result }
            return result
        }, accepts: { _ in false }, readSpace: { measured, _ in usage(measured) }))
        main.scanEveryone(nil)
        try await wait { FileManager.default.fileExists(atPath: ready) }
        #expect(main.busy && state.withLock { $0.result } == nil)
        switch action {
        case "stop": main.stopScan(nil)
        case "close": main.window!.close()
        default:
            let app = AppDelegate()
            app.main = main
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        let folder = state.withLock { ($0.path as NSString).deletingLastPathComponent }
        #expect(!main.busy && !FileManager.default.fileExists(atPath: folder))
        try await wait { state.withLock { $0.result } != nil }
        #expect(state.withLock { $0.result } == .failed)
    }

    @Test func startRowsShowOnlyWhenEmpty() async throws {
        let gate = DispatchSemaphore(value: 0), tree = sample()
        let main = windowForTest(simulated(tree)), outline = main.files.outline
        func title(_ row: Int) -> String { (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as! NSTableCellView).textField!.stringValue }
        func isStart() -> Bool { main.files.isStart && outline.numberOfRows == 4 && !outline.isHiddenOrHasHiddenAncestor && !main.map.isHiddenOrHasHiddenAncestor }
        #expect(isStart() && outline.selectedRow == 1 && main.lists.selected.isEmpty && main.lists.targets.isEmpty)
        #expect(title(0).hasPrefix("This Mac") && title(1) == FileManager.default.displayName(atPath: "/") && title(2).contains("Administrator") && title(3).contains("Folder"))
        for item in outline.menu!.items { #expect(!main.validateMenuItem(item)) }
        // Every choice has its own button, inside the visible list and really under the pointer, also in the smallest window.
        for (size, name) in [(main.window!.minSize, "SNAPSHOT_START_SMALL"), (NSSize(width: 1200, height: 700), "SNAPSHOT_START")] {
            main.window!.setFrame(NSRect(origin: .zero, size: size), display: true)
            main.window!.layoutIfNeeded()
            outline.layoutSubtreeIfNeeded()
            for row in 1...3 {
                let button = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as! StartCell).button
                let middle = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: outline)
                #expect(outline.visibleRect.contains(button.convert(button.bounds, to: outline)))
                #expect(outline.hitTest(outline.convert(middle, to: outline.superview)) === button)
            }
            try await snapshot(main, name)
        }
        // Another text size shows at once, and even the largest leaves the buttons in reach.
        let old = Preferences.shared.fontSize, low = outline.rowHeight
        Preferences.shared.fontSize = 28
        try await wait { outline.rowHeight > low }
        main.window!.setFrame(NSRect(origin: .zero, size: main.window!.minSize), display: true)
        main.window!.layoutIfNeeded()
        let large = (outline.view(atColumn: 0, row: 1, makeIfNecessary: true) as! StartCell)
        large.layoutSubtreeIfNeeded()
        let place = large.button.convert(large.button.bounds, to: outline)
        #expect(large.textField!.font!.pointSize == 28 && place.minX > 0 && place.maxX <= outline.visibleRect.maxX, "\(large.textField!.font!.pointSize) \(place) \(outline.visibleRect) \(main.window!.frame)")
        Preferences.shared.fontSize = old
        try await wait { outline.rowHeight == low }
        // Sorting has nothing to sort, and Return still starts the first row.
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        #expect(isStart() && outline.selectedRow == 1)
        // It folds and unfolds like any folder.
        outline.collapseItem(outline.item(atRow: 0))
        #expect(outline.numberOfRows == 1)
        outline.expandItem(outline.item(atRow: 0))
        // Return on a row starts it. Waiting for the password is not empty, and a refusal brings the rows back.
        main.connection.launch = { _, _ in gate.wait(); return .declined }
        outline.selectRowIndexes([2], byExtendingSelection: false)
        outline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                               characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        #expect(!main.files.isStart && outline.numberOfRows == 0 && main.busy)
        gate.signal()
        try await wait { !main.busy }
        #expect(isStart() && main.status.stringValue == "Scan cancelled." && main.modeBar.isHidden)
        main.connection = simulated(tree)
        // Here by its button. The rows of a scan are then as low as ever.
        let button = (outline.view(atColumn: 0, row: 2, makeIfNecessary: true) as! StartCell).button
        button.sendAction(button.action, to: button.target)
        try await wait { main.report != nil }
        #expect(outline.rowHeight < 30)
        #expect(!main.files.isStart && main.window!.firstResponder === outline)
        main.clearScan(nil)
        // Clearing a scan does not end administrator mode.
        #expect(isStart() && !main.modeBar.isHidden)
        main.window!.close()
        #expect(main.modeBar.isHidden && !main.administrator.isOn)
    }

    /// Stop may arrive before the scan's own thread has begun.
    @Test func immediateStopIsKept() async throws {
        try await withFixture { path in
            var stopped = 0
            for _ in 0..<20 {
                let main = WindowController()
                main.scan(path)
                main.stopScan(nil)
                try await wait { !main.busy }
                if main.report?.tree.state != .complete { stopped += 1 }
            }
            // A tiny scan may win the race now and then, but Stop must not be lost.
            #expect(stopped > 0)
        }
    }

    @Test func startPageStaysAwayWhileFiltering() async throws {
        let gate = DispatchSemaphore(value: 0)
        let main = windowForTest(simulated(sample()))
        main.filter(by: getuid())
        main.ownerFilter = { gate.wait(); let part = $0.owned(by: $1); return (part.tree, part.original) }
        main.scanEveryone(nil)
        try await wait { !main.busy && main.full != nil }
        #expect(main.report == nil && !main.files.isStart)
        // Asking for the password again interrupts the filter. A stop must bring the filtered results back.
        main.connection.receive = { _, _, _ in throw RelayError.disconnected }
        main.ownerFilter = { let part = $0.owned(by: $1); return (part.tree, part.original) }
        main.scanEveryone(nil)
        gate.signal()
        try await wait { !main.busy && main.report != nil }
        #expect(!main.files.isStart && main.full != nil && main.account == getuid())
        // Interrupted while switching to another person, the panes must match the choice.
        main.ownerFilter = { gate.wait(); let part = $0.owned(by: $1); return (part.tree, part.original) }
        main.filter(by: getuid() + 1)
        main.connection.launch = { _, _ in .declined }
        main.scanEveryone(nil)
        gate.signal()
        gate.signal()
        try await wait { !main.busy && main.report?.tree.accounts.map(\.id) == [getuid() + 1] }
    }

    @Test func unreadFoldersShowNoCounts() async throws {
        let main = windowForTest(simulated(sample(unfinished: true)))
        main.scanEveryone(nil)
        try await wait { main.report != nil }
        let view = main.files.outline
        view.expandItem(nil, expandChildren: true)
        func files(_ name: String) throws -> String {
            func text(_ row: Int, _ id: String) -> String {
                let column = view.tableColumns.firstIndex { $0.title == id }!
                return (view.view(atColumn: column, row: row, makeIfNecessary: true) as! NSTableCellView).textField!.stringValue
            }
            let row = try #require((0..<view.numberOfRows).first { text($0, "Name").hasPrefix(name) })
            return text(row, "Files")
        }
        #expect(try files("Cloud") == "")
        #expect(try files("Users") == "≥ 2")
        #expect(try files(NSUserName()) == "1")
    }

    @Test func stopDuringTransfer() async throws {
        let socket = Mutex<Int32>(-1), done = Mutex(false)
        let main = windowForTest(ScanConnection(launch: { path, _ in
            _ = client(path)
            return .allowed
        }, order: { _, path, _ in
            socket.withLock { $0 = client(path) }
            return true
        }, accepts: { _ in true }, receive: { fd, _, progress in
            progress(ScanCore.Progress(entries: 37, provisionalBytes: 42))
            var byte: UInt8 = 0
            #expect(read(fd, &byte, 1) == 0)
            done.withLock { $0 = true }
            return sample()
        }, readSpace: { measured, _ in StartupSpace(measured: measured, plist: nil, root: "", writable: "") }))
        defer { socket.withLock { if $0 >= 0 { close($0) } } }
        main.scanEveryone(nil)
        try await wait { main.block?.details.stringValue.contains("37 items") == true }
        #expect(main.status.stringValue.isEmpty && main.block?.bar.isIndeterminate == true)
        #expect(main.busy)
        main.stopScan(nil)
        try await wait { done.withLock { $0 } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!main.busy && main.full == nil && main.status.stringValue == "Scan stopped.")
        #expect(main.progress == nil && main.block == nil && main.files.isStart)
    }
}

extension Window {
    @Test func brokenTransfer() async throws {
        let main = windowForTest(simulated(sample()))
        main.connection.receive = { _, _, _ in throw RelayError.disconnected }
        main.scanEveryone(nil)
        try await wait { !main.busy }
        #expect(main.report == nil && main.scanner == nil && main.path == nil)
        #expect(main.progress == nil && main.block == nil && main.files.isStart)
        #expect(main.status.stringValue == "Couldn’t get the scan results.")
    }

    @Test func fullBlockedPaths() {
        let tree = sample(.changed)
        var parent: NodeID = 0
        for i in 1...12 {
            parent = Array("level-\(i)".utf8).withUnsafeBytes {
                tree.append(name: $0, parent: parent, flags: NodeFlags(kind: .directory, volume: 0),
                            fileID: UInt64(100 + i), allocated: 0, logical: 0, modified: 0, account: 0)!
            }
            tree.record(Event(node: parent, stage: .list, code: .denied, errno: EPERM))
        }
        tree.record(Event(node: parent, stage: .list, code: .denied, errno: EPERM))
        func folders() -> Report.BlockedFolders {
            Report(tree, metric: .allocated, palette: [1], administrator: true).blockedFolders
        }
        let result = folders()
        #expect(!result.incomplete && result.rows.count == 12)
        #expect(result.rows.last?.path == (1...12).map { "/level-\($0)" }.joined())
        tree.recordOmitted(.denied, in: parent, count: 1)
        #expect(folders().incomplete)
    }

    @Test func fileOnlyDenial() {
        let tree = sample(.changed)
        tree.record(Event(node: 3, stage: .entry, code: .denied))
        #expect(!Report(tree, metric: .logical, palette: [0], administrator: true).deniedAccess)
    }
}

extension Window {
    @Test func diskProgress() async throws {
        let gate = DispatchSemaphore(value: 0)
        var connection = simulated(sample())
        // Until macOS has said what snapshots hold, there is no share to show.
        let known = Mutex(false)
        connection.readSpace = { measured, _ in usage(measured, snapshots: known.withLock { $0 } ? snapshots { _, _ in 0 } : nil) }
        connection.receive = { _, _, _ in
            _ = gate.wait(timeout: .now() + 10)
            return sample()
        }
        let main = windowForTest(connection)
        var time = 0.0
        main.now = { time }
        defer { gate.signal(); main.window?.orderOut(nil) }
        main.scanEveryone(nil)
        try await wait { main.progress?.space != nil }
        let scan = try #require(main.progress)
        #expect(main.files.outline.numberOfRows == 1 && main.block == nil)
        scan.record(.init(entries: 317_000, provisionalBytes: 40_000_000_000))
        time = 0.29
        main.updateProgress()
        #expect(main.block == nil)
        time = 0.3
        main.updateProgress()
        let block = try #require(main.block)
        #expect(scan.percent == nil && block.bar.isIndeterminate)
        known.withLock { $0 = true }
        scan.space = main.connection.readSpace(nil, true)
        scan.record(.init(entries: 412_000, provisionalBytes: 52_800_000_000))
        time = 1.3
        main.updateProgress()
        #expect(scan.rate == 95_000 && scan.percent == 44)
        #expect(block.heading.stringValue == "Scanning Example HD  ·  about 44% of the space files use")
        #expect(!block.bar.isIndeterminate && block.bar.doubleValue == 44)
        #expect(main.status.stringValue.isEmpty && block.view.superview === main.map)
        try await snapshot(main, "SNAPSHOT_PROGRESS")
        time = 2.5
        main.updateProgress()
        #expect(scan.rate == 0 && block.details.stringValue.contains("0 per second"))
        scan.record(.init(entries: 420_000, provisionalBytes: .max))
        time = 3
        main.updateProgress()
        #expect(scan.percent == 99 && block.bar.doubleValue == 99)
        gate.signal()
        try await wait { !main.busy }
        #expect(main.report != nil && main.progress == nil && main.block == nil && block.view.superview == nil)

        let previous = try #require(main.report?.tree)
        main.connection.receive = { _, _, _ in
            _ = gate.wait(timeout: .now() + 10)
            throw RelayError.disconnected
        }
        main.rescan(nil)
        try await wait { main.progress != nil }
        time = 4
        main.updateProgress()
        #expect(main.block != nil && main.report == nil && main.full == nil)
        gate.signal()
        try await wait { !main.busy }
        #expect(main.report?.tree === previous && main.full?.tree === previous)
        #expect(main.block == nil && main.status.stringValue.contains("earlier results"))
    }
}

@MainActor @Test func folderEstimate() {
    let scan = ScanProgress("/Example", refreshing: false, previous: 200)
    scan.start(at: 0)
    scan.record(.init(entries: 50, provisionalBytes: 100))
    scan.sample(at: 0.5, paused: false)
    #expect(scan.title.hasSuffix("about 25%") && scan.rate == 100)
    scan.record(.init(entries: 250, provisionalBytes: 500))
    scan.sample(at: 8, paused: true)
    #expect(scan.percent == 25 && scan.rate == 0)
    scan.sample(at: 9, paused: false)
    #expect(scan.percent == 99 && scan.rate == 0)
    scan.record(.init(entries: 260, provisionalBytes: 550))
    scan.sample(at: 9.5, paused: false)
    #expect(scan.rate == 20)
}

/// The administrator's side of every job, with the real protocol, played by a thread of this test as this account.
private func played(_ passwords: Counter, trash: String, opening closed: String) -> ScanConnection {
    ScanConnection(launch: { path, _ in passwords.add(); _ = client(path); return .allowed }, order: { job, path, _ in
        let fd = client(path)
        Thread.detachNewThread {
            defer { close(fd) }
            if job == .trash {
                guard let items = AdminTrash.receive([AdminTrash.Item].self, from: fd) else { return }
                // An administrator can read what the account could not.
                chmod(closed, 0o700)
                for outcome in AdminTrash.move(items, trash: trash, owner: getuid()) { _ = AdminTrash.send(outcome, to: fd) }
            } else if let order = try? Relay.order(from: fd) {
                // The whole disk is not for a test. It waits to be stopped.
                if order.path == "/" { var byte: UInt8 = 0; _ = recv(fd, &byte, 1, 0); return }
                let scanner = Scanner(workers: 1)
                _ = Relay.send(order.tree.map { scanner.refresh(order.folder, in: $0, home: "/private/var/root") } ?? scanner.scan(order.path, home: "/private/var/root"), to: fd)
            }
        }
        return true
    }, accepts: { _ in true })
}
private final class Counter: Sendable {
    private let value = Mutex(0)
    func add() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

extension Window {
    /// One password, then scans, readings of one folder and moves to the Trash follow without a question.
    @Test func onePasswordForEverything() async throws {
        let owners = Preferences.shared.showsOwners
        defer { Preferences.shared.showsOwners = owners }
        // Not below /private, which counts as a system location.
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/dirstatmac-test-\(UUID().uuidString)"), fm = FileManager.default
        let data = root.appending(path: "data"), bin = root.appending(path: "bin")
        for name in ["data/old/deep", "data/keep", "bin", "data/other/.Trash/thrown"] { try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
        for name in ["old/deep/a", "keep/b", "other/.Trash/c", "other/.Trash/.DS_Store", "other/.Trash/thrown/d"] { try Data(repeating: 1, count: 9000).write(to: data.appending(path: name)) }
        defer { chmod(data.path + "/old/deep", 0o700); try? fm.removeItem(at: root) }
        let passwords = Counter(), main = WindowController()
        main.connection = played(passwords, trash: bin.path, opening: data.path + "/old/deep")
        // This account may move nothing here, and the real Trash is never used.
        main.makeTrash = { Trash(mover: { _ in throw CocoaError(.fileWriteNoPermission) }) }
        main.window!.orderFrontRegardless()
        defer { main.window!.close() }
        func names() -> Set<String> { Set(main.report!.tree.nodes.map { main.report!.tree.displayName($0) }) }
        func select(_ path: String) throws {
            let tree = main.report!.tree
            main.files.reveal(try #require(tree.nodes.first { tree.path($0) == path }))
        }
        main.scanEveryone(nil)
        // Stopped, the mode stays on.
        try await wait { passwords.count == 1 && main.administrator.isOn }
        main.stopScan(nil)
        try await wait { !main.busy && !main.modeBar.isHidden }
        main.scan(data.path)
        try await wait { !main.busy && main.report != nil }
        #expect(main.full?.administrator == true && main.window!.title == data.path && names().isSuperset(of: ["a", "b"]))
        try await snapshot(main, "SNAPSHOT_MODE")
        main.explainMode()
        #expect(main.advice.facts.count == 4)
        main.advice.close()
        // One folder again.
        try Data(repeating: 1, count: 9000).write(to: data.appending(path: "keep/new"))
        try select(data.path + "/keep")
        main.refreshFolder(nil)
        try await wait { !main.busy && names().contains("new") }
        // Moved without a click, though this account can no longer look inside, and the list follows.
        chmod(data.path + "/old/deep", 0)
        try select(data.path + "/old")
        main.moveToTrash(nil)
        try await wait { !main.busy && !names().contains("old") }
        #expect(fm.fileExists(atPath: bin.path + "/old/deep/a") && !fm.fileExists(atPath: data.path + "/old") && main.trashSheet == nil)
        // One that looks movable, until macOS says no.
        try select(data.path + "/keep/new")
        main.moveToTrash(nil)
        try await wait { !main.busy && !names().contains("new") }
        #expect(fm.fileExists(atPath: bin.path + "/new") && main.trashSheet == nil && passwords.count == 1)
        // Another account's Trash, cleared into this one. The folder itself stays.
        try select(data.path + "/other/.Trash")
        main.moveToTrash(nil)
        try await wait { !main.busy && !names().contains("thrown") }
        #expect(fm.fileExists(atPath: bin.path + "/thrown/d") && fm.fileExists(atPath: bin.path + "/c"))
        #expect(fm.fileExists(atPath: data.path + "/other/.Trash") && main.trashSheet == nil && passwords.count == 1)
        // A whole scan of a folder in the list.
        try select(data.path + "/keep")
        main.scanFromHere(nil)
        try await wait { !main.busy && main.path == data.path + "/keep" && main.report != nil }
        #expect(main.report?.administrator == true && passwords.count == 1)
        main.leaveMode(nil)
        #expect(!main.administrator.isOn && main.modeBar.isHidden && main.report != nil)
    }

    @Test func scanFromHere() async throws {
        try await withFixture { path in
            let main = WindowController()
            main.scan(path)
            try await wait { !main.busy && main.report != nil }
            let tree = main.report!.tree, item = main.files.outline.menu!.items[0]
            #expect(item.title == "Scan From Here")
            main.files.reveal(try #require(tree.nodes.first { tree.kind($0) == .file }))
            #expect(!main.validateMenuItem(item))
            main.files.reveal(try #require(tree.nodes.first { tree.path($0) == path + "/big" }))
            #expect(main.validateMenuItem(item))
            main.scanFromHere(nil)
            try await wait { !main.busy && main.path == path + "/big" }
            #expect(main.report?.tree.rootPath == path + "/big" && main.report?.administrator == false)
        }
    }
}
