import AppKit
import CoreGraphics
import QuartzCore

/// Pure geometry helper for True-Color Apertures: converts Quartz top-left window rects
/// into local screen-relative cutout rects and builds an even-odd mask path that tints
/// the surrounding desktop while leaving color-critical windows 100% untouched.
enum ApertureMaskGeometry {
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

    /// Computes a warm, low-opacity multiply/amber optical tint color for the surrounding mask.
    static func opticalTintColor(for target: DisplayEngine.Target, darkroom: Bool) -> NSColor {
        if darkroom {
            return NSColor(srgbRed: 0.72, green: 0.04, blue: 0.02, alpha: min(0.68, max(0.25, 1.0 - target.dim * 0.5)))
        }
        let warmFrac = min(1.0, max(0.0, (Schedule.dayKelvin - target.kelvin) / (Schedule.dayKelvin - 1600.0)))
        let dimFrac = min(1.0, max(0.0, 1.0 - target.dim))
        let alpha = min(0.55, max(0.0, warmFrac * 0.28 + dimFrac * 0.35))
        return NSColor(srgbRed: 0.96, green: 0.44 - 0.16 * warmFrac, blue: 0.08 * (1.0 - warmFrac), alpha: alpha)
    }
}

/// Click-through WindowServer-composited True-Color Aperture overlay.
/// When a color-critical app (Figma, Lightroom, Photos, etc.) is frontmost and Aperture Mode
/// is enabled, Ember leaves the monitor's hardware LUT at native D65 P3 and masks ONLY the
/// surrounding desktop with a warm optical veil — punching a crisp 100% true-color hole
/// directly over the color-critical window.
@MainActor
final class OpticalApertureOverlay {
    static let shared = OpticalApertureOverlay()

    private var windows: [CGDirectDisplayID: NSWindow] = [:]
    private var maskLayers: [CGDirectDisplayID: CAShapeLayer] = [:]
    private var tintLayers: [CGDirectDisplayID: CALayer] = [:]
    private var isVisible = false

    private init() {}

    func update(
        active: Bool,
        apertureAppPID: pid_t?,
        target: DisplayEngine.Target,
        darkroom: Bool
    ) {
        guard !AppModel.isRunningTests else { return }
        guard active, let pid = apertureAppPID, (!DisplayEngine.isNeutral(target) || darkroom) else {
            hideAll()
            return
        }

        let screens = NSScreen.screens
        guard let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? screens.first?.frame.height
        else {
            hideAll()
            return
        }

        let quartzRects = Self.visibleWindowRects(for: pid)
        guard !quartzRects.isEmpty else {
            hideAll()
            return
        }

        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        var activeIDs = Set<CGDirectDisplayID>()
        let tintColor = ApertureMaskGeometry.opticalTintColor(for: target, darkroom: darkroom).cgColor

        for screen in screens {
            guard let displayID = screen.deviceDescription[screenNumberKey] as? CGDirectDisplayID else {
                continue
            }
            let holes = ApertureMaskGeometry.localApertureRects(
                quartzWindowRects: quartzRects,
                screenFrame: screen.frame,
                primaryScreenHeight: primaryHeight
            )
            // Only mount the aperture overlay on displays that actually contain an aperture window.
            guard !holes.isEmpty else {
                removeWindow(for: displayID)
                continue
            }
            activeIDs.insert(displayID)
            let (window, tintLayer, maskLayer) = ensureOverlay(for: displayID, frame: screen.frame)
            if window.frame != screen.frame {
                window.setFrame(screen.frame, display: false)
            }
            let localBounds = CGRect(origin: .zero, size: screen.frame.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tintLayer.frame = localBounds
            tintLayer.backgroundColor = tintColor
            maskLayer.frame = localBounds
            maskLayer.path = ApertureMaskGeometry.buildMaskPath(bounds: localBounds, apertures: holes)
            CATransaction.commit()
            if !window.isVisible {
                window.alphaValue = 0.0
                window.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    window.animator().alphaValue = 1.0
                }
            }
        }

        for id in Array(windows.keys) where !activeIDs.contains(id) {
            removeWindow(for: id)
        }
        isVisible = !activeIDs.isEmpty
    }

    func hideAll() {
        guard isVisible || !windows.isEmpty else { return }
        for id in Array(windows.keys) {
            removeWindow(for: id)
        }
        isVisible = false
    }

    private func ensureOverlay(
        for displayID: CGDirectDisplayID,
        frame: CGRect
    ) -> (NSWindow, CALayer, CAShapeLayer) {
        if let existing = windows[displayID],
           let tint = tintLayers[displayID],
           let mask = maskLayers[displayID]
        {
            return (existing, tint, mask)
        }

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
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let rootView = NSView(frame: CGRect(origin: .zero, size: frame.size))
        rootView.wantsLayer = true
        let tintLayer = CALayer()
        tintLayer.frame = rootView.bounds
        let maskLayer = CAShapeLayer()
        maskLayer.frame = rootView.bounds
        maskLayer.fillRule = .evenOdd
        tintLayer.mask = maskLayer
        rootView.layer?.addSublayer(tintLayer)
        window.contentView = rootView

        windows[displayID] = window
        tintLayers[displayID] = tintLayer
        maskLayers[displayID] = maskLayer
        return (window, tintLayer, maskLayer)
    }

    private func removeWindow(for displayID: CGDirectDisplayID, animated: Bool = true) {
        guard let win = windows.removeValue(forKey: displayID) else { return }
        tintLayers.removeValue(forKey: displayID)
        maskLayers.removeValue(forKey: displayID)
        if !animated {
            win.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            win.animator().alphaValue = 0.0
        }, completionHandler: {
            Task { @MainActor in
                win.orderOut(nil)
            }
        })
    }

    private static func visibleWindowRects(for pid: pid_t) -> [CGRect] {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var rects: [CGRect] = []
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.05,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 64,
                  rect.height >= 64
            else {
                continue
            }
            rects.append(rect)
        }
        return rects
    }
}
