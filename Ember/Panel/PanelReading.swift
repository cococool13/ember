import SwiftUI

/// Everything the panel says and does. `ShadePanel` only draws it.
@MainActor
struct PanelReading: Equatable {
    enum Action: Equatable {
        case pause, resume, turnOn, endNight, setUp, activate

        var title: String {
            switch self {
            case .pause: return "Pause"
            case .resume: return "Resume"
            case .turnOn: return "Turn on"
            case .endNight: return "End night light"
            case .setUp: return "Finish setup"
            case .activate: return "Activate…"
            }
        }

        /// Nothing works before this is done, so it gets a button with words.
        var isStep: Bool { [.turnOn, .setUp, .activate].contains(self) }

        var symbol: String {
            switch self {
            case .pause: return "pause.fill"
            case .resume, .turnOn: return "play.fill"
            case .endNight: return "sunrise.fill"
            case .setUp, .activate: return "arrow.right"
            }
        }
    }

    var headline: String
    var detail: String
    /// What the main display shows.
    var kelvin: Double
    /// What it would show without the user's hold or pause.
    var scheduledKelvin: Double
    var isHeld = false
    /// The panel can't set the warmth, because the screen isn't Ember's right now.
    var isLocked = false
    var isDarkroom = false
    var action: Action

    var warmth: Double { Warmth.fraction(kelvin: kelvin) }
    var scheduledWarmth: Double { Warmth.fraction(kelvin: scheduledKelvin) }

    init(_ model: AppModel) {
        let shown = model.preview.map { DisplayEngine.Target($0) } ?? model.shownTarget
        kelvin = shown.kelvin
        isHeld = model.hold != nil
        isLocked = !model.isActive || model.peekingTrueColor || model.colorAppName != nil
        scheduledKelvin = isLocked ? model.state.kelvin : model.scheduledTarget.kelvin
        action = .pause

        let off = "Original display color"
        if model.needsOnboarding {
            (headline, detail, action) = ("Set up Ember", off, .setUp)
        } else if model.licenseLocked {
            (headline, detail, action) = ("Not activated", off, .activate)
        } else if !model.enabled {
            (headline, detail, action) = ("Off", off, .turnOn)
        } else if model.isTimedPause {
            let until = model.pausedUntil.map { "Until \($0.formatted(date: .omitted, time: .shortened))" }
            (headline, detail, action) = ("Paused", until ?? off, .resume)
        } else if model.peekingTrueColor {
            (headline, detail) = ("True color", "Release \(EmberHotkeyAction.peekTrueColor.shortcutLabel) to return")
        } else if let name = model.colorAppName {
            let othersStayWarm = model.isActive && model.displayTargets.values.contains { $0 != .neutral }
            (headline, detail) = ("True color", othersStayWarm ? "Other displays stay warm" : "While \(name) is in front")
        } else if model.darkroomEnabled, model.shownTarget.darkroomMix >= 0.5 {
            (headline, detail, isDarkroom) = ("Darkroom", Self.until(model), true)
        } else {
            headline = model.state.phase.title
            if model.hold != nil {
                // Not "Night": the light is the user's own now.
                (headline, detail) = ("Held", Self.until(model))
            } else if model.nightUntil != nil {
                detail = Self.until(model)
            } else if model.state.plan.tooShort {
                detail = "Check your wake and bed times"
            } else if let app = model.warmthApp {
                detail = "While \(app.name) is in front"
            } else {
                switch model.activeContextOverride {
                case .cameraSafe: (headline, detail) = ("Camera light", "While your camera is on")
                case let .cinema(app): (headline, detail) = ("Video light", "While \(app) fills the screen")
                case .none: detail = Self.until(model)
                }
            }
        }
        if model.nightUntil != nil, action == .pause {
            action = .endNight
        }
    }

    private static func until(_ model: AppModel) -> String {
        "Until \(model.nextPhaseStart.label)"
    }

    static func perform(_ action: Action, on model: AppModel) {
        switch action {
        case .pause: model.pause()
        case .resume: model.resume()
        case .turnOn: model.enabled = true
        case .endNight: model.endNightNow()
        case .setUp: model.showSetup?()
        case .activate: model.showLicense?()
        }
    }
}

/// Setting the warmth by hand, near the schedule it clicks back onto it.
@MainActor
struct WarmthHandle {
    static let detent = 0.022
    static let step = 100.0

    let model: AppModel
    let reading: PanelReading

    func drag(to fraction: Double) {
        guard !reading.isLocked else { return }
        let fraction = min(1, max(0, fraction))
        guard abs(fraction - reading.scheduledWarmth) > Self.detent else {
            if model.hold?.kelvin != nil {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                model.endHold()
            }
            return
        }
        model.setHold(kelvin: Warmth.kelvin(fraction: fraction), tracking: true)
    }

    func step(warmer: Bool) {
        guard !reading.isLocked else { return }
        let from = (reading.kelvin / Self.step).rounded() * Self.step
        model.setHold(kelvin: from + (warmer ? -Self.step : Self.step))
    }
}

extension View {
    /// Arrow keys, down for the shade going down, and one slider for VoiceOver.
    func warmthControl(_ handle: WarmthHandle) -> some View {
        modifier(WarmthControl(handle: handle))
    }
}

private struct WarmthControl: ViewModifier {
    let handle: WarmthHandle

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .focusable(!handle.reading.isLocked)
            .focusEffectDisabled()
            .onArrowKeys { handle.step(warmer: $0 == .downArrow || $0 == .rightArrow) }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { handle.reading.warmth }, set: { handle.drag(to: $0) }), in: 0 ... 1) { Text("Warmth") }
                    .accessibilityValue(ControlFormat.kelvin(handle.reading.kelvin))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: handle.step(warmer: true)
                        case .decrement: handle.step(warmer: false)
                        @unknown default: break
                        }
                    }
                    .disabled(handle.reading.isLocked)
            }
    }
}
