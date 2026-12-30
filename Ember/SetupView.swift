import AppKit
import SwiftUI

struct SetupView: View {
    static let size = NSSize(width: 480, height: 520)

    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var finish: () -> Void
    var isInstalled = Installation.isInApplications()
    @State private var opensAtLogin = true
    @State private var warmth = 0.0

    var body: some View {
        let look = Look.of(scheme)
        VStack(alignment: .leading, spacing: 0) {
            FallingShade(warmth: warmth).frame(height: 236)
                .onAppear {
                    // From day to night, once.
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 2.4).delay(0.5)) {
                        warmth = Warmth.fraction(kelvin: LightCurve().nightKelvin)
                    }
                }
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Warm light after sunset").font(.system(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Ember lives in your menu bar. While it is on, it turns off Night Shift and quits f.lux.")
                        .font(.system(size: 12)).foregroundStyle(look.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsSection {
                    HStack(spacing: 0) {
                        TimeRow(title: "Wake", time: $model.wake)
                        TimeRow(title: "Bedtime", time: $model.bed)
                    }
                    if isInstalled {
                        SettingsToggle("Open at login", isOn: $opensAtLogin)
                    } else {
                        HStack(spacing: 12) {
                            Text("Move Ember to Applications, then open that copy.")
                            Spacer(minLength: 0)
                            Button("Show in Finder") { Installation.showInFinder() }
                        }
                        .settingsRow()
                    }
                }
                Spacer(minLength: 0)
                Button("Start Ember") {
                    if isInstalled, opensAtLogin != model.openAtLogin {
                        model.setOpenAtLogin(opensAtLogin)
                    }
                    finish()
                }
                .buttonStyle(MainButtonStyle()).padding(-7)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(24)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(look.ground).foregroundStyle(look.ink).tint(look.accent)
        .environment(\.look, look)
        .ignoresSafeArea()
    }
}

/// Every step of the way down has its own light.
private struct FallingShade: View, Animatable {
    var warmth: Double

    var animatableData: Double {
        get { warmth }
        set { warmth = newValue }
    }

    var body: some View {
        Shade(source: .kelvin(Warmth.kelvin(fraction: warmth)), warmth: warmth, drop: 36 + 150 * warmth)
    }
}

@MainActor
final class SetupController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: AppModel
    private let onFinish: () -> Void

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
        let host = NSHostingController(rootView: SetupView(finish: { [weak self] in self?.finish() }).environmentObject(model))
        // Or the title bar's height is added to a view that already reaches under it.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = "Set up Ember"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = Look.windowGround
        window.setContentSize(SetupView.size)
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

    func windowWillClose(_: Notification) {
        window = nil
    }
}
