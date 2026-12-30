import Foundation

public struct RGBAColor: Codable, Equatable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = min(max(r, 0.0), 1.0)
        self.g = min(max(g, 0.0), 1.0)
        self.b = min(max(b, 0.0), 1.0)
        self.a = min(max(a, 0.0), 1.0)
    }

    public init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        } else if cleaned.hasPrefix("0x") {
            cleaned.removeFirst(2)
            // Hyprland 0xAARRGGBB format when 8 hex chars
            if cleaned.count == 8, let val = UInt64(cleaned, radix: 16) {
                let a = Double((val >> 24) & 0xFF) / 255.0
                let r = Double((val >> 16) & 0xFF) / 255.0
                let g = Double((val >> 8) & 0xFF) / 255.0
                let b = Double(val & 0xFF) / 255.0
                self.init(r: r, g: g, b: b, a: a)
                return
            }
        }

        if cleaned.count == 6, let val = UInt64(cleaned, radix: 16) {
            self.init(
                r: Double((val >> 16) & 0xFF) / 255.0,
                g: Double((val >> 8) & 0xFF) / 255.0,
                b: Double(val & 0xFF) / 255.0,
                a: 1.0
            )
            return
        } else if cleaned.count == 8, let val = UInt64(cleaned, radix: 16) {
            // RRGGBBAA
            self.init(
                r: Double((val >> 24) & 0xFF) / 255.0,
                g: Double((val >> 16) & 0xFF) / 255.0,
                b: Double((val >> 8) & 0xFF) / 255.0,
                a: Double(val & 0xFF) / 255.0
            )
            return
        }
        return nil
    }

    public var hexRGB: String {
        let ri = Int(round(r * 255))
        let gi = Int(round(g * 255))
        let bi = Int(round(b * 255))
        return String(format: "#%02x%02x%02x", ri, gi, bi)
    }

    public var hyprRGBA: String {
        let ri = Int(round(r * 255))
        let gi = Int(round(g * 255))
        let bi = Int(round(b * 255))
        let ai = Int(round(a * 255))
        return String(format: "rgba(%02x%02x%02x%02x)", ri, gi, bi, ai)
    }
}

public struct GradientBorderSpec: Codable, Equatable, Sendable {
    public var primary: RGBAColor
    public var secondary: RGBAColor
    public var angleDegrees: Double

    public init(primary: RGBAColor, secondary: RGBAColor, angleDegrees: Double = 45.0) {
        self.primary = primary
        self.secondary = secondary
        self.angleDegrees = angleDegrees
    }
}

