import AppKit
import SwiftUI

struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var presence = SetupPresence()
    var finish: () -> Void
    var isInstalled = Installation.isInApplications()
    @State private var opensAtLogin = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                EmberMark(lit: true).frame(width: 18, height: 18)
                Text("Ember").font(.system(size: 13, weight: .bold)).tracking(-0.3)
                    .foregroundStyle(Theme.ashInk)
            }
            // The one chrome moment in the app.
            LensPoster(rows: ["WARM", "AFTER SUNSET"], label: "Warm after sunset", paused: !presence.isVisible)
                .frame(height: 168)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ClockField(title: "Wake", symbol: "sunrise", time: $model.wake)
                    ClockField(title: "Bedtime", symbol: "moon", time: $model.bed)
                }
                Divider().overlay(Theme.steel)
                if isInstalled {
                    Toggle(isOn: $opensAtLogin) {
                        Text("Open at login").font(Theme.body(13)).foregroundStyle(Theme.ashInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                } else {
                    HStack(spacing: 12) {
                        Text("Move Ember to Applications, then open that copy.")
                            .font(Theme.body(12)).foregroundStyle(Theme.ash2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Show in Finder") { Installation.showInFinder() }
                            .buttonStyle(MiniPillStyle())
                    }
                }
            }
            .emberCard()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(nsImage: MenuBarMark.image(phase: .night)).renderingMode(.template)
                    .foregroundStyle(Theme.ash2).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
                Text("Find Ember in your menu bar. Ember turns off Night Shift and quits f.lux while on.")
                    .font(Theme.body(12)).foregroundStyle(Theme.ash2).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Start Ember") {
                if isInstalled, opensAtLogin != model.openAtLogin {
                    model.setOpenAtLogin(opensAtLogin)
                }
                finish()
            }
            .buttonStyle(SetupButtonStyle())
            .keyboardShortcut(.defaultAction)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(32)
        .frame(width: 480, height: 520)
        .background(Theme.coal)
        .preferredColorScheme(.dark)
    }
}

private struct SetupButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.void)
            .padding(.horizontal, 20).frame(height: 36)
            .background(Theme.ash, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Whether any of the setup window is on screen.
@MainActor
final class SetupPresence: ObservableObject {
    @Published var isVisible = true
}

@MainActor
final class SetupController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: AppModel
    private let onFinish: () -> Void
    let presence = SetupPresence()

    init(model: AppModel, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
    }

    func show() {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: SetupView(presence: presence, finish: { [weak self] in self?.finish() }).environmentObject(model))
        let window = NSWindow(contentViewController: host)
        window.title = "Set up Ember"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(Theme.void)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func finish() {
        model.completeSetup()
        window?.close()
        onFinish()
    }

    func windowDidChangeOcclusionState(_: Notification) {
        guard let window else { return }
        presence.isVisible = window.occlusionState.contains(.visible)
    }

    func windowWillClose(_: Notification) {
        window = nil
    }
}
