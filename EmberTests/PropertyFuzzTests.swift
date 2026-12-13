import AppKit
import Combine
import CoreLocation
@testable import Ember
import ScreenCaptureKit
import XCTest

/// SplitMix64. Every case here is a fixed function of its seed, so a failure reproduces on any Mac.
/// Never draw from it while iterating a `Dictionary` or a `Set`: their order changes from launch to launch.
private struct Rand {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }

    mutating func bits() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(bits() >> 11) * 0x1p-53 }
    mutating func number(_ range: ClosedRange<Double>) -> Double { range.lowerBound + (range.upperBound - range.lowerBound) * unit() }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(bits() % UInt64(range.count)) }
    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: bits()) }
    mutating func chance(_ p: Double) -> Bool { unit() < p }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0 ... items.count - 1)] }

    static let poison: [Double] = [.nan, .infinity, -.infinity, -.greatestFiniteMagnitude, .greatestFiniteMagnitude, -1e9, -100, -1, -0.0, 0, 1e-12, 1e9]

    /// A value from `range`, or now and then one that has broken code before.
    mutating func hostile(_ range: ClosedRange<Double>, rate: Double = 0.15) -> Double {
        chance(rate) ? pick(Self.poison) : number(range)
    }
}

/// How the pipeline clamps a factor: not-a-number counts as 0.
private func unitClamp(_ x: Double) -> Double { x.isNaN ? 0 : min(1, max(0, x)) }

private func calendar(_ zone: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: zone)!
    return c
}

/// +14 to -12, with the half hour, quarter hour and midnight clock changes.
private let worldZones = [
    "Pacific/Kiritimati", "Pacific/Chatham", "Pacific/Auckland", "Australia/Lord_Howe", "Asia/Kathmandu", "Asia/Kolkata",
    "Europe/London", "Atlantic/Azores", "America/St_Johns", "America/New_York", "America/Havana", "America/Santiago",
    "Pacific/Pago_Pago", "Etc/GMT+12",
]

/// 2026-01-01 00:00 UTC.
private let epoch = Date(timeIntervalSince1970: 1_767_225_600)

final class PropertyFuzzTests: XCTestCase {
    private static let bt2020 = DisplayPrimaries(red: .init(x: 0.708, y: 0.292), green: .init(x: 0.170, y: 0.797), blue: .init(x: 0.131, y: 0.046), whitePoint: .init(x: 0.3127, y: 0.3290))
    private static let adobe = DisplayPrimaries(red: .init(x: 0.64, y: 0.33), green: .init(x: 0.21, y: 0.71), blue: .init(x: 0.15, y: 0.06), whitePoint: .init(x: 0.3127, y: 0.3290))
    private static let flat = DisplayPrimaries(red: .init(x: 0.3, y: 0.3), green: .init(x: 0.3, y: 0.3), blue: .init(x: 0.3, y: 0.3), whitePoint: .init(x: 0.3, y: 0.3))

    /// sRGB, P3, BT.2020 and Adobe RGB, each moved about as far as real EDIDs stray.
    private static func panels(_ count: Int, seed: UInt64) -> [DisplayPrimaries] {
        var r = Rand(seed)
        return (0 ..< count).map { _ in
            let base = r.pick([.sRGB, .displayP3, bt2020, adobe])
            func nudge(_ c: DisplayPrimaries.Chromaticity, _ s: Double) -> DisplayPrimaries.Chromaticity {
                let x = c.x + r.number(-s ... s), y = c.y + r.number(-s ... s)
                let over = max(1, x + y) // no real color is outside x + y = 1
                return .init(x: x / over, y: y / over)
            }
            return DisplayPrimaries(red: nudge(base.red, 0.012), green: nudge(base.green, 0.012), blue: nudge(base.blue, 0.006), whitePoint: nudge(base.whitePoint, 0.004))
        }
    }

    private func assertUnit(_ values: [Double], _ note: @autoclosure () -> String = "", line: UInt = #line) {
        XCTAssertTrue(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "\(values) \(note())", line: line)
    }

    private func entries(_ m: ColorScience.Matrix3x3) -> [Double] { [m.m00, m.m01, m.m02, m.m10, m.m11, m.m12, m.m20, m.m21, m.m22] }

    private func assertIdentity(_ m: ColorScience.Matrix3x3, accuracy: Double, line: UInt = #line) {
        for (got, want) in zip(entries(m), [1.0, 0, 0, 0, 1, 0, 0, 0, 1]) { XCTAssertEqual(got, want, accuracy: accuracy, line: line) }
    }

    // MARK: - SpectralScience and ColorScience

    func testSpectrumIs81FiniteSamplesNeverBrighterThanDisplayWhite() {
        var r = Rand(1)
        for p in Self.panels(40, seed: 101) {
            XCTAssertNotNil(PrimaryOptics(p))
            let white = SpectralScience.spectrum(LightGains(r: 1, g: 1, b: 1), primaries: p)
            XCTAssertEqual(white.count, 81)
            XCTAssertEqual(white.max()!, 1, accuracy: 1e-12)
            let light = ColorScience.lightGains(kelvin: r.number(1000 ... 12000), dim: r.number(0.05 ... 1), darkroom: r.chance(0.2), darkroomMix: r.unit(), primaries: p, useBradford: r.chance(0.7))
            let samples = SpectralScience.spectrum(light, primaries: p)
            XCTAssertEqual(samples.count, 81)
            XCTAssertTrue(zip(samples, white).allSatisfy { $0.isFinite && $0 >= 0 && $0 <= $1 + 1e-12 })
        }
    }

    func testReadingsStayInRangeForAnyTargetOnAnyPanel() {
        var r = Rand(2)
        let panels = Self.panels(24, seed: 102)
        for i in 0 ..< 1500 {
            let p = r.pick(panels)
            let light = ColorScience.lightGains(kelvin: r.hostile(1000 ... 12000), dim: r.hostile(0.05 ... 1), darkroom: r.chance(0.2), primaries: p, useBradford: r.chance(0.7))
            let reading = SpectralScience.reading(light, SpectralScience.weights(for: p))
            XCTAssertTrue(reading.mDER.isFinite && reading.mDER >= 0, "case \(i): \(reading)")
            assertUnit([reading.melanopicCut, reading.rodCut], "case \(i)")
        }
    }

    func testHalvingTheDimNeverAddsLightInAnyBandOrShrinksACut() {
        var r = Rand(3)
        for p in Self.panels(60, seed: 103) {
            let kelvin = r.number(1000 ... 12000), dim = r.number(0.05 ... 1), darkroom = r.chance(0.2), bradford = r.chance(0.7)
            func light(_ d: Double) -> LightGains { ColorScience.lightGains(kelvin: kelvin, dim: d, darkroom: darkroom, primaries: p, useBradford: bradford) }
            let a = light(dim), b = light(dim / 2)
            XCTAssertTrue(b.r <= a.r && b.g <= a.g && b.b <= a.b)
            let sa = SpectralScience.spectrum(a, primaries: p), sb = SpectralScience.spectrum(b, primaries: p)
            XCTAssertTrue(zip(sb, sa).allSatisfy { $0 <= $1 + 1e-12 })
            XCTAssertLessThan(sb.reduce(0, +), sa.reduce(0, +))
            let w = SpectralScience.weights(for: p)
            XCTAssertGreaterThanOrEqual(SpectralScience.reading(b, w).melanopicCut, SpectralScience.reading(a, w).melanopicCut - 1e-12)
            XCTAssertGreaterThanOrEqual(SpectralScience.reading(b, w).rodCut, SpectralScience.reading(a, w).rodCut - 1e-12)
        }
    }

    func testDarkroomLeavesExactlyRedOnAnyPanel() {
        var r = Rand(4)
        let blueBand = SpectralScience.wavelengths.indices.filter { (430 ... 480).contains(SpectralScience.wavelengths[$0]) }
        for p in Self.panels(80, seed: 104) {
            let kelvin = r.hostile(1000 ... 12000), dim = r.hostile(0.05 ... 1), bradford = r.chance(0.7)
            for gains in [
                ColorScience.channelGains(kelvin: kelvin, dim: dim, darkroom: true, primaries: p, useBradford: bradford),
                ColorScience.lutGains(kelvin: kelvin, dim: dim, darkroom: true, primaries: p, useBradford: bradford),
                ColorScience.lutGains(kelvin: kelvin, dim: dim, darkroom: false, darkroomMix: 1, primaries: p, useBradford: bradford),
            ] {
                XCTAssertEqual(gains, RGBGains(r: unitClamp(dim), g: 0, b: 0))
            }
            let light = ColorScience.lightGains(kelvin: kelvin, dim: dim, darkroom: true, primaries: p, useBradford: bradford)
            XCTAssertEqual(light.g, 0); XCTAssertEqual(light.b, 0)
            let matrix = MelanopicScience.metamericMatrix(kelvin: kelvin, dim: dim, darkroom: true, primaries: p)
            XCTAssertEqual(entries(matrix), [unitClamp(dim), 0, 0, 0, 0, 0, 0, 0, 0])
            let white = SpectralScience.spectrum(LightGains(r: 1, g: 1, b: 1), primaries: p)
            let red = SpectralScience.spectrum(light, primaries: p)
            XCTAssertLessThan(blueBand.reduce(0) { $0 + red[$1] }, 0.05 * blueBand.reduce(0) { $0 + white[$1] })
        }
    }

    func testEveryGainStaysInTheUnitRangeOnHostileInputs() {
        var r = Rand(5)
        let panels = Self.panels(20, seed: 105) + [Self.flat]
        for i in 0 ..< 1500 {
            let p = r.pick(panels), kelvin = r.hostile(1000 ... 25000, rate: 0.4), dim = r.hostile(0 ... 1, rate: 0.4)
            let mix = r.hostile(0 ... 1, rate: 0.4), darkroom = r.chance(0.1), bradford = r.chance(0.6), gamma = r.pick([1.8, 2.2])
            for g in [
                ColorScience.channelGains(kelvin: kelvin, dim: dim, darkroom: darkroom, darkroomMix: mix, primaries: p, useBradford: bradford),
                ColorScience.lutGains(kelvin: kelvin, dim: dim, darkroom: darkroom, darkroomMix: mix, primaries: p, useBradford: bradford, gamma: gamma),
                ColorScience.bradfordGains(kelvin: kelvin, primaries: p),
                ColorScience.darkroomGains(dim: dim),
            ] {
                assertUnit([g.r, g.g, g.b], "case \(i): \(kelvin) K, dim \(dim), mix \(mix)")
            }
            let light = ColorScience.lightGains(kelvin: kelvin, dim: dim, darkroom: darkroom, darkroomMix: mix, primaries: p, useBradford: bradford, gamma: gamma)
            assertUnit([light.r, light.g, light.b], "case \(i)")
            assertUnit(entries(MelanopicScience.metamericMatrix(kelvin: kelvin, dim: dim, darkroom: darkroom, primaries: p)), "case \(i)")
        }
    }

    func testBradfordPeakIsOneAndDaylightIsIdentityOnAnyPanel() {
        var r = Rand(6)
        for p in Self.panels(80, seed: 106) {
            XCTAssertEqual(ColorScience.bradfordGains(kelvin: 6500, primaries: p), RGBGains(r: 1, g: 1, b: 1))
            for kelvin in (0 ..< 12).map({ _ in r.number(1000 ... 25000) }) + [-.infinity, -100, 0, 1e9, .infinity] {
                let g = ColorScience.bradfordGains(kelvin: kelvin, primaries: p)
                XCTAssertEqual(max(g.r, g.g, g.b), 1, accuracy: 1e-12, "\(kelvin) K")
            }
        }
    }

    func testWarmingNeverAddsBlueOrGreenOnAnyPanel() {
        for p in Self.panels(60, seed: 107) {
            var last = ColorScience.bradfordGains(kelvin: 6500, primaries: p)
            for kelvin in stride(from: 6400.0, through: 1000, by: -100) {
                let g = ColorScience.bradfordGains(kelvin: kelvin, primaries: p)
                XCTAssertLessThanOrEqual(g.b / g.r, last.b / last.r + 1e-12, "blue at \(kelvin) K")
                XCTAssertLessThanOrEqual(g.g / g.r, last.g / last.r + 1e-12, "green at \(kelvin) K")
                last = g
            }
        }
    }

    func testSpectralWeightsSumToOneAndDisplayWhiteCutsNothing() {
        for p in Self.panels(80, seed: 108) {
            let w = SpectralScience.weights(for: p)
            for v in [w.melanopic, w.rhodopic, w.luminance] { XCTAssertEqual(v.x + v.y + v.z, 1, accuracy: 1e-12) }
            let white = SpectralScience.reading(LightGains(r: 1, g: 1, b: 1), w)
            XCTAssertEqual(white.mDER, 1, accuracy: 1e-12)
            XCTAssertEqual(white.melanopicCut, 0, accuracy: 1e-12)
            XCTAssertEqual(white.rodCut, 0, accuracy: 1e-12)
        }
    }

    func testBradfordAdaptationRoundTripsBetweenAnyTwoWhites() {
        var r = Rand(9)
        func white() -> ColorScience.Vector3 {
            let x = r.number(0.29 ... 0.36), y = r.number(0.29 ... 0.37)
            return .init(x: x / y, y: 1, z: (1 - x - y) / y)
        }
        for _ in 0 ..< 500 {
            let a = white(), b = white()
            let there = ColorScience.bradfordAdaptation(from: a, to: b)
            assertIdentity(ColorScience.bradfordAdaptation(from: b, to: a) * there, accuracy: 1e-6)
            assertIdentity(ColorScience.bradfordAdaptation(from: a, to: a), accuracy: 1e-6)
            let mapped = there * a
            XCTAssertEqual(mapped.x, b.x, accuracy: 1e-6); XCTAssertEqual(mapped.y, b.y, accuracy: 1e-6); XCTAssertEqual(mapped.z, b.z, accuracy: 1e-6)
        }
    }

    func testNativePrimariesSurviveAdaptationToD50AndBack() throws {
        let d50 = ColorScience.Vector3(x: 0.9642, y: 1, z: 0.8249)
        for p in Self.panels(80, seed: 110) {
            let m = try XCTUnwrap(p.rgbToXYZMatrix()), w = p.whitePoint
            let white = ColorScience.Vector3(x: w.x / w.y, y: 1, z: (1 - w.x - w.y) / w.y)
            let chad = ColorScience.bradfordAdaptation(from: white, to: d50)
            let r = chad * ColorScience.Vector3(x: m.m00, y: m.m10, z: m.m20)
            let g = chad * ColorScience.Vector3(x: m.m01, y: m.m11, z: m.m21)
            let b = chad * ColorScience.Vector3(x: m.m02, y: m.m12, z: m.m22)
            for (tag, matrix) in [(d50, chad as ColorScience.Matrix3x3?), (white, nil)] { // ICC v4, then v2
                let got = try XCTUnwrap(DisplayPrimaries.native(red: (r.x, r.y, r.z), green: (g.x, g.y, g.z), blue: (b.x, b.y, b.z), white: (tag.x, tag.y, tag.z), chad: matrix))
                for (a, want) in [(got.red, p.red), (got.green, p.green), (got.blue, p.blue), (got.whitePoint, p.whitePoint)] {
                    XCTAssertEqual(a.x, want.x, accuracy: 1e-5); XCTAssertEqual(a.y, want.y, accuracy: 1e-5)
                }
            }
        }
    }

    func testMatrixInverseRoundTripsAndRefusesSingularMatrices() throws {
        var r = Rand(11)
        for _ in 0 ..< 1000 {
            var e = (0 ..< 9).map { _ in r.number(-1 ... 1) }
            for diagonal in [0, 4, 8] { e[diagonal] += r.chance(0.5) ? 3 : -3 }
            let m = ColorScience.Matrix3x3(m00: e[0], m01: e[1], m02: e[2], m10: e[3], m11: e[4], m12: e[5], m20: e[6], m21: e[7], m22: e[8])
            assertIdentity(m * (try XCTUnwrap(m.inverted())), accuracy: 1e-9)
            XCTAssertNil(ColorScience.Matrix3x3(m00: e[0], m01: e[1], m02: e[2], m10: e[0], m11: e[1], m12: e[2], m20: e[6], m21: e[7], m22: e[8]).inverted())
        }
    }

    // MARK: - PhotonKernel

    private func screen(_ r: inout Rand) -> ScreenLuminanceSample {
        let top = r.chance(0.5) ? 0.08 : 1.0
        func channel() -> Double { r.chance(0.04) ? r.pick([.nan, -1, 0, 2]) : r.number(0 ... top) }
        return ScreenLuminanceSample(meanLinearR: channel(), meanLinearG: channel(), meanLinearB: channel(), brightPixelFraction: channel(), glareScore: channel())
    }

    private func room(_ r: inout Rand) -> AmbientSpectralSample? {
        if r.chance(0.2) { return nil }
        return .from(lux: r.chance(0.1) ? r.pick([.nan, .infinity, -1, 0, 1e9]) : r.number(0 ... 2000), cctKelvin: r.chance(0.6) ? r.hostile(1000 ... 12000) : nil)
    }

    private func kernelInputs(_ r: inout Rand, _ panels: [DisplayPrimaries]) -> PhotonKernelInputs {
        let cal = calendar(r.pick(worldZones))
        let now = epoch.addingTimeInterval(Double(r.int(0 ... 365 * 86400)))
        let custom = OpticalAppProfile(bundleID: "x", appName: "X", look: .custom(kelvin: r.hostile(1000 ... 9000), dim: r.hostile(0 ... 1.5)))
        let preset = OpticalAppProfile(bundleID: "y", appName: "Y", look: .preset(r.pick(OpticalAppProfile.Preset.allCases)))
        let context: ContextOverride = r.chance(0.6) ? .none : r.pick([.cameraSafe, .cinema(appName: "IINA"), .app(custom), .app(preset)])
        let wake = ClockTime.from(minutes: r.int(0 ... 1439))
        let displays = (1 ... r.int(1 ... 4)).map { id in
            PhotonDisplayInput(
                id: CGDirectDisplayID(id), primaries: r.pick(panels),
                override: DisplayProfileOverride(pinnedTrueColor: r.chance(0.08), kelvinOffset: r.chance(0.6) ? 0 : r.hostile(-800 ... 800), dimOffset: r.chance(0.6) ? 0 : r.hostile(-0.25 ... 0.25)),
                estimatedMaxNits: r.number(12 ... 1600), screenSample: r.chance(0.25) ? nil : screen(&r)
            )
        }
        return PhotonKernelInputs(
            now: now, calendar: cal, enabled: r.chance(0.92), isPaused: r.chance(0.08), peekingTrueColor: r.chance(0.08), darkroomEnabled: r.chance(0.15),
            bradfordEnabled: r.chance(0.75), hardwareDimmingEnabled: r.chance(0.5), thermostatEnabled: r.chance(0.6), ambientFusionEnabled: r.chance(0.7),
            dawnBoostEnabled: r.chance(0.7), perDisplayBypassEnabled: r.chance(0.6), colorAppActive: r.chance(0.12), colorBypassDisplayID: r.chance(0.5) ? nil : 1,
            wake: wake, bed: .from(minutes: r.int(0 ... 1439)), sunrise: r.chance(0.5) ? nil : now.addingTimeInterval(r.number(-43200 ... 43200)),
            sunset: r.chance(0.5) ? nil : now.addingTimeInterval(r.number(-43200 ... 43200)), strength: r.pick(NightStrength.allCases), nightNowActive: r.chance(0.1),
            contextOverride: context, manualKelvinOffset: r.chance(0.7) ? 0 : r.hostile(-1200 ... 1200), manualDimOffset: r.chance(0.7) ? 0 : r.hostile(-0.35 ... 0.35),
            roomSample: room(&r), twin: .entrained(at: now, wakeHour: Double(wake.minutes) / 60, calendar: cal), edrHeadroom: r.hostile(1 ... 16), displays: displays
        )
    }

    private func assertTarget(_ t: DisplayEngine.Target, kelvin: ClosedRange<Double>, _ note: String, line: UInt = #line) {
        XCTAssertTrue(t.kelvin.isFinite && kelvin.contains(t.kelvin), "kelvin \(t.kelvin) \(note)", line: line)
        XCTAssertTrue(t.dim.isFinite && (0.1 ... 1).contains(t.dim), "dim \(t.dim) \(note)", line: line)
        XCTAssertTrue((0 ... 1).contains(t.darkroomMix), "mix \(t.darkroomMix) \(note)", line: line)
    }

