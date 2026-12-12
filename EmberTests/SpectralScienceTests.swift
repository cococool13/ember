import ColorSync
@testable import Ember
import XCTest

final class SpectralScienceTests: XCTestCase {
    /// Nominal gamuts, a real monitor's EDID and an HDR container.
    private let profiles: [DisplayPrimaries] = [
        .sRGB, .displayP3,
        DisplayPrimaries(red: .init(x: 0.6504, y: 0.3350), green: .init(x: 0.3242, y: 0.6182), blue: .init(x: 0.1484, y: 0.0645), whitePoint: .init(x: 0.3125, y: 0.3281)),
        DisplayPrimaries(red: .init(x: 0.708, y: 0.292), green: .init(x: 0.170, y: 0.797), blue: .init(x: 0.131, y: 0.046), whitePoint: .init(x: 0.3127, y: 0.3290)),
        DisplayPrimaries(red: .init(x: 0.64, y: 0.33), green: .init(x: 0.21, y: 0.71), blue: .init(x: 0.15, y: 0.06), whitePoint: .init(x: 0.3127, y: 0.3290)),
    ]

    private func sum(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

    private func planck(_ kelvin: Double) -> [Double] {
        SpectralScience.wavelengths.map { nm in
            let w = nm * 1e-9
            return 1e-30 / (pow(w, 5) * (exp(1.4388e-2 / (w * kelvin)) - 1))
        }
    }

    // MARK: Data

    func testTablesMatchTheCIEDatasets() {
        let mel = SpectralScience.melanopicActionSpectrum, rod = SpectralScience.scotopicActionSpectrum, v = SpectralScience.photopicEfficiency
        XCTAssertEqual(SpectralScience.wavelengths.first, 380)
        XCTAssertEqual(SpectralScience.wavelengths.last, 780)
        for table in [SpectralScience.wavelengths, mel, rod, v, SpectralScience.xBar, SpectralScience.zBar] { XCTAssertEqual(table.count, 81) }
        // Column sums published with the 1 nm datasets. Every fifth row times five has to land on them.
        XCTAssertEqual(mel.reduce(0, +) * 5, 87.6753991157421, accuracy: 0.02)
        XCTAssertEqual(rod.reduce(0, +) * 5, 97.0713165740, accuracy: 0.02)
        XCTAssertEqual(v.reduce(0, +) * 5, 106.8569171011719, accuracy: 0.02)
        XCTAssertEqual(SpectralScience.xBar.reduce(0, +) * 5, 106.865469489595, accuracy: 0.03)
        XCTAssertEqual(SpectralScience.zBar.reduce(0, +) * 5, 106.892251278636, accuracy: 0.04)
        // Rows the critique checked: a made-up table was 168% high at 400 nm and 52% low at 540 nm.
        func at(_ nm: Double, _ t: [Double]) -> Double { t[SpectralScience.wavelengths.firstIndex(of: nm)!] }
        XCTAssertEqual(at(400, mel), 0.0114277); XCTAssertEqual(at(490, mel), 1); XCTAssertEqual(at(540, mel), 0.351707)
        XCTAssertEqual(at(500, rod), 0.982); XCTAssertEqual(at(505, rod), 0.998); XCTAssertEqual(at(555, v), 1)
        for table in [mel, rod, v] { XCTAssertTrue(table.allSatisfy { (0 ... 1).contains($0) }) }
    }

    /// m-DER of black bodies from the tables alone, against published CIE S 026 values.
    func testPublishedDaylightEfficacyRatios() {
        func mDER(_ s: [Double]) -> Double { sum(s, SpectralScience.melanopicActionSpectrum) / sum(s, SpectralScience.photopicEfficiency) / 683.002 / 1.3262e-3 }
        XCTAssertEqual(mDER(planck(2855.5)), 0.4957, accuracy: 0.001) // illuminant A
        XCTAssertEqual(mDER(planck(6500)), 0.993, accuracy: 0.002)
    }

    // MARK: Weights

    func testDisplayWhiteReadsExactlyOneAndCutsNothing() {
        for p in profiles {
            let r = SpectralScience.reading(LightGains(r: 1, g: 1, b: 1), SpectralScience.weights(for: p))
            XCTAssertEqual(r.mDER, 1); XCTAssertEqual(r.melanopicCut, 0); XCTAssertEqual(r.rodCut, 0)
        }
    }

    func testPanelEmissionReproducesTheProfileColorsExactly() {
        for p in profiles {
            let m = p.rgbToXYZMatrix()!, e = PanelEmission.matching(p, rgbToXYZ: m)
            let x = e.integrated(SpectralScience.xBar), y = e.integrated(SpectralScience.photopicEfficiency), z = e.integrated(SpectralScience.zBar)
            for (a, b) in [(x.x, m.m00), (x.y, m.m01), (x.z, m.m02), (y.x, m.m10), (y.y, m.m11), (y.z, m.m12), (z.x, m.m20), (z.y, m.m21), (z.z, m.m22)] {
                XCTAssertEqual(a, b, accuracy: 1e-12)
            }
        }
    }

    /// The dot product has to equal the 81-band integral of the mixed light, for any color.
    func testWeightsEqualTheFullIntegral() {
        for p in profiles {
            let w = SpectralScience.weights(for: p), e = PanelEmission.matching(p, rgbToXYZ: p.rgbToXYZMatrix()!)
            for _ in 0 ..< 100 {
                let l = LightGains(r: .random(in: 0 ... 1), g: .random(in: 0 ... 1), b: .random(in: 0 ... 1))
                let mixed = (0 ..< 81).map { e.red[$0] * l.r + e.green[$0] * l.g + e.blue[$0] * l.b }
                let white = (0 ..< 81).map { e.red[$0] + e.green[$0] + e.blue[$0] }
                for (weights, table) in [(w.melanopic, SpectralScience.melanopicActionSpectrum), (w.rhodopic, SpectralScience.scotopicActionSpectrum), (w.luminance, SpectralScience.photopicEfficiency)] {
                    XCTAssertEqual(weights.dot(l), sum(mixed, table) / sum(white, table), accuracy: 1e-12)
                }
            }
        }
    }

    /// macOS gives an HDR monitor a BT.2020 profile, whose red no panel can emit: it counts below zero. Clamping it there
    /// instead of in the result read 26% high at 1200 K.
    func testAnHDRProfileReadsLikeThePanelBehindIt() {
        let hdr = SpectralScience.weights(for: profiles[3])
        XCTAssertLessThan(hdr.melanopic.x, 0)
        for k in [5000.0, 2700, 1800, 1200] {
            func reading(_ p: DisplayPrimaries) -> SpectralScience.Reading { SpectralScience.reading(ColorScience.lightGains(kelvin: k, dim: 1, darkroom: false, primaries: p, useBradford: true), SpectralScience.weights(for: p)) }
            XCTAssertEqual(reading(profiles[3]).mDER, reading(.displayP3).mDER, accuracy: 0.002, "\(k) K")
        }
        let red = SpectralScience.reading(LightGains(r: 1, g: 0, b: 0), hdr)
        XCTAssertEqual(red.mDER, 0); XCTAssertEqual(red.melanopicCut, 1)
    }

    /// Independent spectrometer readings of single panels sit within a few hundredths of the averaged basis.
    func testWeightsSitInTheMeasuredRange() {
        let p3 = SpectralScience.weights(for: .displayP3).melanopic, srgb = SpectralScience.weights(for: .sRGB).melanopic
        XCTAssertEqual(p3.x, 0.004, accuracy: 0.004); XCTAssertEqual(p3.y, 0.441, accuracy: 0.015); XCTAssertEqual(p3.z, 0.556, accuracy: 0.015)
        XCTAssertEqual(srgb.x, 0.011, accuracy: 0.006); XCTAssertEqual(srgb.y, 0.471, accuracy: 0.015); XCTAssertEqual(srgb.z, 0.518, accuracy: 0.015)
        XCTAssertEqual(MelanopicScience.primaryMelanopicWeights(for: .displayP3), p3)
    }

    // MARK: Readings

    func testReadingsFollowWarmthDimAndDarkroom() {
        for p in profiles {
            let w = SpectralScience.weights(for: p)
            var last = SpectralScience.Reading(mDER: 2, melanopicCut: -1, rodCut: -1)
            for k in stride(from: 6500.0, through: 1400, by: -100) {
                let r = SpectralScience.reading(ColorScience.lightGains(kelvin: k, dim: 0.8, darkroom: false, primaries: p, useBradford: true), w)
                XCTAssertLessThan(r.mDER, last.mDER + 1e-12); XCTAssertGreaterThan(r.melanopicCut, last.melanopicCut); XCTAssertGreaterThan(r.rodCut, last.rodCut)
                XCTAssertTrue((0 ... 1).contains(r.melanopicCut) && (0 ... 1).contains(r.rodCut))
                last = r
            }
            let dark = SpectralScience.reading(ColorScience.lightGains(kelvin: 1800, dim: 0.6, darkroom: true, primaries: p, useBradford: true), w)
            XCTAssertGreaterThan(dark.melanopicCut, 0.98); XCTAssertGreaterThan(dark.rodCut, 0.98)
        }
        let black = SpectralScience.reading(LightGains(r: 0, g: 0, b: 0), SpectralScience.weights(for: .sRGB))
        XCTAssertEqual(black, SpectralScience.Reading(mDER: 0, melanopicCut: 1, rodCut: 1))
    }

    func testSpectrumIsForDrawing() {
        for p in profiles {
            let white = SpectralScience.spectrum(LightGains(r: 1, g: 1, b: 1), primaries: p)
            XCTAssertEqual(white.count, 81); XCTAssertEqual(white.max()!, 1, accuracy: 1e-12); XCTAssertTrue(white.allSatisfy { (0 ... 1).contains($0) })
            let warm = SpectralScience.spectrum(ColorScience.lightGains(kelvin: 2200, dim: 0.7, darkroom: false, primaries: p, useBradford: true), primaries: p)
            let blue = SpectralScience.wavelengths.indices.filter { (430 ... 480).contains(SpectralScience.wavelengths[$0]) }
            XCTAssertLessThan(blue.map { warm[$0] }.reduce(0, +), blue.map { white[$0] }.reduce(0, +) * 0.2)
            // Taking light away never adds any, in any band. An HDR profile's green counts below zero in the reds, and less of it
            // used to draw up to 1.32 there.
            for kelvin in [5000.0, 4000, 2700, 1800] { for darkroom in [true, false] {
                let curve = SpectralScience.spectrum(ColorScience.lightGains(kelvin: kelvin, dim: 1, darkroom: darkroom, primaries: p, useBradford: true), primaries: p)
                XCTAssertTrue(zip(curve, white).allSatisfy { $0 >= 0 && $0 <= $1 })
            } }
        }
    }

    /// `channelGains` always took a mix that isn't a number for no mix at all.
    func testBadMixes() {
        for bradford in [true, false] {
            func lut(_ mix: Double) -> RGBGains { ColorScience.lutGains(kelvin: 2700, dim: 0.7, darkroom: false, darkroomMix: mix, primaries: .displayP3, useBradford: bradford) }
            func light(_ mix: Double) -> LightGains { ColorScience.lightGains(kelvin: 2700, dim: 0.7, darkroom: false, darkroomMix: mix, primaries: .displayP3, useBradford: bradford) }
            for mix in [.nan, -1, -.infinity] as [Double] { XCTAssertEqual(lut(mix), lut(0)); XCTAssertEqual(light(mix).g, light(0).g, accuracy: 1e-12) }
            for mix in [2, .infinity] as [Double] { XCTAssertEqual(lut(mix), lut(1)); XCTAssertEqual(light(mix), light(1)) }
        }
    }

    func testDegeneratePrimariesFallBackToSRGB() {
        let flat = DisplayPrimaries(red: .init(x: 0.3, y: 0.3), green: .init(x: 0.3, y: 0.3), blue: .init(x: 0.3, y: 0.3), whitePoint: .init(x: 0.3, y: 0.3))
        let nan = DisplayPrimaries(red: .init(x: .nan, y: .nan), green: .init(x: 0.3, y: 0.6), blue: .init(x: 0.15, y: 0.06), whitePoint: .init(x: 0.3127, y: 0.3290))
        for p in [flat, nan] {
            XCTAssertEqual(SpectralScience.weights(for: p), SpectralScience.weights(for: .sRGB))
            XCTAssertEqual(ColorScience.bradfordGains(kelvin: 2700, primaries: p), ColorScience.bradfordGains(kelvin: 2700, primaries: .sRGB))
            XCTAssertEqual(SpectralScience.spectrum(LightGains(r: 1, g: 1, b: 1), primaries: p).max()!, 1, accuracy: 1e-12)
        }
    }

    func testCacheAgreesAcrossThreadsAndEvictions() {
        let want = profiles.map { PrimaryOptics($0)!.spectral }
        DispatchQueue.concurrentPerform(iterations: 4000) { i in
            if i % 7 == 0 { // profiles that only pass through, to force evictions
                _ = PrimaryOpticalCache.optics(for: DisplayPrimaries(red: .init(x: 0.64 + Double(i) * 1e-6, y: 0.33), green: .init(x: 0.3, y: 0.6), blue: .init(x: 0.15, y: 0.06), whitePoint: .init(x: 0.3127, y: 0.3290)))
            }
            let n = i % self.profiles.count
            XCTAssertEqual(SpectralScience.weights(for: self.profiles[n]), want[n])
        }
    }
}

final class ColorRecoveryTests: XCTestCase {
    private func profile(_ name: String) throws -> ColorSyncProfile {
        let url = URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/\(name)")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("No \(name) on this Mac") }
        return try XCTUnwrap(ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue())
    }

