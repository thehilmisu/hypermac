import Foundation

public enum LayoutKind: String, Codable, Equatable, Sendable, CaseIterable {
    case dwindle
    case master
}

public enum Direction: String, Codable, Equatable, Sendable, CaseIterable {
    case left = "l"
    case right = "r"
    case up = "u"
    case down = "d"

    public static func parse(_ raw: String) -> Direction? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "l", "left", "west", "h": return .left
        case "r", "right", "east", "l_dir": return .right
        case "u", "up", "north", "k": return .up
        case "d", "down", "south", "j": return .down
        default: return nil
        }
    }
}

public struct ModifierMask: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let leftAlt   = ModifierMask(rawValue: 1 << 0)
    public static let rightAlt  = ModifierMask(rawValue: 1 << 1)
    public static let shift     = ModifierMask(rawValue: 1 << 2)
    public static let control   = ModifierMask(rawValue: 1 << 3)
    public static let command   = ModifierMask(rawValue: 1 << 4)

    public static let anyAlt: ModifierMask = [.leftAlt, .rightAlt]

    public static func parse(_ spec: String) -> ModifierMask {
        var mask: ModifierMask = []
        let tokens = spec
            .uppercased()
            .replacingOccurrences(of: "+", with: " ")
            .replacingOccurrences(of: "-", with: "_")
            .split(whereSeparator: { $0.isWhitespace || $0 == "_" && false })
        for token in tokens {
            switch token {
            case "LEFT_ALT", "LALT", "LEFT_OPT", "LOPT":
                mask.insert(.leftAlt)
            case "RIGHT_ALT", "RALT", "RIGHT_OPT", "ROPT":
                mask.insert(.rightAlt)
            case "ALT", "OPT", "MOD1":
                mask.insert(.leftAlt)
            case "ANY_ALT", "BOTH_ALT":
                mask.insert(.anyAlt)
            case "SHIFT":
                mask.insert(.shift)
            case "CTRL", "CONTROL":
                mask.insert(.control)
            case "SUPER", "CMD", "COMMAND", "MOD4":
                mask.insert(.command)
            case "HYPER":
                mask.formUnion([.leftAlt, .shift, .control, .command])
            default:
                break
            }
        }
        return mask
    }

    public func matches(active: ModifierMask) -> Bool {
        // Check Shift / Control / Command strictly
        let nonAltMask: ModifierMask = [.shift, .control, .command]
        if (self.intersection(nonAltMask)) != (active.intersection(nonAltMask)) {
            return false
        }
        let expectsLeft = self.contains(.leftAlt)
        let expectsRight = self.contains(.rightAlt)
        if expectsLeft && expectsRight {
            // Either left or right alt satisfies ANY_ALT
            return active.contains(.leftAlt) || active.contains(.rightAlt)
        } else if expectsLeft {
            return active.contains(.leftAlt) && !active.contains(.rightAlt)
        } else if expectsRight {
            return active.contains(.rightAlt) && !active.contains(.leftAlt)
        } else {
            return !active.contains(.leftAlt) && !active.contains(.rightAlt)
        }
    }
}

public enum DispatchAction: Codable, Equatable, Sendable {
    case exec(String)
    case terminal
    case finder
    case launcher
    case omarchyMenu
    case killActive
    case toggleFloating
    case monocle(fullBleed: Bool)
    case moveFocus(Direction)
    case swapWindow(Direction)
    case workspace(Int)
    case moveToWorkspace(Int, silent: Bool)
    case toggleScratchpad
    case moveToScratchpad
    case toggleSplit
    case splitRatioDelta(Double)
    case setLayout(LayoutKind)
    case cycleLayout
    case setTheme(String)
    case cycleTheme
    case reloadConfig
    case restoreParked
    case quit

    /// Only continuous adjustment actions (like split resizing or focus stepping) should repeat when held down;
    /// destructive, spawning, or mode-toggling chords must ignore key auto-repeat.
    public var allowsKeyRepeat: Bool {
        switch self {
        case .splitRatioDelta, .moveFocus:
            return true
        default:
            return false
        }
    }

