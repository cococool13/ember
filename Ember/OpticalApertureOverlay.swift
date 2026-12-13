import AppKit
import CoreGraphics
import Metal
import QuartzCore
import simd

/// Compositing strategy for the optical veil overlay.
enum VeilCompositingMode: Int, Equatable, Sendable {
    /// True optical multiply veil backed by `CABackdropLayer` + `multiplyBlendMode`:
    /// pure `#000000` stays `#000000` while `#FFFFFF` multiplies to calibrated RGB gains.
    case multiplyBackdrop = 0
    /// Graceful dim-only fallback when `CABackdropLayer` is unavailable:
    /// premultiplied black source-over preserves `#000000` without fake milky warmth.
    case fallbackDimOnly = 1
}

/// 16-byte aligned Metal uniform block matching `OpticalVeilUniforms` in `OpticalVeil.metal` (192 bytes).
/// Contains no Swift tuples and no time-varying fields so stationary frames skip GPU redraws cleanly.
struct OpticalVeilUniforms: Equatable, Sendable {
    static let maxApertures = 8

    /// `(gainR, gainG, gainB, veilOpacity)`
    var gainsAndOpacity: SIMD4<Float>
    /// `(viewportWidthPts, viewportHeightPts, viewportScale, featherPixels)`
    var viewportAndFeather: SIMD4<Float>
    /// `(loupeCenterXPts, loupeCenterYPts, loupeRadiusPts, loupeStrength)` in local AppKit points
    var loupe: SIMD4<Float>
    /// `(apertureCount, cornerRadiusPts, mode, reserved)`
    var config: SIMD4<Float>
    /// Up to 8 simultaneous rounded-rect apertures encoded as `(originX, originY, width, height)` in local AppKit points.
    var aperture0: SIMD4<Float>
    var aperture1: SIMD4<Float>
    var aperture2: SIMD4<Float>
    var aperture3: SIMD4<Float>
    var aperture4: SIMD4<Float>
    var aperture5: SIMD4<Float>
    var aperture6: SIMD4<Float>
    var aperture7: SIMD4<Float>

    init(
        gainsAndOpacity: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0),
        viewportAndFeather: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1.5),
        loupe: SIMD4<Float> = .zero,
        config: SIMD4<Float> = SIMD4<Float>(0, 12, 0, 0),
        apertures: [CGRect] = []
    ) {
        self.gainsAndOpacity = gainsAndOpacity
        self.viewportAndFeather = viewportAndFeather
        self.loupe = loupe
        self.config = config
        self.aperture0 = .zero
        self.aperture1 = .zero
        self.aperture2 = .zero
        self.aperture3 = .zero
        self.aperture4 = .zero
        self.aperture5 = .zero
        self.aperture6 = .zero
        self.aperture7 = .zero
        setApertures(apertures)
    }

    var apertureCount: Int {
        min(Self.maxApertures, max(0, Int(config.x.rounded())))
    }

    mutating func setApertures(_ rects: [CGRect]) {
        let valid = ApertureMaskGeometry.largest(rects)
        let clampedCount = valid.count
        config.x = Float(clampedCount)

        func encode(_ index: Int) -> SIMD4<Float> {
            guard index < clampedCount else { return .zero }
            let r = valid[index]
            return SIMD4<Float>(
                Float(r.origin.x),
                Float(r.origin.y),
                Float(r.size.width),
                Float(r.size.height)
            )
        }

        aperture0 = encode(0)
        aperture1 = encode(1)
        aperture2 = encode(2)
        aperture3 = encode(3)
        aperture4 = encode(4)
        aperture5 = encode(5)
        aperture6 = encode(6)
        aperture7 = encode(7)
    }
}

/// Pure, immutable configuration describing the optical surround veil on a single display.
struct SurroundConfiguration: Equatable, Sendable {
    var target: DisplayEngine.Target
    var darkroom: Bool
    var primaries: DisplayPrimaries = .displayP3
    var useBradford: Bool = true
    var cornerRadius: CGFloat = 12.0
    var featherPixels: CGFloat = 1.5
    var compositingMode: VeilCompositingMode = .multiplyBackdrop

    /// Computes gamma-encoded optical gains matching `DisplayEngine` / hardware LUT transfer curves.
    func opticalGains() -> RGBGains {
        ColorScience.lutGains(
            kelvin: target.kelvin,
            dim: target.dim,
            darkroom: darkroom,
            darkroomMix: target.darkroomMix,
            primaries: primaries,
            useBradford: useBradford
        )
    }