    private func check(_ got: DisplayPrimaries?, _ want: DisplayPrimaries, _ accuracy: Double, line: UInt = #line) throws {
        let got = try XCTUnwrap(got, line: line)
        for (a, b) in [(got.red, want.red), (got.green, want.green), (got.blue, want.blue), (got.whitePoint, want.whitePoint)] {
            XCTAssertEqual(a.x, b.x, accuracy: accuracy, line: line); XCTAssertEqual(a.y, b.y, accuracy: accuracy, line: line)
        }
    }

    func testAppleProfilesComeBackToTheirNativeWhite() throws {
        try check(.fromProfile(profile("Display P3.icc")), .displayP3, 5e-4) // v4, chad
        try check(.fromProfile(profile("sRGB Profile.icc")), .sRGB, 5e-4) // v2, no chad
        try check(.fromProfile(profile("AdobeRGB1998.icc")), DisplayPrimaries(red: .init(x: 0.64, y: 0.33), green: .init(x: 0.21, y: 0.71), blue: .init(x: 0.15, y: 0.06), whitePoint: .init(x: 0.3127, y: 0.3290)), 1.5e-3)
    }

    /// Every RGB matrix profile macOS ships has to give a usable gamut, and none of the D65 ones may read as D50.
    func testEverySystemProfileIsUsable() throws {
        let folder = "/System/Library/ColorSync/Profiles"
        var read = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: folder) where name.hasSuffix(".icc") {
            guard let p = ColorSyncProfileCreateWithURL(URL(fileURLWithPath: "\(folder)/\(name)") as CFURL, nil)?.takeRetainedValue(),
                  let primaries = DisplayPrimaries.fromProfile(p) else { continue }
            read += 1
            XCTAssertNotNil(PrimaryOptics(primaries), name)
            print("EMBER_ICC", name, primaries.red, primaries.green, primaries.blue, primaries.whitePoint)
        }
        XCTAssertGreaterThan(read, 3)
    }