    public static func parse(dispatcher: String, argument: String) -> DispatchAction? {
        let d = dispatcher.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let arg = argument.trimmingCharacters(in: .whitespacesAndNewlines)

        switch d {
        case "exec":
            let lowerArg = arg.lowercased()
            if lowerArg == "$terminal" || lowerArg == "auto-terminal" || arg.isEmpty {
                return .terminal
            }
            if lowerArg == "$filemanager" || lowerArg == "finder" {
                return .finder
            }
            return .exec(arg)
        case "terminal":
            return .terminal
        case "finder", "filemanager", "files":
            return .finder
        case "launcher":
            return .launcher
        case "omarchymenu", "menu":
            return .omarchyMenu
        case "killactive", "closewindow":
            return .killActive
        case "togglefloating", "float":
            return .toggleFloating
        case "fullscreen", "monocle":
            // Hyprland: fullscreen, 1 = maximize (keep bar), fullscreen, 0 = full-bleed
            let fullBleed = (arg == "0" || arg.lowercased() == "full")
            return .monocle(fullBleed: fullBleed)
        case "movefocus":
            guard let dir = Direction.parse(arg) else { return nil }
            return .moveFocus(dir)
        case "swapwindow", "movewindow":
            guard let dir = Direction.parse(arg) else { return nil }
            return .swapWindow(dir)
        case "workspace":
            if arg.lowercased().hasPrefix("special") {
                return .toggleScratchpad
            }
            guard let id = Int(arg), (1...9).contains(id) else { return nil }
            return .workspace(id)
        case "movetoworkspace":
            if arg.lowercased().hasPrefix("special") {
                return .moveToScratchpad
            }
            guard let id = Int(arg), (1...9).contains(id) else { return nil }
            return .moveToWorkspace(id, silent: false)
        case "movetoworkspacesilent":
            if arg.lowercased().hasPrefix("special") {
                return .moveToScratchpad
            }
            guard let id = Int(arg), (1...9).contains(id) else { return nil }
            return .moveToWorkspace(id, silent: true)
        case "togglespecialworkspace", "scratchpad":
            return .toggleScratchpad
        case "movetoscratchpad":
            return .moveToScratchpad
        case "togglesplit":
            return .toggleSplit
        case "splitratio":
            guard let val = Double(arg) else { return nil }
            return .splitRatioDelta(val)
        case "layout":
            if arg.lowercased() == "cycle" || arg.isEmpty {
                return .cycleLayout
            }
            guard let kind = LayoutKind(rawValue: arg.lowercased()) else { return nil }
            return .setLayout(kind)
        case "theme":
            if arg.isEmpty || arg.lowercased() == "next" || arg.lowercased() == "cycle" {
                return .cycleTheme
            }
            return .setTheme(arg)
        case "reload", "forcerendererreload":
            return .reloadConfig
        case "restoreparked":
            return .restoreParked
        case "exit", "quit":
            return .quit
        default:
            return nil
        }
    }
}

public struct KeyBindDef: Codable, Equatable, Sendable {
    public var modifiers: ModifierMask
    public var key: String // normalized lowercase key name: "return", "space", "w", "h", "1", etc.
    public var action: DispatchAction

    public init(modifiers: ModifierMask, key: String, action: DispatchAction) {
        self.modifiers = modifiers
        self.key = key.lowercased()
        self.action = action
    }
}

public enum MouseDragAction: String, Codable, Equatable, Sendable {
    case moveWindow = "movewindow"
    case resizeWindow = "resizewindow"
}

public struct MouseBindDef: Codable, Equatable, Sendable {
    public var modifiers: ModifierMask
    public var button: Int // 0 = left (mouse:272), 1 = right (mouse:273)
    public var action: MouseDragAction

    public init(modifiers: ModifierMask, button: Int, action: MouseDragAction) {
        self.modifiers = modifiers
        self.button = button
        self.action = action
    }
}

public struct BezierCurveDef: Codable, Equatable, Sendable {
    public var name: String
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double

    public init(name: String, x1: Double, y1: Double, x2: Double, y2: Double) {
        self.name = name
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    public static let defaultEaseOutQuint = BezierCurveDef(
        name: "easeOutQuint",
        x1: 0.23, y1: 1.0, x2: 0.32, y2: 1.0
    )

    public static let snappyHypr = BezierCurveDef(
        name: "myBezier",
        x1: 0.05, y1: 0.9, x2: 0.1, y2: 1.05
    )
}

public struct AnimationRuleDef: Codable, Equatable, Sendable {
    public var name: String
    public var enabled: Bool
    public var speedDeciseconds: Double // Hyprland unit: 1 = 100ms
    public var curveName: String
    public var style: String?