    /// Builds a 16-byte aligned `OpticalVeilUniforms` snapshot for GPU rendering.
    func makeUniforms(
        viewportSize: CGSize,
        viewportScale: CGFloat,
        opacity: Float,
        apertures: [CGRect],
        loupeCenter: CGPoint? = nil,
        loupeRadius: CGFloat = 0,
        loupeStrength: Float = 0
    ) -> OpticalVeilUniforms {
        let gains = opticalGains()
        let clampedOpacity = min(1.0, max(0.0, opacity))
        let safeScale = Float(max(1.0, viewportScale))
        let safeWidth = Float(max(1.0, viewportSize.width))
        let safeHeight = Float(max(1.0, viewportSize.height))
        let safeFeather = Float(max(0.0, featherPixels))
        let clampedLoupeRadius = Float(max(0.0, loupeRadius))
        let clampedLoupeStrength = min(1.0, max(0.0, loupeStrength))
        let loupeVec: SIMD4<Float>
        if let center = loupeCenter, clampedLoupeRadius > 0.001, clampedLoupeStrength > 0.001 {
            loupeVec = SIMD4<Float>(
                Float(center.x),
                Float(center.y),
                clampedLoupeRadius,
                clampedLoupeStrength
            )
        } else {
            loupeVec = .zero
        }

        return OpticalVeilUniforms(
            gainsAndOpacity: SIMD4<Float>(
                Float(min(1.0, max(0.0, gains.r))),
                Float(min(1.0, max(0.0, gains.g))),
                Float(min(1.0, max(0.0, gains.b))),
                clampedOpacity
            ),
            viewportAndFeather: SIMD4<Float>(
                safeWidth,
                safeHeight,
                safeScale,
                safeFeather
            ),
            loupe: loupeVec,
            config: SIMD4<Float>(
                0,
                Float(max(0.0, cornerRadius)),
                Float(compositingMode.rawValue),
                0
            ),
            apertures: apertures
        )
    }
}

/// Critically damped analytical spring for smooth, zero-overshoot circular cursor Loupe
/// and optical veil transitions. Unconditionally stable for any positive `dt` and NaN-safe.
struct OpticalLoupeSpring: Equatable, Sendable {
    var current: Double
    var target: Double
    var velocity: Double
    var response: Double
    var settleTolerance: Double

    init(
        initial: Double = 0,
        target: Double? = nil,
        velocity: Double = 0,
        response: Double = 0.20,
        settleTolerance: Double = 0.001
    ) {
        let safeInitial = initial.isFinite ? initial : 0
        let rawTarget = target ?? safeInitial
        let safeTarget = rawTarget.isFinite ? rawTarget : safeInitial
        self.current = safeInitial
        self.target = safeTarget
        self.velocity = velocity.isFinite ? velocity : 0
        self.response = (response.isFinite && response > 0.001) ? response : 0.20
        self.settleTolerance = (settleTolerance.isFinite && settleTolerance > 0) ? settleTolerance : 0.001
    }

    var isSettled: Bool {
        abs(velocity) <= settleTolerance && abs(current - target) <= settleTolerance
    }

    mutating func setTarget(_ newTarget: Double, immediate: Bool = false) {
        guard newTarget.isFinite else { return }
        target = newTarget
        if immediate {
            current = newTarget
            velocity = 0
        }
    }

    mutating func step(dt: Double) {
        guard dt.isFinite, dt > 0 else { return }
        if !current.isFinite || !target.isFinite || !velocity.isFinite {
            let safeTarget = target.isFinite ? target : 0
            current = safeTarget
            target = safeTarget
            velocity = 0
            return
        }
        if isSettled {
            current = target
            velocity = 0
            return
        }
        let omega = (2.0 * .pi) / max(response, 0.001)
        let u = omega * dt
        if u > 40.0 {
            current = target
            velocity = 0
            return
        }
        let decay = exp(-u)
        let displacement = current - target
        let c2 = velocity + omega * displacement
        let nextDisplacement = (displacement + c2 * dt) * decay
        let nextVelocity = (velocity - omega * c2 * dt) * decay
        guard nextDisplacement.isFinite, nextVelocity.isFinite else {
            current = target
            velocity = 0
            return
        }
        current = target + nextDisplacement
        velocity = nextVelocity
        if isSettled {
            current = target
            velocity = 0
        }
    }
}

