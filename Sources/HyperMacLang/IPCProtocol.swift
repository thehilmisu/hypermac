import Foundation

public enum IPCCommand: Codable, Equatable, Sendable {
    case version
    case monitors
    case workspaces
    case activeWindow
    case clients
    case themes
    case setTheme(String)
    case dispatch(dispatcher: String, argument: String)
    case keyword(String)
    case reload
}

public struct IPCRequest: Codable, Equatable, Sendable {
    public var command: IPCCommand
    public var jsonOutput: Bool

    public init(command: IPCCommand, jsonOutput: Bool = false) {
        self.command = command
        self.jsonOutput = jsonOutput
    }
}

public struct MonitorInfoDTO: Codable, Equatable, Sendable {
    public var id: UInt32
    public var name: String
    public var width: Double
    public var height: Double
    public var x: Double
    public var y: Double
    public var activeWorkspaceId: Int
    public var focused: Bool
    public var hasNotch: Bool

    public init(
        id: UInt32,
        name: String,
        width: Double,
        height: Double,
        x: Double,
        y: Double,
        activeWorkspaceId: Int,
        focused: Bool,
        hasNotch: Bool
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.x = x
        self.y = y
        self.activeWorkspaceId = activeWorkspaceId
        self.focused = focused
        self.hasNotch = hasNotch
    }
}

public struct WorkspaceInfoDTO: Codable, Equatable, Sendable {
    public var id: Int
    public var monitorId: UInt32
    public var windowCount: Int
    public var layout: String
    public var hasMonocle: Bool

    public init(id: Int, monitorId: UInt32, windowCount: Int, layout: String, hasMonocle: Bool) {
        self.id = id
        self.monitorId = monitorId
        self.windowCount = windowCount
        self.layout = layout
        self.hasMonocle = hasMonocle
    }
}

public struct ClientInfoDTO: Codable, Equatable, Sendable {
    public var windowId: UInt32
    public var pid: Int32
    public var appName: String
    public var bundleId: String
    public var title: String
    public var workspaceId: Int
    public var floating: Bool
    public var sideDocked: Bool
    public var focused: Bool
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(
        windowId: UInt32,
        pid: Int32,
        appName: String,
        bundleId: String,
        title: String,
        workspaceId: Int,
        floating: Bool,
        sideDocked: Bool,
        focused: Bool,
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) {
        self.windowId = windowId
        self.pid = pid
        self.appName = appName
        self.bundleId = bundleId
        self.title = title
        self.workspaceId = workspaceId
        self.floating = floating
        self.sideDocked = sideDocked
        self.focused = focused
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var message: String
    public var jsonPayload: String?

    public init(ok: Bool, message: String, jsonPayload: String? = nil) {
        self.ok = ok
        self.message = message
        self.jsonPayload = jsonPayload
    }
}

public enum IPCSocketConfig {
    public static var socketPath: String {
        "/tmp/hypermac-\(getuid()).sock"
    }

    public static let versionString = "HyperMac 0.1.0 (Swift + Metal 120Hz, SIP-Enabled)"
}
