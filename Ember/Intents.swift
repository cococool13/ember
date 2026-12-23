import AppIntents
import AppKit

// Shortcuts, Spotlight, and automations. Each intent acts on the running
// Ember; the system launches Ember first when it is not running.

struct PauseEmberIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Ember"
    static let description = IntentDescription("True color on every screen for a while, then Ember eases back in.")

    @Parameter(title: "Hours", default: 1, inclusiveRange: (0.25, 12))
    var hours: Double

    static var parameterSummary: some ParameterSummary {
        Summary("Pause Ember for \(\.$hours) hours")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().pause(hours: hours)
        return .result()
    }
}

struct ResumeEmberIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Ember"
    static let description = IntentDescription("End a pause and return to the light for this time of day.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().resume()
        return .result()
    }
}

struct SetEmberIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Ember On or Off"
    static let description = IntentDescription("Off leaves the screen unmodified until you turn Ember back on.")

    @Parameter(title: "On", default: true)
    var on: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Turn Ember \(\.$on)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().enabled = on
        return .result()
    }
}

struct SetNightLightIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Ember Night Light"
    static let description = IntentDescription("How warm and dim the screen goes at night.")

    @Parameter(title: "Night light", default: .standard)
    var strength: NightStrength

    static var parameterSummary: some ParameterSummary {
        Summary("Set Ember night light to \(\.$strength)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().strength = strength
        return .result()
    }
}

extension NightStrength: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Night Light"
    static let caseDisplayRepresentations: [NightStrength: DisplayRepresentation] = [
        .gentle: DisplayRepresentation(title: "Gentle", subtitle: "Warm, still easy to read"),
        .standard: DisplayRepresentation(title: "Standard", subtitle: "Warm and dim"),
        .deep: DisplayRepresentation(title: "Deep", subtitle: "Very warm, very dim"),
    ]
}

struct NightNowIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Ember Night Light Now"
    static let description = IntentDescription("Switch to night light now and hold it until your next wake time.")

    @MainActor
    func perform() async throws -> some IntentResult {
        guard try AppModel.running().nightNow() else { throw EmberIntentError.nightUnavailable }
        return .result()
    }
}

struct ToggleDarkroomIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Ember Darkroom Mode"
    static let description = IntentDescription("Switch between pure-red Darkroom mode and your scheduled light.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().toggleDarkroom()
        return .result()
    }
}

/// A reading, not a stored object: Shortcuts can use each value on its own.
struct EmberReading: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Ember Reading"

    @Property(title: "Phase") var phase: String
    @Property(title: "Adjusting the Screen") var active: Bool
    @Property(title: "Kelvin") var kelvin: Int
    @Property(title: "Brightness") var dim: Double
    @Property(title: "Room Light (lux)") var roomLux: Double?

    init() {
        phase = ""
        active = false
        kelvin = 0
        dim = 0
        roomLux = nil
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(phase)", subtitle: "\(kelvin) K")
    }
}

struct GetEmberReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Ember Reading"
    static let description = IntentDescription("Current light and room light.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<EmberReading> {
        let model = try AppModel.running()
        func finite(_ value: Double?) -> Double? {
            value.flatMap { $0.isFinite ? $0 : nil }
        }
        // `let`: `@Property` setters write through a reference.
        let reading = EmberReading()
        reading.phase = model.state.phase.title
        reading.active = model.isActive
        // `Int(_:)` traps on NaN and infinity.
        reading.kelvin = Int(exactly: model.state.kelvin.rounded()) ?? 0
        reading.dim = finite(model.state.dim) ?? 1
        reading.roomLux = finite(model.ambientSensor.lux)
        return .result(value: reading)
    }
}

struct EmberShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PauseEmberIntent(),
            phrases: ["Pause \(.applicationName)", "True color with \(.applicationName)"],
            shortTitle: "Pause",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeEmberIntent(),
            phrases: ["Resume \(.applicationName)"],
            shortTitle: "Resume",
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: SetNightLightIntent(),
            phrases: ["Set \(.applicationName) night light", "Change \(.applicationName) night light"],
            shortTitle: "Night Light",
            systemImageName: "moon"
        )
        AppShortcut(
            intent: NightNowIntent(),
            phrases: ["Start night light in \(.applicationName)"],
            shortTitle: "Start Night",
            systemImageName: "moon.zzz"
        )
        AppShortcut(
            intent: ToggleDarkroomIntent(),
            phrases: ["Toggle darkroom in \(.applicationName)", "Darkroom mode in \(.applicationName)"],
            shortTitle: "Darkroom",
            systemImageName: "eye.slash"
        )
    }
}

enum EmberIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notRunning
    case nightUnavailable

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notRunning: "Ember is not running. Open Ember and try again."
        case .nightUnavailable: "Ember can't start Night Light. Open Ember to turn it on, finish setup, or click Activate."
        }
    }
}