    func testKernelOutputsStayFiniteAndInRangeForAnyInput() {
        var r = Rand(12)
        let panels = Self.panels(8, seed: 112) + [Self.flat]
        for i in 0 ..< 1000 {
            let plan = PhotonKernel.evaluate(kernelInputs(&r, panels))
            for t in [plan.baseTarget, plan.surroundTarget] + plan.displayPlans.values.map(\.target) { assertTarget(t, kelvin: 1200 ... 8000, "case \(i)") }
            for d in plan.displayPlans.values {
                assertUnit(entries(d.metamericMatrix) + [d.light.r, d.light.g, d.light.b], "case \(i)")
                XCTAssertTrue(d.estimatedScreenMEDI.isFinite && d.estimatedScreenMEDI >= 0, "case \(i)")
            }
            XCTAssertTrue(plan.estimatedTotalMEDI.isFinite && plan.estimatedTotalMEDI >= 0, "case \(i)")
            assertUnit([plan.dawnBoostIntensity], "case \(i)")
            XCTAssertTrue((1200 ... 8000).contains(plan.roomCommand.kelvin) && (0.1 ... 1).contains(plan.roomCommand.dim), "case \(i)")
        }
    }

    func testEveningAndNightNeverGoCoolerThanDaylightWithoutAWarmthOffset() {
        var r = Rand(13)
        let panels = Self.panels(8, seed: 113)
        let utc = calendar("UTC")
        for i in 0 ..< 600 {
            var input = kernelInputs(&r, panels)
            input.calendar = utc
            input.now = utc.date(from: DateComponents(year: 2026, month: r.int(1 ... 12), day: r.int(1 ... 28), hour: r.pick([20, 21, 22, 23, 0, 1, 2, 3, 4, 5, 6]), minute: r.int(0 ... 59)))!
            input.wake = ClockTime(hour: 7, minute: 0); input.bed = ClockTime(hour: 23, minute: 0); input.sunrise = nil; input.sunset = nil
            for k in input.displays.indices { input.displays[k].override.kelvinOffset = r.number(-800 ... 0) }
            let plan = PhotonKernel.evaluate(input)
            XCTAssertTrue(plan.lightState.phase == .evening || plan.lightState.phase == .night, "case \(i)")
            for t in [plan.baseTarget, plan.surroundTarget] + plan.displayPlans.values.map(\.target) { assertTarget(t, kelvin: 1200 ... 6500, "case \(i)") }
            XCTAssertLessThanOrEqual(plan.roomCommand.kelvin, 6500, "case \(i)")
        }
    }

    func testKernelIsDeterministicAndIgnoresDisplayOrder() {
        var r = Rand(14)
        let panels = Self.panels(8, seed: 114)
        for i in 0 ..< 400 {
            var input = kernelInputs(&r, panels)
            let first = PhotonKernel.evaluate(input)
            XCTAssertEqual(PhotonKernel.evaluate(input), first, "case \(i)")
            input.displays.reverse()
            if input.displays.count > 2 { input.displays.swapAt(0, 1) }
            XCTAssertEqual(PhotonKernel.evaluate(input), first, "case \(i)")
        }
    }

    func testDarkroomNeverEmitsGreenOrBlueUnlessTheDisplayShowsTrueColor() {
        var r = Rand(15)
        let panels = Self.panels(8, seed: 115)
        var red = 0
        for i in 0 ..< 800 {
            var input = kernelInputs(&r, panels)
            input.darkroomEnabled = true
            let plan = PhotonKernel.evaluate(input)
            XCTAssertEqual(plan.dawnBoostIntensity, 0)
            for d in plan.displayPlans.values where !DisplayEngine.isNeutral(d.target) {
                red += 1
                XCTAssertEqual(d.target.darkroomMix, 1, "case \(i)")
                XCTAssertEqual(d.light.g, 0); XCTAssertEqual(d.light.b, 0)
                XCTAssertEqual(Array(entries(d.metamericMatrix).dropFirst()), [Double](repeating: 0, count: 8), "case \(i)")
                XCTAssertFalse(d.glareClamped || d.darkContentRelief, "case \(i)")
            }
        }
        XCTAssertGreaterThan(red, 400, "the generator has to reach darkroom")
    }

    func testPausedOrOffIsNeutralForAnyInput() {
        var r = Rand(16)
        let panels = Self.panels(8, seed: 116)
        for i in 0 ..< 500 {
            var input = kernelInputs(&r, panels)
            if r.chance(0.5) { input.enabled = false } else { input.isPaused = true }
            let plan = PhotonKernel.evaluate(input)
            XCTAssertEqual(plan.baseTarget, .neutral, "case \(i)"); XCTAssertEqual(plan.surroundTarget, .neutral)
            XCTAssertTrue(plan.displayPlans.values.allSatisfy { $0.target == .neutral && $0.light == LightGains(r: 1, g: 1, b: 1) }, "case \(i)")
            XCTAssertEqual(plan.dawnBoostIntensity, 0)
            XCTAssertEqual(plan.roomCommand, RoomLightCommand(kelvin: 6500, dim: 1, phase: plan.lightState.phase, darkroom: false))
        }
    }

    // MARK: - ThermostatHysteresis

    private func target(_ r: inout Rand) -> DisplayEngine.Target {
        DisplayEngine.Target(kelvin: r.number(1200 ... 8000), dim: r.number(0.1 ... 1), darkroomMix: r.chance(0.2) ? 1 : 0)
    }

    private struct Envelope {
        var low: DisplayEngine.Target, high: DisplayEngine.Target
        init(_ t: DisplayEngine.Target) { low = t; high = t }
        mutating func add(_ t: DisplayEngine.Target) {
            low = .init(kelvin: min(low.kelvin, t.kelvin), dim: min(low.dim, t.dim), darkroomMix: min(low.darkroomMix, t.darkroomMix))
            high = .init(kelvin: max(high.kelvin, t.kelvin), dim: max(high.dim, t.dim), darkroomMix: max(high.darkroomMix, t.darkroomMix))
        }
        func holds(_ t: DisplayEngine.Target) -> Bool {
            t.kelvin >= low.kelvin - 1e-6 && t.kelvin <= high.kelvin + 1e-6 && t.dim >= low.dim - 1e-12 && t.dim <= high.dim + 1e-12
                && t.darkroomMix >= low.darkroomMix - 1e-12 && t.darkroomMix <= high.darkroomMix + 1e-12
        }
    }

    func testHysteresisFedByTheKernelNeverLeavesWhatItWasAskedFor() {
        var r = Rand(17)
        let panels = Self.panels(8, seed: 117)
        for run in 0 ..< 6 {
            var input = kernelInputs(&r, panels)
            input.enabled = true; input.isPaused = false; input.thermostatEnabled = true; input.contextOverride = .none
            var screens: [CGDirectDisplayID: (ThermostatHysteresis, Envelope)] = [:]
            for step in 0 ..< 500 {
                if r.chance(0.1) { input.displays[r.int(0 ... input.displays.count - 1)].screenSample = screen(&r) }
                if r.chance(0.03) { input.roomSample = room(&r) }
                if r.chance(0.01) { input.darkroomEnabled.toggle() }
                if r.chance(0.02) { input.peekingTrueColor.toggle() }
                input.now.addTimeInterval(r.number(0 ... 30))
                let plan = PhotonKernel.evaluate(input)
                for id in plan.displayPlans.keys.sorted() {
                    let goal = plan.displayPlans[id]!.target
                    var (h, seen) = screens[id] ?? (ThermostatHysteresis(shown: goal), Envelope(goal))
                    seen.add(goal)
                    let shown = h.step(toward: goal, elapsed: r.pick([1.0 / 60, 1.0 / 120, r.number(0 ... 0.5), 4]))
                    XCTAssertTrue(seen.holds(shown), "run \(run) step \(step): \(shown)")
                    screens[id] = (h, seen)
                }
            }
        }
    }

    func testHysteresisArrivesAtTheSamePlaceAt60HzAt120HzAndOnIrregularFrames() {
        var r = Rand(18)
        func advance(_ h: inout ThermostatHysteresis, _ goal: DisplayEngine.Target, _ seconds: Double, _ frame: () -> Double) {
            var left = seconds
            while left > 1e-9 { let dt = min(left, frame()); h.step(toward: goal, elapsed: dt); left -= dt }
        }
        for run in 0 ..< 20 {
            var slow = ThermostatHysteresis(shown: target(&r)), fast = slow, ragged = slow
            var jitter = Rand(UInt64(1800 + run))
            for segment in 0 ..< 30 {
                let goal = target(&r), seconds = r.number(0.05 ... 1.5)
                advance(&slow, goal, seconds) { 1.0 / 60 }
                advance(&fast, goal, seconds) { 1.0 / 120 }
                advance(&ragged, goal, seconds) { jitter.number(0.001 ... 0.1) }
                XCTAssertLessThan(slow.shown.distance(to: fast.shown), 1.01, "run \(run) segment \(segment)")
                XCTAssertLessThan(slow.shown.distance(to: ragged.shown), 1.01, "run \(run) segment \(segment)")
            }
        }
    }

    func testHysteresisIgnoresEveryNoiseInsideTheDeadbandAndNothingOutsideIt() {
        var r = Rand(19)
        for _ in 0 ..< 100 {
            let shown = DisplayEngine.Target(kelvin: r.number(1400 ... 6000), dim: r.number(0.25 ... 0.9))
            var h = ThermostatHysteresis(shown: shown)
            for _ in 0 ..< 100 { // at most 2.9 mired + 2.9 of dim, under the 6 of the deadband
                let noisy = DisplayEngine.Target(kelvin: 1_000_000 / (1_000_000 / shown.kelvin + r.number(-2.9 ... 2.9)), dim: shown.dim + r.number(-0.0072 ... 0.0072))
                XCTAssertEqual(h.step(toward: noisy, elapsed: r.number(0 ... 2)), shown)
                XCTAssertTrue(h.isSettled)
            }
            h.step(toward: DisplayEngine.Target(kelvin: shown.kelvin, dim: shown.dim + (r.chance(0.5) ? 0.0155 : -0.0155)), elapsed: 0)
            XCTAssertFalse(h.isSettled, "6.2 units is a real change")
        }
    }

    func testHysteresisSurvivesHostileFrameTimesInTheMiddleOfAMove() {
        var r = Rand(20)
        for run in 0 ..< 200 {
            let start = target(&r)
            var h = ThermostatHysteresis(shown: start), seen = Envelope(start), goal = start
            for _ in 0 ..< 60 {
                if r.chance(0.2) { goal = target(&r); seen.add(goal) }
                let dt = r.chance(0.3) ? r.pick([.nan, -1, -.infinity, 0, 1e-300, 1e9, .greatestFiniteMagnitude]) : r.number(0 ... 0.1)
                XCTAssertTrue(seen.holds(h.step(toward: goal, elapsed: dt)), "run \(run), \(dt) s")
            }
            h.step(toward: goal, elapsed: .infinity)
            XCTAssertTrue(h.isSettled, "run \(run)")
            XCTAssertLessThan(h.shown.distance(to: goal), ThermostatHysteresis.deadband, "run \(run)")
        }
    }

    // MARK: - CircadianLedger

    private func habit(_ r: inout Rand, _ cal: Calendar) -> LightHabit {
        LightHabit(wake: .from(minutes: r.int(0 ... 1439)), bed: .from(minutes: r.int(0 ... 1439)), calendar: cal)
    }

    private func reading(_ r: inout Rand) -> LightSample? {
        if r.chance(0.2) { return nil }
        return LightSample(medi: r.hostile(0 ... 2000), glare: r.hostile(0 ... 1), ceiling: r.hostile(0 ... 100), phase: r.pick(Phase.allCases), isAwake: r.chance(0.7))
    }

