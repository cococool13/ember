import AppKit
import Metal
import QuartzCore
import simd

/// Display notch metrics in top-left local screen points for sculpting the EDR perimeter halo.
struct DawnBoostNotchMetrics: Equatable, Sendable {
    var inset: CGFloat
    var width: CGFloat
    var centerX: CGFloat

    static let none = DawnBoostNotchMetrics(inset: 0, width: 0, centerX: 0)
}

/// 16-byte aligned Metal uniform block matching `DawnBoostHaloUniforms` in `DawnBoostHalo.metal` (48 bytes).
/// Static geometry only — no breathing clock field.
struct DawnBoostHaloUniforms: Equatable, Sendable {
    /// `(emissionR, emissionG, emissionB, opacity)` in extended linear Display P3 (>1.0 for EDR)
    var emissionAndOpacity: SIMD4<Float>
    /// `(viewportWidthPts, viewportHeightPts, haloThicknessPts, menuBarInsetPts)`
    var geometry: SIMD4<Float>
    /// `(notchInsetPts, notchWidthPts, notchCenterXPts, skyBias)`
    var notchAndSky: SIMD4<Float>

    init(
        emissionAndOpacity: SIMD4<Float> = .zero,
        geometry: SIMD4<Float> = SIMD4<Float>(1, 1, 16, 0),
        notchAndSky: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1)
    ) {
        self.emissionAndOpacity = emissionAndOpacity
        self.geometry = geometry
        self.notchAndSky = notchAndSky
    }
}

/// Pure EDR phototherapy math for Morning Dawn Boost on Apple Silicon XDR displays.
enum DawnBoostMath {
    /// Computes the extended-linear Display P3 RGB emission values (>1.0) for a calibrated
    /// 480 nm melanopic-enriched morning cyan-white boost, capped safely within the panel's
    /// live EDR headroom and comfortable viewing range.
    static func edrEmissionRGB(intensity: Double, maxHeadroom: Double) -> (r: Float, g: Float, b: Float) {
        let clampedIntensity = min(1.0, max(0.0, intensity))
        guard clampedIntensity > 0.01, maxHeadroom > 1.05 else {
            return (0, 0, 0)
        }
        // Cap boost comfortably at 2.4× SDR white (~1,200 nits on XDR) so it feels like
        // crisp morning daylight rather than harsh glare.
        let effectivePeak = min(2.4, max(1.0, maxHeadroom * 0.72))
        let gain = 1.0 + (effectivePeak - 1.0) * clampedIntensity
        // Cyan-white spectral bias (~7200K / 480 nm melanopic peak)
        return (
            r: Float(0.84 * gain),
            g: Float(0.96 * gain),
            b: Float(1.00 * gain)
        )
    }

    /// Ambient perimeter halo width in points, subtle enough never to obscure menus or content.
    static func haloThickness(for screenSize: CGSize) -> CGFloat {
        min(28.0, max(12.0, min(screenSize.width, screenSize.height) * 0.014))
    }

    /// Thermal and Low Power throttle multiplier for EDR halo emission.
    /// Returns `0.0` at `.critical` or Low Power Mode, `0.5` at `.serious`, `1.0` at `.nominal`/`.fair`.
    static func thermalScale(thermalState: ProcessInfo.ThermalState, lowPowerMode: Bool) -> Double {
        guard !lowPowerMode else { return 0.0 }
        switch thermalState {
        case .nominal, .fair:
            return 1.0
        case .serious:
            return 0.5
        case .critical:
            return 0.0
        @unknown default:
            return 0.5
        }
    }

    /// Resolves effective usable EDR headroom without conflating an explicit SDR / zero-headroom
    /// reading (`<= 1.01`) with an unknown (`nil` or non-finite) reading.
    static func effectiveLiveHeadroom(live: Double?, potential: Double) -> Double {
        let safePotential = potential.isFinite ? max(1.0, potential) : 1.0
        guard safePotential > 1.01 else {
            return 1.0
        }
        guard let live, live.isFinite else {
            return safePotential
        }
        if live <= 1.01 {
            return 1.0
        }
        return min(safePotential, live)
    }

