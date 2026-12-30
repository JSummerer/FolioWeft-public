import AppKit
import SwiftUI

enum WorkspaceTheme {
    static let canvasNS = ink(dark: 0x1D1D2B, light: 0xFCFBFF)
    static let textNS = ink(dark: 0xF1F0FC, light: 0x211F35)
    static let mutedNS = ink(dark: 0xB0ADC8, light: 0x605C76)
    static let accentNS = ink(dark: 0xB5A6FF, light: 0x5838C5)

    static let canvas = Color(nsColor: canvasNS)
    static let text = Color(nsColor: textNS)
    static let muted = Color(nsColor: mutedNS)
    static let accent = Color(nsColor: accentNS)
    static let rail = Color(nsColor: ink(dark: 0x12121E, light: 0xE7E4F9))
    static let panel = Color(nsColor: ink(dark: 0x171724, light: 0xF2F0FA))
    static let searchPanel = Color(nsColor: ink(dark: 0x232335, light: 0xFCFBFF))
    static let selection = accent.opacity(0.15)
    static let raised = Color(nsColor: ink(dark: 0x312F49, light: 0xFFFFFF))
    static let line = Color(nsColor: ink(dark: 0x38364D, light: 0xD6D1E6))
    static let periwinkle = Color(nsColor: ink(dark: 0xB8BDF3, light: 0x525A91))
    static let mint = Color(nsColor: ink(dark: 0x79E6C7, light: 0x186D5A))
    static let gold = Color(nsColor: ink(dark: 0xF5C578, light: 0x845C27))
    static let rose = Color(nsColor: ink(dark: 0xF07B7B, light: 0xB8323A))

    // The small cover and selected tools use the same inks in both appearances.
    static let violet = Color(red: 98/255, green: 73/255, blue: 233/255)
    static let indigo = Color(red: 62/255, green: 42/255, blue: 171/255)
    static let lavender = Color(red: 226/255, green: 223/255, blue: 1)
    static let midnight = Color(red: 20/255, green: 22/255, blue: 32/255)
    static let metadata = Font.system(size: 11, weight: .medium, design: .monospaced)

    static func ink(dark: UInt32, light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
}

enum WorkspaceAppearance: String, CaseIterable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}