public struct OmarchyTheme: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var displayName: String
    public var background: RGBAColor
    public var surface: RGBAColor
    public var surfaceElevated: RGBAColor
    public var foreground: RGBAColor
    public var muted: RGBAColor
    public var accent: RGBAColor
    public var accentSecondary: RGBAColor
    public var urgent: RGBAColor
    public var activeBorder: GradientBorderSpec
    public var inactiveBorder: RGBAColor
    public var ansiPalette: [String] // 16 hex colors for Ghostty & Kitty
    public var helixThemeName: String
    public var cursorThemeName: String

    public static let allThemes: [OmarchyTheme] = [
        tokyoNight,
        catppuccinMocha,
        gruvbox,
        nord,
        rosePine,
        everforest,
        matteBlack
    ]

    public static func named(_ query: String) -> OmarchyTheme? {
        let normalized = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        return allThemes.first {
            $0.id == normalized ||
            $0.displayName.lowercased().replacingOccurrences(of: " ", with: "-") == normalized ||
            $0.id.hasPrefix(normalized)
        }
    }

    public static let tokyoNight = OmarchyTheme(
        id: "tokyo-night",
        displayName: "Tokyo Night",
        background: RGBAColor(hex: "#1a1b26")!,
        surface: RGBAColor(hex: "#24283b")!,
        surfaceElevated: RGBAColor(hex: "#2f3549")!,
        foreground: RGBAColor(hex: "#c0caf5")!,
        muted: RGBAColor(hex: "#565f89")!,
        accent: RGBAColor(hex: "#7aa2f7")!,
        accentSecondary: RGBAColor(hex: "#bb9af7")!,
        urgent: RGBAColor(hex: "#f7768e")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#33ccffee")!,
            secondary: RGBAColor(hex: "#bb9af7ee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#41486866")!,
        ansiPalette: [
            "#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
            "#414868", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#c0caf5"
        ],
        helixThemeName: "tokyonight",
        cursorThemeName: "Tokyo Night"
    )

    public static let catppuccinMocha = OmarchyTheme(
        id: "catppuccin-mocha",
        displayName: "Catppuccin Mocha",
        background: RGBAColor(hex: "#1e1e2e")!,
        surface: RGBAColor(hex: "#313244")!,
        surfaceElevated: RGBAColor(hex: "#45475a")!,
        foreground: RGBAColor(hex: "#cdd6f4")!,
        muted: RGBAColor(hex: "#6c7086")!,
        accent: RGBAColor(hex: "#cba6f7")!,
        accentSecondary: RGBAColor(hex: "#89dceb")!,
        urgent: RGBAColor(hex: "#f38ba8")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#cba6f7ee")!,
            secondary: RGBAColor(hex: "#89b4faee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#45475a66")!,
        ansiPalette: [
            "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
            "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8"
        ],
        helixThemeName: "catppuccin_mocha",
        cursorThemeName: "Catppuccin Mocha"
    )

    public static let gruvbox = OmarchyTheme(
        id: "gruvbox",
        displayName: "Gruvbox",
        background: RGBAColor(hex: "#282828")!,
        surface: RGBAColor(hex: "#3c3836")!,
        surfaceElevated: RGBAColor(hex: "#504945")!,
        foreground: RGBAColor(hex: "#ebdbb2")!,
        muted: RGBAColor(hex: "#928374")!,
        accent: RGBAColor(hex: "#fabd2f")!,
        accentSecondary: RGBAColor(hex: "#b8bb26")!,
        urgent: RGBAColor(hex: "#fb4934")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#fabd2fee")!,
            secondary: RGBAColor(hex: "#fe8019ee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#50494566")!,
        ansiPalette: [
            "#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
            "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2"
        ],
        helixThemeName: "gruvbox",
        cursorThemeName: "Gruvbox Dark Medium"
    )

    public static let nord = OmarchyTheme(
        id: "nord",
        displayName: "Nord",
        background: RGBAColor(hex: "#2e3440")!,
        surface: RGBAColor(hex: "#3b4252")!,
        surfaceElevated: RGBAColor(hex: "#434c5e")!,
        foreground: RGBAColor(hex: "#eceff4")!,
        muted: RGBAColor(hex: "#7b88a1")!,
        accent: RGBAColor(hex: "#88c0d0")!,
        accentSecondary: RGBAColor(hex: "#81a1c1")!,
        urgent: RGBAColor(hex: "#bf616a")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#88c0d0ee")!,
            secondary: RGBAColor(hex: "#81a1c1ee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#4c566a66")!,
        ansiPalette: [
            "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
            "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4"
        ],
        helixThemeName: "nord",
        cursorThemeName: "Nord"
    )

    public static let rosePine = OmarchyTheme(
        id: "rose-pine",
        displayName: "Rose Pine",
        background: RGBAColor(hex: "#191724")!,
        surface: RGBAColor(hex: "#1f1d2e")!,
        surfaceElevated: RGBAColor(hex: "#26233a")!,
        foreground: RGBAColor(hex: "#e0def4")!,
        muted: RGBAColor(hex: "#6e6a86")!,
        accent: RGBAColor(hex: "#ebbcba")!,
        accentSecondary: RGBAColor(hex: "#c4a7e7")!,
        urgent: RGBAColor(hex: "#eb6f92")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#ebbcbaee")!,
            secondary: RGBAColor(hex: "#c4a7e7ee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#403d5266")!,
        ansiPalette: [
            "#26233a", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4",
            "#6e6a86", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4"
        ],
        helixThemeName: "rose_pine",
        cursorThemeName: "Rosé Pine"
    )

    public static let everforest = OmarchyTheme(
        id: "everforest",
        displayName: "Everforest",
        background: RGBAColor(hex: "#2d353b")!,
        surface: RGBAColor(hex: "#343f44")!,
        surfaceElevated: RGBAColor(hex: "#3d484d")!,
        foreground: RGBAColor(hex: "#d3c6aa")!,
        muted: RGBAColor(hex: "#859289")!,
        accent: RGBAColor(hex: "#a7c080")!,
        accentSecondary: RGBAColor(hex: "#7fbbb3")!,
        urgent: RGBAColor(hex: "#e67e80")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#a7c080ee")!,
            secondary: RGBAColor(hex: "#7fbbb3ee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#47525866")!,
        ansiPalette: [
            "#343f44", "#e67e80", "#a7c080", "#dbbc7f", "#7fbbb3", "#d699b6", "#83c092", "#d3c6aa",
            "#475258", "#e67e80", "#a7c080", "#dbbc7f", "#7fbbb3", "#d699b6", "#83c092", "#d3c6aa"
        ],
        helixThemeName: "everforest_dark",
        cursorThemeName: "Everforest Dark"
    )

    public static let matteBlack = OmarchyTheme(
        id: "matte-black",
        displayName: "Matte Black",
        background: RGBAColor(hex: "#0d0d0d")!,
        surface: RGBAColor(hex: "#161616")!,
        surfaceElevated: RGBAColor(hex: "#222222")!,
        foreground: RGBAColor(hex: "#e8e8e8")!,
        muted: RGBAColor(hex: "#6b6b6b")!,
        accent: RGBAColor(hex: "#ffffff")!,
        accentSecondary: RGBAColor(hex: "#9e9e9e")!,
        urgent: RGBAColor(hex: "#ff5f56")!,
        activeBorder: GradientBorderSpec(
            primary: RGBAColor(hex: "#ffffffee")!,
            secondary: RGBAColor(hex: "#7a7a7aee")!,
            angleDegrees: 45
        ),
        inactiveBorder: RGBAColor(hex: "#2b2b2b88")!,
        ansiPalette: [
            "#121212", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#cccccc",
            "#4a4a4a", "#ff7b85", "#b5e890", "#ffd68a", "#7ec4ff", "#dfa0f2", "#73d7e3", "#ffffff"
        ],
        helixThemeName: "base16_default_dark",
        cursorThemeName: "Default High Contrast"
    )
}
