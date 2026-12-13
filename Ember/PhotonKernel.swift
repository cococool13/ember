import CoreGraphics
import Foundation

// MARK: - Spectral & Melanopic Telemetry Types

/// Multi-channel ambient light reading from Apple Silicon's spectral IOHID sensor
/// (or lux-only fallback on Intel Macs).
struct AmbientSpectralSample: Equatable, Sendable {
    var lux: Double
    /// CIE 1931 tristimulus (X, Y, Z) of ambient room illumination when available.
    var cieXYZ: ColorScience.Vector3?
    /// Correlated Color Temperature of the room in Kelvin (e.g. 2700K warm bulb, 5500K daylight).
    var cctKelvin: Double?
    /// CIE S 026 Melanopic Equivalent Daylight Illuminance (m-EDI) in lux.
    var melanopicEDI: Double

    static func from(lux: Double, cieXYZ: ColorScience.Vector3? = nil, cctKelvin: Double? = nil) -> AmbientSpectralSample {
        let safeLux = lux.isFinite ? max(0, lux) : 0
        let safeCCT = cctKelvin.flatMap { ($0.isFinite && $0 >= 1000 && $0 <= 25000) ? $0 : nil }
        let mEDI: Double
        if let xyz = cieXYZ, xyz.y > 1e-4, xyz.x.isFinite, xyz.y.isFinite, xyz.z.isFinite {
            mEDI = MelanopicScience.melanopicEDIFromXYZ(xyz)
        } else if let cct = safeCCT {
            mEDI = MelanopicScience.melanopicEDIFromLuxAndCCT(lux: safeLux, cct: cct)
        } else {
            // Standard indoor neutral assumption (~4000K, m-DER ≈ 0.62)
            mEDI = safeLux * 0.62
        }
        return AmbientSpectralSample(lux: safeLux, cieXYZ: cieXYZ, cctKelvin: safeCCT, melanopicEDI: mEDI)
    }
}

/// Lightweight downsampled screen luminance & color summary (from 32x18 ScreenCaptureKit frame).
struct ScreenLuminanceSample: Equatable, Sendable {
    /// Mean linear RGB across the display (0...1 per channel).
    var meanLinearR: Double
    var meanLinearG: Double
    var meanLinearB: Double
    /// Fraction of pixels above 0.70 luminance (detects blinding white docs/webpages).
    var brightPixelFraction: Double
    /// Peak-weighted glare factor (0...1).
    var glareScore: Double
    /// Per-quadrant glare `[TL, TR, BL, BR]` in `0...1`.
    var quadrantGlare: [Double] = [0.25, 0.25, 0.25, 0.25]
    /// Maximum quadrant glare across all four display regions.
    var peakQuadrantGlare: Double = 0.25

    static let neutralDesktop = ScreenLuminanceSample(
        meanLinearR: 0.25,
        meanLinearG: 0.25,
        meanLinearB: 0.25,
        brightPixelFraction: 0.25,
        glareScore: 0.25
    )

    static let darkIDE = ScreenLuminanceSample(
        meanLinearR: 0.035,
        meanLinearG: 0.035,
        meanLinearB: 0.042,
        brightPixelFraction: 0.02,
        glareScore: 0.04
    )

    static let whiteDocument = ScreenLuminanceSample(
        meanLinearR: 0.90,
        meanLinearG: 0.90,
        meanLinearB: 0.90,
        brightPixelFraction: 0.88,
        glareScore: 0.92
    )
}

// MARK: - CIE S 026 Melanopic Photonics & Silent Substitution

/// Photobiological colorimetry grounded in CIE S 026:2018 (Melanopic EDI)
/// and Brown et al. (2022) PLOS Biology circadian lighting consensus.
enum MelanopicScience {
    /// Converts CIE 1931 XYZ tristimulus into CIE S 026 Melanopic EDI (lux), normalized
    /// so D65 white (X=0.95047, Y=1.0, Z=1.08883) yields m-EDI = Y.
    /// A three-term fit for room light, where the sensor gives XYZ and no spectrum: within 8% of CIE S 026 for a black
    /// body from 1800K to 12,000K, and within 24% for a white LED. Displays use `SpectralScience`.
    static func melanopicEDIFromXYZ(_ xyz: ColorScience.Vector3) -> Double {
        let raw = -0.310 * xyz.x + 0.680 * xyz.y + 0.920 * xyz.z
        // D65 normalization: -0.310(0.95047) + 0.680(1.0) + 0.920(1.08883) = 1.38708
        let normalized = raw / 1.38708
        return max(0.0, normalized)
    }

    /// Melanopic Daylight Efficacy Ratio (m-DER) from Correlated Color Temperature.
    /// 6500K D65 ≈ 1.02, 4000K ≈ 0.69, 2700K ≈ 0.45, 1800K ≈ 0.26, 1200K ≈ 0.14.
    static func melanopicDER(cct: Double) -> Double {
        let clamped = min(max(cct, 1000.0), 12000.0)
        let xy = ColorScience.planckianChromaticity(kelvin: clamped)
        let xyz = ColorScience.Vector3(
            x: xy.x / max(xy.y, 1e-6),
            y: 1.0,
            z: max(0.0, (1.0 - xy.x - xy.y) / max(xy.y, 1e-6))
        )
        return min(1.35, max(0.04, melanopicEDIFromXYZ(xyz)))
    }

