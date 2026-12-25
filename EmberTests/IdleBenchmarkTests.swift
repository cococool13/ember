import AppKit
@testable import Ember
import XCTest

/// Opt-in: what Ember does in an hour with its panel hidden, by time of day and light in the room. One lux sample a second, the most
/// the sensor hands on. The lux traces are made up. No display writes, and Night Shift is never set.
@MainActor
final class IdleBenchmarkTests: XCTestCase {
    private var time = Date()

    func testAnHourInTheBackground() throws {
        guard ProcessInfo.processInfo.environment["EMBER_BENCHMARK"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_EMBER_BENCHMARK=1 for performance measurements")
        }
        for (phase, hour) in [("day", 13), ("evening", 21), ("night", 2)] {
            for room in Room.allCases {
                let runs = try (0 ..< 5).map { _ in try anHour(from: hour, in: room) }
                func median(_ value: (Hour) -> Double) -> Double { runs.map(value).sorted()[2] }
                let cpu = runs.map(\.cpu)
                let counts = "ticks=\(Int(median { Double($0.ticks) })) night_shift=\(Int(median { Double($0.nightShift) }))"
                    + " publishes=\(Int(median { Double($0.publishes) }))"
                print("EMBER_IDLE \(phase) \(room.rawValue) \(counts)", String(
                    format: "cpu_ms=%.1f min=%.1f max=%.1f off_plan=%.3f",
                    median(\.cpu), cpu.min() ?? 0, cpu.max() ?? 0, median(\.offPlan)
                ))
                fflush(stdout)
            }
        }
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        let client = NSClassFromString("CBBlueLightClient") as? NSObject.Type
        let costs = (0 ..< 5).map { _ in
            let start = cpuMilliseconds()
            for _ in 0 ..< 100 {
                autoreleasepool { _ = client?.init() }
            }
            return (cpuMilliseconds() - start) / 100
        }
        print(String(format: "EMBER_IDLE night-shift-client-init cpu_ms=%.3f", costs.sorted()[2]))
    }

    private struct Hour {
        var ticks = 0, nightShift = 0, publishes = 0
        var cpu = 0.0
        /// The furthest the light asked for was from the plan for that very second. Below 12 the eye sees no step.
        var offPlan = 0.0
    }

    private enum Room: String, CaseIterable {
        case noSensor, dim, steadyBright, noisyDaylight, lightSwitched

        func trace() -> [Double] {
            var seed: UInt64 = 42
            func noise(_ size: Double) -> Double {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return 1 + size * (Double(seed >> 11) / Double(1 << 53) * 2 - 1)
            }
            return (0 ..< 3600).map { second in
                switch self {
                case .noSensor: return .nan
                case .dim: return 15 * noise(0.03)
                case .steadyBright: return 1000 * noise(0.03)
                // Clouds come and go every few minutes.
                case .noisyDaylight: return (2000 + 1000 * sin(Double(second) / 40)) * noise(0.05)
                case .lightSwitched: return ((second / 600) % 2 == 0 ? 10 : 300) * noise(0.03)
                }
            }
        }
    }

    private func anHour(from hour: Int, in room: Room) throws -> Hour {
        let suite = "EmberIdleBenchmark"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "didShowSetup")
        defer { defaults.removePersistentDomain(forName: suite) }
        // Next year, or the model's timers would go off on their own.
        let calendar = Calendar.current
        let year = calendar.component(.year, from: Date()) + 1
        time = try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: 1, day: 15, hour: hour)))

        var result = Hour()
        let model = AppModel(defaults: defaults, licenseLocked: false, clock: { [unowned self] in self.time })
        model.displayManager.setDisplaysForTesting([ManagedDisplay(
            id: 1, uuid: "1", name: "1", isBuiltIn: true, profileName: "sRGB", supportsHardwareBrightness: false, primaries: .sRGB
        )])
        model.writeFrame = { _, _ in }
        model.skipsDisplays = false
        model.wireSubsystems()
        let status = StatusItem(model: model)
        XCTAssertTrue(status.open())
        status.closeImmediately()
        let trace = room.trace()
        model.ambientSensor.ingestSample(trace[0])
        model.tick()
        pump(2.5)
        model.tick()
        pump(0.1)
        model.frontmostApp = { result.ticks += 1; return nil }
        // What `NightShift.disable()` costs before it sets anything.
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        let client = NSClassFromString("CBBlueLightClient") as? NSObject.Type
        model.stopOtherTints = {
            result.nightShift += 1
            autoreleasepool { _ = client?.init() }
            return false
        }
        let watch = model.ambientSensor.$lux.dropFirst().sink { _ in result.publishes += 1 }
        defer { watch.cancel() }

        for lux in trace {
            let start = cpuMilliseconds()
            autoreleasepool {
                time += 1
                if let timer = model.timer, timer.fireDate <= time {
                    timer.fire()
                }
                model.ambientSensor.ingestSample(lux)
                for _ in 0 ..< 4 {
                    _ = RunLoop.main.run(mode: .default, before: .distantPast)
                }
                if (model.fader.shownPerDisplay[1] ?? .neutral) != model.displayTargets[1] {
                    // A fade takes real time.
                    pump(1.9)
                }
            }
            result.cpu += cpuMilliseconds() - start
            let state = Schedule.state(
                now: time, wake: model.wake, bed: model.bed, sunrise: model.solar?.sunrise, sunset: model.solar?.sunset,
                strength: model.strength
            )
            let plan = LightPlan.make(
                state: state, lux: model.ambientSensor.lux, context: .none, kelvinOffset: 0, dimOffset: 0, darkroom: false,
                trueColor: false, displays: [1: false]
            )
            result.offPlan = max(result.offPlan, try XCTUnwrap(model.displayTargets[1]).distance(to: XCTUnwrap(plan.displays[1])))
        }
        return result
    }

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
    }

    /// Of the whole process, all threads.
    private func cpuMilliseconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1_000_000
    }
}