    private static let newYork = LightHabit(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), calendar: calendar("America/New_York"))

    private func lived(days: Int, seed: UInt64) -> CircadianLedger {
        var r = Rand(seed), t = epoch.addingTimeInterval(20 * 86400)
        var ledger = CircadianLedger.seeded(at: t, habit: Self.newYork)
        for _ in 0 ..< days * 24 {
            t.addTimeInterval(3600)
            ledger.advance(to: t, holding: reading(&r), habit: Self.newYork)
        }
        return ledger
    }

    private func assertHealthy(_ l: CircadianLedger, now: Date, _ note: String, line: UInt = #line) {
        XCTAssertTrue(l.isPlausible, "the next launch would move the file aside: \(note)", line: line)
        XCTAssertTrue((0 ... 1).contains(l.pressure.level), "S \(l.pressure.level) \(note)", line: line)
        XCTAssertTrue(l.twin.x.isFinite && l.twin.xc.isFinite && (0 ... 1).contains(l.twin.n), note, line: line)
        XCTAssertLessThanOrEqual(l.buckets.count, CircadianLedger.retainedHours, note, line: line)
        let oldest = CircadianLedger.hourIndex(now) - CircadianLedger.retainedHours
        XCTAssertTrue(l.buckets.allSatisfy { $0.hour > oldest }, "kept past a week \(note)", line: line)
        XCTAssertTrue(zip(l.buckets, l.buckets.dropFirst()).allSatisfy { $0.hour < $1.hour }, "hours out of order \(note)", line: line)
        XCTAssertLessThanOrEqual(l.dlmo.count, 8, note, line: line)
        XCTAssertTrue(zip(l.dlmo, l.dlmo.dropFirst()).allSatisfy { $1.timeIntervalSince($0) >= 12 * 3600 }, "DLMO twice a night \(note)", line: line)
        for score in [l.score(.morning), l.score(.evening)].compactMap({ $0 }) { XCTAssertTrue((0 ... 100).contains(score), note, line: line) }
    }

    func testAWeekAcrossTheDateLineAndEveryOffsetKeepsTheRecordSound() {
        var r = Rand(21)
        for trip in 0 ..< 3 {
            var cal = calendar(r.pick(worldZones)), h = habit(&r, cal)
            var t = epoch.addingTimeInterval(Double(r.int(40 ... 300)) * 86400)
            var l = CircadianLedger.seeded(at: t, habit: h)
            let end = t.addingTimeInterval(7 * 86400)
            while t < end {
                t.addTimeInterval(r.chance(0.04) ? r.number(18000 ... 72000) : r.number(30 ... 5400))
                if r.chance(0.04) { cal = calendar(r.pick(worldZones)); h.calendar = cal }
                if r.chance(0.02) { h = habit(&r, cal) }
                l.advance(to: t, holding: reading(&r), habit: h)
                assertHealthy(l, now: t, "trip \(trip) in \(cal.timeZone.identifier)")
            }
            let shift = TravelShiftPlan(destinationName: "x", offsetHours: [6, -9, 12][trip], startDate: t.addingTimeInterval(-86400))
            var home = Self.newYork; home.calendar = cal
            let s = l.summary(at: t, habit: home, travel: shift)
            assertUnit([s.sleepPressure])
            XCTAssertTrue((0 ..< 24).contains(s.dlmoHour) && (0 ..< 24).contains(s.cbtMinHour))
            for score in [s.morningLight, s.eveningLight].compactMap({ $0 }) { XCTAssertTrue((0 ... 100).contains(score)) }
        }
    }

    func testTheClockJumpingBackSixHoursAheadTwoDaysAndFifteenDays() {
        var r = Rand(22)
        let start = lived(days: 4, seed: 220), now = start.twin.timestamp
        for trial in 0 ..< 3 {
            var back = start; let earlier = now.addingTimeInterval(-r.number(19800 ... 23400))
            back.advance(to: earlier, holding: reading(&r), habit: Self.newYork)
            XCTAssertEqual(back.twin.timestamp, earlier)
            XCTAssertTrue(!back.buckets.isEmpty && back.buckets.allSatisfy { $0.hour < CircadianLedger.hourIndex(earlier) })
            assertHealthy(back, now: earlier, "-6 h, trial \(trial)")

            var ahead = start; let later = now.addingTimeInterval(r.number(46 * 3600 ... 50 * 3600))
            ahead.advance(to: later, holding: reading(&r), habit: Self.newYork)
            XCTAssertEqual(ahead.twin.timestamp, later); XCTAssertFalse(ahead.buckets.isEmpty)
            assertHealthy(ahead, now: later, "+48 h, trial \(trial)")

            var gone = start; let muchLater = now.addingTimeInterval(r.number(14.5 * 86400 ... 16 * 86400))
            gone.advance(to: muchLater, holding: reading(&r), habit: Self.newYork)
            XCTAssertEqual(gone.twin.timestamp, muchLater); XCTAssertTrue(gone.buckets.isEmpty)
            assertHealthy(gone, now: muchLater, "+15 d, trial \(trial)")
            gone.advance(to: muchLater.addingTimeInterval(3600), holding: nil, habit: Self.newYork)
            XCTAssertEqual(gone.twin.timestamp, muchLater.addingTimeInterval(3600))
        }
    }

    func testAnyOrderOfClockJumpsLeavesAFileTheNextLaunchAccepts() {
        var r = Rand(23)
        var l = lived(days: 2, seed: 230), t = l.twin.timestamp
        for step in 0 ..< 250 {
            let kind = r.unit()
            let jump: Double = kind < 0.12 ? -r.number(0 ... 60) // NTP
                : kind < 0.22 ? -r.number(61 ... 7200) // corrected
                : kind < 0.235 ? -r.number(7201 ... 30 * 86400) // start over
                : kind < 0.90 ? r.number(0 ... 7200)
                : kind < 0.985 ? r.number(7201 ... 5 * 86400)
                : r.number(14 * 86400 ... 60 * 86400)
            t = t.addingTimeInterval(jump)
            l.advance(to: t, holding: reading(&r), habit: Self.newYork)
            assertHealthy(l, now: t, "step \(step), jumped \(jump) s")
        }
    }

    func testHostileReadingsAndDatesNeverPoisonTheRecord() {
        var r = Rand(24)
        let start = lived(days: 1, seed: 240)
        let dates = [Double.nan, .infinity, -.infinity, 1e300, -1e300, Date.distantPast.timeIntervalSinceReferenceDate - 1e6, Date.distantFuture.timeIntervalSinceReferenceDate + 1e6]
        for i in 0 ..< 200 {
            var l = start
            let at = l.twin.timestamp.addingTimeInterval(r.number(0 ... 3600))
            let sample = LightSample(medi: r.hostile(0 ... 500, rate: 0.7), glare: r.hostile(0 ... 1, rate: 0.7), ceiling: r.hostile(0 ... 20, rate: 0.7), phase: r.pick(Phase.allCases), isAwake: r.chance(0.5))
            l.advance(to: at, holding: sample, habit: Self.newYork)
            let later = at.addingTimeInterval(r.number(1 ... 10800))
            l.advance(to: later, holding: nil, habit: Self.newYork)
            assertHealthy(l, now: later, "case \(i)")
            let before = l
            l.advance(to: Date(timeIntervalSinceReferenceDate: r.pick(dates)), holding: sample, habit: Self.newYork)
            XCTAssertEqual(l, before, "an impossible date changes nothing")
        }
    }

    func testASanitizedReadingIsInRangeOrAbsent() {
        var r = Rand(25)
        for _ in 0 ..< 3000 {
            let raw = LightSample(medi: r.hostile(-10 ... 300_000, rate: 0.4), glare: r.hostile(-1 ... 2, rate: 0.4), ceiling: r.hostile(-10 ... 200_000, rate: 0.4), phase: .night, isAwake: true)
            let clean = raw.sanitized
            XCTAssertEqual(clean == nil, !raw.medi.isFinite)
            guard let clean else { continue }
            XCTAssertTrue((0 ... 200_000).contains(clean.medi) && (0 ... 1).contains(clean.glare) && (0 ... 100_000).contains(clean.ceiling), "\(raw)")
            XCTAssertEqual(clean.sanitized, clean)
        }
    }

    private func encoded(_ l: CircadianLedger) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(l)
    }

    func testFuzzedHistoriesRoundTripThroughJSONByteForByte() throws {
        for seed in 260 ..< 263 {
            var l = lived(days: 3, seed: UInt64(seed))
            l.advance(to: l.twin.timestamp.addingTimeInterval(60), holding: nil, habit: Self.newYork) // the reading in force is never saved
            let data = try encoded(l)
            let back = try JSONDecoder().decode(CircadianLedger.self, from: data)
            XCTAssertEqual(back, l)
            XCTAssertEqual(try encoded(back), data)
        }
    }

    private func damaged(_ value: Any, _ r: inout Rand) -> Any {
        let junk: [Any] = [1e308, -1e308, -1.5, 0, 7, 1e18, "junk", true, NSNull(), [Any](), [String: Any]()]
        if var object = value as? [String: Any], !object.isEmpty, r.chance(0.97) {
            let key = r.pick(object.keys.sorted())
            object[key] = r.chance(0.08) ? nil : damaged(object[key]!, &r)
            return object
        }
        if var array = value as? [Any], !array.isEmpty, r.chance(0.97) {
            let i = r.int(0 ... array.count - 1)
            array[i] = damaged(array[i], &r)
            return array
        }
        if let number = value as? Double, r.chance(0.5) { return number + r.pick([-3600, -1, -0.5, 0.5, 1, 3600]) }
        return r.pick(junk)
    }

    func testADamagedLedgerFileNeverCrashesAndAnAcceptedOneStaysAcceptable() throws {
        var r = Rand(27)
        let good = try encoded(lived(days: 2, seed: 270))
        let object = try JSONSerialization.jsonObject(with: good)
        var accepted = 0
        for i in 0 ..< 600 {
            var data: Data
            switch r.int(0 ... 3) {
            case 0: data = good; data[r.int(0 ... data.count - 1)] = r.byte()
            case 1: data = good.prefix(r.int(0 ... good.count - 1))
            default:
                let mangled = damaged(object, &r)
                guard JSONSerialization.isValidJSONObject(mangled) else { continue }
                data = try JSONSerialization.data(withJSONObject: mangled, options: [.sortedKeys])
            }
            guard var l = try? JSONDecoder().decode(CircadianLedger.self, from: data), l.isPlausible else { continue }
            accepted += 1
            l.advance(to: l.twin.timestamp.addingTimeInterval(r.number(0 ... 7200)), holding: nil, habit: Self.newYork)
            XCTAssertTrue(l.isPlausible, "case \(i)")
        }
        XCTAssertGreaterThan(accepted, 50, "some damage has to get past the decoder, or nothing was tested")
    }

    func testSleepPressureStaysInTheUnitIntervalForAnyHistory() {
        var r = Rand(28)
        for _ in 0 ..< 500 {
            var s = SleepPressure.habitual(hoursAwake: r.number(0 ... 24), hoursSinceWake: r.number(0 ... 48))
            assertUnit([s.level])
            for _ in 0 ..< 30 {
                let hours = r.hostile(-5 ... 60), awake = r.chance(0.6)
                let next = s.advanced(hours: hours, awake: awake)
                assertUnit([next.level], "\(hours) h")
                if awake { XCTAssertGreaterThanOrEqual(next.level, s.level - 1e-15) } else { XCTAssertLessThanOrEqual(next.level, s.level + 1e-15) }
                s = next
            }
        }
    }

    func testLightCreditsAreMonotonicAndInTheUnitInterval() {
        var r = Rand(29)
        let levels = ((0 ..< 2000).map { _ in pow(10, r.number(-3 ... 6)) } + [0, 10, 100, 250, .greatestFiniteMagnitude]).sorted()
        var morning = 0.0, evening = 1.0
        for medi in levels {
            let m = CircadianLedger.morningCredit(medi), e = CircadianLedger.eveningCredit(medi)
            assertUnit([m, e], "\(medi)")
            XCTAssertGreaterThanOrEqual(m, morning); XCTAssertLessThanOrEqual(e, evening)
            morning = m; evening = e
        }
        for medi in Rand.poison { assertUnit([CircadianLedger.morningCredit(medi), CircadianLedger.eveningCredit(medi)], "\(medi)") }
    }

    func testTheLedgerDayMatchesTheWallClockInEveryZoneAndAroundEveryClockChange() throws {
        var r = Rand(30)
        for i in 0 ..< 1500 {
            let cal = calendar(r.pick(worldZones))
            var date = epoch.addingTimeInterval(Double(r.int(0 ... 2 * 365 * 86400)))
            if r.chance(0.5), let change = cal.timeZone.nextDaylightSavingTimeTransition(after: date) {
                date = change.addingTimeInterval(Double(r.int(-7200 ... 7200)))
            }
            let wake = ClockTime.from(minutes: r.int(0 ... 1439))
            let h = LightHabit(wake: wake, bed: wake.stepped(by: r.int(0 ... 1439)), calendar: cal)
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            var noon = try XCTUnwrap(cal.date(from: DateComponents(year: c.year, month: c.month, day: c.day, hour: 12)))
            if c.hour! * 60 + c.minute! < wake.minutes { noon = try XCTUnwrap(cal.date(byAdding: .day, value: -1, to: noon)) }
            let d = cal.dateComponents([.year, .month, .day], from: noon)
            XCTAssertEqual(h.day(at: date), d.year! * 10000 + d.month! * 100 + d.day!, "case \(i) \(cal.timeZone.identifier) wake \(wake.label) at \(date)")
            XCTAssertTrue((0 ..< 1440).contains(h.elapsed(at: date)))
            XCTAssertEqual(h.isAwake(at: date), h.elapsed(at: date) < h.awakeMinutes)
        }
    }

    func testATravelShiftClosesTheGapWithoutOvershootForAnyOffset() throws {
        var r = Rand(31)
        let cal = calendar("America/New_York")
        for i in 0 ..< 300 {
            let start = epoch.addingTimeInterval(Double(r.int(0 ... 365 * 86400)))
            let step = r.chance(0.15) ? r.pick([.nan, -1, 0, 1e9]) : r.number(0.25 ... 6)
            let plan = TravelShiftPlan(destinationName: "x", offsetHours: r.hostile(-30 ... 30), startDate: start, maxDailyShiftHours: step)
            XCTAssertTrue((-12 ... 12).contains(plan.offsetHours) && plan.maxDailyShiftHours >= 0.25 && plan.totalDays >= 1, "case \(i)")
            var left = 720
            for day in 0 ... min(plan.totalDays + 1, 50) {
                let date = try XCTUnwrap(cal.date(byAdding: .day, value: day, to: cal.date(bySettingHour: 12, minute: 0, second: 0, of: start)!))
                let shift = plan.shiftMinutes(on: date, calendar: cal)
                XCTAssertTrue(shift == 0 || (shift > 0) == (plan.offsetHours >= 0), "case \(i) day \(day): wrong way")
                XCTAssertLessThanOrEqual(abs(shift), left, "case \(i) day \(day): grew")
                if day > 0 { XCTAssertLessThanOrEqual(Double(left - abs(shift)), plan.maxDailyShiftHours * 60 + 1, "case \(i) day \(day)") }
                if day >= plan.totalDays { XCTAssertEqual(shift, 0, "case \(i)") }
                XCTAssertTrue((1 ... plan.totalDays).contains(plan.dayIndex(on: date, calendar: cal)))
                let times = plan.adjustedTimes(on: date, wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), calendar: cal)
                XCTAssertTrue((0 ..< 1440).contains(times.wake.minutes) && (0 ..< 1440).contains(times.bed.minutes))
                left = abs(shift)
            }
        }
    }

    /// Cuba, Chile and Lebanon spring forward at midnight, so that day starts at 01:00 and a span measured from it came up
    /// one short: every later day of the trip read as the one before.
    func testATripStartedOnADayWithNoMidnightStillCountsWholeDays() throws {
        for (zone, month, day) in [("America/Havana", 3, 8), ("America/Santiago", 9, 6), ("Asia/Beirut", 3, 29)] {
            let cal = calendar(zone)
            let start = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
            let plan = TravelShiftPlan(destinationName: zone, offsetHours: 6, startDate: start)
            for elapsed in 0 ... plan.totalDays {
                let date = try XCTUnwrap(cal.date(byAdding: .day, value: elapsed, to: start))
                XCTAssertEqual(plan.shiftMinutes(on: date, calendar: cal), max(0, 360 - 90 * elapsed), "\(zone) day \(elapsed)")
                XCTAssertEqual(plan.isComplete(on: date, calendar: cal), elapsed >= plan.totalDays, "\(zone) day \(elapsed)")
            }
        }
    }

    // MARK: - DDC/CI and hardware dimming

    /// VESA DDC/CI "VCP Feature Reply", written from the layout, not from the parser.
    private func reference(_ b: [UInt8]) -> Double? {
        guard b.count >= 11, b[0] == 0x6E, b[1] & 0x80 != 0, b[1] & 0x7F >= 8, b[2] == 0x02, b[3] == 0x00, b[4] == 0x10,
              b[0 ..< 10].reduce(UInt8(0x50), ^) == b[10] else { return nil }
        let top = Int(b[6]) << 8 | Int(b[7]), now = Int(b[8]) << 8 | Int(b[9])
        return top > 0 ? min(1, Double(now) / Double(top)) : nil
    }

    private func reply(max top: Int, current: Int, type: UInt8 = 0, length: UInt8 = 0x88) -> [UInt8] {
        var b: [UInt8] = [0x6E, length, 0x02, 0x00, 0x10, type, UInt8(top >> 8), UInt8(top & 0xFF), UInt8(current >> 8), UInt8(current & 0xFF)]
        b.append(b.reduce(UInt8(0x50), ^))
        return b
    }

    func testDDCParserAgreesWithTheReplyLayoutOnFuzzedPackets() {
        var r = Rand(32)
        var accepted = 0, rejected = 0
        for i in 0 ..< 4000 {
            var bytes = r.chance(0.15)
                ? (0 ..< r.int(0 ... 16)).map { _ in r.byte() }
                : reply(max: r.chance(0.1) ? 0 : r.int(1 ... 65535), current: r.int(0 ... 65535), type: r.byte(), length: r.pick([0x88, 0x88, 0x89, 0xFF, 0x87, 0x08]))
            if bytes.count == 11 {
                if r.chance(0.5) { bytes[r.int(0 ... 9)] = r.byte() }
                if r.chance(0.5) { bytes[10] = bytes[0 ..< 10].reduce(UInt8(0x50), ^) } // a bad field with a good checksum
                if r.chance(0.1) { bytes.removeLast(r.int(1 ... 3)) } else { bytes += (0 ..< r.int(0 ... 3)).map { _ in r.byte() } }
            }
            let got = HardwareBrightnessController.parseDDCVCP10Reply(bytes)
            XCTAssertEqual(got, reference(bytes), "case \(i): \(bytes)")
            if got == nil { rejected += 1 } else { accepted += 1 }
        }
        XCTAssertGreaterThan(accepted, 800); XCTAssertGreaterThan(rejected, 800)
    }

    func testDDCRejectsEverySingleBitFlipUnderTheChecksum() {
        var r = Rand(33)
        for _ in 0 ..< 100 {
            let top = r.int(1 ... 65535), current = r.int(0 ... top)
            let good = reply(max: top, current: current, type: r.byte()) + [r.byte()]
            XCTAssertEqual(HardwareBrightnessController.parseDDCVCP10Reply(good), Double(current) / Double(top))
            for index in 0 ..< 11 {
                for bit in 0 ..< 8 {
                    var bad = good
                    bad[index] ^= 1 << bit
                    XCTAssertNil(HardwareBrightnessController.parseDDCVCP10Reply(bad), "byte \(index) bit \(bit) of \(good)")
                }
            }
            var trailing = good
            trailing[11] ^= 0xFF
            XCTAssertEqual(HardwareBrightnessController.parseDDCVCP10Reply(trailing), Double(current) / Double(top))
        }
    }

    func testDDCRejectsShortAndZeroMaximumRepliesAndCapsAnOvershoot() {
        let good = reply(max: 100, current: 50)
        for length in 0 ... 10 { XCTAssertNil(HardwareBrightnessController.parseDDCVCP10Reply(Array(good.prefix(length))), "\(length) bytes") }
        for current in [0, 1, 100, 65535] { XCTAssertNil(HardwareBrightnessController.parseDDCVCP10Reply(reply(max: 0, current: current))) }
        for current in [101, 255, 65535] { XCTAssertEqual(HardwareBrightnessController.parseDDCVCP10Reply(reply(max: 100, current: current)), 1) }
        XCTAssertEqual(HardwareBrightnessController.parseDDCVCP10Reply(reply(max: 65535, current: 0)), 0)
        XCTAssertNil(HardwareBrightnessController.parseDDCVCP10Reply([UInt8](repeating: 0, count: 12)))
    }

    func testHardwareSplitNeverRaisesTheBacklightAndKeepsTheProduct() {
        var r = Rand(35)
        for _ in 0 ..< 5000 {
            let dim = r.hostile(-0.5 ... 1.5), baseline = r.hostile(0 ... 1), floor = r.hostile(0 ... 0.2)
            let s = HardwareDimSplit.split(requestedDim: dim, baselineBrightness: baseline, hardwareFloor: floor)
            assertUnit([s.hardwareBrightness, s.softwareDim], "dim \(dim) baseline \(baseline) floor \(floor)")
            XCTAssertLessThanOrEqual(s.hardwareBrightness, unitClamp(baseline) + 1e-12)
            if unitClamp(baseline) > 1e-9 { XCTAssertEqual(s.hardwareBrightness * s.softwareDim, unitClamp(dim) * unitClamp(baseline), accuracy: 1e-9) }
        }
    }

    func testHardwareSplitIsMonotonicInTheRequestedDim() {
        var r = Rand(36)
        for _ in 0 ..< 300 {
            let baseline = r.number(0 ... 1), floor = r.number(0 ... 0.2)
            var last = HardwareDimSplit(hardwareBrightness: 0, softwareDim: 0)
            for dim in ((0 ..< 40).map { _ in r.unit() } + [0, 1]).sorted() {
                let s = HardwareDimSplit.split(requestedDim: dim, baselineBrightness: baseline, hardwareFloor: floor)
                XCTAssertGreaterThanOrEqual(s.hardwareBrightness, last.hardwareBrightness - 1e-12)
                XCTAssertGreaterThanOrEqual(s.hardwareBrightness * s.softwareDim, last.hardwareBrightness * last.softwareDim - 1e-12)
                last = s
            }
        }
    }

    func testRebaseNeverTakesEmbersOwnWriteForTheUser() {
        var r = Rand(37)
        for _ in 0 ..< 2000 {
            var state = UserBrightnessRebase(baseline: r.number(0 ... 1))
            let dim = r.number(0.05 ... 1)
            let written = state.step(requestedDim: dim, observedHardware: nil).hardwareBrightness
            state.recordWrite(written)
            // Exact, DDC's 0...100, a 10-bit backlight, DisplayServices' Float, and just inside the threshold.
            for seen in [written, (written * 100).rounded() / 100, (written * 1023).rounded() / 1023, Double(Float(written)), written + 0.0249, written - 0.0249] {
                var copy = state
                XCTAssertFalse(copy.observe(hardwareBrightness: seen, currentDim: dim), "wrote \(written), read \(seen)")
                XCTAssertEqual(copy.baseline, state.baseline)
            }
        }
    }

    func testRebaseNeverRatchetsOverALongRunOfDimChanges() {
        var r = Rand(38)
        for _ in 0 ..< 40 {
            let initial = r.number(0 ... 1)
            var state = UserBrightnessRebase(baseline: initial), hardware = initial, lastDim = 1.0
            for _ in 0 ..< 400 {
                let dim = r.number(0.05 ... 1)
                let split = state.step(requestedDim: dim, observedHardware: hardware, previousDim: lastDim)
                state.recordWrite(split.hardwareBrightness)
                hardware = (split.hardwareBrightness * 100).rounded() / 100
                lastDim = dim
            }
            XCTAssertEqual(state.baseline, initial)
        }
    }

    func testRebaseTakesARealDragAsTheNewBaseline() {
        var r = Rand(39)
        var reproduced = 0
        for _ in 0 ..< 3000 {
            var state = UserBrightnessRebase(baseline: r.number(0 ... 1))
            let dim = r.number(0.05 ... 1)
            state.recordWrite(state.step(requestedDim: dim, observedHardware: nil).hardwareBrightness)
            let before = state.lastWrittenHardware!, drag = r.unit()
            guard abs(drag - before) >= 0.026 else { continue }
            XCTAssertTrue(state.observe(hardwareBrightness: drag, currentDim: dim))
            XCTAssertEqual(state.lastWrittenHardware, drag)
            XCTAssertEqual(state.baseline, min(1, drag / dim), accuracy: 1e-12)
            XCTAssertFalse(state.observe(hardwareBrightness: drag, currentDim: dim), "once")
            if drag <= dim {
                let split = HardwareDimSplit.split(requestedDim: dim, baselineBrightness: state.baseline)
                XCTAssertEqual(split.hardwareBrightness * split.softwareDim, drag, accuracy: 1e-9)
                reproduced += 1
            }
        }
        XCTAssertGreaterThan(reproduced, 1000)
    }

    func testRebaseIgnoresUnusableReadingsAndStaysInItsRange() {
        var r = Rand(40)
        for poison in [Double.nan, .infinity, -.infinity] {
            var state = UserBrightnessRebase(baseline: 0.6, lastWrittenHardware: 0.3)
            let before = state
            XCTAssertFalse(state.observe(hardwareBrightness: poison, currentDim: 0.5))
            state.recordWrite(poison)
            XCTAssertEqual(state, before)
        }
        for _ in 0 ..< 1000 {
            var state = UserBrightnessRebase(baseline: r.hostile(0 ... 1, rate: 0.6), lastWrittenHardware: r.chance(0.5) ? nil : r.hostile(0 ... 1, rate: 0.6))
            for _ in 0 ..< 10 {
                let split = state.step(requestedDim: r.hostile(0 ... 1, rate: 0.5), observedHardware: r.chance(0.3) ? nil : r.hostile(-1 ... 2, rate: 0.5), previousDim: r.chance(0.5) ? nil : r.hostile(0 ... 1, rate: 0.5))
                XCTAssertTrue(UserBrightnessRebase.baselineRange.contains(state.baseline))
                assertUnit([split.hardwareBrightness, split.softwareDim] + [state.lastWrittenHardware].compactMap { $0 })
            }
        }
    }

    // MARK: - Lamps, displays, breath, loupe, EDR

    private func inside(_ p: HueGamut.Point, _ g: HueGamut) -> Bool {
        let det = (g.green.y - g.blue.y) * (g.red.x - g.blue.x) + (g.blue.x - g.green.x) * (g.red.y - g.blue.y)
        let a = ((g.green.y - g.blue.y) * (p.x - g.blue.x) + (g.blue.x - g.green.x) * (p.y - g.blue.y)) / det
        let b = ((g.blue.y - g.red.y) * (p.x - g.blue.x) + (g.red.x - g.blue.x) * (p.y - g.blue.y)) / det
        return a >= -1e-9 && b >= -1e-9 && 1 - a - b >= -1e-9
    }

    func testHueClampAlwaysLandsInsideTheLampTriangle() {
        var r = Rand(41)
        for gamut in [HueGamut.a, .b, .c] {
            for _ in 0 ..< 2000 {
                let p = HueGamut.Point(x: r.hostile(-1 ... 2), y: r.hostile(-1 ... 2))
                let q = gamut.clamp(p)
                XCTAssertTrue(q.x.isFinite && q.y.isFinite && inside(q, gamut), "\(p) -> \(q)")
            }
        }
    }

    func testHueClampKeepsReachableColorsAndPicksTheNearestEdgeForTheRest() {
        var r = Rand(42)
        for gamut in [HueGamut.a, .b, .c] {
            func reachable() -> HueGamut.Point {
                var a = r.number(0.01 ... 1), b = r.number(0.01 ... 1), c = r.number(0.01 ... 1)
                let sum = a + b + c
                a /= sum; b /= sum; c /= sum
                return .init(x: a * gamut.red.x + b * gamut.green.x + c * gamut.blue.x, y: a * gamut.red.y + b * gamut.green.y + c * gamut.blue.y)
            }
            let samples = (0 ..< 100).map { _ in reachable() } + [gamut.red, gamut.green, gamut.blue]
            for p in samples.dropLast(3) { XCTAssertEqual(gamut.clamp(p), p) }
            for _ in 0 ..< 500 {
                let p = HueGamut.Point(x: r.number(-0.5 ... 1.5), y: r.number(-0.5 ... 1.5))
                let q = gamut.clamp(p)
                let best = hypot(q.x - p.x, q.y - p.y)
                XCTAssertTrue(samples.allSatisfy { best <= hypot($0.x - p.x, $0.y - p.y) + 1e-12 }, "\(p) -> \(q)")
                let again = gamut.clamp(q)
                XCTAssertEqual(again.x, q.x, accuracy: 1e-12); XCTAssertEqual(again.y, q.y, accuracy: 1e-12)
            }
        }
    }

    func testEveryLampPayloadIsValidJSONInRange() throws {
        var r = Rand(43)
        for i in 0 ..< 600 {
            let command = RoomLightCommand(kelvin: r.hostile(500 ... 50000, rate: 0.3), dim: r.hostile(0 ... 1, rate: 0.3), phase: r.pick(Phase.allCases), darkroom: r.chance(0.3))
            let transition = r.hostile(0 ... 10, rate: 0.3)
            let payloads = [command.huePayload(transition: transition), command.hueXYPayload(gamut: r.pick([.a, .b, .c]), transition: transition), command.wledPayload(transition: transition), command.webhookPayload()]
            for payload in payloads {
                XCTAssertTrue(JSONSerialization.isValidJSONObject(payload), "case \(i): \(payload)")
                if let bri = payload["bri"] as? Int { XCTAssertTrue((1 ... 254).contains(bri)) }
                if let tenths = payload["transitiontime"] as? Int { XCTAssertTrue((0 ... 600).contains(tenths)) }
                if let xy = payload["xy"] as? [Double] { assertUnit(xy, "case \(i)") }
            }
            XCTAssertTrue((153 ... 500).contains(command.mired))
            let rgb = command.rgb255
            XCTAssertTrue([rgb.r, rgb.g, rgb.b].allSatisfy { (0 ... 255).contains($0) })
        }
    }

    private func layout(_ r: inout Rand) -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var x = 0.0
        return (1 ... r.int(1 ... 4)).map { id in
            let width = Double(r.int(400 ... 3000))
            defer { x += width }
            return (id: CGDirectDisplayID(id), bounds: CGRect(x: x, y: Double(r.int(-300 ... 300)), width: width, height: Double(r.int(600 ... 1600))))
        }
    }

    func testWindowsBypassExactlyTheDisplaysThatHoldAQuarterOrTheLargestShare() {
        var r = Rand(44)
        for i in 0 ..< 800 {
            let displays = layout(&r)
            let windows = (0 ..< r.int(1 ... 3)).map { _ in CGRect(x: r.number(-800 ... 7000), y: r.number(-600 ... 1600), width: r.number(1 ... 3000), height: r.number(1 ... 1800)) }
            let got = DisplayManager.intersectingDisplayIDs(windowRects: windows, displayBounds: displays)
            var union: Set<CGDirectDisplayID> = []
            for window in windows {
                let one = DisplayManager.intersectingDisplayIDs(windowRects: [window], displayBounds: displays)
                union.formUnion(one)
                let shares = displays.map { d -> (CGDirectDisplayID, CGFloat) in
                    let o = window.intersection(d.bounds)
                    return (d.id, o.isNull ? 0 : o.width * o.height / (window.width * window.height))
                }
                let largest = shares.map(\.1).max()!
                for (id, share) in shares {
                    if share >= 0.2500001 { XCTAssertTrue(one.contains(id), "case \(i): a quarter share was left tinted") }
                    if one.contains(id) { XCTAssertTrue(share >= 0.2499999 || share == largest && share > 0, "case \(i): \(share) is neither") }
                }
                XCTAssertEqual(one.isEmpty, largest == 0, "case \(i)")
            }
            XCTAssertEqual(got, union, "case \(i): one window changed another's answer")
        }
    }

    func testAnOverhangUnderAQuarterNeverBypassesTheNeighbour() {
        var r = Rand(45)
        let displays: [(id: CGDirectDisplayID, bounds: CGRect)] = [(1, CGRect(x: 0, y: 0, width: 1920, height: 1080)), (2, CGRect(x: 1920, y: 0, width: 1920, height: 1080))]
        func bypassed(width: Double, over: Double) -> Set<CGDirectDisplayID> {
            DisplayManager.intersectingDisplayIDs(windowRects: [CGRect(x: 1920 - width + over, y: 100, width: width, height: 500)], displayBounds: displays)
        }
        for _ in 0 ..< 500 {
            let width = Double(r.int(400 ... 1800))
            XCTAssertEqual(bypassed(width: width, over: 1), [1], "1 px")
            XCTAssertEqual(bypassed(width: width, over: r.number(0.5 ... width * 0.249)), [1])
            XCTAssertEqual(bypassed(width: width, over: r.number(width * 0.251 ... width * 0.749)), [1, 2])
            XCTAssertEqual(bypassed(width: width, over: r.number(width * 0.751 ... width - 1)), [2])
        }
        XCTAssertEqual(bypassed(width: 400, over: 100), [1, 2], "exactly a quarter counts")
    }

    func testAWindowSplitIntoSliversKeepsOnlyTheLargestAndEmptyRectsKeepNothing() {
        var r = Rand(46)
        for _ in 0 ..< 300 {
            var widths = [220.0, 210, 200, 190, 180]
            for i in widths.indices.reversed() where i > 0 { widths.swapAt(i, r.int(0 ... i)) }
            var x = 0.0
            let displays = widths.enumerated().map { index, width -> (id: CGDirectDisplayID, bounds: CGRect) in
                defer { x += width }
                return (CGDirectDisplayID(index + 1), CGRect(x: x, y: 0, width: width, height: 800))
            }
            let window = CGRect(x: 0, y: 0, width: x, height: 800)
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: [window], displayBounds: displays), [CGDirectDisplayID(widths.firstIndex(of: 220)! + 1)])
            let empty = [CGRect.zero, CGRect(x: 10, y: 10, width: 0, height: 50), CGRect(x: 10, y: 10, width: 50, height: 0), CGRect.null, CGRect(x: -5000, y: 0, width: 100, height: 100)]
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: empty, displayBounds: displays), [])
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: [window], displayBounds: []), [])
        }
    }

    private func wave(_ r: inout Rand) -> CandleBreathWave {
        CandleBreathWave(cycleSeconds: r.number(0.3 ... 12), dips: (0 ..< r.int(1 ... 5)).map { _ in r.number(0 ... 0.5) }, fallFraction: r.number(0.05 ... 0.95))
    }

    func testCandleBreathIsContinuousAndNeverDipsPastItsDeepestBreath() {
        var r = Rand(47)
        for w in [CandleBreathWave.bedtime] + (0 ..< 40).map({ _ in wave(&r) }) {
            let deepest = w.dips.max()!, h = w.duration / 2000
            // Smootherstep's steepest slope is 15/8.
            let steepest = deepest * 1.875 / (min(w.fallFraction, 1 - w.fallFraction) * w.cycleSeconds)
            var last = w.brightness(at: 0)
            XCTAssertEqual(last, 1)
            for i in 1 ... 2000 {
                let now = w.brightness(at: Double(i) * h)
                XCTAssertTrue(now >= 1 - deepest - 1e-12 && now <= 1 + 1e-12)
                XCTAssertLessThanOrEqual(abs(now - last), steepest * h + 1e-9, "jump at \(Double(i) * h) s of \(w)")
                last = now
            }
            XCTAssertEqual(w.brightness(at: w.duration), 1)
            XCTAssertEqual(w.brightness(at: w.duration.nextDown), 1, accuracy: 1e-9)
        }
    }

    func testCandleBreathBottomsOutAtEachDipInTurn() {
        var r = Rand(48)
        for w in [CandleBreathWave.bedtime] + (0 ..< 100).map({ _ in wave(&r) }) {
            for (i, dip) in w.dips.enumerated() {
                XCTAssertEqual(w.brightness(at: (Double(i) + w.fallFraction) * w.cycleSeconds), 1 - dip, accuracy: 1e-9)
                XCTAssertEqual(w.brightness(at: Double(i) * w.cycleSeconds), 1, accuracy: 1e-9)
            }
        }
        XCTAssertEqual(CandleBreathWave.bedtime.dips, CandleBreathWave.bedtime.dips.sorted(by: >), "each breath shallower")
    }

    func testCandleBreathWithUnusableTimeOrShapeDimsNothing() {
        let good = CandleBreathWave.bedtime
        for t in [Double.nan, .infinity, -.infinity, -1, -0.0, 0, good.duration, good.duration * 2] { XCTAssertEqual(good.brightness(at: t), 1, "\(t)") }
        for bad in [
            CandleBreathWave(cycleSeconds: 0), CandleBreathWave(cycleSeconds: -1), CandleBreathWave(cycleSeconds: .nan), CandleBreathWave(dips: []),
            CandleBreathWave(fallFraction: 0), CandleBreathWave(fallFraction: 1), CandleBreathWave(fallFraction: .nan), CandleBreathWave(fallFraction: -1), CandleBreathWave(fallFraction: 2),
        ] {
            for t in [0.001, 1.0, 5] { XCTAssertEqual(bad.brightness(at: t), 1, "\(bad) at \(t)") }
        }
        for huge in [CandleBreathWave(cycleSeconds: .infinity), CandleBreathWave(cycleSeconds: .greatestFiniteMagnitude)] {
            XCTAssertEqual(huge.brightness(at: 5), 1, accuracy: 1e-9)
        }
    }

    func testLoupeSpringStaysFiniteUnderHostileInputs() {
        var r = Rand(50)
        for run in 0 ..< 500 {
            var s = OpticalLoupeSpring(initial: r.hostile(-500 ... 500), target: r.chance(0.3) ? nil : r.hostile(-500 ... 500), velocity: r.hostile(-1000 ... 1000), response: r.hostile(0.05 ... 1), settleTolerance: r.hostile(0.0001 ... 0.01))
            for _ in 0 ..< 40 {
                if r.chance(0.2) { s.setTarget(r.hostile(-500 ... 500), immediate: r.chance(0.2)) }
                s.step(dt: r.chance(0.3) ? r.pick([.nan, -1, 0, 1e-12, 10, 1e6, .infinity, .greatestFiniteMagnitude]) : r.number(0 ... 0.05))
                XCTAssertTrue(s.current.isFinite && s.target.isFinite && s.velocity.isFinite, "run \(run): \(s)")
            }
        }
    }

    func testLoupeSpringLandsWhereverTheFramesFall() {
        var r = Rand(51)
        for _ in 0 ..< 300 {
            let start = OpticalLoupeSpring(initial: r.number(-500 ... 500), target: r.number(-500 ... 500), velocity: r.number(-1000 ... 1000), response: r.number(0.05 ... 1), settleTolerance: 1e-12)
            let seconds = r.number(0.001 ... 0.2)
            var whole = start, pieces = start, left = seconds
            whole.step(dt: seconds)
            while left > 1e-12 { let dt = min(left, r.number(0.0005 ... 0.02)); pieces.step(dt: dt); left -= dt }
            XCTAssertEqual(whole.current, pieces.current, accuracy: 1e-6)
            XCTAssertEqual(whole.velocity, pieces.velocity, accuracy: 1e-4)
        }
    }

    func testLoupeSpringFromRestNeverOvershootsAndAlwaysArrives() {
        var r = Rand(52)
        for run in 0 ..< 200 {
            let from = r.number(-500 ... 500), to = r.number(-500 ... 500)
            var s = OpticalLoupeSpring(initial: from, target: to, response: r.number(0.05 ... 1))
            var gap = abs(to - from), frames = 0
            while !s.isSettled, frames < 3000 {
                s.step(dt: r.number(1.0 / 240 ... 1.0 / 20))
                XCTAssertGreaterThanOrEqual((to - s.current) * (to - from >= 0 ? 1 : -1), -1e-9, "overshot, run \(run)")
                XCTAssertLessThanOrEqual(abs(to - s.current), gap + 1e-9, "moved away, run \(run)")
                gap = abs(to - s.current); frames += 1
            }
            XCTAssertTrue(s.isSettled, "run \(run)")
            XCTAssertEqual(s.current, to, accuracy: 0.001)
        }
    }

    func testEDREmissionNeverExceedsThePanelsHeadroom() {
        var r = Rand(53)
        for _ in 0 ..< 3000 {
            let intensity = r.hostile(-0.5 ... 1.5), headroom = r.hostile(0 ... 16)
            let c = DawnBoostMath.edrEmissionRGB(intensity: intensity, maxHeadroom: headroom)
            XCTAssertTrue(c.r.isFinite && c.g.isFinite && c.b.isFinite)
            guard intensity > 0.01, headroom > 1.05 else {
                XCTAssertEqual(c.r, 0); XCTAssertEqual(c.g, 0); XCTAssertEqual(c.b, 0)
                continue
            }
            XCTAssertTrue(c.r > 0 && c.r <= c.g && c.g <= c.b && c.b >= 1)
            XCTAssertLessThanOrEqual(Double(c.b), min(2.4, headroom) + 1e-6, "intensity \(intensity) headroom \(headroom)")
            XCTAssertGreaterThanOrEqual(DawnBoostMath.edrEmissionRGB(intensity: intensity + 0.1, maxHeadroom: headroom).b, c.b)
            XCTAssertGreaterThanOrEqual(DawnBoostMath.edrEmissionRGB(intensity: intensity, maxHeadroom: headroom * 1.1).b, c.b)
        }
    }

    func testHeadroomHelpersStayBetweenSDRAndThePotential() {
        var r = Rand(54)
        for _ in 0 ..< 4000 {
            let live: Double? = r.chance(0.15) ? nil : r.hostile(0 ... 16), potential = r.hostile(0.5 ... 16), active = r.chance(0.5)
            let top = potential.isFinite ? max(1, potential) : 1
            let effective = DawnBoostMath.effectiveLiveHeadroom(live: live, potential: potential)
            let found = DawnBoostMath.discoverableHeadroom(live: live ?? .nan, potential: potential, edrActive: active)
            let note = "live \(String(describing: live)) potential \(potential) active \(active)"
            if top <= 1.01 {
                XCTAssertEqual(effective, 1, note); XCTAssertEqual(found, 1, note)
            } else if let live, live.isFinite, live > 1.01 {
                XCTAssertEqual(effective, min(top, live), note); XCTAssertEqual(found, min(top, live), note)
            } else {
                XCTAssertEqual(found, active ? 1 : top, note)
                XCTAssertEqual(effective, live?.isFinite == true ? 1 : top, note)
            }
        }
    }

    func testThermalScaleHaloWidthAndNotchStayBounded() {
        var r = Rand(55)
        let states: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        let scales = states.map { DawnBoostMath.thermalScale(thermalState: $0, lowPowerMode: false) }
        XCTAssertEqual(scales, scales.sorted(by: >)); assertUnit(scales)
        for state in states { XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: state, lowPowerMode: true), 0) }
        for _ in 0 ..< 1500 {
            let size = CGSize(width: r.hostile(0 ... 8000), height: r.hostile(0 ... 5000))
            XCTAssertTrue((12 ... 28).contains(DawnBoostMath.haloThickness(for: size)), "\(size)")
            let frame = CGRect(x: r.number(-4000 ... 4000), y: r.number(-2000 ... 2000), width: r.number(0 ... 6000), height: r.number(0 ... 4000))
            func aux() -> CGRect? { r.chance(0.3) ? nil : CGRect(x: r.number(-6000 ... 9000), y: 0, width: r.number(0 ... 3000), height: 32) }
            let top = r.hostile(0 ... 80)
            let notch = DawnBoostMath.notchMetrics(screenFrame: frame, safeAreaTop: top, auxiliaryTopLeft: aux(), auxiliaryTopRight: aux())
            XCTAssertTrue(notch.width >= 0 && notch.width <= frame.width * 0.5 + 1e-9, "\(notch)")
            XCTAssertTrue(notch.centerX >= 0 && notch.centerX <= frame.width + 1e-9, "\(notch)")
            XCTAssertTrue(notch.inset == 0 || Double(notch.inset) == top, "\(notch)")
        }
    }

    // MARK: - Command bridge

    private func assertInRange(_ command: EmberCommand?, _ url: URL) {
        switch command {
        case let .pause(hours):
            XCTAssertTrue(hours.isFinite && hours > 0 && hours <= 168, "\(url)")
        case let .setManual(kelvin, dim):
            XCTAssertTrue(kelvin != nil || dim != nil, "\(url)")
            if let kelvin { XCTAssertTrue(kelvin.isFinite && kelvin > 0, "\(url)") }
            if let dim { XCTAssertTrue(dim >= 0 && dim <= 1, "\(url)") }
        default:
            break
        }
    }

    func testFuzzedEmberURLsNeverTrapAndParseOnlyInRange() {
        var r = Rand(56)
        let schemes = ["ember", "ember", "ember", "EMBER", "Ember", "https", "embr", "ember-x"]
        let hosts = ["pause", "pause", "set", "set", "resume", "night", "on", "off", "strength", "darkroom", "thermostat", "aperture", "dawn", "loupe", "breath", "reset", "status", "activate", "PAUSE", "unknown", "", "..", "%00", "p%C3%A4use", "user:pw@off", "off:99999"]
        let paths = ["", "", "/", "/../../etc/passwd", "//", "/%2e%2e%2f%2e%2e", "/a/b/c", "/%00", ";x"]
        let keys = ["hours", "until", "on", "value", "kelvin", "dim", "HOURS", "Dim", "", "x%20y", "kelvin%00"]
        let values = ["", "1", "0", "-1", "2.5", "168", "169", "nan", "NaN", "inf", "-inf", "1e999", "-1e999", "1e-999", "0x1p4", "99999999999999999999999999", "%EF%BC%92", "morning", "MORNING", "true", "false", "maybe", "deep", "ultra", "%20", "%00", "1,5", "..%2F..", "%F0%9F%94%A5", "=&=", "2200", "0.5"]
        var parsed = 0
        for _ in 0 ..< 4000 {
            let scheme = r.pick(schemes), host = r.pick(hosts)
            let query = (0 ..< r.int(0 ... 4)).map { _ in r.chance(0.9) ? "\(r.pick(keys))=\(r.pick(values))" : r.pick(keys) }.joined(separator: "&")
            guard let url = URL(string: "\(scheme)://\(host)\(r.pick(paths))" + (query.isEmpty ? "" : "?\(query)")) else { continue }
            let command = CommandBridge.parse(url: url)
            assertInRange(command, url)
            if scheme.lowercased() != "ember" || host == "activate" || host.isEmpty { XCTAssertNil(command, "\(url)") }
            if command != nil { parsed += 1 }
        }
        XCTAssertGreaterThan(parsed, 800, "the fuzzer has to reach real commands")
    }

    func testEveryCommandURLBoundaryIsExact() throws {
        let cases: [(String, EmberCommand?)] = [
            ("ember://pause?hours=168", .pause(hours: 168)), ("ember://pause?hours=168.000001", nil), ("ember://pause?hours=169", nil), ("ember://pause?hours=1e999", nil),
            ("ember://pause?hours=nan", nil), ("ember://pause?hours=inf", nil), ("ember://pause?hours=-0", nil), ("ember://pause?hours=", nil),
            ("ember://set?dim=0", .setManual(kelvin: nil, dim: 0)), ("ember://set?dim=1", .setManual(kelvin: nil, dim: 1)), ("ember://set?dim=1.0000001", nil), ("ember://set?dim=nan", nil),
            ("ember://set?kelvin=0", nil), ("ember://set?kelvin=inf", nil), ("ember://set?kelvin=nan", nil), ("ember://set?kelvin=1e999&dim=0.5", nil), ("ember://set?kelvin=2200&dim=2", nil),
            ("EMBER://PAUSE?HOURS=2", .pause(hours: 2)), ("ember://pause?hours=2&HOURS=3", .pause(hours: 3)), ("ember://pause?until=morning&hours=999", .pauseUntilMorning),
            ("ember://off/../../etc/passwd", .setEnabled(false)), ("ember:pause", nil), ("ember:///pause", nil), ("ember://night?on", nil), ("ember://darkroom?on=%20YES%20", .setDarkroom(true)),
        ]
        for (raw, want) in cases {
            XCTAssertEqual(CommandBridge.parse(url: try XCTUnwrap(URL(string: raw))), want, raw)
        }
    }

    private func snapshot(_ r: inout Rand) -> CommandBridge.StatusSnapshot {
        func maybe() -> Double? { r.chance(0.2) ? nil : r.hostile(-1000 ... 100_000, rate: 0.35) }
        let displays: [CommandBridge.Display]? = r.chance(0.2) ? nil : (0 ..< r.int(0 ... 3)).map { i in
            CommandBridge.Display(id: "id-\(i)", name: r.pick(["", "Studio \"XDR\"", "モニタ 🔥", "a\u{0}b\n\\"]), kelvin: maybe(), dim: maybe(), screenMEDI: maybe(), pinnedTrueColor: r.chance(0.5), glareClamped: r.chance(0.5), darkContentRelief: r.chance(0.5))
        }
        return CommandBridge.StatusSnapshot(
            enabled: r.chance(0.5), active: r.chance(0.5), phase: r.pick(Phase.allCases).rawValue, kelvin: r.hostile(1000 ... 8000, rate: 0.35), dim: r.hostile(0 ... 1, rate: 0.35),
            strength: r.pick(NightStrength.allCases).rawValue, darkroom: r.chance(0.5), paused: r.chance(0.5), cameraSafe: r.chance(0.5), roomLux: maybe(), roomCCT: maybe(),
            retinalMelanopicEDI: maybe(), estimatedDLMOHour: maybe(), dawnBoostIntensity: maybe(), writePath: r.chance(0.5) ? nil : "gammaTable",
            updatedAt: epoch.addingTimeInterval(Double(r.int(0 ... 31_536_000))), sleepPressure: maybe(), morningLightScore: r.chance(0.5) ? nil : r.int(0 ... 100),
            eveningLightScore: nil, dlmoDriftMinutesPerDay: maybe(), prcZone: nil, melanopicCutPercent: maybe(), rodCutPercent: maybe(), displays: displays
        )
    }

    func testSanitizedSnapshotsAlwaysEncodeAndKeepEveryGoodValue() throws {
        var r = Rand(58)
        func kept(_ before: Double?, _ after: Double?, line: UInt = #line) { XCTAssertEqual(after, before.flatMap { $0.isFinite ? $0 : nil }, line: line) }
        for _ in 0 ..< 500 {
            let raw = snapshot(&r), clean = raw.sanitized
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clean))
            XCTAssertTrue(JSONSerialization.isValidJSONObject(object))
            XCTAssertEqual(clean.sanitized, clean)
            XCTAssertEqual(clean.kelvin, raw.kelvin.isFinite ? raw.kelvin : Schedule.dayKelvin)
            XCTAssertEqual(clean.dim, raw.dim.isFinite ? raw.dim : Schedule.dayDim)
            kept(raw.roomLux, clean.roomLux); kept(raw.roomCCT, clean.roomCCT); kept(raw.retinalMelanopicEDI, clean.retinalMelanopicEDI)
            kept(raw.estimatedDLMOHour, clean.estimatedDLMOHour); kept(raw.dawnBoostIntensity, clean.dawnBoostIntensity); kept(raw.sleepPressure, clean.sleepPressure)
            kept(raw.dlmoDriftMinutesPerDay, clean.dlmoDriftMinutesPerDay); kept(raw.melanopicCutPercent, clean.melanopicCutPercent); kept(raw.rodCutPercent, clean.rodCutPercent)
            XCTAssertEqual(clean.displays?.count, raw.displays?.count)
            for (a, b) in zip(raw.displays ?? [], clean.displays ?? []) { kept(a.kelvin, b.kelvin); kept(a.dim, b.dim); kept(a.screenMEDI, b.screenMEDI); XCTAssertEqual(a.name, b.name) }
        }
    }

    func testFuzzedStatusFilesReadBackAsTheSanitizedSnapshot() throws {
        var r = Rand(59)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ember-fuzz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("status.json")
        for _ in 0 ..< 20 {
            let raw = snapshot(&r)
            try CommandBridge.writeStatus(raw, to: url)
            XCTAssertEqual(try CommandBridge.readStatus(from: url), raw.sanitized)
        }
    }

    // MARK: - Screen sampling

    func testFuzzedFramesSummarizeInsideTheUnitRangeAndIgnoreRowPadding() {
        var r = Rand(60)
        for i in 0 ..< 150 {
            let width = r.int(1 ... 48), height = r.int(1 ... 32), stride = width * 4 + r.int(0 ... 16)
            var bytes = (0 ..< stride * height).map { _ in r.byte() }
            func summary() -> (sample: ScreenLuminanceSample, spatial: SpatialGlareTelemetry) {
                bytes.withUnsafeBufferPointer { ScreenPhotonSampler.summarizeBGRAWithSpatialGlare(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: stride) }
            }
            let got = summary()
            let s = got.sample
            assertUnit([s.meanLinearR, s.meanLinearG, s.meanLinearB, s.brightPixelFraction, s.glareScore, s.peakQuadrantGlare] + s.quadrantGlare, "case \(i) \(width)x\(height)")
            XCTAssertEqual(s.quadrantGlare.count, 4)
            XCTAssertEqual(s.peakQuadrantGlare, s.quadrantGlare.max())
            XCTAssertEqual(got.spatial.quadrantGlare, s.quadrantGlare)
            for row in 0 ..< height { for k in width * 4 ..< stride { bytes[row * stride + k] ^= 0xFF } }
            XCTAssertEqual(summary().sample, s, "padding was read")
        }
        let tiny = [UInt8](repeating: 255, count: 16)
        tiny.withUnsafeBufferPointer {
            XCTAssertEqual(ScreenPhotonSampler.summarizeBGRA(bytes: $0.baseAddress!, width: 0, height: 2, bytesPerRow: 8), .neutralDesktop)
            XCTAssertEqual(ScreenPhotonSampler.summarizeBGRA(bytes: $0.baseAddress!, width: 2, height: 2, bytesPerRow: 7), .neutralDesktop)
        }
    }
}

