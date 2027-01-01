// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import Interface

@MainActor
struct InterfaceTests {
    private func withDefaults(_ test: (UserDefaults) -> Void) {
        let name = "local.dirstatmac.InterfaceTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        test(defaults)
    }

    @Test func defaultsAndPersistence() {
        withDefaults { defaults in
            let p = Preferences(defaults: defaults)
            #expect(p.fontSize == 12 && p.iconSize == 16)
            #expect(p.theme == .system && !p.usesLogicalSize)
            #expect(p.workers == 4 && p.palette == nil)
            p.fontSize = 17.5
            p.iconSize = 32
            p.workers = 11
            p.theme = .dark
            p.usesLogicalSize = true
            #expect(p.showsOwners == nil)
            p.showsOwners = false
            p.palette = [0, 0x123456, 0xFFFFFF]
            let saved = Preferences(defaults: defaults)
            #expect(saved.fontSize == 17.5 && saved.iconSize == 32)
            #expect(saved.workers == 11 && saved.theme == .dark)
            #expect(saved.usesLogicalSize && saved.showsOwners == false && saved.palette == p.palette)
            saved.palette = nil
            #expect(defaults.object(forKey: "palette") == nil)
        }
    }

    @Test func clampingAndObservation() {
        withDefaults { defaults in
            defaults.set(100, forKey: "fontSize")
            defaults.set(-1, forKey: "iconSize")
            defaults.set(0, forKey: "workers")
            let p = Preferences(defaults: defaults)
            #expect(p.fontSize == 28 && p.iconSize == 12 && p.workers == 1)
            let changed = Mutex(false)
            withObservationTracking { _ = p.fontSize } onChange: {
                changed.withLock { $0 = true }
            }
            p.fontSize = -1
            p.iconSize = 60
            p.workers = .max
            #expect(changed.withLock { $0 })
            #expect(p.fontSize == 9 && p.iconSize == 40 && p.workers == 32)
            let saved = Preferences(defaults: defaults)
            #expect(saved.fontSize == 9 && saved.iconSize == 40 && saved.workers == 32)
        }
    }

    @Test func damagedValues() {
        withDefaults { defaults in
            defaults.set(Double.nan, forKey: "fontSize")
            defaults.set(true, forKey: "iconSize")
            defaults.set("bogus", forKey: "theme")
            defaults.set("yes", forKey: "usesLogicalSize")
            defaults.set(2.5, forKey: "workers")
            for value: Any in [[], [-1], [0x1000000], [true], ["red"], [1.5]] as [Any] {
                defaults.set(value, forKey: "palette")
                let p = Preferences(defaults: defaults)
                #expect(p.palette == nil)
                #expect(p.theme == .system && !p.usesLogicalSize)
                #expect(p.fontSize == 12 && p.iconSize == 16 && p.workers == 4)
            }
        }
    }

    @Test func mapColorEdit() {
        withDefaults { defaults in
            let p = Preferences(defaults: defaults)
            let standard: [UInt32] = [0x123456, 0, 0xABCDEF]
            _ = SettingsView(preferences: p, standardPalette: standard)
            let picker = p.color(at: 1, standardPalette: standard)
            let original = picker.wrappedValue
            picker.wrappedValue = Color(.sRGB, red: 0, green: 0.5, blue: 1)
            #expect(Preferences(defaults: defaults).palette == [0x123456, 0x0080FF, 0xABCDEF])
            p.palette = [1]
            picker.wrappedValue = .red
            #expect(p.palette == [1])
            p.palette = nil
            #expect(picker.wrappedValue == original)
        }
    }

    private func bar(_ parent: Double, _ total: Double, depth: Int = 0, dark: Bool = false) -> [UInt32] {
        let cg = CGContext(data: nil, width: 234, height: 24, bitsPerComponent: 8, bytesPerRow: 936,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        let rect = CGRect(x: 0, y: 0, width: 106 + CGFloat(min(8, depth)) * 16, height: 24)
        SizeBar.draw(in: rect, parentShare: parent, totalShare: total, depth: depth, dark: dark)
        let bytes = cg.data!.assumingMemoryBound(to: UInt32.self)
        return (0..<(234 * 24)).map { UInt32(bigEndian: bytes[$0]) }
    }

    @Test func proportionsAndDepth() {
        let pixels = bar(0.5, 0.1)
        let mid = 12 * 234
        #expect(pixels[mid + 7] == 0x3A3A7EFF)
        #expect(pixels[mid + 13] == pixels[mid + 45])
        #expect(pixels[mid + 45] == pixels[17 * 234 + 7])
        #expect(pixels[mid + 52] != pixels[mid + 53])
        #expect(pixels[mid + 54] == 0xD4D4D4FF)
        let nested = bar(0.5, 0.1, depth: 8)
        #expect(nested[mid + 7] == 0)
        #expect(nested[mid + 135] == pixels[mid + 7])
        #expect(bar(0.5, 0.1, depth: 1)[mid + 23] == 0x7E3A3AFF)
        #expect(bar(0, 0, dark: true)[mid + 54] == 0x3E3E3EFF)
    }

    @Test func invalidSharesAndExcessiveIndent() {
        #expect(bar(-1, 1) == bar(0, 0))
        #expect(bar(.nan, 1) == bar(0, 0))
        #expect(bar(2, 3) == bar(1, 1))
        #expect(bar(0.1, 0.9) == bar(0.1, 0.1))
        #expect(bar(1, 1, depth: .max).allSatisfy { $0 == 0 })
    }
}