    public var durationSeconds: Double {
        max(0.0, speedDeciseconds * 0.1)
    }

    public init(name: String, enabled: Bool, speedDeciseconds: Double, curveName: String, style: String? = nil) {
        self.name = name
        self.enabled = enabled
        self.speedDeciseconds = speedDeciseconds
        self.curveName = curveName
        self.style = style
    }
}

public enum WindowRuleEffect: Codable, Equatable, Sendable {
    case float
    case tile
    case center
    case sideDock(Direction) // .left or .right
    case workspace(Int)
    case size(width: Double, height: Double)
    case unmanaged
}

public struct WindowRuleDef: Codable, Equatable, Sendable {
    public var effect: WindowRuleEffect
    public var classPattern: String? // Matches bundle ID or executable/app name
    public var titlePattern: String?
    public var subrolePattern: String?

    public init(
        effect: WindowRuleEffect,
        classPattern: String? = nil,
        titlePattern: String? = nil,
        subrolePattern: String? = nil
    ) {
        self.effect = effect
        self.classPattern = classPattern
        self.titlePattern = titlePattern
        self.subrolePattern = subrolePattern
    }
}

public struct GeneralConfig: Codable, Equatable, Sendable {
    public var gapsIn: Double = 6
    public var gapsOut: Double = 10
    public var borderSize: Double = 2.5
    public var layout: LayoutKind = .dwindle
    public var activeBorder: GradientBorderSpec = OmarchyTheme.tokyoNight.activeBorder
    public var inactiveBorder: RGBAColor = OmarchyTheme.tokyoNight.inactiveBorder
    public var showInactiveBorder: Bool = false
    public var hasCustomActiveBorder: Bool = false
    public var hasCustomInactiveBorder: Bool = false
    public var sideDockFractionMax: Double = 0.34

    public init() {}
}

public struct DecorationConfig: Codable, Equatable, Sendable {
    public var rounding: Double
    public var roundingPower: Double = 4.0 // Continuous squircle exponent (2.0 = circle, 4.0 = Apple squircle)
    public var squareCorners: Bool = false
    public var nativeWindowRounding: Double
    public var borderRotationSpeed: Double = 0.0 // Degrees per second (0 = zero-CPU static 45-deg dual-color gradient)
    public var dimInactive: Bool = false
    public var dimStrength: Double = 0.16

    public init() {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        // macOS 26/27 uses ~16.5pt concentric window chrome radius; macOS 15 uses ~11.5pt
        let nativeRadius = major >= 26 ? 16.5 : 11.5
        self.nativeWindowRounding = nativeRadius
        self.rounding = nativeRadius
    }
}

public struct InputConfig: Codable, Equatable, Sendable {
    public var followMouse: Bool = false
    public var cursorWarp: Bool = false

    public init() {}
}

public struct DwindleConfig: Codable, Equatable, Sendable {
    public var preserveSplit: Bool = true
    public var defaultSplitRatio: Double = 0.5
    public var forceSplit: Int = 0 // 0 = follow aspect ratio, 1 = left/top, 2 = right/bottom

    public init() {}
}

public struct MasterConfig: Codable, Equatable, Sendable {
    public var mfact: Double = 0.55
    public var masterOnRight: Bool = false

    public init() {}
}

public struct BarConfig: Codable, Equatable, Sendable {
    public var enabled: Bool = true
    public var height: Double = 30.0
    public var floatingPills: Bool = false
    public var autoHideSystemChrome: Bool = true

    public init() {}
}

public struct ThemeSyncConfig: Codable, Equatable, Sendable {
    public var activeThemeId: String = OmarchyTheme.tokyoNight.id
    public var updateWallpaper: Bool = true
    public var syncGhostty: Bool = true
    public var syncKitty: Bool = true
    public var syncHelix: Bool = true
    public var syncCursor: Bool = true