// MARK: - Regressions: backlight

/// Monitors that only exist here. Each has a UUID, a slot while it is plugged in, and a brightness. Time passes when a test says so.
private final class FakeDesk: BacklightControl, @unchecked Sendable {
    private struct Monitor {
        var slot: CGDirectDisplayID?
        var level: Double
    }

    private let lock = NSLock()
    private let gate = NSLock()
    private var monitors: [String: Monitor] = [:]
    private var seconds = 1000.0
    private var jobs: [(due: Double, run: () -> Void)] = []
    private var written: [(monitor: String, level: Double)] = []
    private var isAnswering = true
    private var toLose = 0
    private var isWriting = false
    private var asked = 0

    // What a test does

    func plug(_ monitor: String, into slot: CGDirectDisplayID, at level: Double? = nil) {
        lock.withLock { monitors[monitor] = Monitor(slot: slot, level: level ?? monitors[monitor]!.level) }
    }

    func unplug(_ monitor: String) { lock.withLock { monitors[monitor]!.slot = nil } }

    /// The user's hand on the slider.
    func turn(_ monitor: String, to level: Double) { lock.withLock { monitors[monitor]!.level = level } }

    func level(_ monitor: String) -> Double { lock.withLock { monitors[monitor]!.level } }
    func slot(_ monitor: String) -> CGDirectDisplayID? { lock.withLock { monitors[monitor]!.slot } }
    func writes(to monitor: String) -> [Double] { lock.withLock { written.filter { $0.monitor == monitor }.map(\.level) } }
    var questions: Int { lock.withLock { asked } }