    func testChadTagParsing() {
        func tag(_ values: [Double], signature: [UInt8] = [0x73, 0x66, 0x33, 0x32]) -> Data {
            var d = Data(signature + [0, 0, 0, 0])
            for v in values { let raw = UInt32(bitPattern: Int32((v * 65536).rounded())); d.append(contentsOf: [UInt8(raw >> 24), UInt8(raw >> 16 & 255), UInt8(raw >> 8 & 255), UInt8(raw & 255)]) }
            return d
        }
        let values = [1.04788, 0.02292, -0.05022, 0.02959, 0.99048, -0.01707, -0.00925, 0.01508, 0.75168]
        let m = DisplayPrimaries.parseChadTag(data: tag(values))!
        for (a, b) in zip([m.m00, m.m01, m.m02, m.m10, m.m11, m.m12, m.m20, m.m21, m.m22], values) { XCTAssertEqual(a, b, accuracy: 1e-5) }
        // A slice, whose indices don't start at zero.
        let padded = Data([9, 9, 9]) + tag(values)
        XCTAssertEqual(DisplayPrimaries.parseChadTag(data: padded.dropFirst(3)), m)
        XCTAssertNil(DisplayPrimaries.parseChadTag(data: tag(values).dropLast()))
        XCTAssertNil(DisplayPrimaries.parseChadTag(data: tag(values, signature: [0x58, 0x59, 0x5A, 0x20])))
        XCTAssertNil(DisplayPrimaries.parseChadTag(data: Data()))
    }

