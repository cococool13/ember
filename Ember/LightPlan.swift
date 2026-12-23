import CoreGraphics

/// The light for every display: the schedule, the room, the app in front and the user's nudges, in that order.
struct LightPlan: Equatable, Sendable {
    /// What a display gets that is in nobody's way.
    var base = DisplayEngine.Target.neutral
    var displays: [CGDirectDisplayID: DisplayEngine.Target] = [:]

    /// - Parameters:
    ///   - lux: Light in the room, or nil without a sensor.
    ///   - displays: Every display, and whether a color app keeps it in true color.
    static func make(
        state: LightState,
        lux: Double?,
        context: ContextOverride,
        kelvinOffset: Double,
        dimOffset: Double,
        darkroom: Bool,
        trueColor: Bool,
        displays: [CGDirectDisplayID: Bool]
    ) -> LightPlan {
        var target = DisplayEngine.Target.neutral
        if !trueColor {
            target = DisplayEngine.Target(state)
            if let lux {
                target = AmbientFusion.adjust(target: target, phase: state.phase, lux: lux)
            }
            target = context.target ?? target
            if kelvinOffset != 0 || dimOffset != 0 {
                target.kelvin = min(Schedule.dayKelvin, max(1200, target.kelvin + kelvinOffset))
                target.dim = min(1, max(0.2, target.dim + dimOffset))
            }
            // Darkroom turns a tint pure red. Where there is none, as by day, true color stays.
            if darkroom, !DisplayEngine.isNeutral(target) {
                target.darkroomMix = 1
            }
        }
        // `isNeutral` allows a hair, and the fader compares to the bit.
        let shown = DisplayEngine.isNeutral(target) ? .neutral : target
        return LightPlan(base: target, displays: displays.mapValues { $0 ? .neutral : shown })
    }
}
