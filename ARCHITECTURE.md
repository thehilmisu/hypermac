# HyperMac — Architecture & Technical Specification

HyperMac is a single-process, ultra-lightweight native **Swift + Metal** dynamic tiling window manager and **Omarchy** desktop environment for macOS (Apple Silicon / ProMotion 120 Hz) running with **System Integrity Protection (SIP) 100% enabled**.

---

## 1. Module Graph (`Package.swift`)

```text
hypermac/
├── Package.swift
├── PROJECT_BRIEF.md
├── ARCHITECTURE.md
├── scripts/
│   └── build-app.sh             # Builds & signs HyperMac.app + hypermacctl
├── Sources/
│   ├── HyperMacLang/            # hyprlang parser, AST, theme specs, IPC wire types, FSEvents hot-reload
│   ├── HyperMacCore/            # Layout engine (dwindle/master/side-dock), bezier animator, workspaces,
│   │                            # crash-safe 1px corner parking, AX engine, CGEventTap, dev window rules
│   ├── HyperMacMetal/           # 120 Hz CAMetalLayer per-display border/dim overlay + procedural wallpapers
│   ├── HyperMacUI/              # Notch-aware Omarchy Top Bar, telemetry, Fuzzy Launcher, Omarchy Menu,
│   │                            # Unified Theme hooks (Ghostty/Kitty/Helix/Cursor), Onboarding & HUD Toasts
│   ├── HyperMacApp/             # Single-process AppCoordinator, Unix socket server, MenuBar/Dock manager
│   └── hypermacctl/             # Fast CLI client speaking JSON/text over HyperMac's Unix domain socket
└── Tests/
    └── HyperMacTests/           # Unit & integration tests for parser, layouts, bezier curves, rules, themes, IPC
```

---

## 2. Core Subsystems

### 2.1 Configuration & `hyprlang` Engine (`HyperMacLang`)
- Parses `~/.config/hypermac/hypermac.conf` (auto-bootstrapped on first launch with complete Omarchy defaults).
- Supports:
  - Variables (`$mainMod = LEFT_ALT`, `$terminal = auto`) with recursive expansion.
  - Nested sections (`general { ... }`, `decoration { ... }`, `animations { ... }`, `input { ... }`, `dwindle { ... }`, `master { ... }`, `bar { ... }`, `theme { ... }`).
  - Repeated directives (`source = ...`, `bezier = ...`, `animation = ...`, `bind = ...`, `bindm = ...`, `windowrule = ...`, `exec-once = ...`).
- Watched via low-overhead `DispatchSourceFileSystemObject` / `FSEvents` directory watcher so edits by atomic-save editors (Helix, Cursor, Vim) trigger live hot-reload within milliseconds, surfacing syntax errors via a non-blocking HUD toast without dropping the active session.

### 2.2 Tiling Layouts, `side-dock` & Bezier Animation (`HyperMacCore`)
- **Monitor & Virtual Workspace Topology (`1–9` + `special:scratchpad`)**:
  - Hyprland-style dynamic workspaces assignable to any connected `NSScreen`.
  - Moving directional focus (`Opt + H/J/K/L`) or windows (`Opt + Shift + H/J/K/L`) crosses display edges naturally when reaching the boundary of a monitor's layout tree.
- **Layouts**:
  - **`dwindle`**: Binary space partitioning tree alternating horizontal/vertical splits in a Fibonacci spiral (`split_ratio` adjustable via keyboard or `Left-Opt + RMB` drag).
  - **`master`**: Configurable master column (`mfact`, `orientation = left|right|center`) paired with an evenly/weighted stacked secondary column.
  - **`side-dock` Column**: First-class aspect-locked column (left or right edge) dedicated to mobile simulators (`iOS Simulator`, `Android Emulator`). Computes exact column width from usable monitor height × device aspect ratio so device bezels never squish and tiled editor windows never overlap.
  - **Monocle (`Opt + F` / `Opt + Shift + F`)**: Instant 0ms in-Space zoom—either respecting the Omarchy Top Bar (`Opt + F`) or full-bleed edge-to-edge (`Opt + Shift + F`). Native macOS green-button Fullscreen Space windows are left unmanaged until they return to the normal Space.
- **Off-Viewport Parking & Crash Recovery**:
  - Inactive workspace windows park at `(screen.maxX - 1, screen.maxY - 1)` so multiple windows of the same process (e.g., two Ghostty or Chrome windows) can live independently on different workspaces.
  - Every parked window's pre-park frame and workspace ID are atomically journaled to `~/.local/state/hypermac/parked.json`. On startup (if a stale journal is found) and on `SIGINT`/`SIGTERM`/`applicationWillTerminate`, all parked windows immediately restore to visible bounds.
  - External window activation (`Cmd + Tab` or notification click) switches the window's monitor to its owning workspace.
