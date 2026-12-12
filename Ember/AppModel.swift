import AppKit
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            if !enabled {
                pausedUntil = nil
                nightUntil = nil
            }
            tick()
        }
    }

    @Published var wake: ClockTime {
        didSet { persistClock(wake, key: Keys.wake); tick() }
    }

    @Published var bed: ClockTime {
        didSet { persistClock(bed, key: Keys.bed); tick() }
    }

    @Published var strength: NightStrength {
        didSet { defaults.set(strength.rawValue, forKey: Keys.strength); tick() }
    }

    @Published var colorAppBypass: Bool {
        didSet { defaults.set(colorAppBypass, forKey: Keys.colorAppBypass); tick() }
    }

    @Published var darkroomEnabled: Bool {
        didSet { defaults.set(darkroomEnabled, forKey: Keys.darkroomEnabled); tick() }
    }

    @Published var hardwareDimmingEnabled: Bool {
        didSet { defaults.set(hardwareDimmingEnabled, forKey: Keys.hardwareDimmingEnabled); tick() }
    }

    @Published var bradfordColorMathEnabled: Bool {
        didSet { defaults.set(bradfordColorMathEnabled, forKey: Keys.bradfordColorMathEnabled); tick() }
    }

    @Published var perDisplayBypassEnabled: Bool {
        didSet { defaults.set(perDisplayBypassEnabled, forKey: Keys.perDisplayBypassEnabled); tick() }
    }

    @Published var ambientFusionEnabled: Bool {
        didSet { defaults.set(ambientFusionEnabled, forKey: Keys.ambientFusionEnabled); tick() }
    }

    @Published var thermostatEnabled: Bool {
        didSet {
            defaults.set(thermostatEnabled, forKey: Keys.thermostatEnabled)
            if thermostatEnabled {
                photonSampler.requestPermissionAndStart()
            } else {
                photonSampler.stop()
            }
            tick()
        }
    }

    @Published var apertureModeEnabled: Bool {
        didSet {
            defaults.set(apertureModeEnabled, forKey: Keys.apertureModeEnabled)
            if !apertureModeEnabled {
                OpticalApertureOverlay.shared.hideAll()
            }
            tick()
        }
    }

    @Published var dawnBoostEnabled: Bool {
        didSet {
            defaults.set(dawnBoostEnabled, forKey: Keys.dawnBoostEnabled)
            if !dawnBoostEnabled {
                DawnBoostEngine.shared.stop()
            }
            tick()
        }
    }

    @Published private(set) var retinalMelanopicEDI: Double = 0
    @Published private(set) var ceilingMelanopicEDI: Double = 10_000
    @Published private(set) var dawnBoostIntensity: Double = 0
    @Published private(set) var circadianTwin: CircadianTwinState = CircadianTwinState.entrained(at: Date())

    @Published private(set) var peekingTrueColor = false
    @Published private(set) var manualKelvinOffset = 0.0
    @Published private(set) var manualDimOffset = 0.0
    @Published private(set) var activeContextOverride: ContextOverride = .none
    @Published private(set) var windDownMinutesRemaining: Int?
    @Published private(set) var cliStatusMessage: String?

    @Published private(set) var additionalColorApps: [String: String]

    @Published var pausedUntil: Date?
    /// Night light now, ahead of the schedule, until the next wake time.
    @Published var nightUntil: Date?
    /// The moment the user is scrubbing to on the day timeline. While set, the
    /// screen shows this light instead of now.
    @Published private(set) var preview: LightState? {
        didSet {
            if preview == nil {
                previewMinute = nil
            }
        }
    }

    /// The minute of the day a dial preview points at, shared by the panel and the main window.
    @Published private(set) var previewMinute: Double?
    @Published var state: LightState
    @Published var solar: Solar.Events?
    @Published var fluxQuit = false
    /// Set by Quit: the panel closes while the screen fades back to true color.
    @Published private(set) var quitting = false
    @Published var colorAppName: String?
    @Published private(set) var openAtLogin: Bool
    @Published private(set) var loginNeedsApproval = false
    @Published private(set) var loginError: String?

    @Published private(set) var needsOnboarding: Bool
    /// No valid license on this Mac. Ember keeps true color until one is activated.
    @Published var licenseLocked: Bool {
        didSet {
            if licenseLocked != oldValue {
                tick()
            }
        }
    }

    var showSetup: (() -> Void)?
    var showLicense: (() -> Void)?
    var showMainWindow: (() -> Void)?
    var showPreferences: (() -> Void)?

    private let defaults: UserDefaults

    let location: LocationService
    let displayManager: DisplayManager
    let ambientSensor: AmbientLightSensor
    let photonSampler: ScreenPhotonSampler
    let roomSync: RoomLightSync
    let contextMonitor: ContextMonitor
    let rhythm: CircadianRhythm
    let hotkeys: GlobalHotkeys
    private let fader = DisplayFader(applyMultiDisplay: DisplayEngine.apply)
    private var timer: Timer?
    private var screensAsleep = false
    private var solarCache = Solar.DayCache()
    private var applyingProfile = false
    /// Wake or display reconfiguration invalidates what the fader last wrote.
    private var screenWoke = false
    private var lastDarkroomState = false
    private var lastPeekingState = false
    private var lastContextOverride: ContextOverride = .none
    private var lastColorAppName: String?
    private var lastThermostatActive = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    private var lastRenderOptions: DisplayEngine.RenderOptions?
    private var lastRoomCommand: RoomLightCommand?
    private var lastStatusFingerprint: String?

    var isTimedPause: Bool {
        if let pausedUntil, pausedUntil > Date() {
            return true
        }
        return false
    }

    var isPaused: Bool {
        if isTimedPause {
            return true
        }
        if colorAppName != nil {
            // Multi-display Macs with per-display bypass keep other screens warm.
            return !(perDisplayBypassEnabled && displayManager.displays.count > 1)
        }
        return false
    }

    var isActive: Bool {
        enabled && !isPaused && !needsOnboarding && !licenseLocked
    }

    init(defaults: UserDefaults = .standard, licenseLocked: Bool = true) {
        self.defaults = defaults
        self.licenseLocked = licenseLocked
        needsOnboarding = !defaults.bool(forKey: Keys.didShowSetup)
        location = LocationService(defaults: defaults)
        displayManager = DisplayManager(defaults: defaults)
        ambientSensor = AmbientLightSensor()
        photonSampler = ScreenPhotonSampler()
        roomSync = RoomLightSync(defaults: defaults)
        contextMonitor = ContextMonitor(defaults: defaults)
        rhythm = CircadianRhythm(defaults: defaults)
        hotkeys = GlobalHotkeys(defaults: defaults)
        let wake = ClockTime.from(minutes: defaults.object(forKey: Keys.wake) as? Int ?? RecommendedProfile.wake.minutes)
        let bed = ClockTime.from(minutes: defaults.object(forKey: Keys.bed) as? Int ?? RecommendedProfile.bed.minutes)
        let strength = NightStrength(rawValue: defaults.string(forKey: Keys.strength) ?? "") ?? RecommendedProfile.strength
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        self.wake = wake
        self.bed = bed
        self.strength = strength
        colorAppBypass = defaults.object(forKey: Keys.colorAppBypass) as? Bool ?? true
        darkroomEnabled = defaults.object(forKey: Keys.darkroomEnabled) as? Bool ?? false
        hardwareDimmingEnabled = defaults.object(forKey: Keys.hardwareDimmingEnabled) as? Bool ?? true
        bradfordColorMathEnabled = defaults.object(forKey: Keys.bradfordColorMathEnabled) as? Bool ?? true
        perDisplayBypassEnabled = defaults.object(forKey: Keys.perDisplayBypassEnabled) as? Bool ?? true
        ambientFusionEnabled = defaults.object(forKey: Keys.ambientFusionEnabled) as? Bool ?? true
        thermostatEnabled = defaults.object(forKey: Keys.thermostatEnabled) as? Bool ?? false
        apertureModeEnabled = defaults.object(forKey: Keys.apertureModeEnabled) as? Bool ?? false
        dawnBoostEnabled = defaults.object(forKey: Keys.dawnBoostEnabled) as? Bool ?? true
        circadianTwin = CircadianTwinState.entrained(at: Date(), wakeHour: Double(wake.minutes) / 60.0)
        additionalColorApps = defaults.dictionary(forKey: Keys.additionalColorApps) as? [String: String] ?? [:]
        state = Schedule.state(now: Date(), wake: wake, bed: bed, sunrise: nil, sunset: nil, strength: strength)
        let testing = Self.isRunningTests
        openAtLogin = testing ? false : LoginItem.isRequested
        loginNeedsApproval = !testing && LoginItem.needsApproval
        if !testing {
            Self.current = self
        }
        start()
    }

    /// Ask for permissions only after the user chooses them in setup.
    func startSetupIfNeeded() {
        guard !Self.isRunningTests else { return }
        if needsOnboarding {
            showSetup?()
        } else {
            location.resumeIfAuthorized()
        }
    }

    /// Apply the starting profile together, without intermediate display updates.
    func applyRecommendedProfile() {
        applyingProfile = true
        wake = RecommendedProfile.wake
        bed = RecommendedProfile.bed
        strength = RecommendedProfile.strength
        colorAppBypass = true
        enabled = true
        pausedUntil = nil
        applyingProfile = false
        tick()
    }

    func completeSetup() {
        defaults.set(true, forKey: Keys.didShowSetup)
        needsOnboarding = false
        tick()
    }

    /// The panel is open: pick up a login-item approval or a Settings change.
    func refreshWhileVisible() {
        guard !Self.isRunningTests else { return }
        tick()
        refreshLoginStatus()
        location.resumeIfAuthorized()
    }

    /// The model the app runs on. App Intents act through it.
    private(set) weak static var current: AppModel?

    static func running() throws -> AppModel {
        guard let current else { throw EmberIntentError.notRunning }
        return current
    }

    func start() {
        // A force-quit predecessor skips willTerminate and can leave its gamma
        // table up. Restore before the first read, or that tint becomes the baseline.
        if !Self.isRunningTests {
            DisplayEngine.restore()
        }
        tick()
        if Self.isRunningTests {
            return
        }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.didWakeNotification) { [weak self] in self?.wakeDisplays() }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in self?.wakeDisplays() }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.suspendDisplays()
        }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [weak self] in
            guard let self, self.enabled, !self.needsOnboarding, !self.licenseLocked,
                  self.frontmostColorApp != self.colorAppName else { return }
            self.tick()
        }
        let launchObserver = workspace.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier, FluxGuard.bundleIDs.contains(id) else { return }
            Task { @MainActor in self?.tick() }
        }
        observers.append(launchObserver)
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            DisplayEngine.invalidateDisplayCache()
            self?.displayManager.refreshDisplays()
            self?.screenWoke = true
            self?.tick()
        }
        observe(NotificationCenter.default, .NSSystemClockDidChange) { [weak self] in self?.tick() }
        observe(NotificationCenter.default, .NSSystemTimeZoneDidChange) { [weak self] in
            self?.rhythm.checkTimezoneJump()
            self?.tick()
        }
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification) { [weak self] in
            self?.refreshLoginStatus()
            self?.location.resumeIfAuthorized()
            self?.displayManager.refreshDisplays()
        }
        location.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.tick()
            }
            .store(in: &cancellables)
        displayManager.refreshDisplays()
        rhythm.checkTimezoneJump()
        ambientSensor.start()
        if thermostatEnabled {
            photonSampler.start()
        }
        contextMonitor.start()
        wireSubsystems()
    }

    private func wireSubsystems() {
        let forward: () -> Void = { [weak self] in
            self?.objectWillChange.send()
            self?.tick()
        }
        displayManager.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        ambientSensor.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        photonSampler.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        roomSync.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
        contextMonitor.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        rhythm.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        hotkeys.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)

        hotkeys.onAction = { [weak self] action in
            self?.performHotkey(action)
        }
        hotkeys.onPeekChanged = { [weak self] peeking in
            self?.setPeekingTrueColor(peeking)
        }
        hotkeys.start()
    }

    private func performHotkey(_ action: EmberHotkeyAction) {
        switch action {
        case .togglePause:
            if isTimedPause {
                resume()
                CoalHUD.shared.show(HUDMessage(title: "RESUMED", subtitle: state.phase.title, lit: true))
            } else {
                pause(hours: 1)
                CoalHUD.shared.show(HUDMessage(title: "PAUSED", subtitle: "True color for 1 hour", lit: false))
            }
        case .toggleDarkroom:
            toggleDarkroom()
        case .toggleNightNow:
            if nightUntil == nil {
                if nightNow() {
                    CoalHUD.shared.show(HUDMessage(title: "NIGHT LIGHT", subtitle: "Until \(wake.label)", lit: true))
                }
            } else {
                endNightNow()
                CoalHUD.shared.show(HUDMessage(title: "SCHEDULED", subtitle: state.phase.title, lit: true))
            }
        case .peekTrueColor:
            break
        case .warmer:
            nudgeWarmth(deltaKelvin: -200)
        case .cooler:
            nudgeWarmth(deltaKelvin: 200)
        }
    }

    func toggleDarkroom() {
        darkroomEnabled.toggle()
        if darkroomEnabled {
            CoalHUD.shared.show(HUDMessage(title: "DARKROOM", subtitle: "Pure red · zero green/blue", lit: true))
        } else {
            CoalHUD.shared.show(HUDMessage(title: "DARKROOM OFF", subtitle: "\(Int(state.kelvin.rounded())) K", lit: isActive))
        }
    }

    func setPeekingTrueColor(_ peeking: Bool) {
        guard peeking != peekingTrueColor else { return }
        peekingTrueColor = peeking
        if peeking {
            CoalHUD.shared.showPersistent(HUDMessage(title: "TRUE COLOR", subtitle: "Release to return", lit: false))
        } else {
            CoalHUD.shared.hide()
        }
        tick()
    }

    func nudgeWarmth(deltaKelvin: Double) {
        guard isActive else { return }
        manualKelvinOffset = min(1200, max(-1200, manualKelvinOffset + deltaKelvin))
        tick()
        let effectiveK = min(Schedule.dayKelvin, max(1200, state.kelvin + manualKelvinOffset))
        let progress = min(1, max(0, (Schedule.dayKelvin - effectiveK) / (Schedule.dayKelvin - 1200)))
        CoalHUD.shared.show(HUDMessage(
            title: "\(Int(effectiveK.rounded())) K",
            subtitle: manualKelvinOffset == 0 ? "Scheduled" : String(format: "%+.0f K offset", manualKelvinOffset),
            lit: true,
            progress: progress
        ))
    }

    func nudgeDim(delta: Double) {
        guard isActive else { return }
        manualDimOffset = min(0.35, max(-0.35, manualDimOffset + delta))
        tick()
        let effectiveDim = min(1, max(0.2, state.dim + manualDimOffset))
        CoalHUD.shared.show(HUDMessage(
            title: "\(Int((effectiveDim * 100).rounded()))%",
            subtitle: hardwareDimmingEnabled ? "Hardware + optical dim" : "Optical dim",
            lit: true,
            progress: effectiveDim
        ))
    }

    func resetManualOverride() {
        manualKelvinOffset = 0
        manualDimOffset = 0
        tick()
    }

    func handleCommand(_ command: EmberCommand) {
        switch command {
        case let .pause(hours):
            pause(hours: hours)
            CoalHUD.shared.show(HUDMessage(title: "PAUSED", subtitle: String(format: "%.1gh", hours), lit: false))
        case .pauseUntilMorning:
            pauseUntilMorning()
            CoalHUD.shared.show(HUDMessage(title: "PAUSED", subtitle: "Until morning", lit: false))
        case .resume:
            resume()
            CoalHUD.shared.show(HUDMessage(title: "RESUMED", subtitle: state.phase.title, lit: true))
        case .nightNow:
            _ = nightNow()
            CoalHUD.shared.show(HUDMessage(title: "NIGHT LIGHT", subtitle: "Until \(wake.label)", lit: true))
        case .endNightNow:
            endNightNow()
            CoalHUD.shared.show(HUDMessage(title: "SCHEDULED", subtitle: state.phase.title, lit: true))
        case let .setEnabled(on):
            enabled = on
            CoalHUD.shared.show(HUDMessage(title: on ? "EMBER ON" : "EMBER OFF", lit: on))
        case let .setStrength(newStrength):
            strength = newStrength
            CoalHUD.shared.show(HUDMessage(title: newStrength.label.uppercased(), subtitle: "\(Int(newStrength.nightKelvin)) K", lit: true))
        case let .setDarkroom(flag):
            if let flag {
                darkroomEnabled = flag
            } else {
                darkroomEnabled.toggle()
            }
            CoalHUD.shared.show(HUDMessage(title: darkroomEnabled ? "DARKROOM" : "DARKROOM OFF", lit: true))
        case let .setThermostat(flag):
            if let flag {
                thermostatEnabled = flag
            } else {
                thermostatEnabled.toggle()
            }
            CoalHUD.shared.show(HUDMessage(title: thermostatEnabled ? "THERMOSTAT ON" : "THERMOSTAT OFF", subtitle: "Closed-loop m-EDI", lit: thermostatEnabled))
        case let .setAperture(flag):
            if let flag {
                apertureModeEnabled = flag
            } else {
                apertureModeEnabled.toggle()
            }
            CoalHUD.shared.show(HUDMessage(title: apertureModeEnabled ? "APERTURES ON" : "APERTURES OFF", subtitle: "True-color window holes", lit: apertureModeEnabled))
        case let .setDawnBoost(flag):
            if let flag {
                dawnBoostEnabled = flag
            } else {
                dawnBoostEnabled.toggle()
            }
            CoalHUD.shared.show(HUDMessage(title: dawnBoostEnabled ? "DAWN BOOST ON" : "DAWN BOOST OFF", subtitle: "Morning XDR EDR", lit: dawnBoostEnabled))
        case .setLoupe, .breath:
            break
        case let .setManual(kelvin, dim):
            if let kelvin {
                manualKelvinOffset = min(1200, max(-1200, kelvin - state.kelvin))
            }
            if let dim {
                manualDimOffset = min(0.35, max(-0.35, dim - state.dim))
            }
            tick()
        case .clearManual:
            resetManualOverride()
        case .status:
            writeStatusSnapshot(force: true)
        }
    }

    func installCLI() {
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ember-cli")
        let fallbackPath = "/usr/local/bin/ember"
        if FileManager.default.fileExists(atPath: source.path) {
            let cmd = "ln -sf \"\(source.path)\" \(fallbackPath)"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            cliStatusMessage = "Install command copied to clipboard."
        } else {
            let cmd = "ln -sf \"$(pwd)/scripts/ember-cli\" \(fallbackPath)"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            cliStatusMessage = "Copied: \(cmd)"
        }
    }

    func suspendDisplays() {
        screensAsleep = true
        preview = nil
        timer?.invalidate()
        timer = nil
        if !Self.isRunningTests {
            ambientSensor.stop()
            photonSampler.stop()
            OpticalApertureOverlay.shared.hideAll()
            DawnBoostEngine.shared.stop()
            fader.release(animated: false)
        }
    }

    func wakeDisplays() {
        screensAsleep = false
        screenWoke = true
        if !Self.isRunningTests {
            ambientSensor.start()
            if thermostatEnabled {
                photonSampler.start()
            }
            location.refresh()
        }
        tick()
    }

    /// Dim now: jump to the night light and hold it until the next wake time,
    /// for a dark room or a late start before the evening ramp.
    /// Returns false, changing nothing, while Ember is off, unlicensed or in setup.
    @discardableResult
    func nightNow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled, !needsOnboarding, !licenseLocked,
              let until = Schedule.nextWake(after: now, wake: wake, calendar: calendar) else { return false }
        preview = nil
        pausedUntil = nil
        nightUntil = until
        tick()
        return true
    }

    func endNightNow() {
        guard nightUntil != nil else { return }
        nightUntil = nil
        tick()
    }

    func pause(hours: Double) {
        preview = nil
        nightUntil = nil
        pausedUntil = Date().addingTimeInterval(hours * 3600)
        tick()
    }

    func addColorApp(bundleID: String, name: String) {
        guard !ColorApps.matches(bundleID: bundleID, additional: additionalColorApps) else { return }
        additionalColorApps[bundleID] = name
        saveColorApps()
    }

    func removeColorApp(bundleID: String) {
        guard additionalColorApps.removeValue(forKey: bundleID) != nil else { return }
        saveColorApps()
    }

    private func saveColorApps() {
        defaults.set(additionalColorApps, forKey: Keys.additionalColorApps)
        tick()
    }

    private var frontmostColorApp: String? {
        guard colorAppBypass else { return nil }
        return ColorApps.match(NSWorkspace.shared.frontmostApplication, additional: additionalColorApps)
    }

    /// Pause through the next sunrise, or the scheduled wake when there is no sunrise.
    func pauseUntilMorning(now: Date = Date(), calendar: Calendar = .current) {
        let today = solarCache.events(on: now, latitude: location.latitude,
                                      longitude: location.longitude, timeZone: calendar.timeZone)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)
        let nextSunrise = (today?.sunrise).flatMap { $0 > now ? $0 : nil } ?? tomorrow.flatMap {
            solarCache.events(on: $0, latitude: location.latitude,
                              longitude: location.longitude, timeZone: calendar.timeZone)?.sunrise
        }
        guard let until = nextSunrise ?? Schedule.nextWake(after: now, wake: wake, calendar: calendar) else { return }
        preview = nil
        nightUntil = nil
        pausedUntil = until
        tick()
    }

    func setOpenAtLogin(_ on: Bool) {
        guard !Self.isRunningTests else { return }
        loginError = nil
        if on, !Installation.isInApplications() {
            loginError = "Move Ember to Applications, then open that copy."
            return
        }
        do {
            try LoginItem.setEnabled(on)
        } catch {
            loginError = "Could not change this. Check Login Items."
        }
        refreshLoginStatus()
    }

    private func refreshLoginStatus() {
        let requested = LoginItem.isRequested
        let needsApproval = LoginItem.needsApproval
        if openAtLogin != requested {
            openAtLogin = requested
        }
        if loginNeedsApproval != needsApproval {
            loginNeedsApproval = needsApproval
        }
    }

    func resume() {
        pausedUntil = nil
        tick()
    }

    /// Show the light at `progress` (0 wake … 1 bed) of today's plan on the
    /// screen right away, so the whole curve can be tried in a few seconds.
    func scrub(to progress: Double, minute: Double? = nil) {
        guard isActive, !quitting, !screensAsleep else { return }
        let plan = state.plan
        let p = min(1, max(0, progress))
        let next = Schedule.state(elapsed: p * plan.awakeMinutes, plan: plan, strength: strength)
        preview = next
        previewMinute = minute
        if Self.isRunningTests {
            return
        }
        fader.snap(DisplayEngine.Target(next))
        roomSync.sync(RoomLightCommand(kelvin: next.kelvin, dim: next.dim, phase: next.phase, darkroom: darkroomEnabled))
    }

    /// Stop scrubbing; the screen eases back to now.
    func endScrub() {
        guard preview != nil else { return }
        preview = nil
        tick()
    }

    /// Close the panel and fade the screen back to true color, then exit.
    /// A warm screen snapping to white is the harshest moment Ember can cause.
    func quit() {
        guard !quitting else { return }
        quitting = true
        timer?.invalidate()
        photonSampler.stop()
        OpticalApertureOverlay.shared.hideAll()
        DawnBoostEngine.shared.stop()
        fader.release(seconds: DisplayFader.quitSeconds) {
            // Let the panel finish closing, even when there was nothing to fade.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                NSApp.terminate(nil)
            }
        }
        // Exit even if something cancels the fade; willTerminate restores.
        DispatchQueue.main.asyncAfter(deadline: .now() + DisplayFader.quitSeconds + 0.5) {
            NSApp.terminate(nil)
        }
    }

    func tick() {
        guard !applyingProfile, !quitting, !screensAsleep else { return }
        let now = Date()
        if let pausedUntil, pausedUntil <= now {
            self.pausedUntil = nil
        }
        if let nightUntil, nightUntil <= now {
            self.nightUntil = nil
        }
        let nextColor = frontmostColorApp
        if colorAppName != nextColor {
            colorAppName = nextColor
        }
        let nextSolar = solarCache.events(
            on: now,
            latitude: location.latitude,
            longitude: location.longitude
        )
        if solar != nextSolar {
            solar = nextSolar
        }
        let effectiveTimes = rhythm.effectiveSchedule(on: now, weekdayWake: wake, weekdayBed: bed)
        var nextState = Schedule.state(
            now: now,
            wake: effectiveTimes.wake,
            bed: effectiveTimes.bed,
            sunrise: solar?.sunrise,
            sunset: solar?.sunset,
            strength: strength
        )
        if nightUntil != nil, nextState.phase != .night {
            // Bedtime's light on today's plan: the night temperature and dim.
            nextState = Schedule.state(elapsed: nextState.plan.awakeMinutes, plan: nextState.plan, strength: strength)
        }
        if state != nextState {
            state = nextState
        }
        let elapsed = Schedule.minutesBetween(
            Schedule.wrap(Double(nextState.plan.wake.minutes)),
            Schedule.wrap(Schedule.minutes(in: now, calendar: .current))
        )
        let nextWindDown = rhythm.windDownCueEnabled ? WindDownCue.minutesBeforeBed(elapsed: elapsed, plan: nextState.plan) : nil
        if windDownMinutesRemaining != nextWindDown {
            windDownMinutesRemaining = nextWindDown
        }
        if !isActive, preview != nil {
            preview = nil
        }
        if Self.isRunningTests {
            return
        }
        let nextOverride = ContextMonitor.resolveOverride(
            cameraActive: contextMonitor.isCameraActive,
            cameraSafeEnabled: contextMonitor.cameraSafeEnabled,
            cinemaApp: contextMonitor.activeCinemaApp,
            cinemaModeEnabled: contextMonitor.cinemaModeEnabled,
            currentPhase: state.phase
        )
        if activeContextOverride != nextOverride {
            activeContextOverride = nextOverride
        }
        retuneTimer(now: now)
        let woke = screenWoke
        screenWoke = false
        if let preview {
            if woke {
                fader.snap(DisplayEngine.Target(preview))
            }
            return
        }
        guard isActive else {
            fader.release(animated: true)
            OpticalApertureOverlay.shared.hideAll()
            DawnBoostEngine.shared.stop()
            writeStatusSnapshot()
            return
        }
        NightShift.disable()
        if FluxGuard.quitIfRunning() {
            fluxQuit = true
        }
        // Step the Forger-Jewett-Kronauer Circadian Twin forward using measured m-EDI.
        let elapsedTwinHours = now.timeIntervalSince(circadianTwin.timestamp) / 3600.0
        if elapsedTwinHours > 1.0 / 60.0 && elapsedTwinHours < 48.0 {
            let ambientMEDI = ambientSensor.spectralSample?.melanopicEDI ?? (ambientSensor.lux.map { $0 * 0.62 } ?? 0.0)
            circadianTwin = CircadianTwin.step(
                state: circadianTwin,
                melanopicLux: max(ambientMEDI, retinalMelanopicEDI),
                durationHours: elapsedTwinHours
            )
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let bypassDisplayID = (colorAppBypass && colorAppName != nil)
            ? displayManager.displayIDForFrontmostApp(frontApp)
            : nil

        let displayInputs: [PhotonDisplayInput] = displayManager.displays.map { display in
            PhotonDisplayInput(
                id: display.id,
                primaries: display.primaries,
                override: display.override,
                estimatedMaxNits: HardwareBrightnessController.shared.estimatedCurrentNits(for: display.id),
                screenSample: photonSampler.samples[display.id]
            )
        }
        let kernelInputs = PhotonKernelInputs(
            now: now,
            calendar: .current,
            enabled: enabled,
            isPaused: isPaused,
            peekingTrueColor: peekingTrueColor,
            darkroomEnabled: darkroomEnabled,
            bradfordEnabled: bradfordColorMathEnabled,
            hardwareDimmingEnabled: hardwareDimmingEnabled,
            thermostatEnabled: thermostatEnabled,
            ambientFusionEnabled: ambientFusionEnabled,
            dawnBoostEnabled: dawnBoostEnabled,
            perDisplayBypassEnabled: perDisplayBypassEnabled,
            colorAppActive: colorAppName != nil,
            colorBypassDisplayID: bypassDisplayID,
            wake: effectiveTimes.wake,
            bed: effectiveTimes.bed,
            sunrise: solar?.sunrise,
            sunset: solar?.sunset,
            strength: strength,
            nightNowActive: nightUntil != nil,
            contextOverride: activeContextOverride,
            manualKelvinOffset: manualKelvinOffset,
            manualDimOffset: manualDimOffset,
            roomSample: ambientSensor.spectralSample ?? ambientSensor.lux.map { AmbientSpectralSample.from(lux: $0) },
            twin: circadianTwin,
            edrHeadroom: DawnBoostEngine.currentEDRHeadroom(),
            displays: displayInputs
        )
        let plan = PhotonKernel.evaluate(kernelInputs)
        let darkroom = darkroomEnabled && !peekingTrueColor
        let darkroomMix = darkroom ? 1.0 : 0.0
        let target = DisplayEngine.Target(
            kelvin: plan.baseTarget.kelvin,
            dim: plan.baseTarget.dim,
            darkroomMix: darkroomMix
        )

        if abs(retinalMelanopicEDI - plan.estimatedTotalMEDI) >= 0.25 {
            retinalMelanopicEDI = plan.estimatedTotalMEDI
        }
        if ceilingMelanopicEDI != plan.ceilingMEDI {
            ceilingMelanopicEDI = plan.ceilingMEDI
        }
        if abs(dawnBoostIntensity - plan.dawnBoostIntensity) >= 0.01 {
            dawnBoostIntensity = plan.dawnBoostIntensity
        }

        var perDisplayTargets: [CGDirectDisplayID: DisplayEngine.Target] = [:]
        var primariesMap: [CGDirectDisplayID: DisplayPrimaries] = [:]
        var anyThermostatAction = false
        for display in displayManager.displays {
            primariesMap[display.id] = display.primaries
            if let dPlan = plan.displayPlans[display.id] {
                let dMix = (darkroom && !DisplayEngine.isNeutral(dPlan.target)) ? 1.0 : 0.0
                perDisplayTargets[display.id] = DisplayEngine.Target(
                    kelvin: dPlan.target.kelvin,
                    dim: dPlan.target.dim,
                    darkroomMix: dMix
                )
                if dPlan.glareClamped || dPlan.darkContentRelief {
                    anyThermostatAction = true
                }
            } else {
                perDisplayTargets[display.id] = target
            }
        }
        // Keep RenderOptions.darkroom = false so DisplayFader smoothly cross-fades
        // `darkroomMix` (0...1) at 120 Hz instead of snapping green/blue to 0.
        let nextOptions = DisplayEngine.RenderOptions(
            darkroom: false,
            useBradford: bradfordColorMathEnabled,
            useHardwareDimming: hardwareDimmingEnabled,
            perDisplayTargets: perDisplayTargets,
            displayPrimaries: primariesMap
        )
        if lastRenderOptions != nextOptions {
            lastRenderOptions = nextOptions
            DisplayEngine.configure(nextOptions)
        }
        let transitionStyle: DisplayEngine.TransitionStyle
        if peekingTrueColor != lastPeekingState {
            transitionStyle = .peek
        } else if darkroom != lastDarkroomState
            || activeContextOverride != lastContextOverride
            || colorAppName != lastColorAppName
        {
            transitionStyle = .modeSwitch
        } else if anyThermostatAction || lastThermostatActive {
            transitionStyle = .thermostat
        } else {
            transitionStyle = .standard
        }
        lastPeekingState = peekingTrueColor
        lastDarkroomState = darkroom
        lastContextOverride = activeContextOverride
        lastColorAppName = colorAppName
        lastThermostatActive = anyThermostatAction

        if woke {
            fader.snap(target, perDisplay: perDisplayTargets)
        } else {
            fader.show(target, perDisplay: perDisplayTargets, style: transitionStyle)
        }
        OpticalApertureOverlay.shared.update(
            active: apertureModeEnabled && colorAppName != nil && !peekingTrueColor,
            apertureAppPID: frontApp?.processIdentifier,
            target: target,
            darkroom: darkroomEnabled && !peekingTrueColor
        )
        DawnBoostEngine.shared.update(intensity: plan.dawnBoostIntensity)
        let roomCommand = plan.roomCommand
        if lastRoomCommand != roomCommand {
            lastRoomCommand = roomCommand
            roomSync.sync(roomCommand)
        }
        contextMonitor.applySyncedAppearance(for: state.phase)
        writeStatusSnapshot()
    }

    private func writeStatusSnapshot(force: Bool = false) {
        let roundedKelvin = Int(state.kelvin.rounded())
        let roundedDim = Int((state.dim * 100).rounded())
        let roundedLux = ambientSensor.lux.map { Int($0.rounded()) }
        let fingerprint = "\(enabled)|\(isActive)|\(state.phase.rawValue)|\(roundedKelvin)|\(roundedDim)|\(strength.rawValue)|\(darkroomEnabled)|\(isPaused)|\(activeContextOverride == .cameraSafe)|\(roundedLux.map(String.init) ?? "nil")"
        guard force || lastStatusFingerprint != fingerprint else { return }
        lastStatusFingerprint = fingerprint
        CommandBridge.writeStatus(CommandBridge.StatusSnapshot(
            enabled: enabled,
            active: isActive,
            phase: state.phase.rawValue,
            kelvin: state.kelvin.rounded(),
            dim: state.dim,
            strength: strength.rawValue,
            darkroom: darkroomEnabled,
            paused: isPaused,
            cameraSafe: activeContextOverride == .cameraSafe,
            roomLux: ambientSensor.lux,
            roomCCT: ambientSensor.spectralSample?.cctKelvin,
            retinalMelanopicEDI: retinalMelanopicEDI,
            estimatedDLMOHour: circadianTwin.estimatedDLMOHour(),
            dawnBoostIntensity: dawnBoostIntensity,
            writePath: DisplayEngine.lastWritePath.rawValue,
            updatedAt: Date()
        ))
    }

    deinit {
        timer?.invalidate()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil {
            return true
        }
        if env["XCTestSessionIdentifier"] != nil {
            return true
        }
        if env["XCTestBundlePath"] != nil {
            return true
        }
        #if DEBUG
            // `-UITesting`: the `just e2e` launch smoke. No display, location, license or login-item changes.
            if ProcessInfo.processInfo.arguments.contains("-UITesting") {
                return true
            }
        #endif
        return ProcessInfo.processInfo.arguments.contains { $0.contains("xctest") }
    }()

    private func retuneTimer(now: Date) {
        let scheduled = Schedule.nextUpdate(after: now, plan: state.plan, active: isActive, pausedUntil: pausedUntil)
        let next = [scheduled, nightUntil].compactMap { $0 }.min()
        if let timer, timer.isValid, let next, abs(timer.fireDate.timeIntervalSince(next)) < 0.1 {
            return
        }
        timer?.invalidate()
        timer = nil
        guard let next else { return }
        let update = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        update.tolerance = min(0.8, next.timeIntervalSince(now) / 5)
        RunLoop.main.add(update, forMode: .common)
        timer = update
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping () -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in handler() }
        })
    }

    private func persistClock(_ time: ClockTime, key: String) {
        defaults.set(time.minutes, forKey: key)
    }

    private enum Keys {
        static let enabled = "enabled"
        static let wake = "wakeMinutes"
        static let bed = "bedMinutes"
        static let strength = "nightStrength"
        static let colorAppBypass = "colorAppBypass"
        static let darkroomEnabled = "darkroomEnabled"
        static let hardwareDimmingEnabled = "hardwareDimmingEnabled"
        static let bradfordColorMathEnabled = "bradfordColorMathEnabled"
        static let perDisplayBypassEnabled = "perDisplayBypassEnabled"
        static let ambientFusionEnabled = "ambientFusionEnabled"
        static let thermostatEnabled = "thermostatEnabled"
        static let apertureModeEnabled = "apertureModeEnabled"
        static let dawnBoostEnabled = "dawnBoostEnabled"
        static let additionalColorApps = "additionalColorApps"
        static let didShowSetup = "didShowSetup"
    }
}

/// A starting point; sleep times remain editable in the panel.
enum RecommendedProfile {
    static let wake = ClockTime(hour: 7, minute: 0)
    static let bed = ClockTime(hour: 23, minute: 0)
    static let strength = NightStrength.standard
}