    static func melanopicEDIFromLuxAndCCT(lux: Double, cct: Double) -> Double {
        max(0.0, lux) * melanopicDER(cct: cct)
    }

    /// Per-primary melanopic weights (mR, mG, mB) for a display's calibrated ICC primaries.
    /// Sums to 1.0 at D65 white (1, 1, 1) so `dot(rgb, weights) * illuminanceLux` = m-EDI lux.
    static func primaryMelanopicWeights(for primaries: DisplayPrimaries) -> ColorScience.Vector3 {
        SpectralScience.weights(for: primaries).melanopic
    }

    /// Full 3×3 Silent-Substitution / Metameric Attenuation Matrix.
    /// Combines Bradford chromatic adaptation with selective 480 nm melanopic suppression
    /// while preserving off-diagonal L/M cone contrast (so syntax highlighting and UI stay distinct).
    static func metamericMatrix(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        primaries: DisplayPrimaries
    ) -> ColorScience.Matrix3x3 {
        metamericMatrix(
            kelvin: kelvin, dim: dim, darkroom: darkroom, optics: PrimaryOpticalCache.optics(for: primaries)
        )
    }

    fileprivate static func metamericMatrix(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        optics: PrimaryOptics
    ) -> ColorScience.Matrix3x3 {
        let d = min(1.0, max(0.0, dim))
        if darkroom {
            return ColorScience.Matrix3x3(
                m00: d, m01: 0, m02: 0,
                m10: 0, m11: 0, m12: 0,
                m20: 0, m21: 0, m22: 0
            )
        }
        let gains = optics.linearGains(kelvin: kelvin)
        // How strongly we are suppressing melanopic blue (0 at 6500K, up to 1 at 1600K).
        let warmStrength = min(1.0, max(0.0, (Schedule.dayKelvin - kelvin) / (Schedule.dayKelvin - 1600.0)))
        // Silent-substitution cross-channel preservation:
        // When blue is heavily cut, redirect a small fraction of pure-blue signal into red/green luminance
        // so blue links/syntax tokens remain readable instead of collapsing into black.
        let blueToRed = 0.14 * warmStrength * d
        let blueToGreen = 0.08 * warmStrength * d
        let rDiag = min(1.0, gains.r * d)
        let gDiag = min(1.0, gains.g * d)
        let bDiag = min(1.0, gains.b * DisplayEngine.melanopicBlueCut(kelvin: kelvin) * d)

        return ColorScience.Matrix3x3(
            m00: rDiag, m01: 0.0, m02: blueToRed,
            m10: 0.0, m11: gDiag, m12: blueToGreen,
            m20: 0.0, m21: 0.0, m22: bDiag
        )
    }
}

/// m-EDI at the eye from what one display is showing, as a function of Ember's gains alone. The frame, the panel and its
/// brightness fold into three constants, so each step of the thermostat's search is one 3×3 multiply and a dot product.
struct ScreenMelanopicLoad {
    private let optics: PrimaryOptics
    private let useBradford: Bool
    private let r: Double
    private let g: Double
    private let b: Double

    /// - Parameters:
    ///   - sample: Downsampled mean linear RGB of the pixels on screen.
    ///   - displayNits: Peak white of the panel (cd/m²) before Ember dims it.
    ///   - viewingSolidAngleSr: Solid angle of the display as the eye sees it. 0.32 sr is a 27-inch display at 74 cm. A
    ///     14 to 16-inch laptop at 55 cm is nearer 0.2.
    init(
        optics: PrimaryOptics,
        sample: ScreenLuminanceSample,
        displayNits: Double,
        viewingSolidAngleSr: Double = 0.32,
        useBradford: Bool = true
    ) {
        self.optics = optics
        self.useBradford = useBradford
        // Illuminance at the cornea E_v (lux) ≈ L (cd/m²) * Ω (sr) * cos(θ)
        let lux = max(0, displayNits) * max(0.05, viewingSolidAngleSr)
        r = lux * max(0, sample.meanLinearR) * optics.melanopicWeights.x
        g = lux * max(0, sample.meanLinearG) * optics.melanopicWeights.y
        b = lux * max(0, sample.meanLinearB) * optics.melanopicWeights.z
    }

    /// With the color that `kelvin` and `darkroomMix` put on screen, and `dim` as a plain factor, the way
    /// `ColorScience.channelGains` counts it.
    ///
    /// How much light a dim leaves depends on the display, which the kernel can't see. A monitor dimmed over DDC keeps a
    /// bit more than this. A gamma table or an Apple backlight leaves about `pow(dim, 2.2)`, so there it reads high, twice
    /// on a usual night. `PhotonDisplayPlan.light` has that smaller figure.
    func medi(kelvin: Double, dim: Double, darkroomMix: Double = 0) -> Double {
        if useBradford, darkroomMix <= 0.001 {
            let gains = optics.linearGains(kelvin: kelvin)
            return max(0, r * gains.r + g * gains.g + b * gains.b) * dim
        }
        // Legacy and darkroom gains are encoded for the gamma table. This is the light they let through.
        let light = optics.light(kelvin: kelvin, dim: 1, darkroomMix: darkroomMix, useBradford: useBradford, gamma: 2.2)
        return max(0, r * light.r + g * light.g + b * light.b) * dim
    }
}

// MARK: - Closed-Loop Melanopic Photon Thermostat

