import AppKit
import Combine
import LicenseKit
import SwiftUI

/// Owns the license check and the activation window. Ember stays in true color while locked.
@MainActor
final class LicenseController: NSObject, NSWindowDelegate {
    let licensing = Licensing(config: LicensingConfig(appID: "ember", appName: "Ember"))
    private let model: AppModel
    private var window: NSWindow?
    private var cancellable: AnyCancellable?

    init(model: AppModel) {
        self.model = model
        super.init()
        model.showLicense = { [weak self] in self?.show() }
        cancellable = licensing.$state.dropFirst().sink { [weak self] state in self?.apply(state) }
    }

    /// Call at launch. Offline unless a weekly recheck is due.
    func start() {
        Task { await licensing.refresh() }
    }

    func show() {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                PosterWord(word: "EMBER", maxSize: 72).frame(height: 60)
                    .foregroundStyle(Theme.ashInk)
                Text("$9 one time.").font(Theme.body(13)).foregroundStyle(Theme.ember)
            }
            .padding(.horizontal, 24).padding(.top, 20)
            ActivationView(licensing: licensing)
        }
        // Buy opens the licensing /buy URL; tag it so the server-side purchase joins this install.
        .environment(\.openURL, OpenURLAction { .systemAction(Analytics.checkoutURL($0)) })
        .background(Theme.void)
        .preferredColorScheme(.dark))
        let window = NSWindow(contentViewController: host)
        window.title = "Activate Ember"
        window.styleMask = [.titled, .closable]
        window.backgroundColor = NSColor(Theme.void)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func handle(_ url: URL) {
        if licensing.handle(url: url) {
            show()
        }
    }

    private func apply(_ state: LicenseState) {
        if state == .unknown {
            return
        }
        model.licenseLocked = !state.isLicensed
        if state.isLicensed {
            window?.close()
        } else if !model.needsOnboarding {
            show()
        }
    }

    func windowWillClose(_: Notification) {
        window = nil
    }
}

/// A heavy word set edge to edge, the way the site's hero sets its rows.
struct PosterWord: View {
    var word: String
    var maxSize: CGFloat = 160

    var body: some View {
        GeometryReader { proxy in
            // Letter by letter where Core Text puts them, as on the setup poster,
            // so the word ends exactly at the trailing edge.
            let layout = PosterLayout.make(rows: [word], width: proxy.size.width,
                                           maxHeight: min(maxSize, proxy.size.height) / PosterLayout.lead)
            ZStack(alignment: .topLeading) {
                ForEach(Array(layout.letters.enumerated()), id: \.offset) { _, letter in
                    Text(letter.character)
                        .font(Theme.poster(layout.fontSize))
                        .fixedSize()
                        .frame(width: letter.width, height: layout.rowHeight)
                        .position(x: letter.x + letter.width / 2, y: proxy.size.height - layout.rowHeight / 2)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(word.capitalized)
        .accessibilityAddTraits(.isHeader)
    }
}