    /// False as in the first moments after a wake.
    var answers: Bool {
        get { lock.withLock { isAnswering } }
        set { lock.withLock { isAnswering = newValue } }
    }

    /// So many of the next writes get nowhere, although the control is there.
    func loseWrites(_ count: Int) { lock.withLock { toLose = count } }

    /// The next write, and all that is asked for after it, waits until `body` is through.
    func holdingWrites(_ body: () -> Void) { gate.withLock(body) }

    /// Within `holdingWrites`: returns once the controller is in the middle of a write.
    func awaitWrite() {
        let deadline = Date().addingTimeInterval(5)
        while !lock.withLock({ isWriting }), Date() < deadline { Thread.sleep(forTimeInterval: 0.0002) }
    }

    var now: Double { lock.withLock { seconds } }
    func later(_ delay: Double, _ run: @escaping () -> Void) { lock.withLock { jobs.append((seconds + delay, run)) } }

    /// Everything that falls due within `duration` runs at its own time, and `settle` after each.
    func pass(_ duration: Double, settle: () -> Void) {
        settle()
        let end = now + duration
        while let job = nextJob(by: end) {
            job()
            settle()
        }
        lock.withLock { seconds = end }
    }

    private func nextJob(by end: Double) -> (() -> Void)? {
        lock.withLock {
            guard let index = jobs.indices.min(by: { jobs[$0].due < jobs[$1].due }), jobs[index].due <= end else { return nil }
            seconds = max(seconds, jobs[index].due)
            return jobs.remove(at: index).run
        }
    }

    // What Ember does

    func monitor(on displayID: CGDirectDisplayID) -> String? { lock.withLock { monitors.first { $0.value.slot == displayID }?.key } }
    func displayID(of monitor: String) -> CGDirectDisplayID? { lock.withLock { monitors[monitor]?.slot } }

    func isAvailable(on displayID: CGDirectDisplayID) -> Bool {
        lock.withLock {
            asked += 1
            return isAnswering && monitors.values.contains { $0.slot == displayID }
        }
    }

    func brightness(of displayID: CGDirectDisplayID) -> Double? {
        lock.withLock { isAnswering ? monitors.values.first { $0.slot == displayID }?.level : nil }
    }

    func setBrightness(_ level: Double, of displayID: CGDirectDisplayID) -> Bool {
        lock.withLock { isWriting = true }
        gate.withLock {}
        return lock.withLock {
            isWriting = false
            guard toLose == 0 else {
                toLose -= 1
                return false
            }
            guard isAnswering, let monitor = monitors.first(where: { $0.value.slot == displayID })?.key else { return false }
            monitors[monitor]!.level = level
            written.append((monitor, level))
            return true
        }
    }

    func luminance(of _: CGDirectDisplayID) -> Double? { nil }
}

/// What `DisplayEngine` does: it keeps the last frame, and writes it once more when it is asked to.
private final class FakeEngine: @unchecked Sendable {
    private(set) var controller: HardwareBrightnessController!
    /// One frame at a time, whoever asks for it.
    private let lock = NSLock()
    /// The dims of the last frame, and what they left for the gamma table. A slot in true color has no dim.
    private(set) var dims: [CGDirectDisplayID: Double] = [:]
    private(set) var gamma: [CGDirectDisplayID: Double] = [:]
    private(set) var repeats = 0

    init(_ desk: FakeDesk) {
        controller = HardwareBrightnessController(control: desk, now: { desk.now }, later: { desk.later($0, $1) }, dimAgain: { [unowned self] in
            repeats += 1
            write()
        })
    }

    func show(_ dim: Double?, on slot: CGDirectDisplayID) {
        lock.withLock {
            dims[slot] = dim
            if dim == nil {
                gamma[slot] = 1
                controller.restore(displayID: slot)
            }
        }
        write()
    }

    func write() {
        lock.withLock {
            for slot in dims.keys.sorted() { gamma[slot] = controller.applyDim(dims[slot]!, for: slot) }
        }
    }

    /// True color everywhere.
    func release() {
        lock.withLock { dims = [:]; gamma = [:] }
        controller.restoreAll()
    }

    /// The controller asks for a frame in the middle of its work, and what that frame sets off comes after it.
    func settle() { controller.flush(); controller.flush() }
}

final class BacklightRestoreTests: XCTestCase {
    private let desk = FakeDesk()
    private lazy var engine = FakeEngine(desk)
    private var controller: HardwareBrightnessController { engine.controller }

    private func pass(_ seconds: Double) { desk.pass(seconds) { engine.settle() } }

    /// Shows a frame and returns what its gamma table has to do.
    @discardableResult
    private func dim(_ slot: CGDirectDisplayID, to dim: Double?) -> Double {
        engine.show(dim, on: slot)
        engine.settle()
        return engine.gamma[slot]!
    }

    private func assertLevel(_ monitor: String, _ want: Double, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(desk.level(monitor), want, accuracy: 1e-9, note, line: line)
    }

    /// An 80% monitor that was dimmed for the night. It is morning, and the displays have just woken without its control.
    private func wakeInTheMorning() {
        desk.plug("A", into: 1, at: 0.8)
        XCTAssertEqual(dim(1, to: 0.5), 1, "the backlight takes all of it")
        assertLevel("A", 0.4)
        pass(8 * 3600)
        desk.answers = false
        XCTAssertFalse(controller.restoreAllAndWait(timeout: 5))
        XCTAssertEqual(controller.unrestored, ["A": 0.8], "nothing is forgotten before the monitor has it back")
    }

    // P0-1

    func testAMonitorThatAnswersTwoSecondsAfterAWakeEndsAtItsOwnBrightness() {
        wakeInTheMorning()
        pass(1)
        assertLevel("A", 0.4)
        desk.answers = true
        pass(1)
        assertLevel("A", 0.8)
        XCTAssertEqual(controller.unrestored, [:])

        // From here on it is the user's alone.
        desk.turn("A", to: 0.3)
        pass(60)
        controller.retryRestores()
        pass(60)
        assertLevel("A", 0.3)
    }

    func testARestoreIsTriedOncePerSecondForTenSecondsAndAgainWithTheNextWake() {
        wakeInTheMorning()
        let before = desk.questions
        pass(60)
        XCTAssertEqual(desk.questions - before, 10)
        desk.answers = true
        pass(60)
        assertLevel("A", 0.4, "nobody asks anymore")
        // What a wake and a reconfiguration call.
        controller.retryRestores()
        controller.flush()
        assertLevel("A", 0.8)
    }

    func testDimmingThatStartsBeforeTheRestoreIsThroughCountsFromTheUsersOwnBrightness() {
        wakeInTheMorning()
        desk.answers = true
        XCTAssertEqual(dim(1, to: 0.75), 1)
        assertLevel("A", 0.6, "75% of 80%, and not of the 40% it was left at")
        XCTAssertEqual(controller.unrestored, [:])
        pass(20)
        assertLevel("A", 0.6, "the restore is off")
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.8)
    }

    func testABrightnessTheUserPicksBeforeTheRestoreStays() {
        wakeInTheMorning()
        desk.turn("A", to: 0.6)
        desk.answers = true
        let writes = desk.writes(to: "A").count
        pass(20)
        assertLevel("A", 0.6)
        XCTAssertEqual(desk.writes(to: "A").count, writes, "not touched once")
        XCTAssertEqual(controller.unrestored, [:])
        dim(1, to: 0.5)
        assertLevel("A", 0.3, "the next evening counts from there")
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.6)
    }

    /// A monitor that comes up through other levels until it is where it was. Taken for the user, one of them would leave it dim for
    /// good.
    func testOddReadingsRightAfterAWakeAreNotTheUser() {
        wakeInTheMorning()
        desk.answers = true
        for level in [1, 0.1, 0.25] {
            desk.turn("A", to: level)
            pass(1)
            assertLevel("A", level, "left alone, and not given up on")
            XCTAssertEqual(controller.unrestored, ["A": 0.8])
        }
        desk.turn("A", to: 0.4)
        pass(1)
        assertLevel("A", 0.8)
    }

    /// The same at night, when every frame would like to go on dimming.
    func testAFrameRightAfterAWakeDoesNotTakeAnOddReadingForTheUserEither() {
        desk.plug("A", into: 1, at: 0.8)
        dim(1, to: 0.5)
        pass(3600)
        desk.answers = false
        dim(1, to: 0.5)
        desk.answers = true
        for level in [1, 0.1, 0.25] {
            desk.turn("A", to: level)
            XCTAssertEqual(dim(1, to: 0.5), 0.5, "the gamma table does it all for now")
            pass(1)
            assertLevel("A", level)
        }
        desk.turn("A", to: 0.4)
        XCTAssertEqual(dim(1, to: 0.5), 1)
        pass(3600)
        dim(1, to: 0.25)
        assertLevel("A", 0.2, "a quarter of 80%")
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.8)
    }

    /// A wake at night. The gamma table dims on its own until the control is back, and on a backlight at half that makes a quarter. With
    /// steady light the next frame comes in the morning, and until then the backlight used to stay out of it.
    func testAtNightTheBacklightIsBackInTheDimAMomentAfterAWake() {
        for (monitor, slot, isDimmed) in [("A", CGDirectDisplayID(1), true), ("B", 2, false)] { // asleep since tonight, or since the day
            desk.answers = true
            desk.plug(monitor, into: slot, at: 0.8)
            dim(slot, to: isDimmed ? 0.5 : nil)
            pass(3600)
            desk.answers = false
            controller.retryRestores()
            XCTAssertEqual(dim(slot, to: 0.5), 0.5, "the gamma table does it all")
            pass(3)
            XCTAssertEqual(engine.gamma[slot], 0.5)
            let writes = desk.writes(to: monitor).count, repeats = engine.repeats
            desk.answers = true
            pass(1)
            XCTAssertEqual(engine.gamma[slot], 1)
            assertLevel(monitor, 0.4)
            XCTAssertEqual(desk.writes(to: monitor).count - writes, isDimmed ? 0 : 1, "and it didn't go up in between")
            pass(60)
            XCTAssertEqual(engine.repeats - repeats, 1, "one frame, and then it rests")
        }
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.8); assertLevel("B", 0.8)
    }

    /// The slider was moved while the control was away. It takes a second to tell that from a monitor that is coming up.
    func testABrightnessTheUserPicksAtNightCountsFromThenOn() {
        desk.plug("A", into: 1, at: 0.8)
        dim(1, to: 0.5)
        pass(3600)
        desk.answers = false
        dim(1, to: 0.5)
        desk.turn("A", to: 0.6)
        desk.answers = true
        pass(5)
        XCTAssertEqual(engine.gamma[1], 1)
        assertLevel("A", 0.3, "half of 60%")
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.6)
    }

    /// Ember quits or a color app comes up before the retries have got to a monitor that answers again, or after they have given up.
    func testLettingGoAfterAWakeGivesTheBrightnessBackAtOnce() {
        for seconds in [0.0, 60] {
            for isEverybody in [true, false] {
                desk.plug("A", into: 1, at: 0.8)
                dim(1, to: 0.5)
                desk.answers = false
                dim(1, to: 0.5)
                pass(seconds)
                desk.answers = true
                if isEverybody { engine.release() } else { engine.show(nil, on: 1) }
                engine.settle()
                assertLevel("A", 0.8, "after \(seconds) s")
                XCTAssertEqual(controller.unrestored, [:])
            }
        }
    }

    /// A fade sends 60 frames a second, and many external monitors have no slider.
    func testAMonitorWithoutASliderIsOnlyLookedOutForTenTimes() {
        desk.plug("A", into: 1, at: 0.8)
        desk.answers = false
        for _ in 0 ..< 60 { XCTAssertEqual(dim(1, to: 0.5), 0.5) }
        var before = desk.questions
        pass(3600)
        XCTAssertEqual(desk.questions - before, 10)
        controller.retryRestores()
        pass(3600)
        XCTAssertEqual(desk.questions - before, 21, "and after the next wake once more")
        XCTAssertEqual(engine.repeats, 0)
        // In true color there is nothing to look out for.
        dim(1, to: nil)
        before = desk.questions
        controller.retryRestores()
        pass(3600)
        XCTAssertEqual(desk.questions, before)
    }

    func testAWriteThatGetsLostIsSentAgainWithTheNextFrame() {
        desk.plug("A", into: 1, at: 0.8)
        dim(1, to: 0.5)
        desk.loseWrites(1)
        dim(1, to: 0.4)
        assertLevel("A", 0.4)
        pass(1)
        dim(1, to: 0.4)
        assertLevel("A", 0.32, "the same dim as before, but it never got there")
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.8)
    }

    /// A color app comes and goes while the first of two equal dims is still on its way. That one gets lost and the other doesn't. The
    /// monitor's level used to pass for the user's from then on.
    func testAWriteThatGetsLostSaysNothingAboutTheOneAfterIt() {
        desk.plug("A", into: 1, at: 0.8)
        desk.holdingWrites {
            _ = controller.applyDim(0.5, for: 1)
            controller.restore(displayID: 1)
            _ = controller.applyDim(0.5, for: 1)
            desk.loseWrites(1)
        }
        controller.flush()
        XCTAssertEqual(desk.writes(to: "A"), [0.4])
        pass(8 * 3600)
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.8)
    }

    /// The restore of one monitor is still waiting when another one is dimmed and let go of again. It used to take that one along,
    /// ahead of its dim, which then stayed.
    func testARestoreNeverOvertakesADimThatIsStillOnItsWay() {
        desk.plug("A", into: 1, at: 0.8)
        desk.plug("B", into: 2, at: 0.6)
        desk.holdingWrites {
            _ = controller.applyDim(0.5, for: 1)
            controller.restore(displayID: 1)
            _ = controller.applyDim(0.5, for: 2)
            controller.restore(displayID: 2)
        }
        controller.flush()
        XCTAssertEqual(desk.writes(to: "B"), [0.3, 0.6])
        assertLevel("A", 0.8); assertLevel("B", 0.6)
        XCTAssertEqual(controller.unrestored, [:])
    }

    /// And the other way round: the next dim comes while the monitor is being given back.
    func testAMonitorThatIsDimmedInTheMiddleOfItsRestoreIsNotForgotten() {
        for isLetGoAgain in [false, true] {
            desk.plug("A", into: 1, at: 0.8)
            dim(1, to: 0.5)
            desk.holdingWrites {
                controller.restore(displayID: 1)
                desk.awaitWrite()
                XCTAssertEqual(controller.applyDim(0.25, for: 1), 1)
                if isLetGoAgain { controller.restore(displayID: 1) }
            }
            controller.flush()
            assertLevel("A", isLetGoAgain ? 0.8 : 0.2)
            XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
            assertLevel("A", 0.8)
        }
    }

    // P0-2

    func testAnUnpluggedMonitorNeverLeavesItsBrightnessToTheOther() {
        desk.plug("A", into: 1, at: 0.8)
        desk.plug("B", into: 2, at: 0.5)
        dim(1, to: 0.5); dim(2, to: 0.5)
        assertLevel("A", 0.4); assertLevel("B", 0.25)
        pass(3600)

        // A goes, and macOS hands its number to B.
        desk.unplug("A")
        desk.plug("B", into: 1)
        XCTAssertFalse(controller.restoreAllAndWait(timeout: 5))
        assertLevel("B", 0.5, "its own")
        assertLevel("A", 0.4, "out of reach")
        XCTAssertEqual(controller.unrestored, ["A": 0.8])
        pass(3600)
        XCTAssertEqual(desk.writes(to: "B"), [0.25, 0.5]); XCTAssertEqual(desk.writes(to: "A"), [0.4])

        desk.plug("A", into: 2)
        controller.retryRestores()
        controller.flush()
        assertLevel("A", 0.8); assertLevel("B", 0.5)
        XCTAssertEqual(controller.unrestored, [:])
    }

    /// Both stay plugged in, and only the numbers change places.
    func testTwoMonitorsThatSwapTheirSlotsKeepTheirOwnBrightness() {
        desk.plug("A", into: 1, at: 0.9)
        desk.plug("B", into: 2, at: 0.3)
        dim(1, to: 0.5); dim(2, to: 0.5)
        pass(3600)
        desk.unplug("A"); desk.plug("B", into: 1); desk.plug("A", into: 2)
        dim(1, to: 0.4); dim(2, to: 0.4)
        assertLevel("A", 0.36); assertLevel("B", 0.12)
        controller.restore(displayID: 1)
        controller.flush()
        assertLevel("B", 0.3); assertLevel("A", 0.36, "only the one on that slot")
        controller.restoreAll()
        controller.flush()
        assertLevel("A", 0.9)
    }

    func testThisMacsOwnMonitorsAreFoundByTheirUUIDAndOthersNotAtAll() {
        // Only reads.
        let system = SystemBacklight()
        XCTAssertNil(system.displayID(of: UUID().uuidString), "no match is no monitor, and not the first one in the list")
        var count: UInt32 = 0
        var online = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &online, &count)
        for id in online.prefix(Int(count)) {
            if let monitor = system.monitor(on: id) { XCTAssertEqual(system.displayID(of: monitor), id) }
        }
    }

    // P1-3

    /// This used to be true on any Mac with an external monitor: the first I2C channel in the list stood in for a match.
    func testADisplayWithoutABrightnessSliderIsNeverControlledOverDDC() {
        let nobody: CGDirectDisplayID = 9999
        XCTAssertFalse(SystemBacklight().isAvailable(on: nobody))
        XCTAssertFalse(HardwareBrightnessController.shared.supportsHardwareControl(for: nobody))
    }

    // P1-4

    func testABacklightBelowFivePercentIsLeftThere() {
        XCTAssertEqual(UserBrightnessRebase.baselineRange, 0 ... 1)
        XCTAssertEqual(UserBrightnessRebase(baseline: 0.04).baseline, 0.04)
        for (slot, level) in [0, 0.01, 0.02, 0.04].enumerated() {
            let slot = CGDirectDisplayID(slot + 1), monitor = "\(level)"
            desk.plug(monitor, into: slot, at: level)
            XCTAssertEqual(dim(slot, to: 0.5), 0.5, "there is nothing to take off the backlight")
            assertLevel(monitor, level)
        }
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        for level in [0, 0.01, 0.02, 0.04] { assertLevel("\(level)", level) }

        // Turned down to 1% by hand while Ember dims to half: the user's own is 2% now.
        var state = UserBrightnessRebase(baseline: 0.5, lastWrittenHardware: 0.25)
        XCTAssertTrue(state.observe(hardwareBrightness: 0.01, currentDim: 0.5))
        XCTAssertEqual(state.baseline, 0.02, accuracy: 1e-12)
    }

    /// Any order of dims, restores, wakes, lost writes and monitors that come, go and swap slots: nobody ever gets brighter than their
    /// own brightness. A few seconds after the next wake the backlights do their share of every dim again, and in the end everybody has
    /// their own brightness back.
    func testEveryMonitorGetsItsOwnBrightnessBackWhateverHappensInBetween() throws {
        var r = Rand(61)
        for run in 0 ..< 400 {
            let desk = FakeDesk(), engine = FakeEngine(desk), controller = try XCTUnwrap(engine.controller)
            let names = ["A", "B", "C"], own = names.map { _ in r.chance(0.2) ? r.number(0 ... 0.05) : r.number(0 ... 1) }
            for (i, name) in names.enumerated() { desk.plug(name, into: CGDirectDisplayID(i + 1), at: own[i]) }
            for step in 0 ..< 60 {
                let slot = CGDirectDisplayID(r.int(1 ... 3))
                switch r.int(0 ... 10) {
                case 0 ... 3: engine.show(r.chance(0.3) ? 0.5 : r.number(0.05 ... 1), on: slot)
                case 4: engine.show(nil, on: slot)
                case 5: engine.release()
                case 6: desk.answers.toggle()
                case 7: desk.loseWrites(r.int(0 ... 2))
                case 8:
                    engine.settle() // no Mac hands a slot on between looking it up and using it
                    let name = r.pick(names)
                    if desk.slot(name) != nil {
                        desk.unplug(name)
                    } else if let free = (1 ... 3).first(where: { slot in !names.contains { desk.slot($0) == CGDirectDisplayID(slot) } }) {
                        desk.plug(name, into: CGDirectDisplayID(free))
                        controller.retryRestores()
                    }
                default: desk.pass(r.number(0 ... 4)) { engine.settle() }
                }
                if r.chance(0.7) { engine.settle() }
                for (i, name) in names.enumerated() { XCTAssertLessThanOrEqual(desk.level(name), own[i] + 1e-9, "run \(run) step \(step): \(name)") }
            }

            // The displays wake, and this time every monitor answers.
            engine.settle()
            desk.answers = true; desk.loseWrites(0)
            controller.retryRestores()
            engine.write()
            desk.pass(5) { engine.settle() }
            for (i, name) in names.enumerated() {
                guard let slot = desk.slot(name), let dim = engine.dims[slot] else { continue }
                let want = HardwareDimSplit.split(requestedDim: dim, baselineBrightness: own[i])
                XCTAssertEqual(desk.level(name), want.hardwareBrightness, accuracy: 0.0021, "run \(run): \(name) at \(dim) of \(own[i])")
                XCTAssertEqual(try XCTUnwrap(engine.gamma[slot]), want.softwareDim, accuracy: 1e-9, "run \(run): \(name)")
            }

            for (i, name) in names.enumerated() { desk.unplug(name); desk.plug(name, into: CGDirectDisplayID(i + 4)) }
            engine.release()
            desk.pass(5) { engine.settle() }
            XCTAssertEqual(controller.unrestored, [:], "run \(run)")
            for (i, name) in names.enumerated() { XCTAssertEqual(desk.level(name), own[i], accuracy: 1e-9, "run \(run): \(name)") }
        }
    }

    func testNightBrightnessKeyBeforeSleepRestoresToRebasedDayBrightness() {
        // Case A: night brightness key lowers from 44% (80% * 0.55) to 31.5%, sleeps, wakes by day -> restores ~57.3%.
        desk.plug("A", into: 1, at: 0.8)
        XCTAssertEqual(dim(1, to: 0.55), 1.0, accuracy: 1e-9)
        assertLevel("A", 0.44)
        pass(5)
        desk.turn("A", to: 0.315)
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        assertLevel("A", 0.315 / 0.55)

        // Case B: night brightness key lowers to 31.5%, sleep hooks `noteUserChanges()`, wakes same night with late control -> stays 31.5%, not 17.3%.
        desk.turn("A", to: 0.8)
        XCTAssertEqual(dim(1, to: 0.55), 1.0, accuracy: 1e-9)
        assertLevel("A", 0.44)
        pass(5)
        desk.turn("A", to: 0.315)
        controller.noteUserChanges()
        desk.answers = false
        XCTAssertEqual(dim(1, to: 0.55), 0.55, accuracy: 1e-9)
        pass(1)
        desk.answers = true
        controller.retryRestores()
        pass(2)
        assertLevel("A", 0.315)

        // Case C: single-display restore (e.g. color app in front) after night key press restores ~57.3% too.
        // Case B leaves the monitor dimmed. Give it back first, or the next slider move counts as the user's own.
        XCTAssertTrue(controller.restoreAllAndWait(timeout: 5))
        desk.turn("A", to: 0.8)
        XCTAssertEqual(dim(1, to: 0.55), 1.0, accuracy: 1e-9)
        assertLevel("A", 0.44)
        pass(5)
        desk.turn("A", to: 0.315)
        _ = dim(1, to: nil)
        pass(2)
        assertLevel("A", 0.315 / 0.55)
    }
}