struct ThermostatResult: Equatable, Sendable {
    var target: DisplayEngine.Target
    var estimatedScreenMEDI: Double
    var estimatedTotalMEDI: Double
    var ceilingMEDI: Double
    /// True when the thermostat relaxed warmth because the screen is already dark.
    var darkContentReliefActive: Bool
    /// True when a bright white document/page triggered active glare clamping.
    var glareClampActive: Bool
}

/// Regulates actual corneal Melanopic EDI (m-EDI lux) in closed loop rather than
/// blindly tinting every pixel by the clock.
enum MelanopicThermostat {
    /// Biological corneal m-EDI ceiling (lux) per phase & strength, grounded in
    /// Brown et al. (2022) PLOS Biology (<10 m-EDI evening, <1-3 m-EDI night).
    static func ceilingMEDI(phase: Phase, strength: NightStrength) -> Double {
        switch phase {
        case .morning, .day:
            return 10_000.0 // Unconstrained during daytime
        case .evening:
            switch strength {
            case .gentle: return 14.0
            case .standard: return 8.0 // Leaves 20% headroom under the 10 m-EDI clinical ceiling for room light
            case .deep: return 5.0
            }
        case .night:
            switch strength {
            case .gentle: return 6.0
            case .standard: return 3.0
            case .deep: return 1.2
            }
        }
    }

    /// Computes the minimal optical intervention needed to hold corneal m-EDI under the biological ceiling.
    /// - Dark-mode content (< ceiling even at higher Kelvin) gets crisp, near-neutral relief.
    /// - Blinding white documents/webpages get smoothly clamped via Kelvin + dim reduction.
    static func regulate(
        baseTarget: DisplayEngine.Target,
        phase: Phase,
        strength: NightStrength,
        screenSample: ScreenLuminanceSample,
        primaries: DisplayPrimaries,
        displayNits: Double,
        roomSample: AmbientSpectralSample?
    ) -> ThermostatResult {
        regulate(
            baseTarget: baseTarget,
            phase: phase,
            strength: strength,
            screenSample: screenSample,
            load: ScreenMelanopicLoad(
                optics: PrimaryOpticalCache.optics(for: primaries), sample: screenSample, displayNits: displayNits
            ),
            roomSample: roomSample
        )
    }

    fileprivate static func regulate(
        baseTarget: DisplayEngine.Target,
        phase: Phase,
        strength: NightStrength,
        screenSample: ScreenLuminanceSample,
        load: ScreenMelanopicLoad,
        roomSample: AmbientSpectralSample?
    ) -> ThermostatResult {
        let ceiling = ceilingMEDI(phase: phase, strength: strength)
        let roomMEDI = roomSample?.melanopicEDI ?? 0.0
        let baseMEDI = load.medi(kelvin: baseTarget.kelvin, dim: baseTarget.dim)
        var result = ThermostatResult(
            target: baseTarget,
            estimatedScreenMEDI: baseMEDI,
            estimatedTotalMEDI: baseMEDI + roomMEDI,
            ceilingMEDI: ceiling,
            darkContentReliefActive: false,
            glareClampActive: false
        )
        // During morning/day we never suppress melanopic light.
        guard phase == .evening || phase == .night else { return result }

        // Case 1: Dark-mode relief! If screen is dark (low glare, well under ceiling),
        // we can relax warmth partway toward crisp neutral (up to +1400K, never past 4800K)
        // while keeping screen m-EDI strictly <= 0.90 * ceiling.
        if baseMEDI < ceiling * 0.85, screenSample.brightPixelFraction < 0.20 {
            // Early in the evening the schedule is still above these limits. Relief never goes below it.
            let relaxed = DisplayEngine.Target(
                kelvin: max(baseTarget.kelvin, min(4800.0, baseTarget.kelvin + 1400.0)),
                dim: max(baseTarget.dim, min(0.92, baseTarget.dim + 0.14))
            )
            let (reach, fraction) = furthest(
                from: Probe(target: baseTarget, medi: baseMEDI),
                toward: Probe(target: relaxed, medi: load.medi(kelvin: relaxed.kelvin, dim: relaxed.dim)),
                under: ceiling * 0.90,
                load: load
            )
            if fraction > 0.08, relaxed != baseTarget {
                result.target = reach.target
                result.estimatedScreenMEDI = reach.medi
                result.estimatedTotalMEDI = reach.medi + roomMEDI
                result.darkContentReliefActive = true
                return result
            }
        }

        // Case 2: White-page flashbang clamp! If screen m-EDI (or combined retinal m-EDI on bright pages)
        // exceeds the biological ceiling, search for the minimum extra warmth + dim attenuation.
        let screenBudget = screenSample.brightPixelFraction > 0.50
            ? max(1.0, ceiling - roomMEDI * 0.75)
            : ceiling
        if baseMEDI > screenBudget {
            // A nudged target can already be below these floors. A clamp never goes above it.
            let floor = DisplayEngine.Target(
                kelvin: min(baseTarget.kelvin, max(1350.0, min(baseTarget.kelvin, 1700.0))),
                dim: min(baseTarget.dim, max(0.22, baseTarget.dim * 0.42))
            )
            let (reach, _) = furthest(
                from: Probe(target: floor, medi: load.medi(kelvin: floor.kelvin, dim: floor.dim)),
                toward: Probe(target: baseTarget, medi: baseMEDI),
                under: screenBudget,
                load: load
            )
            result.target = reach.target
            result.estimatedScreenMEDI = reach.medi
            result.estimatedTotalMEDI = reach.medi + roomMEDI
            result.glareClampActive = true
        }
        return result
    }

