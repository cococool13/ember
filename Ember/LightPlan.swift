import CoreGraphics

/// The light for every display: the schedule, the room, what is going on, the app in front and what the user set by hand.
struct LightPlan: Equatable, Sendable {
    /// What a display gets that is in nobody's way.
    var base = DisplayEngine.Target.neutral
    var displays: [CGDirectDisplayID: DisplayEngine.Target] = [:]

    /// - Parameters:
    ///   - lux: Light in the room, or nil without a sensor.
    ///   - displays: Every display, and the light the app in front wants on it.
    static func make(
        state: LightState,
        lux: Double?,
        context: ContextOverride,
        hold: LightHold?,
        darkroom: Bool,
        trueColor: Bool,
        displays: [CGDirectDisplayID: AppLight]
    ) -> LightPlan {
        if trueColor {
            return LightPlan(displays: displays.mapValues { _ in .neutral })
        }
        var target = DisplayEngine.Target(state)
        if let lux {
            target = AmbientFusion.adjust(target: target, phase: state.phase, lux: lux)
        }
        target = context.target ?? target
        if let kelvin = hold?.kelvin {
            target.kelvin = min(Schedule.dayKelvin, max(LightCurve.warmest, kelvin))
        }
        if let dim = hold?.dim {
            target.dim = min(1, max(LightCurve.dimmest, dim))
        }
        // Darkroom turns a tint pure red. Where there is none, as by day, true color stays.
        func finished(_ target: DisplayEngine.Target) -> DisplayEngine.Target {
            guard !DisplayEngine.isNeutral(target) else { return target }
            var target = target
            target.darkroomMix = darkroom ? 1 : 0
            return target
        }
        // `isNeutral` allows a hair, and the fader compares to the bit.
        func shown(_ target: DisplayEngine.Target) -> DisplayEngine.Target {
            DisplayEngine.isNeutral(target) ? .neutral : target
        }
        let base = finished(target)
        return LightPlan(base: base, displays: displays.mapValues { light in
            switch light {
            case .trueColor:
                return .neutral
            case let .warmth(kelvin) where hold?.kelvin == nil:
                var own = target
                own.kelvin = min(Schedule.dayKelvin, max(LightCurve.warmest, kelvin))
                return shown(finished(own))
            case .schedule, .warmth:
                return shown(base)
            }
        })
    }
}
