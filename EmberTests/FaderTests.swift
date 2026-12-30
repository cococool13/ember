import CoreGraphics
@testable import Ember
import XCTest

final class FaderTests: XCTestCase {
    // MARK: - DisplayEngine Formula Fast-Path & PhotonKernel Throughput Benchmark

    func testLinearIdentityTableDetection() {
        let n = 256
        let linear = (0 ..< n).map { CGGammaValue(Float($0) / Float(n - 1)) }
        XCTAssertTrue(DisplayEngine.isLinearIdentityTable(linear, linear, linear))

        var curved = linear
        curved[128] = 0.65 // Non-linear ICC calibration curve must keep table path!
        XCTAssertFalse(DisplayEngine.isLinearIdentityTable(curved, linear, linear))
    }

    // MARK: - C² 120 Hz Mode Transitions (Darkroom, Multi-Display & Mid-Flight Interruption)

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
        fader.show(darkroom, seconds: DisplayEngine.TransitionStyle.peek.duration)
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
            fader.show(.neutral, seconds: DisplayEngine.TransitionStyle.peek.duration)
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

        let destPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [
            1: DisplayEngine.Target(kelvin: 1700, dim: 0.45),
            2: DisplayEngine.Target(kelvin: 4400, dim: 0.90),
        ]
        fader.show(DisplayEngine.Target(kelvin: 2200, dim: 0.7), perDisplay: destPerDisplay, seconds: DisplayEngine.TransitionStyle.peek.duration)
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