    public init() {}
}

public struct HyperConfig: Codable, Equatable, Sendable {
    public var general: GeneralConfig = GeneralConfig()
    public var decoration: DecorationConfig = DecorationConfig()
    public var input: InputConfig = InputConfig()
    public var dwindle: DwindleConfig = DwindleConfig()
    public var master: MasterConfig = MasterConfig()
    public var bar: BarConfig = BarConfig()
    public var theme: ThemeSyncConfig = ThemeSyncConfig()
    public var animationsEnabled: Bool = true
    public var preferredTerminal: String = "auto"
    public var beziers: [String: BezierCurveDef] = [
        "easeOutQuint": .defaultEaseOutQuint,
        "myBezier": .snappyHypr
    ]
    public var animations: [String: AnimationRuleDef] = [
        "windows": AnimationRuleDef(name: "windows", enabled: true, speedDeciseconds: 1.8, curveName: "easeOutQuint"),
        "workspaces": AnimationRuleDef(name: "workspaces", enabled: false, speedDeciseconds: 0.0, curveName: "easeOutQuint"),
        "borderangle": AnimationRuleDef(name: "borderangle", enabled: true, speedDeciseconds: 30.0, curveName: "easeOutQuint", style: "loop")
    ]
    public var keyBinds: [KeyBindDef] = []
    public var mouseBinds: [MouseBindDef] = []
    public var windowRules: [WindowRuleDef] = []
    public var execOnce: [String] = []

    public init() {}

    public static func withOmarchyDefaults() -> HyperConfig {
        var cfg = HyperConfig()
        cfg.keyBinds = Self.defaultKeyBinds(mainMod: .leftAlt)
        cfg.mouseBinds = [
            MouseBindDef(modifiers: .leftAlt, button: 0, action: .moveWindow),
            MouseBindDef(modifiers: .leftAlt, button: 1, action: .resizeWindow)
        ]
        cfg.windowRules = Self.defaultDevWindowRules()
        return cfg
    }

    public static func defaultKeyBinds(mainMod: ModifierMask) -> [KeyBindDef] {
        var binds: [KeyBindDef] = [
            KeyBindDef(modifiers: mainMod, key: "return", action: .terminal),
            KeyBindDef(modifiers: mainMod, key: "n", action: .finder),
            KeyBindDef(modifiers: mainMod, key: "space", action: .launcher),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "space", action: .omarchyMenu),
            KeyBindDef(modifiers: mainMod, key: "w", action: .killActive),
            KeyBindDef(modifiers: mainMod, key: "t", action: .toggleFloating),
            KeyBindDef(modifiers: mainMod, key: "f", action: .monocle(fullBleed: false)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "f", action: .monocle(fullBleed: true)),
            KeyBindDef(modifiers: mainMod, key: "e", action: .toggleSplit),
            KeyBindDef(modifiers: mainMod, key: "s", action: .toggleScratchpad),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "s", action: .moveToScratchpad),
            KeyBindDef(modifiers: mainMod, key: "h", action: .moveFocus(.left)),
            KeyBindDef(modifiers: mainMod, key: "j", action: .moveFocus(.down)),
            KeyBindDef(modifiers: mainMod, key: "k", action: .moveFocus(.up)),
            KeyBindDef(modifiers: mainMod, key: "l", action: .moveFocus(.right)),
            KeyBindDef(modifiers: mainMod, key: "left", action: .moveFocus(.left)),
            KeyBindDef(modifiers: mainMod, key: "down", action: .moveFocus(.down)),
            KeyBindDef(modifiers: mainMod, key: "up", action: .moveFocus(.up)),
            KeyBindDef(modifiers: mainMod, key: "right", action: .moveFocus(.right)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "h", action: .swapWindow(.left)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "j", action: .swapWindow(.down)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "k", action: .swapWindow(.up)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "l", action: .swapWindow(.right)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "left", action: .swapWindow(.left)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "down", action: .swapWindow(.down)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "up", action: .swapWindow(.up)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "right", action: .swapWindow(.right)),
            KeyBindDef(modifiers: mainMod, key: "minus", action: .splitRatioDelta(-0.05)),
            KeyBindDef(modifiers: mainMod, key: "equal", action: .splitRatioDelta(0.05)),
            KeyBindDef(modifiers: mainMod.union(.shift), key: "r", action: .reloadConfig)
        ]

