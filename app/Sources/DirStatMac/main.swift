// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ScanCore
import Trash

// Started as administrator by the app, this only does the jobs the app asks for. It never shows a window.
switch CommandLine.arguments.dropFirst().first {
case Helper.flag: Helper.serve(CommandLine.arguments) { Helper.attend(CommandLine.arguments, $0) }
case Helper.Job.scan.flag: Helper.serve(CommandLine.arguments, work: Helper.scan)
case Helper.Job.trash.flag: Helper.serve(CommandLine.arguments, work: AdminTrash.serve)
default: break
}
// As administrator it is never an app with windows, whatever it was started with.
if geteuid() == 0 || getuid() == 0 { exit(1) }

// Nothing in this app may download an online-only file. Each scan thread also sets and checks this for itself.
_ = forbidDownloads(wholeProcess: true)
let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
