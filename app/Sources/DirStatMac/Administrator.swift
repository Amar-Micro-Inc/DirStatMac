// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ScanCore
import struct ScanCore.Progress
import Synchronization

enum Authorization { case allowed, declined, failed }

/// What the kernel recorded about a running program's signature.
@_silgen_name("csops") private func csops(_ pid: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32

enum Administrator {
    // Variable values arrive as program arguments, never as script source.
    static let privileged = " with prompt \"DirStatMac needs permission to measure and move everyone’s files until you quit it.\" with administrator privileges"
    static let source = """
        on run argv
            set cmd to "set --"
            repeat with i from 1 to 6
                set cmd to cmd & " " & quoted form of item i of argv
            end repeat
            do shell script cmd & linefeed & item 7 of argv\(privileged)
        end run
        """

    // The app is copied to where only root can change it. There it must prove to be the very build that asked,
    // and nothing in the way to its program may be a link. Only that copy runs. The copy and the check each have a time limit.
    // A tool that cannot be started counts as a failure, never as a pass.
    // The parent owns cleanup until the detached subshell takes over.
    static let command = #"""
    set -eu
    umask 077
    cd /
    d=$(/usr/bin/mktemp -d /private/tmp/dirstatmac-root.XXXXXXXX)
    trap '/bin/rm -rf "$d"' EXIT
    a="$d/DirStatMac.app"
    /usr/bin/env -i /usr/bin/perl -e 'alarm 20; exec @ARGV; exit 126' /usr/bin/ditto --noqtn "$1" "$a"
    for p in "$a" "$a/Contents" "$a/Contents/MacOS" "$a/Contents/MacOS/DirStatMac"; do [ ! -L "$p" ] || exit 1; done
    [ -f "$a/Contents/MacOS/DirStatMac" ] || exit 1
    /usr/bin/env -i /usr/bin/perl -e 'alarm 20; exec @ARGV; exit 126' /usr/bin/codesign --verify --strict --deep -R="$2" "$a"
    (
        trap '/bin/rm -rf "$d"' EXIT
        /usr/bin/env -i PATH=/usr/bin:/bin "$a/Contents/MacOS/DirStatMac" \#(Helper.flag) "$3" "$4" "$5" "$6"
    ) </dev/null >/dev/null 2>&1 &
    trap - EXIT
    """#

    static func arguments(app: String, requirement: String, socket: String, uid: uid_t) -> [String]? {
        guard uid != 0, uid < UInt32(Int32.max), app.hasPrefix("/"), !app.utf8.contains(0),
              !requirement.isEmpty, !requirement.utf8.contains(where: { $0 < 32 || $0 == 127 }),
              let version = processVersion() else { return nil }
        return [app, requirement, socket, String(uid), String(getpid()), String(version), command]
    }

    /// The exact build that is running, as the kernel knows it. An older build with the same signer does not fit,
    /// nor does one that replaced this app on the disk after it was opened.
    static func ownRequirement() -> String? {
        var hash = [UInt8](repeating: 0, count: 20)
        // CS_OPS_CDHASH
        guard csops(getpid(), 5, &hash, hash.count) == 0 else { return nil }
        return "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
    }

    /// Tells this process apart from a later one with the same number.
    static func processVersion() -> UInt32? {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
        } }
        return result == KERN_SUCCESS ? token.val.7 : nil
    }

    // A child process owns the password request, so Stop and Quit can end it.
    static func launch(_ socket: String, _ session: ScanSession, app: String?, requirement: String?,
                       source: String = source) -> Authorization {
        guard let app, let requirement,
              let values = arguments(app: app, requirement: requirement, socket: socket, uid: getuid()) else { return .failed }
        let script = Process(), errors = Pipe()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        script.arguments = ["-e", source] + values
        script.standardInput = FileHandle.nullDevice
        script.standardOutput = FileHandle.nullDevice
        script.standardError = errors
        guard session.start(script) else { return .failed }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        script.waitUntilExit()
        if script.terminationReason == .exit && script.terminationStatus == 0 { return .allowed }
        return declined(text) ? .declined : .failed
    }

    static func declined(_ error: String) -> Bool {
        let end = error.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["(-128)", "(-60005)", "(-60006)"].contains { end.hasSuffix($0) }
    }

    static func isRoot(_ fd: Int32) -> Bool {
        var uid = uid_t.max, gid = gid_t.max
        return getpeereid(fd, &uid, &gid) == 0 && uid == 0
    }
}

struct ScanConnection: Sendable {
    /// Asks for the password and starts the copy that stays.
    var launch: @Sendable (String, ScanSession) -> Authorization
    /// Has that copy, at the other end of the descriptor, do a job over the socket at the path.
    var order: @Sendable (Helper.Job, String, Int32) -> Bool = { Helper.order($0, at: $1, over: $2) }
    var accepts: @Sendable (Int32) -> Bool
    var receive: @Sendable (Int32, Relay.Order, (Progress) -> Void) throws -> Tree = { try Relay.perform($1, over: $0, progress: $2) }
    var readSpace: @Sendable (_ measured: UInt64?, _ fresh: Bool) -> StartupSpace = StartupSpace.read
    var timeout: Duration = .seconds(30)
    // Pin the bundle values when the window is created, before any request.
    static let live: ScanConnection = {
        let app = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundlePath : nil
        let requirement = Administrator.ownRequirement()
        return ScanConnection(launch: { Administrator.launch($0, $1, app: app, requirement: requirement) }, accepts: Administrator.isRoot)
    }()
}

/// Administrator mode: the connection to the copy that runs as administrator. On from the first password until it is let go,
/// and every job in between goes to that copy without another password.
final class AdministratorMode: Sendable {
    private let control = Mutex(Int32(-1))

    /// Asks the system, so a copy that has died counts as off.
    var isOn: Bool { control.withLock { $0 >= 0 && Helper.isAlive($0) } }
    func turnOff() { control.withLock { Self.drop(&$0) } }
    deinit { turnOff() }
    private static func drop(_ fd: inout Int32) {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    /// Runs one job, after asking for the password if the mode is off. Blocks. `session` stops it at any stage.
    func run<T>(_ job: Helper.Job, _ session: ScanSession, _ connection: ScanConnection, authorized: () -> Void = {},
                exchange: (Int32) throws -> T) throws -> T {
        if !isOn {
            // A copy kept apart from the session, which closes its own.
            let kept = try session.run(connection, launch: connection.launch) { fcntl($0, F_DUPFD_CLOEXEC, 0) }
            guard kept >= 0 else { throw ScanSession.Failure.connection }
            control.withLock { Self.drop(&$0); $0 = kept }
        }
        authorized()
        return try session.run(connection, launch: { path, _ in
            self.control.withLock { $0 >= 0 && connection.order(job, path, $0) } ? .allowed : .failed
        }, exchange: exchange)
    }
}

/// One listener per request. Only the worker closes descriptors. Stop interrupts
/// a blocking receive under the same lock that protects against descriptor reuse.
final class ScanSession: Sendable {
    enum Failure: Error { case declined, launch, timeout, connection }
    private struct State { var stopped = false, peer: Int32 = -1, directory: String?, script: Process? }
    private let state = Mutex(State())

    func stop() { state.withLock { Self.halt(&$0) } }

    private static func halt(_ state: inout State) {
        state.stopped = true
        if state.peer >= 0 { shutdown(state.peer, SHUT_RDWR) }
        state.script?.terminate()
        clear(&state)
    }

    private static func clear(_ state: inout State) {
        state.script = nil
        if let directory = state.directory {
            unlink(directory + "/scan")
            rmdir(directory)
            state.directory = nil
        }
    }

    /// Lets what is under way finish and be answered, and nothing more start. Before any connection this is Stop.
    /// Decided and done in one step: a connection made in between would otherwise be cut while a move is under way.
    func finishUp() {
        state.withLock {
            if $0.peer >= 0 { shutdown($0.peer, SHUT_WR) } else { Self.halt(&$0) }
        }
    }

    /// Start under the lock so Stop either prevents the request or ends it.
    func start(_ script: Process) -> Bool {
        state.withLock {
            guard !$0.stopped, (try? script.run()) != nil else { return false }
            $0.script = script
            return true
        }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path), !path.utf8.contains(0) else { throw Failure.connection }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// Has `launch` start something as administrator, waits for it to call back, and hands `exchange` the connection.
    /// Can be used again, unless it was stopped.
    func run<T>(_ connection: ScanConnection, launch: (String, ScanSession) -> Authorization, exchange: (Int32) throws -> T) throws -> T {
        defer { state.withLock { Self.clear(&$0) } }
        // Create and register together, so Stop and Quit never miss the folder.
        let directory = try state.withLock {
            var template = Array("/private/tmp/dirstatmac.XXXXXX".utf8CString)
            guard !$0.stopped, mkdtemp(&template) != nil else { throw Failure.connection }
            let directory = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            $0.directory = directory
            return directory
        }
        let path = directory + "/scan"
        var address = try Self.address(path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure.connection }
        defer { close(listener) }
        guard fcntl(listener, F_SETFD, FD_CLOEXEC) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0,
              withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                  bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
              } }) == 0 else { throw Failure.connection }
        guard listen(listener, 1) == 0 else { throw Failure.connection }
        switch launch(path, self) {
        case .declined: throw Failure.declined
        case .failed: throw Failure.launch
        case .allowed: break
        }
        let deadline = ContinuousClock.now + connection.timeout
        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < deadline {
            guard !state.withLock({ $0.stopped }) else { throw Failure.connection }
            let ready = poll(&pending, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, ContinuousClock.now < deadline else { throw Failure.timeout }
            let peer = accept(listener, nil, nil)
            if peer < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard peer >= 0 else { throw Failure.connection }
            defer { close(peer) }
            guard fcntl(peer, F_SETFD, FD_CLOEXEC) == 0, fcntl(peer, F_SETFL, 0) == 0 else { throw Failure.connection }
            guard connection.accepts(peer) else { continue }
            try state.withLock {
                guard !$0.stopped else { throw Failure.connection }
                $0.peer = peer
            }
            defer { state.withLock { $0.peer = -1 } }
            return try exchange(peer)
        }
        throw Failure.timeout
    }
}
