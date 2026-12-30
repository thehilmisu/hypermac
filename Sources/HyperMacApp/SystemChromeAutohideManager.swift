import Foundation
import Darwin

private struct SystemChromeBackup: Codable {
    var originalDockAutohide: Bool
    var originalMenuBarAutohide: Bool
}

/// Toggles macOS Dock & Menu Bar auto-hide while HyperMac is active and restores exact user settings on quit.
/// Uses dynamic `CoreDockSetAutoHideEnabled` lookup so the Dock hides smoothly without restarting `Dock.app`.
public final class SystemChromeAutohideManager {
    private typealias CoreDockGetAutoHideFn = @convention(c) () -> Bool
    private typealias CoreDockSetAutoHideFn = @convention(c) (Bool) -> Void

    private let backupURL: URL
    private var isCurrentlyManaged = false
    private var savedBackup: SystemChromeBackup?

    private let getDockAutohideSym: CoreDockGetAutoHideFn?
    private let setDockAutohideSym: CoreDockSetAutoHideFn?

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.backupURL = home.appendingPathComponent(".local/state/hypermac/chrome_backup.json")

        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let getPtr = dlsym(rtldDefault, "CoreDockGetAutoHideEnabled") {
            self.getDockAutohideSym = unsafeBitCast(getPtr, to: CoreDockGetAutoHideFn.self)
        } else {
            self.getDockAutohideSym = nil
        }
        if let setPtr = dlsym(rtldDefault, "CoreDockSetAutoHideEnabled") {
            self.setDockAutohideSym = unsafeBitCast(setPtr, to: CoreDockSetAutoHideFn.self)
        } else {
            self.setDockAutohideSym = nil
        }
    }

    public func activateAutoHideIfEnabled(_ shouldManage: Bool) {
        guard shouldManage else {
            if isCurrentlyManaged {
                restoreOriginalSettings()
            }
            return
        }
        guard !isCurrentlyManaged else { return }

        // If a backup file exists from an unclean termination, preserve that original baseline!
        let baseline: SystemChromeBackup
        if let data = try? Data(contentsOf: backupURL),
           let existing = try? JSONDecoder().decode(SystemChromeBackup.self, from: data) {
            baseline = existing
        } else {
            let currentDock = readDockAutohide()
            let currentMenu = readMenuBarAutohide()
            baseline = SystemChromeBackup(
                originalDockAutohide: currentDock,
                originalMenuBarAutohide: currentMenu
            )
            let dir = backupURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let encoded = try? JSONEncoder().encode(baseline) {
                try? encoded.write(to: backupURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            }
        }

        self.savedBackup = baseline
        self.isCurrentlyManaged = true

        if !baseline.originalDockAutohide {
            setDockAutohide(true)
        }
        if !baseline.originalMenuBarAutohide {
            setMenuBarAutohide(true)
        }
    }

    public func restoreOriginalSettings() {
        let baseline: SystemChromeBackup?
        if let mem = savedBackup {
            baseline = mem
        } else if let data = try? Data(contentsOf: backupURL),
                  let disk = try? JSONDecoder().decode(SystemChromeBackup.self, from: data) {
            baseline = disk
        } else {
            baseline = nil
        }

        if let baseline {
            setDockAutohide(baseline.originalDockAutohide)
            setMenuBarAutohide(baseline.originalMenuBarAutohide)
        }
        isCurrentlyManaged = false
        savedBackup = nil
        try? FileManager.default.removeItem(at: backupURL)
    }

    private func readDockAutohide() -> Bool {
        if let fn = getDockAutohideSym {
            return fn()
        }
        let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
        return dockDefaults?.bool(forKey: "autohide") ?? false
    }

    private func setDockAutohide(_ enabled: Bool) {
        if let fn = setDockAutohideSym {
            fn(enabled)
            return
        }
        let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
        dockDefaults?.set(enabled, forKey: "autohide")
    }

    private func readMenuBarAutohide() -> Bool {
        CFPreferencesGetAppBooleanValue("_HIHideMenuBar" as CFString, kCFPreferencesAnyApplication, nil)
    }

    private func setMenuBarAutohide(_ enabled: Bool) {
        CFPreferencesSetValue(
            "_HIHideMenuBar" as CFString,
            enabled ? kCFBooleanTrue : kCFBooleanFalse,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("AppleInterfaceMenuBarHidingChangedNotification"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