- **Animation Pipeline**:
  - Cubic-bezier evaluator (`bezier = myCurve, x1, y1, x2, y2`) solving $x(t)$ via Newton-Raphson + binary-subdivision fallback.
  - Drives smooth 120 Hz Metal border targets every display frame while dispatching `AXUIElement` frame updates onto per-PID serial background queues—dropping intermediate stale frames if a heavy target app (e.g. Xcode, Chrome) takes >16ms to reply, then snapping cleanly to the exact target rect on completion.

### 2.3 Global Input Engine (`CGEventTap`)
- Installs a `CGEventTap` at `kCGSessionEventTap` listening for key down/up, flagsChanged, mouseMoved, and mouse dragged events.
- Differentiates `Left-Option` (`NX_DEVICELALTKEYMASK = 0x00000020`) from `Right-Option` (`NX_DEVICERALTKEYMASK = 0x00000040`) so `Left-Option` acts as a crisp `$mainMod` Super key while `Right-Option` passes straight through to macOS for typing international characters and symbols.
- Supports `Left-Opt + LMB Drag` (interactive floating move or tiled node swap) and `Left-Opt + RMB Drag` (interactive split-ratio or floating-corner resize).

### 2.4 120 Hz Metal Decoration Renderer (`HyperMacMetal`)
- Creates one click-through (`ignoresMouseEvents = true`), transparent, stationary `NSWindow` per connected display, backed by `CAMetalLayer` driven by `NSScreen.displayLink`.
- Fragment shader evaluates an exact Signed Distance Field (SDF) for continuous superellipse / squircle rounded rectangles (`rounding` + `rounding_power`, defaulting to macOS 27's concentric chrome radius), rendering:
  1. Optional `dim_inactive` vignette over non-focused tiled windows.
  2. Subtle `col.inactive_border` around unfocused tiled windows (configurable).
  3. Smoothly rotating dual-color conical/angled gradient `col.active_border` around the focused window's live interpolated frame.
- Also houses the **Procedural Theme Wallpaper Generator**, rendering crisp Retina/5K atmospheric minimal wallpapers for all 7 Omarchy themes directly to `~/Library/Caches/HyperMac/wallpapers/<theme>.png` (overridable by user files in `~/.config/hypermac/themes/<theme>/`).

### 2.5 Omarchy Top Bar, Launcher, Menu & Unified Theme Hooks (`HyperMacUI`)
- **System Chrome Coexistence**: Reads and records user defaults/Menu Bar visibility (`_HIHideMenuBar` / `NSGlobalDomain` + Dock autohide via AppleScript/CoreDock/UserDefaults) on startup, enables auto-hide while active, and restores exact prior state on quit.
- **Notch-Aware Bar**: Reads `NSScreen.auxiliaryTopLeftArea` and `auxiliaryTopRightArea` on notched MacBook Pro/Air displays to split left modules (Workspaces `1..9`, Layout badge, Active Window Title) and right modules (CPU, RAM, Net, Battery, Theme Pill, Clock) cleanly around the camera housing. Automatically fades/yields when the cursor touches `y <= 1` at the top screen edge so native macOS menus and Control Center drop down unimpeded.
- **Omarchy Palettes**:
  - `Opt + Space`: Fast keyboard-first fuzzy launcher indexing `/Applications`, `/System/Applications`, `~/Applications`, `/Users/thehilmisu/Downloads` (including `Godot.app`), and all open managed windows across workspaces `1..9`.
  - `Opt + Shift + Space`: Nested Omarchy Command Menu (`Theme -> 7 themes`, `Layout -> Dwindle / Master / Toggle Gaps / Bar Mode`, `Config -> Reload / Edit in Terminal / Reset Parked`, `System -> Lock Screen / Sleep / Quit HyperMac`).
- **Safe External Theme Hooks**:
  - Writes current theme files atomically into `~/.config/hypermac/current/` (`ghostty.conf`, `kitty.conf`, `helix.toml`, `theme.env`, `palette.json`), notifies running Kitty/Ghostty processes (`SIGUSR1` / config reload where supported), and safely updates only `"workbench.colorTheme"` in Cursor/VS Code `settings.json` when enabled in `theme { sync_cursor = true }`.

### 2.6 Dev Window Rules & `hypermacctl` IPC
- Built-in rule presets match bundle identifiers, roles/subroles (`AXDialog`, `AXSheet`, `AXFloatingWindow`), and titles:
  - **Xcode** (`com.apple.dt.Xcode`): Auto-floats Open Quickly, sheets, Settings, Organizer/Devices dialogs.
  - **iOS Simulator** (`com.apple.iphonesimulator`) & **Android Emulator** (`qemu-system-*` / `com.google.android.emulator`): Assigns `side_dock` layout rule preserving exact device aspect ratio.
  - **Godot** (`org.godotengine.godot` / `/Users/thehilmisu/Downloads/Godot.app`): Tiles main editor window; auto-floats centered `(DEBUG)` game runtime windows and auxiliary project/import dialogs.
- **`hypermacctl`**: Connects to `/tmp/hypermac-<uid>.sock` supporting `dispatch`, `monitors`, `workspaces`, `activewindow`, `clients`, `theme`, `reload`, `keyword`, and `version`, with `-j` / `--json` structured output matching `hyprctl` ergonomics.
