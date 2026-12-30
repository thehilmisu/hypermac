import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import HyperMacLang

/// Generates crisp HiDPI Omarchy wallpapers natively via CoreGraphics, supporting user overrides in `~/.config/hypermac/themes/<theme>/`.
public enum ProceduralWallpaperGenerator {
    public static func customOverrideURL(for theme: OmarchyTheme) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let themeDir = home.appendingPathComponent(".config/hypermac/themes/\(theme.id)")
        let candidates = ["wallpaper.png", "wallpaper.jpg", "wallpaper.jpeg", "wallpaper.heic", "wallpaper.webp"]
        for name in candidates {
            let fileURL = themeDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return fileURL
            }
        }
        return nil
    }

    public static func cacheURL(for theme: OmarchyTheme) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("HyperMac/wallpapers/\(theme.id)-v1.png")
    }

    @discardableResult
    public static func wallpaperURL(for theme: OmarchyTheme, size: CGSize = CGSize(width: 3456, height: 2234)) -> URL? {
        if let custom = customOverrideURL(for: theme) {
            return custom
        }

        let targetURL = cacheURL(for: theme)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            return targetURL
        }

        guard renderWallpaperPNG(for: theme, size: size, to: targetURL) else {
            return nil
        }
        return targetURL
    }

    @discardableResult
    public static func renderWallpaperPNG(for theme: OmarchyTheme, size: CGSize, to outputURL: URL) -> Bool {
        let width = Int(max(256, size.width))
        let height = Int(max(160, size.height))
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let fullRect = CGRect(x: 0, y: 0, width: w, height: h)

        // 1. Deep base linear gradient (background -> surface)
        let bgCG = cgColor(theme.background, space: colorSpace)
        let surfCG = cgColor(theme.surface, space: colorSpace)
        if let baseGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [surfCG, bgCG] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                baseGrad,
                start: CGPoint(x: w * 0.15, y: h * 0.92),
                end: CGPoint(x: w * 0.85, y: h * 0.08),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            ctx.setFillColor(bgCG)
            ctx.fill(fullRect)
        }

        // 2. Soft atmospheric dual-accent radial glows (Omarchy signature minimal ambience)
        drawGlow(
            in: ctx,
            colorSpace: colorSpace,
            color: RGBAColor(r: theme.accent.r, g: theme.accent.g, b: theme.accent.b, a: 0.16),
            center: CGPoint(x: w * 0.24, y: h * 0.70),
            radius: max(w, h) * 0.56
        )
        drawGlow(
            in: ctx,
            colorSpace: colorSpace,
            color: RGBAColor(r: theme.accentSecondary.r, g: theme.accentSecondary.g, b: theme.accentSecondary.b, a: 0.13),
            center: CGPoint(x: w * 0.78, y: h * 0.30),
            radius: max(w, h) * 0.50
        )

        // 3. Crisp ultra-subtle architectural grid & concentric geometric arcs
        ctx.saveGState()
        let gridStroke = cgColor(RGBAColor(r: theme.foreground.r, g: theme.foreground.g, b: theme.foreground.b, a: 0.028), space: colorSpace)
        ctx.setStrokeColor(gridStroke)
        ctx.setLineWidth(1.0)
        let step = max(64.0, round(w / 36.0))
        var x: CGFloat = step
        while x < w {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: h))
            x += step
        }
        var y: CGFloat = step
        while y < h {
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: w, y: y))
            y += step
        }
        ctx.strokePath()

        // Geometric Omarchy ring motif in center-right
        let ringColor = cgColor(RGBAColor(r: theme.accent.r, g: theme.accent.g, b: theme.accent.b, a: 0.075), space: colorSpace)
        ctx.setStrokeColor(ringColor)
        ctx.setLineWidth(1.5)
        for mult in [0.18, 0.27, 0.36] {
            let r = min(w, h) * CGFloat(mult)
            let rect = CGRect(x: w * 0.5 - r, y: h * 0.5 - r, width: r * 2, height: r * 2)
            ctx.strokeEllipse(in: rect)
        }
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return false }
        let dir = outputURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        guard let dest = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    public static func applyDesktopWallpaper(for theme: OmarchyTheme) {
        guard let url = wallpaperURL(for: theme) else { return }
        for screen in NSScreen.screens {
            try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
        }
    }

    private static func drawGlow(
        in ctx: CGContext,
        colorSpace: CGColorSpace,
        color: RGBAColor,
        center: CGPoint,
        radius: CGFloat
    ) {
        let start = cgColor(color, space: colorSpace)
        let end = cgColor(RGBAColor(r: color.r, g: color.g, b: color.b, a: 0.0), space: colorSpace)
        guard let grad = CGGradient(colorsSpace: colorSpace, colors: [start, end] as CFArray, locations: [0.0, 1.0]) else {
            return
        }
        ctx.drawRadialGradient(
            grad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: [.drawsAfterEndLocation]
        )
    }

    private static func cgColor(_ c: RGBAColor, space: CGColorSpace) -> CGColor {
        let comps: [CGFloat] = [CGFloat(c.r), CGFloat(c.g), CGFloat(c.b), CGFloat(c.a)]
        return CGColor(colorSpace: space, components: comps) ?? CGColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}
