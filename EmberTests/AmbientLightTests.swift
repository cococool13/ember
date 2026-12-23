@testable import Ember
import XCTest

@MainActor
final class AmbientLightTests: XCTestCase {
    // MARK: - AmbientLightSensor EMA smoothing

    func testAmbientLightSensorIngestSampleEMASmoothing() {
        let sensor = AmbientLightSensor()
        XCTAssertNil(sensor.lux)

        // First sample initializes directly.
        sensor.ingestSample(100)
        XCTAssertEqual(sensor.lux ?? -1, 100, accuracy: 0.001)

        // Second sample blends with alpha = 0.25: 100 + 0.25 * (500 - 100) = 200.
        sensor.ingestSample(500)
        XCTAssertEqual(sensor.lux ?? -1, 200, accuracy: 0.001)

        // Third sample: 200 + 0.25 * (500 - 200) = 275.
        sensor.ingestSample(500)
        XCTAssertEqual(sensor.lux ?? -1, 275, accuracy: 0.001)

        // And on.
        sensor.ingestSample(800) // 275 + 0.25 * 525 = 406.25
        XCTAssertEqual(sensor.lux ?? -1, 406.25, accuracy: 0.001)

        // Non-finite samples are ignored; negative samples clamp to 0.
        sensor.ingestSample(.nan)
        XCTAssertEqual(sensor.lux ?? -1, 406.25, accuracy: 0.001)

        sensor.ingestSample(-20) // 406.25 + 0.25 * (0 - 406.25) = 304.6875
        XCTAssertEqual(sensor.lux ?? -1, 304.6875, accuracy: 0.001)
    }

    func testAmbientLightSensorStartIsNoOpInTests() {
        let sensor = AmbientLightSensor()
        sensor.start()
        XCTAssertNil(sensor.lux)
        sensor.stop()
    }

    // MARK: - AmbientFusion

    func testAmbientFusionUnchangedInDayAndMorning() {
        let day = DisplayEngine.Target(kelvin: 6500, dim: 1.0)
        let morning = DisplayEngine.Target(kelvin: 6700, dim: 0.92)

        XCTAssertEqual(AmbientFusion.adjust(target: day, phase: .day, lux: 5), day)
        XCTAssertEqual(AmbientFusion.adjust(target: day, phase: .day, lux: 1200), day)
        XCTAssertEqual(AmbientFusion.adjust(target: morning, phase: .morning, lux: 5), morning)
        XCTAssertEqual(AmbientFusion.adjust(target: morning, phase: .morning, lux: 1200), morning)
    }

    func testAmbientFusionBrightCafeInEveningLiftsWarmthAndDim() {
        let base = DisplayEngine.Target(kelvin: 2400, dim: 0.72)

        let midBright = AmbientFusion.adjust(target: base, phase: .evening, lux: 300)
        XCTAssertGreaterThan(midBright.kelvin, base.kelvin)
        XCTAssertLessThan(midBright.kelvin, 4500)
        XCTAssertGreaterThan(midBright.dim, base.dim)

        let sunlitCafe = AmbientFusion.adjust(target: base, phase: .evening, lux: 900)
        let expectedMaxKelvin = Schedule.blendKelvin(base.kelvin, 4500, 0.45)
        XCTAssertEqual(sunlitCafe.kelvin, expectedMaxKelvin, accuracy: 0.5)
        XCTAssertEqual(sunlitCafe.dim, min(0.95, base.dim + 0.18), accuracy: 0.001)
        XCTAssertGreaterThan(sunlitCafe.kelvin, midBright.kelvin)
        XCTAssertGreaterThan(sunlitCafe.dim, midBright.dim)

        // Dim lift caps at 0.95.
        let highDimBase = DisplayEngine.Target(kelvin: 2700, dim: 0.85)
        let capped = AmbientFusion.adjust(target: highDimBase, phase: .evening, lux: 1000)
        XCTAssertEqual(capped.dim, 0.95, accuracy: 0.001)
    }

    func testAmbientFusionDarkRoomDeepensDimWithoutDroppingBelowFloor() {
        let night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)

        let dimRoom = AmbientFusion.adjust(target: night, phase: .night, lux: 20)
        XCTAssertEqual(dimRoom.kelvin, night.kelvin, accuracy: 0.001)
        XCTAssertLessThan(dimRoom.dim, night.dim)
        XCTAssertGreaterThan(dimRoom.dim, night.dim * 0.85)

        let pitchBlack = AmbientFusion.adjust(target: night, phase: .night, lux: 0)
        XCTAssertEqual(pitchBlack.kelvin, night.kelvin, accuracy: 0.001)
        XCTAssertEqual(pitchBlack.dim, night.dim * 0.85, accuracy: 0.001)

        // Floor of 0.30 is respected even on very dim targets.
        let veryDim = DisplayEngine.Target(kelvin: 1600, dim: 0.32)
        let floored = AmbientFusion.adjust(target: veryDim, phase: .night, lux: 0)
        XCTAssertEqual(floored.dim, 0.30, accuracy: 0.001)
    }

    func testAmbientFusionIsSmoothAndMonotonicAcrossLux() {
        let base = DisplayEngine.Target(kelvin: 2200, dim: 0.65)
        var previous = AmbientFusion.adjust(target: base, phase: .evening, lux: 0)
        for step in stride(from: 5.0, through: 1000.0, by: 5.0) {
            let current = AmbientFusion.adjust(target: base, phase: .evening, lux: step)
            XCTAssertGreaterThanOrEqual(current.kelvin, previous.kelvin - 1e-9)
            XCTAssertGreaterThanOrEqual(current.dim, previous.dim - 1e-9)
            XCTAssertLessThan(current.kelvin - previous.kelvin, 40, "No abrupt kelvin jump at \(step) lux")
            XCTAssertLessThan(current.dim - previous.dim, 0.03, "No abrupt dim jump at \(step) lux")
            previous = current
        }
    }
}
