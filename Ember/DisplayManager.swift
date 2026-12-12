import AppKit
import ColorSync
import Combine
import CoreGraphics
import Foundation

struct DisplayProfileOverride: Codable, Equatable, Sendable {
    var pinnedTrueColor: Bool = false
    var kelvinOffset: Double = 0
    var dimOffset: Double = 0
}

struct ManagedDisplay: Identifiable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let isBuiltIn: Bool
    let profileName: String
    let supportsHardwareBrightness: Bool
    let primaries: DisplayPrimaries
    var override: DisplayProfileOverride
    var isColorAppBypassed: Bool
    var frame: CGRect = .zero
}

@MainActor
final class DisplayManager: ObservableObject {
    static let kelvinOffsetRange: ClosedRange<Double> = -800 ... 800
    static let dimOffsetRange: ClosedRange<Double> = -0.25 ... 0.25
    static let validKelvinRange: ClosedRange<Double> = 1200 ... 8000
    static let validDimRange: ClosedRange<Double> = 0.1 ... 1.0

    @Published private(set) var displays: [ManagedDisplay] = []

    private let defaults: UserDefaults
    private var overrides: [String: DisplayProfileOverride]

    private static let overridesKey = "displayProfileOverrides"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = Self.loadOverrides(from: defaults)
        refreshDisplays()
    }

    /// Replaces the tracked display list directly (used in unit tests without physical monitors).
    func setDisplaysForTesting(_ testDisplays: [ManagedDisplay]) {
        displays = testDisplays.map { display in
            var copy = display
            if let saved = overrides[display.uuid] {
                copy.override = saved
            } else {
                overrides[display.uuid] = display.override
            }
            return copy
        }
    }

    func refreshDisplays() {
        let existingBypass = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.isColorAppBypassed) })
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

        let next = NSScreen.screens.compactMap { screen -> ManagedDisplay? in
            guard let displayID = screen.deviceDescription[screenNumberKey] as? CGDirectDisplayID else {
                return nil
            }
            let uuid = Self.displayUUID(for: displayID)
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            let profileName = Self.displayProfileName(for: displayID, isBuiltIn: isBuiltIn)
            let primaries = DisplayPrimaries.fromDisplay(displayID)
            let supportsHW = HardwareBrightnessController.shared.supportsHardwareControl(for: displayID)
            let savedOverride = overrides[uuid] ?? DisplayProfileOverride()

            return ManagedDisplay(
                id: displayID,
                uuid: uuid,
                name: screen.localizedName,
                isBuiltIn: isBuiltIn,
                profileName: profileName,
                supportsHardwareBrightness: supportsHW,
                primaries: primaries,
                override: savedOverride,
                isColorAppBypassed: existingBypass[displayID] ?? false,
                frame: screen.frame
            )
        }
        if displays != next {
            displays = next
        }
    }

    /// Updates `ManagedDisplay.isColorAppBypassed` for every tracked display, avoiding
    /// redundant `@Published` emissions when the bypass set has not changed.
    func updateBypassState(bypassedIDs: Set<CGDirectDisplayID>) {
        var changed = false
        var updated = displays
        for index in updated.indices {
            let shouldBypass = bypassedIDs.contains(updated[index].id)
            if updated[index].isColorAppBypassed != shouldBypass {
                updated[index].isColorAppBypassed = shouldBypass
                changed = true
            }
        }
        if changed {
            displays = updated
        }
    }

    func setPinnedTrueColor(_ pinned: Bool, for uuid: String) {
        updateOverride(for: uuid) { $0.pinnedTrueColor = pinned }
    }

    func setKelvinOffset(_ offset: Double, for uuid: String) {
        let clamped = min(Self.kelvinOffsetRange.upperBound, max(Self.kelvinOffsetRange.lowerBound, offset))
        updateOverride(for: uuid) { $0.kelvinOffset = clamped }
    }

    func setDimOffset(_ offset: Double, for uuid: String) {
        let clamped = min(Self.dimOffsetRange.upperBound, max(Self.dimOffsetRange.lowerBound, offset))
        updateOverride(for: uuid) { $0.dimOffset = clamped }
    }

    func resetOverride(for uuid: String) {
        overrides.removeValue(forKey: uuid)
        persistOverrides()
        if let index = displays.firstIndex(where: { $0.uuid == uuid }) {
            displays[index].override = DisplayProfileOverride()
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

    /// Finds the largest visible normal-layer window belonging to `app` and returns
    /// the display with the greatest intersection area with that window's bounds.
    func displayIDForFrontmostApp(_ app: NSRunningApplication?) -> CGDirectDisplayID? {
        guard let app else { return nil }
        let targetPID = app.processIdentifier

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        var largestBounds: CGRect?
        var largestArea: CGFloat = 0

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

            let area = rect.width * rect.height
            if area > largestArea {
                largestArea = area
                largestBounds = rect
            }
        }

        guard let windowRect = largestBounds else { return nil }
        return Self.displayID(mostIntersecting: windowRect)
    }

    /// Computes the effective display target for `displayID`, applying pin-to-true-color,
    /// per-display or global color-app bypass, and clamped per-display kelvin/dim offsets.
    func effectiveTarget(
        for displayID: CGDirectDisplayID,
        baseTarget: DisplayEngine.Target,
        colorBypassDisplayID: CGDirectDisplayID?,
        perDisplayBypass: Bool,
        colorAppActive: Bool
    ) -> DisplayEngine.Target {
        effectiveTarget(
            for: displayID,
            baseTarget: baseTarget,
            colorBypassDisplayIDs: colorBypassDisplayID.map { [$0] } ?? [],
            perDisplayBypass: perDisplayBypass,
            colorAppActive: colorAppActive
        )
    }

    /// Multi-window overload accepting all displays intersected by a color-critical app.
    func effectiveTarget(
        for displayID: CGDirectDisplayID,
        baseTarget: DisplayEngine.Target,
        colorBypassDisplayIDs: Set<CGDirectDisplayID>,
        perDisplayBypass: Bool,
        colorAppActive: Bool
    ) -> DisplayEngine.Target {
        let override = displays.first(where: { $0.id == displayID })?.override ?? DisplayProfileOverride()

        if override.pinnedTrueColor {
            return .neutral
        }

        if colorAppActive {
            if !perDisplayBypass || colorBypassDisplayIDs.isEmpty || colorBypassDisplayIDs.contains(displayID) {
                return .neutral
            }
        }

        if baseTarget == .neutral, override.kelvinOffset == 0, override.dimOffset == 0 {
            return .neutral
        }

        let adjustedKelvin = min(
            Self.validKelvinRange.upperBound,
            max(Self.validKelvinRange.lowerBound, baseTarget.kelvin + override.kelvinOffset)
        )
        let adjustedDim = min(
            Self.validDimRange.upperBound,
            max(Self.validDimRange.lowerBound, baseTarget.dim + override.dimOffset)
        )
        return DisplayEngine.Target(
            kelvin: adjustedKelvin,
            dim: adjustedDim,
            darkroomMix: baseTarget.darkroomMix
        )
    }

    private func updateOverride(for uuid: String, mutate: (inout DisplayProfileOverride) -> Void) {
        var current = overrides[uuid] ?? DisplayProfileOverride()
        mutate(&current)
        overrides[uuid] = current
        persistOverrides()
        if let index = displays.firstIndex(where: { $0.uuid == uuid }) {
            displays[index].override = current
        }
    }

    private func persistOverrides() {
        guard let data = try? JSONEncoder().encode(overrides) else { return }
        defaults.set(data, forKey: Self.overridesKey)
    }

    private static func loadOverrides(from defaults: UserDefaults) -> [String: DisplayProfileOverride] {
        guard
            let data = defaults.data(forKey: overridesKey),
            let decoded = try? JSONDecoder().decode([String: DisplayProfileOverride].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private static func displayUUID(for displayID: CGDirectDisplayID) -> String {
        if let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let string = CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String?
        {
            return string
        }
        return "display-\(displayID)"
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

    private static func displayID(mostIntersecting windowRect: CGRect) -> CGDirectDisplayID? {
        let displays = activeDisplayBounds()
        var bestDisplay: CGDirectDisplayID?
        var bestArea: CGFloat = 0

        for display in displays {
            let overlap = windowRect.intersection(display.bounds)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestDisplay = display.id
            }
        }
        return bestDisplay
    }
}
