import Foundation

enum EmberCommand: Equatable, Sendable {
    case pause(hours: Double)
    case pauseUntilMorning
    case resume
    case nightNow
    case endNightNow
    case setEnabled(Bool)
    case setStrength(NightStrength)
    case setDarkroom(Bool?)
    case setThermostat(Bool?)
    case setAperture(Bool?)
    case setDawnBoost(Bool?)
    case setLoupe(Bool?)
    case breath
    case setManual(kelvin: Double?, dim: Double?)
    case clearManual
    case status
}

/// Parses `ember://` deep-link commands for CLI/automation control and writes
/// atomic JSON status snapshots for external readers.
enum CommandBridge {
    struct StatusSnapshot: Codable, Equatable, Sendable {
        var enabled: Bool
        var active: Bool
        var phase: String
        var kelvin: Double
        var dim: Double
        var strength: String
        var darkroom: Bool
        var paused: Bool
        var cameraSafe: Bool
        var roomLux: Double?
        var roomCCT: Double? = nil
        var retinalMelanopicEDI: Double? = nil
        var estimatedDLMOHour: Double? = nil
        var dawnBoostIntensity: Double? = nil
        var writePath: String? = nil
        var updatedAt: Date
        // Added later, so all optional: older status files still decode.
        var screenAccess: Bool? = nil
        var thermostatEnabled: Bool? = nil
        var apertureEnabled: Bool? = nil
        var loupeEnabled: Bool? = nil
        var dawnBoostEnabled: Bool? = nil
        /// 0...1.
        var sleepPressure: Double? = nil
        /// 0...100.
        var morningLightScore: Int? = nil
        var eveningLightScore: Int? = nil
        var dlmoDriftMinutesPerDay: Double? = nil
        var prcZone: String? = nil
        /// 0...100.
        var melanopicCutPercent: Double? = nil
        var rodCutPercent: Double? = nil
        var displays: [Display]? = nil

        /// JSON has no NaN or infinity. An unusable reading is left out, and the
        /// two values every reader expects fall back to an unmodified screen.
        var sanitized: StatusSnapshot {
            var copy = self
            copy.kelvin = kelvin.isFinite ? kelvin : Schedule.dayKelvin
            copy.dim = dim.isFinite ? dim : Schedule.dayDim
            copy.roomLux = CommandBridge.finite(roomLux)
            copy.roomCCT = CommandBridge.finite(roomCCT)
            copy.retinalMelanopicEDI = CommandBridge.finite(retinalMelanopicEDI)
            copy.estimatedDLMOHour = CommandBridge.finite(estimatedDLMOHour)
            copy.dawnBoostIntensity = CommandBridge.finite(dawnBoostIntensity)
            copy.sleepPressure = CommandBridge.finite(sleepPressure)
            copy.dlmoDriftMinutesPerDay = CommandBridge.finite(dlmoDriftMinutesPerDay)
            copy.melanopicCutPercent = CommandBridge.finite(melanopicCutPercent)
            copy.rodCutPercent = CommandBridge.finite(rodCutPercent)
            copy.displays = displays?.map { display in
                var display = display
                display.kelvin = CommandBridge.finite(display.kelvin)
                display.dim = CommandBridge.finite(display.dim)
                display.screenMEDI = CommandBridge.finite(display.screenMEDI)
                return display
            }
            return copy
        }
    }

    struct Display: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var kelvin: Double?
        var dim: Double?
        var screenMEDI: Double?
        var pinnedTrueColor: Bool
        var glareClamped: Bool
        var darkContentRelief: Bool
    }

    private static func finite(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }

    static var statusFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Ember", isDirectory: true)
            .appendingPathComponent("status.json", isDirectory: false)
    }

    /// Parses an `ember://` command URL. Returns `nil` for unknown commands,
    /// malformed parameters, or `ember://activate` (handled by LicenseKit).
    static func parse(url: URL) -> EmberCommand? {
        guard url.scheme?.lowercased() == "ember",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        // Keep activation deep links owned by LicenseKit.
        if rawHost == "activate" {
            return nil
        }

        let query = Dictionary(
            (components.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )

        switch rawHost {
        case "pause":
            if let until = query["until"] {
                return until.lowercased() == "morning" ? .pauseUntilMorning : nil
            }
            if let hoursRaw = query["hours"] {
                // A week at most.
                guard let hours = Double(hoursRaw), hours.isFinite, hours > 0, hours <= 168 else {
                    return nil
                }
                return .pause(hours: hours)
            }
            return .pause(hours: 1)

        case "resume":
            return .resume

        case "night":
            guard let rawOn = query["on"] else {
                return .nightNow
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return enabled ? .nightNow : .endNightNow

        case "on":
            return .setEnabled(true)

        case "off":
            return .setEnabled(false)

        case "strength":
            guard let rawValue = query["value"]?.lowercased(),
                  let strength = NightStrength(rawValue: rawValue)
            else {
                return nil
            }
            return .setStrength(strength)

        case "darkroom":
            guard let rawOn = query["on"] else {
                return .setDarkroom(nil)
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return .setDarkroom(enabled)

        case "thermostat":
            guard let rawOn = query["on"] else {
                return .setThermostat(nil)
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return .setThermostat(enabled)

        case "aperture":
            guard let rawOn = query["on"] else {
                return .setAperture(nil)
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return .setAperture(enabled)

        case "dawn":
            guard let rawOn = query["on"] else {
                return .setDawnBoost(nil)
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return .setDawnBoost(enabled)

        case "loupe":
            guard let rawOn = query["on"] else {
                return .setLoupe(nil)
            }
            guard let enabled = parseBool(rawOn) else {
                return nil
            }
            return .setLoupe(enabled)

        case "breath":
            return .breath

        case "set":
            var kelvin: Double?
            if let rawKelvin = query["kelvin"] {
                guard let parsed = Double(rawKelvin), parsed.isFinite, parsed > 0 else {
                    return nil
                }
                kelvin = parsed
            }
            var dim: Double?
            if let rawDim = query["dim"] {
                guard let parsed = Double(rawDim), parsed.isFinite, parsed >= 0, parsed <= 1 else {
                    return nil
                }
                dim = parsed
            }
            guard kelvin != nil || dim != nil else {
                return nil
            }
            return .setManual(kelvin: kelvin, dim: dim)

        case "reset":
            return .clearManual

        case "status":
            return .status

        default:
            return nil
        }
    }

    private static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil
        {
            return true
        }
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-UITesting") {
                return true
            }
        #endif
        return ProcessInfo.processInfo.arguments.contains { $0.contains("xctest") }
    }()

    private static let statusWriteQueue = DispatchQueue(label: "com.cohen.ember.status", qos: .utility)

    static func writeStatus(_ snapshot: StatusSnapshot) {
        guard !isRunningTests else { return }
        let url = statusFileURL
        statusWriteQueue.async {
            try? writeStatus(snapshot, to: url)
        }
    }

    static func writeStatus(_ snapshot: StatusSnapshot, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot.sanitized)
        try data.write(to: url, options: .atomic)
    }

    static func readStatus(from url: URL = statusFileURL) throws -> StatusSnapshot {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(StatusSnapshot.self, from: data)
    }

    private static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes", "on":
            return true
        case "false", "0", "no", "off":
            return false
        default:
            return nil
        }
    }
}
