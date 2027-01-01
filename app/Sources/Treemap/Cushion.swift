// SPDX-License-Identifier: GPL-3.0-or-later
// Distributed WITHOUT ANY WARRANTY; see LICENSE for details.
// Copyright © WinDirStat Team
// Copyright © 2026 Amar Micro Inc. (translation to Swift and changes, December 2026)
// From windirstat/Controls/TreeMap.cpp and TreeMap.h at revision
// e7ab3ba7a3e8285abf054610e02113606b4bf5f0. Translated to Swift and changed.

import ScanCore

/// WinDirStat's "Classic" options.
enum Shading {
    static let paletteBrightness = 0.6, brightness = 0.88, height = 0.38, scale = 0.91, ambient: Float = 0.13
    /// Unit vector toward the light, from (-1, -1, 10): the upper left, high above the map.
    static let light = (xy: -1 / 102.0.squareRoot(), z: 10 / 102.0.squareRoot())
}

/// Coefficients of a sum of parabolic ridges, one across and one down for each level.
struct Surface {
    var xx = 0.0, yy = 0.0, x = 0.0, y = 0.0

    mutating func addRidge(_ rect: Rect, height: Double) {
        let across = 4 * height / Double(rect.width), down = 4 * height / Double(rect.height)
        xx -= across; x += across * Double(rect.right + rect.left)
        yy -= down; y += down * Double(rect.bottom + rect.top)
    }
}

struct Tile {
    var node: NodeID, color: UInt32, rect: Rect, surface: Surface

    func draw(into pixels: UnsafeMutablePointer<UInt32>, stride: Int) {
        let factor = Float(Shading.brightness / Shading.paletteBrightness)
        let (red, green, blue) = channels(color) { Float($0) * factor }
        let lightX = Float(Shading.light.xy), step = Float(-2 * surface.xx)
        for y in rect.top..<rect.bottom {
            let ny = -(2 * surface.yy * (Double(y) + 0.5) + surface.y)
            let lightYZ = Float(ny * Shading.light.xy + Shading.light.z), square = Float(ny * ny + 1)
            var nx = Float(-(2 * surface.xx * (Double(rect.left) + 0.5) + surface.x))
            let row = pixels + y * stride
            for x in rect.left..<rect.right {
                let cosine = min((nx * lightX + lightYZ) / (nx * nx + square).squareRoot(), 1)
                let level = max((1 - Shading.ambient) * cosine, 0) + Shading.ambient
                row[x] = pack(Int(red * level), Int(green * level), Int(blue * level))
                nx += step
            }
        }
    }
}

func channels<T>(_ color: UInt32, _ convert: (UInt32) -> T) -> (T, T, T) {
    (convert(color >> 16 & 0xFF), convert(color >> 8 & 0xFF), convert(color & 0xFF))
}

/// One opaque pixel. What a channel has above 255 moves to the other two, which keeps the brightness.
@inline(__always)
func pack(_ red: Int, _ green: Int, _ blue: Int) -> UInt32 {
    var (r, g, b) = (red, green, blue)
    if r > 255 { spread(&r, &g, &b) } else if g > 255 { spread(&g, &r, &b) } else if b > 255 { spread(&b, &r, &g) }
    return 0xFF00_0000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
}

private func spread(_ first: inout Int, _ second: inout Int, _ third: inout Int) {
    let half = (first - 255) / 2
    let (a, b) = (second + half, third + half)
    // Colors brighter than the palette can fill all three, so stop at white.
    (first, second, third) = (255, min(a + max(b - 255, 0), 255), min(b + max(a - 255, 0), 255))
}
