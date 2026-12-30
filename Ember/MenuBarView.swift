import AppKit
import SwiftUI

/// The menu bar panel: what the light is, one control for its warmth, and one button.
struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let reading = PanelReading(model)
        let shape = RoundedRectangle(cornerRadius: ShadePanel.radius, style: .continuous)
        ShadePanel(
            reading: reading, handle: WarmthHandle(model: model, reading: reading),
            act: { PanelReading.perform(reading.action, on: model) }, openSettings: { model.showPreferences?() }
        )
        .frame(width: ShadePanel.size.width, height: ShadePanel.size.height)
        .clipShape(shape)
        .overlay { shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false) }
    }
}
