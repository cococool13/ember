import AppKit
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    // MARK: - Settings

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            if !enabled {
                pausedUntil = nil
                nightUntil = nil
            }
            tick()
            if enabled {
                catchUpLamps()
            } else {
                // Not before the tick: it ends a dial preview, and the lamps get their own light back.
                roomSync.cancelRetries()
            }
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

    /// Holding the peek hotkey opens a true color loupe at the pointer. Off, it shows the whole screen in true color.
    @Published var loupeModeEnabled: Bool {
        didSet { defaults.set(loupeModeEnabled, forKey: Keys.loupeModeEnabled); tick() }
    }

    // MARK: - Readings

    @Published private(set) var retinalMelanopicEDI: Double = 0
    @Published private(set) var ceilingMelanopicEDI: Double = 10_000
    @Published private(set) var dawnBoostIntensity: Double = 0
    /// The plan for each display as of now, and the light that makes. A dial preview isn't in it.
    @Published private(set) var lastDisplayPlans: [CGDirectDisplayID: PhotonDisplayPlan] = [:]
    /// The main display's light against its own white. Nothing is cut until there is a plan.
    @Published private(set) var spectralReading = SpectralScience.Reading(mDER: 1, melanopicCut: 0, rodCut: 0)
    @Published private(set) var circadianSummary: CircadianSummary
    /// Body clock, sleep pressure and the last week of light. Views that read it refresh with `circadianSummary`.
    private(set) var ledger: CircadianLedger

    var circadianTwin: CircadianTwinState {
        ledger.twin
    }

    // MARK: - State

    @Published private(set) var peekingTrueColor = false
    /// A candle breath is dimming the screen.
    @Published private(set) var isBreathing = false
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
                if let lamps = lampsAfterPreview {
                    lampsAfterPreview = nil
                    syncRoom(lamps)
                }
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
    private let clock: () -> Date
    private let ledgerStore: CircadianLedgerStore

    let location: LocationService
    let displayManager: DisplayManager
    let ambientSensor: AmbientLightSensor
    let photonSampler: ScreenPhotonSampler
    let roomSync: RoomLightSync
    let contextMonitor: ContextMonitor
    let rhythm: CircadianRhythm
    let hotkeys: GlobalHotkeys
    /// Keeps track of what the displays show.
    private(set) lazy var fader = DisplayFader(applyMultiDisplay: { [weak self] in
        self?.framesSent += 1
        self?.writeFrame($0, $1)
    })
    private(set) var timer: Timer?
    private var screensAsleep = false
    private var solarCache = Solar.DayCache()
    private var applyingProfile = false
    /// Wake or display reconfiguration invalidates what the fader last wrote.
    private var screenWoke = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    /// Displays in true color because of the app in front.
    private(set) var bypassedDisplayIDs: Set<CGDirectDisplayID> = []
    /// What the plan last asked of each display, and when a fade to that has to be over. Previews and pauses leave them alone.
    private var goals: [CGDirectDisplayID: DisplayEngine.Target] = [:]
    private var baseGoal = DisplayEngine.Target.neutral
    private var fadeEnds: TimeInterval = 0
    private var lastLook: Look?
    /// Smooths what the thermostat asks of each display. Empty while a fade leads.
    private(set) var thermostatHysteresis: [CGDirectDisplayID: ThermostatHysteresis] = [:]
    private(set) var thermostatClock: FrameClock?
    private(set) var breathClock: FrameClock?
    private var lastBreathDay: Date?
    /// These go up when a fade or a breath starts and with every frame, so they stand still at rest or when the clock is gone.
    private var framesSent = 0
    private var breathFramesSent = 0
    private(set) var lastRenderOptions: DisplayEngine.RenderOptions?
    private var lastPanels: [ManagedDisplay] = []
    private(set) var lastRoomCommand: RoomLightCommand?
    /// What the lamps go back to when the preview ends.
    private var lampsAfterPreview: RoomLightCommand?
    private var lastStatus: CommandBridge.StatusSnapshot?
    /// There was none on disk. It starts on the times in force once setup and license are done.
    private var isLedgerNew: Bool

    // What the Mac says, and what Ember sends it. Tests put their own here.
    var frontmostApp: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
    lazy var displaysShowing: (NSRunningApplication?) -> Set<CGDirectDisplayID> = { [displayManager] in
        displayManager.displayIDsForApp($0)
    }
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var secondsSinceInput: () -> TimeInterval = {
        // `kCGAnyInputEventType`
        CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? .infinity
    }
    var writeFrame: (DisplayEngine.Target, [CGDirectDisplayID: DisplayEngine.Target]?) -> Void = AppModel.isRunningTests
        ? { _, _ in }
        : { DisplayEngine.apply($0, perDisplay: $1) }
    lazy var sendToLamps: (RoomLightCommand, _ immediate: Bool) -> Void = { [roomSync] in roomSync.sync($0, immediate: $1) }
    var writeStatus: (CommandBridge.StatusSnapshot) -> Void = { CommandBridge.writeStatus($0) }
    var edrHeadroom: (_ pinned: Set<CGDirectDisplayID>) -> Double = { DawnBoostEngine.currentEDRHeadroom(pinned: $0) }
    var retryBrightness: () -> Void = { HardwareBrightnessController.shared.retryRestores() }
    var showNote: (HUDMessage, TimeInterval) -> Void = { CoalHUD.shared.show($0, duration: $1) }
    var terminate: () -> Void = { NSApp.terminate(nil) }

    /// Tests end a tick before it reaches the displays. One that wants the whole tick turns this off.
    var skipsDisplays = AppModel.isRunningTests

    var isTimedPause: Bool {
        if let pausedUntil, pausedUntil > clock() {
            return true
        }
        return false
    }

    var isPaused: Bool {
        if isTimedPause {
            return true
        }
        if colorAppName != nil, !apertureModeEnabled {
            // Multi-display Macs with per-display bypass keep other screens warm.
            return !(perDisplayBypassEnabled && displayManager.displays.count > 1)
        }
        return false
    }

    /// Setup is done and there is a license. Until then Ember neither touches the displays nor records the light.
    private var isSetUp: Bool {
        !needsOnboarding && !licenseLocked
    }

    var isActive: Bool {
        enabled && isSetUp && !isPaused
    }

    var isLoupeActive: Bool {
        peekingTrueColor && loupeModeEnabled
    }

    // MARK: - Launch

    init(
        defaults: UserDefaults = .standard,
        licenseLocked: Bool = true,
        clock: @escaping () -> Date = { Date() },
        ledgerStore: CircadianLedgerStore = .standard,
        roomSync: RoomLightSync? = nil
    ) {
        self.defaults = defaults
        self.licenseLocked = licenseLocked
        self.clock = clock
        self.ledgerStore = ledgerStore
        needsOnboarding = !defaults.bool(forKey: Keys.didShowSetup)
        location = LocationService(defaults: defaults)
        displayManager = DisplayManager(defaults: defaults)
        ambientSensor = AmbientLightSensor()
        photonSampler = ScreenPhotonSampler()
        self.roomSync = roomSync ?? RoomLightSync(defaults: defaults)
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
        loupeModeEnabled = defaults.object(forKey: Keys.loupeModeEnabled) as? Bool ?? false
        let now = clock()
        let saved = ledgerStore.load()
        isLedgerNew = saved == nil
        let ledger = saved ?? Self.newLedger(at: now, wake: wake, bed: bed, rhythm: rhythm)
        self.ledger = ledger
        let home = Self.habits(on: now, wake: wake, bed: bed, rhythm: rhythm).home
        circadianSummary = ledger.summary(at: now, habit: home, travel: rhythm.travelPlan)
        additionalColorApps = defaults.dictionary(forKey: Keys.additionalColorApps) as? [String: String] ?? [:]
        state = Schedule.state(now: now, wake: wake, bed: bed, sunrise: nil, sunset: nil, strength: strength)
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
        // Off or asleep there may have been no tick for hours, and a Shortcut reads what it finds.
        current.tick()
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
            guard let self, self.enabled, self.isSetUp,
                  self.colorApp(self.frontmostApp()) != self.colorAppName else { return }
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
            self?.screenParametersChanged()
        }
        observe(NotificationCenter.default, .NSSystemClockDidChange) { [weak self] in self?.clockChanged() }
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
        lastPanels = panels
        rhythm.checkTimezoneJump()
        ambientSensor.start()
        if thermostatEnabled {
            photonSampler.start()
        }
        contextMonitor.start()
        wireSubsystems()
    }

    func wireSubsystems() {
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
        // Lamps that were just switched on haven't heard the last command. `objectWillChange` can't tell that from a lamp's reply.
        roomSync.$enabled.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.lastRoomCommand = nil
            self?.tick()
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

    // MARK: - Hotkeys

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
                startNightNow()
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
            showNote(HUDMessage(title: "DARKROOM OFF", subtitle: ControlFormat.kelvin(state.kelvin), lit: isActive), 1.4)
        }
    }

    // MARK: - Peek and nudges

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
        showNote(HUDMessage(
            title: ControlFormat.kelvin(effectiveK),
            subtitle: manualKelvinOffset == 0 ? "Scheduled" : "\(ControlFormat.kelvinOffset(manualKelvinOffset)) offset",
            lit: true,
            progress: progress
        ), 1.4)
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

    // MARK: - Commands

    func handleCommand(_ command: EmberCommand) {
        switch command {
        case let .pause(hours):
            pause(hours: hours)
            let label = hours.rounded() == hours ? "\(Int(hours))h" : String(format: "%.1fh", hours)
            CoalHUD.shared.show(HUDMessage(title: "PAUSED", subtitle: label, lit: false))
        case .pauseUntilMorning:
            pauseUntilMorning()
            CoalHUD.shared.show(HUDMessage(title: "PAUSED", subtitle: "Until morning", lit: false))
        case .resume:
            resume()
            CoalHUD.shared.show(HUDMessage(title: "RESUMED", subtitle: state.phase.title, lit: true))
        case .nightNow:
            startNightNow()
        case .endNightNow:
            endNightNow()
            CoalHUD.shared.show(HUDMessage(title: "SCHEDULED", subtitle: state.phase.title, lit: true))
        case let .setEnabled(on):
            enabled = on
            CoalHUD.shared.show(HUDMessage(title: on ? "EMBER ON" : "EMBER OFF", lit: on))
        case let .setStrength(newStrength):
            strength = newStrength
            showNote(HUDMessage(
                title: newStrength.label.uppercased(), subtitle: ControlFormat.kelvin(newStrength.nightKelvin), lit: true
            ), 1.4)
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
        case let .setLoupe(flag):
            loupeModeEnabled = flag ?? !loupeModeEnabled
            let key = EmberHotkeyAction.peekTrueColor.shortcutLabel
            showNote(HUDMessage(
                title: loupeModeEnabled ? "LOUPE ON" : "LOUPE OFF",
                subtitle: "Hold \(key) for \(loupeModeEnabled ? "a circle of true color" : "true color everywhere")",
                lit: loupeModeEnabled
            ), 1.4)
        case .breath:
            previewCandleBreath()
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
            tick()
            writeStatusSnapshot(force: true)
        }
    }

    // MARK: - Candle breath

    /// Off, paused, over a color app, or while true color is held: the screen isn't Ember's to dim then, or to try a light on.
    private var ownsScreen: Bool {
        isActive && colorAppName == nil && !peekingTrueColor && !screensAsleep && !quitting
    }

    /// Plays the bedtime breath now. Returns false, with a note on screen that says why, when it can't.
    @discardableResult
    func previewCandleBreath(_ wave: CandleBreathWave = .bedtime) -> Bool {
        let obstacle: String
        if !ownsScreen {
            let isRunning = enabled && isSetUp && !isTimedPause
            obstacle = isRunning ? "Not while true color is showing" : "Ember is off or paused"
        } else if reduceMotion() {
            obstacle = "Off while Reduce Motion is on"
        } else {
            breathe(wave)
            return true
        }
        showNote(HUDMessage(title: "CANDLE BREATH", subtitle: obstacle, lit: false), 1.4)
        return false
    }

    /// Once a day, in the first seconds of bedtime. With Reduce Motion on, a quiet note instead.
    private func breatheAtBedtime(now: Date) {
        let day = Calendar.current.startOfDay(for: now)
        guard lastBreathDay != day, ownsScreen, preview == nil, activeContextOverride == .none else { return }
        lastBreathDay = day
        if reduceMotion() {
            showNote(HUDMessage(title: "BEDTIME", subtitle: state.plan.bed.label), 5)
        } else {
            breathe(.bedtime)
        }
    }

    private func breathe(_ wave: CandleBreathWave) {
        guard !isBreathing else { return }
        isBreathing = true
        driveBreath(wave)
    }

    /// Stops a breath and eases the screen back up, so a peek or a pause never snaps.
    func cancelCandleBreath() {
        guard breathClock != nil else { return }
        if isBreathing {
            isBreathing = false
        }
        driveBreath(nil)
    }

    /// Plays `wave`, or nothing, once per frame and then puts full brightness back. Whatever dim an interrupted breath left behind
    /// eases away over the first 0.3 s.
    private func driveBreath(_ wave: CandleBreathWave?) {
        breathClock?.stop()
        let recovery = 0.3
        let seconds = max(recovery, wave?.duration ?? 0)
        let leftover = 1 - DisplayEngine.currentBreathMultiplier
        let start = ProcessInfo.processInfo.systemUptime
        breathFramesSent += 1
        breathClock = FrameClock { [weak self] in
            guard let self else {
                DisplayEngine.setBreath(1)
                return false
            }
            self.breathFramesSent += 1
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            guard elapsed < seconds else {
                self.endBreath()
                return false
            }
            let recovered = 1 - leftover * (1 - DisplayFader.smootherstep(elapsed / recovery))
            let brightness = recovered * (wave?.brightness(at: elapsed) ?? 1)
            // In steps of 0.001. `setBreath` skips a change under 0.0005, and at 120 Hz most are: sent as they come, they would
            // go missing and leave the screen 9% dim for good.
            DisplayEngine.setBreath((brightness * 1000).rounded() / 1000)
            return true
        }
    }

    private func endBreath() {
        breathClock?.stop()
        breathClock = nil
        DisplayEngine.setBreath(1)
        if isBreathing {
            isBreathing = false
        }
    }

    // MARK: - Command line tool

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

    // MARK: - Sleep and wake

    func suspendDisplays() {
        screensAsleep = true
        preview = nil
        // The key can come up while nothing is listening.
        setPeekingTrueColor(false)
        endBreath()
        leavePlan()
        // The tint and the lowered backlight stay. macOS says this just as the panels go dark, and by then a monitor may not take its
        // own brightness back anymore. At night it would also wake up bright.
        fader.cancel()
        timer?.invalidate()
        timer = nil
        roomSync.cancelRetries()
        if !Self.isRunningTests {
            HardwareBrightnessController.shared.noteUserChanges()
        }
        closeLedger()
        if !Self.isRunningTests {
            ambientSensor.stop()
            photonSampler.stop()
            OpticalApertureOverlay.shared.hideAll()
            // A fade would run on a clock that stops with the display, and leave the halo up for when it wakes.
            DawnBoostEngine.shared.stop(animated: false)
        }
    }

    func wakeDisplays() {
        screensAsleep = false
        screenWoke = true
        retryBrightness()
        if !Self.isRunningTests {
            ambientSensor.start()
            if thermostatEnabled {
                photonSampler.start()
            }
            location.refresh()
            // A monitor is without its brightness control for a moment now, and macOS doesn't always say when it is back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.displayManager.refreshDisplays()
            }
        }
        tick()
        catchUpLamps()
    }

    /// A timer counts down the time that was left when it was set. After the clock has moved it still has the right date on it, and goes
    /// off that much too late or too early.
    func clockChanged() {
        timer?.invalidate()
        timer = nil
        tick()
    }

    // MARK: - Night light and pause

    /// Dim now: jump to the night light and hold it until the next wake time,
    /// for a dark room or a late start before the evening ramp.
    /// Returns false, changing nothing, while Ember is off, unlicensed or in setup.
    @discardableResult
    func nightNow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled, isSetUp,
              let until = Schedule.nextWake(after: now, wake: wake, calendar: calendar) else { return false }
        preview = nil
        pausedUntil = nil
        nightUntil = until
        tick()
        return true
    }

    /// With a note on screen, but only when night light is really on.
    private func startNightNow() {
        if nightNow(now: clock()) {
            showNote(HUDMessage(title: "NIGHT LIGHT", subtitle: "Until \(wake.label)", lit: true), 1.4)
        }
    }

    func endNightNow() {
        guard nightUntil != nil else { return }
        nightUntil = nil
        tick()
    }

    func pause(hours: Double) {
        preview = nil
        nightUntil = nil
        pausedUntil = clock().addingTimeInterval(hours * 3600)
        tick()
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

    func resume() {
        pausedUntil = nil
        tick()
    }

    // MARK: - Color apps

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

    private func colorApp(_ app: NSRunningApplication?) -> String? {
        guard colorAppBypass else { return nil }
        return ColorApps.match(app, additional: additionalColorApps)
    }

    // MARK: - Login item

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

    // MARK: - Preview

    /// Show the light at `progress` (0 wake … 1 bed) of today's plan on the
    /// screen right away, so the whole curve can be tried in a few seconds.
    /// Never over a color app, not even on a display it isn't on.
    func scrub(to progress: Double, minute: Double? = nil) {
        guard ownsScreen else { return }
        let plan = state.plan
        let p = min(1, max(0, progress))
        let next = Schedule.state(elapsed: p * plan.awakeMinutes, plan: plan, strength: strength)
        if preview == nil {
            lampsAfterPreview = lastRoomCommand
        }
        preview = next
        previewMinute = minute
        if isBreathing {
            cancelCandleBreath()
        }
        if skipsDisplays {
            return
        }
        showPreview(next)
        syncRoom(RoomLightCommand(
            kelvin: next.kelvin,
            dim: next.dim,
            phase: next.phase,
            darkroom: darkroomEnabled && !DisplayEngine.isNeutral(DisplayEngine.Target(next))
        ))
    }

    /// Puts `state` on every display, with Darkroom's red and each display's own pin and offsets.
    private func showPreview(_ state: LightState) {
        leavePlan()
        // The halo is for this morning, and the preview can be of tonight.
        DawnBoostEngine.shared.stop()
        configureEngine()
        var target = DisplayEngine.Target(state)
        if darkroomEnabled, !DisplayEngine.isNeutral(target) {
            target.darkroomMix = 1
        }
        var perDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:]
        for display in displayManager.displays {
            perDisplay[display.id] = displayManager.effectiveTarget(
                for: display.id,
                baseTarget: target,
                colorBypassDisplayIDs: [],
                perDisplayBypass: perDisplayBypassEnabled,
                colorAppActive: false
            )
        }
        fader.snap(target, perDisplay: perDisplay)
    }

    /// Stop scrubbing; the screen eases back to now.
    func endScrub() {
        guard preview != nil else { return }
        preview = nil
        tick()
    }

    // MARK: - Quit

    /// Close the panel and fade the screen back to true color, then exit.
    /// A warm screen snapping to white is the harshest moment Ember can cause.
    func quit() {
        guard !quitting else { return }
        quitting = true
        preview = nil
        setPeekingTrueColor(false)
        cancelCandleBreath()
        leavePlan()
        timer?.invalidate()
        photonSampler.stop()
        lowerVeil()
        DawnBoostEngine.shared.stop()
        fader.release(seconds: DisplayFader.quitSeconds) {
            // Let the panel finish closing, even when there was nothing to fade.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                self.terminate()
            }
        }
        // Exit even if something cancels the fade; willTerminate restores.
        DispatchQueue.main.asyncAfter(deadline: .now() + DisplayFader.quitSeconds + 0.5) {
            self.terminate()
        }
    }

    // MARK: - Tick

    /// Brings Ember up to date: the schedule, the readings and the ledger, then the lamps and the displays.
    func tick(now: Date? = nil) {
        guard !applyingProfile, !quitting else { return }
        let now = now ?? clock()
        let app = frontmostApp()
        updateSchedule(now: now, frontmost: app)
        guard !screensAsleep, !skipsDisplays else {
            // Nothing to show and nothing to measure, but the day and the body clock go on.
            refreshSummary(now: now)
            return
        }
        let plan = updatePlan(now: now, frontmost: app)
        retuneTimer(now: now, plan: plan)
        let woke = screenWoke
        screenWoke = false
        if woke {
            // The display that paced the breath may be gone, and its dim would stay.
            cancelCandleBreath()
        }
        if enabled, isSetUp {
            let lamps = lampCommand(plan, now: now)
            if preview == nil {
                syncRoom(lamps)
            } else {
                lampsAfterPreview = lamps
            }
        }
        if let preview {
            showPreview(preview)
            return
        }
        guard isActive else {
            leavePlan()
            fader.release(animated: !woke)
            lowerVeil()
            DawnBoostEngine.shared.stop()
            writeStatusSnapshot()
            return
        }
        if !Self.isRunningTests {
            NightShift.disable()
            if FluxGuard.quitIfRunning() {
                fluxQuit = true
            }
        }
        let veiled = veiledDisplayIDs
        show(plan, veiled: veiled, woke: woke)
        let loupeActive = isLoupeActive && !veiled.isEmpty
        OpticalApertureOverlay.shared.update(
            active: (showsApertures || loupeActive) && !veiled.isEmpty,
            apertureAppPID: showsApertures ? app?.processIdentifier : nil,
            target: plan.surroundTarget,
            darkroom: plan.surroundTarget.darkroomMix > 0,
            displayIDs: veiled,
            loupeActive: loupeActive,
            // With a point of its own the loupe would stay there until the next tick.
            loupePoint: nil
        )
        DawnBoostEngine.shared.update(intensity: plan.dawnBoostIntensity, pinned: pinnedDisplayIDs)
        contextMonitor.applySyncedAppearance(for: state.phase)
        writeStatusSnapshot()
    }

    /// Everything that doesn't need a display: the clock, the sun, the app in front and what they call off.
    private func updateSchedule(now: Date, frontmost app: NSRunningApplication?) {
        if let pausedUntil, pausedUntil <= now {
            self.pausedUntil = nil
        }
        if let nightUntil, nightUntil <= now {
            self.nightUntil = nil
        }
        let nextColor = colorApp(app)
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
        let nextOverride = ContextMonitor.resolveOverride(
            cameraActive: contextMonitor.isCameraActive,
            cameraSafeEnabled: contextMonitor.cameraSafeEnabled,
            cinemaApp: contextMonitor.activeCinemaApp,
            cinemaModeEnabled: contextMonitor.cinemaModeEnabled,
            appProfile: contextMonitor.activeAppProfile,
            currentPhase: state.phase
        )
        if activeContextOverride != nextOverride {
            activeContextOverride = nextOverride
        }
        if preview != nil, !ownsScreen {
            preview = nil
        }
        if isBreathing, !ownsScreen {
            cancelCandleBreath()
        }
        let elapsed = Schedule.minutesBetween(
            Schedule.wrap(Double(nextState.plan.wake.minutes)),
            Schedule.wrap(Schedule.minutes(in: now, calendar: .current))
        )
        let nextWindDown = rhythm.windDownCueEnabled ? WindDownCue.minutesBeforeBed(elapsed: elapsed, plan: nextState.plan) : nil
        if windDownMinutesRemaining != nextWindDown {
            windDownMinutesRemaining = nextWindDown
        }
        if rhythm.windDownCueEnabled, WindDownCue.isBedtimeBreathWindow(elapsed: elapsed, plan: nextState.plan) {
            breatheAtBedtime(now: now)
        }
    }

    // MARK: - Plan

    /// Works out the light for every display, publishes what it does and records it. Runs while Ember is paused or off too:
    /// the screen still lights the eye then, and an evening in true color belongs on record.
    private func updatePlan(now: Date, frontmost app: NSRunningApplication?) -> PhotonPlan {
        let habit = Self.habits(on: now, wake: wake, bed: bed, rhythm: rhythm).lived
        if isSetUp {
            if isLedgerNew {
                isLedgerNew = false
                ledger = Self.newLedger(at: now, wake: wake, bed: bed, rhythm: rhythm)
            }
            // The light since the last tick goes in first, so the plan starts from the body clock as it is now.
            ledger.advance(to: now, holding: nil, habit: habit)
        }
        // Before the plan, which goes by the light this trip asks for. The last summary can be from before the Mac slept.
        refreshSummary(now: now)
        updateBypassedDisplays(frontmost: app)
        let plan = PhotonKernel.evaluate(kernelInputs(now: now))
        publish(plan)
        if isSetUp {
            ledger.advance(to: now, holding: lightSample(plan, now: now, habit: habit), habit: habit)
            ledgerStore.save(ledger)
        }
        return plan
    }

    private func updateBypassedDisplays(frontmost app: NSRunningApplication?) {
        let colorAppActive = enabled && isSetUp && colorAppName != nil
        let hosts = colorAppActive ? displaysShowing(app) : []
        bypassedDisplayIDs = Set(displayManager.displays.map(\.id).filter {
            ColorBypass.applies(to: $0, hosts: hosts, perDisplay: perDisplayBypassEnabled, colorAppActive: colorAppActive)
        })
        displayManager.updateBypassState(bypassedIDs: bypassedDisplayIDs)
    }

    /// Color app windows keep true color and the screen around them stays warm. A peek shows all of it, a loupe only its circle.
    var showsApertures: Bool {
        apertureModeEnabled && !bypassedDisplayIDs.isEmpty && (!peekingTrueColor || isLoupeActive)
    }

    /// Displays that are in true color and should still look warm, around an aperture or the loupe. Never one that is pinned to
    /// true color, and never a tint over a color app that has no aperture.
    var veiledDisplayIDs: Set<CGDirectDisplayID> {
        Set(displayManager.displays.filter { display in
            !display.override.pinnedTrueColor
                && (bypassedDisplayIDs.contains(display.id) ? showsApertures : isLoupeActive && !showsApertures)
        }.map(\.id))
    }

    private var pinnedDisplayIDs: Set<CGDirectDisplayID> {
        Set(displayManager.displays.filter(\.override.pinnedTrueColor).map(\.id))
    }

    private func kernelInputs(now: Date) -> PhotonKernelInputs {
        PhotonKernelInputs(
            now: now,
            calendar: .current,
            enabled: enabled && isSetUp,
            isPaused: isPaused,
            // With apertures up, the loupe stays on their displays and the others keep their tint.
            peekingTrueColor: peekingTrueColor && !showsApertures,
            darkroomEnabled: darkroomEnabled,
            bradfordEnabled: bradfordColorMathEnabled,
            hardwareDimmingEnabled: hardwareDimmingEnabled,
            thermostatEnabled: thermostatEnabled,
            ambientFusionEnabled: ambientFusionEnabled,
            // On a trip the morning can be the very light to stay out of.
            dawnBoostEnabled: dawnBoostEnabled && circadianSummary.prescription?.avoid.contains(now) != true,
            perDisplayBypassEnabled: perDisplayBypassEnabled,
            colorAppActive: colorAppName != nil,
            colorBypassDisplayID: nil,
            wake: state.plan.wake,
            bed: state.plan.bed,
            sunrise: solar?.sunrise,
            sunset: solar?.sunset,
            strength: strength,
            nightNowActive: nightUntil != nil,
            contextOverride: activeContextOverride,
            manualKelvinOffset: manualKelvinOffset,
            manualDimOffset: manualDimOffset,
            roomSample: ambientSensor.spectralSample,
            twin: ledger.twin,
            edrHeadroom: edrHeadroom(pinnedDisplayIDs),
            displays: displayManager.displays.map { display in
                PhotonDisplayInput(
                    id: display.id,
                    primaries: display.primaries,
                    override: display.override,
                    // Before Ember's dimming. Read off the backlight Ember has lowered, the dim would count twice.
                    estimatedMaxNits: HardwareBrightnessController.shared.baselineNits(for: display.id),
                    screenSample: screenSample(for: display.id)
                )
            },
            colorBypassDisplayIDs: bypassedDisplayIDs
        )
    }

    /// The sampler only runs for the thermostat. What it saw before that was turned off says nothing about now.
    private func screenSample(for displayID: CGDirectDisplayID) -> ScreenLuminanceSample? {
        thermostatEnabled ? photonSampler.samples[displayID] : nil
    }

    private func publish(_ plan: PhotonPlan) {
        if abs(retinalMelanopicEDI - plan.estimatedTotalMEDI) >= 0.25 {
            retinalMelanopicEDI = plan.estimatedTotalMEDI
        }
        if ceilingMelanopicEDI != plan.ceilingMEDI {
            ceilingMelanopicEDI = plan.ceilingMEDI
        }
        if abs(dawnBoostIntensity - plan.dawnBoostIntensity) >= 0.01 {
            dawnBoostIntensity = plan.dawnBoostIntensity
        }
        if lastDisplayPlans != plan.displayPlans {
            lastDisplayPlans = plan.displayPlans
        }
        // AppKit lists the display with the menu bar first.
        if let main = displayManager.displays.first, let light = plan.displayPlans[main.id]?.light {
            let reading = SpectralScience.reading(light, SpectralScience.weights(for: main.primaries))
            if spectralReading != reading {
                spectralReading = reading
            }
        }
    }

    // MARK: - Room lamps

    /// The lamps get what the schedule, the room and the user's nudges ask for. A pause, a movie, a call, a peek or a color app
    /// only changes the screen. Darkroom reaches both: the switch, or the profile of the app in front.
    private func lampCommand(_ plan: PhotonPlan, now: Date) -> RoomLightCommand {
        var lamps = plan.roomCommand
        if isPaused {
            // A paused plan is daylight throughout, and the pause is for the screens.
            var inputs = kernelInputs(now: now)
            inputs.isPaused = false
            inputs.displays = []
            lamps = PhotonKernel.evaluate(inputs).roomCommand
        }
        // Like the switch, the profile only turns a tint red.
        let hasTint = !DisplayEngine.isNeutral(DisplayEngine.Target(kelvin: lamps.kelvin, dim: lamps.dim))
        lamps.darkroom = lamps.darkroom || (activeContextOverride.isDarkroom && hasTint)
        return lamps
    }

    private func syncRoom(_ command: RoomLightCommand) {
        guard command != lastRoomCommand else { return }
        lastRoomCommand = command
        // There is no later to wait for when Ember quits.
        sendToLamps(command, quitting)
    }

    /// A lamp that Ember gave up on, for good or when it was turned off or the displays went to sleep, gets the last command after
    /// all.
    private func catchUpLamps() {
        if enabled, isSetUp {
            roomSync.catchUp()
        }
    }

    // MARK: - Ledger

    /// How often Ember looks at steady light, and how recent any input has to be for somebody to be up. The ledger lets one
    /// reading stand in for two hours at most, but somebody who goes to bed shouldn't count as up for that long.
    private static let readingInterval: TimeInterval = 600

    /// `lived` is the schedule of that day, weekend and travel shift included, for `advance`. `home` leaves the travel shift out,
    /// because `summary` adds it. On a trip that is the weekday schedule all week, or the light plan's goal would move at the
    /// weekend.
    private static func habits(
        on date: Date, wake: ClockTime, bed: ClockTime, rhythm: CircadianRhythm
    ) -> (lived: LightHabit, home: LightHabit) {
        let times = rhythm.effectiveSchedule(on: date, weekdayWake: wake, weekdayBed: bed)
        let lived = LightHabit(wake: times.wake, bed: times.bed, calendar: .current)
        return (lived, rhythm.travelPlan == nil ? lived : LightHabit(wake: wake, bed: bed, calendar: .current))
    }

    /// Starts on weekdays, with a trip that is already entered: most days are weekdays, and a body clock seeded on weekend times
    /// would take a week to come back.
    private static func newLedger(at now: Date, wake: ClockTime, bed: ClockTime, rhythm: CircadianRhythm) -> CircadianLedger {
        let times = rhythm.travelPlan?.adjustedTimes(on: now, wake: wake, bed: bed) ?? (wake: wake, bed: bed)
        return .seeded(at: now, habit: LightHabit(wake: times.wake, bed: times.bed, calendar: .current))
    }

    /// The light in force until the next tick, or nil without a room reading: half the light at the eye would be a guess.
    private func lightSample(_ plan: PhotonPlan, now: Date, habit: LightHabit) -> LightSample? {
        guard ambientSensor.spectralSample != nil else { return nil }
        let glare = plan.displayPlans.map { id, display in
            (screenSample(for: id) ?? .neutralDesktop).glareScore * display.target.dim
        }
        return LightSample(
            medi: plan.estimatedTotalMEDI,
            glare: glare.max() ?? 0,
            ceiling: plan.ceilingMEDI,
            phase: plan.lightState.phase,
            // A display left on overnight isn't somebody up. Somebody typing at 2:00 is.
            isAwake: habit.isAwake(at: now) || secondsSinceInput() < Self.readingInterval
        )
    }

    private func refreshSummary(now: Date) {
        let home = Self.habits(on: now, wake: wake, bed: bed, rhythm: rhythm).home
        let summary = ledger.summary(at: now, habit: home, travel: rhythm.travelPlan)
        if circadianSummary != summary {
            circadianSummary = summary
        }
    }

    /// Records the light up to `now` and puts the ledger on disk. For when Ember stops watching: the displays sleep or it quits.
    func closeLedger() {
        guard isSetUp else { return }
        let now = clock()
        ledger.advance(to: now, holding: nil, habit: Self.habits(on: now, wake: wake, bed: bed, rhythm: rhythm).lived)
        ledgerStore.save(ledger)
        ledgerStore.flushSave()
    }

    // MARK: - Displays

    /// What decides the light apart from the clock, the room and what is on screen. A change here is one somebody made or
    /// expects to see, so it fades in whole.
    private struct Look: Equatable {
        var peeking: Bool
        var darkroom: Bool
        var context: ContextOverride
        var colorApp: String?
        var bypassed: Set<CGDirectDisplayID>
        var veiled: Set<CGDirectDisplayID>
        /// By display, so plugging one in or out is a new look too.
        var overrides: [CGDirectDisplayID: DisplayProfileOverride]
        var strength: NightStrength
        var nightNow: Bool
        var kelvinOffset: Double
        var dimOffset: Double
        var thermostat: Bool

        func transition(from last: Look?) -> DisplayEngine.TransitionStyle {
            guard let last else { return peeking ? .peek : .standard }
            // The veil comes and goes in a fifth of a second. A slower screen would flash bright before it is warm again.
            if peeking != last.peeking || veiled != last.veiled {
                return .peek
            }
            if darkroom != last.darkroom || context != last.context || colorApp != last.colorApp || bypassed != last.bypassed {
                return .modeSwitch
            }
            return thermostat || last.thermostat ? .thermostat : .standard
        }
    }

    /// Puts the plan on the displays. A new look fades in, and a display that just woke gets it at once. After that the
    /// thermostat, when it is on, leads each display through its hysteresis.
    private func show(_ plan: PhotonPlan, veiled: Set<CGDirectDisplayID>, woke: Bool) {
        configureEngine()
        // `isNeutral` allows a hair. The hysteresis only lets exact neutral through its deadband.
        let targets = plan.displayPlans.mapValues { DisplayEngine.isNeutral($0.target) ? .neutral : $0.target }
        let look = Look(
            peeking: peekingTrueColor,
            darkroom: darkroomEnabled,
            context: activeContextOverride,
            colorApp: colorAppName,
            bypassed: bypassedDisplayIDs,
            veiled: veiled,
            overrides: Dictionary(uniqueKeysWithValues: displayManager.displays.map { ($0.id, $0.override) }),
            strength: strength,
            nightNow: nightUntil != nil,
            kelvinOffset: manualKelvinOffset,
            dimOffset: manualDimOffset,
            thermostat: thermostatEnabled
        )
        var style = DisplayEngine.TransitionStyle.standard
        var isOverdue = false
        if woke || look != lastLook {
            style = look.transition(from: lastLook)
            leavePlan()
            lastLook = look
            // Left alone, the fader would go on with a fade to the same light, at its old pace and even when its clock is gone.
            fader.cancel()
        } else if isFading {
            // It gets there. The schedule moving on by a hair is no reason to start over, and `retuneTimer` sees to the rest.
            guard targets.contains(where: { $1.distance(to: goals[$0] ?? .neutral) >= DisplayFader.snapThreshold }) else { return }
            style = thermostatEnabled ? .thermostat : .standard
        } else if thermostatHysteresis.isEmpty, !hasArrived {
            // The display that paced the fade is gone.
            isOverdue = true
        } else if thermostatEnabled {
            followThermostat(to: targets, base: plan.baseTarget)
            return
        }
        goals = targets
        baseGoal = plan.baseTarget
        // With nothing to tint, the displays go back to their own profile. Given neutral targets instead, the fader would write
        // neutral frames for 1.8 s on every tick, all day long.
        let isNeutral = !targets.isEmpty && targets.values.allSatisfy { $0 == .neutral }
        let base = isNeutral ? .neutral : baseGoal
        let perDisplay = isNeutral ? [:] : targets
        if woke || isOverdue {
            fader.snap(base, perDisplay: perDisplay)
        } else {
            fadeEnds = ProcessInfo.processInfo.systemUptime + style.duration + 0.5
            if isFading {
                framesSent += 1
            }
            fader.show(base, perDisplay: perDisplay, style: style)
        }
    }

    /// Whether the displays show `goals`, to the bit. Says nothing once something other than the plan is on screen.
    private var hasArrived: Bool {
        goals.allSatisfy { (fader.shownPerDisplay[$0] ?? .neutral) == $1 }
    }

    /// Whether the plan is still fading in.
    private var isFading: Bool {
        lastLook != nil && thermostatHysteresis.isEmpty && !hasArrived && ProcessInfo.processInfo.systemUptime < fadeEnds
    }

    /// Gives every display its new target, then steps them once per frame until all have settled. Takes over from where the last
    /// fade was heading.
    private func followThermostat(to targets: [CGDirectDisplayID: DisplayEngine.Target], base: DisplayEngine.Target) {
        if thermostatHysteresis.isEmpty {
            thermostatHysteresis = goals.mapValues(ThermostatHysteresis.init(shown:))
        }
        goals = targets
        baseGoal = base
        stepThermostat(elapsed: 0)
        guard thermostatClock == nil, !hasThermostatSettled else { return }
        var last = ProcessInfo.processInfo.systemUptime
        thermostatClock = FrameClock { [weak self] in
            guard let self else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            self.stepThermostat(elapsed: now - last)
            last = now
            self.fader.snap(self.baseGoal, perDisplay: self.thermostatHysteresis.mapValues(\.shown))
            if self.hasThermostatSettled {
                self.thermostatClock = nil
                return false
            }
            return true
        }
    }

    private func stepThermostat(elapsed: TimeInterval) {
        for (id, goal) in goals {
            thermostatHysteresis[id]?.step(toward: goal, elapsed: elapsed)
        }
    }

    private var hasThermostatSettled: Bool {
        thermostatHysteresis.values.allSatisfy(\.isSettled)
    }

    /// Another look, or something other than the plan, goes on screen. The next plan fades in from there as a new look.
    private func leavePlan() {
        lastLook = nil
        thermostatClock?.stop()
        thermostatClock = nil
        thermostatHysteresis = [:]
    }

    private func lowerVeil() {
        OpticalApertureOverlay.shared.update(active: false, apertureAppPID: nil, target: .neutral, darkroom: false)
    }

    private func configureEngine() {
        // No `perDisplayTargets`: the engine falls back on them for a frame that brings none, so a pause would fade to true color
        // and land on the last warm targets. The fader sends them with every frame. And no `darkroom`: `darkroomMix` fades the
        // red in, where the switch would snap green and blue to 0.
        let options = DisplayEngine.RenderOptions(
            useBradford: bradfordColorMathEnabled,
            useHardwareDimming: hardwareDimmingEnabled,
            displayPrimaries: Dictionary(uniqueKeysWithValues: displayManager.displays.map { ($0.id, $0.primaries) })
        )
        if lastRenderOptions != options {
            let leavesBacklight = lastRenderOptions?.useHardwareDimming == true && !options.useHardwareDimming
            lastRenderOptions = options
            DisplayEngine.configure(options)
            if leavesBacklight {
                // The gamma table takes over the whole dim. On a backlight that is still lowered it would count twice, and a frame
                // under way would lower it again.
                DisplayEngine.flush()
                HardwareBrightnessController.shared.restoreAll()
            }
            rewriteFrame()
        }
    }

    /// Writes what is on screen once more: at night the next frame can be hours away. A fade or the thermostat at work brings
    /// its own.
    private func rewriteFrame() {
        guard !isFading, thermostatClock == nil, let shown = fader.shown else { return }
        fader.snap(shown, perDisplay: fader.shownPerDisplay)
    }

    private var panels: [ManagedDisplay] {
        displayManager.displays.map(\.panel)
    }

    /// AppKit also says this when only the HDR headroom moves: for a video, for Ember's own dawn halo, or along with the backlight
    /// Ember dims. No display changed then, and what is on its way to the screen goes on.
    func screenParametersChanged() {
        guard !quitting else { return }
        retryBrightness()
        displayManager.refreshDisplays()
        if lastPanels != panels {
            lastPanels = panels
            if !Self.isRunningTests {
                // The engine is about to read each display's own gamma table. Ember's tint must not be in it, or it is applied twice.
                DisplayEngine.flush()
                CGDisplayRestoreColorSyncSettings()
            }
            DisplayEngine.invalidateDisplayCache()
            screenWoke = true
        } else {
            let (frames, breathFrames) = (framesSent, breathFramesSent)
            // At rest there is no clock to wait for, only a table to bring back.
            let isAtRest = lastLook != nil && !isFading && thermostatClock == nil && breathClock == nil
            DispatchQueue.main.asyncAfter(deadline: .now() + (isAtRest ? 0 : 0.1)) { [weak self] in
                self?.restartClocks(silentSince: frames, breathFrames)
            }
        }
        tick()
    }

    /// With no frame for a tenth of a second the clock may be gone: macOS can detect a display anew under its old number, and the one
    /// it was pacing never runs again. At rest the frame is sent once more, in case macOS has reset a gamma table.
    private func restartClocks(silentSince frames: Int, _ breathFrames: Int) {
        guard !quitting, !screensAsleep else { return }
        if breathFramesSent == breathFrames {
            cancelCandleBreath()
        }
        if framesSent == frames {
            thermostatClock?.stop()
            thermostatClock = nil
            fadeEnds = 0
            rewriteFrame()
            tick()
        }
    }

    // MARK: - Status file

    private func writeStatusSnapshot(force: Bool = false) {
        let snapshot = statusSnapshot()
        let status = Self.withoutJitter(snapshot)
        guard force || lastStatus != status else { return }
        lastStatus = status
        writeStatus(snapshot)
    }

    /// While the displays sleep there is no light to report, and what was measured before that is old.
    private func statusSnapshot() -> CommandBridge.StatusSnapshot {
        CommandBridge.StatusSnapshot(
            enabled: enabled,
            active: isActive,
            phase: state.phase.rawValue,
            kelvin: state.kelvin.rounded(),
            dim: state.dim,
            strength: strength.rawValue,
            darkroom: darkroomEnabled,
            paused: isPaused,
            cameraSafe: activeContextOverride == .cameraSafe,
            roomLux: screensAsleep ? nil : ambientSensor.lux,
            roomCCT: screensAsleep ? nil : ambientSensor.spectralSample?.cctKelvin,
            retinalMelanopicEDI: screensAsleep ? nil : retinalMelanopicEDI,
            estimatedDLMOHour: circadianSummary.dlmoHour,
            dawnBoostIntensity: screensAsleep ? nil : dawnBoostIntensity,
            writePath: DisplayEngine.lastWritePath.rawValue,
            updatedAt: clock(),
            screenAccess: photonSampler.hasPermission,
            thermostatEnabled: thermostatEnabled,
            apertureEnabled: apertureModeEnabled,
            loupeEnabled: loupeModeEnabled,
            dawnBoostEnabled: dawnBoostEnabled,
            sleepPressure: circadianSummary.sleepPressure,
            morningLightScore: circadianSummary.morningLight,
            eveningLightScore: circadianSummary.eveningLight,
            dlmoDriftMinutesPerDay: ledger.dlmoDriftMinutesPerDay(in: .current),
            prcZone: circadianSummary.zone.rawValue,
            melanopicCutPercent: screensAsleep ? nil : spectralReading.melanopicCut * 100,
            rodCutPercent: screensAsleep ? nil : spectralReading.rodCut * 100,
            displays: displayManager.displays.map { display in
                let plan = screensAsleep ? nil : lastDisplayPlans[display.id]
                return CommandBridge.Display(
                    id: display.uuid,
                    name: display.name,
                    kelvin: plan?.target.kelvin.rounded(),
                    dim: plan?.target.dim,
                    screenMEDI: plan?.estimatedScreenMEDI,
                    pinnedTrueColor: display.override.pinnedTrueColor,
                    glareClamped: plan?.glareClamped ?? false,
                    darkContentRelief: plan?.darkContentRelief ?? false
                )
            }
        )
    }

    /// Rounded to what a reader would notice, so a tick that moves nothing doesn't rewrite the file. With the thermostat on, a
    /// video changes the light of every display more than once a second.
    private static func withoutJitter(_ snapshot: CommandBridge.StatusSnapshot) -> CommandBridge.StatusSnapshot {
        func rounded(_ value: Double?, to step: Double = 1) -> Double? {
            value.map { ($0 / step).rounded() }
        }
        /// Steps of about 40%, and finer close to the dark.
        func light(_ lux: Double?) -> Double? {
            lux.map { (2 * log2(1 + max(0, $0))).rounded() }
        }
        var status = snapshot.sanitized
        status.updatedAt = .distantPast
        status.dim = (status.dim * 100).rounded()
        status.roomLux = rounded(status.roomLux)
        status.roomCCT = rounded(status.roomCCT, to: 100)
        status.retinalMelanopicEDI = light(status.retinalMelanopicEDI)
        status.estimatedDLMOHour = rounded(status.estimatedDLMOHour, to: 0.1)
        status.dawnBoostIntensity = rounded(status.dawnBoostIntensity, to: 0.05)
        status.sleepPressure = rounded(status.sleepPressure, to: 0.01)
        status.dlmoDriftMinutesPerDay = rounded(status.dlmoDriftMinutesPerDay)
        status.melanopicCutPercent = rounded(status.melanopicCutPercent, to: 5)
        status.rodCutPercent = rounded(status.rodCutPercent, to: 5)
        status.displays = status.displays?.map { display in
            var display = display
            display.kelvin = rounded(display.kelvin, to: 100)
            display.dim = rounded(display.dim, to: 0.05)
            display.screenMEDI = light(display.screenMEDI)
            return display
        }
        return status
    }

    // MARK: - Timer, observers and storage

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

    private func retuneTimer(now: Date, plan: PhotonPlan) {
        // Paused, the screens wait for the end of it while the lamps go on with the schedule.
        let followsSchedule = isActive || (enabled && isSetUp && roomSync.enabled)
        let scheduled = Schedule.nextUpdate(
            after: now, plan: state.plan, active: followsSchedule, pausedUntil: pausedUntil
        )
        // Steady light brings no ticks of its own. Paused and off included, or such an evening would be missing from the ledger.
        let reading = isSetUp && ambientSensor.spectralSample != nil ? now.addingTimeInterval(Self.readingInterval) : nil
        // Nobody says when a window opens, moves or closes. While there is a tint to keep off a color app, its windows are looked up.
        // A display's own offsets tint it by day too.
        let hasTint = !DisplayEngine.isNeutral(plan.surroundTarget) || displayManager.displays.contains {
            !$0.override.pinnedTrueColor && ($0.override.kelvinOffset != 0 || $0.override.dimOffset != 0)
        }
        let windows = isActive && hasTint && !bypassedDisplayIDs.isEmpty ? now.addingTimeInterval(2) : nil
        // `show` lets a fade run out although the light has moved on by a hair since. This brings the rest.
        let rest = isFading ? now.addingTimeInterval(DisplayEngine.TransitionStyle.standard.duration) : nil
        // The halo fades out as the morning goes on, with or without a light sensor, and comes back after Low Power Mode. On a trip
        // it may have to wait for the end of the hours without light.
        let avoid = isActive && dawnBoostEnabled ? circadianSummary.prescription?.avoid : nil
        let halo = plan.dawnBoostIntensity > 0
            ? now.addingTimeInterval(Self.readingInterval)
            : avoid.flatMap { $0.contains(now) ? $0.end.addingTimeInterval(1) : nil }
        let next = [scheduled, pausedUntil, nightUntil, reading, windows, rest, halo].compactMap { $0 }.min()
        if let timer, timer.isValid, let next, abs(timer.fireDate.timeIntervalSince(next)) < 0.1 {
            return
        }
        timer?.invalidate()
        timer = nil
        guard let next else { return }
        let update = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                // Still valid in here, it would pass for the next one when the clock was set back a little.
                self?.timer = nil
                self?.tick()
            }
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
        static let loupeModeEnabled = "loupeModeEnabled"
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
