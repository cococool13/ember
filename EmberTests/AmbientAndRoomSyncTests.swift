@testable import Ember
import XCTest

@MainActor
final class AmbientAndRoomSyncTests: XCTestCase {
    // MARK: - RoomLightCondition

    func testRoomLightConditionBoundaries() {
        XCTAssertEqual(RoomLightCondition.from(lux: -5), .dark)
        XCTAssertEqual(RoomLightCondition.from(lux: 0), .dark)
        XCTAssertEqual(RoomLightCondition.from(lux: 14.99), .dark)
        XCTAssertEqual(RoomLightCondition.dark.title, "Dark room")

        XCTAssertEqual(RoomLightCondition.from(lux: 15), .dim)
        XCTAssertEqual(RoomLightCondition.from(lux: 50), .dim)
        XCTAssertEqual(RoomLightCondition.from(lux: 79.99), .dim)
        XCTAssertEqual(RoomLightCondition.dim.title, "Dim room")

        XCTAssertEqual(RoomLightCondition.from(lux: 80), .indoor)
        XCTAssertEqual(RoomLightCondition.from(lux: 200), .indoor)
        XCTAssertEqual(RoomLightCondition.from(lux: 349.99), .indoor)
        XCTAssertEqual(RoomLightCondition.indoor.title, "Indoor light")

        XCTAssertEqual(RoomLightCondition.from(lux: 350), .bright)
        XCTAssertEqual(RoomLightCondition.from(lux: 1200), .bright)
        XCTAssertEqual(RoomLightCondition.bright.title, "Bright room")
    }

    // MARK: - AmbientLightSensor EMA smoothing

    func testAmbientLightSensorIngestSampleEMASmoothing() {
        let sensor = AmbientLightSensor()
        XCTAssertNil(sensor.lux)
        XCTAssertNil(sensor.condition)

        // First sample initializes directly.
        sensor.ingestSample(100)
        XCTAssertEqual(sensor.lux ?? -1, 100, accuracy: 0.001)
        XCTAssertEqual(sensor.condition, .indoor)

        // Second sample blends with alpha = 0.25: 100 + 0.25 * (500 - 100) = 200.
        sensor.ingestSample(500)
        XCTAssertEqual(sensor.lux ?? -1, 200, accuracy: 0.001)
        XCTAssertEqual(sensor.condition, .indoor)

        // Third sample: 200 + 0.25 * (500 - 200) = 275.
        sensor.ingestSample(500)
        XCTAssertEqual(sensor.lux ?? -1, 275, accuracy: 0.001)

        // Continued bright samples cross into .bright (>= 350).
        sensor.ingestSample(800) // 275 + 0.25 * 525 = 406.25
        XCTAssertEqual(sensor.lux ?? -1, 406.25, accuracy: 0.001)
        XCTAssertEqual(sensor.condition, .bright)

        // Non-finite samples are ignored; negative samples clamp to 0.
        sensor.ingestSample(.nan)
        XCTAssertEqual(sensor.lux ?? -1, 406.25, accuracy: 0.001)

        sensor.ingestSample(-20) // 406.25 + 0.25 * (0 - 406.25) = 304.6875
        XCTAssertEqual(sensor.lux ?? -1, 304.6875, accuracy: 0.001)
        XCTAssertEqual(sensor.condition, .indoor)
    }

    func testAmbientLightSensorStartIsNoOpInTests() {
        let sensor = AmbientLightSensor()
        sensor.start()
        XCTAssertFalse(sensor.isAvailable)
        XCTAssertNil(sensor.lux)
        sensor.stop()
    }

    // MARK: - AmbientFusion

    func testAmbientFusionUnchangedWhenDisabledOrInDayAndMorning() {
        let evening = DisplayEngine.Target(kelvin: 2400, dim: 0.72)
        let day = DisplayEngine.Target(kelvin: 6500, dim: 1.0)
        let morning = DisplayEngine.Target(kelvin: 6700, dim: 0.92)

        XCTAssertEqual(AmbientFusion.adjust(target: evening, phase: .evening, lux: 900, enabled: false), evening)
        XCTAssertEqual(AmbientFusion.adjust(target: evening, phase: .night, lux: 2, enabled: false), evening)
        XCTAssertEqual(AmbientFusion.adjust(target: day, phase: .day, lux: 5, enabled: true), day)
        XCTAssertEqual(AmbientFusion.adjust(target: day, phase: .day, lux: 1200, enabled: true), day)
        XCTAssertEqual(AmbientFusion.adjust(target: morning, phase: .morning, lux: 5, enabled: true), morning)
        XCTAssertEqual(AmbientFusion.adjust(target: morning, phase: .morning, lux: 1200, enabled: true), morning)
    }

