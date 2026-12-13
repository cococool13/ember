import ColorSync
import CoreGraphics
import Foundation

struct RGBGains: Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
}

/// CIE 1931 xy chromaticity coordinates of a display's RGB primaries and white point.
struct DisplayPrimaries: Hashable, Sendable {
    struct Chromaticity: Hashable, Sendable {
        var x: Double
        var y: Double
    }

    var red: Chromaticity
    var green: Chromaticity
    var blue: Chromaticity
    var whitePoint: Chromaticity

    /// Standard sRGB / Rec. 709 primaries with D65 white point.
    static let sRGB = DisplayPrimaries(
        red: Chromaticity(x: 0.6400, y: 0.3300),
        green: Chromaticity(x: 0.3000, y: 0.6000),
        blue: Chromaticity(x: 0.1500, y: 0.0600),
        whitePoint: Chromaticity(x: 0.31271, y: 0.32902)
    )

    /// Apple Display P3 wide-gamut primaries with D65 white point.
    static let displayP3 = DisplayPrimaries(
        red: Chromaticity(x: 0.6800, y: 0.3200),
        green: Chromaticity(x: 0.2650, y: 0.6900),
        blue: Chromaticity(x: 0.1500, y: 0.0600),
        whitePoint: Chromaticity(x: 0.31271, y: 0.32902)
    )

    /// Reads the display's ColorSync ICC profile and falls back to `.displayP3` for built-in Apple displays
    /// or `.sRGB` otherwise.
    static func fromDisplay(_ displayID: CGDirectDisplayID) -> DisplayPrimaries {
        let fallback: DisplayPrimaries = CGDisplayIsBuiltin(displayID) != 0 ? .displayP3 : .sRGB
        guard let profile = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue() else {
            return fallback
        }
        return fromProfile(profile) ?? fallback
    }

    /// Nil when the profile has no `rXYZ`, `gXYZ`, `bXYZ` and `wtpt`, or they don't describe a usable gamut.
    static func fromProfile(_ profile: ColorSyncProfile) -> DisplayPrimaries? {
        guard let red = parseXYZTag(profile: profile, signature: "rXYZ"),
              let green = parseXYZTag(profile: profile, signature: "gXYZ"),
              let blue = parseXYZTag(profile: profile, signature: "bXYZ"),
              let white = parseXYZTag(profile: profile, signature: "wtpt")
        else {
            return nil
        }
        let chad = tag(profile, "chad").flatMap { parseChadTag(data: $0) }
        return native(red: red, green: green, blue: blue, white: white, chad: chad)
    }

    /// The display's own primaries, from the D50-adapted colorants an ICC profile stores. Taken as they are, those
    /// colorants put the white of an untouched Display P3 panel near 5000 K.
    ///
    /// ICC v4 profiles include the matrix that adapted them (`chad`, native to D50), so this inverts it. ICC v2 profiles
    /// such as Apple's sRGB have no `chad` and keep the real white in `wtpt`, so this runs Bradford from the white the
    /// colorants add up to back to that one.
    static func native(
        red: (x: Double, y: Double, z: Double),
        green: (x: Double, y: Double, z: Double),
        blue: (x: Double, y: Double, z: Double),
        white: (x: Double, y: Double, z: Double),
        chad: ColorScience.Matrix3x3?
    ) -> DisplayPrimaries? {
        let r = ColorScience.Vector3(x: red.x, y: red.y, z: red.z)
        let g = ColorScience.Vector3(x: green.x, y: green.y, z: green.z)
        let b = ColorScience.Vector3(x: blue.x, y: blue.y, z: blue.z)
        let sum = ColorScience.Vector3(x: r.x + g.x + b.x, y: r.y + g.y + b.y, z: r.z + g.z + b.z)
        let toNative = chad?.inverted() ?? ColorScience.bradfordAdaptation(
            from: sum,
            to: ColorScience.Vector3(x: white.x, y: white.y, z: white.z)
        )
        guard let redXY = chromaticity(from: toNative * r),
              let greenXY = chromaticity(from: toNative * g),
              let blueXY = chromaticity(from: toNative * b),
              let whiteXY = chromaticity(from: toNative * sum)
        else {
            return nil
        }
        let candidate = DisplayPrimaries(red: redXY, green: greenXY, blue: blueXY, whitePoint: whiteXY)
        return candidate.rgbToXYZMatrix() == nil ? nil : candidate
    }

