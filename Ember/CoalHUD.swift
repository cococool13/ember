import AppKit
import SwiftUI

struct HUDMessage: Equatable, Sendable {
    var title: String
    var subtitle: String?
    var lit: Bool
    var progress: Double?

    init(
        title: String,
        subtitle: String? = nil,
        lit: Bool = true,
        progress: Double? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.lit = lit
        self.progress = progress
    }
}

/// Quiet, non-activating Coal HUD pill shown near bottom-center of the active
/// display for hotkey feedback, warmth scrubbing, and hold-to-peek confirmation.
@MainActor
final class CoalHUD {
    static let shared = CoalHUD()

    private let state = HUDState()
    private var panel: HUDPanel?
    private var hostingController: NSHostingController<CoalHUDView>?
    private var hideTask: Task<Void, Never>?
    private var generation = 0

    private init() {}

    func show(_ message: HUDMessage, duration: TimeInterval = 1.4) {
        guard !AppModel.isRunningTests else { return }
        present(message)
        let currentGeneration = generation
        let clampedDuration = max(0.1, duration)
        hideTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(clampedDuration * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self, self.generation == currentGeneration else { return }
            self.hide()
        }
    }

    func showPersistent(_ message: HUDMessage) {
        guard !AppModel.isRunningTests else { return }
        present(message)
    }

    func hide() {
        guard !AppModel.isRunningTests else { return }
        hideTask?.cancel()
        hideTask = nil
        guard let panel, panel.isVisible else { return }

        generation += 1
        let currentGeneration = generation
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            state.shown = false
        } else {
            withAnimation(.easeOut(duration: 0.12)) {
                state.shown = false
            }
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.08 : 0.14
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == currentGeneration else { return }
                self.panel?.orderOut(nil)
                self.panel?.alphaValue = 0
            }
        }
    }

    private func present(_ message: HUDMessage) {
        hideTask?.cancel()
        hideTask = nil
        generation += 1

        preparePanelIfNeeded()
        guard let panel, let hostingController else { return }

        let wasVisible = panel.isVisible && panel.alphaValue > 0.05
        state.message = message

        hostingController.view.layoutSubtreeIfNeeded()
        let fitted = hostingController.view.fittingSize
        let size = NSSize(
            width: min(max(ceil(fitted.width), 148), 320),
            height: max(ceil(fitted.height), 44)
        )
        panel.setContentSize(size)
        position(panel, size: size)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasVisible {
            state.shown = reduceMotion
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }

        if reduceMotion {
            state.shown = true
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                state.shown = true
            }
        }

        let currentGeneration = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.08 : 0.12
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == currentGeneration else { return }
                self.panel?.invalidateShadow()
            }
        }
    }

    private func preparePanelIfNeeded() {
        guard panel == nil else { return }

        let host = NSHostingController(rootView: CoalHUDView(state: state))
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor

        let initialSize = NSSize(width: 180, height: 48)
        host.view.frame = NSRect(origin: .zero, size: initialSize)

        let panel = HUDPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Coal in either system appearance. A light material behind it would show through.
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.contentViewController = host
        panel.alphaValue = 0

        hostingController = host
        self.panel = panel
    }

    private func position(_ panel: NSPanel, size: NSSize) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let origin = NSPoint(
            x: round(visible.midX - size.width / 2),
            y: round(visible.minY + 64)
        )
        panel.setFrameOrigin(origin)
    }
}

@MainActor
final class HUDState: ObservableObject {
    @Published var message = HUDMessage(title: "")
    @Published var shown = false
}

struct CoalHUDView: View {
    @ObservedObject var state: HUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var cornerRadius: CGFloat {
        state.message.progress == nil ? 22 : 16
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                EmberMark(lit: state.message.lit)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.message.title)
                        .emberLabel(12)
                        .monospacedDigit()
                        .foregroundStyle(Theme.ashInk)
                        .lineLimit(1)

                    if let subtitle = state.message.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .emberReading(10)
                            .foregroundStyle(Theme.ash2)
                            .lineLimit(1)
                    }
                }
            }

            if let progress = state.message.progress {
                ProgressHairline(progress: progress)
            }
        }
        // One width for every step of a scrub. Sized to its text, the pill would shift sideways with each digit.
        .frame(width: state.message.progress == nil ? nil : 168, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .fixedSize(horizontal: true, vertical: true)
        .background(PanelMaterial(surface: Theme.coal, opacity: 0.92))
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Theme.steel, lineWidth: Theme.hairline)
        )
        .scaleEffect(reduceMotion ? 1 : (state.shown ? 1 : 0.97))
        .offset(y: reduceMotion ? 0 : (state.shown ? 0 : 4))
        .preferredColorScheme(.dark)
    }
}

private struct ProgressHairline: View {
    var progress: Double

    private var clamped: CGFloat {
        CGFloat(min(1, max(0, progress)))
    }

    var body: some View {
        GeometryReader { proxy in
            let bar = Capsule(style: .circular)
            ZStack(alignment: .leading) {
                bar
                    .fill(Theme.steel)
                bar
                    .fill(Theme.ember)
                    .frame(width: max(2, proxy.size.width * clamped))
            }
        }
        .frame(height: 2)
    }
}

private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }
}