    /// How far from `shut` toward `open` the screen can go with its m-EDI still under `budget`, to within half a percent.
    /// Stays at `shut` when even that is over.
    ///
    /// Along the way m-EDI grows close to exponentially, so each step aims for where a straight line through its
    /// logarithm meets the budget. That takes about three steps, where bisection takes ten. A step that leaves more than
    /// half the gap is followed by a plain halving, so a screen full of one saturated color can't stall it.
    private static func furthest(
        from shut: Probe,
        toward open: Probe,
        under budget: Double,
        load: ScreenMelanopicLoad
    ) -> (reach: Probe, fraction: Double) {
        if open.medi <= budget {
            return (open, 1)
        }
        let shutMired = 1_000_000 / shut.target.kelvin
        let miredSpan = 1_000_000 / open.target.kelvin - shutMired
        let dimSpan = open.target.dim - shut.target.dim

        var under = 0.0, underMEDI = shut.medi
        var over = 1.0, overMEDI = open.medi
        var halve = underMEDI <= 0
        var steps = 0
        while underMEDI < budget * 0.995, steps < 24 {
            let gap = over - under
            let share = halve ? 0.5 : log(budget * 0.9975 / underMEDI) / log(overMEDI / underMEDI)
            let fraction = under + gap * min(0.98, max(0.02, share))
            let medi = load.medi(
                kelvin: 1_000_000 / (shutMired + miredSpan * fraction),
                dim: shut.target.dim + dimSpan * fraction
            )
            if medi <= budget {
                under = fraction
                underMEDI = medi
            } else {
                over = fraction
                overMEDI = medi
            }
            halve = underMEDI <= 0 || (!halve && over - under > gap / 2)
            steps += 1
        }
        return (Probe(target: .blend(shut.target, open.target, under), medi: underMEDI), under)
    }

    /// A target, and the m-EDI the screen gives off at it.
    private struct Probe {
        var target: DisplayEngine.Target
        var medi: Double
    }
}

/// Smooths what the thermostat asks for, the way a compressor smooths gain: a white page has to come down at once, and
/// coming back up should never be noticed. One per display.
///
/// Give it every new target with `elapsed` at 0, then step it once per frame until `isSettled`, with the time since the
/// last frame. For a change that isn't the screen's content, such as a mode switch or a nudge, start a new one there.
struct ThermostatHysteresis: Equatable, Sendable {
    /// A clamp is 95% done after this long.
    static let attackSeconds = 0.35
    /// So is a release, its wait included.
    static let releaseSeconds = 3.0
    /// The screen opens only as far as every target of the last 0.8 s allows, so window switches and video cuts don't
    /// pump it. Longer than the 2/3 s between two samples, or a single dark one would be enough.
    static let releaseWait = 0.8
    /// A smaller change is ignored, in `Target.distance` units. Half of what the eye reads as continuous
    /// (`DisplayFader.snapThreshold`).
    static let deadband = 6.0

    private(set) var shown: DisplayEngine.Target
    /// False while on the way to a target.
    private(set) var isSettled = true
    /// The last target given.
    private var heading: DisplayEngine.Target
    /// Targets replaced within `releaseWait`, oldest first. Each protects more than the ones after it, or it would be gone.
    private var held: [Held] = []

    private struct Held: Equatable {
        var target: DisplayEngine.Target
        var secondsLeft: TimeInterval
    }

    init(shown: DisplayEngine.Target) {
        self.shown = shown
        heading = shown
    }

    /// Moves `elapsed` seconds toward `target` and returns what to show. The frame rate doesn't matter: two half steps
    /// end where one whole step does.
    @discardableResult
    mutating func step(toward target: DisplayEngine.Target, elapsed: TimeInterval) -> DisplayEngine.Target {
        // Neutral gets through the deadband: stopping just short of it would keep a tint on the display all day.
        if isSettled, shown == target || (target != .neutral && shown.distance(to: target) < Self.deadband) {
            return shown
        }
        if isSettled || target != heading {
            held.append(Held(target: isSettled ? shown : heading, secondsLeft: Self.releaseWait))
            held.removeAll { Self.protection(of: $0.target) <= Self.protection(of: target) }
            heading = target
            isSettled = false
        }

        var remaining = max(0, elapsed)
        repeat {
            let goal = held.first?.target ?? target
            let seconds = min(remaining, held.first?.secondsLeft ?? remaining)
            let isClosing = Self.protection(of: goal) >= Self.protection(of: shown)
            let timeConstant = (isClosing ? Self.attackSeconds : Self.releaseSeconds - Self.releaseWait) / 3
            shown = .blend(shown, goal, 1 - exp(-seconds / timeConstant))
            for index in held.indices {
                held[index].secondsLeft -= seconds
            }
            held.removeAll { $0.secondsLeft <= 1e-9 }
            remaining -= seconds
        } while remaining > 0

        if held.isEmpty, shown.distance(to: target) < 1 {
            shown = target
            isSettled = true
        }
        return shown
    }