    /// Parses an ICC `XYZType` tag (20+ bytes: `'XYZ '` signature, 4 reserved bytes,
    /// followed by big-endian s15Fixed16Number X, Y, Z).
    static func parseXYZTag(data: Data) -> (x: Double, y: Double, z: Double)? {
        guard data.count >= 20 else { return nil }
        // Signature 'XYZ ' = 0x58 0x59 0x5A 0x20
        guard
            data[data.startIndex] == 0x58,
            data[data.startIndex + 1] == 0x59,
            data[data.startIndex + 2] == 0x5A,
            data[data.startIndex + 3] == 0x20
        else {
            return nil
        }

        let x = readS15Fixed16(data, offset: 8)
        let y = readS15Fixed16(data, offset: 12)
        let z = readS15Fixed16(data, offset: 16)
        guard x.isFinite, y.isFinite, z.isFinite else { return nil }
        return (x, y, z)
    }

    /// Parses an ICC `sf32` chromatic-adaptation tag: signature, 4 reserved bytes, then nine big-endian
    /// s15Fixed16Numbers, row by row.
    static func parseChadTag(data: Data) -> ColorScience.Matrix3x3? {
        guard data.count >= 44, data.prefix(4).elementsEqual([0x73, 0x66, 0x33, 0x32]) else { return nil }
        let m = (0 ..< 9).map { readS15Fixed16(data, offset: 8 + 4 * $0) }
        return ColorScience.Matrix3x3(
            m00: m[0], m01: m[1], m02: m[2],
            m10: m[3], m11: m[4], m12: m[5],
            m20: m[6], m21: m[7], m22: m[8]
        )
    }

    private static func tag(_ profile: ColorSyncProfile, _ signature: String) -> Data? {
        ColorSyncProfileCopyTag(profile, signature as CFString)?.takeRetainedValue() as Data?
    }

    private static func parseXYZTag(profile: ColorSyncProfile, signature: String) -> (x: Double, y: Double, z: Double)? {
        tag(profile, signature).flatMap { parseXYZTag(data: $0) }
    }

    private static func readS15Fixed16(_ data: Data, offset: Int) -> Double {
        let base = data.startIndex + offset
        let raw = (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
        return Double(Int32(bitPattern: raw)) / 65536.0
    }

    private static func chromaticity(from xyz: ColorScience.Vector3) -> Chromaticity? {
        let sum = xyz.x + xyz.y + xyz.z
        guard sum > 1e-6 else { return nil }
        let cx = xyz.x / sum
        let cy = xyz.y / sum
        // A saturated red sits on the line x + y = 1. Adapted to D50 it ends up a little past it: 1.0014 for P3.
        guard cx > 0, cx < 1, cy > 0, cy < 1, (cx + cy) <= 1.01 else {
            return nil
        }
        return Chromaticity(x: cx, y: cy)
    }

    /// Computes the 3x3 linear RGB -> CIE XYZ matrix for these primaries and white point.
    func rgbToXYZMatrix() -> ColorScience.Matrix3x3? {
        guard red.y > 1e-6, green.y > 1e-6, blue.y > 1e-6, whitePoint.y > 1e-6 else {
            return nil
        }
        let xr = red.x / red.y
        let yr = 1.0
        let zr = (1.0 - red.x - red.y) / red.y

        let xg = green.x / green.y
        let yg = 1.0
        let zg = (1.0 - green.x - green.y) / green.y

        let xb = blue.x / blue.y
        let yb = 1.0
        let zb = (1.0 - blue.x - blue.y) / blue.y

        let columns = ColorScience.Matrix3x3(
            m00: xr, m01: xg, m02: xb,
            m10: yr, m11: yg, m12: yb,
            m20: zr, m21: zg, m22: zb
        )
        guard let invColumns = columns.inverted() else { return nil }

        let whiteXYZ = ColorScience.Vector3(
            x: whitePoint.x / whitePoint.y,
            y: 1.0,
            z: (1.0 - whitePoint.x - whitePoint.y) / whitePoint.y
        )
        let scale = invColumns * whiteXYZ
        guard scale.x > 1e-6, scale.y > 1e-6, scale.z > 1e-6 else { return nil }

        return ColorScience.Matrix3x3(
            m00: xr * scale.x, m01: xg * scale.y, m02: xb * scale.z,
            m10: yr * scale.x, m11: yg * scale.y, m12: yb * scale.z,
            m20: zr * scale.x, m21: zg * scale.y, m22: zb * scale.z
        )
    }
}

enum ColorScience {
    struct Vector3: Equatable, Sendable {
        var x: Double
        var y: Double
        var z: Double
    }

