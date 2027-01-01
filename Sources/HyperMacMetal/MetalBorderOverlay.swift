import Foundation
import AppKit
import Metal
import QuartzCore
import simd
import HyperMacLang
import HyperMacCore

public struct BorderInstanceGPU {
    public var rectCenter: SIMD2<Float>     // offset 0  (8B)
    public var rectHalfSize: SIMD2<Float>   // offset 8  (8B)
    public var colorA: SIMD4<Float>         // offset 16 (16B)
    public var colorB: SIMD4<Float>         // offset 32 (16B)
    public var spandrelColor: SIMD4<Float>  // offset 48 (16B) — 90-deg corner cap color
    public var borderWidth: Float           // offset 64 (4B)
    public var cornerRadius: Float          // offset 68 (4B)
    public var roundingPower: Float         // offset 72 (4B)
    public var angleRadians: Float          // offset 76 (4B)
    public var dimFillAlpha: Float          // offset 80 (4B)
    public var squareCorners: Float         // offset 84 (4B) — 1.0 = sharp 90-deg Omarchy mode
    public var nativeWindowRadius: Float    // offset 88 (4B) — macOS chrome mask radius (~16.5pt)
    public var zLayer: UInt32               // offset 92 (4B) — 0 = tiled layer, 1 = floating layer -> total 96B (16B aligned)
}

public struct OverlayUniformsGPU {
    public var viewportSize: SIMD2<Float>        // offset 0  (8B)
    public var occluderCount: UInt32             // offset 8  (4B)
    public var activeOccluderCount: UInt32 = 0   // offset 12 (4B)
    // Up to 8 foreground window rects (center.x, center.y, halfW, halfH) that occlude inactive tiled borders
    public var occluder0: SIMD4<Float> = .zero
    public var occluder1: SIMD4<Float> = .zero
    public var occluder2: SIMD4<Float> = .zero
    public var occluder3: SIMD4<Float> = .zero
    public var occluder4: SIMD4<Float> = .zero
    public var occluder5: SIMD4<Float> = .zero
    public var occluder6: SIMD4<Float> = .zero
    public var occluder7: SIMD4<Float> = .zero
    // Up to 8 foreground window rects actually above the active window in WindowServer Z-order
    public var activeOccluder0: SIMD4<Float> = .zero
    public var activeOccluder1: SIMD4<Float> = .zero
    public var activeOccluder2: SIMD4<Float> = .zero
    public var activeOccluder3: SIMD4<Float> = .zero
    public var activeOccluder4: SIMD4<Float> = .zero
    public var activeOccluder5: SIMD4<Float> = .zero
    public var activeOccluder6: SIMD4<Float> = .zero
    public var activeOccluder7: SIMD4<Float> = .zero
}

public enum HyperMacShaders {
    public static let borderMSL: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct BorderInstance {
        float2 rectCenter;
        float2 rectHalfSize;
        float4 colorA;
        float4 colorB;
        float4 spandrelColor;
        float borderWidth;
        float cornerRadius;
        float roundingPower;
        float angleRadians;
        float dimFillAlpha;
        float squareCorners;
        float nativeWindowRadius;
        uint zLayer;
    };

    struct OverlayUniforms {
        float2 viewportSize;
        uint occluderCount;
        uint activeOccluderCount;
        float4 occluders[8];
        float4 activeOccluders[8];
    };

    struct VertexOut {
        float4 position [[position]];
        float2 localPoint;
        float2 screenPoint;
        uint instanceId [[flat]];
    };

    // Exact sharp axis-aligned rectangle SDF
    static float sdSharpBox(float2 p, float2 b) {
        float2 d = abs(p) - b;
        return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    }