    /// How far below daylight a target is, in the units of `Target.distance`.
    private static func protection(of target: DisplayEngine.Target) -> Double {
        1_000_000 / target.kelvin - target.dim * 400 + target.darkroomMix * 400
    }
}

// MARK: - Zero-Wearable Circadian Twin (Forger-Jewett-Kronauer 1999 Limit-Cycle Oscillator)

enum CircadianPRCZone: String, Equatable, Sendable {
    case phaseAdvance // Morning: bright melanopic light advances clock & anchors wakefulness
    case deadZone     // Midday: light maintains alertness with minimal phase shift
    case phaseDelay   // Evening/Night: bright melanopic light delays DLMO & harms sleep

    /// Hours after CBTmin. The delay zone runs through the next minimum, so its last hour is past 24.
    static let advanceHours = 1.0 ... 6.5
    static let delayHours = 16.0 ... 25.0

    /// Takes any number of hours, so 0.5 and 24.5 both land in the delay zone.
    static func zone(forHoursSinceCBTMin hours: Double) -> CircadianPRCZone {
        let h = (hours.truncatingRemainder(dividingBy: 24) + 24).truncatingRemainder(dividingBy: 24)
        if advanceHours.contains(h) {
            return .phaseAdvance
        }
        return delayHours.contains(h) || delayHours.contains(h + 24) ? .phaseDelay : .deadZone
    }
}

/// Real-time mathematical model of the human suprachiasmatic nucleus (SCN) pacemaker
/// using the Forger-Jewett-Kronauer (1999) limit-cycle oscillator with Process L phototransduction.
struct CircadianTwinState: Codable, Equatable, Sendable {
    /// CBTmin comes this long after the minimum of `x`. St Hilaire et al. 2007 use the same 0.97 h, but count it from
    /// atan2(xc, x) = -170.7°, which this oscillator passes 0.6 h before that minimum.
    static let cbtMinOffsetHours = 0.97

    /// Core pacemaker variable x.
    var x: Double
    /// Complementary pacemaker variable x_c.
    var xc: Double
    /// Fraction of activated retinal photoreceptors n ∈ [0, 1].
    var n: Double
    /// Timestamp of the last integration step.
    var timestamp: Date

    /// Default entrained state for a typical 7:00 AM wake / 11:00 PM bed sleeper at midnight.
    static func entrained(
        at date: Date,
        wakeHour: Double = 7.0,
        calendar: Calendar = .current
    ) -> CircadianTwinState {
        // CBTmin occurs roughly 2 hours before habitual wake.
        let cbtMinHour = (wakeHour - 2.0).truncatingRemainder(dividingBy: 24.0)
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let currentHour = Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
        // Phase angle θ = 0 at the minimum of x (x = -1, xc = 0).
        let hoursSinceCBTMin = (currentHour - cbtMinHour + 24.0).truncatingRemainder(dividingBy: 24.0)
        let theta = ((hoursSinceCBTMin + cbtMinOffsetHours) / 24.0) * 2.0 * .pi
        return CircadianTwinState(
            x: -cos(theta),
            xc: sin(theta),
            n: 0.0,
            timestamp: date
        )
    }

    /// Current circadian phase angle in radians [0, 2π), where 0 = the minimum of x.
    var phaseRadians: Double {
        let raw = atan2(xc, -x)
        return raw < 0 ? raw + 2.0 * .pi : raw
    }

    /// Hours elapsed since CBTmin in [0, 24).
    var hoursSinceCBTMin: Double {
        let hoursSinceMinimum = (phaseRadians / (2.0 * .pi)) * 24.0
        return (hoursSinceMinimum - Self.cbtMinOffsetHours + 24.0).truncatingRemainder(dividingBy: 24.0)
    }

    /// Estimated biological Dim Light Melatonin Onset (DLMO) in hours-of-day [0, 24).
    /// DLMO typically occurs ~7 hours before CBTmin (i.e. 17 hours after CBTmin).
    func estimatedDLMOHour(calendar: Calendar = .current) -> Double {
        let comps = calendar.dateComponents([.hour, .minute], from: timestamp)
        let currentHour = Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
        let hoursUntilDLMO = (17.0 - hoursSinceCBTMin + 24.0).truncatingRemainder(dividingBy: 24.0)
        return (currentHour + hoursUntilDLMO).truncatingRemainder(dividingBy: 24.0)
    }

    /// Estimated biological CBTmin in hours-of-day [0, 24).
    func estimatedCBTMinHour(calendar: Calendar = .current) -> Double {
        let comps = calendar.dateComponents([.hour, .minute], from: timestamp)
        let currentHour = Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
        let hoursUntilCBTMin = (24.0 - hoursSinceCBTMin).truncatingRemainder(dividingBy: 24.0)
        return (currentHour + hoursUntilCBTMin).truncatingRemainder(dividingBy: 24.0)
    }

    /// Current Phase Response Curve (PRC) zone.
    var prcZone: CircadianPRCZone {
        .zone(forHoursSinceCBTMin: hoursSinceCBTMin)
    }
}

enum CircadianTwin {
    // Forger-Jewett-Kronauer (1999) canonical constants
    private static let tauX = 24.2        // Intrinsic human circadian period (hours)
    private static let mu = 0.13          // Limit-cycle stiffness
    private static let k = 0.55           // Light sensitivity coupling
    private static let g = 19.875         // Phototransduction gain
    private static let alpha0 = 0.16      // Photoreceptor activation rate (1/min)
    private static let beta = 0.013       // Photoreceptor decay rate (1/min)
    private static let i0 = 9500.0        // Half-saturation illuminance (lux)
    private static let p = 0.6            // Illuminance power-law exponent
    private static let periodTerm = pow(24.0 / (0.99669 * tauX), 2.0)

