import Foundation
import AppKit
import SwiftUI
import Combine
import HyperMacLang
import HyperMacCore

public final class TopBarViewModel: ObservableObject {
    @Published public var workspaces: [WorkspaceInfoDTO] = []
    @Published public var activeWorkspaceId: Int = 1
    @Published public var activeLayoutName: String = "dwindle"
    @Published public var isMonocle: Bool = false
    @Published public var activeAppTitle: String = "HyperMac"
    @Published public var activeWindowSubtitle: String = ""
    @Published public var floatingPills: Bool = false
    @Published public var hasNotch: Bool = false
    @Published public var leftSafeWidth: CGFloat = 0
    @Published public var rightSafeWidth: CGFloat = 0

    public var onSelectWorkspace: ((Int) -> Void)?
    public var onCycleLayout: (() -> Void)?
    public var onCycleTheme: (() -> Void)?
    public var onOpenOmarchyMenu: (() -> Void)?

    public init() {}
}

struct OmarchyTopBarView: View {
    @ObservedObject var viewModel: TopBarViewModel
    @ObservedObject var themeManager: UnifiedThemeManager
    @ObservedObject var telemetry: SystemTelemetrySampler

    @State private var clockText: String = Self.formatClock()
    private let clockTimer = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    private var theme: OmarchyTheme { themeManager.currentTheme }

