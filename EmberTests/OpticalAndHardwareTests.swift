import CoreGraphics
@testable import Ember
import Foundation
import XCTest

final class OpticalAndHardwareTests: XCTestCase {
    // MARK: - Planckian Locus

    func testPlanckianChromaticitySanity() {
        let candle = ColorScience.planckianChromaticity(kelvin: 1800)
        XCTAssertEqual(candle.x, 0.549, accuracy: 0.01)
        XCTAssertEqual(candle.y, 0.408, accuracy: 0.01)

        let tungsten = ColorScience.planckianChromaticity(kelvin: 2700)
        XCTAssertEqual(tungsten.x, 0.460, accuracy: 0.01)
        XCTAssertEqual(tungsten.y, 0.411, accuracy: 0.01)

        let daylight = ColorScience.planckianChromaticity(kelvin: 6500)
        XCTAssertEqual(daylight.x, 0.3135, accuracy: 0.005)
        XCTAssertEqual(daylight.y, 0.3236, accuracy: 0.008)

        // Cooler temperatures shift chromaticity toward lower x (bluer).
        XCTAssertGreaterThan(candle.x, tungsten.x)
        XCTAssertGreaterThan(tungsten.x, daylight.x)
    }

    func testPlanckianChromaticityBoundsAreValid() {
        let low = ColorScience.planckianChromaticity(kelvin: 1000)
        let high = ColorScience.planckianChromaticity(kelvin: 25000)
        XCTAssertGreaterThan(low.x, 0.60)
        XCTAssertLessThan(high.x, 0.27)
        XCTAssertGreaterThan(high.x, 0.20)
        XCTAssertGreaterThan(high.y, 0.20)
    }

    // MARK: - Bradford Chromatic Adaptation

    func testBradfordGainsDaylightIsIdentity() {
        for primaries in [DisplayPrimaries.sRGB, DisplayPrimaries.displayP3] {
            let gains = ColorScience.bradfordGains(kelvin: 6500, primaries: primaries)
            XCTAssertEqual(gains.r, 1.0, accuracy: 0.01)
            XCTAssertEqual(gains.g, 1.0, accuracy: 0.01)
            XCTAssertEqual(gains.b, 1.0, accuracy: 0.01)
        }
    }

    func testBradfordGainsWarmerTemperaturesDecreaseBlueMonotonically() {
        let kelvins = [6500.0, 5000.0, 4000.0, 3200.0, 2700.0, 2200.0, 1800.0]
        for primaries in [DisplayPrimaries.sRGB, DisplayPrimaries.displayP3] {
            var previousBlueRatio = Double.infinity
            for kelvin in kelvins {
                let gains = ColorScience.bradfordGains(kelvin: kelvin, primaries: primaries)
                XCTAssertGreaterThan(gains.r, 0)
                XCTAssertLessThanOrEqual(max(gains.r, max(gains.g, gains.b)), 1.0001)
                XCTAssertGreaterThanOrEqual(min(gains.r, min(gains.g, gains.b)), 0.0)

                let blueRatio = gains.b / gains.r
                XCTAssertLessThan(
                    blueRatio,
                    previousBlueRatio,
                    "Blue/red ratio should decrease monotonically as temperature drops (kelvin: \(kelvin))"
                )
                previousBlueRatio = blueRatio
            }
        }
    }

    func testBradfordGainsDifferBetweenP3AndSRGB() {
        let srgb = ColorScience.bradfordGains(kelvin: 2700, primaries: .sRGB)
        let p3 = ColorScience.bradfordGains(kelvin: 2700, primaries: .displayP3)

        let delta = abs(srgb.g - p3.g) + abs(srgb.b - p3.b)
        XCTAssertGreaterThan(delta, 0.01, "Display P3 and sRGB primaries should yield distinct adapted gains")
    }

    // MARK: - Darkroom & Unified Channel Gains