    func testAmbientFusionBrightCafeInEveningLiftsWarmthAndDim() {
        let base = DisplayEngine.Target(kelvin: 2400, dim: 0.72)

        let midBright = AmbientFusion.adjust(target: base, phase: .evening, lux: 300, enabled: true)
        XCTAssertGreaterThan(midBright.kelvin, base.kelvin)
        XCTAssertLessThan(midBright.kelvin, 4500)
        XCTAssertGreaterThan(midBright.dim, base.dim)

        let sunlitCafe = AmbientFusion.adjust(target: base, phase: .evening, lux: 900, enabled: true)
        let expectedMaxKelvin = Schedule.blendKelvin(base.kelvin, 4500, 0.45)
        XCTAssertEqual(sunlitCafe.kelvin, expectedMaxKelvin, accuracy: 0.5)
        XCTAssertEqual(sunlitCafe.dim, min(0.95, base.dim + 0.18), accuracy: 0.001)
        XCTAssertGreaterThan(sunlitCafe.kelvin, midBright.kelvin)
        XCTAssertGreaterThan(sunlitCafe.dim, midBright.dim)

        // Dim lift caps at 0.95.
        let highDimBase = DisplayEngine.Target(kelvin: 2700, dim: 0.85)
        let capped = AmbientFusion.adjust(target: highDimBase, phase: .evening, lux: 1000, enabled: true)
        XCTAssertEqual(capped.dim, 0.95, accuracy: 0.001)
    }

    func testAmbientFusionDarkRoomDeepensDimWithoutDroppingBelowFloor() {
        let night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)

        let dimRoom = AmbientFusion.adjust(target: night, phase: .night, lux: 20, enabled: true)
        XCTAssertEqual(dimRoom.kelvin, night.kelvin, accuracy: 0.001)
        XCTAssertLessThan(dimRoom.dim, night.dim)
        XCTAssertGreaterThan(dimRoom.dim, night.dim * 0.85)

        let pitchBlack = AmbientFusion.adjust(target: night, phase: .night, lux: 0, enabled: true)
        XCTAssertEqual(pitchBlack.kelvin, night.kelvin, accuracy: 0.001)
        XCTAssertEqual(pitchBlack.dim, night.dim * 0.85, accuracy: 0.001)