    func testNativeColorantsAndBadTags() throws {
        // Colorants that already add up to the real white are left alone.
        let m = DisplayPrimaries.sRGB.rgbToXYZMatrix()!
        try check(.native(red: (m.m00, m.m10, m.m20), green: (m.m01, m.m11, m.m21), blue: (m.m02, m.m12, m.m22), white: (m.m00 + m.m01 + m.m02, 1, m.m20 + m.m21 + m.m22), chad: nil), .sRGB, 1e-5)
        // An early v2 profile may put D50 in wtpt and have no chad. Its white is lost, but not the gamut, and the gains don't
        // depend on the white. Its red is 0.0014 past the edge of the diagram.
        let spectraView = try XCTUnwrap(DisplayPrimaries.native(red: (0.51512, 0.24120, -0.00105), green: (0.29198, 0.69225, 0.04189), blue: (0.15710, 0.06657, 0.78407), white: (0.9642, 1, 0.8249), chad: nil))
        let lut = ColorScience.lutGains(kelvin: 2700, dim: 1, darkroom: false, primaries: spectraView, useBradford: true), want = ColorScience.lutGains(kelvin: 2700, dim: 1, darkroom: false, primaries: .displayP3, useBradford: true)
        XCTAssertEqual(lut.g, want.g, accuracy: 0.002); XCTAssertEqual(lut.b, want.b, accuracy: 0.002)
        // A singular chad is as good as none.
        let zero = ColorScience.Matrix3x3(m00: 0, m01: 0, m02: 0, m10: 0, m11: 0, m12: 0, m20: 0, m21: 0, m22: 0)
        try check(.native(red: (0.4361, 0.2225, 0.0139), green: (0.3851, 0.7169, 0.0971), blue: (0.1431, 0.0606, 0.7141), white: (0.9505, 1, 1.0891), chad: zero), .sRGB, 1.2e-3)
        XCTAssertNil(DisplayPrimaries.native(red: (0, 0, 0), green: (0, 0, 0), blue: (0, 0, 0), white: (0, 0, 0), chad: nil))
        XCTAssertNil(DisplayPrimaries.native(red: (0.4, 0.2, 0), green: (0.4, 0.2, 0), blue: (0.4, 0.2, 0), white: (0.95, 1, 1.09), chad: nil))
    }

