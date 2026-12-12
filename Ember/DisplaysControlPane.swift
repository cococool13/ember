import CoreGraphics
import SwiftUI

struct DisplaysControlPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        DisplaysColumn(manager: model.displayManager)
    }
}

private struct DisplaysColumn: View {
    @EnvironmentObject private var model: AppModel
    /// Observed here as well: what `AppModel` passes on only arrives once the mouse lets go of a slider.
    @ObservedObject var manager: DisplayManager
    @State private var selectedID: CGDirectDisplayID?

    /// The picked display. Until there is one, and once it is unplugged, the main display.
    private var selected: ManagedDisplay? {
        manager.displays.first { $0.id == selectedID } ?? manager.displays.first
    }

    private var selection: Binding<CGDirectDisplayID?> {
        Binding(get: { selected?.id }, set: { selectedID = $0 })
    }

    var body: some View {
        ControlPane {
            displayStageSlot
            if let selected {
                DisplayCard(
                    display: selected,
                    target: model.lastDisplayPlans[selected.id]?.target,
                    backlight: backlight(of: selected),
                    change: { change in
                        change(manager)
                        model.tick()
                    }
                )
            }
            CoalCard("All displays") {
                ControlToggle(
                    "Hardware dimming",
                    caption: "Uses the backlight where macOS or DDC can set it. Other displays dim in software.",
                    isOn: $model.hardwareDimmingEnabled
                )
                ControlRule()
                ControlToggle(
                    "Bradford color matching",
                    caption: "Works out the tint from each display's own primaries.",
                    isOn: $model.bradfordColorMathEnabled
                )
                ControlRule()
                ControlToggle(
                    "True color per display",
                    caption: model.colorAppBypass
                        ? "While a true color app is in front, only the displays its windows are on lose the tint."
                        : "True color apps are off in Settings.",
                    isOn: $model.perDisplayBypassEnabled
                )
                .disabled(!model.colorAppBypass)
                ControlRule()
                ControlToggle(
                    "Darkroom",
                    caption: "Turns any tint pure red: from evening to morning, and by day where an offset adds one.",
                    isOn: $model.darkroomEnabled
                )
            }
        }
    }

    /// Spatial multi-display arrangement stage and selector.
    private var displayStageSlot: some View {
        DisplayStageView(
            displays: manager.displays,
            plans: model.lastDisplayPlans,
            selectedID: selection
        )
        .apertureDisplays(model.showsApertures ? model.veiledDisplayIDs : [])
    }

    /// For an external display all that is known is that there is a channel to ask over.
    private func backlight(of display: ManagedDisplay) -> String {
        if !model.hardwareDimmingEnabled {
            return "Off"
        }
        if !display.supportsHardwareBrightness {
            return "Not available"
        }
        return display.isBuiltIn ? "On" : "If it answers"
    }
}

private struct DisplayCard: View {
    var display: ManagedDisplay
    /// What Ember asks of it now. Nil until the first plan.
    var target: DisplayEngine.Target?
    var backlight: String
    var change: (_ change: (DisplayManager) -> Void) -> Void

    private var status: String? {
        if display.override.pinnedTrueColor {
            return "Pinned"
        }
        return display.isColorAppBypassed ? "Color app" : nil
    }

    var body: some View {
        CoalCard(display.name) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    ControlReading(label: "Now", value: target.map(ControlFormat.light))
                    ControlReading(label: "Brightness", value: target.map { ControlFormat.percent($0.dim) })
                    ControlReading(label: "Backlight dimming", value: backlight)
                }
                ControlRule()
                DisplayPrimariesGrid(primaries: display.primaries, profileName: display.profileName)
            }
            .coalWell()

            ControlToggle("Pin true color", caption: "The schedule never tints or dims this display.", isOn: pinned)
            ControlRule()

            VStack(alignment: .leading, spacing: 12) {
                ControlSlider(
                    title: "Color temperature offset",
                    value: kelvinOffset,
                    range: DisplayManager.kelvinOffsetRange,
                    step: 50,
                    neutral: 0,
                    reading: ControlFormat.kelvinOffset(display.override.kelvinOffset),
                    ends: ("Warmer", "Cooler")
                )
                ControlSlider(
                    title: "Brightness offset",
                    value: dimOffset,
                    range: DisplayManager.dimOffsetRange,
                    step: 0.01,
                    neutral: 0,
                    reading: ControlFormat.percentOffset(display.override.dimOffset),
                    ends: ("Dimmer", "Brighter")
                )
                HStack(spacing: 8) {
                    ControlNote("Added to the schedule on this display, day and night.")
                    Spacer(minLength: 8)
                    Button("Reset") {
                        change {
                            $0.setKelvinOffset(0, for: display.uuid)
                            $0.setDimOffset(0, for: display.uuid)
                        }
                    }
                    .buttonStyle(ControlPillStyle())
                    .disabled(display.override.kelvinOffset == 0 && display.override.dimOffset == 0)
                    .accessibilityLabel("Reset \(display.name) offsets")
                }
            }
            .disabled(display.override.pinnedTrueColor)
        } accessory: {
            if let status {
                ControlTag(status)
            }
        }
    }

    private var pinned: Binding<Bool> {
        Binding(
            get: { display.override.pinnedTrueColor },
            set: { isPinned in change { $0.setPinnedTrueColor(isPinned, for: display.uuid) } }
        )
    }

    private var kelvinOffset: Binding<Double> {
        Binding(
            get: { display.override.kelvinOffset },
            set: { offset in change { $0.setKelvinOffset(offset, for: display.uuid) } }
        )
    }

    private var dimOffset: Binding<Double> {
        Binding(
            get: { display.override.dimOffset },
            set: { offset in change { $0.setDimOffset(offset, for: display.uuid) } }
        )
    }
}

/// CIE 1931 xy of the primaries and the white, as the display's ICC profile gives them.
private struct DisplayPrimariesGrid: View {
    var primaries: DisplayPrimaries
    var profileName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ControlNote("Primaries in CIE xy, from the \(profileName) profile")
            HStack(alignment: .top, spacing: 8) {
                ForEach(points, id: \.name) { name, point in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.ash2)
                        Text(String(format: "%.3f, %.3f", point.x, point.y))
                            .font(Theme.mono(11))
                            .foregroundStyle(Theme.ashInk)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var points: [(name: String, point: DisplayPrimaries.Chromaticity)] {
        [("Red", primaries.red), ("Green", primaries.green), ("Blue", primaries.blue), ("White", primaries.whitePoint)]
    }
}
