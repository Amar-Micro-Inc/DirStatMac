// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import ScanCore

func stop(_ message: String) -> Never { fputs(message + "\n", stderr); exit(2) }

let usage = """
    Usage: dirstatmac scan FOLDER [--workers 1-32] [--top N] [--export FILE [--case ID] [--step STEP]]
    Read-only. Stays on one volume and skips cloud storage unless FOLDER is a cloud folder.
    """

var arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2, arguments.removeFirst() == "scan" else { stop(usage) }
let root = arguments.removeFirst()
var workers = 4, top = 15, exportPath: String?, caseID = "", step = ""
while !arguments.isEmpty {
    let option = arguments.removeFirst()
    guard !arguments.isEmpty else { stop(usage) }
    let value = arguments.removeFirst()
    switch option {
    case "--workers": guard let n = Int(value), 1...32 ~= n else { stop(usage) }; workers = n
    case "--top": guard let n = Int(value), n >= 0 else { stop(usage) }; top = n
    case "--export": exportPath = value
    case "--case": caseID = value
    case "--step": step = value
    default: stop(usage)
    }
}

let clock = ContinuousClock(), began = clock.now
let status = runCommand { home in
    // Control-C cancels the scan and still reports what was found. Blocked here, taken by one waiting thread.
    var signals = sigset_t()
    sigemptyset(&signals); sigaddset(&signals, SIGINT)
    pthread_sigmask(SIG_BLOCK, &signals, nil)
    let scanner = Scanner(workers: workers)
    var waiter: pthread_t?
    pthread_create(&waiter, nil, {
        var signals = sigset_t(), received: Int32 = 0
        sigemptyset(&signals); sigaddset(&signals, SIGINT)
        sigwait(&signals, &received)
        Unmanaged<Scanner>.fromOpaque($0).takeRetainedValue().cancel()
        return nil
    }, Unmanaged.passRetained(scanner).toOpaque())

    let interactive = isatty(STDERR_FILENO) == 1
    var shown = began
    let tree = scanner.scan(root, home: home) { progress in
        guard interactive, clock.now - shown > .milliseconds(100) else { return }
        shown = clock.now
        fputs("\r\(progress.entries) items, about \(size(progress.provisionalBytes))\u{1B}[K", stderr)
    }
    if interactive { fputs("\r\u{1B}[K", stderr) }
    return tree
} output: { tree in
    let elapsed = clock.now - began

    if let exportPath { export(tree, to: exportPath, caseID: caseID, step: step, workers: workers) }
    else { report(tree, top: top, elapsed: elapsed) }
}
exit(status)