    static func discoverableHeadroom(live: Double, potential: Double, edrActive: Bool) -> Double {
        let safePotential = potential.isFinite ? max(1.0, potential) : 1.0
        guard safePotential > 1.01 else {
            return 1.0
        }
        if live.isFinite, live > 1.01 {
            return min(safePotential, live)
        }
        return edrActive ? 1.0 : safePotential
    }

    /// A display as the halo sees it: the headroom it has now, and the most it can ever have.
    struct HaloDisplay: Equatable, Sendable {
        var id: CGDirectDisplayID
        var live: Double
        var potential: Double

        /// What the halo can count on. Close to 1 the panel isn't in HDR, or has only begun to make room for it, and it will go up
        /// to the most it can have.
        var headroom: Double {
            DawnBoostMath.discoverableHeadroom(live: live > 1.05 ? live : 1, potential: potential, edrActive: false)
        }
    }

    /// The display with the most potential. The headroom it has now is no measure. On the very display the halo lights up it starts
    /// from 1 and stays below the potential, and the halo would move to the next one or go out. A display pinned to true color gets
    /// none.
    static func haloDisplay(among displays: [HaloDisplay], pinned: Set<CGDirectDisplayID>) -> HaloDisplay? {
        displays
            .filter { !pinned.contains($0.id) && $0.potential > 1.05 }
            .max { $0.potential < $1.potential }
    }

    /// Pure notch geometry computation from screen frame, top safe area inset, and auxiliary menu-bar rects.
    static func notchMetrics(
        screenFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryTopLeft: CGRect?,
        auxiliaryTopRight: CGRect?
    ) -> DawnBoostNotchMetrics {
        guard screenFrame.width > 0, safeAreaTop.isFinite, safeAreaTop > 0.5 else {
            return DawnBoostNotchMetrics(inset: 0, width: 0, centerX: max(0, screenFrame.width * 0.5))
        }
        if let left = auxiliaryTopLeft,
           let right = auxiliaryTopRight,
           right.minX > left.maxX
        {
            let gapWidth = min(screenFrame.width * 0.5, right.minX - left.maxX)
            let centerX = ((left.maxX + right.minX) * 0.5) - screenFrame.minX
            return DawnBoostNotchMetrics(
                inset: safeAreaTop,
                width: max(0, gapWidth),
                centerX: min(screenFrame.width, max(0, centerX))
            )
        }
        return DawnBoostNotchMetrics(
            inset: safeAreaTop,
            width: min(220.0, screenFrame.width * 0.14),
            centerX: screenFrame.width * 0.5
        )
    }

    /// How much of the top of a screen the menu bar takes: nothing while it hides itself.
    static func menuBarInset(frame: CGRect, visibleFrame: CGRect) -> CGFloat {
        max(0, frame.maxY - visibleFrame.maxY)
    }

    /// Reads notch geometry from an AppKit `NSScreen`.
    @MainActor
    static func notchMetrics(for screen: NSScreen) -> DawnBoostNotchMetrics {
        notchMetrics(
            screenFrame: screen.frame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
            auxiliaryTopRight: screen.auxiliaryTopRightArea
        )
    }

    /// Builds a 16-byte aligned static `DawnBoostHaloUniforms` snapshot for GPU rendering.
    static func makeUniforms(
        viewportSize: CGSize,
        intensity: Double,
        maxHeadroom: Double,
        opacity: Double,
        notch: DawnBoostNotchMetrics = .none,
        menuBarInset: CGFloat = 0,
        skyBias: Double = 1.0,
        thicknessOverride: CGFloat? = nil
    ) -> DawnBoostHaloUniforms {
        let rgb = edrEmissionRGB(intensity: intensity, maxHeadroom: maxHeadroom)
        let width = max(1.0, viewportSize.width)
        let height = max(1.0, viewportSize.height)
        let thickness = thicknessOverride ?? haloThickness(for: CGSize(width: width, height: height))
        let clampedOpacity = Float(min(1.0, max(0.0, opacity)))
        let clampedSkyBias = Float(min(1.0, max(0.0, skyBias)))

        return DawnBoostHaloUniforms(
            emissionAndOpacity: SIMD4<Float>(rgb.r, rgb.g, rgb.b, clampedOpacity),
            geometry: SIMD4<Float>(
                Float(width), Float(height), Float(max(4.0, thickness)), Float(min(height, max(0.0, menuBarInset)))
            ),
            notchAndSky: SIMD4<Float>(
                Float(max(0.0, notch.inset)),
                Float(max(0.0, notch.width)),
                Float(notch.centerX),
                clampedSkyBias
            )
        )
    }
}

