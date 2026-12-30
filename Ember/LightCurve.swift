import Foundation

/// What a person can shape about the evening and the night. The default is Ember's own curve.
/// The day is always 6500K, so a calibrated display keeps its true color.
struct LightCurve: Codable, Equatable, Sendable {
    enum Evening: String, Codable, CaseIterable, Sendable {
        /// Sunset, or three hours before bed when that is earlier.
        case automatic
        case sunset
        case clock
    }

    static let warmest = 1200.0
    static let dimmest = 0.2
    static let duskMinutesRange = 10 ... 120
    static let sunsetOffsetRange = -180 ... 180

    var duskKelvin = Schedule.duskKelvin
    var duskDim = Schedule.duskDim
    var nightKelvin = NightStrength.standard.nightKelvin
    var nightDim = NightStrength.standard.nightDim
    var evening = Evening.automatic
    /// Minutes after sunset, for `.sunset`.
    var sunsetOffset = 0
    /// Minute of the day, for `.clock`.
    var eveningClock = 20 * 60
    /// How long the first part of the evening takes, from daylight to dusk.
    var duskMinutes = Schedule.eveningCutMinutes

    static let standard = LightCurve()

    /// The preset this curve's light matches, whatever its timing.
    var strength: NightStrength? {
        NightStrength.allCases.first { preset in
            var other = self
            other.use(preset)
            return other == self
        }
    }

    /// Takes a preset's light. When the evening starts stays as it is.
    mutating func use(_ strength: NightStrength) {
        duskKelvin = Schedule.duskKelvin
        duskDim = Schedule.duskDim
        nightKelvin = strength.nightKelvin
        nightDim = strength.nightDim
    }

    /// Within range, and never cooler or brighter at night than at dusk, so an evening only ever goes one way.
    var valid: LightCurve {
        func clamp(_ value: Double, _ range: ClosedRange<Double>, or fallback: Double) -> Double {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        var curve = self
        curve.duskKelvin = clamp(duskKelvin, Self.warmest ... Schedule.dayKelvin, or: Schedule.duskKelvin)
        curve.duskDim = clamp(duskDim, Self.dimmest ... 1, or: Schedule.duskDim)
        curve.nightKelvin = clamp(nightKelvin, Self.warmest ... curve.duskKelvin, or: curve.duskKelvin)
        curve.nightDim = clamp(nightDim, Self.dimmest ... curve.duskDim, or: curve.duskDim)
        curve.sunsetOffset = min(Self.sunsetOffsetRange.upperBound, max(Self.sunsetOffsetRange.lowerBound, sunsetOffset))
        curve.eveningClock = ClockTime.from(minutes: eveningClock).minutes
        curve.duskMinutes = min(Self.duskMinutesRange.upperBound, max(Self.duskMinutesRange.lowerBound, duskMinutes))
        return curve
    }
}

extension NightStrength {
    var curve: LightCurve {
        var curve = LightCurve()
        curve.use(self)
        return curve
    }
}

/// Warmth as the eye sees it: 0 is daylight, 1 the warmest Ember goes, even in mired between them.
enum Warmth {
    static func fraction(kelvin: Double) -> Double {
        let day = 1_000_000 / Schedule.dayKelvin, warm = 1_000_000 / LightCurve.warmest
        return min(1, max(0, (1_000_000 / max(1, kelvin) - day) / (warm - day)))
    }

    static func kelvin(fraction: Double) -> Double {
        Schedule.blendKelvin(Schedule.dayKelvin, LightCurve.warmest, fraction)
    }
}

/// Light set by hand. It lasts until the next part of the day begins, like a thermostat's hold.
struct LightHold: Equatable, Sendable {
    var kelvin: Double?
    var dim: Double?
    var phase: Phase
}

/// How long a change of light takes. Holding for true color and quitting keep their own pace.
enum FadeSpeed: String, CaseIterable, Sendable {
    case quick
    case smooth
    case slow

    var label: String {
        rawValue.capitalized
    }

    func seconds(for style: DisplayEngine.TransitionStyle) -> TimeInterval {
        guard style == .standard || style == .modeSwitch else { return style.duration }
        switch self {
        case .quick: return style.duration * 0.35
        case .smooth: return style.duration
        case .slow: return style.duration * 2.5
        }
    }
}

enum PauseLength: String, CaseIterable, Sendable {
    case hour
    case morning

    var label: String {
        switch self {
        case .hour: return "1 hour"
        case .morning: return "Until morning"
        }
    }
}