    struct Matrix3x3: Equatable, Sendable {
        var m00: Double, m01: Double, m02: Double
        var m10: Double, m11: Double, m12: Double
        var m20: Double, m21: Double, m22: Double

        static func * (lhs: Matrix3x3, rhs: Vector3) -> Vector3 {
            Vector3(
                x: lhs.m00 * rhs.x + lhs.m01 * rhs.y + lhs.m02 * rhs.z,
                y: lhs.m10 * rhs.x + lhs.m11 * rhs.y + lhs.m12 * rhs.z,
                z: lhs.m20 * rhs.x + lhs.m21 * rhs.y + lhs.m22 * rhs.z
            )
        }

        static func * (lhs: Matrix3x3, rhs: Matrix3x3) -> Matrix3x3 {
            Matrix3x3(
                m00: lhs.m00 * rhs.m00 + lhs.m01 * rhs.m10 + lhs.m02 * rhs.m20,
                m01: lhs.m00 * rhs.m01 + lhs.m01 * rhs.m11 + lhs.m02 * rhs.m21,
                m02: lhs.m00 * rhs.m02 + lhs.m01 * rhs.m12 + lhs.m02 * rhs.m22,
                m10: lhs.m10 * rhs.m00 + lhs.m11 * rhs.m10 + lhs.m12 * rhs.m20,
                m11: lhs.m10 * rhs.m01 + lhs.m11 * rhs.m11 + lhs.m12 * rhs.m21,
                m12: lhs.m10 * rhs.m02 + lhs.m11 * rhs.m12 + lhs.m12 * rhs.m22,
                m20: lhs.m20 * rhs.m00 + lhs.m21 * rhs.m10 + lhs.m22 * rhs.m20,
                m21: lhs.m20 * rhs.m01 + lhs.m21 * rhs.m11 + lhs.m22 * rhs.m21,
                m22: lhs.m20 * rhs.m02 + lhs.m21 * rhs.m12 + lhs.m22 * rhs.m22
            )
        }

        func inverted() -> Matrix3x3? {
            let c00 = m11 * m22 - m12 * m21
            let c01 = -(m10 * m22 - m12 * m20)
            let c02 = m10 * m21 - m11 * m20

            let c10 = -(m01 * m22 - m02 * m21)
            let c11 = m00 * m22 - m02 * m20
            let c12 = -(m00 * m21 - m01 * m20)

            let c20 = m01 * m12 - m02 * m11
            let c21 = -(m00 * m12 - m02 * m10)
            let c22 = m00 * m11 - m01 * m10

            let det = m00 * c00 + m01 * c01 + m02 * c02
            guard abs(det) > 1e-12 else { return nil }
            let inv = 1.0 / det

            return Matrix3x3(
                m00: c00 * inv, m01: c10 * inv, m02: c20 * inv,
                m10: c01 * inv, m11: c11 * inv, m12: c21 * inv,
                m20: c02 * inv, m21: c12 * inv, m22: c22 * inv
            )
        }
    }

