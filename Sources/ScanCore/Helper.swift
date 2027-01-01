// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import MachO

/// The app run a second time as administrator, without a window. The first copy stays until the app goes away or lets it go,
/// and starts one more copy of itself for each job the app asks for, so the password is asked for once.
public enum Helper {
    public static let flag = "--administrator"
    public enum Job: UInt8, Sendable, CaseIterable {
        case scan = 1, trash
        public var flag: String { self == .scan ? "--scan-as-administrator" : "--trash-as-administrator" }
    }

    /// The app's side: asks the copy for a job, to be done over the socket at `path`.
    public static func order(_ job: Job, at path: String, over fd: Int32) -> Bool {
        let bytes = [job.rawValue] + path.utf8
        return validPath(path) && send(fd, bytes, bytes.count, MSG_NOSIGNAL) == bytes.count
    }
    /// Whether the copy is still there. It never sends anything, so silence is good news.
    public static func isAlive(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && (errno == EAGAIN || errno == EINTR)
    }

    /// The copy that stays. Anything it does not understand ends it, and so does the end of the app.
    public static func attend(_ arguments: [String], _ fd: Int32) {
        // Finished jobs leave nothing behind to be collected.
        signal(SIGCHLD, SIG_IGN)
        attend(fd) { start($0, at: $1, arguments) }
    }
    static func attend(_ fd: Int32, start: (Job, String) -> Bool) {
        var order = [UInt8](repeating: 0, count: 1 + pathLength)
        // The connection was made without blocking. From here on it waits, for as long as the app has nothing to ask.
        guard fcntl(fd, F_SETFL, 0) == 0 else { return }
        while recv(fd, &order, order.count, MSG_WAITALL) == order.count {
            guard let job = Job(rawValue: order[0]), let path = String(validating: order.dropFirst(), as: UTF8.self), validPath(path),
                  start(job, path) else { return }
        }
    }

    /// Reads what the app asks for, scans, and sends the result. Ends the process once the scan is done.
    public static func scan(_ fd: Int32) {
        guard let order = try? Relay.order(from: fd), watch(fd) else { return }
        let scanner = Relay.scanner(), home = "/private/var/root"
        func report(_ progress: Progress) { if !Relay.send(progress, to: fd) { _exit(1) } }
        let tree = order.tree.map { scanner.refresh(order.folder, in: $0, home: home, progress: report) }
            ?? scanner.scan(order.path, home: home, progress: report)
        _exit(Relay.send(tree, to: fd) ? 0 : 1)
    }

    /// Checks who is asking, then hands `work` the connection to the app. Never returns.
    public static func serve(_ arguments: [String], work: (Int32) -> Void) -> Never {
        // Only an administrator has any use for this, and nothing is started for anyone else.
        guard geteuid() == 0 else { _exit(1) }
        let allowed = authorize(policy: { forbidDownloads(wholeProcess: true) == 0 },
                        readback: { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS)
                            == IOPOL_MATERIALIZE_DATALESS_FILES_OFF },
                        arguments: { Array(arguments.prefix(1) + arguments.dropFirst(2)) }, effective: geteuid,
                        connect: connectOnce, peer: recipient, run: work)
        _exit(allowed ? 0 : 1)
    }

    /// macOS grants Full Disk Access by the program it holds responsible, which at first is whatever asked for the password.
    /// Started as responsible for itself, the copy for a job is judged as the app it is. Where macOS offers no such start, it runs without.
    private static func start(_ job: Job, at path: String, _ arguments: [String]) -> Bool {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        var size = UInt32(MAXPATHLEN), program = [CChar](repeating: 0, count: Int(MAXPATHLEN)), attributes: posix_spawnattr_t?
        guard _NSGetExecutablePath(&program, &size) == 0, posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") {
            _ = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
        }
        // The same app is asking, so everything but the job and its socket stays as it was.
        var values = ([arguments[0], job.flag, path] + arguments.dropFirst(3)).map { strdup($0) } + [nil]
        defer { values.forEach { free($0) } }
        // A missing value would cut the list short and start something else.
        guard values.dropLast().allSatisfy({ $0 != nil }) else { return false }
        var child: pid_t = 0
        return posix_spawn(&child, program, nil, &attributes, &values, environ) == 0
    }

    static func authorize(policy: () -> Bool, readback: () -> Bool, arguments: () -> [String],
                          effective: () -> uid_t, connect: (String) -> Int32, peer: (Int32) -> Recipient?,
                          run: (Int32) -> Void) -> Bool {
        guard policy(), readback() else { return false }
        let args = arguments()
        guard args.count == 5, validPath(args[1]), let uid = uid_t(args[2]), String(uid) == args[2],
              uid != 0, uid < UInt32(Int32.max), let pid = pid_t(args[3]), String(pid) == args[3], pid > 1,
              let version = UInt32(args[4]), String(version) == args[4], effective() == 0 else { return false }
        let fd = connect(args[1])
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard peer(fd) == Recipient(uid: uid, pid: pid, version: version) else { return false }
        run(fd)
        return true
    }

    private static let prefix = "/private/tmp/dirstatmac.", suffix = "/scan"
    static let pathLength = prefix.utf8.count + 6 + suffix.utf8.count
    private static func validPath(_ path: String) -> Bool {
        let bytes = path.utf8
        guard bytes.count == pathLength,
              bytes.starts(with: prefix.utf8), bytes.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) else { return false }
        return bytes.dropFirst(prefix.utf8.count).prefix(6).allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    private static func connectOnce(_ path: String) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                  connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
              } }) == 0 else { close(fd); return -1 }
        return fd
    }

    /// The exact process that asked, so that no other program of the same user can take its place.
    /// The version tells two processes apart when macOS reuses a number.
    struct Recipient: Equatable { var uid: uid_t, pid: pid_t, version: UInt32 }
    static func recipient(_ fd: Int32) -> Recipient? {
        var token = audit_token_t(), size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return nil }
        return Recipient(uid: token.val.1, pid: pid_t(bitPattern: token.val.5), version: token.val.7)
    }

    /// Nothing more is expected once the work is known. Data, EOF and permanent errors all terminate the one-shot process.
    static func watch(_ fd: Int32) -> Bool {
        var thread: pthread_t?
        return pthread_create(&thread, nil, { context in
            let fd = Int32(Int(bitPattern: context))
            var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while poll(&pending, 1, -1) < 0 && errno == EINTR {}
            _exit(1)
        }, UnsafeMutableRawPointer(bitPattern: Int(fd))) == 0
    }
}
