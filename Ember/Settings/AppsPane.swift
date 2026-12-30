import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Apps with a light of their own, and the moments Ember steps back by itself.
struct AppsPane: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look
    @State private var choosingApp = false
    @State private var invalidApp = false
    /// Photo and design apps on this Mac. Looked up once per visit: it asks Launch Services for each of them.
    @State private var builtIns: [InstalledApp] = []

    var body: some View {
        Group {
            SettingsSection {
                SettingsToggle("Apps with their own light", isOn: $model.colorAppBypass)
                if model.colorAppBypass {
                    ForEach(rows) { app in
                        AppRow(app: app, light: model.light(forApp: app.id), isBuiltIn: ColorApps.isBuiltIn(app.id)).settingsRow()
                    }
                    Menu("Add App") {
                        ForEach(candidates) { app in
                            Button { add(app) } label: {
                                Label { Text(app.name) } icon: { app.icon.map { Image(nsImage: $0) } }
                            }
                        }
                        Divider()
                        Button("Choose…") { choosingApp = true }
                    }
                    .menuStyle(.borderlessButton).fixedSize().settingsRow()
                }
            }
            SettingsSection("Less warmth while") {
                SettingsToggle("Your camera is on", isOn: $model.lightensForCamera)
                SettingsToggle("A video fills the screen", isOn: $model.lightensForVideo)
            }
        }
        .onAppear {
            if builtIns.isEmpty {
                builtIns = InstalledApp.builtIns()
            }
        }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.applicationBundle]) { result in
            guard case let .success(url) = result else { return }
            guard let app = InstalledApp(url: url) else {
                invalidApp = true
                return
            }
            add(app)
        }
        .alert("Couldn’t add this app", isPresented: $invalidApp) {
            Button("Close", role: .cancel) {}
        }
    }

    private var rows: [InstalledApp] {
        let known = Set(builtIns.map(\.id))
        let added = model.exceptions.filter { !known.contains($0.id) }.map { InstalledApp(id: $0.id, name: $0.name) }
        return (added + builtIns).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Open apps that have no light of their own yet.
    private var candidates: [InstalledApp] {
        let taken = Set(rows.map(\.id))
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app in app.bundleIdentifier.map { InstalledApp(id: $0, name: app.localizedName ?? $0) } }
            .filter { !taken.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func add(_ app: InstalledApp) {
        guard model.light(forApp: app.id) == .schedule else { return }
        model.setLight(.trueColor, forApp: app.id, name: app.name)
    }
}

struct InstalledApp: Identifiable, Equatable {
    let id: String
    let name: String

    init(id: String, name: String) {
        (self.id, self.name) = (id, name)
    }

    init?(url: URL) {
        guard let id = Bundle(url: url)?.bundleIdentifier else { return nil }
        self.init(id: id, name: FileManager.default.displayName(atPath: url.path))
    }

    var icon: NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    static func builtIns() -> [InstalledApp] {
        ColorApps.bundleIDs.compactMap { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map {
                InstalledApp(id: id, name: FileManager.default.displayName(atPath: $0.path))
            }
        }
    }
}

private struct AppRow: View {
    private enum Choice: Hashable { case trueColor, warmth, schedule, remove }

    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look
    let app: InstalledApp
    let light: AppLight
    let isBuiltIn: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = app.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed").resizable().foregroundStyle(look.quiet)
                }
            }
            .frame(width: 24, height: 24).accessibilityHidden(true)
            Text(app.name).lineLimit(1)
            Spacer(minLength: 8)
            if case let .warmth(kelvin) = light {
                Slider(value: Binding(
                    get: { Warmth.fraction(kelvin: kelvin) },
                    set: { set(.warmth((Warmth.kelvin(fraction: $0) / 50).rounded() * 50)) }
                ), in: 0 ... 1) { Text("Warmth in \(app.name)") }
                    .labelsHidden().controlSize(.small).frame(width: 130)
                    .accessibilityValue(ControlFormat.kelvin(kelvin))
                Text(ControlFormat.kelvin(kelvin)).monospacedDigit().foregroundStyle(look.quiet)
                    .frame(width: 58, alignment: .trailing)
            }
            Picker("Light in \(app.name)", selection: choice) {
                Text("True color").tag(Choice.trueColor)
                Text("Set warmth").tag(Choice.warmth)
                if isBuiltIn {
                    Text("Ember’s light").tag(Choice.schedule)
                } else {
                    Divider()
                    Text("Remove").tag(Choice.remove)
                }
            }
            .labelsHidden().frame(width: 130, alignment: .trailing)
        }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch light {
            case .trueColor: return .trueColor
            case .warmth: return .warmth
            case .schedule: return .schedule
            }
        }, set: {
            switch $0 {
            case .trueColor: set(.trueColor)
            case .warmth: set(.warmth(3400))
            case .schedule: set(.schedule)
            case .remove: model.removeException(app.id)
            }
        })
    }

    private func set(_ light: AppLight) {
        model.setLight(light, forApp: app.id, name: app.name)
    }
}