        // Floor of 0.30 is respected even on very dim targets.
        let veryDim = DisplayEngine.Target(kelvin: 1600, dim: 0.32)
        let floored = AmbientFusion.adjust(target: veryDim, phase: .night, lux: 0, enabled: true)
        XCTAssertEqual(floored.dim, 0.30, accuracy: 0.001)
    }

    func testAmbientFusionIsSmoothAndMonotonicAcrossLux() {
        let base = DisplayEngine.Target(kelvin: 2200, dim: 0.65)
        var previous = AmbientFusion.adjust(target: base, phase: .evening, lux: 0, enabled: true)
        for step in stride(from: 5.0, through: 1000.0, by: 5.0) {
            let current = AmbientFusion.adjust(target: base, phase: .evening, lux: step, enabled: true)
            XCTAssertGreaterThanOrEqual(current.kelvin, previous.kelvin - 1e-9)
            XCTAssertGreaterThanOrEqual(current.dim, previous.dim - 1e-9)
            XCTAssertLessThan(current.kelvin - previous.kelvin, 40, "No abrupt kelvin jump at \(step) lux")
            XCTAssertLessThan(current.dim - previous.dim, 0.03, "No abrupt dim jump at \(step) lux")
            previous = current
        }
    }

    // MARK: - RoomLightCommand

    func testRoomLightCommandMiredClampingAndBrightness() {
        let cool = RoomLightCommand(kelvin: 10000, dim: 1.0, phase: .day, darkroom: false)
        XCTAssertEqual(cool.mired, 153)
        XCTAssertEqual(cool.hueBrightness, 254)

        let warm = RoomLightCommand(kelvin: 1500, dim: 0.0, phase: .night, darkroom: false)
        XCTAssertEqual(warm.mired, 500)
        XCTAssertEqual(warm.hueBrightness, 1)

        let mid = RoomLightCommand(kelvin: 2500, dim: 0.5, phase: .evening, darkroom: false)
        XCTAssertEqual(mid.mired, 400)
        XCTAssertEqual(mid.hueBrightness, 127)
    }

    func testRoomLightCommandPayloads() {
        let command = RoomLightCommand(kelvin: 2500, dim: 0.5, phase: .evening, darkroom: false)

        let hue = command.huePayload()
        XCTAssertEqual(hue["on"] as? Bool, true)
        XCTAssertEqual(hue["ct"] as? Int, 400)
        XCTAssertEqual(hue["bri"] as? Int, 127)
        XCTAssertEqual(hue["transitiontime"] as? Int, 4)

        let wled = command.wledPayload()
        XCTAssertEqual(wled["on"] as? Bool, true)
        XCTAssertEqual(wled["bri"] as? Int, 127)
        let expectedRGB = Temperature.rgb(kelvin: 2500)
        let segments = wled["seg"] as? [[String: Any]]
        let colors = segments?.first?["col"] as? [[Int]]
        XCTAssertEqual(colors?.first?.count, 3)
        XCTAssertEqual(colors?.first?[0], Int((expectedRGB.r * 255).rounded()))
        XCTAssertEqual(colors?.first?[1], Int((expectedRGB.g * 255).rounded()))
        XCTAssertEqual(colors?.first?[2], Int((expectedRGB.b * 255).rounded()))

        let darkroom = RoomLightCommand(kelvin: 1800, dim: 0.4, phase: .night, darkroom: true)
        XCTAssertEqual(darkroom.rgb255.r, 255)
        XCTAssertEqual(darkroom.rgb255.g, 0)
        XCTAssertEqual(darkroom.rgb255.b, 0)
        let darkWled = darkroom.wledPayload()
        let darkSegs = darkWled["seg"] as? [[String: Any]]
        let darkColors = darkSegs?.first?["col"] as? [[Int]]
        XCTAssertEqual(darkColors?.first, [255, 0, 0])

        let webhook = darkroom.webhookPayload()
        XCTAssertEqual(webhook["kelvin"] as? Int, 1800)
        XCTAssertEqual(webhook["mired"] as? Int, 500)
        XCTAssertEqual(webhook["dim"] as? Double ?? -1, 0.4, accuracy: 0.0001)
        XCTAssertEqual(webhook["phase"] as? String, "night")
        XCTAssertEqual(webhook["darkroom"] as? Bool, true)
    }

    // MARK: - RoomLightSync throttling & persistence

    func testRoomLightSyncShouldSendThrottleMath() {
        // First send always allowed.
        XCTAssertTrue(RoomLightSync.shouldSend(lastSent: nil, now: 10.0, minInterval: 0.125, immediate: false))

        // Within 0.125s window is throttled unless immediate.
        XCTAssertFalse(RoomLightSync.shouldSend(lastSent: 10.0, now: 10.05, minInterval: 0.125, immediate: false))
        XCTAssertFalse(RoomLightSync.shouldSend(lastSent: 10.0, now: 10.124, minInterval: 0.125, immediate: false))
        XCTAssertTrue(RoomLightSync.shouldSend(lastSent: 10.0, now: 10.05, minInterval: 0.125, immediate: true))

        // At or past 0.125s boundary is allowed.
        XCTAssertTrue(RoomLightSync.shouldSend(lastSent: 10.0, now: 10.125, minInterval: 0.125, immediate: false))
        XCTAssertTrue(RoomLightSync.shouldSend(lastSent: 10.0, now: 10.5, minInterval: 0.125, immediate: false))
    }

    func testRoomLightSyncEndpointPersistence() throws {
        let suiteName = "com.cohen.ember.tests.roomlight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sync = RoomLightSync(defaults: defaults)
        XCTAssertFalse(sync.enabled)
        XCTAssertTrue(sync.endpoints.isEmpty)

        sync.enabled = true
        let hue = RoomLightEndpoint(name: "Desk Lamp", kind: .hue, host: "192.168.1.50", groupID: "1")
        let wled = RoomLightEndpoint(name: "Monitor Strip", kind: .wled, host: "192.168.1.51")
        sync.addEndpoint(hue, token: "hue-test-user")
        sync.addEndpoint(wled)
        XCTAssertEqual(sync.endpoints.count, 2)

        sync.toggleEndpoint(id: hue.id)
        XCTAssertEqual(sync.endpoints.first(where: { $0.id == hue.id })?.enabled, false)

        // Reload from same UserDefaults and confirm state persisted.
        let reloaded = RoomLightSync(defaults: defaults)
        XCTAssertTrue(reloaded.enabled)
        XCTAssertEqual(reloaded.endpoints, sync.endpoints)
        XCTAssertEqual(reloaded.endpoints.first(where: { $0.id == hue.id })?.enabled, false)
        XCTAssertEqual(reloaded.endpoints.first(where: { $0.id == wled.id })?.enabled, true)

        reloaded.removeEndpoint(id: hue.id)
        XCTAssertEqual(reloaded.endpoints.count, 1)
        XCTAssertEqual(reloaded.endpoints.first?.id, wled.id)

        let reloadedAfterRemove = RoomLightSync(defaults: defaults)
        XCTAssertEqual(reloadedAfterRemove.endpoints.count, 1)
        XCTAssertEqual(reloadedAfterRemove.endpoints.first?.id, wled.id)
    }
}
