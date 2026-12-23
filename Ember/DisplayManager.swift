import AppKit
import ColorSync
import Combine
import CoreGraphics
import Foundation

struct ManagedDisplay: Identifiable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let isBuiltIn: Bool
    let profileName: String
    var supportsHardwareBrightness: Bool
    let primaries: DisplayPrimaries
    var frame: CGRect = .zero

    /// The display as `DisplayEngine` knows it, without its brightness control: that is gone for a moment after every wake, and
    /// doesn't make it another display.
    var panel: ManagedDisplay {
        var panel = self
        panel.supportsHardwareBrightness = false
        return panel
    }
}

@MainActor
final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [ManagedDisplay] = []

    init() {
        refreshDisplays()
    }

    /// Replaces the tracked display list directly (used in unit tests without physical monitors).
    func setDisplaysForTesting(_ testDisplays: [ManagedDisplay]) {
        displays = testDisplays
    }

    func refreshDisplays() {
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

        let next = NSScreen.screens.compactMap { screen -> ManagedDisplay? in
            guard let displayID = screen.deviceDescription[screenNumberKey] as? CGDirectDisplayID else {
                return nil
            }
            let uuid = Self.persistentUUID(of: displayID) ?? "display-\(displayID)"
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            let profileName = Self.displayProfileName(for: displayID, isBuiltIn: isBuiltIn)
            let primaries = DisplayPrimaries.fromDisplay(displayID)
            let supportsHW = HardwareBrightnessController.shared.supportsHardwareControl(for: displayID)

            return ManagedDisplay(
                id: displayID,
                uuid: uuid,
                name: screen.localizedName,
                isBuiltIn: isBuiltIn,
                profileName: profileName,
                supportsHardwareBrightness: supportsHW,
                primaries: primaries,
                frame: screen.frame
            )
        }
        if displays != next {
            displays = next
        }
    }

    /// Scans all visible normal-layer (layer-0) windows belonging to `app` and returns
    /// every active display intersected by at least one of those windows.
    /// Prevents multi-window color apps from leaving secondary windows tinted.
    func displayIDsForApp(_ app: NSRunningApplication?) -> Set<CGDirectDisplayID> {
        guard let app else { return [] }
        let targetPID = app.processIdentifier

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var windowRects: [CGRect] = []
        for info in infoList {
            guard
                let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                ownerPID == targetPID
            else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width > 0,
                  rect.height > 0
            else {
                continue
            }
            windowRects.append(rect)
        }

        guard !windowRects.isEmpty else { return [] }
        let activeDisplayBounds = Self.activeDisplayBounds()
        return Self.intersectingDisplayIDs(windowRects: windowRects, displayBounds: activeDisplayBounds)
    }

    /// Pure geometry helper mapping a set of Quartz window rectangles onto every display
    /// whose bounds share a positive-area intersection with at least one window.
    nonisolated static func intersectingDisplayIDs(
        windowRects: [CGRect],
        displayBounds: [(id: CGDirectDisplayID, bounds: CGRect)]
    ) -> Set<CGDirectDisplayID> {
        var matched: Set<CGDirectDisplayID> = []
        for rect in windowRects {
            let windowArea = rect.width * rect.height
            guard windowArea > 0 else { continue }
            var addedForWindow = false
            var bestDisplayID: CGDirectDisplayID?
            var bestArea: CGFloat = 0
            for display in displayBounds {
                let overlap = rect.intersection(display.bounds)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
                let area = overlap.width * overlap.height
                if area > bestArea {
                    bestArea = area
                    bestDisplayID = display.id
                }
                if area >= windowArea * 0.25 {
                    matched.insert(display.id)
                    addedForWindow = true
                }
            }
            if !addedForWindow, let bestDisplayID {
                matched.insert(bestDisplayID)
            }
        }
        return matched
    }

    /// The same for a monitor whatever slot or port it is on. A display ID goes to another monitor when one is unplugged.
    nonisolated static func persistentUUID(of displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }

    private static func displayProfileName(for displayID: CGDirectDisplayID, isBuiltIn: Bool) -> String {
        if let profile = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue(),
           let description = ColorSyncProfileCopyDescriptionString(profile)?.takeRetainedValue() as String?,
           !description.isEmpty
        {
            return description
        }
        return isBuiltIn ? "Display P3" : "sRGB"
    }

    private static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var activeDisplays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &activeDisplays, &count) == .success else { return [] }
        return (0 ..< Int(count)).map { index in
            let id = activeDisplays[index]
            return (id: id, bounds: CGDisplayBounds(id))
        }
    }
}
