// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Updates through Sparkle, in builds that carry it. The framework is loaded here, by the app with a window,
/// so the copy that runs as administrator never runs any of its code. Other builds have no update command.
@MainActor final class Updates {
    static let action = Selector(("checkForUpdates:"))
    /// Sparkle's own controller. It answers the menu command and says when that is possible.
    let controller: NSObject
    private let updater: NSObject

    init?(_ bundle: Bundle = .main) {
        guard bundle.object(forInfoDictionaryKey: "SUFeedURL") is String,
              let folder = bundle.privateFrameworksURL, let framework = Bundle(url: folder.appending(path: "Sparkle.framework")), framework.load(),
              let type = NSClassFromString("SPUStandardUpdaterController") as? NSObject.Type else { return nil }
        // The initializer takes over the new object and hands back one to keep. It also starts the updater.
        let start = Selector(("initWithUpdaterDelegate:userDriverDelegate:"))
        guard type.instancesRespond(to: start), type.instancesRespond(to: Self.action),
              let new = (type as AnyObject).perform(Selector(("alloc")))?.takeUnretainedValue(),
              let controller = new.perform(start, with: nil, with: nil)?.takeRetainedValue() as? NSObject,
              let updater = controller.value(forKey: "updater") as? NSObject else { return nil }
        (self.controller, self.updater) = (controller, updater)
    }

    /// Sparkle asks the first time, and keeps the answer.
    var isAutomatic: Bool {
        get { updater.value(forKey: "automaticallyChecksForUpdates") as? Bool ?? false }
        set { updater.setValue(newValue, forKey: "automaticallyChecksForUpdates") }
    }
}