/// Pure geometry helper for True-Color Apertures: converts Quartz top-left window rects
/// into local screen-relative cutout rects, selects non-overlapping displays, and builds
/// cutout / hairline rim paths.
enum ApertureMaskGeometry {
    struct ScreenCandidate: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let holes: [CGRect]
        let containsCursor: Bool
    }

    /// The windows of `pid` that get a hole, as `CGWindowListCopyWindowInfo` lists them. Up to level 3: the tool palettes of a color
    /// app float there, and a tint on them is as wrong as one on the picture. Menus and panels above that aren't what is being worked on.
    static func windowRects(in windows: [[String: Any]], of pid: pid_t) -> [CGRect] {
        windows.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  (0 ... 3).contains(info[kCGWindowLayer as String] as? Int ?? 0),
                  info[kCGWindowAlpha as String] as? Double ?? 1.0 > 0.05,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 64,
                  rect.height >= 64
            else {
                return nil
            }
            return rect
        }
    }

    /// The largest ones first, and no more than the shader takes.
    static func largest(_ rects: [CGRect]) -> [CGRect] {
        Array(
            rects.filter { $0.width > 0 && $0.height > 0 }
                .sorted { $0.width * $0.height > $1.width * $1.height }
                .prefix(OpticalVeilUniforms.maxApertures)
        )
    }

    /// Converts Quartz window bounds (origin top-left of primary screen) into local
    /// coordinates of `screenFrame` (origin bottom-left of `screenFrame`).
    static func localApertureRects(
        quartzWindowRects: [CGRect],
        screenFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> [CGRect] {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return [] }
        let localBounds = CGRect(origin: .zero, size: screenFrame.size)
        var result: [CGRect] = []
        for qRect in quartzWindowRects {
            // Convert Quartz (top-left) -> AppKit global (bottom-left)
            let appKitRect = CGRect(
                x: qRect.origin.x,
                y: primaryScreenHeight - qRect.maxY,
                width: qRect.width,
                height: qRect.height
            )
            let local = CGRect(
                x: appKitRect.origin.x - screenFrame.origin.x,
                y: appKitRect.origin.y - screenFrame.origin.y,
                width: appKitRect.width,
                height: appKitRect.height
            )
            let clipped = local.intersection(localBounds)
            if !clipped.isNull, clipped.width >= 32, clipped.height >= 32 {
                result.append(clipped)
            }
        }
        return result
    }

    /// Resolves which displays should mount an optical veil so multi-display setups
    /// never double-tint monitors whose hardware LUT is already active.
    static func targetDisplayIDs(
        candidates: [ScreenCandidate],
        requestedDisplayIDs: Set<CGDirectDisplayID>,
        hasApertureApp: Bool,
        loupeActive: Bool,
        mainDisplayID: CGDirectDisplayID?
    ) -> Set<CGDirectDisplayID> {
        guard !candidates.isEmpty else { return [] }

        // Their gamma tables are in true color already. Without a veil, a display where the color app has no window at the moment
        // would go back to daylight.
        if !requestedDisplayIDs.isEmpty {
            return Set(candidates.map(\.displayID)).intersection(requestedDisplayIDs)
        }

        if hasApertureApp {
            let withHoles = Set(candidates.compactMap { $0.holes.isEmpty ? nil : $0.displayID })
            if !withHoles.isEmpty {
                return withHoles
            }
            if loupeActive {
                if let cursorScreen = candidates.first(where: \.containsCursor) {
                    return [cursorScreen.displayID]
                }
                if let mainDisplayID, candidates.contains(where: { $0.displayID == mainDisplayID }) {
                    return [mainDisplayID]
                }
                return [candidates[0].displayID]
            }
            return []
        }

        // Empty `requestedDisplayIDs` with `apertureAppPID == nil`: target the active/main screen only.
        if let cursorScreen = candidates.first(where: \.containsCursor) {
            return [cursorScreen.displayID]
        }
        if let mainDisplayID, candidates.contains(where: { $0.displayID == mainDisplayID }) {
            return [mainDisplayID]
        }
        return [candidates[0].displayID]
    }

    /// Builds an even-odd CGPath covering `bounds` minus all `apertures` (with rounded corners).
    static func buildMaskPath(bounds: CGRect, apertures: [CGRect], cornerRadius: CGFloat = 10) -> CGPath {
        let path = CGMutablePath()
        path.addRect(bounds)
        for hole in apertures {
            let r = min(cornerRadius, min(hole.width, hole.height) * 0.25)
            path.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
        }
        return path
    }

    /// Builds a crisp normal-blend hairline outline around rounded-rect apertures and optional circular Loupe.
    static func buildRimPath(
        apertures: [CGRect],
        cornerRadius: CGFloat = 12,
        loupeCenter: CGPoint? = nil,
        loupeRadius: CGFloat = 0
    ) -> CGPath {
        let path = CGMutablePath()
        for hole in apertures.prefix(OpticalVeilUniforms.maxApertures) where hole.width > 1 && hole.height > 1 {
            let r = min(cornerRadius, min(hole.width, hole.height) * 0.5)
            path.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
        }
        if let center = loupeCenter, loupeRadius > 1.0 {
            let rect = CGRect(
                x: center.x - loupeRadius,
                y: center.y - loupeRadius,
                width: loupeRadius * 2,
                height: loupeRadius * 2
            )
            path.addEllipse(in: rect)
        }
        return path
    }
}

/// Pure Metal renderer for `OpticalVeil.metal` (drawable + synchronous offscreen texture rendering).
final class OpticalVeilRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState
    let pixelFormat: MTLPixelFormat

    init?(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) {
        guard let device,
              let commandQueue = device.makeCommandQueue()
        else {
            return nil
        }
        let bundle = Bundle(for: OpticalVeilRenderer.self)
        let library = (try? device.makeDefaultLibrary(bundle: bundle)) ?? device.makeDefaultLibrary()
        guard let library,
              let vertexFunction = library.makeFunction(name: "opticalVeilVertex"),
              let fragmentFunction = library.makeFunction(name: "opticalVeilFragment")
        else {
            return nil
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Ember.OpticalVeilPipeline"
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        descriptor.colorAttachments[0].isBlendingEnabled = false

        guard let pipelineState = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipelineState
        self.pixelFormat = pixelFormat
    }

    @discardableResult
    func render(uniforms: OpticalVeilUniforms, to drawable: CAMetalDrawable) -> Bool {
        autoreleasepool {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                return false
            }
            var uniformCopy = uniforms
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniformCopy, length: MemoryLayout<OpticalVeilUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()
            return true
        }
    }

    func makeOffscreenTexture(width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        return device.makeTexture(descriptor: desc)
    }

    @discardableResult
    func renderOffscreen(uniforms: OpticalVeilUniforms, into texture: MTLTexture) -> Bool {
        autoreleasepool {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                return false
            }
            var uniformCopy = uniforms
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniformCopy, length: MemoryLayout<OpticalVeilUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            if texture.storageMode == .managed, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.synchronize(resource: texture)
                blit.endEncoding()
            }

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            return commandBuffer.status == .completed
        }
    }

    func renderOffscreen(uniforms: OpticalVeilUniforms, width: Int, height: Int) -> MTLTexture? {
        guard let texture = makeOffscreenTexture(width: width, height: height) else { return nil }
        guard renderOffscreen(uniforms: uniforms, into: texture) else { return nil }
        return texture
    }
}