// MARK: - Regressions: light

final class LightRegressionTests: XCTestCase {
    private let utc = calendar("UTC")

    private func evaluate(hour: Int, minute: Int = 0, _ edit: (inout PhotonKernelInputs) -> Void = { _ in }) -> PhotonPlan {
        let now = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: hour, minute: minute))!
        var input = PhotonKernelInputs(
            now: now, calendar: utc, enabled: true, isPaused: false, peekingTrueColor: false, darkroomEnabled: false, bradfordEnabled: true,
            hardwareDimmingEnabled: true, thermostatEnabled: false, ambientFusionEnabled: true, dawnBoostEnabled: true, perDisplayBypassEnabled: true,
            colorAppActive: false, colorBypassDisplayID: nil, wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil,
            strength: .standard, nightNowActive: false, contextOverride: .none, manualKelvinOffset: 0, manualDimOffset: 0, roomSample: nil,
            twin: .entrained(at: now, calendar: utc), edrHeadroom: 2.5,
            displays: [PhotonDisplayInput(id: 1, primaries: .displayP3, override: DisplayProfileOverride(), estimatedMaxNits: 400, screenSample: nil)]
        )
        edit(&input)
        return PhotonKernel.evaluate(input)
    }

    // P1-5

    /// The body clock's advance zone opens at 6:00 for somebody who gets up at 7:00. The halo used to come on with it, in the dark.
    func testTheDawnHaloWaitsForTheWakeTime() {
        for (hour, minute, phase, isLit) in [(6, 0, Phase.night, false), (6, 30, .night, false), (6, 59, .night, false), (7, 0, .morning, true), (7, 20, .morning, true), (8, 30, .day, true), (11, 0, .day, true), (12, 0, .day, false), (21, 0, .evening, false)] {
            let plan = evaluate(hour: hour, minute: minute), note = "\(hour):\(minute)"
            XCTAssertEqual(plan.lightState.phase, phase, note)
            XCTAssertEqual(plan.dawnBoostIntensity > 0, isLit, note)
        }
        let atHalfPastSix = CircadianTwinState.entrained(at: utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 6, minute: 30))!, calendar: utc)
        XCTAssertEqual(atHalfPastSix.prcZone, .phaseAdvance, "or this tests nothing")
        func boost(_ phase: Phase) -> Double {
            CircadianTwin.morningDawnBoostIntensity(twin: atHalfPastSix, phase: phase, roomMEDI: 0, edrHeadroom: 2.5, enabled: true)
        }
        XCTAssertEqual([boost(.night), boost(.evening)], [0, 0]); XCTAssertGreaterThan(boost(.morning), 0.5); XCTAssertGreaterThan(boost(.day), 0.5)
    }

    // P1-10

    func testDarkroomLeavesTheLampsWhiteByDay() {
        func lamps(_ hour: Int, _ edit: @escaping (inout PhotonKernelInputs) -> Void = { _ in }) -> RoomLightCommand {
            evaluate(hour: hour, minute: 30) { $0.darkroomEnabled = true; edit(&$0) }.roomCommand
        }
        let day = evaluate(hour: 12) { $0.darkroomEnabled = true }
        XCTAssertFalse(day.roomCommand.darkroom)
        XCTAssertEqual(day.roomCommand, RoomLightCommand(kelvin: 6500, dim: 1, phase: .day, darkroom: false))
        XCTAssertTrue(lamps(21).darkroom); XCTAssertTrue(lamps(23).darkroom); XCTAssertTrue(lamps(3).darkroom)
        XCTAssertTrue(lamps(13) { $0.manualKelvinOffset = -400 }.darkroom, "a tint of the user's own is one to turn red")
        XCTAssertTrue(lamps(13) { $0.nightNowActive = true }.darkroom)
        XCTAssertFalse(lamps(23) { $0.darkroomEnabled = false }.darkroom)
    }

    // P2

    func testNudgesLeaveATrueColorAppAlone() {
        func app(_ look: OpticalAppProfile.Look) -> ContextOverride { .app(OpticalAppProfile(bundleID: "x", appName: "X", look: look)) }
        for (kelvin, dim) in [(-400.0, 0.0), (400, 0), (0, -0.2), (-1200, -0.35)] {
            for look in [OpticalAppProfile.Look.preset(.trueColor), .custom(kelvin: 6500, dim: 1)] {
                let plan = evaluate(hour: 22, minute: 30) { $0.contextOverride = app(look); $0.manualKelvinOffset = kelvin; $0.manualDimOffset = dim }
                XCTAssertEqual(plan.baseTarget, .neutral); XCTAssertEqual(plan.displayPlans[1]?.target, .neutral)
                XCTAssertLessThan(plan.roomCommand.kelvin, 2500, "the lamps aren't in the app")
            }
            let reading = evaluate(hour: 22, minute: 30) { $0.contextOverride = app(.preset(.reading)); $0.manualKelvinOffset = kelvin; $0.manualDimOffset = dim }
            XCTAssertNotEqual(reading.baseTarget, OpticalAppProfile.Preset.reading.target, "every other profile still takes them")
        }
    }

    /// NaN goes through `min` and `max`, and the gains made from it were all 0.
    func testAColorTemperatureThatIsNoNumberIsDaylightAndNotABlackScreen() {
        let white = RGBGains(r: 1, g: 1, b: 1)
        for kelvin in [Double.nan, .signalingNaN, .infinity, -.infinity] {
            for p in [DisplayPrimaries.displayP3, .sRGB] {
                XCTAssertEqual(ColorScience.bradfordGains(kelvin: kelvin, primaries: p), white)
                for bradford in [true, false] {
                    XCTAssertEqual(ColorScience.lutGains(kelvin: kelvin, dim: 1, darkroom: false, primaries: p, useBradford: bradford), white)
                    XCTAssertEqual(ColorScience.lightGains(kelvin: kelvin, dim: 1, darkroom: false, primaries: p, useBradford: bradford), LightGains(r: 1, g: 1, b: 1))
                }
            }
            let got = ColorScience.planckianChromaticity(kelvin: kelvin), want = ColorScience.planckianChromaticity(kelvin: 6500)
            XCTAssertEqual(got.x, want.x); XCTAssertEqual(got.y, want.y)
            XCTAssertTrue(DisplayEngine.isNeutral(DisplayEngine.Target(kelvin: kelvin, dim: 1)))
        }
    }

    func testASummaryForAnImpossibleDateIsTheLastOneThereWas() {
        let habit = LightHabit(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), calendar: calendar("America/New_York"))
        let now = epoch.addingTimeInterval(13 * 3600), ledger = CircadianLedger.seeded(at: now, habit: habit)
        for trip in [nil, TravelShiftPlan(destinationName: "x", offsetHours: 6, startDate: now.addingTimeInterval(-86400))] {
            let last = ledger.summary(at: now, habit: habit, travel: trip)
            for seconds in [Double.nan, .infinity, -.infinity, 1e300, -1e300, .greatestFiniteMagnitude] {
                XCTAssertEqual(ledger.summary(at: Date(timeIntervalSinceReferenceDate: seconds), habit: habit, travel: trip), last, "\(seconds)")
            }
        }
    }
}

// MARK: - Regressions: time zones

@MainActor
final class TimeZoneRegressionTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "EmberTimeZones.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    private func zone(_ id: String) -> TimeZone { TimeZone(identifier: id)! }
    private let january = epoch.addingTimeInterval(14 * 86400), july = epoch.addingTimeInterval(195 * 86400)

    // P1-9

    /// Never calls back. The real one does a moment after it gets its delegate, and the service looks at the time zone then too.
    private final class LocationManager: CLLocationManager {
        private let status: CLAuthorizationStatus
        init(_ status: CLAuthorizationStatus = .denied) { self.status = status }
        override var authorizationStatus: CLAuthorizationStatus { status }
        override var delegate: CLLocationManagerDelegate? { get { nil } set {} }
        override func requestLocation() {}
        override func stopUpdatingLocation() {}
    }

    /// Brunswick, GA used to stand in for everywhere: in London the sun rose after noon.
    func testWithoutALocationTheSunFollowsTheMacsTimeZone() throws {
        for (id, meridian) in [("Europe/London", 0.0), ("Asia/Tokyo", 135), ("America/Los_Angeles", -120)] {
            let service = LocationService(defaults: makeDefaults(), manager: LocationManager(), timeZone: { self.zone(id) })
            XCTAssertEqual(service.access, .denied)
            XCTAssertEqual(service.longitude, meridian, accuracy: 1e-9, id)
            let cal = calendar(id)
            for (month, sunrise, sunset) in [(6, 4.5 ... 6.5, 18.5 ... 20.5), (12, 6.5 ... 7.5, 16.5 ... 17.5)] {
                let noon = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: month, day: 21, hour: 12)))
                XCTAssertEqual(LocationService.meridian(of: zone(id), at: noon), meridian, "\(id): the sun doesn't keep daylight saving time")
                let sun = try XCTUnwrap(Solar.events(on: noon, latitude: service.latitude, longitude: service.longitude, timeZone: zone(id)))
                XCTAssertTrue(sunrise.contains(Schedule.minutes(in: sun.sunrise, calendar: cal) / 60), "\(id) month \(month): up at \(sun.sunrise)")
                XCTAssertTrue(sunset.contains(Schedule.minutes(in: sun.sunset, calendar: cal) / 60), "\(id) month \(month): down at \(sun.sunset)")
            }
        }
    }

    func testTheMeridianMovesWithTheTimeZoneUnlessThereIsAFix() async throws {
        var current = zone("Europe/London")
        let off = LocationService(defaults: makeDefaults(), manager: LocationManager(), timeZone: { current })
        let saved = makeDefaults()
        saved.set(40.0, forKey: "locationLatitude"); saved.set(-70.0, forKey: "locationLongitude")
        let located = LocationService(defaults: saved, manager: LocationManager(.authorizedAlways), timeZone: { current })
        current = zone("Asia/Tokyo")
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertEqual(off.longitude, 0)
        for _ in 0 ..< 100 where off.longitude != 135 { await Task.yield() }
        XCTAssertEqual(off.longitude, 135)
        XCTAssertEqual(located.longitude, -70)
    }

    // P2

    /// Home was remembered as the offset of the day it was saved, so from March on every trip from New York was an hour off.
    func testATripIsMeasuredFromWhatTheClockAtHomeSaysNow() {
        let rhythm = CircadianRhythm(defaults: makeDefaults())
        func jump(_ id: String, _ now: Date) -> Double? { rhythm.checkTimezoneJump(current: zone(id), now: now); return rhythm.detectedTimezoneJumpHours }
        XCTAssertNil(jump("America/New_York", january))
        XCTAssertNil(jump("America/New_York", july), "the clocks going forward is no trip")
        XCTAssertNil(jump("America/Chicago", july))
        XCTAssertEqual(jump("America/Denver", july), -2); XCTAssertEqual(jump("Europe/London", july), 5); XCTAssertEqual(jump("Asia/Tokyo", january), -10)
        XCTAssertNil(jump("America/New_York", january))
    }

    func testAnOffsetSavedByAnOlderEmberTurnsIntoTheHomeZone() {
        let defaults = makeDefaults()
        defaults.set(-5 * 3600, forKey: "ember.rhythm.homeTimezoneOffsetSeconds")
        let rhythm = CircadianRhythm(defaults: defaults)
        rhythm.checkTimezoneJump(current: zone("America/New_York"), now: july)
        XCTAssertNil(rhythm.detectedTimezoneJumpHours)
        rhythm.checkTimezoneJump(current: zone("America/Denver"), now: july)
        XCTAssertEqual(rhythm.detectedTimezoneJumpHours, -2)

        // Updated on the road: the offer comes first, and the hotel isn't home.
        let travelling = makeDefaults()
        travelling.set(-5 * 3600, forKey: "ember.rhythm.homeTimezoneOffsetSeconds")
        let abroad = CircadianRhythm(defaults: travelling)
        abroad.checkTimezoneJump(current: zone("Asia/Tokyo"), now: january)
        XCTAssertEqual(abroad.detectedTimezoneJumpHours, -10)
        abroad.checkTimezoneJump(current: zone("Asia/Tokyo"), now: january)
        XCTAssertEqual(abroad.detectedTimezoneJumpHours, -10)
    }

    func testADismissedOfferStaysAwayAndThePlanGoesOn() {
        let defaults = makeDefaults(), rhythm = CircadianRhythm(defaults: defaults)
        rhythm.checkTimezoneJump(current: zone("America/New_York"), now: january)
        rhythm.travelPlan = TravelShiftPlan(destinationName: "Lisbon", offsetHours: 5, startDate: january)
        rhythm.checkTimezoneJump(current: zone("Asia/Tokyo"), now: january)
        XCTAssertEqual(rhythm.detectedTimezoneJumpHours, -10)
        rhythm.dismissTravelOffer()
        XCTAssertNil(rhythm.detectedTimezoneJumpHours)
        for rhythm in [rhythm, CircadianRhythm(defaults: defaults)] {
            rhythm.checkTimezoneJump(current: zone("Asia/Tokyo"), now: january)
            XCTAssertNil(rhythm.detectedTimezoneJumpHours, "not with the next check, and not after a restart")
            XCTAssertEqual(rhythm.travelPlan?.destinationName, "Lisbon")
        }
    }
}

// MARK: - Regressions: lamps

/// The network between Ember and the lamps. Time only passes while Ember waits.
@MainActor
private final class FakeNetwork {
    static let strip = "192.168.1.51", desk = "192.168.1.52"