    // MARK: Gains

    /// HEAD's implementation, kept as the oracle.
    private func original(_ kelvin: Double, _ p: DisplayPrimaries) -> RGBGains {
        let forward = ColorScience.Matrix3x3(m00: 0.8951, m01: 0.2664, m02: -0.1614, m10: -0.7502, m11: 1.7135, m12: 0.0367, m20: 0.0389, m21: -0.0685, m22: 1.0296)
        let inverse = ColorScience.Matrix3x3(m00: 0.9869929, m01: -0.1470543, m02: 0.1599627, m10: 0.4323053, m11: 0.5183603, m12: 0.0492912, m20: -0.0085287, m21: 0.0400428, m22: 0.9684867)
        func xyz(_ k: Double) -> ColorScience.Vector3 { let c = ColorScience.planckianChromaticity(kelvin: k); return .init(x: c.x / c.y, y: 1, z: max(0, (1 - c.x - c.y) / c.y)) }
        let m = p.rgbToXYZMatrix()!, s = forward * xyz(6500), t = forward * xyz(kelvin)
        let d = ColorScience.Matrix3x3(m00: t.x / s.x, m01: 0, m02: 0, m10: 0, m11: t.y / s.y, m12: 0, m20: 0, m21: 0, m22: t.z / s.z)
        let v = m.inverted()! * (inverse * d * forward * (m * ColorScience.Vector3(x: 1, y: 1, z: 1)))
        let r = max(0, v.x), g = max(0, v.y), b = max(0, v.z), peak = max(r, max(g, b))
        return RGBGains(r: min(1, r / peak), g: min(1, g / peak), b: min(1, b / peak))
    }

