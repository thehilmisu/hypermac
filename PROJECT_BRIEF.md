# HyperMac — Hyprland & Omarchy Experience for macOS

**HyperMac** is a single, ultra-lightweight native **Swift + Metal** macOS application that brings the **Hyprland** dynamic tiling compositor feel and **Omarchy**'s opinionated keyboard-first developer environment natively to macOS—with **System Integrity Protection (SIP) 100% ON**.

## Core Architecture & Pillars

1. **Single-Process Native Engine (Zero Daemon Bloat)**
   - Built in Swift targeting modern macOS (Apple Silicon / ProMotion 120 Hz).
   - Uses a unified `AXObserver` + `NSWorkspace` + `CGWindowList` event loop so window tiling, bezier animations, active borders, and the top status bar update in lockstep on the same display frame.
   - **SIP stays 100% enabled** (safe for primary iOS/macOS signing & App Store release machines; distributable as a Developer-ID signed & notarized `.app` / `.dmg` / Homebrew Cask).

2. **True Hyprland Tiling & Smooth Animations**
   - **`dwindle` (Fibonacci spiral)** and **`master`** dynamic tiling layouts with configurable inner/outer gaps, split ratios, monocle/fullscreen zoom, floating toggle, and scratchpad workspace.
   - **0ms Virtual Workspaces (`1–9`)** inside a single macOS Space (parking inactive workspace windows cleanly off-viewport without triggering macOS Mission Control's 0.7s slide animation).
   - **Bezier-interpolated window transitions** (smooth 60/120 Hz window move/resize/swap curves configurable like Hyprland's `bezier` & `animation` rules).

3. **120 Hz Metal Active Window Borders**
   - Borderless, click-through `NSWindow` overlay backed by `CAMetalLayer` / CoreAnimation rendering Hyprland-style **rotating dual-color gradient borders** (`col.active_border`, corner radius matching macOS window chrome, instant tracking during drags/resizes).

4. **Built-in Omarchy Top Bar (Waybar Equivalent)**
   - Auto-hides macOS's native menu bar & Dock when active; renders a crisp minimal status bar with numbered workspace pills (`1..9`), active app/window title, CPU/RAM/network/battery telemetry, clock, and active theme indicator.

5. **Omarchy Launcher, Command Menu & 1-Click Unified Theme Switcher**
   - **Omarchy Keybinds** (`Opt/Super + Return` terminal, `Opt + Space` instant app/window launcher, `Opt + Shift + Space` HyperMac/Omarchy menu, `Opt + W` close, `Opt + H/J/K/L` focus, `Opt + Shift + H/J/K/L` swap, `Opt + 1..9` workspaces, `Opt + T` float, `Opt + F` monocle).
   - **Unified Theme Engine** (Tokyo Night, Catppuccin Mocha, Gruvbox, Nord, Rose Pine, Everforest, Matte Black): 1 keypress updates HyperMac's top bar, Metal border gradient, launcher HUD, macOS desktop wallpaper, and terminal/editor theme hooks simultaneously.
   - Live-reloading `~/.config/hypermac/hypermac.conf` with `hyprlang`-inspired declarative syntax + `hypermacctl` CLI.

6. **First-Class Apple / Mobile / Game Dev Window Rules**
   - Built-in smart rules for **Xcode** (auto-float sheets, Open Quickly, Archive/Organizer dialogs), **iOS Simulator** & **Android Emulator** (preserve device aspect ratio / pin cleanly to a side dock column without squishing), and **Godot** (`/Users/thehilmisu/Downloads/Godot.app` preview/debug windows).