    // Generalized superellipse (squircle) rounded-box SDF
    static float sdSquircleBox(float2 p, float2 b, float r, float n) {
        float clampedR = min(r, min(b.x, b.y));
        if (clampedR <= 0.05) {
            return sdSharpBox(p, b);
        }
        float2 q = abs(p) - b + clampedR;
        float2 qPos = max(q, 0.0);
        float outsideDist;
        if (qPos.x <= 0.0001 && qPos.y <= 0.0001) {
            outsideDist = 0.0;
        } else {
            float2 qSafe = max(qPos, float2(0.0001));
            outsideDist = pow(pow(qSafe.x, n) + pow(qSafe.y, n), 1.0 / n);
        }
        return min(max(q.x, q.y), 0.0) + outsideDist - clampedR;
    }

    vertex VertexOut borderVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant BorderInstance *instances [[buffer(0)]],
        constant OverlayUniforms &uniforms [[buffer(1)]]
    ) {
        const float2 unitQuad[6] = {
            float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
            float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
        };

        BorderInstance inst = instances[iid];
        float margin = inst.borderWidth + 4.0;
        float2 expandedHalf = inst.rectHalfSize + float2(margin, margin);
        float2 localPt = unitQuad[vid] * expandedHalf;
        float2 screenPt = inst.rectCenter + localPt;

        // Convert top-left screen points -> Metal NDC [-1, 1]
        float2 ndc;
        ndc.x = (screenPt.x / uniforms.viewportSize.x) * 2.0 - 1.0;
        ndc.y = 1.0 - (screenPt.y / uniforms.viewportSize.y) * 2.0;

        VertexOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localPoint = localPt;
        out.screenPoint = screenPt;
        out.instanceId = iid;
        return out;
    }

    fragment float4 borderFragment(
        VertexOut in [[stage_in]],
        constant BorderInstance *instances [[buffer(0)]],
        constant OverlayUniforms &uniforms [[buffer(1)]]
    ) {
        BorderInstance inst = instances[in.instanceId];

        // Clip decorations underneath any window actually above them in WindowServer Z-order
        if (inst.zLayer == 0 && uniforms.occluderCount > 0) {
            for (uint i = 0; i < uniforms.occluderCount && i < 8; ++i) {
                float4 occ = uniforms.occluders[i];
                float2 d = abs(in.screenPoint - occ.xy) - occ.zw;
                if (max(d.x, d.y) <= 0.0) {
                    discard_fragment();
                }
            }
        } else if (inst.zLayer == 1 && uniforms.activeOccluderCount > 0) {
            for (uint i = 0; i < uniforms.activeOccluderCount && i < 8; ++i) {
                float4 occ = uniforms.activeOccluders[i];
                float2 d = abs(in.screenPoint - occ.xy) - occ.zw;
                if (max(d.x, d.y) <= 0.0) {
                    discard_fragment();
                }
            }
        }

        bool isSquare = (inst.squareCorners > 0.5);
        float power = clamp(inst.roundingPower, 2.0, 6.0);
        float effectiveRadius = isSquare ? 0.0 : inst.cornerRadius;

        // 1. Outer border stroke (sharp 90-deg box when square_corners = true, squircle otherwise)
        float halfStroke = inst.borderWidth * 0.5;
        float2 ringHalfSize = inst.rectHalfSize + float2(halfStroke, halfStroke);
        float sdf = isSquare
            ? sdSharpBox(in.localPoint, ringHalfSize)
            : sdSquircleBox(in.localPoint, ringHalfSize, effectiveRadius + halfStroke, power);

        float aa = max(fwidth(sdf) * 0.85, 0.45);
        float ringDist = abs(sdf) - halfStroke;
        float borderMask = (inst.borderWidth > 0.05) ? (1.0 - smoothstep(-aa, aa, ringDist)) : 0.0;

        // Rotating dual-color gradient across the window perimeter
        float2 dir = float2(cos(inst.angleRadians), sin(inst.angleRadians));
        float2 normPos = in.localPoint / max(inst.rectHalfSize, float2(1.0));
        float gradT = clamp(dot(normPos, dir) * 0.5 + 0.5, 0.0, 1.0);
        gradT = smoothstep(0.08, 0.92, gradT);
        float4 strokeColor = mix(inst.colorA, inst.colorB, gradT);

        // 2. 90-degree Omarchy Corner Spandrel Cap:
        // Fills the 4 crescent corner gaps between the sharp 90-deg window rectangle and
        // macOS's native rounded squircle window cutout so zero wallpaper bleeds through.
        float spandrelMask = 0.0;
        if (isSquare && inst.nativeWindowRadius > 0.5) {
            float sharpInnerSdf = sdSharpBox(in.localPoint, inst.rectHalfSize + float2(0.45));
            float insideSharpRect = 1.0 - smoothstep(-aa, aa, sharpInnerSdf);

            // Tuck 0.9pt inside macOS's native squircle chrome edge so no anti-aliased wallpaper seam shows
            float chromeSdf = sdSquircleBox(
                in.localPoint,
                inst.rectHalfSize - float2(0.75),
                inst.nativeWindowRadius,
                4.0
            );
            float outsideMacOSRoundedChrome = smoothstep(-aa, aa, chromeSdf);
            spandrelMask = insideSharpRect * outsideMacOSRoundedChrome * (1.0 - borderMask);
        }

        // 3. Optional dim_inactive interior fill
        float innerSdf = isSquare
            ? sdSharpBox(in.localPoint, inst.rectHalfSize)
            : sdSquircleBox(in.localPoint, inst.rectHalfSize, effectiveRadius, power);
        float innerMask = (inst.dimFillAlpha > 0.001) ? (1.0 - smoothstep(-aa, aa, innerSdf)) : 0.0;

        float4 borderPremul = float4(strokeColor.rgb * strokeColor.a * borderMask, strokeColor.a * borderMask);
        float spandrelAlpha = inst.spandrelColor.a * spandrelMask;
        float4 spandrelPremul = float4(inst.spandrelColor.rgb * spandrelAlpha, spandrelAlpha);
        float dimAlpha = inst.dimFillAlpha * innerMask * (1.0 - borderMask) * (1.0 - spandrelMask);
        float4 dimPremul = float4(0.0, 0.0, 0.0, dimAlpha);

        return borderPremul + spandrelPremul + dimPremul;
    }
    """
}

public final class MetalBorderRenderer {
    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState

    public init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue

        do {
            let library = try dev.makeLibrary(source: HyperMacShaders.borderMSL, options: nil)
            guard let vfn = library.makeFunction(name: "borderVertex"),
                  let ffn = library.makeFunction(name: "borderFragment") else {
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

            self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            return nil
        }
    }

    @discardableResult
    public func render(
        instances: [BorderInstanceGPU],
        uniforms: OverlayUniformsGPU,
        in metalLayer: CAMetalLayer
    ) -> Bool {
        guard let drawable = metalLayer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            if !instances.isEmpty {
                encoder.setRenderPipelineState(pipelineState)
                var mutableUniforms = uniforms
                instances.withUnsafeBytes { rawPtr in
                    if let base = rawPtr.baseAddress {
                        encoder.setVertexBytes(base, length: rawPtr.count, index: 0)
                        encoder.setFragmentBytes(base, length: rawPtr.count, index: 0)
                    }
                }
                encoder.setVertexBytes(&mutableUniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
                encoder.setFragmentBytes(&mutableUniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances.count)
            }
            encoder.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
        return true
    }
}

final class DisplayMetalOverlayWindow: NSWindow {
    let metalLayer = CAMetalLayer()
    let displayId: UInt32
    var quartzFrame: CGRect

    init(screen: NSScreen, displayId: UInt32, quartzFrame: CGRect, device: MTLDevice) {
        self.displayId = displayId
        self.quartzFrame = quartzFrame
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.level = .floating
        // Exclude from native macOS Fullscreen Spaces so tiled borders never float over fullscreen videos/apps
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        self.isReleasedWhenClosed = false

        let hostView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        hostView.wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = screen.backingScaleFactor
        metalLayer.frame = hostView.bounds
        metalLayer.drawableSize = CGSize(
            width: screen.frame.width * screen.backingScaleFactor,
            height: screen.frame.height * screen.backingScaleFactor
        )
        hostView.layer = metalLayer
        self.contentView = hostView
    }

    func syncGeometry(screen: NSScreen, quartzFrame: CGRect) {
        self.quartzFrame = quartzFrame
        if self.frame != screen.frame {
            self.setFrame(screen.frame, display: false)
        }
        let scale = screen.backingScaleFactor
        metalLayer.contentsScale = scale
        let targetDrawable = CGSize(width: screen.frame.width * scale, height: screen.frame.height * scale)
        if metalLayer.drawableSize != targetDrawable {
            metalLayer.drawableSize = targetDrawable
        }
    }
}

/// Manages per-display 120 Hz ProMotion Metal border, 90-degree corner spandrel, & dim overlays.
public final class MetalOverlayCoordinator: NSObject {
    public let renderer: MetalBorderRenderer?
    private var overlays: [UInt32: DisplayMetalOverlayWindow] = [:]
    private var displayLink: CADisplayLink?
    private var startTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var needsRedraw: Bool = true
    private var isHighRateActive: Bool = false

    public var frameProvider: ((TimeInterval) -> (
        activeFrame: CGRect?,
        activeIsFloating: Bool,
        inactiveFrames: [CGRect],
        floatingOccluders: [CGRect],
        activeOccluders: [CGRect],
        themeBackground: RGBAColor,
        config: HyperConfig,
        isAnimating: Bool
    ))?

    public override init() {
        self.renderer = MetalBorderRenderer()
        super.init()
    }

    public func rebuildDisplayOverlays() {
        guard let renderer else { return }
        let primaryH = ScreenCoordinateConverter.primaryDisplayHeight()
        var activeIds = Set<UInt32>()

        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let did = num.uint32Value
            activeIds.insert(did)
            let qRect = ScreenCoordinateConverter.appKitToQuartz(screen.frame, primaryHeight: primaryH)

            if let existing = overlays[did] {
                existing.syncGeometry(screen: screen, quartzFrame: qRect)
                existing.orderFrontRegardless()
            } else {
                let win = DisplayMetalOverlayWindow(
                    screen: screen,
                    displayId: did,
                    quartzFrame: qRect,
                    device: renderer.device
                )
                win.orderFrontRegardless()
                overlays[did] = win
            }
        }

        for (did, staleWindow) in overlays where !activeIds.contains(did) {
            staleWindow.close()
            overlays.removeValue(forKey: did)
        }

        ensureDisplayLinkRunning()
        requestRender()
    }

    public func ensureDisplayLinkRunning() {
        guard displayLink == nil, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(onDisplayTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.isPaused = false
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        self.isHighRateActive = true
    }

    /// Wakes the display link on demand whenever window layout, focus, mouse drag, or theme changes.
    public func requestRender() {
        needsRedraw = true
        if displayLink == nil {
            ensureDisplayLinkRunning()
        } else if displayLink?.isPaused == true {
            displayLink?.isPaused = false
        }
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        for (_, win) in overlays {
            win.close()
        }
        overlays.removeAll()
    }

    @objc private func onDisplayTick(_ link: CADisplayLink) {
        guard let renderer, let frameProvider else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let state = frameProvider(now)
        let cfg = state.config

        let elapsed = Float(now - startTime)
        let baseAngleRad = Float(cfg.general.activeBorder.angleDegrees * .pi / 180.0)
        let rotSpeedRad = Float(cfg.decoration.borderRotationSpeed * .pi / 180.0)
        let liveAngle = baseAngleRad + elapsed * rotSpeedRad

        let borderW = Float(cfg.general.borderSize)
        let cornerR = Float(cfg.decoration.rounding)
        let power = Float(cfg.decoration.roundingPower)
        let isSquare: Float = cfg.decoration.squareCorners ? 1.0 : 0.0
        let nativeR = Float(cfg.decoration.nativeWindowRounding)
        let spandrelCol = SIMD4<Float>(
            Float(state.themeBackground.r),
            Float(state.themeBackground.g),
            Float(state.themeBackground.b),
            1.0
        )

        let renderInactivePass = cfg.decoration.squareCorners || cfg.general.showInactiveBorder || cfg.decoration.dimInactive
        let hasAnyDecorations = (state.activeFrame != nil && (borderW > 0.05 || cfg.decoration.squareCorners))
            || (renderInactivePass && !state.inactiveFrames.isEmpty)

        let isRotatingBorder = abs(cfg.decoration.borderRotationSpeed) > 0.05 && state.activeFrame != nil && borderW > 0.05
        let wantsContinuousFrames = state.isAnimating || isRotatingBorder

        // Adapt displayLink refresh rate: 120 Hz during bezier window motion, 30 Hz if optional border spin is enabled
        if state.isAnimating && !isHighRateActive {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            isHighRateActive = true
        } else if !state.isAnimating && isRotatingBorder && isHighRateActive {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            isHighRateActive = false
        }

        guard needsRedraw || wantsContinuousFrames else {
            link.isPaused = true
            return
        }
        var didDropDrawable = false

        for (_, overlay) in overlays {
            var instances: [BorderInstanceGPU] = []
            let dispOrigin = overlay.quartzFrame.origin

            // Build local occluder list for inactive tiled windows on this display
            var localOccluders: [SIMD4<Float>] = []
            for occ in state.floatingOccluders where occ.intersects(overlay.quartzFrame) {
                let loc = occ.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                let pad = borderW + 1.0
                localOccluders.append(SIMD4<Float>(
                    Float(loc.midX),
                    Float(loc.midY),
                    Float(loc.width * 0.5 + CGFloat(pad)),
                    Float(loc.height * 0.5 + CGFloat(pad))
                ))
                if localOccluders.count == 8 { break }
            }

            // Build local occluder list for windows genuinely in front of the active window on this display
            var localActiveOccluders: [SIMD4<Float>] = []
            for occ in state.activeOccluders where occ.intersects(overlay.quartzFrame) {
                let loc = occ.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                let pad = borderW + 1.0
                localActiveOccluders.append(SIMD4<Float>(
                    Float(loc.midX),
                    Float(loc.midY),
                    Float(loc.width * 0.5 + CGFloat(pad)),
                    Float(loc.height * 0.5 + CGFloat(pad))
                ))
                if localActiveOccluders.count == 8 { break }
            }

            // 1. Inactive tiled windows: 90-degree spandrel caps + optional inactive border + optional dim_inactive
            if renderInactivePass {
                let inCol = Self.simdColor(cfg.general.inactiveBorder)
                let inWidth = cfg.general.showInactiveBorder ? max(1.0, borderW * 0.65) : 0.0
                let dimAlpha = cfg.decoration.dimInactive ? Float(cfg.decoration.dimStrength) : 0.0

                for rect in state.inactiveFrames where rect.intersects(overlay.quartzFrame) {
                    let localRect = rect.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                    instances.append(BorderInstanceGPU(
                        rectCenter: SIMD2<Float>(Float(localRect.midX), Float(localRect.midY)),
                        rectHalfSize: SIMD2<Float>(Float(localRect.width * 0.5), Float(localRect.height * 0.5)),
                        colorA: inCol,
                        colorB: inCol,
                        spandrelColor: spandrelCol,
                        borderWidth: inWidth,
                        cornerRadius: cornerR,
                        roundingPower: power,
                        angleRadians: baseAngleRad,
                        dimFillAlpha: dimAlpha,
                        squareCorners: isSquare,
                        nativeWindowRadius: nativeR,
                        zLayer: 0
                    ))
                }
            }

            // 2. Active window rotating dual-color gradient border + 90-degree spandrel caps
            if let activeRect = state.activeFrame, (borderW > 0.05 || cfg.decoration.squareCorners), activeRect.intersects(overlay.quartzFrame) {
                let localRect = activeRect.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                instances.append(BorderInstanceGPU(
                    rectCenter: SIMD2<Float>(Float(localRect.midX), Float(localRect.midY)),
                    rectHalfSize: SIMD2<Float>(Float(localRect.width * 0.5), Float(localRect.height * 0.5)),
                    colorA: Self.simdColor(cfg.general.activeBorder.primary),
                    colorB: Self.simdColor(cfg.general.activeBorder.secondary),
                    spandrelColor: spandrelCol,
                    borderWidth: borderW,
                    cornerRadius: cornerR,
                    roundingPower: power,
                    angleRadians: liveAngle,
                    dimFillAlpha: 0.0,
                    squareCorners: isSquare,
                    nativeWindowRadius: nativeR,
                    zLayer: 1
                ))
            }

            if instances.isEmpty {
                // Guarantee immediate hardware-level removal in WindowServer even during heavy Genie animations
                if overlay.alphaValue != 0.0 {
                    overlay.alphaValue = 0.0
                }
                let emptyUniforms = OverlayUniformsGPU(
                    viewportSize: SIMD2<Float>(Float(overlay.quartzFrame.width), Float(overlay.quartzFrame.height)),
                    occluderCount: 0,
                    activeOccluderCount: 0
                )
                _ = renderer.render(instances: [], uniforms: emptyUniforms, in: overlay.metalLayer)
                continue
            }

            var uniforms = OverlayUniformsGPU(
                viewportSize: SIMD2<Float>(Float(overlay.quartzFrame.width), Float(overlay.quartzFrame.height)),
                occluderCount: UInt32(localOccluders.count),
                activeOccluderCount: UInt32(localActiveOccluders.count)
            )
            if localOccluders.count > 0 { uniforms.occluder0 = localOccluders[0] }
            if localOccluders.count > 1 { uniforms.occluder1 = localOccluders[1] }
            if localOccluders.count > 2 { uniforms.occluder2 = localOccluders[2] }
            if localOccluders.count > 3 { uniforms.occluder3 = localOccluders[3] }
            if localOccluders.count > 4 { uniforms.occluder4 = localOccluders[4] }
            if localOccluders.count > 5 { uniforms.occluder5 = localOccluders[5] }
            if localOccluders.count > 6 { uniforms.occluder6 = localOccluders[6] }
            if localOccluders.count > 7 { uniforms.occluder7 = localOccluders[7] }

            if localActiveOccluders.count > 0 { uniforms.activeOccluder0 = localActiveOccluders[0] }
            if localActiveOccluders.count > 1 { uniforms.activeOccluder1 = localActiveOccluders[1] }
            if localActiveOccluders.count > 2 { uniforms.activeOccluder2 = localActiveOccluders[2] }
            if localActiveOccluders.count > 3 { uniforms.activeOccluder3 = localActiveOccluders[3] }
            if localActiveOccluders.count > 4 { uniforms.activeOccluder4 = localActiveOccluders[4] }
            if localActiveOccluders.count > 5 { uniforms.activeOccluder5 = localActiveOccluders[5] }
            if localActiveOccluders.count > 6 { uniforms.activeOccluder6 = localActiveOccluders[6] }
            if localActiveOccluders.count > 7 { uniforms.activeOccluder7 = localActiveOccluders[7] }

            let rendered = renderer.render(
                instances: instances,
                uniforms: uniforms,
                in: overlay.metalLayer
            )
            if rendered {
                if overlay.alphaValue < 1.0 {
                    overlay.alphaValue = 1.0
                }
            } else {
                didDropDrawable = true
            }
        }

        needsRedraw = didDropDrawable

        // Pause displayLink immediately once stationary so idle CPU & GPU drop to 0.0%
        if !didDropDrawable && (!wantsContinuousFrames || !hasAnyDecorations) {
            link.isPaused = true
        }
    }

    private static func simdColor(_ c: RGBAColor) -> SIMD4<Float> {
        SIMD4<Float>(Float(c.r), Float(c.g), Float(c.b), Float(c.a))
    }
}
