import AppKit
import Metal
import QuartzCore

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
}

/// Uses Apple Silicon Liquid Retina XDR's unused Extended Dynamic Range headroom (>1.0)
/// via a click-through `CAMetalLayer` (`wantsExtendedDynamicRangeContent = true`) to render
/// a calibrated, comfortable 480 nm melanopic-enriched morning phototherapy perimeter halo
/// during the Circadian Twin's morning phase-advance window.
@MainActor
final class DawnBoostEngine {
    static let shared = DawnBoostEngine()

    private var window: NSWindow?
    private var metalLayer: CAMetalLayer?
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var lastIntensity: Double = 0

    private init() {}

    /// Queries the maximum potential EDR headroom across connected displays (>1.0 on XDR).
    static func currentEDRHeadroom() -> Double {
        guard !AppModel.isRunningTests else { return 1.0 }
        return NSScreen.screens
            .map { Double($0.maximumPotentialExtendedDynamicRangeColorComponentValue) }
            .max() ?? 1.0
    }

    func update(intensity: Double) {
        guard !AppModel.isRunningTests else { return }
        if ProcessInfo.processInfo.isLowPowerModeEnabled || intensity <= 0.02 {
            stop()
            return
        }
        guard let screen = NSScreen.screens.max(by: {
            $0.maximumPotentialExtendedDynamicRangeColorComponentValue < $1.maximumPotentialExtendedDynamicRangeColorComponentValue
        }) else {
            stop()
            return
        }

        let headroom = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        guard headroom > 1.05 else {
            stop()
            return
        }

        if abs(intensity - lastIntensity) < 0.02, window?.isVisible == true {
            return
        }
        lastIntensity = intensity
        renderHalo(on: screen, intensity: intensity, headroom: headroom)
    }

    func stop(animated: Bool = true) {
        lastIntensity = 0
        guard let win = window else { return }
        if !animated {
            win.orderOut(nil)
            window = nil
            metalLayer = nil
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            win.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.lastIntensity <= 0.01 else { return }
                self.window?.orderOut(nil)
                self.window = nil
                self.metalLayer = nil
            }
        })
    }

    private func renderHalo(on screen: NSScreen, intensity: Double, headroom: Double) {
        let mtlDevice = device ?? MTLCreateSystemDefaultDevice()
        guard let mtlDevice else { return }
        device = mtlDevice
        let queue = commandQueue ?? mtlDevice.makeCommandQueue()
        guard let queue else { return }
        commandQueue = queue

        let frame = screen.frame
        let win: NSWindow
        let layer: CAMetalLayer
        if let existing = window, let existingLayer = metalLayer {
            win = existing
            layer = existingLayer
            if win.frame != frame {
                win.setFrame(frame, display: false)
            }
        } else {
            win = NSWindow(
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
            win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

            layer = CAMetalLayer()
            layer.device = mtlDevice
            layer.pixelFormat = .rgba16Float
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            layer.wantsExtendedDynamicRangeContent = true
            layer.isOpaque = false
            layer.frame = CGRect(origin: .zero, size: frame.size)
            layer.drawableSize = CGSize(
                width: frame.width * screen.backingScaleFactor,
                height: frame.height * screen.backingScaleFactor
            )

            // Mask to a soft perimeter border halo so the center of the screen stays 100% clear.
            let thickness = DawnBoostMath.haloThickness(for: frame.size)
            let mask = CAShapeLayer()
            mask.frame = CGRect(origin: .zero, size: frame.size)
            mask.fillRule = .evenOdd
            let path = CGMutablePath()
            let outer = CGRect(origin: .zero, size: frame.size)
            let inner = outer.insetBy(dx: thickness, dy: thickness)
            path.addRect(outer)
            path.addRoundedRect(in: inner, cornerWidth: 16, cornerHeight: 16)
            mask.path = path
            layer.mask = mask

            let view = NSView(frame: outer)
            view.wantsLayer = true
            view.layer = layer
            win.contentView = view
            window = win
            metalLayer = layer
        }

        let rgb = DawnBoostMath.edrEmissionRGB(intensity: intensity, maxHeadroom: headroom)
        guard let drawable = layer.nextDrawable(),
              let cmdBuffer = queue.makeCommandBuffer()
        else {
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(rgb.r),
            green: Double(rgb.g),
            blue: Double(rgb.b),
            alpha: 0.42 * min(1.0, max(0.15, intensity))
        )
        if let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
        }
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
        if !win.isVisible {
            win.alphaValue = 0.0
            win.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.45
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                win.animator().alphaValue = 1.0
            }
        } else if win.alphaValue < 0.99 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                win.animator().alphaValue = 1.0
            }
        }
    }
}