    /// Standard Bradford cone-response matrix (CIE XYZ -> LMS).
    private static let bradfordForward = Matrix3x3(
        m00: 0.8951000, m01: 0.2664000, m02: -0.1614000,
        m10: -0.7502000, m11: 1.7135000, m12: 0.0367000,
        m20: 0.0389000, m21: -0.0685000, m22: 1.0296000
    )

    /// Inverse Bradford cone-response matrix (LMS -> CIE XYZ).
    private static let bradfordInverse = Matrix3x3(
        m00: 0.9869929, m01: -0.1470543, m02: 0.1599627,
        m10: 0.4323053, m11: 0.5183603, m12: 0.0492912,
        m20: -0.0085287, m21: 0.0400428, m22: 0.9684867
    )

    /// Daylight for a color temperature that isn't a number. `min` and `max` let NaN through, every gain made from it came out
    /// 0, and the screen went black.
    static func usable(_ kelvin: Double) -> Double {
        kelvin.isFinite ? kelvin : Schedule.dayKelvin
    }

    /// Kim/Kang (2002) cubic spline approximation of the CIE 1931 Planckian locus
    /// across 1667K–25000K, smoothly extended in mired space down to 1000K.
    static func planckianChromaticity(kelvin: Double) -> (x: Double, y: Double) {
        let clamped = min(max(usable(kelvin), 1000.0), 25000.0)
        if clamped < 1667.0 {
            let low = (x: 0.6528, y: 0.3445)
            let anchor = kimKangPlanckian(kelvin: 1667.0)
            let miredLow = 1_000_000.0 / 1000.0
            let miredAnchor = 1_000_000.0 / 1667.0
            let mired = 1_000_000.0 / clamped
            let t = (mired - miredAnchor) / (miredLow - miredAnchor)
            return (
                x: anchor.x + (low.x - anchor.x) * t,
                y: anchor.y + (low.y - anchor.y) * t
            )
        }
        return kimKangPlanckian(kelvin: clamped)
    }

    private static func kimKangPlanckian(kelvin t: Double) -> (x: Double, y: Double) {
        let t2 = t * t
        let t3 = t2 * t

        let x: Double
        if t <= 4000.0 {
            x = -0.2661239e9 / t3 - 0.2343589e6 / t2 + 0.8776956e3 / t + 0.179910
        } else {
            x = -3.0258469e9 / t3 + 2.1070379e6 / t2 + 0.2226347e3 / t + 0.240390
        }

        let x2 = x * x
        let x3 = x2 * x
        let y: Double
        if t <= 2222.0 {
            y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
        } else if t <= 4000.0 {
            y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
        } else {
            y = 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483
        }

        return (x, y)
    }

    /// The matrix that makes a color seen under `from` look the same under `to` (Bradford).
    static func bradfordAdaptation(from: Vector3, to: Vector3) -> Matrix3x3 {
        let source = bradfordForward * from
        let target = bradfordForward * to
        func scale(_ target: Double, _ source: Double) -> Double {
            abs(source) > 1e-9 ? target / source : 1.0
        }
        return bradfordInverse * Matrix3x3(
            m00: scale(target.x, source.x), m01: 0, m02: 0,
            m10: 0, m11: scale(target.y, source.y), m12: 0,
            m20: 0, m21: 0, m22: scale(target.z, source.z)
        ) * bradfordForward
    }

    /// Computes Bradford chromatic adaptation gains from D65 (6500K) to `kelvin`
    /// in the display's own linear RGB space, normalized so the maximum channel is <= 1.0.
    /// Returns `(1, 1, 1)` at `Schedule.dayKelvin` (6500K).
    static func bradfordGains(kelvin: Double, primaries: DisplayPrimaries) -> RGBGains {
        PrimaryOpticalCache.optics(for: primaries).linearGains(kelvin: kelvin)
    }

    /// Pure red-channel darkroom gains: zero green and blue subpixels for OLED/Mini-LED night vision.
    static func darkroomGains(dim: Double) -> RGBGains {
        RGBGains(r: min(1.0, max(0.0, dim)), g: 0.0, b: 0.0)
    }

