import Foundation

/// Manages macOS LaunchAgent (`~/Library/LaunchAgents/com.hypermac.app.plist`) so HyperMac can auto-start
/// on login regardless of whether it is ad-hoc signed or Developer-ID signed.
public enum LoginItemManager {
    public static let label = "com.hypermac.app"

    public static func defaultPlistURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static func isEnabled(plistURL: URL = defaultPlistURL()) -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    public static func setEnabled(
        _ enabled: Bool,
        appBundlePath: String = Bundle.main.bundlePath,
        plistURL: URL = defaultPlistURL()
    ) -> Bool {
        let fm = FileManager.default
        if !enabled {
            if fm.fileExists(atPath: plistURL.path) {
                try? fm.removeItem(at: plistURL)
            }
            return true
        }

        let dir = plistURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let plistDict: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", appBundlePath],
            "RunAtLoad": true,
            "KeepAlive": false
        ]

        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        ) else {
            return false
        }

        do {
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