/// Pure Metal renderer for `DawnBoostHalo.metal` (`rgba16Float`, extended linear Display P3).
final class DawnBoostHaloRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState
    let pixelFormat: MTLPixelFormat

    init?(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        pixelFormat: MTLPixelFormat = .rgba16Float
    ) {
        guard let device,
              let commandQueue = device.makeCommandQueue()
        else {
            return nil
        }
        let bundle = Bundle(for: DawnBoostHaloRenderer.self)
        let library = (try? device.makeDefaultLibrary(bundle: bundle)) ?? device.makeDefaultLibrary()
        guard let library,
              let vertexFunction = library.makeFunction(name: "dawnBoostHaloVertex"),
              let fragmentFunction = library.makeFunction(name: "dawnBoostHaloFragment")
        else {
            return nil
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Ember.DawnBoostHaloPipeline"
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
    func render(uniforms: DawnBoostHaloUniforms, to drawable: CAMetalDrawable) -> Bool {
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
            encoder.setFragmentBytes(&uniformCopy, length: MemoryLayout<DawnBoostHaloUniforms>.stride, index: 0)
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
    func renderOffscreen(uniforms: DawnBoostHaloUniforms, into texture: MTLTexture) -> Bool {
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
            encoder.setFragmentBytes(&uniformCopy, length: MemoryLayout<DawnBoostHaloUniforms>.stride, index: 0)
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

    func renderOffscreen(uniforms: DawnBoostHaloUniforms, width: Int, height: Int) -> MTLTexture? {
        guard let texture = makeOffscreenTexture(width: width, height: height) else { return nil }
        guard renderOffscreen(uniforms: uniforms, into: texture) else { return nil }
        return texture
    }
}

/// Uses Apple Silicon Liquid Retina XDR's unused Extended Dynamic Range headroom (>1.0)
/// via a click-through 1× point-resolution `CAMetalLayer` (`rgba16Float`, `extendedLinearDisplayP3`)
/// to render a static, notch-aware, sky-biased 480 nm melanopic-enriched morning phototherapy
/// perimeter halo with zero idle GPU/CPU usage once faded in.
@MainActor
final class DawnBoostEngine {
    static let shared = DawnBoostEngine()
    static let fadeDuration: TimeInterval = 0.35

    private static var isRunningTests: Bool {
        AppModel.isRunningTests || NSClassFromString("XCTestCase") != nil
    }

    private var window: NSWindow?
    private var metalLayer: CAMetalLayer?
    private var renderer: DawnBoostHaloRenderer?
    private var frameClock: FrameClock?
    private var observers: [NSObjectProtocol] = []

    private(set) var requestedIntensity: Double = 0
    private var pinnedDisplays: Set<CGDirectDisplayID> = []
    private var activeIntensity: Double = 0
    private var activeHeadroom: Double = 1.0
    private var activeScreenID: CGDirectDisplayID?
    private var activeFrame: CGRect = .zero
    private var activeNotch: DawnBoostNotchMetrics = .none
    private var activeMenuBarInset: CGFloat = 0
    private var lastRenderedUniforms: DawnBoostHaloUniforms?

    private var currentOpacity: Double = 0
    private var targetOpacity: Double = 0
    private var fadeStartOpacity: Double = 0
    private var fadeStartTime: CFTimeInterval = 0
    private var tearDownOnSettle = false

    private init() {}

    /// The usable EDR headroom of the display the halo would go on (>1.0 on XDR, 1.0 when there is none).
    static func currentEDRHeadroom(pinned: Set<CGDirectDisplayID> = []) -> Double {
        guard !Self.isRunningTests else { return 1.0 }
        return haloScreen(pinned: pinned)?.headroom ?? 1.0
    }

    private static func haloScreen(
        pinned: Set<CGDirectDisplayID>
    ) -> (screen: NSScreen, id: CGDirectDisplayID, headroom: Double)? {
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        var screens: [CGDirectDisplayID: NSScreen] = [:]
        let displays = NSScreen.screens.compactMap { screen -> DawnBoostMath.HaloDisplay? in
            guard let id = screen.deviceDescription[screenNumberKey] as? CGDirectDisplayID else { return nil }
            screens[id] = screen
            return DawnBoostMath.HaloDisplay(
                id: id,
                live: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
                potential: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
            )
        }
        guard let best = DawnBoostMath.haloDisplay(among: displays, pinned: pinned), let screen = screens[best.id] else {
            return nil
        }
        return (screen, best.id, best.headroom)
    }

    func update(intensity: Double, pinned: Set<CGDirectDisplayID> = []) {
        requestedIntensity = intensity
        pinnedDisplays = pinned
        guard !Self.isRunningTests else { return }

        let thermal = DawnBoostMath.thermalScale(
            thermalState: ProcessInfo.processInfo.thermalState,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        let effectiveIntensity = min(1.0, max(0.0, intensity)) * thermal
        guard effectiveIntensity > 0.02 else {
            stop(animated: true)
            return
        }

        guard let (screen, screenID, headroom) = Self.haloScreen(pinned: pinned) else {
            stop(animated: true)
            return
        }
        let notch = DawnBoostMath.notchMetrics(for: screen)
        let frame = screen.frame
        let menuBarInset = DawnBoostMath.menuBarInset(frame: frame, visibleFrame: screen.visibleFrame)

        let changed = window == nil
            || tearDownOnSettle
            || abs(effectiveIntensity - activeIntensity) >= 0.015
            || abs(headroom - activeHeadroom) >= 0.05
            || screenID != activeScreenID
            || frame != activeFrame
            || notch != activeNotch
            || menuBarInset != activeMenuBarInset
            || targetOpacity < 0.99
            // Behind the lock screen there is no drawable, and the last frame of the fade can get lost.
            || (frameClock == nil && lastRenderedUniforms != uniforms(opacity: 1))

        guard changed else { return }

        activeIntensity = effectiveIntensity
        activeHeadroom = headroom
        activeScreenID = screenID
        activeFrame = frame
        activeNotch = notch
        activeMenuBarInset = menuBarInset
        tearDownOnSettle = false

        guard ensureOverlay(for: frame) else {
            tearDownImmediately()
            return
        }
        installObserversIfNeeded()

        if let win = window, !win.isVisible {
            win.alphaValue = 1.0
            win.orderFrontRegardless()
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            stopClock()
            currentOpacity = 1.0
            targetOpacity = 1.0
            renderStaticFrame(opacity: 1.0, force: true)
        } else if currentOpacity < 0.999 {
            beginFade(to: 1.0, tearDownWhenDone: false)
        } else {
            stopClock()
            currentOpacity = 1.0
            targetOpacity = 1.0
            renderStaticFrame(opacity: 1.0, force: false)
        }
    }

    func stop(animated: Bool = true) {
        requestedIntensity = 0
        guard window != nil else {
            tearDownImmediately()
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion || currentOpacity <= 0.001 {
            tearDownImmediately()
            return
        }
        if tearDownOnSettle, targetOpacity <= 0.001, frameClock != nil {
            return
        }

        beginFade(to: 0.0, tearDownWhenDone: true)
    }

    // MARK: - Private Overlay & Static Fade Lifecycle

    private func ensureOverlay(for frame: CGRect) -> Bool {
        if renderer == nil {
            renderer = DawnBoostHaloRenderer()
        }
        guard let activeRenderer = renderer else { return false }

        let localBounds = CGRect(origin: .zero, size: frame.size)
        // Soft peripheral glow: 1× point resolution saves 4× VRAM and GPU bandwidth.
        let pointDrawableSize = CGSize(
            width: max(1, ceil(frame.width)),
            height: max(1, ceil(frame.height))
        )

        if let existingWin = window, let existingLayer = metalLayer {
            if existingWin.frame != frame {
                existingWin.setFrame(frame, display: false)
            }
            if existingLayer.frame != localBounds || existingLayer.drawableSize != pointDrawableSize {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                existingWin.contentView?.frame = localBounds
                existingLayer.frame = localBounds
                existingLayer.contentsScale = 1.0
                existingLayer.drawableSize = pointDrawableSize
                CATransaction.commit()
                lastRenderedUniforms = nil
            }
            return true
        }

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .statusBar
        win.sharingType = .none
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        let layer = CAMetalLayer()
        layer.device = activeRenderer.device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.wantsExtendedDynamicRangeContent = true
        layer.isOpaque = false
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 2
        layer.presentsWithTransaction = false
        layer.contentsScale = 1.0
        layer.frame = localBounds
        layer.drawableSize = pointDrawableSize

        let view = NSView(frame: localBounds)
        view.wantsLayer = true
        view.layer = layer
        win.contentView = view

        window = win
        metalLayer = layer
        lastRenderedUniforms = nil
        return true
    }

    private func beginFade(to target: Double, tearDownWhenDone: Bool) {
        stopClock()
        fadeStartOpacity = currentOpacity
        targetOpacity = min(1.0, max(0.0, target))
        tearDownOnSettle = tearDownWhenDone
        fadeStartTime = CACurrentMediaTime()

        // Render initial frame immediately so there is zero 1-frame delay.
        renderStaticFrame(opacity: currentOpacity, force: true)

        frameClock = FrameClock { [weak self] in
            guard let self else { return false }
            return self.stepFadeFrame()
        }
    }

    private func stepFadeFrame() -> Bool {
        let elapsed = CACurrentMediaTime() - fadeStartTime
        let rawT = min(1.0, max(0.0, elapsed / Self.fadeDuration))
        let eased = DisplayFader.smootherstep(rawT)
        currentOpacity = fadeStartOpacity + (targetOpacity - fadeStartOpacity) * eased

        if rawT >= 1.0 {
            currentOpacity = targetOpacity
            if tearDownOnSettle || currentOpacity <= 0.001 {
                tearDownImmediately()
            } else {
                // Draw one final clean static frame at settled opacity and stop CADisplayLink immediately.
                renderStaticFrame(opacity: currentOpacity, force: true)
                frameClock = nil
            }
            return false
        }

        renderStaticFrame(opacity: currentOpacity, force: false)
        return true
    }

    private func uniforms(opacity: Double) -> DawnBoostHaloUniforms {
        DawnBoostMath.makeUniforms(
            viewportSize: activeFrame.size,
            intensity: activeIntensity,
            maxHeadroom: activeHeadroom,
            opacity: opacity,
            notch: activeNotch,
            menuBarInset: activeMenuBarInset
        )
    }

    private func renderStaticFrame(opacity: Double, force: Bool) {
        guard let win = window, win.occlusionState.contains(.visible),
              let layer = metalLayer,
              let activeRenderer = renderer
        else {
            return
        }

        let uniforms = self.uniforms(opacity: opacity)
        if !force, lastRenderedUniforms == uniforms {
            return
        }

        guard let drawable = layer.nextDrawable() else { return }
        if activeRenderer.render(uniforms: uniforms, to: drawable) {
            lastRenderedUniforms = uniforms
        }
    }

    private func stopClock() {
        frameClock?.stop()
        frameClock = nil
    }

    private func tearDownImmediately() {
        stopClock()
        removeObservers()
        metalLayer?.removeFromSuperlayer()
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
        metalLayer = nil
        renderer = nil
        lastRenderedUniforms = nil
        activeIntensity = 0
        activeHeadroom = 1.0
        activeScreenID = nil
        activeFrame = .zero
        activeNotch = .none
        activeMenuBarInset = 0
        currentOpacity = 0
        targetOpacity = 0
        tearDownOnSettle = false
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty, !Self.isRunningTests else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            Notification.Name.NSProcessInfoPowerStateDidChange,
            NSApplication.didChangeScreenParametersNotification,
            // In sight again after the lock screen, the halo may still have to be drawn.
            NSWindow.didChangeOcclusionStateNotification
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.requestedIntensity > 0.02 else { return }
                    self.update(intensity: self.requestedIntensity, pinned: self.pinnedDisplays)
                }
            }
        }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for token in observers {
            center.removeObserver(token)
        }
        observers.removeAll()
    }
}
