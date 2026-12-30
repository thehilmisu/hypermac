import Foundation
import CoreGraphics
import HyperMacLang

public enum WindowPlacementMode: Codable, Equatable, Sendable {
    case tiled
    case floating
    case sideDock(Direction)
    case unmanaged
}

public struct WindowMetadata: Equatable, Sendable {
    public var windowId: UInt32
    public var pid: Int32
    public var bundleId: String
    public var appName: String
    public var executablePath: String
    public var title: String
    public var role: String
    public var subrole: String
    public var isResizable: Bool
    public var isNativeFullscreen: Bool
    public var currentFrame: CGRect

    public init(
        windowId: UInt32,
        pid: Int32,
        bundleId: String,
        appName: String,
        executablePath: String = "",
        title: String,
        role: String = "AXWindow",
        subrole: String = "AXStandardWindow",
        isResizable: Bool = true,
        isNativeFullscreen: Bool = false,
        currentFrame: CGRect
    ) {
        self.windowId = windowId
        self.pid = pid
        self.bundleId = bundleId
        self.appName = appName
        self.executablePath = executablePath
        self.title = title
        self.role = role
        self.subrole = subrole
        self.isResizable = isResizable
        self.isNativeFullscreen = isNativeFullscreen
        self.currentFrame = currentFrame
    }
}

public struct ResolvedWindowPolicy: Equatable, Sendable {
    public var placement: WindowPlacementMode
    public var shouldCenter: Bool
    public var targetWorkspace: Int?
    public var explicitSize: CGSize?

    public init(
        placement: WindowPlacementMode = .tiled,
        shouldCenter: Bool = false,
        targetWorkspace: Int? = nil,
        explicitSize: CGSize? = nil
    ) {
        self.placement = placement
        self.shouldCenter = shouldCenter
        self.targetWorkspace = targetWorkspace
        self.explicitSize = explicitSize
    }
}

public enum WindowRuleMatcher {
    public static func resolve(for meta: WindowMetadata, rules: [WindowRuleDef]) -> ResolvedWindowPolicy {
        // Native macOS green-button Fullscreen Space windows are never tiled
        if meta.isNativeFullscreen {
            return ResolvedWindowPolicy(placement: .unmanaged)
        }

        // Non-standard roles (popovers, menus, tooltips) are unmanaged
        if !meta.role.isEmpty && meta.role != "AXWindow" {
            return ResolvedWindowPolicy(placement: .unmanaged)
        }

        // Non-resizable dialog/sheet windows default to floating
        var policy = ResolvedWindowPolicy(
            placement: (!meta.isResizable || meta.subrole == "AXDialog" || meta.subrole == "AXSheet" || meta.subrole == "AXSystemDialog")
                ? .floating
                : .tiled
        )

        // Special awareness for Godot at /Users/thehilmisu/Downloads/Godot.app or anywhere on disk:
        let isGodot = meta.executablePath.localizedCaseInsensitiveContains("Godot.app")
            || meta.bundleId.localizedCaseInsensitiveContains("godot")
            || meta.appName.localizedCaseInsensitiveContains("Godot")
        if isGodot && meta.title.contains("(DEBUG)") {
            policy.placement = .floating
            policy.shouldCenter = true
        }

        for rule in rules {
            guard matches(rule: rule, meta: meta) else { continue }
            switch rule.effect {
            case .float:
                policy.placement = .floating
            case .tile:
                policy.placement = .tiled
            case .center:
                policy.shouldCenter = true
            case .sideDock(let dir):
                policy.placement = .sideDock(dir)
            case .workspace(let ws):
                policy.targetWorkspace = ws
            case .size(let w, let h):
                policy.explicitSize = CGSize(width: w, height: h)
            case .unmanaged:
                policy.placement = .unmanaged
            }
        }

        return policy
    }

    private static func matches(rule: WindowRuleDef, meta: WindowMetadata) -> Bool {
        if let classPattern = rule.classPattern {
            let classMatched = regexMatches(pattern: classPattern, in: meta.bundleId)
                || regexMatches(pattern: classPattern, in: meta.appName)
                || (!meta.executablePath.isEmpty && regexMatches(pattern: classPattern, in: meta.executablePath))
            if !classMatched { return false }
        }
        if let titlePattern = rule.titlePattern {
            if !regexMatches(pattern: titlePattern, in: meta.title) { return false }
        }
        if let subrolePattern = rule.subrolePattern {
            if !regexMatches(pattern: subrolePattern, in: meta.subrole) { return false }
        }
        return true
    }

    private static func regexMatches(pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text.localizedCaseInsensitiveContains(pattern)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
