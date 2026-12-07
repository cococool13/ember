import CoreGraphics
import XCTest
@testable import Ember

final class PhotonicsEngineTests: XCTestCase {

    // MARK: - 1. CIE S 026 Melanopic Science & Silent-Substitution Matrix

    func testMelanopicEDINormalizedAtD65() {
        // D65 white with Y = 100 lux must yield ~100 m-EDI lux by definition of CIE S 026.
        let d65 = ColorScience.Vector3(x: 95.047, y: 100.0, z: 108.883)
        let medi = MelanopicScience.melanopicEDIFromXYZ(d65)
        XCTAssertEqual(medi, 100.0, accuracy: 0.25)
    }

    func testMelanopicDERDecreasesMonotonicallyWithWarmth() {
        let temps = [6500.0, 5000.0, 4000.0, 3000.0, 2200.0, 1800.0, 1200.0]
        let ders = temps.map { MelanopicScience.melanopicDER(cct: $0) }
        for i in 1 ..< ders.count {
            XCTAssertLessThan(ders[i], ders[i - 1], "m-DER must decrease as Kelvin drops from \(temps[i - 1])K to \(temps[i])K")
        }
        XCTAssertEqual(ders.first ?? 0, 1.0, accuracy: 0.05)
        XCTAssertLessThan(ders.last ?? 1, 0.20)
    }

    func testDisplayPrimaryMelanopicWeightsSumToOne() {
        for primaries in [DisplayPrimaries.sRGB, DisplayPrimaries.displayP3] {
            let w = MelanopicScience.primaryMelanopicWeights(for: primaries)
            XCTAssertEqual(w.x + w.y + w.z, 1.0, accuracy: 1e-6)
            // Blue + Green carry the vast majority of 480 nm melanopic energy; Red is tiny.
            XCTAssertLessThan(w.x, 0.10)
            XCTAssertGreaterThan(w.z, 0.35)
        }
    }

    func testMetamericMatrixPreservesOffDiagonalContrastAndZeroesDarkroom() {
        let warm = MelanopicScience.metamericMatrix(kelvin: 1800, dim: 0.6, darkroom: false, primaries: .displayP3)
        XCTAssertGreaterThan(warm.m02, 0.01, "Silent-substitution should redirect blue contrast into red/green")
        XCTAssertGreaterThan(warm.m12, 0.01)
        XCTAssertLessThan(warm.m22, warm.m00)

        let darkroom = MelanopicScience.metamericMatrix(kelvin: 1800, dim: 0.7, darkroom: true, primaries: .displayP3)
        XCTAssertEqual(darkroom.m00, 0.7, accuracy: 1e-6)
        XCTAssertEqual(darkroom.m11, 0.0, accuracy: 1e-6)
        XCTAssertEqual(darkroom.m22, 0.0, accuracy: 1e-6)
        XCTAssertEqual(darkroom.m02, 0.0, accuracy: 1e-6)
    }

    // MARK: - 2. Closed-Loop Melanopic Photon Thermostat

    func testThermostatRelievesDarkIDEAndClampsWhiteDocument() {
        let baseNight = DisplayEngine.Target(kelvin: 2200, dim: 0.68)

        // Dark IDE emits very little m-EDI: thermostat should relax warmth so code stays crisp.
        let darkResult = MelanopicThermostat.regulate(
            baseTarget: baseNight,
            phase: .evening,
            strength: .standard,
            screenSample: .darkIDE,
            primaries: .displayP3,
            displayNits: 350,
            roomSample: AmbientSpectralSample.from(lux: 15, cctKelvin: 2700)
        )
        XCTAssertTrue(darkResult.darkContentReliefActive)
        XCTAssertFalse(darkResult.glareClampActive)
        XCTAssertGreaterThan(darkResult.target.kelvin, baseNight.kelvin)
        XCTAssertLessThanOrEqual(darkResult.estimatedScreenMEDI, darkResult.ceilingMEDI)

        // Full-screen white Google Doc blasts high m-EDI: thermostat must clamp it under ceiling.
        let whiteResult = MelanopicThermostat.regulate(
            baseTarget: baseNight,
            phase: .evening,
            strength: .standard,
            screenSample: .whiteDocument,
            primaries: .displayP3,
            displayNits: 400,
            roomSample: AmbientSpectralSample.from(lux: 15, cctKelvin: 2700)
        )
        XCTAssertTrue(whiteResult.glareClampActive)
        XCTAssertFalse(whiteResult.darkContentReliefActive)
        XCTAssertLessThan(whiteResult.target.dim, baseNight.dim)
        XCTAssertLessThan(whiteResult.target.kelvin, baseNight.kelvin)
    }