/// Click-through GPU-composited True-Color Optical Veil & Cursor Loupe overlay.
/// Uses `CABackdropLayer` + `CAMetalLayer` (`multiplyBlendMode`) so surrounding desktop white
/// multiplies cleanly to calibrated Bradford/Darkroom RGB gains while `#000000` stays pure black
/// and color-critical aperture windows + optional cursor Loupe remain 100% untouched true color.
@MainActor
final class OpticalApertureOverlay {
    static let shared = OpticalApertureOverlay()

    private struct RimKey: Equatable {
        var holes: [CGRect]
        var loupeX: Int
        var loupeY: Int
        var loupeRadius: Int
        var accentActive: Bool
        var opacityBucket: Int
    }

    private final class DisplaySurface {
        let displayID: CGDirectDisplayID
        let window: NSWindow
        let backdropLayer: CALayer?
        let metalLayer: CAMetalLayer
        let rimLayer: CAShapeLayer
        let compositingMode: VeilCompositingMode
        var primaries: DisplayPrimaries
        var frame: CGRect
        var backingScale: CGFloat
        var holes: [CGRect] = []
        var opacitySpring: OpticalLoupeSpring
        var loupeRadiusSpring: OpticalLoupeSpring
        var loupeXSpring: OpticalLoupeSpring
        var loupeYSpring: OpticalLoupeSpring
        var lastUniforms: OpticalVeilUniforms?
        var lastRimKey: RimKey?

        init(
            displayID: CGDirectDisplayID,
            window: NSWindow,
            backdropLayer: CALayer?,
            metalLayer: CAMetalLayer,
            rimLayer: CAShapeLayer,
            compositingMode: VeilCompositingMode,
            primaries: DisplayPrimaries,
            frame: CGRect,
            backingScale: CGFloat
        ) {
            self.displayID = displayID
            self.window = window
            self.backdropLayer = backdropLayer
            self.metalLayer = metalLayer
            self.rimLayer = rimLayer
            self.compositingMode = compositingMode
            self.primaries = primaries
            self.frame = frame
            self.backingScale = backingScale
            self.opacitySpring = OpticalLoupeSpring(initial: 0, target: 0, response: 0.22, settleTolerance: 0.001)
            self.loupeRadiusSpring = OpticalLoupeSpring(initial: 0, target: 0, response: 0.18, settleTolerance: 0.001)
            self.loupeXSpring = OpticalLoupeSpring(initial: 0, target: 0, response: 0.10, settleTolerance: 0.001)
            self.loupeYSpring = OpticalLoupeSpring(initial: 0, target: 0, response: 0.10, settleTolerance: 0.001)
        }

        var hasActiveAnimation: Bool {
            !opacitySpring.isSettled
                || !loupeRadiusSpring.isSettled
                || (loupeRadiusSpring.current > 0.01 && (!loupeXSpring.isSettled || !loupeYSpring.isSettled))
        }
    }

    private static var isRunningTests: Bool {
        AppModel.isRunningTests || NSClassFromString("XCTestCase") != nil
    }

    static var isBackdropLayerAvailable: Bool {
        NSClassFromString("CABackdropLayer") as? CALayer.Type != nil
    }

    private var surfaces: [CGDirectDisplayID: DisplaySurface] = [:]
    private var renderer: OpticalVeilRenderer?
    private var frameClock: FrameClock?
    private var pendingFadeOutWork: DispatchWorkItem?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var lastDragRefreshTimestamp: CFTimeInterval = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var globalDragMonitor: Any?
    private var localDragMonitor: Any?
    private var globalMoveMonitor: Any?
    private var localMoveMonitor: Any?

    private var lastActive = false
    private var lastApertureAppPID: pid_t?
    /// The look of the veil while it is up, and on its way out.
    private(set) var lastTarget: DisplayEngine.Target = .neutral
    private(set) var lastDarkroom = false
    private var lastDisplayIDs: Set<CGDirectDisplayID> = []
    private(set) var lastLoupeActive = false
    /// Nil while the loupe follows the pointer.
    private(set) var lastExplicitLoupePoint: CGPoint?
    private var loupeRadiusPoints: CGFloat = 132.0

    private init() {}

