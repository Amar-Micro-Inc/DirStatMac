#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")"
scratch=.build/interface
flags=(--disable-sandbox --scratch-path "$scratch" -c release)
swift build "${flags[@]}" --product DirStatMac
bin=$(swift build "${flags[@]}" --show-bin-path)
app=${DIST:-../Development}/DirStatMac.app
contents=$app/Contents
mkdir -p "$contents/MacOS" "$contents/Resources"
install -m 755 "$bin/DirStatMac" "$contents/MacOS/DirStatMac"
install -m 644 Info.plist "$contents/Info.plist"
# The build number is the local date and time: year, month and day, time. About shows it.
plutil -replace CFBundleVersion -string "$(date +%Y.%-m%d.%-H%M)" "$contents/Info.plist"
install -m 644 Resources/AmarLogo.svg ../NOTICE.md ../LICENSE "$contents/Resources/"
mv "$contents/Resources/LICENSE" "$contents/Resources/LICENSE.md"

# Original artwork: a folder tiled in sea glass and amber.
icons=$scratch/DirStatMac.iconset
mkdir -p "$icons"
swift - "$icons" <<'SWIFT'
import AppKit
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let unit = CGFloat(pixels) / 64
        NSGraphicsContext.current!.cgContext.scaleBy(x: unit, y: unit)
        func tile(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat, _ rgb: Int) {
            NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h),
                         xRadius: radius, yRadius: radius).fill()
        }
        tile(5, 5, 54, 54, 12, 0x102447)
        tile(12, 36, 19, 13, 4, 0xA5F3ED)
        tile(12, 15, 40, 29, 4, 0xA5F3ED)
        tile(12, 15, 23, 24, 3, 0x19C5B6)
        tile(38, 26, 14, 13, 3, 0xFFB84D)
        tile(38, 15, 14, 8, 3, 0x479CFF)
        NSGraphicsContext.current = nil
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
    }
}
SWIFT
iconutil -c icns "$icons" -o "$contents/Resources/DirStatMac.icns"
# A Mac that signs keeps the fingerprint of its Developer ID certificate in the file below, outside the project,
# or passes it as APP_SIGN_IDENTITY. macOS then knows every build as the same app, and privacy permissions carry over.
# Without one the build is signed ad hoc: it runs on this Mac only, and each build must be given its permissions again.
config="$HOME/Library/Application Support/DirStatMac/Signing"
identity=${APP_SIGN_IDENTITY:-$([[ -r $config ]] && head -n 1 "$config" || echo -)}
sign=(--force --sign "$identity")
[[ $identity = - ]] || sign+=(--options runtime --timestamp)
# UPDATES=1 adds Sparkle. Without it the app has no update command and never uses the network.
# The key only checks updates. The one that signs them stays in the owner's keychain.
rm -rf "$contents/Frameworks" "$contents/Resources/Sparkle-LICENSE.md"
if [[ ${UPDATES:-0} = 1 ]]; then
    sdk=$(./sparkle.sh)
    set_info() { plutil -replace "$1" "$2" "$3" "$contents/Info.plist"; }
    set_info SUFeedURL -string "${UPDATE_FEED:-https://apps.amar.com/dirstatmac/releases/appcast.xml}"
    set_info SUPublicEDKey -string "${UPDATE_PUBLIC_KEY:-wCF5xvwcajIP9MEW3PtwSxP2doI48u/Gd8lGc4A8Tr8=}"
    set_info SUAllowsAutomaticUpdates -bool NO
    set_info SUVerifyUpdateBeforeExtraction -bool YES
    set_info SURequireSignedFeed -bool YES
    # Never gives in, however long the list of updates stays unsigned.
    set_info SUSignedFeedFailureExpirationInterval -integer 0
    set_info SURequireFeedBundleIdentifier -bool YES
    ditto "$sdk/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"
    install -m 644 "$sdk/LICENSE" "$contents/Resources/Sparkle-LICENSE.md"
    # From the inside out, each with the app's own signature.
    for part in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app .; do
        codesign "${sign[@]}" "$contents/Frameworks/Sparkle.framework/Versions/B/$part"
    done
fi
codesign "${sign[@]}" "$app"
# Finder shows the date of the bundle itself, which an update inside leaves alone.
touch "$app"
codesign --verify --deep --strict "$app"
