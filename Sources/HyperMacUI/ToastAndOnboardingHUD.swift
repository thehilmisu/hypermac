import Foundation
import AppKit
import SwiftUI
import HyperMacLang

// MARK: - Non-Blocking Omarchy HUD Toast

struct ToastMessageView: View {
    let title: String
    let message: String
    let isError: Bool
    @ObservedObject var themeManager: UnifiedThemeManager

    private var theme: OmarchyTheme { themeManager.currentTheme }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(isError ? "⚠" : "❖")
                .font(.omarchyMono(size: 14, weight: .bold))
                .foregroundColor(Color(rgba: isError ? theme.urgent : theme.accent))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.omarchyMono(size: 12, weight: .bold))
                    .foregroundColor(Color(rgba: theme.foreground))
                Text(message)
                    .font(.omarchyMono(size: 11, weight: .regular))
                    .foregroundColor(Color(rgba: theme.foreground).opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 360)
        .background(Color(rgba: theme.background).opacity(0.96))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(rgba: isError ? theme.urgent : theme.accent), lineWidth: 1.5)
        )
    }
}

public final class ToastHUDController {
    private let themeManager: UnifiedThemeManager
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    public init(themeManager: UnifiedThemeManager) {
        self.themeManager = themeManager
    }

    public func showToast(title: String, message: String, isError: Bool = false, duration: TimeInterval = 3.6) {
        hideWorkItem?.cancel()

        let p: NSPanel
        if let existing = panel {
            p = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 80),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.ignoresMouseEvents = true
            created.level = .statusBar
            created.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            created.isReleasedWhenClosed = false
            self.panel = created
            p = created
        }

        let host = NSHostingView(rootView: ToastMessageView(
            title: title,
            message: message,
            isError: isError,
            themeManager: themeManager
        ))
        let fitting = host.fittingSize
        p.contentView = host
        p.setContentSize(NSSize(width: 360, height: max(58, fitting.height)))

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let x = screen.frame.maxX - p.frame.width - 18
            let y = screen.frame.maxY - p.frame.height - 46
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }

        p.alphaValue = 1.0
        p.orderFrontRegardless()

        let work = DispatchWorkItem { [weak p] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                p?.animator().alphaValue = 0.0
            }, completionHandler: {
                p?.orderOut(nil)
            })
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// Checks if Stage Manager or conflicting window tools (Rectangle, AeroSpace, yabai, Amethyst) are running.
    public static func detectEnvironmentConflicts() -> [String] {
        var conflicts: [String] = []

        if let wmDefaults = UserDefaults(suiteName: "com.apple.WindowManager"),
           wmDefaults.bool(forKey: "GloballyEnabled") {
            conflicts.append("macOS Stage Manager is enabled")
        }

        let conflictingBundles: [String: String] = [
            "com.knollsoft.Rectangle": "Rectangle",
            "com.knollsoft.RectanglePro": "Rectangle Pro",
            "bobko.aerospace": "AeroSpace",
            "com.amethyst.Amethyst": "Amethyst"
        ]
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier, let label = conflictingBundles[bid] {
                conflicts.append("\(label) is currently running")
            }
        }
        return conflicts
    }
}

// MARK: - First-Launch Accessibility Onboarding HUD (Zero Screen Recording Required)

struct AccessibilityOnboardingView: View {
    @ObservedObject var themeManager: UnifiedThemeManager
    var onOpenSettings: () -> Void
    var onQuit: () -> Void

    private var theme: OmarchyTheme { themeManager.currentTheme }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("❖ HyperMac")
                    .font(.omarchyMono(size: 18, weight: .bold))
                    .foregroundColor(Color(rgba: theme.accent))
                Spacer()
                Text("SIP 100% ON")
                    .font(.omarchyMono(size: 10, weight: .bold))
                    .foregroundColor(Color(rgba: theme.background))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(rgba: theme.accentSecondary))
                    )
            }

            Text("Grant Accessibility Permission to Activate Tiling")
                .font(.omarchyMono(size: 13.5, weight: .semibold))
                .foregroundColor(Color(rgba: theme.foreground))

            VStack(alignment: .leading, spacing: 7) {
                Text("• Required: macOS Accessibility (for AX window tiling & Left-Option keybinds).")
                Text("• Zero Screen Recording permission required—borders render natively via Metal.")
                Text("• Tip: If HyperMac is already ON from an earlier build, toggle it OFF then ON once.")
            }
            .font(.omarchyMono(size: 11.5))
            .foregroundColor(Color(rgba: theme.foreground).opacity(0.86))

            Spacer()

            HStack {
                Button(action: onQuit) {
                    Text("Quit")
                        .font(.omarchyMono(size: 12, weight: .medium))
                        .foregroundColor(Color(rgba: theme.muted))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: onOpenSettings) {
                    Text("Open System Settings → Accessibility")
                        .font(.omarchyMono(size: 12, weight: .bold))
                        .foregroundColor(Color(rgba: theme.background))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(rgba: theme.accent))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(22)
        .frame(width: 490, height: 255)
        .background(Color(rgba: theme.background))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(rgba: theme.accent), lineWidth: 2)
        )
    }
}

public final class AccessibilityOnboardingController {
    private let themeManager: UnifiedThemeManager
    private var window: NSWindow?
    private var pollTimer: Timer?

    public init(themeManager: UnifiedThemeManager) {
        self.themeManager = themeManager
    }

    public func presentUntilTrusted(
        checkTrusted: @escaping () -> Bool,
        promptTrust: @escaping () -> Void,
        onGranted: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        if checkTrusted() {
            onGranted()
            return
        }

        promptTrust()

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 255),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = .floating
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: AccessibilityOnboardingView(
            themeManager: themeManager,
            onOpenSettings: {
                promptTrust()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            },
            onQuit: onQuit
        ))
        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        self.window = win

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] timer in
            if checkTrusted() {
                timer.invalidate()
                self?.pollTimer = nil
                onGranted()
                self?.window?.close()
                self?.window = nil
            }
        }
    }
}