    func update(
        active: Bool,
        apertureAppPID: pid_t?,
        target: DisplayEngine.Target,
        darkroom: Bool,
        displayIDs: Set<CGDirectDisplayID> = [],
        loupeActive: Bool = false,
        loupePoint: CGPoint? = nil
    ) {
        let shouldVeil = (active || loupeActive) && (!DisplayEngine.isNeutral(target) || darkroom || target.darkroomMix >= 0.004)
        lastActive = active && shouldVeil
        lastApertureAppPID = apertureAppPID
        lastDisplayIDs = displayIDs
        lastLoupeActive = loupeActive && shouldVeil
        lastExplicitLoupePoint = loupePoint
        if shouldVeil {
            pendingFadeOutWork?.cancel()
            pendingFadeOutWork = nil
            // A veil that has to go fades out in the look it has. In the new one, which is neutral, it would be gone with the next
            // frame, and the screen would flash white before the gamma table has caught up.
            lastTarget = target
            lastDarkroom = darkroom
        }

        guard !Self.isRunningTests else { return }

        guard shouldVeil else {
            beginFadeOutOrTearDown()
            return
        }

        let screens = NSScreen.screens
        guard let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? screens.first?.frame.height
        else {
            hideAll()
            return
        }

        let quartzRects = apertureAppPID.map { Self.visibleWindowRects(for: $0) } ?? []
        let globalCursor = loupePoint ?? NSEvent.mouseLocation
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        let mainDisplayID = NSScreen.main?.deviceDescription[screenNumberKey] as? CGDirectDisplayID

        var screenByID: [CGDirectDisplayID: NSScreen] = [:]
        var holesByID: [CGDirectDisplayID: [CGRect]] = [:]
        var candidates: [ApertureMaskGeometry.ScreenCandidate] = []
        candidates.reserveCapacity(screens.count)

        for screen in screens {
            guard let displayID = screen.deviceDescription[screenNumberKey] as? CGDirectDisplayID else {
                continue
            }
            screenByID[displayID] = screen
            let holes = quartzRects.isEmpty
                ? []
                : ApertureMaskGeometry.largest(ApertureMaskGeometry.localApertureRects(
                    quartzWindowRects: quartzRects,
                    screenFrame: screen.frame,
                    primaryScreenHeight: primaryHeight
                ))
            holesByID[displayID] = holes
            candidates.append(ApertureMaskGeometry.ScreenCandidate(
                displayID: displayID,
                frame: screen.frame,
                holes: holes,
                containsCursor: screen.frame.contains(globalCursor)
            ))
        }

        let activeIDs = ApertureMaskGeometry.targetDisplayIDs(
            candidates: candidates,
            requestedDisplayIDs: displayIDs,
            hasApertureApp: apertureAppPID != nil,
            loupeActive: loupeActive,
            mainDisplayID: mainDisplayID
        )

        guard !activeIDs.isEmpty else {
            beginFadeOutOrTearDown()
            return
        }

        guard let activeRenderer = ensureRenderer() else {
            hideAll()
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        for displayID in activeIDs {
            guard let screen = screenByID[displayID] else { continue }
            let surface = ensureSurface(for: displayID, screen: screen, renderer: activeRenderer)
            syncGeometry(of: surface, with: screen)
            surface.holes = holesByID[displayID] ?? []
            surface.opacitySpring.setTarget(1.0, immediate: reduceMotion)

            if loupeActive, screen.frame.contains(globalCursor) {
                let localCursor = CGPoint(
                    x: globalCursor.x - screen.frame.origin.x,
                    y: globalCursor.y - screen.frame.origin.y
                )
                let wasClosed = surface.loupeRadiusSpring.current <= 0.5 && surface.loupeRadiusSpring.target <= 0.5
                surface.loupeXSpring.setTarget(Double(localCursor.x), immediate: reduceMotion || wasClosed)
                surface.loupeYSpring.setTarget(Double(localCursor.y), immediate: reduceMotion || wasClosed)
                surface.loupeRadiusSpring.setTarget(Double(loupeRadiusPoints), immediate: reduceMotion)
            } else {
                surface.loupeRadiusSpring.setTarget(0.0, immediate: reduceMotion)
            }

            if !surface.window.isVisible {
                surface.window.alphaValue = 1.0
                surface.window.orderFrontRegardless()
            }
            renderIfNeeded(surface: surface, renderer: activeRenderer)
        }

        // Fade out any previously mounted surface that is no longer targeted.
        for (id, surface) in surfaces where !activeIDs.contains(id) {
            surface.opacitySpring.setTarget(0.0, immediate: reduceMotion)
            surface.loupeRadiusSpring.setTarget(0.0, immediate: reduceMotion)
            if surface.opacitySpring.isSettled && surface.opacitySpring.current <= 0.001 {
                removeSurface(for: id)
            } else {
                renderIfNeeded(surface: surface, renderer: activeRenderer)
            }
        }

        updateMonitors(active: !surfaces.isEmpty, trackMouseMotion: loupeActive)
        syncAnimationClock()
    }

    func hideAll() {
        pendingFadeOutWork?.cancel()
        pendingFadeOutWork = nil
        stopAnimationClock()
        removeAllMonitors()
        for id in Array(surfaces.keys) {
            removeSurface(for: id)
        }
        surfaces.removeAll()
        renderer = nil
        lastActive = false
        lastLoupeActive = false
    }

    // MARK: - Private Lifecycle

    private func beginFadeOutOrTearDown() {
        guard !surfaces.isEmpty else {
            hideAll()
            return
        }
        // Occluded or lock-screen surfaces are invisible and `nextDrawable()` can block main; remove immediately.
        guard surfaces.values.contains(where: { $0.window.occlusionState.contains(.visible) }) else {
            hideAll()
            return
        }
        updateMonitors(active: false, trackMouseMotion: false)
        guard pendingFadeOutWork == nil else { return }
        // Delay veil fade-out until DisplayEngine `.peek` LUT warming finishes so true-color cuts don't flash 3.6× bright.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFadeOutWork = nil
            guard !self.surfaces.isEmpty else {
                self.hideAll()
                return
            }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.hideAll()
                return
            }
            for surface in self.surfaces.values {
                surface.opacitySpring.setTarget(0.0, immediate: false)
                surface.loupeRadiusSpring.setTarget(0.0, immediate: false)
            }
            self.syncAnimationClock()
        }
        pendingFadeOutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DisplayEngine.TransitionStyle.peek.duration, execute: work)
    }

    private func ensureRenderer() -> OpticalVeilRenderer? {
        if let existing = renderer {
            return existing
        }
        let created = OpticalVeilRenderer()
        renderer = created
        return created
    }

    private func ensureSurface(
        for displayID: CGDirectDisplayID,
        screen: NSScreen,
        renderer: OpticalVeilRenderer
    ) -> DisplaySurface {
        if let existing = surfaces[displayID] {
            return existing
        }

        let frame = screen.frame
        let scale = max(1.0, screen.backingScaleFactor)
        let localBounds = CGRect(origin: .zero, size: frame.size)

        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        let rootView = NSView(frame: localBounds)
        rootView.wantsLayer = true
        let rootLayer = CALayer()
        rootLayer.frame = localBounds
        rootLayer.isOpaque = false
        rootLayer.backgroundColor = nil
        rootLayer.allowsGroupOpacity = false
        rootView.layer = rootLayer

        let backdropLayer = Self.makeBackdropLayer(frame: localBounds)
        let compositingMode: VeilCompositingMode = backdropLayer != nil ? .multiplyBackdrop : .fallbackDimOnly
        if let backdropLayer {
            rootLayer.addSublayer(backdropLayer)
        }

        let metalLayer = CAMetalLayer()
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        // These are factors for the display's own channels, not colors. Matched to its profile they would come out as others.
        metalLayer.colorspace = nil
        metalLayer.framebufferOnly = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.presentsWithTransaction = false
        metalLayer.isOpaque = false
        metalLayer.contentsScale = scale
        metalLayer.frame = localBounds
        metalLayer.drawableSize = CGSize(
            width: max(1, (frame.width * scale).rounded()),
            height: max(1, (frame.height * scale).rounded())
        )
        if compositingMode == .multiplyBackdrop {
            metalLayer.compositingFilter = "multiplyBlendMode"
        }
        rootLayer.addSublayer(metalLayer)

        let rimLayer = CAShapeLayer()
        rimLayer.frame = localBounds
        rimLayer.contentsScale = scale
        rimLayer.fillColor = nil
        rimLayer.lineWidth = 1.0
        rimLayer.isOpaque = false
        rootLayer.addSublayer(rimLayer)

        window.contentView = rootView

        let surface = DisplaySurface(
            displayID: displayID,
            window: window,
            backdropLayer: backdropLayer,
            metalLayer: metalLayer,
            rimLayer: rimLayer,
            compositingMode: compositingMode,
            primaries: DisplayPrimaries.fromDisplay(displayID),
            frame: frame,
            backingScale: scale
        )
        surfaces[displayID] = surface
        return surface
    }

    private func syncGeometry(of surface: DisplaySurface, with screen: NSScreen) {
        let frame = screen.frame
        let scale = max(1.0, screen.backingScaleFactor)
        guard surface.frame != frame || abs(surface.backingScale - scale) > 0.01 else { return }

        surface.frame = frame
        surface.backingScale = scale
        surface.primaries = DisplayPrimaries.fromDisplay(surface.displayID)
        surface.lastUniforms = nil
        surface.lastRimKey = nil

        let localBounds = CGRect(origin: .zero, size: frame.size)
        if surface.window.frame != frame {
            surface.window.setFrame(frame, display: false)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.window.contentView?.frame = localBounds
        surface.window.contentView?.layer?.frame = localBounds
        surface.backdropLayer?.frame = localBounds
        surface.metalLayer.frame = localBounds
        surface.metalLayer.contentsScale = scale
        surface.metalLayer.drawableSize = CGSize(
            width: max(1, (frame.width * scale).rounded()),
            height: max(1, (frame.height * scale).rounded())
        )
        surface.rimLayer.frame = localBounds
        surface.rimLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func removeSurface(for displayID: CGDirectDisplayID) {
        guard let surface = surfaces.removeValue(forKey: displayID) else { return }
        surface.metalLayer.removeFromSuperlayer()
        surface.backdropLayer?.removeFromSuperlayer()
        surface.rimLayer.removeFromSuperlayer()
        surface.window.contentView = nil
        surface.window.orderOut(nil)
    }

    private func renderIfNeeded(surface: DisplaySurface, renderer: OpticalVeilRenderer) {
        let configuration = SurroundConfiguration(
            target: lastTarget,
            darkroom: lastDarkroom,
            primaries: surface.primaries,
            useBradford: true,
            cornerRadius: 12.0,
            featherPixels: 1.5,
            compositingMode: surface.compositingMode
        )

        let opacity = Float(min(1.0, max(0.0, surface.opacitySpring.current)))
        let loupeRadius = CGFloat(max(0.0, surface.loupeRadiusSpring.current))
        let loupeCenter: CGPoint? = loupeRadius > 0.5
            ? CGPoint(x: surface.loupeXSpring.current, y: surface.loupeYSpring.current)
            : nil
        let loupeStrength: Float = loupeRadius > 0.5 ? 1.0 : 0.0

        let uniforms = configuration.makeUniforms(
            viewportSize: surface.frame.size,
            viewportScale: surface.backingScale,
            opacity: opacity,
            apertures: surface.holes,
            loupeCenter: loupeCenter,
            loupeRadius: loupeRadius,
            loupeStrength: loupeStrength
        )

        if surface.lastUniforms != uniforms, surface.window.occlusionState.contains(.visible) {
            // Skip occluded/lock-screen surfaces so `nextDrawable()` never stalls the main thread.
            if let drawable = surface.metalLayer.nextDrawable(),
               renderer.render(uniforms: uniforms, to: drawable)
            {
                surface.lastUniforms = uniforms
            }
        }

        let rimKey = RimKey(
            holes: surface.holes,
            loupeX: Int((loupeCenter?.x ?? 0).rounded()),
            loupeY: Int((loupeCenter?.y ?? 0).rounded()),
            loupeRadius: Int(loupeRadius.rounded()),
            accentActive: lastDarkroom || lastTarget.darkroomMix > 0.5 || loupeRadius > 0.5,
            opacityBucket: Int((opacity * 50).rounded())
        )
        if surface.lastRimKey != rimKey {
            surface.lastRimKey = rimKey
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if opacity <= 0.01 || (surface.holes.isEmpty && loupeRadius <= 1.0) {
                surface.rimLayer.path = nil
                surface.rimLayer.strokeColor = nil
            } else {
                surface.rimLayer.path = ApertureMaskGeometry.buildRimPath(
                    apertures: surface.holes,
                    cornerRadius: configuration.cornerRadius,
                    loupeCenter: loupeCenter,
                    loupeRadius: loupeRadius
                )
                // Coal steel `#3E342D` for standard apertures, subtle Ember `#CC6437` for Darkroom / active Loupe.
                let alpha = CGFloat(opacity)
                if rimKey.accentActive {
                    surface.rimLayer.strokeColor = NSColor(
                        srgbRed: 204.0 / 255.0,
                        green: 100.0 / 255.0,
                        blue: 55.0 / 255.0,
                        alpha: 0.56 * alpha
                    ).cgColor
                } else {
                    surface.rimLayer.strokeColor = NSColor(
                        srgbRed: 62.0 / 255.0,
                        green: 52.0 / 255.0,
                        blue: 45.0 / 255.0,
                        alpha: 0.78 * alpha
                    ).cgColor
                }
            }
            CATransaction.commit()
        }
    }

    // MARK: - Zero-Idle Animation Clock

    private func syncAnimationClock() {
        let needsAnimation = surfaces.values.contains(where: \.hasActiveAnimation)
        if needsAnimation {
            guard frameClock == nil else { return }
            lastFrameTimestamp = CACurrentMediaTime()
            frameClock = FrameClock { [weak self] in
                guard let self else { return false }
                return self.stepAnimationFrame()
            }
        } else {
            stopAnimationClock()
            tearDownIfEmpty()
        }
    }

    private func stepAnimationFrame() -> Bool {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(1.0 / 240.0, now - lastFrameTimestamp))
        lastFrameTimestamp = now

        guard let activeRenderer = renderer else {
            stopAnimationClock()
            return false
        }

        var settledRemovedIDs: [CGDirectDisplayID] = []
        var anyMoving = false

        for (id, surface) in surfaces {
            surface.opacitySpring.step(dt: dt)
            surface.loupeRadiusSpring.step(dt: dt)
            surface.loupeXSpring.step(dt: dt)
            surface.loupeYSpring.step(dt: dt)

            if surface.opacitySpring.isSettled && surface.opacitySpring.current <= 0.001 {
                settledRemovedIDs.append(id)
                continue
            }

            renderIfNeeded(surface: surface, renderer: activeRenderer)
            if surface.hasActiveAnimation {
                anyMoving = true
            }
        }

        for id in settledRemovedIDs {
            removeSurface(for: id)
        }

        if surfaces.isEmpty {
            hideAll()
            return false
        }

        if !anyMoving {
            frameClock = nil
        }
        return anyMoving
    }

    private func stopAnimationClock() {
        frameClock?.stop()
        frameClock = nil
    }

    private func tearDownIfEmpty() {
        guard surfaces.isEmpty else { return }
        removeAllMonitors()
        renderer = nil
    }

    // MARK: - Event-Driven Tracking (Zero Polling)

    /// Everything that moves the pointer. While a button is down there is no `mouseMoved`, only the drag of that button.
    static let pointerEvents: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    private func updateMonitors(active: Bool, trackMouseMotion: Bool) {
        guard !Self.isRunningTests else { return }
        if !active {
            removeAllMonitors()
            return
        }

        if workspaceObservers.isEmpty {
            let wsCenter = NSWorkspace.shared.notificationCenter
            let appSwitch = wsCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromSystemEvent()
                }
            }
            let spaceSwitch = wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromSystemEvent()
                }
            }
            workspaceObservers = [appSwitch, spaceSwitch]
        }

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromSystemEvent()
                }
            }
        }

        if globalDragMonitor == nil {
            globalDragMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDragged, .leftMouseUp]
            ) { [weak self] event in
                let isMouseUp = event.type == .leftMouseUp
                Task { @MainActor [weak self] in
                    self?.handleWindowDragEvent(isMouseUp: isMouseUp)
                }
            }
        }

        if localDragMonitor == nil {
            localDragMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDragged, .leftMouseUp]
            ) { [weak self] event in
                let isMouseUp = event.type == .leftMouseUp
                Task { @MainActor [weak self] in
                    self?.handleWindowDragEvent(isMouseUp: isMouseUp)
                }
                return event
            }
        }

        if trackMouseMotion {
            if globalMoveMonitor == nil {
                globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.pointerEvents) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.handleCursorMovedForLoupe()
                    }
                }
            }
            if localMoveMonitor == nil {
                localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.pointerEvents) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleCursorMovedForLoupe()
                    }
                    return event
                }
            }
        } else {
            removeMouseMotionMonitors()
        }
    }

    private func removeMouseMotionMonitors() {
        if let monitor = globalMoveMonitor {
            NSEvent.removeMonitor(monitor)
            globalMoveMonitor = nil
        }
        if let monitor = localMoveMonitor {
            NSEvent.removeMonitor(monitor)
            localMoveMonitor = nil
        }
    }

    private func removeAllMonitors() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        if let token = screenObserver {
            NotificationCenter.default.removeObserver(token)
            screenObserver = nil
        }
        if let monitor = globalDragMonitor {
            NSEvent.removeMonitor(monitor)
            globalDragMonitor = nil
        }
        if let monitor = localDragMonitor {
            NSEvent.removeMonitor(monitor)
            localDragMonitor = nil
        }
        removeMouseMotionMonitors()
    }

    private func refreshFromSystemEvent() {
        guard lastActive || lastLoupeActive else { return }
        update(
            active: lastActive,
            apertureAppPID: lastApertureAppPID,
            target: lastTarget,
            darkroom: lastDarkroom,
            displayIDs: lastDisplayIDs,
            loupeActive: lastLoupeActive,
            loupePoint: lastExplicitLoupePoint
        )
    }

    private func handleWindowDragEvent(isMouseUp: Bool) {
        guard lastActive, lastApertureAppPID != nil else { return }
        let now = CACurrentMediaTime()
        if !isMouseUp, now - lastDragRefreshTimestamp < (1.0 / 60.0) {
            return
        }
        lastDragRefreshTimestamp = now
        refreshFromSystemEvent()
    }

    private func handleCursorMovedForLoupe() {
        guard lastLoupeActive, lastExplicitLoupePoint == nil, !surfaces.isEmpty else { return }
        let globalCursor = NSEvent.mouseLocation
        if lastDisplayIDs.isEmpty,
           lastApertureAppPID == nil,
           !surfaces.values.contains(where: { $0.frame.contains(globalCursor) })
        {
            refreshFromSystemEvent()
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        for surface in surfaces.values {
            if surface.frame.contains(globalCursor) {
                let local = CGPoint(
                    x: globalCursor.x - surface.frame.origin.x,
                    y: globalCursor.y - surface.frame.origin.y
                )
                let wasClosed = surface.loupeRadiusSpring.current <= 0.5 && surface.loupeRadiusSpring.target <= 0.5
                surface.loupeXSpring.setTarget(Double(local.x), immediate: reduceMotion || wasClosed)
                surface.loupeYSpring.setTarget(Double(local.y), immediate: reduceMotion || wasClosed)
                surface.loupeRadiusSpring.setTarget(Double(loupeRadiusPoints), immediate: reduceMotion)
            } else {
                surface.loupeRadiusSpring.setTarget(0.0, immediate: reduceMotion)
            }
            if reduceMotion, let activeRenderer = renderer {
                renderIfNeeded(surface: surface, renderer: activeRenderer)
            }
        }
        syncAnimationClock()
    }

    // MARK: - Backdrop Layer & Window Queries

    static func makeBackdropLayer(frame: CGRect) -> CALayer? {
        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type else {
            return nil
        }
        let backdrop = backdropClass.init()
        backdrop.frame = frame
        backdrop.isOpaque = false
        if backdrop.responds(to: Selector(("setWindowServerAware:"))) {
            backdrop.setValue(true, forKey: "windowServerAware")
        }
        if backdrop.responds(to: Selector(("setScale:"))) {
            backdrop.setValue(1.0, forKey: "scale")
        }
        if backdrop.responds(to: Selector(("setReducesCaptureBitDepth:"))) {
            backdrop.setValue(false, forKey: "reducesCaptureBitDepth")
        }
        return backdrop
    }

    private static func visibleWindowRects(for pid: pid_t) -> [CGRect] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return ApertureMaskGeometry.windowRects(in: windows as? [[String: Any]] ?? [], of: pid)
    }
}