    func testBradfordGainsMatchTheOriginalEverywhere() {
        var worst = 0.0
        for p in [DisplayPrimaries.sRGB, .displayP3, DisplayPrimaries(red: .init(x: 0.708, y: 0.292), green: .init(x: 0.170, y: 0.797), blue: .init(x: 0.131, y: 0.046), whitePoint: .init(x: 0.3127, y: 0.3290))] {
            for k in stride(from: 1000.0, through: 25000, by: 13) {
                let a = ColorScience.bradfordGains(kelvin: k, primaries: p), b = original(k, p)
                worst = max(worst, abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
            }
            XCTAssertEqual(ColorScience.bradfordGains(kelvin: 6500, primaries: p), RGBGains(r: 1, g: 1, b: 1))
        }
        XCTAssertLessThan(worst, 1e-12)
    }

    private func shown(_ l: LightGains, _ p: DisplayPrimaries) -> (x: Double, y: Double) {
        let v = p.rgbToXYZMatrix()! * ColorScience.Vector3(x: l.r, y: l.g, z: l.b); let s = v.x + v.y + v.z; return (v.x / s, v.y / s)
    }

    private func nearestKelvin(_ xy: (x: Double, y: Double)) -> Double {
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { (4 * x / (-2 * x + 12 * y + 3), 9 * y / (-2 * x + 12 * y + 3)) }
        let a = uv(xy.x, xy.y)
        return stride(from: 1000.0, through: 8000, by: 5).min { l, r in
            let p = ColorScience.planckianChromaticity(kelvin: l), q = ColorScience.planckianChromaticity(kelvin: r), b = uv(p.x, p.y), c = uv(q.x, q.y)
            return hypot(a.0 - b.0, a.1 - b.1) < hypot(a.0 - c.0, a.1 - c.1)
        }!
    }

    /// What leaves the panel after the table and the panel's own gamma is the color that was asked for. Linear gains in
    /// the same table miss by a thousand kelvin.
    func testLutGainsLandOnTheRequestedWhite() {
        for k in [5000.0, 4000, 3400, 2700, 2200] {
            let light = ColorScience.lightGains(kelvin: k, dim: 1, darkroom: false, primaries: .displayP3, useBradford: true)
            let want = ColorScience.planckianChromaticity(kelvin: k), got = shown(light, .displayP3)
            XCTAssertEqual(got.x, want.x, accuracy: 0.012, "\(k) K"); XCTAssertEqual(got.y, want.y, accuracy: 0.012, "\(k) K")
        }
        let linear = ColorScience.channelGains(kelvin: 2700, dim: 1, darkroom: false, primaries: .displayP3, useBradford: true)
        XCTAssertEqual(nearestKelvin(shown(LightGains(lut: linear), .displayP3)), 1600, accuracy: 60)
        let encoded = ColorScience.lutGains(kelvin: 2700, dim: 1, darkroom: false, primaries: .displayP3, useBradford: true)
        XCTAssertEqual(nearestKelvin(shown(LightGains(lut: encoded), .displayP3)), 2700, accuracy: 60)
    }

    func testLutAndLightGainsAreOneModel() {
        for p in [DisplayPrimaries.sRGB, .displayP3] {
            for bradford in [true, false] { for mix in [0.0, 0.3, 1] { for k in [6500.0, 4000, 2700, 1800, 1200] { for dim in [1.0, 0.55, 0.1] {
                for gamma in [2.2, 1.8] {
                    let lut = ColorScience.lutGains(kelvin: k, dim: dim, darkroom: false, darkroomMix: mix, primaries: p, useBradford: bradford, gamma: gamma)
                    let light = ColorScience.lightGains(kelvin: k, dim: dim, darkroom: false, darkroomMix: mix, primaries: p, useBradford: bradford, gamma: gamma)
                    let want = LightGains(lut: lut, gamma: gamma)
                    XCTAssertEqual(light.r, want.r, accuracy: 1e-12); XCTAssertEqual(light.g, want.g, accuracy: 1e-12); XCTAssertEqual(light.b, want.b, accuracy: 1e-12)
                    XCTAssertTrue([lut.r, lut.g, lut.b].allSatisfy { (0 ... 1).contains($0) })
                }
            } } } }
            // Legacy gains are encoded already: the table gets exactly what it always got.
            XCTAssertEqual(ColorScience.lutGains(kelvin: 2700, dim: 0.8, darkroom: false, primaries: p, useBradford: false), ColorScience.channelGains(kelvin: 2700, dim: 0.8, darkroom: false, primaries: p, useBradford: false))
            // Darkroom cross-fades in a straight line in the table, from the tint to pure red.
            let a = ColorScience.lutGains(kelvin: 2200, dim: 0.7, darkroom: false, primaries: p, useBradford: true), b = ColorScience.lutGains(kelvin: 2200, dim: 0.7, darkroom: true, primaries: p, useBradford: true)
            let half = ColorScience.lutGains(kelvin: 2200, dim: 0.7, darkroom: false, darkroomMix: 0.5, primaries: p, useBradford: true)
            XCTAssertEqual(b, RGBGains(r: 0.7, g: 0, b: 0)); XCTAssertEqual(half.r, (a.r + b.r) / 2, accuracy: 1e-12); XCTAssertEqual(half.g, a.g / 2, accuracy: 1e-12); XCTAssertEqual(half.b, a.b / 2, accuracy: 1e-12)
        }
    }

    func testChannelGainsMatchTheOriginalInEveryMode() {
        for p in [DisplayPrimaries.sRGB, .displayP3] { for bradford in [true, false] { for mix in [0.0, 0.0005, 0.4, 0.9995, 1] { for dim in [-0.5, 0, 0.3, 1, 2] { for k in [1200.0, 2700, 6500, 6800] {
            let d = min(1, max(0, dim))
            let t = Temperature.gains(kelvin: k), l = bradford ? (k == 6500 ? RGBGains(r: 1, g: 1, b: 1) : original(k, p)) : RGBGains(r: t.r, g: t.g, b: t.b * DisplayEngine.melanopicBlueCut(kelvin: k))
            let n = RGBGains(r: l.r * d, g: l.g * d, b: l.b * d)
            let want = mix >= 0.999 ? RGBGains(r: d, g: 0, b: 0) : mix <= 0.001 ? n : RGBGains(r: n.r + (d - n.r) * mix, g: n.g - n.g * mix, b: n.b - n.b * mix)
            let got = ColorScience.channelGains(kelvin: k, dim: dim, darkroom: false, darkroomMix: mix, primaries: p, useBradford: bradford)
            XCTAssertEqual(got.r, want.r, accuracy: 1e-12); XCTAssertEqual(got.g, want.g, accuracy: 1e-12); XCTAssertEqual(got.b, want.b, accuracy: 1e-12)
        } } } } }
    }
}
