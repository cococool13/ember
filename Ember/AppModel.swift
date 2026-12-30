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
                hold = nil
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

    @Published var curve: LightCurve {
        didSet {
            let valid = curve.valid
            if valid != curve {
                curve = valid
            }
            save(curve, key: Keys.curve)
            tick()
        }
    }

    @Published var fadeSpeed: FadeSpeed {
        didSet { defaults.set(fadeSpeed.rawValue, forKey: Keys.fadeSpeed) }
    }

    @Published var pauseLength: PauseLength {
        didSet { defaults.set(pauseLength.rawValue, forKey: Keys.pauseLength) }
    }

    @Published var usesRoomLight: Bool {
        didSet { defaults.set(usesRoomLight, forKey: Keys.usesRoomLight); tick() }
    }

    @Published var lightensForCamera: Bool {
        didSet { defaults.set(lightensForCamera, forKey: Keys.lightensForCamera); tick() }
    }

    @Published var lightensForVideo: Bool {
        didSet { defaults.set(lightensForVideo, forKey: Keys.lightensForVideo); tick() }
    }

    @Published var menuBarStyle: MenuBarStyle {
        didSet { defaults.set(menuBarStyle.rawValue, forKey: Keys.menuBarStyle) }
    }

    @Published var colorAppBypass: Bool {
        didSet { defaults.set(colorAppBypass, forKey: Keys.colorAppBypass); tick() }
    }

    @Published var darkroomEnabled: Bool {
        didSet { defaults.set(darkroomEnabled, forKey: Keys.darkroomEnabled); tick() }
    }

    @Published var weekend: WeekendSchedule {
        didSet {
            save(weekend, key: Keys.weekend)
            tick()
        }
    }

    // MARK: - Readings

    /// What each display shows as of now. A dial preview isn't in it.
    @Published private(set) var displayTargets: [CGDirectDisplayID: DisplayEngine.Target] = [:]

    // MARK: - State

    @Published private(set) var peekingTrueColor = false
    /// Light set by hand, until the next part of the day.
    @Published private(set) var hold: LightHold?
    @Published private(set) var activeContextOverride: ContextOverride = .none

    /// Apps with a light of their own. The built-in photo and design apps are only here when somebody changed them.
    @Published private(set) var exceptions: [AppException]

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

    /// The minute of the day a dial preview points at.
    @Published private(set) var previewMinute: Double?
    @Published var state: LightState
    @Published var solar: Solar.Events?
    @Published var fluxQuit = false
    /// Set by Quit: the panel closes while the screen fades back to true color.
    @Published private(set) var quitting = false
    @Published var colorAppName: String?
    /// The app in front that has a warmth of its own.
    @Published private(set) var warmthApp: AppException?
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
    var showPreferences: (() -> Void)?

    private let defaults: UserDefaults
    private let clock: () -> Date

    let location: LocationService
    let displayManager: DisplayManager
    let ambientSensor: AmbientLightSensor
    let contextMonitor: ContextMonitor
    let hotkeys: GlobalHotkeys
    /// Keeps track of what the displays show.
    private(set) lazy var fader = DisplayFader(applyMultiDisplay: { [weak self] in
        self?.framesSent += 1
        self?.writeFrame($0, $1)
    })
    private(set) var timer: Timer?
    private var screensAsleep = false
    private var solarCache = Solar.DayCache()
    /// Wake or display reconfiguration invalidates what the fader last wrote.
    private var screenWoke = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    /// Displays in true color because of the app in front.
    private(set) var bypassedDisplayIDs: Set<CGDirectDisplayID> = []
    /// Displays with the warmth of the app in front.
    private(set) var warmthAppDisplayIDs: Set<CGDirectDisplayID> = []
    /// The user's hand is on the warmth control, and the light goes along without a fade.
    private var isTracking = false
    /// What the plan last asked of each display, and when a fade to that has to be over. Previews and pauses leave them alone.
    private var goals: [CGDirectDisplayID: DisplayEngine.Target] = [:]
    private var fadeEnds: TimeInterval = 0
    private var lastLook: Look?
    /// What the last tick planned.
    private var lastPlan: LightPlan?
    /// Night Shift and f.lux were seen off. Both are announced when they come back.
    private var otherTintsAreOff = false
    /// Goes up when a fade starts and with every frame, so it stands still at rest or when the clock is gone.
    private var framesSent = 0
    private var lastPrimaries: [CGDirectDisplayID: DisplayPrimaries]?
    private var lastPanels: [ManagedDisplay] = []

    // What the Mac says, and what Ember sends it. Tests put their own here.
    var frontmostApp: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
    lazy var displaysShowing: (NSRunningApplication?) -> Set<CGDirectDisplayID> = { [displayManager] in
        displayManager.displayIDsForApp($0)
    }

    var writeFrame: (DisplayEngine.Target, [CGDirectDisplayID: DisplayEngine.Target]?) -> Void = AppModel.isRunningTests
        ? { _, _ in }
        : { DisplayEngine.apply($0, perDisplay: $1) }
    /// Night Shift off and f.lux gone, or two apps tint the screen. True when it quit f.lux.
    var stopOtherTints: () -> Bool = AppModel.isRunningTests ? { false } : {
        NightShift.disable()
        return FluxGuard.quitIfRunning()
    }

    var retryBrightness: () -> Void = { HardwareBrightnessController.shared.retryRestores() }
    var showNote: (HUDMessage, TimeInterval) -> Void = { NoteHUD.shared.show($0, duration: $1) }
    var terminate: () -> Void = { NSApp.terminate(nil) }

    /// Tests end a tick before it reaches the displays. One that wants the whole tick turns this off.
    var skipsDisplays = AppModel.isRunningTests

    var now: Date {
        clock()
    }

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
        // With more than one display, the ones without the color app stay warm.
        return colorAppName != nil && displayManager.displays.count <= 1
    }

    /// Setup is done and there is a license. Until then Ember doesn't touch the displays.
    private var isSetUp: Bool {
        !needsOnboarding && !licenseLocked
    }

    var isActive: Bool {
        enabled && isSetUp && !isPaused
    }

    // MARK: - Launch

    init(
        defaults: UserDefaults = .standard,
        licenseLocked: Bool = true,
        clock: @escaping () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.licenseLocked = licenseLocked
        self.clock = clock
        needsOnboarding = !defaults.bool(forKey: Keys.didShowSetup)
        location = LocationService(defaults: defaults)
        displayManager = DisplayManager()
        ambientSensor = AmbientLightSensor()
        contextMonitor = ContextMonitor()
        hotkeys = GlobalHotkeys()
        let wake = ClockTime.from(minutes: defaults.object(forKey: Keys.wake) as? Int ?? RecommendedProfile.wake.minutes)
        let bed = ClockTime.from(minutes: defaults.object(forKey: Keys.bed) as? Int ?? RecommendedProfile.bed.minutes)
        // Before 0.11 there were three presets and nothing else to choose.
        let preset = NightStrength(rawValue: defaults.string(forKey: Keys.strength) ?? "") ?? RecommendedProfile.strength
        let curve = (Self.load(LightCurve.self, key: Keys.curve, from: defaults) ?? preset.curve).valid
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        self.wake = wake
        self.bed = bed
        self.curve = curve
        func choice<T: RawRepresentable>(_ key: String, or fallback: T) -> T where T.RawValue == String {
            defaults.string(forKey: key).flatMap(T.init) ?? fallback
        }
        fadeSpeed = choice(Keys.fadeSpeed, or: .smooth)
        pauseLength = choice(Keys.pauseLength, or: .hour)
        menuBarStyle = choice(Keys.menuBarStyle, or: .crescent)
        usesRoomLight = defaults.object(forKey: Keys.usesRoomLight) as? Bool ?? true
        lightensForCamera = defaults.object(forKey: Keys.lightensForCamera) as? Bool ?? true
        lightensForVideo = defaults.object(forKey: Keys.lightensForVideo) as? Bool ?? true
        colorAppBypass = defaults.object(forKey: Keys.colorAppBypass) as? Bool ?? true
        darkroomEnabled = defaults.object(forKey: Keys.darkroomEnabled) as? Bool ?? false
        weekend = Self.load(WeekendSchedule.self, key: Keys.weekend, from: defaults) ?? WeekendSchedule()
        exceptions = Self.load([AppException].self, key: Keys.exceptions, from: defaults)
            ?? (defaults.dictionary(forKey: Keys.additionalColorApps) as? [String: String] ?? [:])
            .map { AppException(id: $0.key, name: $0.value, light: .trueColor) }
        state = Schedule.state(now: clock(), wake: wake, bed: bed, sunrise: nil, sunset: nil, curve: curve)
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
                  self.changesTheLight(self.frontmostApp()) else { return }
            self.tick()
        }
        let launchObserver = workspace.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier, FluxGuard.bundleIDs.contains(id) else { return }
            Task { @MainActor in self?.otherTintCameBack() }
        }
        observers.append(launchObserver)
        NightShift.whenTurnedOn { [weak self] in self?.otherTintCameBack() }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.screenParametersChanged()
        }
        observe(NotificationCenter.default, .NSSystemClockDidChange) { [weak self] in self?.clockChanged() }
        observe(NotificationCenter.default, .NSSystemTimeZoneDidChange) { [weak self] in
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
        wireSubsystems()
        // Once, to know whether there is a sensor. `followRoom` takes it from there.
        ambientSensor.start()
        followRoom()
    }

    func wireSubsystems() {
        let forward: () -> Void = { [weak self] in
            self?.objectWillChange.send()
            self?.tick()
        }
        displayManager.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
        ambientSensor.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.roomLightChanged()
        }.store(in: &cancellables)
        contextMonitor.objectWillChange.receive(on: RunLoop.main).sink { _ in forward() }.store(in: &cancellables)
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
                NoteHUD.shared.show(HUDMessage(title: "Resumed", subtitle: state.phase.title))
            } else {
                pause(hours: 1)
                NoteHUD.shared.show(HUDMessage(title: "Paused", subtitle: "True color for 1 hour"))
            }
        case .toggleDarkroom:
            toggleDarkroom()
        case .toggleNightNow:
            if nightUntil == nil {
                startNightNow()
            } else {
                endNightNow()
                NoteHUD.shared.show(HUDMessage(title: "Back on schedule", subtitle: state.phase.title))
            }
        case .peekTrueColor:
            break
        }
    }

    func toggleDarkroom() {
        darkroomEnabled.toggle()
        if darkroomEnabled {
            NoteHUD.shared.show(HUDMessage(title: "Darkroom", subtitle: "Pure red, no green or blue"))
        } else {
            showNote(HUDMessage(title: "Darkroom off", subtitle: ControlFormat.kelvin(shownTarget.kelvin)), 1.4)
        }
    }

    // MARK: - Peek and holds

    func setPeekingTrueColor(_ peeking: Bool) {
        guard peeking != peekingTrueColor else { return }
        peekingTrueColor = peeking
        if peeking {
            NoteHUD.shared.showPersistent(HUDMessage(title: "True color", subtitle: "Release to return"))
        } else {
            NoteHUD.shared.hide()
        }
        tick()
    }

    /// One step of scrolling over the menu bar icon.
    func nudgeWarmth(deltaKelvin: Double) {
        guard isActive else { return }
        let next = min(Schedule.dayKelvin, max(LightCurve.warmest, shownTarget.kelvin + deltaKelvin))
        setHold(kelvin: next)
        showNote(HUDMessage(
            title: ControlFormat.kelvin(next), subtitle: "Until \(nextPhaseStart.label)", progress: Warmth.fraction(kelvin: next)
        ), 1.4)
    }

    func nudgeDim(delta: Double) {
        guard isActive else { return }
        let next = min(1, max(LightCurve.dimmest, shownTarget.dim + delta))
        setHold(dim: next)
        showNote(HUDMessage(
            title: "\(Int((next * 100).rounded()))%", subtitle: "Brightness", progress: next
        ), 1.4)
    }

    /// Holds a warmth, a brightness or both until the next part of the day. `tracking` while a drag goes on.
    func setHold(kelvin: Double? = nil, dim: Double? = nil, tracking: Bool = false) {
        guard ownsScreen else { return }
        var next = hold ?? LightHold(phase: state.phase)
        if let kelvin {
            next.kelvin = min(Schedule.dayKelvin, max(LightCurve.warmest, kelvin))
        }
        if let dim {
            next.dim = min(1, max(LightCurve.dimmest, dim))
        }
        preview = nil
        hold = next
        isTracking = tracking
        tick()
        isTracking = false
    }

    /// Back to the schedule.
    func endHold() {
        guard hold != nil else { return }
        hold = nil
        tick()
    }

    /// What the main display is asked for, whatever a preview shows.
    var shownTarget: DisplayEngine.Target {
        displayManager.displays.first.flatMap { displayTargets[$0.id] } ?? currentPlan.base
    }

    /// The light without the user's hold.
    var scheduledTarget: DisplayEngine.Target {
        plan(hold: nil).base
    }

    var nextPhaseStart: ClockTime {
        let plan = state.plan
        switch state.phase {
        case .morning: return plan.morningEnd
        case .day: return plan.eveningStart
        case .evening: return plan.bed
        case .night: return plan.wake
        }
    }

    /// Off, paused, over a color app, or while true color is held: the screen isn't Ember's to try a light on.
    private var ownsScreen: Bool {
        isActive && colorAppName == nil && !peekingTrueColor && !screensAsleep && !quitting
    }

    // MARK: - Sleep and wake

    func suspendDisplays() {
        screensAsleep = true
        preview = nil
        // The key can come up while nothing is listening.
        setPeekingTrueColor(false)
        leavePlan()
        // The tint and the lowered backlight stay. macOS says this just as the panels go dark, and by then a monitor may not take its
        // own brightness back anymore. At night it would also wake up bright.
        fader.cancel()
        timer?.invalidate()
        timer = nil
        if !Self.isRunningTests {
            HardwareBrightnessController.shared.noteUserChanges()
            ambientSensor.stop()
            contextMonitor.stop()
        }
    }

    func wakeDisplays() {
        screensAsleep = false
        screenWoke = true
        retryBrightness()
        otherTintsAreOff = false
        if !Self.isRunningTests {
            location.refresh()
            // A monitor is without its brightness control for a moment now, and macOS doesn't always say when it is back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.displayManager.refreshDisplays()
            }
        }
        tick()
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
        hold = nil
        pausedUntil = nil
        nightUntil = until
        tick()
        return true
    }

    /// With a note on screen, but only when night light is really on.
    private func startNightNow() {
        if nightNow(now: clock()) {
            showNote(HUDMessage(title: "Night light", subtitle: "Until \(wake.label)"), 1.4)
        }
    }

    func endNightNow() {
        guard nightUntil != nil else { return }
        nightUntil = nil
        tick()
    }

    /// The pause button, for as long as Settings says.
    func pause() {
        switch pauseLength {
        case .hour: pause(hours: 1)
        case .morning: pauseUntilMorning(now: clock())
        }
    }

    func pause(hours: Double) {
        preview = nil
        hold = nil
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
        hold = nil
        nightUntil = nil
        pausedUntil = until
        tick()
    }

    func resume() {
        pausedUntil = nil
        tick()
    }

    // MARK: - Apps

    func setLight(_ light: AppLight, forApp id: String, name: String) {
        let entry = AppException(id: id, name: name, light: light)
        if light == defaultLight(forApp: id), ColorApps.isBuiltIn(id) {
            exceptions.removeAll { $0.id == id }
        } else if let index = exceptions.firstIndex(where: { $0.id == id }) {
            exceptions[index] = entry
        } else {
            exceptions.append(entry)
        }
        saveExceptions()
    }

    func removeException(_ id: String) {
        guard exceptions.contains(where: { $0.id == id }) else { return }
        exceptions.removeAll { $0.id == id }
        saveExceptions()
    }

    func light(forApp id: String) -> AppLight {
        exceptions.first { $0.id == id }?.light ?? defaultLight(forApp: id)
    }

    private func defaultLight(forApp id: String) -> AppLight {
        ColorApps.isBuiltIn(id) ? .trueColor : .schedule
    }

    private func saveExceptions() {
        save(exceptions, key: Keys.exceptions)
        tick()
    }

    private func exception(for app: NSRunningApplication?) -> AppException? {
        guard colorAppBypass, let id = app?.bundleIdentifier else { return nil }
        let light = light(forApp: id)
        return light == .schedule ? nil : AppException(id: id, name: app?.localizedName ?? id, light: light)
    }

    private func changesTheLight(_ app: NSRunningApplication?) -> Bool {
        let next = exception(for: app)
        return (next?.light == .trueColor ? next?.name : nil) != colorAppName
            || (next?.light == .trueColor ? nil : next) != warmthApp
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
        let next = Schedule.state(elapsed: p * plan.awakeMinutes, plan: plan, curve: curve)
        preview = next
        previewMinute = minute
        if !skipsDisplays {
            showPreview(next)
        }
    }

    /// Puts `state` on every display, with Darkroom's red.
    private func showPreview(_ state: LightState) {
        leavePlan()
        configureEngine()
        var target = DisplayEngine.Target(state)
        if darkroomEnabled, !DisplayEngine.isNeutral(target) {
            target.darkroomMix = 1
        }
        fader.snap(target, perDisplay: Dictionary(uniqueKeysWithValues: displayManager.displays.map { ($0.id, target) }))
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
        leavePlan()
        timer?.invalidate()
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

    /// Brings Ember up to date: the schedule, then the displays.
    func tick(now: Date? = nil) {
        guard !quitting else { return }
        let now = now ?? clock()
        let app = frontmostApp()
        updateSchedule(now: now, frontmost: app)
        guard !screensAsleep, !skipsDisplays else { return }
        updateBypass(frontmost: app)
        let plan = currentPlan
        lastPlan = plan
        if displayTargets != plan.displays {
            displayTargets = plan.displays
        }
        retuneTimer(now: now, plan: plan)
        let woke = screenWoke
        screenWoke = false
        if let preview {
            showPreview(preview)
            return
        }
        guard isActive else {
            otherTintsAreOff = false
            leavePlan()
            fader.release(animated: !woke, seconds: fadeSpeed.seconds(for: .standard))
            return
        }
        keepOtherTintsOff()
        show(plan, woke: woke)
    }

    /// The sensor reports up to once a second. By day the room has no say, and later only where it is darker or brighter than most.
    private func roomLightChanged() {
        guard currentPlan != lastPlan else { return }
        objectWillChange.send()
        tick()
    }

    /// The room, the camera and video only change the light after dark. The rest of the day nobody listens to them.
    private func followRoom() {
        let isDark = enabled && isSetUp && !isTimedPause && (state.phase == .evening || state.phase == .night)
        if isDark, usesRoomLight {
            ambientSensor.start()
        } else {
            ambientSensor.stop()
        }
        if isDark, lightensForCamera || lightensForVideo {
            contextMonitor.start()
        } else {
            contextMonitor.stop()
        }
    }

    /// Night Shift was turned on or f.lux was opened. While Ember is off or paused that is the user's business.
    func otherTintCameBack() {
        otherTintsAreOff = false
        if isActive, !screensAsleep, !quitting {
            keepOtherTintsOff()
        }
    }

    private func keepOtherTintsOff() {
        guard !otherTintsAreOff else { return }
        otherTintsAreOff = true
        if stopOtherTints() {
            fluxQuit = true
        }
    }

    /// Everything that doesn't need a display: the clock, the sun, the app in front and what they call off.
    private func updateSchedule(now: Date, frontmost app: NSRunningApplication?) {
        if let pausedUntil, pausedUntil <= now {
            self.pausedUntil = nil
        }
        if let nightUntil, nightUntil <= now {
            self.nightUntil = nil
        }
        let front = exception(for: app)
        let nextColor = front?.light == .trueColor ? front?.name : nil
        if colorAppName != nextColor {
            colorAppName = nextColor
        }
        let nextWarmth = front?.light == .trueColor ? nil : front
        if warmthApp != nextWarmth {
            warmthApp = nextWarmth
        }
        let nextSolar = solarCache.events(
            on: now,
            latitude: location.latitude,
            longitude: location.longitude
        )
        if solar != nextSolar {
            solar = nextSolar
        }
        let effectiveTimes = weekend.effectiveTimes(on: now, weekdayWake: wake, weekdayBed: bed)
        var nextState = Schedule.state(
            now: now,
            wake: effectiveTimes.wake,
            bed: effectiveTimes.bed,
            sunrise: solar?.sunrise,
            sunset: solar?.sunset,
            curve: curve
        )
        if nightUntil != nil, nextState.phase != .night {
            // Bedtime's light on today's plan: the night temperature and dim.
            nextState = Schedule.state(elapsed: nextState.plan.awakeMinutes, plan: nextState.plan, curve: curve)
        }
        if state != nextState {
            state = nextState
        }
        if let hold, hold.phase != nextState.phase {
            self.hold = nil
        }
        if !screensAsleep {
            followRoom()
        }
        let nextOverride = ContextMonitor.resolveOverride(
            cameraActive: lightensForCamera && contextMonitor.isCameraActive,
            cinemaApp: lightensForVideo ? contextMonitor.activeCinemaApp : nil,
            currentPhase: state.phase
        )
        if activeContextOverride != nextOverride {
            activeContextOverride = nextOverride
        }
        if preview != nil, !ownsScreen {
            preview = nil
        }
    }

    // MARK: - Plan

    private func updateBypass(frontmost app: NSRunningApplication?) {
        let displayIDs = displayManager.displays.map(\.id)
        var hosts: Set<CGDirectDisplayID> = []
        if isSetUp, enabled, colorAppName != nil || warmthApp != nil {
            // Only the displays the app has a window on. When none are known, every display.
            let showing = displaysShowing(app)
            hosts = showing.isEmpty ? Set(displayIDs) : showing.intersection(displayIDs)
        }
        bypassedDisplayIDs = colorAppName != nil ? hosts : []
        warmthAppDisplayIDs = warmthApp != nil ? hosts : []
    }

    private var currentPlan: LightPlan {
        plan(hold: hold)
    }

    private func plan(hold: LightHold?) -> LightPlan {
        LightPlan.make(
            state: state,
            lux: usesRoomLight ? ambientSensor.lux : nil,
            context: activeContextOverride,
            hold: hold,
            darkroom: darkroomEnabled,
            trueColor: !isActive || peekingTrueColor,
            displays: Dictionary(uniqueKeysWithValues: displayManager.displays.map { display in
                if bypassedDisplayIDs.contains(display.id) {
                    return (display.id, .trueColor)
                }
                return (display.id, warmthAppDisplayIDs.contains(display.id) ? warmthApp?.light ?? .schedule : .schedule)
            })
        )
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
        /// Plugging one in or out is a new look too.
        var displays: [CGDirectDisplayID]
        var curve: LightCurve
        var nightNow: Bool
        var warmthApp: AppLight?
        var warmed: Set<CGDirectDisplayID>
        var hold: LightHold?

        func transition(from last: Look?) -> DisplayEngine.TransitionStyle {
            guard let last else { return peeking ? .peek : .standard }
            if peeking != last.peeking {
                return .peek
            }
            if darkroom != last.darkroom || context != last.context || colorApp != last.colorApp || bypassed != last.bypassed
                || warmthApp != last.warmthApp || warmed != last.warmed || hold != last.hold
            {
                return .modeSwitch
            }
            return .standard
        }
    }

    /// Puts the plan on the displays. A new look fades in, and a display that just woke gets it at once.
    private func show(_ plan: LightPlan, woke: Bool) {
        configureEngine()
        let targets = plan.displays
        let look = Look(
            peeking: peekingTrueColor,
            darkroom: darkroomEnabled,
            context: activeContextOverride,
            colorApp: colorAppName,
            bypassed: bypassedDisplayIDs,
            displays: displayManager.displays.map(\.id),
            curve: curve,
            nightNow: nightUntil != nil,
            warmthApp: warmthApp?.light,
            warmed: warmthAppDisplayIDs,
            hold: hold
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
        } else if !hasArrived {
            // The display that paced the fade is gone.
            isOverdue = true
        }
        goals = targets
        // With nothing to tint, the displays go back to their own profile. Given neutral targets instead, the fader would write
        // neutral frames for 1.8 s on every tick, all day long.
        let isNeutral = !targets.isEmpty && targets.values.allSatisfy { $0 == .neutral }
        let base = isNeutral ? .neutral : plan.base
        let perDisplay = isNeutral ? [:] : targets
        if woke || isOverdue || isTracking {
            fader.snap(base, perDisplay: perDisplay)
        } else {
            let seconds = fadeSpeed.seconds(for: style)
            fadeEnds = ProcessInfo.processInfo.systemUptime + seconds + 0.5
            if isFading {
                framesSent += 1
            }
            fader.show(base, perDisplay: perDisplay, seconds: seconds)
        }
    }

    /// Whether the displays show `goals`, to the bit. Says nothing once something other than the plan is on screen.
    private var hasArrived: Bool {
        goals.allSatisfy { (fader.shownPerDisplay[$0] ?? .neutral) == $1 }
    }

    /// Whether the plan is still fading in.
    private var isFading: Bool {
        lastLook != nil && !hasArrived && ProcessInfo.processInfo.systemUptime < fadeEnds
    }

    /// Another look, or something other than the plan, goes on screen. The next plan fades in from there as a new look.
    private func leavePlan() {
        lastLook = nil
    }

    private func configureEngine() {
        let primaries = Dictionary(uniqueKeysWithValues: displayManager.displays.map { ($0.id, $0.primaries) })
        if lastPrimaries != primaries {
            lastPrimaries = primaries
            DisplayEngine.setPrimaries(primaries)
            rewriteFrame()
        }
    }

    /// Writes what is on screen once more: at night the next frame can be hours away. A fade under way
    /// brings its own.
    private func rewriteFrame() {
        guard !isFading, let shown = fader.shown else { return }
        fader.snap(shown, perDisplay: fader.shownPerDisplay)
    }

    private var panels: [ManagedDisplay] {
        displayManager.displays.map(\.panel)
    }

    /// AppKit also says this when only the HDR headroom moves: for a video, or along with the backlight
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
            let frames = framesSent
            // At rest there is no clock to wait for, only a table to bring back.
            let isAtRest = lastLook != nil && !isFading
            DispatchQueue.main.asyncAfter(deadline: .now() + (isAtRest ? 0 : 0.1)) { [weak self] in
                self?.restartClock(silentSince: frames)
            }
        }
        tick()
    }

    /// With no frame for a tenth of a second the clock may be gone: macOS can detect a display anew under its old number, and the one
    /// it was pacing never runs again. At rest the frame is sent once more, in case macOS has reset a gamma table.
    private func restartClock(silentSince frames: Int) {
        guard !quitting, !screensAsleep else { return }
        if framesSent == frames {
            fadeEnds = 0
            rewriteFrame()
            tick()
        }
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

    private func retuneTimer(now: Date, plan: LightPlan) {
        let scheduled = Schedule.nextUpdate(after: now, plan: state.plan, active: isActive, pausedUntil: pausedUntil, curve: curve)
        // Nobody says when a window opens, moves or closes. While there is a tint to keep off a color app, its windows are looked up.
        let hasTint = !DisplayEngine.isNeutral(plan.base)
        let looksForWindows = hasTint && !bypassedDisplayIDs.isEmpty || !warmthAppDisplayIDs.isEmpty && displayManager.displays.count > 1
        let windows = isActive && looksForWindows ? now.addingTimeInterval(2) : nil
        // `show` lets a fade run out although the light has moved on by a hair since. This brings the rest.
        let rest = isFading ? now.addingTimeInterval(fadeSpeed.seconds(for: .standard)) : nil
        let next = [scheduled, pausedUntil, nightUntil, windows, rest].compactMap { $0 }.min()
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
        // The schedule can wait for whatever else wakes the Mac. A pause ends, and a fade goes on, on time.
        update.tolerance = min(next == scheduled && next != pausedUntil ? 5 : 0.8, next.timeIntervalSince(now) / 5)
        RunLoop.main.add(update, forMode: .common)
        timer = update
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping () -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in handler() }
        })
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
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
        static let weekend = "ember.rhythm.weekend"
        /// Read once, for what it held before 0.11.
        static let additionalColorApps = "additionalColorApps"
        static let exceptions = "appExceptions"
        static let curve = "lightCurve"
        static let fadeSpeed = "fadeSpeed"
        static let pauseLength = "pauseLength"
        static let usesRoomLight = "usesRoomLight"
        static let lightensForCamera = "lightensForCamera"
        static let lightensForVideo = "lightensForVideo"
        static let menuBarStyle = "menuBarStyle"
        static let didShowSetup = "didShowSetup"
    }
}

/// A starting point; sleep times are set in setup and Settings.
enum RecommendedProfile {
    static let wake = ClockTime(hour: 7, minute: 0)
    static let bed = ClockTime(hour: 23, minute: 0)
    static let strength = NightStrength.standard
}
