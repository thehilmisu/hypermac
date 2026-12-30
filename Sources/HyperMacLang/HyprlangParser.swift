import Foundation

public struct ParseDiagnostic: Codable, Equatable, Sendable {
    public var file: String
    public var line: Int
    public var message: String

    public init(file: String, line: Int, message: String) {
        self.file = file
        self.line = line
        self.message = message
    }

    public var formatted: String {
        "\(URL(fileURLWithPath: file).lastPathComponent):\(line): \(message)"
    }
}

public struct ParseResult: Sendable {
    public var config: HyperConfig
    public var diagnostics: [ParseDiagnostic]

    public init(config: HyperConfig, diagnostics: [ParseDiagnostic]) {
        self.config = config
        self.diagnostics = diagnostics
    }
}

public final class HyprlangParser {
    private var variables: [String: String] = [:]
    private var visitedFiles: Set<String> = []
    private var diagnostics: [ParseDiagnostic] = []
    private var clearedDefaultBinds = false

    public init() {}

    public static func defaultConfigURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".config/hypermac/hypermac.conf")
    }

    public static func ensureDefaultConfigExists(at url: URL = defaultConfigURL()) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let dir = url.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try HyperConfig.defaultConfigTemplate.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    public func parseFile(at url: URL) -> ParseResult {
        variables = [:]
        visitedFiles = []
        diagnostics = []
        clearedDefaultBinds = false

        var config = HyperConfig.withOmarchyDefaults()
        parseFileInto(url: url, config: &config)
        applyThemeBorderFallbackIfUntouched(&config)
        return ParseResult(config: config, diagnostics: diagnostics)
    }

    public func parse(source: String, virtualPath: String = "hypermac.conf") -> ParseResult {
        variables = [:]
        visitedFiles = []
        diagnostics = []
        clearedDefaultBinds = false

        var config = HyperConfig.withOmarchyDefaults()
        parseContent(source, filePath: virtualPath, baseDirectory: URL(fileURLWithPath: "/"), config: &config)
        applyThemeBorderFallbackIfUntouched(&config)
        return ParseResult(config: config, diagnostics: diagnostics)
    }

    /// Applies a single `hypermacctl keyword <key> <value>` directive at runtime.
    public static func applyKeyword(_ directive: String, to config: inout HyperConfig) -> ParseDiagnostic? {
        let parser = HyprlangParser()
        parser.clearedDefaultBinds = true // Keep existing binds and append/override
        var sectionStack: [String] = []
        let normalizedLine: String
        if directive.contains("=") {
            normalizedLine = directive
        } else {
            let parts = directive.trimmingCharacters(in: .whitespacesAndNewlines).split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2 {
                normalizedLine = "\(parts[0]) = \(parts[1])"
            } else {
                return ParseDiagnostic(file: "keyword", line: 1, message: "Expected '<key> <value>' or '<key> = <value>'")
            }
        }
        parser.processLine(
            normalizedLine,
            lineNo: 1,
            filePath: "keyword",
            baseDirectory: Self.defaultConfigURL().deletingLastPathComponent(),
            sectionStack: &sectionStack,
            config: &config
        )
        return parser.diagnostics.first
    }

    private var explicitActiveBorderSet = false
    private var explicitInactiveBorderSet = false

    private func applyThemeBorderFallbackIfUntouched(_ config: inout HyperConfig) {
        if let theme = OmarchyTheme.named(config.theme.activeThemeId) {
            if !explicitActiveBorderSet {
                config.general.activeBorder = theme.activeBorder
            }
            if !explicitInactiveBorderSet {
                config.general.inactiveBorder = theme.inactiveBorder
            }
        }
        config.general.hasCustomActiveBorder = explicitActiveBorderSet
        config.general.hasCustomInactiveBorder = explicitInactiveBorderSet
    }

    private func parseFileInto(url: URL, config: inout HyperConfig) {
        let standardized = url.standardizedFileURL.path
        guard !visitedFiles.contains(standardized) else {
            diagnostics.append(ParseDiagnostic(file: standardized, line: 1, message: "Circular source loop detected for \(standardized)"))
            return
        }
        visitedFiles.insert(standardized)

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            diagnostics.append(ParseDiagnostic(file: standardized, line: 1, message: "Could not read config file at \(standardized)"))
            return
        }

        parseContent(content, filePath: standardized, baseDirectory: url.deletingLastPathComponent(), config: &config)
    }

    private func parseContent(_ content: String, filePath: String, baseDirectory: URL, config: inout HyperConfig) {
        var sectionStack: [String] = []
        let lines = content.components(separatedBy: .newlines)

        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let stripped = Self.stripComments(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.isEmpty { continue }
            processLine(stripped, lineNo: lineNo, filePath: filePath, baseDirectory: baseDirectory, sectionStack: &sectionStack, config: &config)
        }

        if !sectionStack.isEmpty {
            diagnostics.append(ParseDiagnostic(file: filePath, line: lines.count, message: "Unclosed section block '\(sectionStack.joined(separator: ":"))'"))
        }
    }

    private func processLine(
        _ line: String,
        lineNo: Int,
        filePath: String,
        baseDirectory: URL,
        sectionStack: inout [String],
        config: inout HyperConfig
    ) {
        // Section open: `general {`
        if line.hasSuffix("{") && !line.contains("=") {
            let name = line.dropLast().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if name.isEmpty {
                diagnostics.append(ParseDiagnostic(file: filePath, line: lineNo, message: "Anonymous '{' block is not valid"))
            } else {
                for part in name.split(separator: ":") {
                    sectionStack.append(String(part))
                }
            }
            return
        }

        // Section close: `}`
        if line == "}" {
            if sectionStack.isEmpty {
                diagnostics.append(ParseDiagnostic(file: filePath, line: lineNo, message: "Unexpected '}' outside any block"))
            } else {
                sectionStack.removeLast()
            }
            return
        }

        guard let eqIndex = line.firstIndex(of: "=") else {
            diagnostics.append(ParseDiagnostic(file: filePath, line: lineNo, message: "Expected '=' assignment or '{' section in '\(line)'"))
            return
        }

        let rawKey = line[..<eqIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawValue = line[line.index(after: eqIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)

        // Variable assignment: `$mainMod = LEFT_ALT`
        if rawKey.hasPrefix("$") {
            let varName = String(rawKey)
            let expanded = expandVariables(in: rawValue)
            variables[varName] = expanded
            if varName.lowercased() == "$terminal" {
                config.preferredTerminal = expanded
            }
            return
        }

        let value = expandVariables(in: rawValue)
        let fullKey: String
        if sectionStack.isEmpty {
            fullKey = rawKey.lowercased()
        } else {
            fullKey = (sectionStack + [rawKey.lowercased()]).joined(separator: ":")
        }

        applyDirective(key: fullKey, value: value, lineNo: lineNo, filePath: filePath, baseDirectory: baseDirectory, config: &config)
    }

    private func applyDirective(
        key: String,
        value: String,
        lineNo: Int,
        filePath: String,
        baseDirectory: URL,
        config: inout HyperConfig
    ) {
        switch key {
        case "source":
            let expandedPath = NSString(string: value).expandingTildeInPath
            let targetURL: URL
            if expandedPath.hasPrefix("/") {
                targetURL = URL(fileURLWithPath: expandedPath)
            } else {
                targetURL = baseDirectory.appendingPathComponent(expandedPath)
            }
            parseFileInto(url: targetURL, config: &config)

        case "exec-once", "exec_once":
            config.execOnce.append(value)

        // --- General ---
        case "general:gaps_in":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.general.gapsIn = max(0, v)
        case "general:gaps_out":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.general.gapsOut = max(0, v)
        case "general:border_size":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.general.borderSize = max(0, v)
        case "general:layout":
            guard let kind = LayoutKind(rawValue: value.lowercased()) else {
                return reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
            config.general.layout = kind
        case "general:col.active_border":
            guard let spec = Self.parseGradientSpec(value) else {
                return reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
            config.general.activeBorder = spec
            config.general.hasCustomActiveBorder = true
            explicitActiveBorderSet = true
        case "general:col.inactive_border":
            guard let color = Self.parseSingleColor(value) else {
                return reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
            config.general.inactiveBorder = color
            config.general.hasCustomInactiveBorder = true
            explicitInactiveBorderSet = true
        case "general:show_inactive_border":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.general.showInactiveBorder = b

        // --- Decoration ---
        case "decoration:square_corners":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.squareCorners = b
            if b {
                config.decoration.rounding = 0
            }
        case "decoration:native_window_rounding":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.nativeWindowRounding = min(max(v, 0.0), 40.0)
        case "decoration:rounding":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.rounding = max(0, v)
            if v > 0.5 {
                config.decoration.squareCorners = false
            }
        case "decoration:rounding_power":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.roundingPower = min(max(v, 1.0), 8.0)
        case "decoration:border_rotation_speed":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.borderRotationSpeed = v
        case "decoration:dim_inactive":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.dimInactive = b
        case "decoration:dim_strength":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.decoration.dimStrength = min(max(v, 0.0), 0.85)

        // --- Animations ---
        case "animations:enabled":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.animationsEnabled = b
        case "bezier", "animations:bezier":
            let parts = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 5,
                  let x1 = Double(parts[1]),
                  let y1 = Double(parts[2]),
                  let x2 = Double(parts[3]),
                  let y2 = Double(parts[4]) else {
                return reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
            config.beziers[parts[0]] = BezierCurveDef(name: parts[0], x1: x1, y1: y1, x2: x2, y2: y2)
        case "animation", "animations:animation":
            let parts = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 4,
                  let on = Self.parseBool(parts[1]),
                  let speed = Double(parts[2]) else {
                return reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
            let style = parts.count >= 5 ? parts[4] : nil
            config.animations[parts[0]] = AnimationRuleDef(
                name: parts[0],
                enabled: on,
                speedDeciseconds: speed,
                curveName: parts[3],
                style: style
            )

        // --- Input ---
        case "input:follow_mouse":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.input.followMouse = b
        case "input:cursor_warp":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.input.cursorWarp = b

        // --- Dwindle & Master ---
        case "dwindle:preserve_split":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.dwindle.preserveSplit = b
        case "dwindle:default_split_ratio":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.dwindle.defaultSplitRatio = min(max(v, 0.15), 0.85)
        case "dwindle:force_split":
            guard let v = Int(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.dwindle.forceSplit = v
        case "master:mfact":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.master.mfact = min(max(v, 0.2), 0.8)
        case "master:master_on_right":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.master.masterOnRight = b

        // --- Bar ---
        case "bar:enabled":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.bar.enabled = b
        case "bar:height":
            guard let v = Double(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.bar.height = min(max(v, 22), 56)
        case "bar:floating_pills":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.bar.floatingPills = b
        case "bar:auto_hide_system_chrome":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.bar.autoHideSystemChrome = b

        // --- Theme ---
        case "theme:name":
            if let matched = OmarchyTheme.named(value) {
                config.theme.activeThemeId = matched.id
            } else {
                reportInvalid(value, for: key, file: filePath, line: lineNo)
            }
        case "theme:wallpaper":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.theme.updateWallpaper = b
        case "theme:sync_ghostty":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.theme.syncGhostty = b
        case "theme:sync_kitty":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.theme.syncKitty = b
        case "theme:sync_helix":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.theme.syncHelix = b
        case "theme:sync_cursor":
            guard let b = Self.parseBool(value) else { return reportInvalid(value, for: key, file: filePath, line: lineNo) }
            config.theme.syncCursor = b

        // --- Binds ---
        case "unbind":
            let parts = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.first?.lowercased() == "all" {
                config.keyBinds.removeAll()
                clearedDefaultBinds = true
            } else if parts.count >= 2 {
                let mods = ModifierMask.parse(parts[0])
                let k = parts[1].lowercased()
                config.keyBinds.removeAll { $0.modifiers == mods && $0.key == k }
            }
        case "bind", "binde", "bindl":
            parseKeyBind(value, filePath: filePath, lineNo: lineNo, config: &config)
        case "bindm":
            parseMouseBind(value, filePath: filePath, lineNo: lineNo, config: &config)

        // --- Window Rules ---
        case "windowrule", "windowrulev2":
            parseWindowRule(value, filePath: filePath, lineNo: lineNo, config: &config)

        default:
            diagnostics.append(ParseDiagnostic(file: filePath, line: lineNo, message: "Unknown directive '\(key)'"))
        }
    }

    private func parseKeyBind(_ raw: String, filePath: String, lineNo: Int, config: inout HyperConfig) {
        // When a config defines its own `bind =` lines, replace any matching chord cleanly
        let parts = raw.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 3 else {
            return reportInvalid(raw, for: "bind", file: filePath, line: lineNo)
        }

        if !clearedDefaultBinds {
            // If user explicitly configures binds in a config file, clear factory binds first so $mainMod remaps cleanly!
            config.keyBinds.removeAll()
            clearedDefaultBinds = true
        }

        let mods = ModifierMask.parse(parts[0])
        let keyName = Self.normalizeKeyName(parts[1])
        let dispatcher = parts[2]
        let arg = parts.count >= 4 ? parts[3] : ""

        guard let action = DispatchAction.parse(dispatcher: dispatcher, argument: arg) else {
            return diagnostics.append(ParseDiagnostic(file: filePath, line: lineNo, message: "Invalid bind dispatcher '\(dispatcher)' with arg '\(arg)'"))
        }

        config.keyBinds.removeAll { $0.modifiers == mods && $0.key == keyName }
        config.keyBinds.append(KeyBindDef(modifiers: mods, key: keyName, action: action))
    }

    private func parseMouseBind(_ raw: String, filePath: String, lineNo: Int, config: inout HyperConfig) {
        let parts = raw.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3 else {
            return reportInvalid(raw, for: "bindm", file: filePath, line: lineNo)
        }
        let mods = ModifierMask.parse(parts[0])
        let button: Int
        switch parts[1].lowercased() {
        case "mouse:272", "lmb", "left": button = 0
        case "mouse:273", "rmb", "right": button = 1
        default:
            return reportInvalid(parts[1], for: "bindm button", file: filePath, line: lineNo)
        }
        guard let action = MouseDragAction(rawValue: parts[2].lowercased()) else {
            return reportInvalid(parts[2], for: "bindm action", file: filePath, line: lineNo)
        }
        config.mouseBinds.removeAll { $0.modifiers == mods && $0.button == button }
        config.mouseBinds.append(MouseBindDef(modifiers: mods, button: button, action: action))
    }

    private func parseWindowRule(_ raw: String, filePath: String, lineNo: Int, config: inout HyperConfig) {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2 else {
            return reportInvalid(raw, for: "windowrulev2", file: filePath, line: lineNo)
        }

        let effectSpec = parts[0].lowercased()
        let effect: WindowRuleEffect
        if effectSpec == "float" {
            effect = .float
        } else if effectSpec == "tile" {
            effect = .tile
        } else if effectSpec == "center" {
            effect = .center
        } else if effectSpec == "unmanaged" || effectSpec == "ignore" {
            effect = .unmanaged
        } else if effectSpec.hasPrefix("side_dock") || effectSpec.hasPrefix("sidedock") {
            let tokens = effectSpec.split(whereSeparator: \.isWhitespace)
            let dir = tokens.count >= 2 ? (Direction.parse(String(tokens[1])) ?? .right) : .right
            effect = .sideDock(dir == .left ? .left : .right)
        } else if effectSpec.hasPrefix("workspace") {
            let tokens = effectSpec.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2, let ws = Int(tokens[1]), (1...9).contains(ws) else {
                return reportInvalid(parts[0], for: "windowrule workspace", file: filePath, line: lineNo)
            }
            effect = .workspace(ws)
        } else if effectSpec.hasPrefix("size") {
            let nums = effectSpec.dropFirst(4).trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace)
            guard nums.count == 2, let w = Double(nums[0]), let h = Double(nums[1]) else {
                return reportInvalid(parts[0], for: "windowrule size", file: filePath, line: lineNo)
            }
            effect = .size(width: w, height: h)
        } else {
            return reportInvalid(parts[0], for: "windowrule effect", file: filePath, line: lineNo)
        }

        var classPattern: String?
        var titlePattern: String?
        var subrolePattern: String?

        for matcher in parts.dropFirst() {
            if matcher.hasPrefix("class:") {
                classPattern = String(matcher.dropFirst("class:".count))
            } else if matcher.hasPrefix("title:") {
                titlePattern = String(matcher.dropFirst("title:".count))
            } else if matcher.hasPrefix("subrole:") {
                subrolePattern = String(matcher.dropFirst("subrole:".count))
            } else {
                // windowrule v1 fallback: bare regex matches class
                classPattern = matcher
            }
        }

        config.windowRules.append(WindowRuleDef(
            effect: effect,
            classPattern: classPattern,
            titlePattern: titlePattern,
            subrolePattern: subrolePattern
        ))
    }

    private func expandVariables(in input: String) -> String {
        guard input.contains("$") else { return input }
        var output = input
        // Sort longest variable name first so `$mainModShift` doesn't partially match `$mainMod`
        for (k, v) in variables.sorted(by: { $0.key.count > $1.key.count }) {
            output = output.replacingOccurrences(of: k, with: v)
        }
        return output
    }

    private func reportInvalid(_ value: String, for key: String, file: String, line: Int) {
        diagnostics.append(ParseDiagnostic(file: file, line: line, message: "Invalid value '\(value)' for '\(key)'"))
    }

    public static func stripComments(_ line: String) -> String {
        let chars = Array(line)
        var result = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "#" {
                if i + 1 < chars.count && chars[i + 1] == "#" {
                    result.append("#")
                    i += 2
                    continue
                }
                break
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    public static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: return nil
        }
    }

    public static func parseSingleColor(_ raw: String) -> RGBAColor? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("rgba(") && s.hasSuffix(")") {
            let inner = String(s.dropFirst(5).dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.contains(",") {
                let comps = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard comps.count == 4,
                      let r = Double(comps[0]),
                      let g = Double(comps[1]),
                      let b = Double(comps[2]),
                      let a = Double(comps[3]) else { return nil }
                let scale = (r > 1 || g > 1 || b > 1) ? 255.0 : 1.0
                return RGBAColor(r: r / scale, g: g / scale, b: b / scale, a: a)
            }
            return RGBAColor(hex: inner)
        } else if s.hasPrefix("rgb(") && s.hasSuffix(")") {
            let inner = String(s.dropFirst(4).dropLast()).trimmingCharacters(in: .whitespaces)
            return RGBAColor(hex: inner)
        }
        return RGBAColor(hex: s)
    }

    public static func parseGradientSpec(_ raw: String) -> GradientBorderSpec? {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }

        var colors: [RGBAColor] = []
        var angle = 45.0

        for token in tokens {
            let lower = token.lowercased()
            if lower.hasSuffix("deg"), let deg = Double(lower.dropLast(3)) {
                angle = deg
            } else if let c = parseSingleColor(token) {
                colors.append(c)
            } else {
                return nil
            }
        }

        guard let first = colors.first else { return nil }
        let second = colors.count >= 2 ? colors[1] : first
        return GradientBorderSpec(primary: first, secondary: second, angleDegrees: angle)
    }

    public static func normalizeKeyName(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "enter", "ret", "return": return "return"
        case "spc", "space": return "space"
        case "esc", "escape": return "escape"
        case "bs", "backspace": return "delete"
        case "-", "minus": return "minus"
        case "=", "equal", "equals", "plus": return "equal"
        case "[", "bracketleft": return "["
        case "]", "bracketright": return "]"
        case "left", "leftarrow", "arrowleft": return "left"
        case "right", "rightarrow", "arrowright": return "right"
        case "up", "uparrow", "arrowup": return "up"
        case "down", "downarrow", "arrowdown": return "down"
        default: return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }
}
