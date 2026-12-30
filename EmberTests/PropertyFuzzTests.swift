import AppKit
@testable import Ember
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

    // MARK: - ColorScience

    func testEveryGainStaysInTheUnitRangeOnHostileInputs() {
        var r = Rand(5)
        let panels = Self.panels(20, seed: 105) + [Self.flat]
        for i in 0 ..< 1500 {
            let p = r.pick(panels), kelvin = r.hostile(1000 ... 25000, rate: 0.4), dim = r.hostile(0 ... 1, rate: 0.4)
            let mix = r.hostile(0 ... 1, rate: 0.4), gamma = r.pick([1.8, 2.2])
            for g in [
                ColorScience.lutGains(kelvin: kelvin, dim: dim, darkroomMix: mix, primaries: p, gamma: gamma),
                ColorScience.bradfordGains(kelvin: kelvin, primaries: p),
                ColorScience.darkroomGains(dim: dim),
            ] {
                assertUnit([g.r, g.g, g.b], "case \(i): \(kelvin) K, dim \(dim), mix \(mix)")
            }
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
            try assertIdentity(m * XCTUnwrap(m.inverted()), accuracy: 1e-9)
            XCTAssertNil(ColorScience.Matrix3x3(m00: e[0], m01: e[1], m02: e[2], m10: e[0], m11: e[1], m12: e[2], m20: e[6], m21: e[7], m22: e[8]).inverted())
        }
    }

    // MARK: - LightPlan

    func testAPlanStaysInRangeForAnyInput() {
        var r = Rand(12)
        let start = Schedule.plan(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil)
        var red = 0
        for i in 0 ..< 3000 {
            let state = Schedule.state(elapsed: r.number(0 ... start.awakeMinutes), plan: start, curve: r.pick(NightStrength.allCases).curve)
            let trueColor = r.chance(0.15), darkroom = r.chance(0.3), kept = r.chance(0.2)
            let plan = LightPlan.make(
                state: state, lux: r.chance(0.2) ? nil : r.hostile(0 ... 2000),
                context: r.chance(0.6) ? .none : r.pick([.cameraSafe, .cinema(appName: "IINA")]),
                hold: r.chance(0.5) ? nil : LightHold(
                    kelvin: r.chance(0.3) ? nil : r.number(500 ... 9000), dim: r.chance(0.3) ? nil : r.number(-0.5 ... 1.5), phase: state.phase
                ),
                darkroom: darkroom, trueColor: trueColor, displays: [1: kept ? .trueColor : .schedule, 2: .warmth(r.number(500 ... 9000))]
            )
            for t in [plan.base] + plan.displays.values {
                XCTAssertTrue(t.kelvin.isFinite && (1200 ... 8000).contains(t.kelvin), "kelvin \(t.kelvin), case \(i)")
                XCTAssertTrue(t.dim.isFinite && (0.1 ... 1).contains(t.dim), "dim \(t.dim), case \(i)")
                if DisplayEngine.isNeutral(t) {
                    XCTAssertEqual(t.darkroomMix, 0, "without a tint there is nothing to turn red, case \(i)")
                } else {
                    XCTAssertEqual(t.darkroomMix, darkroom ? 1 : 0, "case \(i)")
                    red += darkroom ? 1 : 0
                }
            }
            if trueColor { XCTAssertEqual(plan, LightPlan(displays: [1: .neutral, 2: .neutral]), "case \(i)") }
            if kept { XCTAssertEqual(plan.displays[1], .neutral, "case \(i)") }
        }
        XCTAssertGreaterThan(red, 400, "the generator has to reach darkroom")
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

    func testRebaseTakesARealDragAsTheNewBaseline() throws {
        var r = Rand(39)
        var reproduced = 0
        for _ in 0 ..< 3000 {
            var state = UserBrightnessRebase(baseline: r.number(0 ... 1))
            let dim = r.number(0.05 ... 1)
            state.recordWrite(state.step(requestedDim: dim, observedHardware: nil).hardwareBrightness)
            let before = try XCTUnwrap(state.lastWrittenHardware), drag = r.unit()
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

    // MARK: - Displays

    private func layout(_ r: inout Rand) -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var x = 0.0
        return (1 ... r.int(1 ... 4)).map { id in
            let width = Double(r.int(400 ... 3000))
            defer { x += width }
            return (id: CGDirectDisplayID(id), bounds: CGRect(x: x, y: Double(r.int(-300 ... 300)), width: width, height: Double(r.int(600 ... 1600))))
        }
    }

    func testWindowsBypassExactlyTheDisplaysThatHoldAQuarterOrTheLargestShare() throws {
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
                let largest = try XCTUnwrap(shares.map(\.1).max())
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

    func testAWindowSplitIntoSliversKeepsOnlyTheLargestAndEmptyRectsKeepNothing() throws {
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
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: [window], displayBounds: displays), try [CGDirectDisplayID(XCTUnwrap(widths.firstIndex(of: 220)) + 1)])
            let empty = [CGRect.zero, CGRect(x: 10, y: 10, width: 0, height: 50), CGRect(x: 10, y: 10, width: 50, height: 0), CGRect.null, CGRect(x: -5000, y: 0, width: 100, height: 100)]
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: empty, displayBounds: displays), [])
            XCTAssertEqual(DisplayManager.intersectingDisplayIDs(windowRects: [window], displayBounds: []), [])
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

    /// This used to be true on any Mac with an external monitor: the first I2C channel in the list stood in for a match.
    func testADisplayWithoutABrightnessSliderIsNeverControlledOverDDC() {
        let nobody: CGDirectDisplayID = 9999
        XCTAssertFalse(SystemBacklight().isAvailable(on: nobody))
        XCTAssertFalse(HardwareBrightnessController.shared.supportsHardwareControl(for: nobody))
    }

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
    /// NaN goes through `min` and `max`, and the gains made from it were all 0.
    func testAColorTemperatureThatIsNoNumberIsDaylightAndNotABlackScreen() {
        let white = RGBGains(r: 1, g: 1, b: 1)
        for kelvin in [Double.nan, .signalingNaN, .infinity, -.infinity] {
            for p in [DisplayPrimaries.displayP3, .sRGB] {
                XCTAssertEqual(ColorScience.bradfordGains(kelvin: kelvin, primaries: p), white)
                XCTAssertEqual(ColorScience.lutGains(kelvin: kelvin, dim: 1, primaries: p), white)
            }
            let got = ColorScience.planckianChromaticity(kelvin: kelvin), want = ColorScience.planckianChromaticity(kelvin: 6500)
            XCTAssertEqual(got.x, want.x); XCTAssertEqual(got.y, want.y)
            XCTAssertTrue(DisplayEngine.isNeutral(DisplayEngine.Target(kelvin: kelvin, dim: 1)))
        }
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

    private func makeModel(isLicensed: Bool = true, prepare: (AppModel) -> Void = { _ in }) -> AppModel {
        let suite = "EmberAppRegression.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        defaults.set(0.0, forKey: "locationLatitude")
        defaults.set(Double(TimeZone.current.secondsFromGMT(for: at(12))) / 240, forKey: "locationLongitude")
        let model = AppModel(defaults: defaults, licenseLocked: !isLicensed, clock: { [unowned self] in self.time })
        model.frontmostApp = { nil }
        model.displayManager.setDisplaysForTesting([ManagedDisplay(
            id: 1, uuid: "uuid-1", name: "Display 1", isBuiltIn: false, profileName: "sRGB", supportsHardwareBrightness: false,
            primaries: .sRGB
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
        XCTAssertNotEqual(after, before); XCTAssertEqual(after.panel, before.panel)
        after.frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        XCTAssertNotEqual(after.panel, before.panel)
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
        for (isLicensed, isOn, expected) in [(true, true, ["Night light"]), (false, true, []), (true, false, [])] {
            var notes: [HUDMessage] = []
            let model = makeModel(isLicensed: isLicensed) { $0.enabled = isOn; $0.showNote = { note, _ in notes.append(note) } }
            model.wireSubsystems()
            model.hotkeys.onAction?(.toggleNightNow)
            XCTAssertEqual(notes.map(\.title), expected); XCTAssertEqual(model.nightUntil != nil, !expected.isEmpty)
            model.suspendDisplays()
        }
    }

    func testNotesWriteKelvinLikeTheRestOfTheApp() {
        var notes: [HUDMessage] = []
        let model = makeModel { $0.showNote = { note, _ in notes.append(note) } }
        tick(model, at: at(23, 30))
        model.nudgeWarmth(deltaKelvin: -200); model.nudgeWarmth(deltaKelvin: 600); model.nudgeWarmth(deltaKelvin: -400)
        model.curve.use(.deep)
        model.darkroomEnabled = true
        model.toggleDarkroom()
        func kelvin(_ value: Int) -> String { "\(value.formatted()) K" }
        XCTAssertEqual(notes.map(\.title), [kelvin(1600), kelvin(2200), kelvin(1800), "Darkroom off"])
        XCTAssertEqual(notes.map(\.subtitle), Array(repeating: "Until 7:00 AM", count: 3) + [kelvin(1800)])
        model.suspendDisplays()
    }
}
