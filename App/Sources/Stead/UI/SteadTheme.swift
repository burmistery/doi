import SwiftUI
import UIKit

// Цвета, градиенты и размеры из макета `docs/design/stead-ui.html`:
// тёмная тема — как в макете, светлая — инверсия системных цветов iOS.

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255,
            opacity: alpha
        )
    }

    /// Цвет, который сам переключается между тёмной и светлой темой.
    static func dynamic(dark: Color, light: Color) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
    }
}

enum SteadColors {
    static let bg = Color.dynamic(dark: Color(hex: 0x0b0b0f), light: Color(hex: 0xe4e9f6))
    static let bg2 = Color.dynamic(dark: Color(hex: 0x1c1c1e), light: Color.white.opacity(0.74))
    static let bg3 = Color.dynamic(dark: Color(hex: 0x2c2c2e), light: Color(hex: 0xe9e9ef))
    static let bg4 = Color.dynamic(dark: Color(hex: 0x3a3a3c), light: Color(hex: 0xd1d1d6))
    static let label = Color.dynamic(dark: .white, light: Color(hex: 0x000000))
    static let label2 = Color.dynamic(dark: Color(hex: 0xebebf5, alpha: 0.62), light: Color(hex: 0x3c3c43, alpha: 0.65))
    static let label3 = Color.dynamic(dark: Color(hex: 0xebebf5, alpha: 0.34), light: Color(hex: 0x3c3c43, alpha: 0.4))
    static let sep = Color.dynamic(dark: Color(hex: 0x545458, alpha: 0.55), light: Color(hex: 0xc6c6c8, alpha: 0.6))

    static let blue = Color(hex: 0x0a84ff)
    static let green = Color(hex: 0x30d158)
    static let orange = Color(hex: 0xff9f0a)
    static let red = Color(hex: 0xff453a)
    static let purple = Color(hex: 0xbf5af2)
    static let teal = Color(hex: 0x40c8e0)
    static let indigo = Color(hex: 0x5e5ce6)
    static let pink = Color(hex: 0xff375f)
    static let yellow = Color(hex: 0xffd60a)

    static let secl = Color.dynamic(dark: Color(hex: 0x96969e), light: Color(hex: 0x6c6c70))
    static let seclSecond = Color.dynamic(dark: Color(hex: 0xb9b9c1), light: Color(hex: 0x6c6c70))

    /// Подложка карточек и списков.
    static let card = Color.dynamic(dark: Color(hex: 0x1c1c1e), light: Color.white.opacity(0.74))
    /// Стеклянная подложка навигационных элементов (капсула вкладок, плашка ядра, «+»).
    static let glass = Color.dynamic(dark: Color.white.opacity(0.06), light: Color.white.opacity(0.62))
    static let searchField = Color.dynamic(dark: Color.white.opacity(0.08), light: Color.white.opacity(0.65))
}

/// Градиентная плитка-иконка приложения (`.g-blue`, `.g-dark` … макета).
enum GlyphTint: String, CaseIterable, Codable {
    case blue, green, indigo, orange, teal, pink, purple, gray, dark, red

    var colors: [Color] {
        switch self {
        case .blue: return [Color(hex: 0x64D2FF), Color(hex: 0x0A84FF)]
        case .green: return [Color(hex: 0x4CD964), Color(hex: 0x248A3D)]
        case .indigo: return [Color(hex: 0x7D7AFF), Color(hex: 0x3634A3)]
        case .orange: return [Color(hex: 0xFFB340), Color(hex: 0xC93400)]
        case .teal: return [Color(hex: 0x70E2E8), Color(hex: 0x0C8A94)]
        case .pink: return [Color(hex: 0xFF7EA5), Color(hex: 0xD30F45)]
        case .purple: return [Color(hex: 0xDA8FFF), Color(hex: 0x8944AB)]
        case .gray: return [Color(hex: 0x98989D), Color(hex: 0x48484A)]
        case .dark: return [Color(hex: 0x48484A), Color(hex: 0x1C1C1E)]
        case .red: return [Color(hex: 0xFF6961), Color(hex: 0xD70015)]
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// RGB для фона и рамки блока (в макете `--bc: 125,122,255`).
    var rgb: (r: Double, g: Double, b: Double) {
        let first = colors[0]
        let ui = UIColor(first).cgColor.components ?? [0.5, 0.5, 0.5, 1]
        let r = ui.count > 0 ? ui[0] : 0.5
        let g = ui.count > 1 ? ui[1] : 0.5
        let b = ui.count > 2 ? ui[2] : 0.5
        return (Double(r), Double(g), Double(b))
    }

    var blockColor: Color {
        let c = rgb
        return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
    }
}

/// Символы макета (`<use href="#i-…">`), переведённые в SF Symbols.
enum Glyph: String {
    case box, grid, sliders, cloud, db, globe, layers, term, folder, drive, user
    case qr, clip, pencil, search, plus, chev, arrowNE, stop, play, dash, warn, check, share, ellipsis, back, x, ai
    case gear, refresh, trash, info, lock, doc

    var systemName: String {
        switch self {
        case .box: return "shippingbox.fill"
        case .grid: return "square.grid.2x2.fill"
        case .sliders: return "slider.horizontal.3"
        case .cloud: return "cloud.fill"
        case .db: return "cylinder.split.1x2.fill"
        case .globe: return "globe"
        case .layers: return "square.stack.3d.up.fill"
        case .term: return "terminal.fill"
        case .folder: return "folder.fill"
        case .drive: return "internaldrive.fill"
        case .user: return "person.fill"
        case .qr: return "qrcode.viewfinder"
        case .clip: return "doc.on.clipboard"
        case .pencil: return "pencil"
        case .search: return "magnifyingglass"
        case .plus: return "plus"
        case .chev: return "chevron.right"
        case .arrowNE: return "arrow.up.right"
        case .stop: return "stop.fill"
        case .play: return "play.fill"
        case .dash: return "minus"
        case .warn: return "exclamationmark.triangle.fill"
        case .check: return "checkmark"
        case .share: return "square.and.arrow.up"
        case .ellipsis: return "ellipsis"
        case .back: return "chevron.left"
        case .x: return "xmark"
        case .ai: return "sparkles"
        case .gear: return "gearshape.fill"
        case .refresh: return "arrow.clockwise"
        case .trash: return "trash"
        case .info: return "info.circle"
        case .lock: return "lock.fill"
        case .doc: return "doc.text"
        }
    }
}

enum AppInfo {
    /// Версия приложения из Info.plist: «0.5 (412)».
    static var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    static let guestOS = "Alpine Linux 3.20"
}

enum SteadMetrics {
    static let screenPadding: CGFloat = 16
    static let cardRadius: CGFloat = 18
    static let blockRadius: CGFloat = 20
    static let tileRadius: CGFloat = 12
}

/// Шрифты макета на системном SF Pro.
enum SteadFont {
    static let largeTitle = Font.system(size: 32, weight: .bold)
    static let appsTitle = Font.system(size: 29, weight: .bold)
    static let headline = Font.system(size: 26, weight: .bold)
    static let title = Font.system(size: 17, weight: .bold)
    static let body = Font.system(size: 15)
    static let sub = Font.system(size: 14.5)
    static let caption = Font.system(size: 13)
    static let small = Font.system(size: 12)
    static let tiny = Font.system(size: 11.5)
    static let section = Font.system(size: 12.5, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced)
    static let monoSmall = Font.system(size: 11.5, design: .monospaced)
}