    /// Requests that fail from here on, before the rest get through.
    var failures = 0
    /// Lamps without power.
    var dead: Set<String> = []
    /// What the others answer.
    var status = 200
    /// Requests that get no answer for now, by number.
    var held: Set<Int> = []
    /// Whether the wait for another try ends at once, or only when somebody calls it off.
    var isPatient = false
    private(set) var brightness: [Int] = []
    private(set) var hosts: [String] = []
    /// The waits for another try. What keeps a lamp from getting too much at once is shorter.
    private(set) var waits: [TimeInterval] = []
    private(set) var cancelled = 0
    private(set) var times: [TimeInterval] = []
    private var time: TimeInterval = 1000

    func requests(to host: String) -> Int { hosts.filter { $0 == host }.count }

    func makeSync(_ defaults: UserDefaults) -> RoomLightSync {
        let sync = RoomLightSync(defaults: defaults, transport: { try await self.send($0) }, wait: { try await self.wait($0) }, now: { self.time })
        sync.enabled = true
        sync.addEndpoint(RoomLightEndpoint(name: "Strip", kind: .wled, host: Self.strip))
        return sync
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let host = request.url?.host ?? ""
        brightness.append(body?["bri"] as? Int ?? -1)
        hosts.append(host)
        times.append(time)
        let number = hosts.count
        while held.contains(number) { await Task.yield() }
        if failures > 0 || dead.contains(host) {
            failures = max(0, failures - 1)
            throw URLError(.cannotConnectToHost)
        }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func wait(_ seconds: TimeInterval) async throws {
        time += seconds
        guard seconds > RoomLightSync.hueSendInterval else { return }
        waits.append(seconds)
        guard isPatient else { return }
        do { try await Task.sleep(for: .seconds(3600)) } catch {
            cancelled += 1
            throw error
        }
    }
}

@MainActor
final class LampRetryTests: XCTestCase {
    private func makeSync(_ network: FakeNetwork) -> RoomLightSync {
        let suite = "EmberLampRetry.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return network.makeSync(UserDefaults(suiteName: suite)!)
    }

    private func command(_ dim: Double) -> RoomLightCommand { RoomLightCommand(kelvin: 2200, dim: dim, phase: .night, darkroom: false) }

    /// Gives everything on the main actor its turn until `isDone`, and a while longer, so what shouldn't happen gets its chance.
    private func settle(until isDone: () -> Bool = { true }, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !isDone(), Date() < deadline { await Task.yield() }
        XCTAssertTrue(isDone(), line: line)
        for _ in 0 ..< 200 { await Task.yield() }
    }

    func testACommandThatDoesNotGetThroughIsSentAgain() async throws {
        let network = FakeNetwork(), sync = makeSync(network)
        network.failures = 1
        sync.sync(command(0.5))
        await settle { network.brightness.count == 2 }
        XCTAssertEqual(network.brightness, [127, 127], "the same command, twice and no more")
        XCTAssertEqual(network.waits, [2])
        let health = try XCTUnwrap(sync.health[sync.endpoints[0].id])
        XCTAssertNil(health.lastError); XCTAssertNotNil(health.lastSuccessAt)
    }

    func testItGivesUpAfterFiveMoreTriesUntilThereIsANewCommand() async {
        let network = FakeNetwork(), sync = makeSync(network)
        network.failures = 7
        sync.sync(command(0.5))
        await settle { network.brightness.count == 6 }
        XCTAssertEqual(network.waits, [2, 5, 15, 30, 60]); XCTAssertEqual(network.brightness, Array(repeating: 127, count: 6))
        sync.sync(command(0.25), immediate: true)
        await settle { network.brightness.count == 8 }
        XCTAssertEqual(network.brightness.suffix(2), [64, 64]); XCTAssertEqual(network.waits.suffix(1), [2], "from the start")
    }

    /// Every command also switches a lamp on. One that is dead used to bring the others back on with every wake, for as long as it was.
    func testOnlyTheLampThatMissedTheLightHearsItOnceMore() async {
        let network = FakeNetwork(), sync = makeSync(network), strip = FakeNetwork.strip, desk = FakeNetwork.desk
        sync.addEndpoint(RoomLightEndpoint(name: "Desk", kind: .wled, host: desk))
        network.dead = [strip]
        sync.sync(command(0.5))
        await settle { network.requests(to: strip) == 6 }
        sync.catchUp()
        await settle { network.requests(to: strip) == 12 }
        XCTAssertEqual(network.waits, RoomLightSync.retryDelays + RoomLightSync.retryDelays)
        network.dead = []
        sync.catchUp()
        await settle { network.requests(to: strip) == 13 }
        XCTAssertEqual(Set(network.brightness), [127]); XCTAssertEqual(network.requests(to: desk), 1)
        sync.catchUp()
        await settle()
        XCTAssertEqual(network.hosts.count, 14, "everybody has it")
    }

    /// The displays sleep or Ember goes off while a request is out, and the answer comes after that.
    func testARequestOnItsWayWhenTheTriesAreCalledOffIsNotForgotten() async {
        for isBackInTime in [true, false] {
            let network = FakeNetwork(), sync = makeSync(network)
            network.failures = 1; network.held = [1]
            sync.sync(command(0.5))
            await settle { network.brightness.count == 1 }
            sync.cancelRetries()
            if isBackInTime { sync.catchUp() }
            network.held = []
            if isBackInTime {
                await settle { network.brightness.count == 2 }
                XCTAssertEqual(network.waits, [2])
            } else {
                await settle { sync.health[sync.endpoints[0].id]?.lastError != nil }
                XCTAssertEqual(network.waits, [])
                sync.catchUp()
                await settle { network.brightness.count == 2 }
            }
        }
        // One that is out for the second time gets there once.
        let network = FakeNetwork(), sync = makeSync(network)
        network.failures = 1; network.held = [2]
        sync.sync(command(0.5))
        await settle { network.brightness.count == 2 }
        sync.catchUp()
        network.held = []
        await settle { sync.health[sync.endpoints[0].id]?.lastSuccessAt != nil }
        XCTAssertEqual(network.brightness.count, 2)
    }

    /// The commands in between are dropped, and the next one keeps its distance.
    func testALampOnlyGetsTheNewestLightAndNotBeforeItsTime() async {
        let network = FakeNetwork(), sync = makeSync(network)
        network.held = [1]
        for dim in [0.5, 0.4, 0.3, 0.25] {
            sync.sync(command(dim))
            await settle { network.brightness == [127] }
        }
        network.held = []
        await settle { network.brightness == [127, 64] }
        XCTAssertEqual(network.times[1] - network.times[0], RoomLightSync.minSendInterval)
        sync.sync(command(0.5), immediate: true)
        await settle { network.brightness.count == 3 }
        XCTAssertEqual(network.times[2], network.times[1], "unless there is no time to wait")
    }

    func testANewerCommandTakesThePlaceOfOneThatIsWaiting() async {
        let network = FakeNetwork(), sync = makeSync(network)
        network.failures = 1; network.isPatient = true
        sync.sync(command(0.5))
        await settle { network.waits == [2] }
        sync.sync(command(0.25), immediate: true)
        await settle { network.brightness.count == 2 }
        XCTAssertEqual(network.brightness, [127, 64]); XCTAssertEqual(network.cancelled, 1)
    }

    func testSwitchingOffCallsOffWhatIsWaiting() async {
        for turnOff in [{ $0.enabled = false }, { $0.toggleEndpoint(id: $0.endpoints[0].id) }, { $0.removeEndpoint(id: $0.endpoints[0].id) }] as [(RoomLightSync) -> Void] {
            let network = FakeNetwork(), sync = makeSync(network)
            network.failures = 1; network.isPatient = true
            sync.sync(command(0.5))
            await settle { network.waits == [2] }
            turnOff(sync)
            await settle { network.cancelled == 1 }
            XCTAssertEqual(network.brightness, [127])
        }
    }

    /// A light that answers and says no will say it again, and an address that isn't one leads nowhere. One that is busy hasn't said no.
    func testOnlyWhatDidNotGetThroughIsWorthAnotherTry() async {
        for (status, tries) in [(404, 1), (401, 1), (400, 1), (500, 6), (503, 6), (408, 6), (429, 6)] {
            let network = FakeNetwork(), sync = makeSync(network)
            network.status = status
            sync.sync(command(0.5))
            await settle { network.brightness.count == tries && sync.health[sync.endpoints[0].id]?.lastError == "HTTP \(status)" }
            XCTAssertEqual(network.brightness.count, tries, "HTTP \(status)"); XCTAssertEqual(network.waits.count, tries - 1, "HTTP \(status)")
        }
        let network = FakeNetwork(), sync = makeSync(network)
        sync.removeEndpoint(id: sync.endpoints[0].id)
        sync.addEndpoint(RoomLightEndpoint(name: "Typo", kind: .wled, host: "not a host/"))
        sync.sync(command(0.5))
        await settle { sync.health[sync.endpoints[0].id] != nil }
        XCTAssertEqual(network.brightness, []); XCTAssertEqual(network.waits, [])
    }
}

// MARK: - Regressions: the thermostat's streams

/// The desktop, and what ScreenCaptureKit makes of it.
@MainActor
private final class FakeScreens {
    static let size = CGSize(width: 1920, height: 1080)

    var desktop: [CGDirectDisplayID: CGSize]
    /// The displays that can be captured now.
    var listed: Set<CGDirectDisplayID> = []
    /// Displays that are on the list and still don't start.
    var refusing: Set<CGDirectDisplayID> = []
    var error: Error?
    /// No stream is up until this is over.
    var isHolding = false
    private(set) var started: [CGDirectDisplayID] = []
    private(set) var ended: [CGDirectDisplayID] = []
    private(set) var waits: [TimeInterval] = []
    private var waitsOver = 0
    private var onSample: [CGDirectDisplayID: @Sendable (ScreenLuminanceSample) -> Void] = [:]
    private var onStop: [CGDirectDisplayID: @Sendable (Bool) -> Void] = [:]

    init(_ displays: CGDirectDisplayID...) {
        desktop = Dictionary(uniqueKeysWithValues: displays.map { ($0, Self.size) })
        listed = Set(displays)
    }

    func makeSampler(isAllowed: Bool = true) -> ScreenPhotonSampler {
        ScreenPhotonSampler(sources: { try self.sources() }, isAllowed: { isAllowed }, desktop: { self.desktop }, wait: { try await self.wait($0) })
    }

    private func sources() throws -> [CaptureSource] {
        if let error { throw error }
        return listed.sorted().map { id in
            CaptureSource(displayID: id) { onSample, onStop in
                while self.isHolding { await Task.yield() }
                if self.refusing.contains(id) { throw SCStreamError(.failedToStart) }
                self.started.append(id)
                (self.onSample[id], self.onStop[id]) = (onSample, onStop)
                return { self.ended.append(id) }
            }
        }
    }