    /// Integrates the Forger-Jewett-Kronauer ODEs forward by `durationHours` under `melanopicLux`
    /// using 4th-order Runge-Kutta (RK4) with <= 10-minute substeps, shorter in bright light. The photoreceptors settle
    /// faster the brighter it is: by 50,000 lux, 10 minutes is past RK4's stability limit and an hour outdoors would move
    /// the clock 17 minutes too far.
    static func step(
        state: CircadianTwinState,
        melanopicLux: Double,
        durationHours: Double
    ) -> CircadianTwinState {
        guard durationHours > 0, durationHours.isFinite else { return state }
        // Direct sun is about 130,000 lux. A broken sensor can report any number, and the steps below scale with it.
        let safeLux = melanopicLux.isFinite ? min(200_000.0, max(0.0, melanopicLux)) : 0.0
        let alpha = activation(lux: safeLux)
        let photoreceptorHours = 1.0 / (60.0 * (alpha + beta))
        let maxSubstep = min(1.0 / 6.0, photoreceptorHours)
        let steps = max(1, Int(ceil(durationHours / maxSubstep)))
        let dt = durationHours / Double(steps)

        var x = state.x
        var xc = state.xc
        var n = min(1.0, max(0.0, state.n))

        for _ in 0 ..< steps {
            let (dx1, dxc1, dn1) = derivatives(x: x, xc: xc, n: n, alpha: alpha)
            let (dx2, dxc2, dn2) = derivatives(
                x: x + 0.5 * dt * dx1,
                xc: xc + 0.5 * dt * dxc1,
                n: clamp01(n + 0.5 * dt * dn1),
                alpha: alpha
            )
            let (dx3, dxc3, dn3) = derivatives(
                x: x + 0.5 * dt * dx2,
                xc: xc + 0.5 * dt * dxc2,
                n: clamp01(n + 0.5 * dt * dn2),
                alpha: alpha
            )
            let (dx4, dxc4, dn4) = derivatives(
                x: x + dt * dx3,
                xc: xc + dt * dxc3,
                n: clamp01(n + dt * dn3),
                alpha: alpha
            )

            x += (dt / 6.0) * (dx1 + 2 * dx2 + 2 * dx3 + dx4)
            xc += (dt / 6.0) * (dxc1 + 2 * dxc2 + 2 * dxc3 + dxc4)
            n = clamp01(n + (dt / 6.0) * (dn1 + 2 * dn2 + 2 * dn3 + dn4))
        }

        // Guard against any pathological numerical blowup.
        let r = hypot(x, xc)
        if !r.isFinite || r > 4.0 || r < 0.05 {
            let angle = state.phaseRadians + (durationHours / 24.0) * 2.0 * .pi
            x = -cos(angle)
            xc = sin(angle)
        }

        return CircadianTwinState(
            x: x,
            xc: xc,
            n: n,
            timestamp: state.timestamp.addingTimeInterval(durationHours * 3600.0)
        )
    }

    /// Photoreceptor activation rate α (1/min) at `lux`.
    private static func activation(lux: Double) -> Double {
        alpha0 * pow(lux / i0, p) * (lux / (lux + 100.0))
    }

    private static func derivatives(
        x: Double,
        xc: Double,
        n: Double,
        alpha: Double
    ) -> (dx: Double, dxc: Double, dn: Double) {
        // Process L drive B (per hour)
        let bHat = g * (1.0 - n) * alpha
        let b = bHat * (1.0 - 0.4 * x) * (1.0 - 0.4 * xc)

        let omega = .pi / 12.0

        let dx = omega * (xc + b)
        let dxc = omega * (mu * (xc - (4.0 / 3.0) * xc * xc * xc) - x * (periodTerm + k * b))
        // dn/dt in hours^-1 (alpha0 and beta are min^-1)
        let dn = 60.0 * (alpha * (1.0 - n) - beta * n)
        return (dx, dxc, dn)
    }

    private static func clamp01(_ v: Double) -> Double {
        min(1.0, max(0.0, v))
    }

    /// Computes recommended Morning EDR Phototherapy boost intensity (0...1)
    /// when the user is in the morning phase-advance window and ambient light is below 250 m-EDI lux.
    /// The body clock's advance zone opens an hour or more before the wake time. Until then it is night, and the screen stays dark.
    static func morningDawnBoostIntensity(
        twin: CircadianTwinState,
        phase: Phase,
        roomMEDI: Double,
        edrHeadroom: Double,
        enabled: Bool
    ) -> Double {
        guard enabled, edrHeadroom > 1.05,
              phase == .morning || (phase == .day && twin.prcZone == .phaseAdvance)
        else {
            return 0.0
        }
        // If room already has >= 250 m-EDI lux (e.g. sunlit window), no artificial boost needed.
        let deficit = max(0.0, (250.0 - max(0.0, roomMEDI)) / 250.0)
        guard deficit > 0.05 else { return 0.0 }
        // Taper smoothly within the phase-advance window (peak 1.5h–4.5h after CBTmin).
        let h = twin.hoursSinceCBTMin
        let windowWeight: Double
        if CircadianPRCZone.advanceHours.contains(h) {
            let center = 3.0
            let dist = abs(h - center) / 3.0
            windowWeight = max(0.25, 1.0 - 0.75 * dist * dist)
        } else {
            windowWeight = phase == .morning ? 0.65 : 0.0
        }
        return min(1.0, max(0.0, deficit * windowWeight))
    }
}

