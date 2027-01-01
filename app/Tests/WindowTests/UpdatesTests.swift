// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Testing
@testable import DirStatMac

extension Window {
    /// A build without Sparkle has no update command. `app/update-test.sh` covers one that has it.
    @Test func noUpdatesWithoutSparkle() {
        #expect(Updates() == nil)
        let app = AppDelegate()
        app.main = WindowController()
        let items = app.menu().items[0].submenu!.items.map(\.title)
        #expect(items.first == "About DirStatMac" && !items.contains { $0.contains("Update") })
    }
}