    private func wait(_ seconds: TimeInterval) async throws {
        waits.append(seconds)
        let number = waits.count
        while waitsOver < number {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    /// The wait that is on is over.
    func passTime() { waitsOver = waits.count }
    func show(_ sample: ScreenLuminanceSample, on id: CGDirectDisplayID) { onSample[id]?(sample) }
    func stopStream(of id: CGDirectDisplayID, byUser: Bool = false) { onStop[id]?(byUser) }
}

@MainActor
final class ThermostatStreamTests: XCTestCase {
    /// Gives everything on the main actor its turn until `isDone`, and a while longer, so what shouldn't happen gets its chance.
    private func settle(until isDone: () -> Bool = { true }, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !isDone(), Date() < deadline { await Task.yield() }
        XCTAssertTrue(isDone(), line: line)
        for _ in 0 ..< 200 { await Task.yield() }
    }

    /// Right after a wake ScreenCaptureKit may list no display. The sampler used to take the desktop for done, and the thermostat was
    /// dead until the next sleep.
    func testAWakeBeforeAnyDisplayCanBeCapturedStillGetsItsStream() async {
        let screens = FakeScreens(1), sampler = screens.makeSampler()
        sampler.injectSampleForTesting(.whiteDocument, for: 1)
        screens.listed = []
        sampler.start()
        await settle { screens.waits == [1] }
        XCTAssertEqual(sampler.samples[1], .whiteDocument, "for a second, what was on it before it slept is the best guess")
        sampler.start() // macOS tells of a wake twice
        sampler.displaysChanged()
        screens.passTime()
        await settle { screens.waits == [1, 2] }
        XCTAssertNil(sampler.samples[1], "after that it isn't")
        screens.listed = [1]
        screens.passTime()
        await settle { screens.started == [1] }
        screens.show(.darkIDE, on: 1)
        await settle { sampler.samples[1] == .darkIDE }
        XCTAssertEqual(screens.waits, [1, 2], "and then it rests")
        sampler.stop()
        await settle { screens.ended == [1] }
    }

    func testADisplayWithoutAStreamIsTriedForAsLongAsItTakesAndTheOthersGoOn() async {
        let screens = FakeScreens(1, 2), sampler = screens.makeSampler()
        screens.refusing = [2]
        sampler.start()
        for tries in 1 ... 9 {
            await settle { screens.waits.count == tries }
            screens.passTime()
        }
        await settle { screens.waits.count == 10 }
        XCTAssertEqual(screens.waits, [1, 2, 5, 15, 30, 60, 60, 60, 60, 60])
        screens.refusing = []
        screens.passTime()
        await settle { screens.started == [1, 2] }
        XCTAssertEqual(screens.ended, [])
        sampler.stop()
    }

    /// macOS ends them all when the screen is locked.
    func testAStreamThatEndsGetsANewOneUnlessTheUserEndedIt() async {
        let screens = FakeScreens(1, 2), sampler = screens.makeSampler()
        sampler.start()
        await settle { screens.started == [1, 2] }
        for id in [1, 2] as [CGDirectDisplayID] { screens.show(.whiteDocument, on: id) }
        await settle { sampler.samples.count == 2 }
        screens.listed = []
        screens.stopStream(of: 1); screens.stopStream(of: 2)
        await settle { screens.waits == [1] }
        XCTAssertEqual(sampler.samples, [:], "what was on them says nothing about now")
        screens.passTime()
        await settle { screens.waits == [1, 2] }
        screens.listed = [1, 2]
        screens.passTime()
        await settle { screens.started == [1, 2, 1, 2] }

        screens.show(.whiteDocument, on: 1); screens.show(.darkIDE, on: 2)
        await settle { sampler.samples.count == 2 }
        screens.stopStream(of: 1, byUser: true)
        await settle { sampler.samples == [2: .darkIDE] }
        sampler.displaysChanged()
        await settle()
        XCTAssertEqual(screens.started, [1, 2, 1, 2]); XCTAssertEqual(screens.waits, [1, 2], "the user has said no")
        sampler.stop()
        sampler.start()
        await settle { screens.started == [1, 2, 1, 2, 1, 2] }
        sampler.stop()
    }

    func testOnlyANewLayoutChangesTheStreamsAndOnlyWhereItIsNew() async {
        let screens = FakeScreens(1, 2, 3), sampler = screens.makeSampler()
        sampler.start()
        await settle { screens.started == [1, 2, 3] }
        for id in [1, 2, 3] as [CGDirectDisplayID] { screens.show(.whiteDocument, on: id) }
        await settle { sampler.samples.count == 3 }
        sampler.displaysChanged()
        await settle()
        XCTAssertEqual(screens.started, [1, 2, 3], "the HDR headroom moved")
        screens.desktop[2] = CGSize(width: 2560, height: 1440); screens.desktop[3] = nil
        sampler.displaysChanged()
        await settle { screens.started == [1, 2, 3, 2] }
        XCTAssertEqual(screens.ended.sorted(), [2, 3])
        XCTAssertEqual(Set(sampler.samples.keys), [1, 2])
        sampler.stop()
        await settle { screens.ended.sorted() == [1, 2, 2, 3] }
        XCTAssertEqual(screens.waits, [])
    }

    /// Switched off, or overtaken by a new layout, while a stream is on its way up.
    func testAStreamThatComesUpTooLateIsEndedAgain() async {
        let screens = FakeScreens(1), sampler = screens.makeSampler()
        screens.isHolding = true
        sampler.start()
        await settle()
        screens.desktop[2] = FakeScreens.size; screens.listed = [1, 2]
        sampler.displaysChanged()
        await settle()
        screens.isHolding = false
        await settle { screens.started.count == 3 && screens.ended == [1] }
        XCTAssertEqual(screens.started.sorted(), [1, 1, 2])
        sampler.stop()
        await settle { screens.ended.sorted() == [1, 1, 2] }

        screens.isHolding = true
        sampler.start()
        await settle()
        sampler.stop()
        screens.isHolding = false
        await settle { screens.started.count == 4 && screens.ended.count == 4 }
        XCTAssertFalse(sampler.isRunning)
    }

    func testItOnlyGivesUpWhenItIsNotAllowedToLook() async {
        let screens = FakeScreens(1), sampler = screens.makeSampler()
        screens.error = SCStreamError(.internalError)
        sampler.start()
        await settle { screens.waits == [1] }
        XCTAssertTrue(sampler.isRunning)
        screens.error = SCStreamError(.userDeclined)
        screens.passTime()
        await settle { !sampler.isRunning }
        XCTAssertFalse(sampler.hasPermission); XCTAssertEqual(screens.waits, [1]); XCTAssertEqual(screens.started, [])

        let locked = FakeScreens(1), never = locked.makeSampler(isAllowed: false)
        never.start()
        await settle()
        XCTAssertFalse(never.isRunning); XCTAssertEqual(locked.started, [])
    }
}

// MARK: - Regressions: the app

@MainActor
final class AppRegressionTests: XCTestCase {
    private lazy var time = at(12)

    /// As in `AppModelIntegrationTests`: a Wednesday next January, ahead of the real time.
    private func at(_ hour: Int, _ minute: Int = 0, _ second: Int = 0, day: Int = 0) -> Date {
        let calendar = Calendar.current
        let year = calendar.component(.year, from: Date()) + 1
        let wednesday = calendar.date(from: DateComponents(year: year, month: 1, weekday: 4, weekdayOrdinal: 3))!
        return calendar.date(bySettingHour: hour, minute: minute, second: second, of: calendar.date(byAdding: .day, value: day, to: wednesday)!)!
    }

    private func tick(_ model: AppModel, at date: Date) {
        time = date
        model.tick(now: date)
    }

    private func makeModel(isLicensed: Bool = true, roomSync: RoomLightSync? = nil, prepare: (AppModel) -> Void = { _ in }) -> AppModel {
        let suite = "EmberAppRegression.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        defaults.set(0.0, forKey: "locationLatitude")
        defaults.set(Double(TimeZone.current.secondsFromGMT(for: at(12))) / 240, forKey: "locationLongitude")
        let model = AppModel(defaults: defaults, licenseLocked: !isLicensed, clock: { [unowned self] in self.time }, ledgerStore: .disabled, roomSync: roomSync)
        model.frontmostApp = { nil }
        model.reduceMotion = { false }
        model.secondsSinceInput = { .infinity }
        model.displayManager.setDisplaysForTesting([ManagedDisplay(
            id: 1, uuid: "uuid-1", name: "Display 1", isBuiltIn: false, profileName: "sRGB", supportsHardwareBrightness: false,
            primaries: .sRGB, override: DisplayProfileOverride(), isColorAppBypassed: false
        )])
        prepare(model)
        model.skipsDisplays = false
        return model
    }

    @discardableResult
    private func wait(_ seconds: TimeInterval, until isDone: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
        return isDone()
    }

    // P0-1: the two moments a monitor may answer again

    func testAWakeAndAReconfigurationAskForBrightnessThatIsStillOut() {
        let model = makeModel()
        var asked = 0
        model.retryBrightness = { asked += 1 }
        tick(model, at: at(13))
        XCTAssertEqual(asked, 0)
        model.suspendDisplays()
        XCTAssertEqual(asked, 0)
        model.wakeDisplays()
        XCTAssertEqual(asked, 1)
        model.screenParametersChanged()
        XCTAssertEqual(asked, 2)
        model.suspendDisplays()
    }

    /// For a moment after every wake a monitor has no brightness control. Taken for another display, it had every gamma table reset, and
    /// the screens went white for a frame at night.
    func testAMonitorIsTheSameOneWithoutItsBrightnessControl() throws {
        let model = makeModel(), before = try XCTUnwrap(model.displayManager.displays.first)
        var after = before
        after.supportsHardwareBrightness.toggle()
        after.isColorAppBypassed.toggle()
        after.override.kelvinOffset = 200
        XCTAssertNotEqual(after, before); XCTAssertEqual(after.panel, before.panel)
        after.frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        XCTAssertNotEqual(after.panel, before.panel)
    }

    // P1-5

    /// Three days after a flight 6 hours east the schedule wakes the traveler at 8:30, while their body is still in the hours where
    /// light would push it the wrong way.
    func testTheDawnHaloStaysOffWhileATripAsksForNoLight() throws {
        let landed = at(8)
        time = landed
        let model = makeModel { $0.edrHeadroom = { _ in 2.5 }; $0.rhythm.startTravelShift(destination: "Lisbon", offsetHours: 6, startDate: landed) }
        for now in stride(from: landed, to: at(6, day: 2), by: 1800) { tick(model, at: now) }
        let yesterday = try XCTUnwrap(model.circadianSummary.prescription).avoid
        // The first tick in more than a day. What the last one had to say about the light was for the morning before.
        tick(model, at: at(8, 40, day: 3))
        XCTAssertFalse(yesterday.contains(time), "or the next line tests nothing: \(yesterday)")
        let avoid = try XCTUnwrap(model.circadianSummary.prescription).avoid
        XCTAssertEqual(model.state.phase, .morning); XCTAssertTrue(avoid.contains(time), "or this tests nothing: \(avoid)")
        XCTAssertEqual(model.dawnBoostIntensity, 0)
        tick(model, at: avoid.end.addingTimeInterval(120))
        XCTAssertGreaterThan(model.dawnBoostIntensity, 0.3, "and comes on once the light is welcome")

        // A day later the morning is through before those hours are. With steady light and no sensor the next tick would be the evening's.
        tick(model, at: at(8, 40, day: 4))
        let end = try XCTUnwrap(model.circadianSummary.prescription).avoid.end
        XCTAssertEqual(model.state.phase, .day); XCTAssertGreaterThan(end, time, "or this tests nothing")
        XCTAssertEqual(model.dawnBoostIntensity, 0)
        let next = try XCTUnwrap(model.timer).fireDate
        XCTAssertEqual(next.timeIntervalSince(end), 1, accuracy: 0.01)
        tick(model, at: next)
        XCTAssertGreaterThan(model.dawnBoostIntensity, 0.3)

        // Without the trip there is nothing to stay out of.
        model.rhythm.travelPlan = nil
        tick(model, at: at(7, 10, day: 5))
        XCTAssertGreaterThan(model.dawnBoostIntensity, 0.3)
    }

    /// The halo is for now. Around the light of tonight it made a bright frame.
    func testTheDawnHaloIsOutWhileTheDialShowsAnotherTime() {
        let model = makeModel { $0.edrHeadroom = { _ in 2.5 } }, halo = DawnBoostEngine.shared
        tick(model, at: at(9))
        XCTAssertGreaterThan(halo.requestedIntensity, 0)
        model.scrub(to: 1)
        XCTAssertEqual(halo.requestedIntensity, 0)
        tick(model, at: at(9, 1))
        XCTAssertEqual(halo.requestedIntensity, 0, "nor does a tick bring it back")
        model.endScrub()
        XCTAssertGreaterThan(halo.requestedIntensity, 0)
        model.suspendDisplays()
        halo.stop()
    }

    // P1-6

    func testTheDawnHaloIsLookedAfterWithoutALightSensor() throws {
        let model = makeModel { $0.edrHeadroom = { _ in 2.5 } }
        tick(model, at: at(9))
        XCTAssertNil(model.ambientSensor.spectralSample)
        XCTAssertGreaterThan(model.dawnBoostIntensity, 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(model.timer).fireDate, at(9, 10))
        XCTAssertGreaterThan(try XCTUnwrap(model.timer).fireDate, at(9, 1))
        tick(model, at: at(13))
        XCTAssertEqual(model.dawnBoostIntensity, 0)
        XCTAssertGreaterThan(try XCTUnwrap(model.timer).fireDate, at(14), "with the halo out nothing is left to look after")

        // A display pinned to true color gets no halo, so its headroom doesn't count.
        model.edrHeadroom = { $0 == [1] ? 1 : 2.5 }
        tick(model, at: at(9, day: 1))
        XCTAssertGreaterThan(model.dawnBoostIntensity, 0)
        model.displayManager.setPinnedTrueColor(true, for: "uuid-1")
        tick(model, at: at(9, 1, day: 1))
        XCTAssertEqual(model.dawnBoostIntensity, 0)
    }

    // P1-8

    private func launch(_ model: AppModel, with urls: [String], isLicenseChecked: CurrentValueSubject<Bool, Never>? = nil) throws -> AppDelegate {
        let delegate = AppDelegate()
        delegate.makeModel = { model }
        delegate.isLicenseChecked = isLicenseChecked?.eraseToAnyPublisher()
        // This is the order AppKit has for an app that `open ember://…` starts.
        for url in urls { delegate.application(NSApp, open: [try XCTUnwrap(URL(string: url))]) }
        XCTAssertNil(delegate.model)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        return delegate
    }

    func testTheURLThatStartsEmberIsRunOnceItIsUp() throws {
        let model = makeModel()
        let delegate = try launch(model, with: ["ember://pause?hours=2", "ember://nonsense", "ember://darkroom?on=true"])
        XCTAssertTrue(model.isTimedPause); XCTAssertTrue(model.darkroomEnabled)
        XCTAssertEqual(try XCTUnwrap(model.pausedUntil).timeIntervalSince(time), 7200, accuracy: 1)
        delegate.application(NSApp, open: [try XCTUnwrap(URL(string: "ember://resume"))])
        XCTAssertFalse(model.isTimedPause, "and the ones after it at once")
        model.suspendDisplays()
    }

    /// The check can take seconds, and until it is over everybody is locked out.
    func testNightLightFromALaunchURLWaitsForTheLicense() throws {
        let model = makeModel(isLicensed: false), isChecked = CurrentValueSubject<Bool, Never>(false)
        let delegate = try launch(model, with: ["ember://strength?value=deep", "ember://night", "ember://darkroom?on=true"], isLicenseChecked: isChecked)
        XCTAssertEqual(model.strength, .deep, "this one doesn't need a license")
        XCTAssertFalse(wait(0.02) { model.nightUntil != nil || model.darkroomEnabled }, "the rest waits, in the order it came in")
        // In the app too the check says so first, and the model is unlocked right after.
        isChecked.send(true)
        model.licenseLocked = false
        XCTAssertTrue(wait(2) { model.darkroomEnabled })
        XCTAssertNotNil(model.nightUntil)

        let locked = makeModel(isLicensed: false), isAlsoChecked = CurrentValueSubject<Bool, Never>(false)
        let second = try launch(locked, with: ["ember://night", "ember://darkroom?on=true"], isLicenseChecked: isAlsoChecked)
        XCTAssertFalse(wait(0.02) { locked.darkroomEnabled })
        isAlsoChecked.send(true)
        XCTAssertTrue(wait(2) { locked.darkroomEnabled }, "without a license there is nothing left to wait for")
        XCTAssertNil(locked.nightUntil)
        withExtendedLifetime([delegate, second]) {}
        for model in [model, locked] { model.suspendDisplays() }
    }

    // P1-10

    func testDarkroomLeftOnByDayOnlyTurnsTheLampsRedInTheEvening() {
        var sent: [RoomLightCommand] = []
        let model = makeModel { $0.darkroomEnabled = true; $0.sendToLamps = { command, _ in sent.append(command) } }
        tick(model, at: at(12))
        XCTAssertEqual(sent, [RoomLightCommand(kelvin: 6500, dim: 1, phase: .day, darkroom: false)])
        model.scrub(to: 1)
        XCTAssertEqual(sent.last?.darkroom, true, "the night of a preview is red")
        model.scrub(to: 0.5)
        XCTAssertEqual(sent.last?.darkroom, false, "and its noon isn't")
        model.endScrub()
        model.pause(hours: 1)
        XCTAssertEqual(model.lastRoomCommand?.darkroom, false)
        model.resume()
        tick(model, at: at(22, 30))
        XCTAssertEqual(sent.last?.darkroom, true)
    }

    // P1-11

    /// Two lamps whose waits last until somebody calls them off.
    private func makeLamps(_ network: FakeNetwork) -> RoomLightSync {
        let suite = "EmberAppLamps.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let sync = network.makeSync(UserDefaults(suiteName: suite)!)
        sync.addEndpoint(RoomLightEndpoint(name: "Desk", kind: .wled, host: FakeNetwork.desk))
        network.isPatient = true
        return sync
    }

    func testALampThatWasGivenUpOnHearsTheLightAgainAfterAWakeOrWhenEmberIsTurnedOn() {
        for (stop, start) in [({ $0.suspendDisplays() }, { $0.wakeDisplays() }), ({ $0.enabled = false }, { $0.enabled = true })] as [((AppModel) -> Void, (AppModel) -> Void)] {
            let network = FakeNetwork(), model = makeModel(roomSync: makeLamps(network))
            network.dead = [FakeNetwork.strip]
            tick(model, at: at(23, 30))
            XCTAssertTrue(wait(2) { network.waits == [2] })
            stop(model)
            XCTAssertTrue(wait(2) { network.cancelled == 1 }, "nobody is looking")
            XCTAssertEqual(network.hosts.count, 2)
            network.dead = []
            start(model)
            XCTAssertTrue(wait(2) { network.hosts.count == 3 })
            XCTAssertEqual(network.hosts.last, FakeNetwork.strip, "the other one has its light, or is off because somebody switched it off")
            XCTAssertEqual(Set(network.brightness).count, 1)
            stop(model); start(model)
            XCTAssertFalse(wait(0.02) { network.hosts.count > 3 }, "now everybody has it")
            model.suspendDisplays()
        }
    }

    /// Turning Ember off ends a dial preview, and the lamps get their own light back. That one isn't tried again either.
    func testALampThatMissesTheEndOfAPreviewIsLeftAloneWhileEmberIsOff() {
        let network = FakeNetwork(), model = makeModel(roomSync: makeLamps(network))
        tick(model, at: at(23, 30))
        XCTAssertTrue(wait(2) { network.hosts.count == 2 })
        model.scrub(to: 0.5)
        XCTAssertTrue(wait(2) { network.hosts.count == 4 })
        XCTAssertEqual(Set(network.brightness).count, 2)
        network.dead = [FakeNetwork.strip]
        model.enabled = false
        XCTAssertTrue(wait(2) { network.hosts.count == 6 })
        XCTAssertFalse(wait(0.02) { !network.waits.isEmpty })
        network.dead = []
        model.enabled = true
        XCTAssertTrue(wait(2) { network.hosts.count == 7 })
        XCTAssertEqual(network.hosts.last, FakeNetwork.strip); XCTAssertEqual(network.brightness.last, network.brightness.first)
        model.suspendDisplays()
    }

    // P1-12

    func testTheLoupeFollowsThePointerThroughEveryTick() {
        let overlay = OpticalApertureOverlay.shared, night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)
        overlay.update(active: true, apertureAppPID: nil, target: night, darkroom: false, loupeActive: true, loupePoint: CGPoint(x: 5, y: 5))
        XCTAssertEqual(overlay.lastExplicitLoupePoint, CGPoint(x: 5, y: 5))
        let model = makeModel { $0.loupeModeEnabled = true }
        tick(model, at: at(23, 30))
        model.setPeekingTrueColor(true)
        for second in 1 ... 3 {
            tick(model, at: at(23, 30, second))
            XCTAssertTrue(overlay.lastLoupeActive)
            XCTAssertNil(overlay.lastExplicitLoupePoint, "a fixed point turns the tracking off")
        }
        model.setPeekingTrueColor(false)
        XCTAssertFalse(overlay.lastLoupeActive)
        for event in [NSEvent.EventTypeMask.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            XCTAssertTrue(OpticalApertureOverlay.pointerEvents.contains(event), "with a button down the pointer moves too")
        }
        model.suspendDisplays()
        overlay.hideAll()
    }

    // P1-13

    func testADisplayWithoutAWindowOfTheColorAppStaysUnderTheVeil() {
        func screen(_ id: CGDirectDisplayID, holes: Int = 0, cursor: Bool = false) -> ApertureMaskGeometry.ScreenCandidate {
            .init(displayID: id, frame: CGRect(x: Double(id) * 2000, y: 0, width: 1920, height: 1080), holes: (0 ..< holes).map { CGRect(x: $0 * 100, y: 0, width: 90, height: 90) }, containsCursor: cursor)
        }
        func targets(_ screens: [ApertureMaskGeometry.ScreenCandidate], _ requested: Set<CGDirectDisplayID>, loupe: Bool = false) -> Set<CGDirectDisplayID> {
            ApertureMaskGeometry.targetDisplayIDs(candidates: screens, requestedDisplayIDs: requested, hasApertureApp: true, loupeActive: loupe, mainDisplayID: 1)
        }
        XCTAssertEqual(targets([screen(1), screen(2)], [1, 2]), [1, 2], "every window is minimized for the moment")
        XCTAssertEqual(targets([screen(1, holes: 1), screen(2), screen(3)], [1, 2]), [1, 2], "and never one that has its own tint")
        XCTAssertEqual(targets([screen(1)], [1, 7]), [1], "or that isn't there")
        XCTAssertEqual(targets([screen(1), screen(2, cursor: true)], [1], loupe: true), [1])
        XCTAssertEqual(targets([screen(1), screen(2, holes: 1)], []), [2], "asked for none in particular, it goes by the windows")
    }

    // P2

    /// Neutral as soon as it was told to go, it was gone with the next frame. The screen flashed white on every pause.
    func testAVeilThatGoesKeepsItsLookOnTheWayOut() {
        let overlay = OpticalApertureOverlay.shared, night = DisplayEngine.Target(kelvin: 1800, dim: 0.55, darkroomMix: 1)
        overlay.update(active: true, apertureAppPID: 1, target: night, darkroom: true, displayIDs: [1])
        overlay.update(active: false, apertureAppPID: nil, target: .neutral, darkroom: false)
        XCTAssertEqual(overlay.lastTarget, night); XCTAssertTrue(overlay.lastDarkroom); XCTAssertFalse(overlay.lastLoupeActive)
        let dusk = DisplayEngine.Target(kelvin: 2700, dim: 0.82)
        overlay.update(active: true, apertureAppPID: 1, target: dusk, darkroom: false, displayIDs: [1])
        XCTAssertEqual(overlay.lastTarget, dusk); XCTAssertFalse(overlay.lastDarkroom)
        overlay.hideAll()
    }

    func testPalettesOfTheColorAppGetAHoleAndTheLargestWindowsComeFirst() {
        func window(_ pid: pid_t, layer: Int, alpha: Double = 1, _ rect: CGRect) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha, kCGWindowBounds as String: rect.dictionaryRepresentation as NSDictionary]
        }
        let canvas = CGRect(x: 0, y: 0, width: 1200, height: 800), palette = CGRect(x: 1300, y: 0, width: 200, height: 600)
        let found = ApertureMaskGeometry.windowRects(in: [
            window(42, layer: 3, palette), window(42, layer: 0, canvas), window(7, layer: 0, canvas), window(42, layer: 25, canvas), window(42, layer: -1, canvas),
            window(42, layer: 0, alpha: 0.01, canvas), window(42, layer: 3, CGRect(x: 0, y: 0, width: 40, height: 400)),
        ], of: 42)
        XCTAssertEqual(found, [palette, canvas])
        XCTAssertEqual(ApertureMaskGeometry.largest(found), [canvas, palette])

        // Ten windows for eight holes: the two that miss out are the smallest, wherever they are in the list.
        var r = Rand(62)
        var sides = (1 ... 10).map { Double($0 * 70) }
        for i in sides.indices.reversed() where i > 0 { sides.swapAt(i, r.int(0 ... i)) }
        let rects = sides.map { CGRect(x: 0, y: 0, width: $0, height: $0) } + [.zero]
        XCTAssertEqual(ApertureMaskGeometry.largest(rects).map(\.width), [700, 630, 560, 490, 420, 350, 280, 210])
        let uniforms = OpticalVeilUniforms(apertures: rects)
        XCTAssertEqual(uniforms.apertureCount, 8); XCTAssertEqual(uniforms.aperture0.z, 700); XCTAssertEqual(uniforms.aperture7.z, 210)
    }

    func testTheHaloGoesToTheDisplayWithTheMostPotentialThatIsNotPinned() {
        let sdr = DawnBoostMath.HaloDisplay(id: 1, live: 1, potential: 1), hdr = DawnBoostMath.HaloDisplay(id: 2, live: 1, potential: 2.8)
        var xdr = DawnBoostMath.HaloDisplay(id: 3, live: 1, potential: 8)
        func best(_ pinned: Set<CGDirectDisplayID> = []) -> CGDirectDisplayID? { DawnBoostMath.haloDisplay(among: [sdr, hdr, xdr], pinned: pinned)?.id }
        XCTAssertEqual(best(), 3)
        XCTAssertEqual(best([3]), 2); XCTAssertNil(best([2, 3]), "SDR has no light to spare")
        // Lit up by the halo itself, its headroom climbs from 1 in small steps, and may stay below what the other one could have.
        for live in [1, 1.005, 1.01, 1.011, 1.02, 1.033, 1.05, 1.051, 1.06, 1.3, 1.9, 8] {
            xdr.live = live
            XCTAssertEqual(best(), 3, "it stays where it is at \(live)")
            let light = DawnBoostMath.edrEmissionRGB(intensity: 1, maxHeadroom: xdr.headroom)
            XCTAssertGreaterThanOrEqual(light.b, 1, "and never goes out on the way, at \(live)")
            XCTAssertLessThanOrEqual(xdr.headroom, live > 1.05 ? live : 8)
        }
    }

    func testScrollingIsCountedInStepsAndNotInEvents() {
        var scroll = ScrollSteps()
        XCTAssertEqual((0 ..< 120).map { _ in scroll.add(0.5, isInPoints: true) }.reduce(0, +), 5, "60 points, whatever number of events they come in")
        XCTAssertEqual(scroll.add(30, isInPoints: true), 2); XCTAssertEqual(scroll.add(6, isInPoints: true), 1, "the rest is kept")
        XCTAssertEqual(scroll.add(11, isInPoints: true), 0); XCTAssertEqual(scroll.add(-11, isInPoints: true), 0, "the other way starts over")
        XCTAssertEqual(scroll.add(-1, isInPoints: true), -1)
        for delta in [0.1, 1, 8] { XCTAssertEqual(scroll.add(delta, isInPoints: false), 1, "a notch"); XCTAssertEqual(scroll.add(-delta, isInPoints: false), -1) }
        for delta in [Double.nan, .infinity, 0] { XCTAssertEqual(scroll.add(delta, isInPoints: true), 0) }
        XCTAssertEqual(scroll.add(.greatestFiniteMagnitude, isInPoints: true), 100)
    }

    /// The timer for 20:00, set at 13:00, has seven hours left. After the clock has gone to 16:00 it still has.
    func testAClockThatIsSetForwardGetsANewTimer() throws {
        let model = makeModel()
        tick(model, at: at(13))
        let old = try XCTUnwrap(model.timer), deadline = old.fireDate
        time = at(16)
        model.tick()
        XCTAssertTrue(model.timer === old, "a plain tick keeps it")
        model.clockChanged()
        XCTAssertFalse(old.isValid)
        let new = try XCTUnwrap(model.timer)
        XCTAssertFalse(new === old); XCTAssertTrue(new.isValid); XCTAssertEqual(new.fireDate, deadline)
    }

    func testTheNoteSaysNightLightOnlyWhenItIsOn() {
        for (isLicensed, isOn, expected) in [(true, true, ["NIGHT LIGHT"]), (false, true, []), (true, false, [])] {
            var notes: [HUDMessage] = []
            let model = makeModel(isLicensed: isLicensed) { $0.enabled = isOn; $0.showNote = { note, _ in notes.append(note) } }
            model.handleCommand(.nightNow)
            XCTAssertEqual(notes.map(\.title), expected); XCTAssertEqual(model.nightUntil != nil, !expected.isEmpty)
            model.suspendDisplays()
        }
    }

    func testNotesWriteKelvinAndOffsetsLikeTheRestOfTheApp() {
        var notes: [HUDMessage] = []
        let model = makeModel { $0.showNote = { note, _ in notes.append(note) } }
        tick(model, at: at(23, 30))
        model.nudgeWarmth(deltaKelvin: -200); model.nudgeWarmth(deltaKelvin: 600); model.nudgeWarmth(deltaKelvin: -400)
        model.handleCommand(.setStrength(.deep))
        model.darkroomEnabled = true
        model.toggleDarkroom()
        func kelvin(_ value: Int) -> String { "\(value.formatted()) K" }
        XCTAssertEqual(notes.map(\.title), [kelvin(1600), kelvin(2200), kelvin(1800), "DEEP", "DARKROOM OFF"])
        XCTAssertEqual(notes.map(\.subtitle), ["\u{2212}200 K offset", "+400 K offset", "Scheduled", kelvin(1600), kelvin(1600)])
        model.suspendDisplays()
    }

    func testTheAppMayTalkToLampsOnTheLocalNetwork() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertFalse(try XCTUnwrap(info["NSLocalNetworkUsageDescription"] as? String).isEmpty)
        let transport = try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(transport["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNil(transport["NSAllowsArbitraryLoads"], "and to nobody else without TLS")
    }
}
