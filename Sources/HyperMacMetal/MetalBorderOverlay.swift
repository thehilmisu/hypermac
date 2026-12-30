import Foundation
import AppKit
import Metal
import QuartzCore
import simd
import HyperMacLang
import HyperMacCore

public struct BorderInstanceGPU {
    public var rectCenter: SIMD2<Float>   // In display-local points (top-left origin)
    public var rectHalfSize: SIMD2<Float> // Half width, half height in points
    public var colorA: SIMD4<Float>
    public var colorB: SIMD4<Float>
    public var borderWidth: Float
    public var cornerRadius: Float
    public var roundingPower: Float
    public var angleRadians: Float
    public var dimFillAlpha: Float
    public var pad0: Float = 0
    public var pad1: Float = 0
    public var pad2: Float = 0
}

public struct OverlayUniformsGPU {
    public var viewportSize: SIMD2<Float> // In points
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
        float borderWidth;
        float cornerRadius;
        float roundingPower;
        float angleRadians;
        float dimFillAlpha;
        float pad0;
        float pad1;
        float pad2;
    };

    struct OverlayUniforms {
        float2 viewportSize;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 localPoint;
        uint instanceId [[flat]];
    };

    // Exact/smooth generalized superellipse (squircle) rounded-box SDF
    static float sdSquircleBox(float2 p, float2 b, float r, float n) {
        float clampedR = min(r, min(b.x, b.y));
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
        out.instanceId = iid;
        return out;
    }

    fragment float4 borderFragment(
        VertexOut in [[stage_in]],
        constant BorderInstance *instances [[buffer(0)]]
    ) {
        BorderInstance inst = instances[in.instanceId];
        float power = clamp(inst.roundingPower, 2.0, 6.0);

        // Outer boundary of border sits flush outside/around the window edge
        float halfStroke = inst.borderWidth * 0.5;
        float2 ringHalfSize = inst.rectHalfSize + float2(halfStroke, halfStroke);
        float sdf = sdSquircleBox(in.localPoint, ringHalfSize, inst.cornerRadius + halfStroke, power);

        // Anti-aliased ring mask centered on sdf == 0 with thickness borderWidth
        float aa = fwidth(sdf) * 0.85;
        float ringDist = abs(sdf) - halfStroke;
        float borderMask = (inst.borderWidth > 0.05) ? (1.0 - smoothstep(-aa, aa, ringDist)) : 0.0;

        // Dual-color rotating directional/angular gradient across the window perimeter
        float2 dir = float2(cos(inst.angleRadians), sin(inst.angleRadians));
        float2 normPos = in.localPoint / max(inst.rectHalfSize, float2(1.0));
        float gradT = clamp(dot(normPos, dir) * 0.5 + 0.5, 0.0, 1.0);
        gradT = smoothstep(0.08, 0.92, gradT);
        float4 strokeColor = mix(inst.colorA, inst.colorB, gradT);

        // Optional dim_inactive interior fill
        float innerSdf = sdSquircleBox(in.localPoint, inst.rectHalfSize, inst.cornerRadius, power);
        float innerMask = (inst.dimFillAlpha > 0.001) ? (1.0 - smoothstep(-aa, aa, innerSdf)) : 0.0;

        float4 dimColor = float4(0.0, 0.0, 0.0, inst.dimFillAlpha * innerMask);
        float4 borderPremul = float4(strokeColor.rgb * strokeColor.a * borderMask, strokeColor.a * borderMask);
        float4 dimPremul = float4(0.0, 0.0, 0.0, dimColor.a * (1.0 - borderMask));

        return borderPremul + dimPremul;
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
            // Premultiplied alpha blending for crisp subpixel SDF edges over transparent desktop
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

    public func render(
        instances: [BorderInstanceGPU],
        viewportPoints: CGSize,
        in metalLayer: CAMetalLayer
    ) {
        guard let drawable = metalLayer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            if !instances.isEmpty {
                encoder.setRenderPipelineState(pipelineState)
                var uniforms = OverlayUniformsGPU(
                    viewportSize: SIMD2<Float>(Float(viewportPoints.width), Float(viewportPoints.height))
                )
                instances.withUnsafeBytes { rawPtr in
                    if let base = rawPtr.baseAddress {
                        encoder.setVertexBytes(base, length: rawPtr.count, index: 0)
                        encoder.setFragmentBytes(base, length: rawPtr.count, index: 0)
                    }
                }
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances.count)
            }
            encoder.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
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
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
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

/// Manages per-display 120 Hz ProMotion Metal border & dim overlays in lockstep with `WorkspaceManager.tickAnimations`.
public final class MetalOverlayCoordinator: NSObject {
    public let renderer: MetalBorderRenderer?
    private var overlays: [UInt32: DisplayMetalOverlayWindow] = [:]
    private var displayLink: CADisplayLink?
    private var startTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var lastRenderedWasEmpty = false

    public var frameProvider: ((TimeInterval) -> (
        activeFrame: CGRect?,
        inactiveFrames: [CGRect],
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
    }

    public func ensureDisplayLinkRunning() {
        guard displayLink == nil, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(onDisplayTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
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

        let hasAnyDecorations = (state.activeFrame != nil && borderW > 0.05)
            || ((cfg.general.showInactiveBorder || cfg.decoration.dimInactive) && !state.inactiveFrames.isEmpty)

        if !hasAnyDecorations && lastRenderedWasEmpty {
            return
        }

        for (_, overlay) in overlays {
            var instances: [BorderInstanceGPU] = []
            let dispOrigin = overlay.quartzFrame.origin

            // 1. Optional inactive borders & dim_inactive pass
            if cfg.general.showInactiveBorder || cfg.decoration.dimInactive {
                let inCol = Self.simdColor(cfg.general.inactiveBorder)
                let inWidth = cfg.general.showInactiveBorder ? max(1.0, borderW * 0.75) : 0.0
                let dimAlpha = cfg.decoration.dimInactive ? Float(cfg.decoration.dimStrength) : 0.0

                for rect in state.inactiveFrames where rect.intersects(overlay.quartzFrame) {
                    let localRect = rect.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                    instances.append(BorderInstanceGPU(
                        rectCenter: SIMD2<Float>(Float(localRect.midX), Float(localRect.midY)),
                        rectHalfSize: SIMD2<Float>(Float(localRect.width * 0.5), Float(localRect.height * 0.5)),
                        colorA: inCol,
                        colorB: inCol,
                        borderWidth: inWidth,
                        cornerRadius: cornerR,
                        roundingPower: power,
                        angleRadians: baseAngleRad,
                        dimFillAlpha: dimAlpha
                    ))
                }
            }

            // 2. Active window rotating dual-color gradient border
            if let activeRect = state.activeFrame, borderW > 0.05, activeRect.intersects(overlay.quartzFrame) {
                let localRect = activeRect.offsetBy(dx: -dispOrigin.x, dy: -dispOrigin.y)
                instances.append(BorderInstanceGPU(
                    rectCenter: SIMD2<Float>(Float(localRect.midX), Float(localRect.midY)),
                    rectHalfSize: SIMD2<Float>(Float(localRect.width * 0.5), Float(localRect.height * 0.5)),
                    colorA: Self.simdColor(cfg.general.activeBorder.primary),
                    colorB: Self.simdColor(cfg.general.activeBorder.secondary),
                    borderWidth: borderW,
                    cornerRadius: cornerR,
                    roundingPower: power,
                    angleRadians: liveAngle,
                    dimFillAlpha: 0.0
                ))
            }

            renderer.render(
                instances: instances,
                viewportPoints: overlay.quartzFrame.size,
                in: overlay.metalLayer
            )
        }

        lastRenderedWasEmpty = !hasAnyDecorations
    }

    private static func simdColor(_ c: RGBAColor) -> SIMD4<Float> {
        SIMD4<Float>(Float(c.r), Float(c.g), Float(c.b), Float(c.a))
    }
}