    /// Unified channel-gain calculation for normal, Bradford, and continuous darkroom transitions.
    /// `darkroomMix` in `0...1` smoothly cross-fades from normal chromatic adaptation (0) to
    /// pure-red darkroom (1) at 120 Hz with zero green/blue snap.
    ///
    /// With Bradford on, these are linear-light gains: what the thermostat's photometry needs, not what a gamma
    /// table needs. For that, see `lutGains`.
    static func channelGains(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        darkroomMix: Double = 0.0,
        primaries: DisplayPrimaries,
        useBradford: Bool
    ) -> RGBGains {
        PrimaryOpticalCache.optics(for: primaries).gains(
            kelvin: kelvin, dim: dim, darkroomMix: darkroom ? 1.0 : darkroomMix, useBradford: useBradford, gamma: 1
        )
    }

    /// What to scale a display's gamma table by. The table holds encoded values, so a linear Bradford gain is encoded
    /// first (`pow(gain, 1 / gamma)`); written as it is, the panel's own gamma would apply it twice over and 2700 K
    /// would come out near 1600 K. The legacy gains are encoded already, and `dim` scales the table directly, as it
    /// always has.
    static func lutGains(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        darkroomMix: Double = 0.0,
        primaries: DisplayPrimaries,
        useBradford: Bool,
        gamma: Double = 2.2
    ) -> RGBGains {
        PrimaryOpticalCache.optics(for: primaries).gains(
            kelvin: kelvin, dim: dim, darkroomMix: darkroom ? 1.0 : darkroomMix, useBradford: useBradford, gamma: gamma
        )
    }

    /// The linear light a display gives off with `lutGains` in its gamma table.
    static func lightGains(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        darkroomMix: Double = 0.0,
        primaries: DisplayPrimaries,
        useBradford: Bool,
        gamma: Double = 2.2
    ) -> LightGains {
        PrimaryOpticalCache.optics(for: primaries).light(
            kelvin: kelvin, dim: dim, darkroomMix: darkroom ? 1.0 : darkroomMix, useBradford: useBradford, gamma: gamma
        )
    }

    /// The white of a black body at `kelvin`, with Y at 1.
    static func planckianXYZ(kelvin: Double) -> Vector3 {
        xyToXYZ(planckianChromaticity(kelvin: kelvin))
    }

    private static func xyToXYZ(_ xy: (x: Double, y: Double)) -> Vector3 {
        let safeY = max(xy.y, 1e-6)
        return Vector3(
            x: xy.x / safeY,
            y: 1.0,
            z: max(0.0, (1.0 - xy.x - xy.y) / safeY)
        )
    }
}

/// Everything about a display profile that doesn't depend on the target, so no loop inverts a matrix or integrates
/// a spectrum.
final class PrimaryOptics: Sendable {
    let rgbToXYZ: ColorScience.Matrix3x3
    let xyzToRGB: ColorScience.Matrix3x3
    /// Display white, RGB (1, 1, 1).
    let displayWhiteXYZ: ColorScience.Vector3
    let spectral: SpectralScience.Weights
    /// The Bradford chain as one matrix. Adapting display white W from the 6500 K white S to a Planckian T leaves each
    /// cone at W · T / S. Adapting T from S to W gives the same T · W / S, and that matrix doesn't depend on T.
    private let planckianToRGB: ColorScience.Matrix3x3

    var melanopicWeights: ColorScience.Vector3 { spectral.melanopic }

    /// Nil when the primaries don't span a gamut.
    init?(_ primaries: DisplayPrimaries) {
        guard let rgbToXYZ = primaries.rgbToXYZMatrix(), let xyzToRGB = rgbToXYZ.inverted() else { return nil }
        self.rgbToXYZ = rgbToXYZ
        self.xyzToRGB = xyzToRGB
        displayWhiteXYZ = rgbToXYZ * ColorScience.Vector3(x: 1, y: 1, z: 1)
        spectral = SpectralScience.integrateWeights(for: primaries, rgbToXYZ: rgbToXYZ)
        planckianToRGB = xyzToRGB * ColorScience.bradfordAdaptation(
            from: ColorScience.planckianXYZ(kelvin: Schedule.dayKelvin),
            to: displayWhiteXYZ
        )
    }

