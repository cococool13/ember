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

struct ToggleThermostatIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Ember Thermostat"
    static let description = IntentDescription("Start or stop adjusting warmth to what is on screen. Needs Screen Recording access.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().thermostatEnabled.toggle()
        return .result()
    }
}

struct ToggleApertureIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Ember Aperture Mode"
    static let description = IntentDescription("Keep color app windows in true color, or tint them with the rest of the screen.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().apertureModeEnabled.toggle()
        return .result()
    }
}

struct ToggleDawnBoostIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Ember Dawn Boost"
    static let description = IntentDescription("Turn the extra morning brightness on XDR displays on or off.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try AppModel.running().dawnBoostEnabled.toggle()
        return .result()
    }
}

struct BedtimeBreathIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Ember Candle Breath"
    static let description = IntentDescription("Dims the screen and brings it back three times, about 18 seconds.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try AppModel.running()
        guard model.isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            throw EmberIntentError.breathUnavailable
        }
        // Cycle 3 wires AppModel.breathe() into this command.
        model.handleCommand(.breath)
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
    @Property(title: "Light at the Eye (m-EDI, estimate)") var melanopicEDI: Double?
    @Property(title: "Melatonin Onset (estimate)") var dlmo: Date?
    @Property(title: "Room Light (lux)") var roomLux: Double?
    @Property(title: "Thermostat") var thermostat: Bool
    @Property(title: "Aperture Mode") var aperture: Bool
    @Property(title: "Dawn Boost") var dawnBoost: Bool

    init() {
        phase = ""
        active = false
        kelvin = 0
        dim = 0
        melanopicEDI = nil
        dlmo = nil
        roomLux = nil
        thermostat = false
        aperture = false
        dawnBoost = false
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(phase)", subtitle: "\(kelvin) K")
    }
}

struct GetEmberReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Ember Reading"
    static let description = IntentDescription("Current light, room light and body clock estimate.")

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
        reading.melanopicEDI = finite(model.retinalMelanopicEDI)
        if let hour = finite(model.circadianTwin.estimatedDLMOHour()),
           let minutes = Int(exactly: (hour * 60).rounded())
        {
            reading.dlmo = Calendar.current.date(bySettingHour: minutes / 60 % 24, minute: minutes % 60, second: 0, of: Date())
        }
        reading.roomLux = finite(model.ambientSensor.lux)
        reading.thermostat = model.thermostatEnabled
        reading.aperture = model.apertureModeEnabled
        reading.dawnBoost = model.dawnBoostEnabled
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
    case breathUnavailable

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notRunning: "Ember is not running. Open Ember and try again."
        case .nightUnavailable: "Ember can't start Night Light. Open Ember to turn it on, finish setup, or click Activate."
        case .breathUnavailable: "Ember can't play the breath while it is off or paused, over a color app, or with Reduce Motion on."
        }
    }
}
