import SwiftUI

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: alpha)
    }
}

/// The Focal palette: the app family's midnight ground with Focal's own teal -> blue accent.
enum Theme {
    static let bg = Color(hex: 0x0d0f15)
    static let surface = Color(hex: 0x161a26)
    static let accentA = Color(hex: 0x22d3c5)
    static let accentB = Color(hex: 0x3d8bff)
    static let ok = Color(hex: 0x3be0a0)
    static let warn = Color(hex: 0xffd166)
    static let bad = Color(hex: 0xff6b6b)
    static let text = Color(hex: 0xe9ecf5)
    static let dim = Color(hex: 0x98a2b8)
    static let faint = Color(hex: 0x657089)
    static let onAccent = Color(hex: 0x06121a)

    static var accent: LinearGradient {
        LinearGradient(colors: [accentA, accentB], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