        for ws in 1...9 {
            binds.append(KeyBindDef(modifiers: mainMod, key: "\(ws)", action: .workspace(ws)))
            binds.append(KeyBindDef(modifiers: mainMod.union(.shift), key: "\(ws)", action: .moveToWorkspace(ws, silent: false)))
        }
        return binds
    }

    public static func defaultDevWindowRules() -> [WindowRuleDef] {
        return [
            // iOS Simulator & Android Emulator -> aspect-locked side-dock column on the right
            WindowRuleDef(effect: .sideDock(.right), classPattern: "^(com\\.apple\\.iphonesimulator|Simulator)$"),
            WindowRuleDef(effect: .sideDock(.right), classPattern: "^(qemu-system-.*|com\\.google\\.android\\.emulator|Emulator)$"),

            // Xcode auxiliary dialogs, Open Quickly, Organizer, Settings
            WindowRuleDef(effect: .float, classPattern: "^(com\\.apple\\.dt\\.Xcode|Xcode)$", titlePattern: "^(Open Quickly|Devices and Simulators|Organizer|Settings|Preferences|Package.*)$"),
            WindowRuleDef(effect: .float, classPattern: "^(com\\.apple\\.dt\\.Xcode|Xcode)$", subrolePattern: "^(AXDialog|AXSheet|AXSystemDialog|AXFloatingWindow)$"),

            // Godot (/Users/thehilmisu/Downloads/Godot.app): main editor tiles; (DEBUG) game runtime & dialogs auto-float centered
            WindowRuleDef(effect: .float, classPattern: "(?i)(org\\.godotengine\\.godot|Godot)", titlePattern: "\\(DEBUG\\)"),
            WindowRuleDef(effect: .center, classPattern: "(?i)(org\\.godotengine\\.godot|Godot)", titlePattern: "\\(DEBUG\\)"),
            WindowRuleDef(effect: .float, classPattern: "(?i)(org\\.godotengine\\.godot|Godot)", titlePattern: "^(Project Settings|Editor Settings|Create New Node|Attach Node Script|Export|Import.*)$"),
            WindowRuleDef(effect: .float, classPattern: "(?i)(org\\.godotengine\\.godot|Godot)", subrolePattern: "^(AXDialog|AXSheet|AXFloatingWindow)$"),

            // macOS System Settings enforces a ~715pt minimum two-column width; auto-float centered like Omarchy settings tools
            WindowRuleDef(effect: .float, classPattern: "^(com\\.apple\\.systempreferences|System Settings)$"),
            WindowRuleDef(effect: .center, classPattern: "^(com\\.apple\\.systempreferences|System Settings)$"),

            // Generic macOS Finder / installer sheets & dialogs
            WindowRuleDef(effect: .float, classPattern: "^(com\\.apple\\.finder|Finder)$", subrolePattern: "^(AXDialog|AXSheet)$")
        ]
    }

    public static let defaultConfigTemplate: String = """
    # ============================================================================
    # HyperMac Configuration (~/.config/hypermac/hypermac.conf)
    # Hyprland + Omarchy Native Experience for macOS (SIP 100% Enabled)
    # ============================================================================

    $mainMod = LEFT_ALT
    $terminal = auto

    general {
        gaps_in = 6
        gaps_out = 10
        border_size = 2.5
        layout = dwindle
        # Border colors automatically follow your active Omarchy theme.
        # Uncomment below only if you want fixed custom colors across all themes:
        # col.active_border = rgba(33ccffee) rgba(bb9af7ee) 45deg
        # col.inactive_border = rgba(41486866)
        show_inactive_border = false
    }

    decoration {
        square_corners = false
        rounding = \(DecorationConfig().rounding)
        rounding_power = 4.0
        native_window_rounding = \(DecorationConfig().nativeWindowRounding)
        border_rotation_speed = 0.0
        dim_inactive = false
        dim_strength = 0.16
    }

    animations {
        enabled = true
        bezier = easeOutQuint, 0.23, 1.0, 0.32, 1.0
        bezier = myBezier, 0.05, 0.9, 0.1, 1.05
        animation = windows, 1, 1.8, easeOutQuint
        animation = workspaces, 0, 0.0, easeOutQuint
    }

    input {
        follow_mouse = 0
        cursor_warp = false
    }

    dwindle {
        preserve_split = true
        default_split_ratio = 0.5
    }

    master {
        mfact = 0.55
        master_on_right = false
    }

    bar {
        enabled = true
        height = 30
        floating_pills = false
        auto_hide_system_chrome = true
    }

    theme {
        name = tokyo-night
        wallpaper = true
        sync_ghostty = true
        sync_kitty = true
        sync_helix = true
        sync_cursor = true
    }

    # --- Omarchy Keybinds ---
    bind = $mainMod, Return, exec, $terminal
    bind = $mainMod, N, finder
    bind = $mainMod, Space, launcher
    bind = $mainMod SHIFT, Space, omarchymenu
    bind = $mainMod, W, killactive
    bind = $mainMod, T, togglefloating
    bind = $mainMod, F, monocle, 1
    bind = $mainMod SHIFT, F, monocle, 0
    bind = $mainMod, E, togglesplit
    bind = $mainMod, S, togglespecialworkspace
    bind = $mainMod SHIFT, S, movetoworkspace, special
    bind = $mainMod SHIFT, R, reload

    # --- Directional Focus & Swap (Arrow Keys & Vim HJKL) ---
    bind = $mainMod, Left, movefocus, l
    bind = $mainMod, Down, movefocus, d
    bind = $mainMod, Up, movefocus, u
    bind = $mainMod, Right, movefocus, r
    bind = $mainMod, H, movefocus, l
    bind = $mainMod, J, movefocus, d
    bind = $mainMod, K, movefocus, u
    bind = $mainMod, L, movefocus, r
    bind = $mainMod SHIFT, Left, swapwindow, l
    bind = $mainMod SHIFT, Down, swapwindow, d
    bind = $mainMod SHIFT, Up, swapwindow, u
    bind = $mainMod SHIFT, Right, swapwindow, r
    bind = $mainMod SHIFT, H, swapwindow, l
    bind = $mainMod SHIFT, J, swapwindow, d
    bind = $mainMod SHIFT, K, swapwindow, u
    bind = $mainMod SHIFT, L, swapwindow, r
    bind = $mainMod, minus, splitratio, -0.05
    bind = $mainMod, equal, splitratio, 0.05

    # --- Virtual Workspaces (1..9) ---
    bind = $mainMod, 1, workspace, 1
    bind = $mainMod, 2, workspace, 2
    bind = $mainMod, 3, workspace, 3
    bind = $mainMod, 4, workspace, 4
    bind = $mainMod, 5, workspace, 5
    bind = $mainMod, 6, workspace, 6
    bind = $mainMod, 7, workspace, 7
    bind = $mainMod, 8, workspace, 8
    bind = $mainMod, 9, workspace, 9

    bind = $mainMod SHIFT, 1, movetoworkspace, 1
    bind = $mainMod SHIFT, 2, movetoworkspace, 2
    bind = $mainMod SHIFT, 3, movetoworkspace, 3
    bind = $mainMod SHIFT, 4, movetoworkspace, 4
    bind = $mainMod SHIFT, 5, movetoworkspace, 5
    bind = $mainMod SHIFT, 6, movetoworkspace, 6
    bind = $mainMod SHIFT, 7, movetoworkspace, 7
    bind = $mainMod SHIFT, 8, movetoworkspace, 8
    bind = $mainMod SHIFT, 9, movetoworkspace, 9

    # --- Mouse Drag Move & Resize ---
    bindm = $mainMod, mouse:272, movewindow
    bindm = $mainMod, mouse:273, resizewindow

    # --- First-Class Apple / Mobile / Game Dev Window Rules ---
    windowrulev2 = side_dock right, class:^(com\\.apple\\.iphonesimulator|Simulator)$
    windowrulev2 = side_dock right, class:^(qemu-system-.*|com\\.google\\.android\\.emulator|Emulator)$
    windowrulev2 = float, class:^(com\\.apple\\.dt\\.Xcode|Xcode)$, title:^(Open Quickly|Devices and Simulators|Organizer|Settings|Preferences)$
    windowrulev2 = float, class:(?i)(org\\.godotengine\\.godot|Godot), title:\\(DEBUG\\)
    windowrulev2 = center, class:(?i)(org\\.godotengine\\.godot|Godot), title:\\(DEBUG\\)
    windowrulev2 = float, class:^(com\\.apple\\.systempreferences|System Settings)$
    windowrulev2 = center, class:^(com\\.apple\\.systempreferences|System Settings)$
    """
}