    var body: some View {
        Group {
            if viewModel.hasNotch && viewModel.leftSafeWidth > 120 && viewModel.rightSafeWidth > 120 {
                // Split cleanly around MacBook Pro / Air camera notch
                HStack(spacing: 0) {
                    leftModules(compact: true)
                        .frame(width: viewModel.leftSafeWidth, alignment: .leading)
                    Spacer(minLength: 0)
                    rightModules(compact: true)
                        .frame(width: viewModel.rightSafeWidth, alignment: .trailing)
                }
                .padding(.horizontal, 10)
            } else {
                // Full-width bar with Left, Center window title, Right telemetry
                ZStack {
                    HStack(spacing: 10) {
                        leftModules(compact: false)
                        Spacer(minLength: 16)
                        rightModules(compact: false)
                    }
                    centerWindowTitle
                        .padding(.horizontal, 320)
                }
                .padding(.horizontal, viewModel.floatingPills ? 12 : 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(barBackground)
        .onReceive(clockTimer) { _ in
            clockText = Self.formatClock()
        }
    }

    @ViewBuilder
    private var barBackground: some View {
        if viewModel.floatingPills {
            Color.clear
        } else {
            ZStack(alignment: .bottom) {
                Color(rgba: RGBAColor(
                    r: theme.background.r,
                    g: theme.background.g,
                    b: theme.background.b,
                    a: 0.92
                ))
                Rectangle()
                    .fill(Color(rgba: RGBAColor(
                        r: theme.surfaceElevated.r,
                        g: theme.surfaceElevated.g,
                        b: theme.surfaceElevated.b,
                        a: 0.75
                    )))
                    .frame(height: 1)
            }
        }
    }

    private func leftModules(compact: Bool) -> some View {
        HStack(spacing: 5) {
            // Omarchy menu trigger glyph
            Button(action: { viewModel.onOpenOmarchyMenu?() }) {
                Text("❖")
                    .font(.omarchyMono(size: 12, weight: .bold))
                    .foregroundColor(Color(rgba: theme.accent))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(pillBackground(highlighted: false))
            }
            .buttonStyle(.plain)

            // Workspaces 1..9
            HStack(spacing: 3) {
                ForEach(1...9, id: \.self) { wsId in
                    let count = viewModel.workspaces.first(where: { $0.id == wsId })?.windowCount ?? 0
                    let isActive = (wsId == viewModel.activeWorkspaceId)
                    if !compact || isActive || count > 0 || wsId <= 5 {
                        Button(action: { viewModel.onSelectWorkspace?(wsId) }) {
                            HStack(spacing: 3) {
                                Text("\(wsId)")
                                    .font(.omarchyMono(size: 11, weight: isActive ? .bold : .medium))
                                if count > 0 && !isActive {
                                    Circle()
                                        .fill(Color(rgba: theme.accentSecondary))
                                        .frame(width: 4, height: 4)
                                }
                            }
                            .foregroundColor(
                                isActive
                                    ? Color(rgba: theme.background)
                                    : (count > 0 ? Color(rgba: theme.foreground) : Color(rgba: theme.muted))
                            )
                            .padding(.horizontal, isActive ? 8 : 6)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(
                                        isActive
                                            ? Color(rgba: theme.accent)
                                            : Color(rgba: theme.surface).opacity(viewModel.floatingPills ? 0.90 : 0.55)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Layout + Monocle pill
            Button(action: { viewModel.onCycleLayout?() }) {
                Text(viewModel.isMonocle ? "[M]" : viewModel.activeLayoutName.uppercased())
                    .font(.omarchyMono(size: 10, weight: .semibold))
                    .foregroundColor(viewModel.isMonocle ? Color(rgba: theme.urgent) : Color(rgba: theme.accentSecondary))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(pillBackground(highlighted: false))
            }
            .buttonStyle(.plain)

            if compact && !viewModel.activeAppTitle.isEmpty {
                Text(viewModel.activeAppTitle)
                    .font(.omarchyMono(size: 11, weight: .medium))
                    .foregroundColor(Color(rgba: theme.foreground))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 4)
            }
        }
    }

    private var centerWindowTitle: some View {
        HStack(spacing: 6) {
            Text(viewModel.activeAppTitle)
                .font(.omarchyMono(size: 11, weight: .semibold))
                .foregroundColor(Color(rgba: theme.accent))
            if !viewModel.activeWindowSubtitle.isEmpty && viewModel.activeWindowSubtitle != viewModel.activeAppTitle {
                Text("—")
                    .font(.omarchyMono(size: 11))
                    .foregroundColor(Color(rgba: theme.muted))
                Text(viewModel.activeWindowSubtitle)
                    .font(.omarchyMono(size: 11, weight: .regular))
                    .foregroundColor(Color(rgba: theme.foreground))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(viewModel.floatingPills ? pillBackground(highlighted: false) : AnyView(Color.clear))
    }

    private func rightModules(compact: Bool) -> some View {
        HStack(spacing: 6) {
            // Telemetry readout
            HStack(spacing: 8) {
                Text("CPU \(telemetry.snapshot.cpuPercent)%")
                Text("RAM \(telemetry.snapshot.formattedRAM)")
                if !compact {
                    Text(telemetry.snapshot.formattedNet)
                }
                if let batt = telemetry.snapshot.batteryPercent {
                    Text("\(telemetry.snapshot.isCharging ? "⚡" : "BAT") \(batt)%")
                        .foregroundColor(batt <= 15 && !telemetry.snapshot.isCharging ? Color(rgba: theme.urgent) : Color(rgba: theme.foreground))
                }
            }
            .font(.omarchyMono(size: 10.5, weight: .medium))
            .foregroundColor(Color(rgba: theme.foreground).opacity(0.88))
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(pillBackground(highlighted: false))

            // Theme Switcher Pill
            Button(action: { viewModel.onCycleTheme?() }) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(rgba: theme.accent))
                        .frame(width: 7, height: 7)
                    Text(compact ? theme.id : theme.displayName)
                        .font(.omarchyMono(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(rgba: theme.foreground))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(pillBackground(highlighted: true))
            }
            .buttonStyle(.plain)

            // Clock
            Text(clockText)
                .font(.omarchyMono(size: 11, weight: .bold))
                .foregroundColor(Color(rgba: theme.foreground))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(pillBackground(highlighted: false))
        }
    }

    private func pillBackground(highlighted: Bool) -> AnyView {
        AnyView(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(rgba: highlighted ? theme.surfaceElevated : theme.surface).opacity(0.88))
        )
    }

    private static func formatClock() -> String {
        let df = DateFormatter()
        df.dateFormat = "EEE dd MMM  HH:mm"
        return df.string(from: Date())
    }
}

final class BarHostPanel: NSPanel {
    let displayId: UInt32
    let viewModel = TopBarViewModel()

    init(
        screen: NSScreen,
        displayId: UInt32,
        barHeight: CGFloat,
        themeManager: UnifiedThemeManager,
        telemetry: SystemTelemetrySampler
    ) {
        self.displayId = displayId
        let rect = Self.barFrame(for: screen, height: barHeight)
        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        // Stay below native macOS menu bar dropdowns when revealed, above regular windows
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenDisallowsTiling]
        self.isReleasedWhenClosed = false

        let rootView = OmarchyTopBarView(
            viewModel: viewModel,
            themeManager: themeManager,
            telemetry: telemetry
        )
        self.contentView = NSHostingView(rootView: rootView)
        updateNotchMetrics(for: screen, height: barHeight)
    }

    func updateNotchMetrics(for screen: NSScreen, height: CGFloat) {
        let topInset = screen.safeAreaInsets.top
        let effectiveHeight = max(height, topInset > 0 ? topInset : height)
        let targetFrame = Self.barFrame(for: screen, height: effectiveHeight)
        if self.frame != targetFrame {
            self.setFrame(targetFrame, display: true)
        }
        viewModel.hasNotch = topInset > 0
        viewModel.leftSafeWidth = screen.auxiliaryTopLeftArea?.width ?? 0
        viewModel.rightSafeWidth = screen.auxiliaryTopRightArea?.width ?? 0
    }

    static func barFrame(for screen: NSScreen, height: CGFloat) -> NSRect {
        NSRect(
            x: screen.frame.minX,
            y: screen.frame.maxY - height,
            width: screen.frame.width,
            height: height
        )
    }
}

/// Manages notch-aware Omarchy Top Bars across displays and yields gracefully when cursor hits the top screen edge.
public final class OmarchyTopBarController {
    private let themeManager: UnifiedThemeManager
    public let telemetry = SystemTelemetrySampler()
    private var panels: [UInt32: BarHostPanel] = [:]
    private var isYieldingToNativeMenuBar = false

    public var onSelectWorkspace: ((Int) -> Void)?
    public var onCycleLayout: (() -> Void)?
    public var onCycleTheme: (() -> Void)?
    public var onOpenOmarchyMenu: (() -> Void)?

    public init(themeManager: UnifiedThemeManager) {
        self.themeManager = themeManager
    }

    public func syncScreens(config: HyperConfig) {
        guard config.bar.enabled else {
            hideAll()
            return
        }

        telemetry.start()
        var activeIds = Set<UInt32>()
        let desiredHeight = CGFloat(config.bar.height)

        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let did = num.uint32Value
            activeIds.insert(did)

            let panel: BarHostPanel
            if let existing = panels[did] {
                panel = existing
                panel.updateNotchMetrics(for: screen, height: desiredHeight)
            } else {
                panel = BarHostPanel(
                    screen: screen,
                    displayId: did,
                    barHeight: desiredHeight,
                    themeManager: themeManager,
                    telemetry: telemetry
                )
                panels[did] = panel
            }

            panel.viewModel.floatingPills = config.bar.floatingPills
            panel.viewModel.onSelectWorkspace = { [weak self] ws in self?.onSelectWorkspace?(ws) }
            panel.viewModel.onCycleLayout = { [weak self] in self?.onCycleLayout?() }
            panel.viewModel.onCycleTheme = { [weak self] in self?.onCycleTheme?() }
            panel.viewModel.onOpenOmarchyMenu = { [weak self] in self?.onOpenOmarchyMenu?() }
            panel.orderFrontRegardless()
        }

        for (did, stale) in panels where !activeIds.contains(did) {
            stale.close()
            panels.removeValue(forKey: did)
        }
    }

    public func updateWorkspaceState(from manager: WorkspaceManager) {
        let wsDTOs = manager.workspaceDTOs()
        let focusedClient = manager.focusedClientDTO()
        let appTitle = focusedClient?.appName ?? "HyperMac"
        let winTitle = focusedClient?.title ?? ""

        for (did, panel) in panels {
            let activeWs = manager.activeWorkspaceByMonitor[did] ?? 1
            let wsInfo = wsDTOs.first(where: { $0.id == activeWs })
            panel.viewModel.workspaces = wsDTOs
            panel.viewModel.activeWorkspaceId = activeWs
            panel.viewModel.activeLayoutName = wsInfo?.layout ?? manager.config.general.layout.rawValue
            panel.viewModel.isMonocle = wsInfo?.hasMonocle ?? false
            panel.viewModel.activeAppTitle = appTitle
            panel.viewModel.activeWindowSubtitle = winTitle
        }
    }

    /// Gracefully fades and disables mouse hit-testing on the Omarchy Top Bar when the user pushes
    /// the cursor to the top screen edge so macOS's native Menu Bar & Control Center drop down cleanly.
    public func setYieldingToNativeMenuBar(_ yielding: Bool) {
        guard yielding != isYieldingToNativeMenuBar else { return }
        isYieldingToNativeMenuBar = yielding
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            for (_, panel) in panels {
                panel.animator().alphaValue = yielding ? 0.0 : 1.0
                panel.ignoresMouseEvents = yielding
            }
        }
    }

    public func hideAll() {
        telemetry.stop()
        for (_, panel) in panels {
            panel.close()
        }
        panels.removeAll()
    }
}