    func testScreenBGRAPixelSummarizerSeparatesDarkAndWhiteFrames() {
        let w = 32, h = 18
        let darkBuf = [UInt8](repeating: 20, count: w * h * 4)
        let whiteBuf = [UInt8](repeating: 245, count: w * h * 4)

        let darkSample = darkBuf.withUnsafeBufferPointer {
            ScreenPhotonSampler.summarizeBGRA(bytes: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4)
        }
        let whiteSample = whiteBuf.withUnsafeBufferPointer {
            ScreenPhotonSampler.summarizeBGRA(bytes: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4)
        }

        XCTAssertLessThan(darkSample.brightPixelFraction, 0.01)
        XCTAssertLessThan(darkSample.meanLinearB, 0.02)
        XCTAssertGreaterThan(whiteSample.brightPixelFraction, 0.99)
        XCTAssertGreaterThan(whiteSample.meanLinearB, 0.85)
    }

    // MARK: - 3. Forger-Jewett-Kronauer 365-Day Property Test

    func testCircadianTwin365DayDeterministicSimulationInvariants() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = cal.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 7, minute: 0))!
        var twin = CircadianTwinState.entrained(at: start, wakeHour: 7.0)

        // Simulate 365 full days (8,760 hourly steps) under realistic diurnal light exposure.
        for hour in 0 ..< (365 * 24) {
            let hourOfDay = (7 + hour) % 24
            let lux: Double
            if hourOfDay >= 7 && hourOfDay < 19 {
                lux = 500.0 // Bright day
            } else if hourOfDay >= 19 && hourOfDay < 23 {
                lux = 8.0 // Ember-shielded evening
            } else {
                lux = 0.0 // Sleep dark
            }
            twin = CircadianTwin.step(state: twin, melanopicLux: lux, durationHours: 1.0)

            // Hard invariants at EVERY hour of the 365-day run:
            XCTAssertTrue(twin.x.isFinite && twin.xc.isFinite && twin.n.isFinite)
            let radius = hypot(twin.x, twin.xc)
            XCTAssertGreaterThan(radius, 0.4, "Oscillator collapsed at hour \(hour)")
            XCTAssertLessThan(radius, 2.2, "Oscillator diverged at hour \(hour)")
            XCTAssertGreaterThanOrEqual(twin.n, 0.0)
            XCTAssertLessThanOrEqual(twin.n, 1.0)
        }

        // After 1 year of diurnal entrainment, DLMO must remain in a physiologically valid evening window.
        let dlmo = twin.estimatedDLMOHour(calendar: cal)
        XCTAssertTrue(dlmo >= 18.0 || dlmo <= 2.0, "Expected evening DLMO after 365d entrainment, got \(dlmo)")
    }

    func testMorningDawnBoostActivatesOnlyInDimMorningWithEDRHeadroom() {
        let now = Date()
        let morningTwin = CircadianTwinState(x: -0.7, xc: 0.7, n: 0.0, timestamp: now) // ~3h post-CBTmin (phaseAdvance)
        XCTAssertEqual(morningTwin.prcZone, .phaseAdvance)

        let boost = CircadianTwin.morningDawnBoostIntensity(
            twin: morningTwin,
            phase: .morning,
            roomMEDI: 25.0,
            edrHeadroom: 2.5,
            enabled: true
        )
        XCTAssertGreaterThan(boost, 0.5)

        // Bright sunlit room (>250 m-EDI) needs zero artificial boost.
        let sunlit = CircadianTwin.morningDawnBoostIntensity(
            twin: morningTwin,
            phase: .morning,
            roomMEDI: 400.0,
            edrHeadroom: 2.5,
            enabled: true
        )
        XCTAssertEqual(sunlit, 0.0, accuracy: 1e-6)

        // SDR-only display (headroom <= 1.05) yields zero EDR boost.
        let sdr = CircadianTwin.morningDawnBoostIntensity(
            twin: morningTwin,
            phase: .morning,
            roomMEDI: 10.0,
            edrHeadroom: 1.0,
            enabled: true
        )
        XCTAssertEqual(sdr, 0.0, accuracy: 1e-6)

        // Emission values stay bounded & cyan-weighted.
        let rgb = DawnBoostMath.edrEmissionRGB(intensity: boost, maxHeadroom: 3.2)
        XCTAssertGreaterThan(rgb.b, 1.0)
        XCTAssertGreaterThan(rgb.b, rgb.r)
        XCTAssertLessThanOrEqual(rgb.b, 2.45)
    }

    // MARK: - 4. True-Color Aperture Mask Geometry

    func testApertureMaskGeometryMapsQuartzWindowToLocalHole() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        // Quartz top-left rect for a Figma window
        let figmaQuartz = CGRect(x: 200, y: 100, width: 1000, height: 800)
        let holes = ApertureMaskGeometry.localApertureRects(
            quartzWindowRects: [figmaQuartz],
            screenFrame: screenFrame,
            primaryScreenHeight: 1117
        )
        XCTAssertEqual(holes.count, 1)
        // AppKit y = primaryHeight - maxY = 1117 - 900 = 217
        XCTAssertEqual(holes[0].origin.x, 200, accuracy: 0.5)
        XCTAssertEqual(holes[0].origin.y, 217, accuracy: 0.5)
        XCTAssertEqual(holes[0].width, 1000, accuracy: 0.5)
        XCTAssertEqual(holes[0].height, 800, accuracy: 0.5)

        let path = ApertureMaskGeometry.buildMaskPath(bounds: screenFrame, apertures: holes)
        XCTAssertFalse(path.isEmpty)
    }

    // MARK: - 5. DisplayEngine Formula Fast-Path & PhotonKernel Throughput Benchmark

    func testLinearIdentityTableDetection() {
        let n = 256
        let linear = (0 ..< n).map { CGGammaValue(Float($0) / Float(n - 1)) }
        XCTAssertTrue(DisplayEngine.isLinearIdentityTable(linear, linear, linear))

        var curved = linear
        curved[128] = 0.65 // Non-linear ICC calibration curve must keep table path!
        XCTAssertFalse(DisplayEngine.isLinearIdentityTable(curved, linear, linear))
    }

    func testPhotonKernelPureReducerAndThroughput() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let nightDate = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 22, minute: 30))!
        let twin = CircadianTwinState.entrained(at: nightDate, wakeHour: 7.0)
        let inputs = PhotonKernelInputs(
            now: nightDate,
            calendar: cal,
            enabled: true,
            isPaused: false,
            peekingTrueColor: false,
            darkroomEnabled: false,
            bradfordEnabled: true,
            hardwareDimmingEnabled: true,
            thermostatEnabled: true,
            ambientFusionEnabled: true,
            dawnBoostEnabled: true,
            perDisplayBypassEnabled: true,
            colorAppActive: false,
            colorBypassDisplayID: nil,
            wake: ClockTime(hour: 7, minute: 0),
            bed: ClockTime(hour: 23, minute: 0),
            sunrise: nil,
            sunset: nil,
            strength: .standard,
            nightNowActive: false,
            contextOverride: .none,
            manualKelvinOffset: 0,
            manualDimOffset: 0,
            roomSample: AmbientSpectralSample.from(lux: 12, cctKelvin: 2700),
            twin: twin,
            edrHeadroom: 2.5,
            displays: [
                PhotonDisplayInput(
                    id: 1,
                    primaries: .displayP3,
                    override: DisplayProfileOverride(),
                    estimatedMaxNits: 400,
                    screenSample: .whiteDocument
                ),
                PhotonDisplayInput(
                    id: 2,
                    primaries: .sRGB,
                    override: DisplayProfileOverride(),
                    estimatedMaxNits: 350,
                    screenSample: .darkIDE
                ),
            ]
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        var lastPlan: PhotonPlan?
        for _ in 0 ..< 1000 {
            lastPlan = PhotonKernel.evaluate(inputs)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        // 1,000 full multi-display evaluations must finish well under 50 ms (<50 µs/eval).
        XCTAssertLessThan(elapsedMs, 50.0, "PhotonKernel.evaluate took \(elapsedMs) ms for 1,000 runs")
        guard let plan = lastPlan else { return XCTFail("Missing plan") }
        // Display 1 (white doc) should be clamped; Display 2 (dark IDE) should get dark-content relief!
        XCTAssertTrue(plan.displayPlans[1]?.glareClamped == true)
        XCTAssertTrue(plan.displayPlans[2]?.darkContentRelief == true)
        XCTAssertGreaterThan(plan.displayPlans[2]?.target.kelvin ?? 0, plan.displayPlans[1]?.target.kelvin ?? 9999)
    }

    func testCommandBridgeParsesNewPhotonicsCommands() {
        XCTAssertEqual(CommandBridge.parse(url: URL(string: "ember://thermostat?on=true")!), .setThermostat(true))
        XCTAssertEqual(CommandBridge.parse(url: URL(string: "ember://aperture?on=false")!), .setAperture(false))
        XCTAssertEqual(CommandBridge.parse(url: URL(string: "ember://dawn")!), .setDawnBoost(nil))
    }

    // MARK: - 6. C² 120 Hz Mode Transitions (Darkroom, Multi-Display & Mid-Flight Interruption)

    func testSmootherstepIsC2MonotonicAndSymmetric() {
        XCTAssertEqual(DisplayFader.smootherstep(0), 0, accuracy: 1e-9)
        XCTAssertEqual(DisplayFader.smootherstep(0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(DisplayFader.smootherstep(1), 1, accuracy: 1e-9)
        var prev = -1.0
        for i in 0 ... 100 {
            let v = DisplayFader.smootherstep(Double(i) / 100.0)
            XCTAssertGreaterThanOrEqual(v, prev)
            prev = v
        }
        // Near endpoints, slope is ~0 (zero jerk).
        XCTAssertLessThan(DisplayFader.smootherstep(0.02), 0.0001)
        XCTAssertGreaterThan(DisplayFader.smootherstep(0.98), 0.9999)
    }

    @MainActor
    func testDarkroomCrossFadeAndMidFlightInterruptionAreContinuous() {
        var recorded: [DisplayEngine.Target] = []
        let fader = DisplayFader(applyMultiDisplay: { target, _ in
            recorded.append(target)
        })
        let warm = DisplayEngine.Target(kelvin: 2200, dim: 0.7, darkroomMix: 0.0)
        let darkroom = DisplayEngine.Target(kelvin: 2200, dim: 0.7, darkroomMix: 1.0)
        fader.snap(warm)
        recorded.removeAll()

        // Switching to Darkroom must fade darkroomMix smoothly from 0 -> 1, not snap.
        fader.show(darkroom, style: .peek)
        let midDeadline = Date().addingTimeInterval(0.09)
        while Date() < midDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
        }
        let midCount = recorded.count
        XCTAssertGreaterThan(midCount, 2, "Darkroom toggle must produce multi-frame 120Hz cross-fade")
        if let midFrame = recorded.last {
            XCTAssertGreaterThan(midFrame.darkroomMix, 0.01)
            XCTAssertLessThan(midFrame.darkroomMix, 0.99)
            // Interrupt mid-flight back to neutral (Peek True Color): first frame must not jump!
            let beforeInterrupt = midFrame
            fader.show(.neutral, style: .peek)
            let endDeadline = Date().addingTimeInterval(0.35)
            while Date() < endDeadline {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
            }
            let firstAfter = recorded[midCount]
            XCTAssertLessThan(beforeInterrupt.distance(to: firstAfter), 80.0, "Mid-flight interruption must continue smoothly without snapping")
            XCTAssertEqual(recorded.last, .neutral)
        }
    }

    @MainActor
    func testMultiDisplayIndependentPerDisplayTransitions() {
        var frames: [[CGDirectDisplayID: DisplayEngine.Target]] = []
        let fader = DisplayFader(applyMultiDisplay: { _, perDisplay in
            if let perDisplay {
                frames.append(perDisplay)
            }
        })
        let startPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [
            1: DisplayEngine.Target(kelvin: 3200, dim: 0.8),
            2: DisplayEngine.Target(kelvin: 3200, dim: 0.8),
        ]
        fader.snap(DisplayEngine.Target(kelvin: 3200, dim: 0.8), perDisplay: startPerDisplay)
        frames.removeAll()

        // Display 1 clamps white doc; Display 2 relaxes dark IDE.
        let destPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [
            1: DisplayEngine.Target(kelvin: 1700, dim: 0.45),
            2: DisplayEngine.Target(kelvin: 4400, dim: 0.90),
        ]
        fader.show(DisplayEngine.Target(kelvin: 2200, dim: 0.7), perDisplay: destPerDisplay, style: .peek)
        let deadline = Date().addingTimeInterval(0.36)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
        }
        XCTAssertGreaterThan(frames.count, 5)
        XCTAssertEqual(frames.last?[1], destPerDisplay[1])
        XCTAssertEqual(frames.last?[2], destPerDisplay[2])
        // Mid-fade frame must move Display 1 warmer and Display 2 cooler simultaneously.
        let mid = frames[frames.count / 2]
        XCTAssertLessThan(mid[1]?.kelvin ?? 9999, 3200)
        XCTAssertGreaterThan(mid[2]?.kelvin ?? 0, 3200)
    }
}
