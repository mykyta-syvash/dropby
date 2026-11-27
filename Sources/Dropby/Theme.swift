import AppKit
import SwiftUI

/// Follows the Mac's Light or Dark appearance. Text uses the system label colours,
/// surfaces are washes of the same ink, and colour only means something.
enum Theme {
    static let ink = Color(nsColor: .labelColor)
    static let ink2 = Color(nsColor: .secondaryLabelColor)
    static let ink3 = Color(nsColor: .tertiaryLabelColor)
    static let wash = Color.primary.opacity(0.06)
    static let card = Color.primary.opacity(0.085)
    static let block = Color.primary.opacity(0.16)
    static let line = Color.primary.opacity(0.1)
    /// Type and marks sitting on an ink fill, like the Done pill.
    static let onInk = Color(nsColor: .adaptive(light: .white, dark: .black))
    /// The panel's own tone, used to punch a ring around small marks.
    static let cutout = Color(nsColor: .adaptive(light: NSColor(white: 0.98, alpha: 0.95),
                                                  dark: NSColor(white: 0.06, alpha: 0.85)))

    /// Slack's own presence green and badge red, so the signals read the same as in Slack.
    static let presence = Color(nsColor: NSColor(hex: 0x2BAC76))
    static let alert = Color(nsColor: NSColor(hex: 0xE01E5A))
    static let presenceNS = NSColor(hex: 0x2BAC76)

    /// Increase Contrast: quiet text steps up a level, field washes and lines get firmer.
    static func ink3(_ contrast: ColorSchemeContrast) -> Color { contrast == .increased ? ink2 : ink3 }
    static func wash(_ contrast: ColorSchemeContrast) -> Color { contrast == .increased ? Color.primary.opacity(0.12) : wash }
    static func line(_ contrast: ColorSchemeContrast) -> Color { contrast == .increased ? Color.primary.opacity(0.35) : line }

    static let panelRadius: CGFloat = 30

    /// Slack draws avatars as rounded squares, about 8 pt of corner on a 36 pt face.
    static func avatarRadius(_ size: CGFloat) -> CGFloat { size * 0.222 }
}

extension NSColor {
    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

// MARK: - Dither

/// 8×8 ordered dithering. A tone between 0 and 1 becomes a pattern of lit cells.
enum Bayer {
    private static let matrix: [Int] = [
        0, 32, 8, 40, 2, 34, 10, 42,
        48, 16, 56, 24, 50, 18, 58, 26,
        12, 44, 4, 36, 14, 46, 6, 38,
        60, 28, 52, 20, 62, 30, 54, 22,
        3, 35, 11, 43, 1, 33, 9, 41,
        51, 19, 59, 27, 49, 17, 57, 25,
        15, 47, 7, 39, 13, 45, 5, 37,
        63, 31, 55, 23, 61, 29, 53, 21,
    ]

    static func lit(_ x: Int, _ y: Int, _ tone: Double) -> Bool {
        (Double(matrix[(y & 7) * 8 + (x & 7)]) + 0.5) / 64 < tone
    }
}

// MARK: - Glass

/// Clear Liquid Glass: barely frosted, the desktop shows through refracted, with the glass's
/// own edge light. A whisper of smoke (dark) or milk (light) keeps text readable. Screens with
/// lists and fields use frosted glass instead.
struct PanelBackground<S: InsettableShape>: View {
    let shape: S
    var dense = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if dense {
            // Lists and fields: the system's frosted glass, so text reads over any window.
            Color.clear.glassEffect(.regular.tint(scheme == .dark ? Color.black.opacity(0.3) : Color.white.opacity(0.35)),
                                    in: shape)
        } else {
            Color.clear.glassEffect(.clear.tint(scheme == .dark ? Color.black.opacity(0.14) : Color.white.opacity(0.24)),
                                    in: shape)
        }
    }
}
