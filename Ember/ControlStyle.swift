import SwiftUI

enum ControlFormat {
    static func kelvin(_ value: Double) -> String {
        "\(Int(value.rounded()).formatted()) K"
    }
}

/// Draws its label as it is. `.plain` fades a disabled one under 4.5:1.
struct ControlBareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

extension View {
    /// SwiftUI hands over a key in the middle of a view update, when a model must not change yet.
    func onArrowKeys(_ act: @escaping @MainActor (KeyEquivalent) -> Void) -> some View {
        onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            DispatchQueue.main.async { act(press.key) }
            return .handled
        }
    }
}
