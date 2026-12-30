# HyperMac — Hyprland & Omarchy Experience for macOS

**HyperMac** is a single-process, ultra-lightweight native **Swift + Metal** dynamic tiling compositor and **Omarchy** keyboard-first developer environment for macOS (**Apple Silicon / ProMotion 120 Hz**) running with **System Integrity Protection (SIP) 100% ON**.

See [PROJECT_BRIEF.md](PROJECT_BRIEF.md) and [ARCHITECTURE.md](ARCHITECTURE.md) for full architectural details.

---

## Build & Run

```zsh
# Build release HyperMac.app + hypermacctl CLI into ./dist/
./scripts/build-app.sh

# Launch HyperMac.app
open ./dist/HyperMac.app

# Run unit & integration test suite
swift test
```

> **Permissions**: HyperMac requires **Accessibility** only (zero Screen Recording permission). On first launch, an onboarding HUD guides you to toggle HyperMac in *System Settings → Privacy & Security → Accessibility* and starts tiling automatically as soon as enabled.

---

## Default Omarchy Keybinds (`$mainMod = LEFT_ALT`)

`Left-Option` acts as `$mainMod` while **`Right-Option` remains completely free** for typing international characters, accents, and symbols.

| Keybind | Action |
|---|---|
| `Left-Opt + Return` | Launch terminal (`Ghostty → Kitty → Terminal.app` auto-detected) |
| `Left-Opt + N` | Open a Finder file-browser window at `~` (also indexed in `Left-Opt + Space`) |
| `Left-Opt + Space` | Open Fuzzy App & Open-Window Launcher (across Workspaces `1–9`) |
| `Left-Opt + Shift + Space` | Open Nested Omarchy Menu (Themes, Style, Layout, Config, System) |
| `Left-Opt + W` | Close focused window (`AXCloseButton`, not just a single tab) |
| `Left-Opt + Arrow Keys` (or `H/J/K/L`) | Focus window left / down / up / right (crosses monitors seamlessly) |
| `Left-Opt + Shift + Arrow Keys` (or `H/J/K/L`) | Swap / move window left / down / up / right |
| `Left-Opt + 1..9` | Switch current monitor to Virtual Workspace `1..9` (0ms instant) |
| `Left-Opt + Shift + 1..9` | Move active window to Virtual Workspace `1..9` |
| `Left-Opt + S` / `Left-Opt + Shift + S` | Toggle / send active window to Scratchpad workspace |
| `Left-Opt + T` | Toggle floating mode |
| `Left-Opt + F` | Toggle 0ms in-Space Monocle (keeps Omarchy Top Bar visible) |
| `Left-Opt + Shift + F` | Toggle full-bleed Monocle (covers Omarchy Top Bar) |
| `Left-Opt + E` | Toggle Dwindle split axis (`horizontal ↔ vertical`) |
| `Left-Opt + - / =` | Shrink / grow split ratio (`mfact` in Master layout) |
| `Left-Opt + LMB Drag` | Move floating window or interactively swap tiled nodes |
| `Left-Opt + RMB Drag` | Resize split ratios or floating window dimensions |
| `Left-Opt + Shift + R` | Force reload `~/.config/hypermac/hypermac.conf` |

---

## Unified Theme Engine & Dotfile Include Snippets

HyperMac ships 7 Omarchy themes out of the box (*Tokyo Night, Catppuccin Mocha, Gruvbox, Nord, Rose Pine, Everforest, Matte Black*) and writes non-destructive theme snippets to `~/.config/hypermac/current/` whenever you switch themes:

- **Ghostty** (`~/.config/ghostty/config`):
  ```ini
  config-file = ?~/.config/hypermac/current/ghostty.conf
  ```
- **Kitty** (`~/.config/kitty/kitty.conf` — auto-reloaded live via `SIGUSR1`):
  ```conf
  include ~/.config/hypermac/current/kitty.conf
  ```
- **Helix** (`~/.config/helix/config.toml` — auto-reloaded live via `SIGUSR1`):
  Synergizes with `~/.config/hypermac/current/helix.toml` (`theme = "..."`).
- **Cursor**: Automatically updates `"workbench.colorTheme"` in `~/Library/Application Support/Cursor/User/settings.json` when `sync_cursor = true`.
- **Custom Wallpapers**: Place `wallpaper.png` (or `.jpg`/`.heic`/`.webp`) inside `~/.config/hypermac/themes/<theme-id>/` to override the built-in procedural HiDPI wallpaper generator.

---

## `hypermacctl` CLI

```zsh
./dist/bin/hypermacctl version
./dist/bin/hypermacctl monitors -j
./dist/bin/hypermacctl workspaces
./dist/bin/hypermacctl clients -j
./dist/bin/hypermacctl theme catppuccin-mocha
./dist/bin/hypermacctl theme next
./dist/bin/hypermacctl dispatch workspace 3
./dist/bin/hypermacctl keyword general:gaps_in 10
./dist/bin/hypermacctl reload
```