    func testDarkroomGainsIsolateRedChannel() {
        let mid = ColorScience.darkroomGains(dim: 0.6)
        XCTAssertEqual(mid.r, 0.6, accuracy: 1e-9)
        XCTAssertEqual(mid.g, 0.0, accuracy: 1e-9)
        XCTAssertEqual(mid.b, 0.0, accuracy: 1e-9)

        XCTAssertEqual(ColorScience.darkroomGains(dim: -0.5), RGBGains(r: 0, g: 0, b: 0))
        XCTAssertEqual(ColorScience.darkroomGains(dim: 1.5), RGBGains(r: 1, g: 0, b: 0))
    }

    func testTableGainsEncodeTheLinearOnesAndDarkroomIsPureRed() {
        XCTAssertEqual(ColorScience.lutGains(kelvin: 2700, dim: 0.5, darkroomMix: 1, primaries: .displayP3), RGBGains(r: 0.5, g: 0, b: 0))
        let table = ColorScience.lutGains(kelvin: 2700, dim: 0.8, primaries: .displayP3)
        let linear = ColorScience.bradfordGains(kelvin: 2700, primaries: .displayP3)
        for (got, want) in [(table.r, linear.r), (table.g, linear.g), (table.b, linear.b)] {
            XCTAssertEqual(pow(got / 0.8, 2.2), want, accuracy: 1e-9)
        }
    }

    // MARK: - HardwareDimSplit

    func testHardwareDimSplitFullBrightnessKeepsBaselineAndFullSoftware() {
        let result = HardwareDimSplit.split(requestedDim: 1.0, baselineBrightness: 0.75, hardwareFloor: 0.08)
        XCTAssertEqual(result.hardwareBrightness, 0.75, accuracy: 1e-9)
        XCTAssertEqual(result.softwareDim, 1.0, accuracy: 1e-9)
    }

    func testHardwareDimSplitMidDimUsesHardwareFirst() {
        let result = HardwareDimSplit.split(requestedDim: 0.5, baselineBrightness: 0.80, hardwareFloor: 0.08)
        XCTAssertEqual(result.hardwareBrightness, 0.40, accuracy: 1e-9)
        XCTAssertEqual(result.softwareDim, 1.0, accuracy: 1e-9)
    }

    func testHardwareDimSplitDeepDimHitsFloorAndTransitionsToSoftware() {
        let atFloor = HardwareDimSplit.split(requestedDim: 0.10, baselineBrightness: 0.80, hardwareFloor: 0.08)
        XCTAssertEqual(atFloor.hardwareBrightness, 0.08, accuracy: 1e-9)
        XCTAssertEqual(atFloor.softwareDim, 1.0, accuracy: 1e-9)

        let subZero = HardwareDimSplit.split(requestedDim: 0.05, baselineBrightness: 0.80, hardwareFloor: 0.08)
        XCTAssertEqual(subZero.hardwareBrightness, 0.08, accuracy: 1e-9)
        XCTAssertEqual(subZero.softwareDim, 0.5, accuracy: 1e-9)
        XCTAssertEqual(subZero.hardwareBrightness * subZero.softwareDim, 0.80 * 0.05, accuracy: 1e-9)
    }

    func testHardwareDimSplitNeverRaisesAboveLowBaseline() {
        let result = HardwareDimSplit.split(requestedDim: 0.5, baselineBrightness: 0.04, hardwareFloor: 0.08)
        XCTAssertEqual(result.hardwareBrightness, 0.04, accuracy: 1e-9)
        XCTAssertEqual(result.softwareDim, 0.5, accuracy: 1e-9)
    }

    func testHardwareControllerDisabledUnderTests() {
        XCTAssertFalse(HardwareBrightnessController.shared.supportsHardwareControl(for: CGMainDisplayID()))
        XCTAssertEqual(HardwareBrightnessController.shared.applyDim(0.6, for: CGMainDisplayID()), 0.6, accuracy: 1e-9)
    }
}