    /// Linear-light Bradford gains, with the strongest channel at 1.
    func linearGains(kelvin: Double) -> RGBGains {
        if abs(ColorScience.usable(kelvin) - Schedule.dayKelvin) < 1e-6 {
            return RGBGains(r: 1, g: 1, b: 1)
        }
        let rgb = planckianToRGB * ColorScience.planckianXYZ(kelvin: kelvin)
        let r = max(0.0, rgb.x), g = max(0.0, rgb.y), b = max(0.0, rgb.z)
        let peak = max(r, max(g, b))
        guard peak > 1e-9 else { return RGBGains(r: 0, g: 0, b: 0) }
        return RGBGains(r: r / peak, g: g / peak, b: b / peak)
    }

    /// `ColorScience.channelGains` at gamma 1, `ColorScience.lutGains` at the panel's gamma.
    func gains(kelvin: Double, dim: Double, darkroomMix: Double, useBradford: Bool, gamma: Double) -> RGBGains {
        if darkroomMix >= 0.999 {
            return ColorScience.darkroomGains(dim: dim)
        }
        let dim = min(1.0, max(0.0, dim))
        var gains: RGBGains
        if useBradford {
            gains = linearGains(kelvin: kelvin)
            if gamma != 1 {
                gains = RGBGains(r: pow(gains.r, 1 / gamma), g: pow(gains.g, 1 / gamma), b: pow(gains.b, 1 / gamma))
            }
        } else {
            let legacy = Temperature.gains(kelvin: kelvin)
            gains = RGBGains(r: legacy.r, g: legacy.g, b: legacy.b * DisplayEngine.melanopicBlueCut(kelvin: kelvin))
        }
        gains = RGBGains(r: gains.r * dim, g: gains.g * dim, b: gains.b * dim)
        guard darkroomMix > 0.001 else {
            return gains
        }
        let red = ColorScience.darkroomGains(dim: dim)
        return RGBGains(
            r: gains.r + (red.r - gains.r) * darkroomMix,
            g: gains.g + (red.g - gains.g) * darkroomMix,
            b: gains.b + (red.b - gains.b) * darkroomMix
        )
    }

    /// `ColorScience.lightGains`.
    func light(kelvin: Double, dim: Double, darkroomMix: Double, useBradford: Bool, gamma: Double) -> LightGains {
        guard useBradford, darkroomMix <= 0.001 else {
            return LightGains(lut: gains(
                kelvin: kelvin, dim: dim, darkroomMix: darkroomMix, useBradford: useBradford, gamma: gamma
            ), gamma: gamma)
        }
        // pow(pow(gain, 1 / gamma) * dim, gamma), without the round trip.
        let linear = linearGains(kelvin: kelvin)
        let dimmed = pow(min(1.0, max(0.0, dim)), gamma)
        return LightGains(r: linear.r * dimmed, g: linear.g * dimmed, b: linear.b * dimmed)
    }
}

/// One `PrimaryOptics` per display profile, shared by the kernel on the main thread and the gamma queue.
enum PrimaryOpticalCache {
    private struct Entry {
        let primaries: DisplayPrimaries
        let optics: PrimaryOptics
    }

    private static let lock = NSLock()
    /// Guarded by `lock`. A Mac drives a handful of profiles, and scanning those beats hashing eight doubles.
    private static var entries: [Entry] = []
    /// Also stands in for primaries that don't span a gamut.
    private static let sRGB = PrimaryOptics(.sRGB)!

    static func optics(for primaries: DisplayPrimaries) -> PrimaryOptics {
        lock.lock()
        defer { lock.unlock() }
        if let entry = entries.first(where: { $0.primaries == primaries }) {
            return entry.optics
        }
        guard let optics = PrimaryOptics(primaries) else { return sRGB }
        if entries.count >= 16 {
            entries.removeFirst()
        }
        entries.append(Entry(primaries: primaries, optics: optics))
        return optics
    }
}
