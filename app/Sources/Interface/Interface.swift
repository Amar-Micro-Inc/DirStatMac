// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Observation
import SwiftUI

public enum Theme: String, CaseIterable, Sendable { case system, light, dark }

/// User settings, saved in UserDefaults. The window observes these and redraws.
@MainActor @Observable public final class Preferences {
    public static let shared = Preferences()
    private let defaults: UserDefaults
    static let fonts = 9.0...28.0
    static let icons = 12.0...40.0
    static let workerRange = 1...32
    static let defaultWorkers = 4

    private var font: Double
    private var icon: Double
    private var count: Int
    private var seeds: [UInt32]?
    public var fontSize: Double {
        get { font }
        set {
            font = Self.size(newValue, Self.fonts, fallback: 12)
            defaults.set(font, forKey: "fontSize")
        }
    }
    public var iconSize: Double {
        get { icon }
        set {
            icon = Self.size(newValue, Self.icons, fallback: 16)
            defaults.set(icon, forKey: "iconSize")
        }
    }
    public var theme: Theme {
        didSet { defaults.set(theme.rawValue, forKey: "theme") }
    }
    /// Nil until the user chooses: owners then show only on a Mac that several people use.
    public var showsOwners: Bool? {
        didSet { defaults.set(showsOwners, forKey: "showsOwners") }
    }
    public var usesLogicalSize: Bool {
        didSet { defaults.set(usesLogicalSize, forKey: "usesLogicalSize") }
    }
    public var workers: Int {
        get { count }
        set {
            count = Self.workerRange.clamp(newValue)
            defaults.set(count, forKey: "workers")
        }
    }
    /// One 0xRRGGBB seed per rank. Nil uses the standard palette.
    public var palette: [UInt32]? {
        get { seeds }
        set {
            seeds = Self.valid(newValue)
            defaults.set(seeds, forKey: "palette")
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func number(_ key: String) -> NSNumber? {
            guard let n = defaults.object(forKey: key) as? NSNumber,
                  CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n
        }
        font = Self.size(number("fontSize")?.doubleValue, Self.fonts, fallback: 12)
        icon = Self.size(number("iconSize")?.doubleValue, Self.icons, fallback: 16)
        count = Self.workerRange.clamp(number("workers") as? Int ?? Self.defaultWorkers)
        theme = Theme(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system
        func flag(_ key: String) -> Bool? {
            guard let n = defaults.object(forKey: key) as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue
        }
        showsOwners = flag("showsOwners")
        usesLogicalSize = flag("usesLogicalSize") ?? false
        let colors = defaults.array(forKey: "palette") as? [NSNumber]
        seeds = colors?.contains { CFGetTypeID($0) == CFBooleanGetTypeID() } == true
            ? nil : Self.valid(colors as? [UInt32])
    }

    private static func size(_ value: Double?, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        guard let value, value.isFinite else { return fallback }
        return range.clamp(value)
    }

    private static func valid(_ colors: [UInt32]?) -> [UInt32]? {
        guard let colors, !colors.isEmpty, colors.allSatisfy({ $0 <= 0xFFFFFF }) else { return nil }
        return colors
    }
}

private extension ClosedRange {
    func clamp(_ value: Bound) -> Bound { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}

extension Preferences {
    func color(at index: Int, standardPalette: [UInt32]) -> Binding<Color> {
        Binding {
            let colors = self.palette ?? standardPalette
            guard colors.indices.contains(index) else { return .clear }
            return Color(nsColor: NSColor(rgb: colors[index]))
        } set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            func byte(_ c: CGFloat) -> UInt32 { UInt32(((0...1).clamp(c) * 255).rounded()) }
            var colors = self.palette ?? standardPalette
            guard colors.indices.contains(index) else { return }
            colors[index] = byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
            self.palette = colors
        }
    }
}

extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

public struct SettingsView: View {
    @Bindable private var preferences: Preferences
    private let standardPalette: [UInt32], showsOwnersByDefault: Bool, checksForUpdates: Binding<Bool>?

    public init(preferences: Preferences, standardPalette: [UInt32], showsOwnersByDefault: Bool = false, checksForUpdates: Binding<Bool>? = nil) {
        self.preferences = preferences
        (self.standardPalette, self.showsOwnersByDefault, self.checksForUpdates) = (standardPalette, showsOwnersByDefault, checksForUpdates)
    }

    public var body: some View {
        Form {
            Section("Lists") {
                Stepper("Font size: \(preferences.fontSize.formatted()) pt",
                        value: $preferences.fontSize, in: Preferences.fonts)
                Stepper("Icon size: \(preferences.iconSize.formatted()) pt",
                        value: $preferences.iconSize, in: Preferences.icons)
                Picker("Theme", selection: $preferences.theme) {
                    Text("System").tag(Theme.system)
                    Text("Light").tag(Theme.light)
                    Text("Dark").tag(Theme.dark)
                }
                Toggle("Show who owns files", isOn: Binding { preferences.showsOwners ?? showsOwnersByDefault } set: { preferences.showsOwners = $0 })
                Picker("Size metric", selection: $preferences.usesLogicalSize) {
                    Text("Size on disk").tag(false)
                    Text("Logical size").tag(true)
                }
            }
            Section("Scanning") {
                Stepper("Scan workers: \(preferences.workers)", value: $preferences.workers,
                        in: Preferences.workerRange)
                Button("Reset workers to \(Preferences.defaultWorkers)") {
                    preferences.workers = Preferences.defaultWorkers
                }
            }
            if let checksForUpdates {
                Section("Updates") { Toggle("Check for updates automatically", isOn: checksForUpdates) }
            }
            Section("Map colors by file type size") {
                let colors = preferences.palette ?? standardPalette
                ForEach(colors.indices, id: \.self) { index in
                    let rank = index == colors.count - 1 ? "Rank \(index + 1) and later" : "Rank \(index + 1)"
                    ColorPicker(rank, selection: preferences.color(at: index, standardPalette: standardPalette), supportsOpacity: false)
                        .accessibilityValue(String(format: "RGB %06X", colors[index]))
                }
                Button("Reset map colors") { preferences.palette = nil }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 320, idealHeight: 540)
    }
}