// MARK: - Pure Functional Photonics Kernel

struct PhotonDisplayInput: Equatable, Sendable {
    var id: CGDirectDisplayID
    var primaries: DisplayPrimaries
    var override: DisplayProfileOverride
    /// Peak white before Ember dims it. Read from a backlight Ember has already lowered, the dim would count twice.
    var estimatedMaxNits: Double
    var screenSample: ScreenLuminanceSample?
}

struct PhotonKernelInputs: Equatable, Sendable {
    var now: Date
    var calendar: Calendar
    var enabled: Bool
    var isPaused: Bool
    var peekingTrueColor: Bool
    var darkroomEnabled: Bool
    var bradfordEnabled: Bool
    var hardwareDimmingEnabled: Bool
    var thermostatEnabled: Bool
    var ambientFusionEnabled: Bool
    var dawnBoostEnabled: Bool
    var perDisplayBypassEnabled: Bool
    var colorAppActive: Bool
    var colorBypassDisplayID: CGDirectDisplayID?
    var wake: ClockTime
    var bed: ClockTime
    var sunrise: Date?
    var sunset: Date?
    var strength: NightStrength
    var nightNowActive: Bool
    var contextOverride: ContextOverride
    var manualKelvinOffset: Double
    var manualDimOffset: Double
    var roomSample: AmbientSpectralSample?
    var twin: CircadianTwinState
    var edrHeadroom: Double
    var displays: [PhotonDisplayInput]
    /// Every display the color app has a window on. When empty, `colorBypassDisplayID` decides.
    var colorBypassDisplayIDs: Set<CGDirectDisplayID> = []
}

/// Which displays show true color while a color app is in front.
enum ColorBypass {
    /// With per-display bypass on, only the displays the app is on. When none are known, every display.
    static func applies(
        to displayID: CGDirectDisplayID,
        hosts: Set<CGDirectDisplayID>,
        perDisplay: Bool,
        colorAppActive: Bool
    ) -> Bool {
        colorAppActive && (!perDisplay || hosts.isEmpty || hosts.contains(displayID))
    }
}

struct PhotonDisplayPlan: Equatable, Sendable {
    var displayID: CGDirectDisplayID
    var target: DisplayEngine.Target
    var metamericMatrix: ColorScience.Matrix3x3
    var estimatedScreenMEDI: Double
    var darkContentRelief: Bool
    var glareClamped: Bool
    /// Pinned to true color, or showing a color app.
    var isBypassed: Bool = false
    /// Linear light that gets through a gamma table set to `target`, for `SpectralScience`.
    var light: LightGains = LightGains(r: 1, g: 1, b: 1)
}

struct PhotonPlan: Equatable, Sendable {
    var lightState: LightState
    var baseTarget: DisplayEngine.Target
    var displayPlans: [CGDirectDisplayID: PhotonDisplayPlan]
    var dawnBoostIntensity: Double
    var estimatedTotalMEDI: Double
    var ceilingMEDI: Double
    var roomCommand: RoomLightCommand
    /// What `baseTarget` would be if nobody were peeking: the look around a loupe or a true-color aperture.
    var surroundTarget: DisplayEngine.Target = .neutral
}

