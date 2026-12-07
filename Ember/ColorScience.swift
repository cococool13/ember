import ColorSync
import CoreGraphics
import Foundation

struct RGBGains: Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
}

/// CIE 1931 xy chromaticity coordinates of a display's RGB primaries and white point.
struct DisplayPrimaries: Equatable, Sendable {
    struct Chromaticity: Equatable, Sendable {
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

    /// Reads the display's ColorSync ICC profile (`rXYZ`, `gXYZ`, `bXYZ`, `wtpt`)
    /// and falls back to `.displayP3` for built-in Apple displays or `.sRGB` otherwise.
    static func fromDisplay(_ displayID: CGDirectDisplayID) -> DisplayPrimaries {
        let fallback: DisplayPrimaries = CGDisplayIsBuiltin(displayID) != 0 ? .displayP3 : .sRGB
        guard let profile = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue(),
              let redXYZ = parseXYZTag(profile: profile, signature: "rXYZ"),
              let greenXYZ = parseXYZTag(profile: profile, signature: "gXYZ"),
              let blueXYZ = parseXYZTag(profile: profile, signature: "bXYZ"),
              let whiteXYZ = parseXYZTag(profile: profile, signature: "wtpt"),
              let red = chromaticity(from: redXYZ),
              let green = chromaticity(from: greenXYZ),
              let blue = chromaticity(from: blueXYZ),
              let white = chromaticity(from: whiteXYZ)
        else {
            return fallback
        }

        let candidate = DisplayPrimaries(red: red, green: green, blue: blue, whitePoint: white)
        guard candidate.rgbToXYZMatrix() != nil else {
            return fallback
        }
        return candidate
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

    private static func parseXYZTag(profile: ColorSyncProfile, signature: String) -> (x: Double, y: Double, z: Double)? {
        guard let raw = ColorSyncProfileCopyTag(profile, signature as CFString)?.takeRetainedValue() else {
            return nil
        }
        return parseXYZTag(data: raw as Data)
    }

    private static func readS15Fixed16(_ data: Data, offset: Int) -> Double {
        let base = data.startIndex + offset
        let raw = (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
        return Double(Int32(bitPattern: raw)) / 65536.0
    }

    private static func chromaticity(from xyz: (x: Double, y: Double, z: Double)) -> Chromaticity? {
        let sum = xyz.x + xyz.y + xyz.z
        guard sum > 1e-6 else { return nil }
        let cx = xyz.x / sum
        let cy = xyz.y / sum
        guard cx > 0, cx < 1, cy > 0, cy < 1, (cx + cy) <= 1.001 else {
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

    /// Kim/Kang (2002) cubic spline approximation of the CIE 1931 Planckian locus
    /// across 1667K–25000K, smoothly extended in mired space down to 1000K.
    static func planckianChromaticity(kelvin: Double) -> (x: Double, y: Double) {
        let clamped = min(max(kelvin, 1000.0), 25000.0)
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

    /// Computes Bradford chromatic adaptation gains from D65 (6500K) to `kelvin`
    /// in the display's own linear RGB space, normalized so the maximum channel is <= 1.0.
    /// Returns `(1, 1, 1)` at `Schedule.dayKelvin` (6500K).
    static func bradfordGains(kelvin: Double, primaries: DisplayPrimaries) -> RGBGains {
        if abs(kelvin - Schedule.dayKelvin) < 1e-6 {
            return RGBGains(r: 1, g: 1, b: 1)
        }

        guard
            let rgbToXYZ = primaries.rgbToXYZMatrix(),
            let xyzToRGB = rgbToXYZ.inverted()
        else {
            let fallback = Temperature.gains(kelvin: kelvin)
            return RGBGains(r: fallback.r, g: fallback.g, b: fallback.b)
        }

        let sourceWhite = xyToXYZ(planckianChromaticity(kelvin: Schedule.dayKelvin))
        let targetWhite = xyToXYZ(planckianChromaticity(kelvin: kelvin))

        let sourceCone = bradfordForward * sourceWhite
        let targetCone = bradfordForward * targetWhite

        let scaleL = abs(sourceCone.x) > 1e-9 ? targetCone.x / sourceCone.x : 1.0
        let scaleM = abs(sourceCone.y) > 1e-9 ? targetCone.y / sourceCone.y : 1.0
        let scaleS = abs(sourceCone.z) > 1e-9 ? targetCone.z / sourceCone.z : 1.0

        let diagonal = Matrix3x3(
            m00: scaleL, m01: 0, m02: 0,
            m10: 0, m11: scaleM, m12: 0,
            m20: 0, m21: 0, m22: scaleS
        )
        let adaptXYZ = bradfordInverse * diagonal * bradfordForward
        let displayWhiteXYZ = rgbToXYZ * Vector3(x: 1, y: 1, z: 1)
        let adaptedXYZ = adaptXYZ * displayWhiteXYZ
        let linearRGB = xyzToRGB * adaptedXYZ

        let r = max(0.0, linearRGB.x)
        let g = max(0.0, linearRGB.y)
        let b = max(0.0, linearRGB.z)
        let peak = max(r, max(g, b))
        guard peak > 1e-9 else {
            return RGBGains(r: 0, g: 0, b: 0)
        }

        return RGBGains(
            r: min(1.0, r / peak),
            g: min(1.0, g / peak),
            b: min(1.0, b / peak)
        )
    }

    /// Pure red-channel darkroom gains: zero green and blue subpixels for OLED/Mini-LED night vision.
    static func darkroomGains(dim: Double) -> RGBGains {
        RGBGains(r: min(1.0, max(0.0, dim)), g: 0.0, b: 0.0)
    }

    /// Unified channel-gain calculation for normal, Bradford, and continuous darkroom transitions.
    /// `darkroomMix` in `0...1` smoothly cross-fades from normal chromatic adaptation (0) to
    /// pure-red darkroom (1) at 120 Hz with zero green/blue snap.
    static func channelGains(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        darkroomMix: Double = 0.0,
        primaries: DisplayPrimaries,
        useBradford: Bool
    ) -> RGBGains {
        let clampedDim = min(1.0, max(0.0, dim))
        let mixAmount = darkroom ? 1.0 : min(1.0, max(0.0, darkroomMix))
        if mixAmount >= 0.999 {
            return darkroomGains(dim: clampedDim)
        }
        let normal: RGBGains
        if useBradford {
            let adapted = bradfordGains(kelvin: kelvin, primaries: primaries)
            normal = RGBGains(
                r: adapted.r * clampedDim,
                g: adapted.g * clampedDim,
                b: adapted.b * clampedDim
            )
        } else {
            let legacy = Temperature.gains(kelvin: kelvin)
            let blueCut = DisplayEngine.melanopicBlueCut(kelvin: kelvin)
            normal = RGBGains(
                r: legacy.r * clampedDim,
                g: legacy.g * clampedDim,
                b: legacy.b * blueCut * clampedDim
            )
        }
        if mixAmount <= 0.001 {
            return normal
        }
        let redTarget = darkroomGains(dim: clampedDim)
        return RGBGains(
            r: normal.r + (redTarget.r - normal.r) * mixAmount,
            g: normal.g + (redTarget.g - normal.g) * mixAmount,
            b: normal.b + (redTarget.b - normal.b) * mixAmount
        )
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
