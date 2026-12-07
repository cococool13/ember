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
    /// Matches published CIE S 026 Planckian m-DER & sRGB/P3 primary weights:
    /// Red ≈ 2.5%, Green ≈ 35% (500–530 nm tail), Blue ≈ 62.5% (455–480 nm peak).
    static func melanopicEDIFromXYZ(_ xyz: ColorScience.Vector3) -> Double {
        let raw = -0.310 * xyz.x + 0.680 * xyz.y + 0.920 * xyz.z
        // D65 normalization: -0.310(0.95047) + 0.680(1.0) + 0.920(1.08883) = 1.38708
        let normalized = raw / 1.38708
        return max(0.0, normalized)
    }

    /// Melanopic Daylight Efficacy Ratio (m-DER) from Correlated Color Temperature.
    /// 6500K D65 ≈ 1.00, 4000K ≈ 0.62, 2700K ≈ 0.41, 1800K ≈ 0.22, 1200K ≈ 0.09.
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
        guard let rgbToXYZ = primaries.rgbToXYZMatrix() else {
            return ColorScience.Vector3(x: 0.04, y: 0.44, z: 0.52)
        }
        let rXYZ = rgbToXYZ * ColorScience.Vector3(x: 1, y: 0, z: 0)
        let gXYZ = rgbToXYZ * ColorScience.Vector3(x: 0, y: 1, z: 0)
        let bXYZ = rgbToXYZ * ColorScience.Vector3(x: 0, y: 0, z: 1)

        let mr = melanopicEDIFromXYZ(rXYZ)
        let mg = melanopicEDIFromXYZ(gXYZ)
        let mb = melanopicEDIFromXYZ(bXYZ)
        let total = max(1e-6, mr + mg + mb)
        return ColorScience.Vector3(x: mr / total, y: mg / total, z: mb / total)
    }

    /// Estimates corneal Melanopic EDI (lux at the user's eye) emitted by a display.
    /// - Parameters:
    ///   - sample: Downsampled mean linear RGB of pixels currently on screen.
    ///   - primaries: Display ICC primaries.
    ///   - displayNits: Current physical peak white luminance of the panel (cd/m²).
    ///   - gains: Applied channel gains (after Ember's optical transform).
    ///   - viewingSolidAngleSr: Solid angle subtended by the display at typical viewing distance (~0.32 sr for 14-16" laptop at 55 cm).
    static func screenMelanopicEDI(
        sample: ScreenLuminanceSample,
        primaries: DisplayPrimaries,
        displayNits: Double,
        gains: RGBGains,
        viewingSolidAngleSr: Double = 0.32
    ) -> Double {
        let weights = primaryMelanopicWeights(for: primaries)
        let emittedR = max(0, sample.meanLinearR) * max(0, gains.r)
        let emittedG = max(0, sample.meanLinearG) * max(0, gains.g)
        let emittedB = max(0, sample.meanLinearB) * max(0, gains.b)
        let melanopicFraction = emittedR * weights.x + emittedG * weights.y + emittedB * weights.z
        // Illuminance at the cornea E_v (lux) ≈ L (cd/m²) * Ω (sr) * cos(θ)
        let cornealIlluminanceFactor = max(0, displayNits) * max(0.05, viewingSolidAngleSr)
        return max(0.0, melanopicFraction * cornealIlluminanceFactor)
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
        let d = min(1.0, max(0.0, dim))
        if darkroom {
            return ColorScience.Matrix3x3(
                m00: d, m01: 0, m02: 0,
                m10: 0, m11: 0, m12: 0,
                m20: 0, m21: 0, m22: 0
            )
        }
        let gains = ColorScience.bradfordGains(kelvin: kelvin, primaries: primaries)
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
        let ceiling = ceilingMEDI(phase: phase, strength: strength)
        let roomMEDI = roomSample?.melanopicEDI ?? 0.0

        // During morning/day we never suppress melanopic light.
        guard phase == .evening || phase == .night else {
            let gains = ColorScience.channelGains(
                kelvin: baseTarget.kelvin,
                dim: baseTarget.dim,
                darkroom: false,
                primaries: primaries,
                useBradford: true
            )
            let screenMEDI = MelanopicScience.screenMelanopicEDI(
                sample: screenSample,
                primaries: primaries,
                displayNits: displayNits,
                gains: gains
            )
            return ThermostatResult(
                target: baseTarget,
                estimatedScreenMEDI: screenMEDI,
                estimatedTotalMEDI: screenMEDI + roomMEDI,
                ceilingMEDI: ceiling,
                darkContentReliefActive: false,
                glareClampActive: false
            )
        }

        // First measure m-EDI at the scheduled base target.
        let baseGains = ColorScience.channelGains(
            kelvin: baseTarget.kelvin,
            dim: baseTarget.dim,
            darkroom: false,
            primaries: primaries,
            useBradford: true
        )
        let baseScreenMEDI = MelanopicScience.screenMelanopicEDI(
            sample: screenSample,
            primaries: primaries,
            displayNits: displayNits,
            gains: baseGains
        )

        // Case 1: Dark-mode relief! If screen is dark (low glare, well under ceiling),
        // we can relax warmth partway toward crisp neutral (up to +1400K, never past 4800K)
        // while keeping screen m-EDI strictly <= 0.90 * ceiling.
        if baseScreenMEDI < ceiling * 0.85 && screenSample.brightPixelFraction < 0.20 {
            let maxReliefKelvin = min(4800.0, baseTarget.kelvin + 1400.0)
            let maxReliefDim = min(0.92, baseTarget.dim + 0.14)
            var lo = 0.0
            var hi = 1.0
            for _ in 0 ..< 8 {
                let mid = 0.5 * (lo + hi)
                let candK = Schedule.blendKelvin(baseTarget.kelvin, maxReliefKelvin, mid)
                let candD = Schedule.lerp(baseTarget.dim, maxReliefDim, mid)
                let g = ColorScience.channelGains(kelvin: candK, dim: candD, darkroom: false, primaries: primaries, useBradford: true)
                let m = MelanopicScience.screenMelanopicEDI(sample: screenSample, primaries: primaries, displayNits: displayNits, gains: g)
                if m <= ceiling * 0.90 {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            if lo > 0.08 {
                let relieved = DisplayEngine.Target(
                    kelvin: Schedule.blendKelvin(baseTarget.kelvin, maxReliefKelvin, lo),
                    dim: Schedule.lerp(baseTarget.dim, maxReliefDim, lo)
                )
                let g = ColorScience.channelGains(kelvin: relieved.kelvin, dim: relieved.dim, darkroom: false, primaries: primaries, useBradford: true)
                let m = MelanopicScience.screenMelanopicEDI(sample: screenSample, primaries: primaries, displayNits: displayNits, gains: g)
                return ThermostatResult(
                    target: relieved,
                    estimatedScreenMEDI: m,
                    estimatedTotalMEDI: m + roomMEDI,
                    ceilingMEDI: ceiling,
                    darkContentReliefActive: true,
                    glareClampActive: false
                )
            }
        }

        // Case 2: White-page flashbang clamp! If screen m-EDI (or combined retinal m-EDI on bright pages)
        // exceeds the biological ceiling, binary-search the minimum extra warmth + dim attenuation.
        let screenBudget = screenSample.brightPixelFraction > 0.50
            ? max(1.0, ceiling - roomMEDI * 0.75)
            : ceiling
        if baseScreenMEDI > screenBudget {
            let floorKelvin = max(1350.0, min(baseTarget.kelvin, 1700.0))
            let floorDim = max(0.22, baseTarget.dim * 0.42)
            var lo = 0.0
            var hi = 1.0
            for _ in 0 ..< 10 {
                let mid = 0.5 * (lo + hi)
                let candK = Schedule.blendKelvin(baseTarget.kelvin, floorKelvin, mid)
                let candD = Schedule.lerp(baseTarget.dim, floorDim, mid)
                let g = ColorScience.channelGains(kelvin: candK, dim: candD, darkroom: false, primaries: primaries, useBradford: true)
                let m = MelanopicScience.screenMelanopicEDI(sample: screenSample, primaries: primaries, displayNits: displayNits, gains: g)
                if m <= screenBudget {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            let clamped = DisplayEngine.Target(
                kelvin: Schedule.blendKelvin(baseTarget.kelvin, floorKelvin, hi),
                dim: Schedule.lerp(baseTarget.dim, floorDim, hi)
            )
            let g = ColorScience.channelGains(kelvin: clamped.kelvin, dim: clamped.dim, darkroom: false, primaries: primaries, useBradford: true)
            let m = MelanopicScience.screenMelanopicEDI(sample: screenSample, primaries: primaries, displayNits: displayNits, gains: g)
            return ThermostatResult(
                target: clamped,
                estimatedScreenMEDI: m,
                estimatedTotalMEDI: m + roomMEDI,
                ceilingMEDI: ceiling,
                darkContentReliefActive: false,
                glareClampActive: true
            )
        }

        return ThermostatResult(
            target: baseTarget,
            estimatedScreenMEDI: baseScreenMEDI,
            estimatedTotalMEDI: baseScreenMEDI + roomMEDI,
            ceilingMEDI: ceiling,
            darkContentReliefActive: false,
            glareClampActive: false
        )
    }
}

// MARK: - Zero-Wearable Circadian Twin (Forger-Jewett-Kronauer 1999 Limit-Cycle Oscillator)

enum CircadianPRCZone: String, Equatable, Sendable {
    case phaseAdvance // Morning: bright melanopic light advances clock & anchors wakefulness
    case deadZone     // Midday: light maintains alertness with minimal phase shift
    case phaseDelay   // Evening/Night: bright melanopic light delays DLMO & harms sleep
}

/// Real-time mathematical model of the human suprachiasmatic nucleus (SCN) pacemaker
/// using the Forger-Jewett-Kronauer (1999) limit-cycle oscillator with Process L phototransduction.
struct CircadianTwinState: Codable, Equatable, Sendable {
    /// Core pacemaker variable x (minimum corresponds to CBTmin).
    var x: Double
    /// Complementary pacemaker variable x_c.
    var xc: Double
    /// Fraction of activated retinal photoreceptors n ∈ [0, 1].
    var n: Double
    /// Timestamp of the last integration step.
    var timestamp: Date

    /// Default entrained state for a typical 7:00 AM wake / 11:00 PM bed sleeper at midnight.
    static func entrained(at date: Date, wakeHour: Double = 7.0) -> CircadianTwinState {
        // CBTmin occurs roughly 2 hours before habitual wake.
        let cbtMinHour = (wakeHour - 2.0).truncatingRemainder(dividingBy: 24.0)
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: date)
        let currentHour = Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
        // Phase angle θ = 0 at CBTmin (x = -1, xc = 0).
        let hoursSinceCBTMin = (currentHour - cbtMinHour + 24.0).truncatingRemainder(dividingBy: 24.0)
        let theta = (hoursSinceCBTMin / 24.0) * 2.0 * .pi
        return CircadianTwinState(
            x: -cos(theta),
            xc: sin(theta),
            n: 0.0,
            timestamp: date
        )
    }

    /// Current circadian phase angle in radians [0, 2π), where 0 = CBTmin.
    var phaseRadians: Double {
        let raw = atan2(xc, -x)
        return raw < 0 ? raw + 2.0 * .pi : raw
    }

    /// Hours elapsed since CBTmin in [0, 24).
    var hoursSinceCBTMin: Double {
        (phaseRadians / (2.0 * .pi)) * 24.0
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
        let h = hoursSinceCBTMin
        if h >= 0.5 && h <= 6.5 {
            return .phaseAdvance
        }
        if h > 6.5 && h < 16.5 {
            return .deadZone
        }
        return .phaseDelay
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

    /// Integrates the Forger-Jewett-Kronauer ODEs forward by `durationHours` under `melanopicLux`
    /// using 4th-order Runge-Kutta (RK4) with <= 10-minute substeps for numerical stability.
    static func step(
        state: CircadianTwinState,
        melanopicLux: Double,
        durationHours: Double
    ) -> CircadianTwinState {
        guard durationHours > 0, durationHours.isFinite else { return state }
        let safeLux = melanopicLux.isFinite ? max(0.0, melanopicLux) : 0.0
        let maxSubstep = 1.0 / 6.0 // 10 minutes
        let steps = max(1, Int(ceil(durationHours / maxSubstep)))
        let dt = durationHours / Double(steps)

        var x = state.x
        var xc = state.xc
        var n = min(1.0, max(0.0, state.n))

        for _ in 0 ..< steps {
            let (dx1, dxc1, dn1) = derivatives(x: x, xc: xc, n: n, lux: safeLux)
            let (dx2, dxc2, dn2) = derivatives(
                x: x + 0.5 * dt * dx1,
                xc: xc + 0.5 * dt * dxc1,
                n: clamp01(n + 0.5 * dt * dn1),
                lux: safeLux
            )
            let (dx3, dxc3, dn3) = derivatives(
                x: x + 0.5 * dt * dx2,
                xc: xc + 0.5 * dt * dxc2,
                n: clamp01(n + 0.5 * dt * dn2),
                lux: safeLux
            )
            let (dx4, dxc4, dn4) = derivatives(
                x: x + dt * dx3,
                xc: xc + dt * dxc3,
                n: clamp01(n + dt * dn3),
                lux: safeLux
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

    private static func derivatives(
        x: Double,
        xc: Double,
        n: Double,
        lux: Double
    ) -> (dx: Double, dxc: Double, dn: Double) {
        let alpha = alpha0 * pow(lux / i0, p) * (lux / (lux + 100.0))
        // Process L drive B (per hour)
        let bHat = g * (1.0 - n) * alpha
        let b = bHat * (1.0 - 0.4 * x) * (1.0 - 0.4 * xc)

        let omega = .pi / 12.0
        let periodTerm = pow(24.0 / (0.99669 * tauX), 2.0)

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
    static func morningDawnBoostIntensity(
        twin: CircadianTwinState,
        phase: Phase,
        roomMEDI: Double,
        edrHeadroom: Double,
        enabled: Bool
    ) -> Double {
        guard enabled, edrHeadroom > 1.05, phase == .morning || twin.prcZone == .phaseAdvance else {
            return 0.0
        }
        // If room already has >= 250 m-EDI lux (e.g. sunlit window), no artificial boost needed.
        let deficit = max(0.0, (250.0 - max(0.0, roomMEDI)) / 250.0)
        guard deficit > 0.05 else { return 0.0 }
        // Taper smoothly within the phase-advance window (peak 1.5h–4.5h after CBTmin).
        let h = twin.hoursSinceCBTMin
        let windowWeight: Double
        if h >= 0.5 && h <= 6.5 {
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
}

struct PhotonDisplayPlan: Equatable, Sendable {
    var displayID: CGDirectDisplayID
    var target: DisplayEngine.Target
    var metamericMatrix: ColorScience.Matrix3x3
    var estimatedScreenMEDI: Double
    var darkContentRelief: Bool
    var glareClamped: Bool
}

struct PhotonPlan: Equatable, Sendable {
    var lightState: LightState
    var baseTarget: DisplayEngine.Target
    var displayPlans: [CGDirectDisplayID: PhotonDisplayPlan]
    var dawnBoostIntensity: Double
    var estimatedTotalMEDI: Double
    var ceilingMEDI: Double
    var roomCommand: RoomLightCommand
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

        guard input.enabled, !input.isPaused else {
            let neutralMatrix = ColorScience.Matrix3x3(
                m00: 1, m01: 0, m02: 0,
                m10: 0, m11: 1, m12: 0,
                m20: 0, m21: 0, m22: 1
            )
            var plans: [CGDirectDisplayID: PhotonDisplayPlan] = [:]
            for d in input.displays {
                plans[d.id] = PhotonDisplayPlan(
                    displayID: d.id,
                    target: .neutral,
                    metamericMatrix: neutralMatrix,
                    estimatedScreenMEDI: 0,
                    darkContentRelief: false,
                    glareClamped: false
                )
            }
            return PhotonPlan(
                lightState: lightState,
                baseTarget: .neutral,
                displayPlans: plans,
                dawnBoostIntensity: 0,
                estimatedTotalMEDI: roomMEDI,
                ceilingMEDI: ceiling,
                roomCommand: RoomLightCommand(kelvin: Schedule.dayKelvin, dim: 1.0, phase: lightState.phase, darkroom: false)
            )
        }

        var baseTarget = input.contextOverride.target ?? DisplayEngine.Target(lightState)
        if let room = input.roomSample, input.contextOverride == .none {
            baseTarget = AmbientFusion.adjust(
                target: baseTarget,
                phase: lightState.phase,
                lux: room.lux,
                enabled: input.ambientFusionEnabled
            )
        }
        if input.manualKelvinOffset != 0 || input.manualDimOffset != 0 {
            baseTarget = DisplayEngine.Target(
                kelvin: min(Schedule.dayKelvin, max(1200, baseTarget.kelvin + input.manualKelvinOffset)),
                dim: min(1.0, max(0.2, baseTarget.dim + input.manualDimOffset))
            )
        }
        if input.peekingTrueColor {
            baseTarget = .neutral
        }

        let darkroom = input.darkroomEnabled && !input.peekingTrueColor
        var displayPlans: [CGDirectDisplayID: PhotonDisplayPlan] = [:]
        var maxScreenMEDI = 0.0

        for display in input.displays {
            var target = baseTarget
            let bypassed = display.override.pinnedTrueColor
                || (input.colorAppActive && (!input.perDisplayBypassEnabled || input.colorBypassDisplayID == nil || input.colorBypassDisplayID == display.id))

            var darkRelief = false
            var glareClamped = false
            var screenMEDI = 0.0

            if bypassed || input.peekingTrueColor {
                target = .neutral
            } else {
                if display.override.kelvinOffset != 0 || display.override.dimOffset != 0 {
                    target = DisplayEngine.Target(
                        kelvin: min(8000.0, max(1200.0, target.kelvin + display.override.kelvinOffset)),
                        dim: min(1.0, max(0.1, target.dim + display.override.dimOffset))
                    )
                }

                if input.thermostatEnabled, !darkroom, input.contextOverride == .none,
                   let sample = display.screenSample
                {
                    let regulated = MelanopicThermostat.regulate(
                        baseTarget: target,
                        phase: lightState.phase,
                        strength: input.strength,
                        screenSample: sample,
                        primaries: display.primaries,
                        displayNits: display.estimatedMaxNits,
                        roomSample: input.roomSample
                    )
                    target = regulated.target
                    screenMEDI = regulated.estimatedScreenMEDI
                    darkRelief = regulated.darkContentReliefActive
                    glareClamped = regulated.glareClampActive
                } else if let sample = display.screenSample {
                    let gains = ColorScience.channelGains(
                        kelvin: target.kelvin,
                        dim: target.dim,
                        darkroom: darkroom,
                        primaries: display.primaries,
                        useBradford: input.bradfordEnabled
                    )
                    screenMEDI = MelanopicScience.screenMelanopicEDI(
                        sample: sample,
                        primaries: display.primaries,
                        displayNits: display.estimatedMaxNits,
                        gains: gains
                    )
                }
            }

            maxScreenMEDI = max(maxScreenMEDI, screenMEDI)
            let matrix = MelanopicScience.metamericMatrix(
                kelvin: target.kelvin,
                dim: target.dim,
                darkroom: darkroom,
                primaries: display.primaries
            )
            displayPlans[display.id] = PhotonDisplayPlan(
                displayID: display.id,
                target: target,
                metamericMatrix: matrix,
                estimatedScreenMEDI: screenMEDI,
                darkContentRelief: darkRelief,
                glareClamped: glareClamped
            )
        }

        let dawnBoost = darkroom || input.peekingTrueColor
            ? 0.0
            : CircadianTwin.morningDawnBoostIntensity(
                twin: input.twin,
                phase: lightState.phase,
                roomMEDI: roomMEDI,
                edrHeadroom: input.edrHeadroom,
                enabled: input.dawnBoostEnabled
            )

        return PhotonPlan(
            lightState: lightState,
            baseTarget: baseTarget,
            displayPlans: displayPlans,
            dawnBoostIntensity: dawnBoost,
            estimatedTotalMEDI: maxScreenMEDI + roomMEDI,
            ceilingMEDI: ceiling,
            roomCommand: RoomLightCommand(
                kelvin: baseTarget.kelvin,
                dim: baseTarget.dim,
                phase: lightState.phase,
                darkroom: darkroom
            )
        )
    }
}