/// Pure, side-effect-free reducer for Ember's entire optical pipeline.
/// Given immutable inputs, deterministically produces the exact optical plan for every display.
enum PhotonKernel {
    static func evaluate(_ input: PhotonKernelInputs) -> PhotonPlan {
        var lightState = Schedule.state(
            now: input.now,
            calendar: input.calendar,
            wake: input.wake,
            bed: input.bed,
            sunrise: input.sunrise,
            sunset: input.sunset,
            strength: input.strength
        )
        if input.nightNowActive, lightState.phase != .night {
            lightState = Schedule.state(
                elapsed: lightState.plan.awakeMinutes,
                plan: lightState.plan,
                strength: input.strength
            )
        }

        let ceiling = MelanopicThermostat.ceilingMEDI(phase: lightState.phase, strength: input.strength)
        let roomMEDI = input.roomSample?.melanopicEDI ?? 0.0
        let running = input.enabled && !input.isPaused

        // The lamps follow the schedule, the room and the user's nudges. The screen also follows the app in front.
        var roomTarget = DisplayEngine.Target.neutral
        var screenTarget = DisplayEngine.Target.neutral
        if running {
            roomTarget = DisplayEngine.Target(lightState)
            if let room = input.roomSample {
                roomTarget = AmbientFusion.adjust(
                    target: roomTarget,
                    phase: lightState.phase,
                    lux: room.lux,
                    enabled: input.ambientFusionEnabled
                )
            }
            let look = input.contextOverride.target ?? roomTarget
            // An app set to true color keeps it. The nudges are for the schedule's light.
            let isTrueColorApp = input.contextOverride != .none && DisplayEngine.isNeutral(look)
            screenTarget = isTrueColorApp ? .neutral : nudged(look, by: input)
            roomTarget = nudged(roomTarget, by: input)
        }
        let surroundTarget = darkened(screenTarget, by: input)
        let peeking = input.peekingTrueColor
        let baseTarget = peeking ? .neutral : surroundTarget

        var hosts = input.colorBypassDisplayIDs
        if hosts.isEmpty, let host = input.colorBypassDisplayID {
            hosts = [host]
        }
        var displayPlans: [CGDirectDisplayID: PhotonDisplayPlan] = [:]
        displayPlans.reserveCapacity(input.displays.count)
        var maxScreenMEDI = 0.0

        for display in input.displays {
            let bypassed = display.override.pinnedTrueColor || ColorBypass.applies(
                to: display.id,
                hosts: hosts,
                perDisplay: input.perDisplayBypassEnabled,
                colorAppActive: input.colorAppActive
            )
            let steered = running && !peeking && !bypassed
            var target = steered ? screenTarget : .neutral
            if steered, display.override.kelvinOffset != 0 || display.override.dimOffset != 0 {
                target.kelvin = min(8000.0, max(1200.0, target.kelvin + display.override.kelvinOffset))
                target.dim = min(1.0, max(0.1, target.dim + display.override.dimOffset))
            }
            target = darkened(target, by: input)

            // True color, a pause and a thermostat that is off still light the eye, so every display gets an estimate.
            let optics = PrimaryOpticalCache.optics(for: display.primaries)
            let load = ScreenMelanopicLoad(
                optics: optics,
                sample: display.screenSample ?? .neutralDesktop,
                displayNits: display.estimatedMaxNits,
                useBradford: input.bradfordEnabled
            )
            let screenMEDI: Double
            var darkRelief = false
            var glareClamped = false
            if steered, input.thermostatEnabled, !input.darkroomEnabled, input.contextOverride == .none,
               let sample = display.screenSample
            {
                let regulated = MelanopicThermostat.regulate(
                    baseTarget: target,
                    phase: lightState.phase,
                    strength: input.strength,
                    screenSample: sample,
                    load: load,
                    roomSample: input.roomSample
                )
                target = regulated.target
                screenMEDI = regulated.estimatedScreenMEDI
                darkRelief = regulated.darkContentReliefActive
                glareClamped = regulated.glareClampActive
            } else {
                screenMEDI = load.medi(kelvin: target.kelvin, dim: target.dim, darkroomMix: target.darkroomMix)
            }

            maxScreenMEDI = max(maxScreenMEDI, screenMEDI)
            displayPlans[display.id] = PhotonDisplayPlan(
                displayID: display.id,
                target: target,
                metamericMatrix: MelanopicScience.metamericMatrix(
                    kelvin: target.kelvin, dim: target.dim, darkroom: target.darkroomMix >= 0.999, optics: optics
                ),
                estimatedScreenMEDI: screenMEDI,
                darkContentRelief: darkRelief,
                glareClamped: glareClamped,
                isBypassed: bypassed,
                light: optics.light(
                    kelvin: target.kelvin,
                    dim: target.dim,
                    darkroomMix: target.darkroomMix,
                    useBradford: input.bradfordEnabled,
                    gamma: 2.2
                )
            )
        }

        // The halo would paint over a color app, over Night Now, and over the dark it is meant to leave alone.
        let showsHalo = running && !peeking && !input.colorAppActive && !input.nightNowActive
            && !input.darkroomEnabled && baseTarget.darkroomMix == 0
        let dawnBoost = showsHalo
            ? CircadianTwin.morningDawnBoostIntensity(
                twin: input.twin,
                phase: lightState.phase,
                roomMEDI: roomMEDI,
                edrHeadroom: input.edrHeadroom,
                enabled: input.dawnBoostEnabled
            )
            : 0.0

        return PhotonPlan(
            lightState: lightState,
            baseTarget: baseTarget,
            displayPlans: displayPlans,
            dawnBoostIntensity: dawnBoost,
            estimatedTotalMEDI: maxScreenMEDI + roomMEDI,
            ceilingMEDI: ceiling,
            roomCommand: RoomLightCommand(
                kelvin: roomTarget.kelvin,
                dim: roomTarget.dim,
                phase: lightState.phase,
                // As on the screen: by day there is no tint to turn red, and the lamps stay white.
                darkroom: running && input.darkroomEnabled && !DisplayEngine.isNeutral(roomTarget)
            ),
            surroundTarget: surroundTarget
        )
    }

    /// Applies the user's warmth and dim nudges. A darkroom app profile keeps its mix.
    private static func nudged(_ target: DisplayEngine.Target, by input: PhotonKernelInputs) -> DisplayEngine.Target {
        var target = target
        if input.manualKelvinOffset != 0 || input.manualDimOffset != 0 {
            target.kelvin = min(Schedule.dayKelvin, max(1200, target.kelvin + input.manualKelvinOffset))
            target.dim = min(1.0, max(0.2, target.dim + input.manualDimOffset))
        }
        return target
    }

    /// The Darkroom switch turns a tint pure red. Where there is none, as by day, true color stays.
    private static func darkened(_ target: DisplayEngine.Target, by input: PhotonKernelInputs) -> DisplayEngine.Target {
        var target = target
        if input.darkroomEnabled, !DisplayEngine.isNeutral(target) {
            target.darkroomMix = 1
        }
        return target
    }
}
