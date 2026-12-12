import AppKit
import Combine
import CoreGraphics
import CoreMediaIO
import Foundation

enum VideoApps {
    static let bundleIDs: Set<String> = [
        "com.colliderli.iina",
        "org.videolan.vlc",
        "com.apple.QuickTimePlayerX",
        "com.apple.TV",
        "com.firecore.infuse",
        "tv.plex.desktop",
        "com.eltima.elmedia6",
    ]

    static func isVideoPlayer(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }
}

/// How the screen should look while one app is in front, in the evening and at night.
struct OpticalAppProfile: Codable, Equatable, Identifiable, Sendable {
    enum Look: Codable, Equatable, Sendable {
        case preset(Preset)
        case custom(kelvin: Double, dim: Double)
    }

    enum Preset: String, Codable, CaseIterable, Sendable {
        case cinema, reading, warm, darkroom, trueColor

        var title: String {
            switch self {
            case .cinema: return "Cinema"
            case .reading: return "Reading"
            case .warm: return "Warm"
            case .darkroom: return "Darkroom"
            case .trueColor: return "True color"
            }
        }

        var target: DisplayEngine.Target {
            switch self {
            case .cinema: return DisplayEngine.Target(kelvin: 5200, dim: 0.94)
            case .reading: return DisplayEngine.Target(kelvin: 3400, dim: 0.80)
            case .warm: return DisplayEngine.Target(kelvin: 2200, dim: 0.68)
            case .darkroom: return DisplayEngine.Target(kelvin: 1800, dim: 0.45, darkroomMix: 1)
            case .trueColor: return .neutral
            }
        }
    }

    var bundleID: String
    var appName: String
    var look: Look
    var enabled = true

    var id: String { bundleID }

    /// The same profile with custom values that are finite and in range, so
    /// nothing downstream traps on them and they can be saved as JSON.
    var sanitized: OpticalAppProfile {
        guard case let .custom(kelvin, dim) = look else { return self }
        var copy = self
        copy.look = .custom(
            kelvin: kelvin.isFinite ? min(6500, max(1200, kelvin)) : Schedule.dayKelvin,
            dim: dim.isFinite ? min(1, max(0.2, dim)) : Schedule.dayDim
        )
        return copy
    }

    var target: DisplayEngine.Target {
        switch sanitized.look {
        case let .preset(preset): return preset.target
        case let .custom(kelvin, dim): return DisplayEngine.Target(kelvin: kelvin, dim: dim)
        }
    }

    var title: String {
        switch look {
        case let .preset(preset): return preset.title
        case .custom: return "\(Int(target.kelvin.rounded())) K"
        }
    }
}

enum ContextOverride: Equatable, Sendable {
    case none
    case cameraSafe
    case cinema(appName: String)
    case app(OpticalAppProfile)

    var target: DisplayEngine.Target? {
        switch self {
        case .none:
            return nil
        case .cameraSafe:
            return DisplayEngine.Target(kelvin: 4200, dim: 0.86)
        case .cinema:
            return OpticalAppProfile.Preset.cinema.target
        case let .app(profile):
            return profile.target
        }
    }

    var label: String? {
        switch self {
        case .none:
            return nil
        case .cameraSafe:
            return "Camera-safe"
        case let .cinema(appName):
            return "Cinema · \(appName)"
        case let .app(profile):
            return "\(profile.title) · \(profile.appName)"
        }
    }

    /// The override asks for pure red.
    var isDarkroom: Bool {
        (target?.darkroomMix ?? 0) > 0
    }
}

@MainActor
final class ContextMonitor: ObservableObject {
    @Published var cameraSafeEnabled: Bool {
        didSet { defaults.set(cameraSafeEnabled, forKey: Keys.cameraSafeEnabled) }
    }

    @Published var cinemaModeEnabled: Bool {
        didSet { defaults.set(cinemaModeEnabled, forKey: Keys.cinemaModeEnabled) }
    }

    @Published var syncMacAppearance: Bool {
        didSet { defaults.set(syncMacAppearance, forKey: Keys.syncMacAppearance) }
    }

    /// Per-app looks, matched by bundle ID against the app in front.
    @Published var appProfiles: [OpticalAppProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(appProfiles.map(\.sanitized)) {
                defaults.set(data, forKey: Keys.appProfiles)
            }
            matchAppProfile()
        }
    }

    @Published private(set) var isCameraActive: Bool = false
    @Published private(set) var activeCinemaApp: String? = nil
    @Published private(set) var activeAppProfile: OpticalAppProfile? = nil

    var activeOverride: ContextOverride {
        if cameraSafeEnabled && isCameraActive {
            return .cameraSafe
        }
        if let activeAppProfile {
            return .app(activeAppProfile)
        }
        if cinemaModeEnabled, let appName = activeCinemaApp, !appName.isEmpty {
            return .cinema(appName: appName)
        }
        return .none
    }

    private let defaults: UserDefaults
    private var started = false
    private var lastSyncedDarkMode: Bool?
    private var frontmostBundleID: String?
    private var workspaceObservers: [NSObjectProtocol] = []

    private let cmioQueue = DispatchQueue(label: "com.cohen.ember.cmio", qos: .utility)
    private static let appearanceQueue = DispatchQueue(label: "com.cohen.ember.appearance", qos: .utility)

    private var devicesListener: CMIOObjectPropertyListenerBlock?
    private var deviceRunningListeners: [CMIOObjectID: CMIOObjectPropertyListenerBlock] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cameraSafeEnabled = defaults.object(forKey: Keys.cameraSafeEnabled) as? Bool ?? true
        cinemaModeEnabled = defaults.object(forKey: Keys.cinemaModeEnabled) as? Bool ?? true
        syncMacAppearance = defaults.object(forKey: Keys.syncMacAppearance) as? Bool ?? false
        appProfiles = defaults.data(forKey: Keys.appProfiles)
            .flatMap { try? JSONDecoder().decode([OpticalAppProfile].self, from: $0) } ?? []
    }

    func start() {
        guard !AppModel.isRunningTests, !started else { return }
        started = true
        installCameraListeners()
        installWorkspaceObservers()
        refreshCameraState()
        refreshCinemaState(frontmostApp: NSWorkspace.shared.frontmostApplication)
    }

    func stop() {
        guard !AppModel.isRunningTests, started else { return }
        started = false
        removeCameraListeners()
        removeWorkspaceObservers()
        isCameraActive = false
        activeCinemaApp = nil
        frontmostBundleID = nil
        activeAppProfile = nil
    }

    private func matchAppProfile() {
        let match = appProfiles.first { $0.enabled && $0.bundleID == frontmostBundleID }?.sanitized
        if activeAppProfile != match {
            activeAppProfile = match
        }
    }

    func refreshCinemaState(frontmostApp: NSRunningApplication?) {
        frontmostBundleID = frontmostApp?.bundleIdentifier
        matchAppProfile()
        let nextCinemaApp: String?
        if let app = frontmostApp, VideoApps.isVideoPlayer(app.bundleIdentifier) {
            let screenFrames = Self.quartzScreenRects()
            let pid = app.processIdentifier
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            if !screenFrames.isEmpty,
               let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
            {
                let hasFullscreenWindow = infoList.contains { info in
                    guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid else {
                        return false
                    }
                    let layer = info[kCGWindowLayer as String] as? Int ?? 0
                    guard layer == 0,
                          let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                          let rect = CGRect(dictionaryRepresentation: boundsDict)
                    else {
                        return false
                    }
                    return Self.isWindowFullscreen(rect, on: screenFrames)
                }
                nextCinemaApp = hasFullscreenWindow ? (app.localizedName ?? app.bundleIdentifier) : nil
            } else {
                nextCinemaApp = nil
            }
        } else {
            nextCinemaApp = nil
        }
        if activeCinemaApp != nextCinemaApp {
            activeCinemaApp = nextCinemaApp
        }
    }

    func applySyncedAppearance(for phase: Phase) {
        guard syncMacAppearance, !AppModel.isRunningTests else { return }
        let wantsDark = phase == .evening || phase == .night
        guard lastSyncedDarkMode != wantsDark else { return }
        lastSyncedDarkMode = wantsDark
        Self.appearanceQueue.async {
            if Self.setNativeAppearanceDarkMode(wantsDark) {
                return
            }
            let flag = wantsDark ? "true" : "false"
            let source = "tell application \"System Events\" to tell appearance preferences to set dark mode to \(flag)"
            guard let script = NSAppleScript(source: source) else { return }
            var error: NSDictionary?
            script.executeAndReturnError(&error)
        }
    }

    private typealias SLSSetAppearanceThemeLegacyFn = @convention(c) (Bool) -> Void
    private nonisolated static let setAppearanceThemeLegacyFn: SLSSetAppearanceThemeLegacyFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let sym = dlsym(handle, "SLSSetAppearanceThemeLegacy")
        else {
            return nil
        }
        return unsafeBitCast(sym, to: SLSSetAppearanceThemeLegacyFn.self)
    }()

    /// Native <1 ms macOS Dark Mode toggle via SkyLight, avoiding AppleScript & Automation prompts.
    private nonisolated static func setNativeAppearanceDarkMode(_ dark: Bool) -> Bool {
        guard let fn = setAppearanceThemeLegacyFn else { return false }
        fn(dark)
        return true
    }

    nonisolated static func resolveOverride(
        cameraActive: Bool,
        cameraSafeEnabled: Bool,
        cinemaApp: String?,
        cinemaModeEnabled: Bool,
        appProfile: OpticalAppProfile? = nil,
        currentPhase: Phase
    ) -> ContextOverride {
        guard currentPhase == .evening || currentPhase == .night else {
            return .none
        }
        if cameraSafeEnabled && cameraActive {
            return .cameraSafe
        }
        if let appProfile, appProfile.enabled {
            return .app(appProfile)
        }
        if cinemaModeEnabled, let app = cinemaApp, !app.isEmpty {
            return .cinema(appName: app)
        }
        return .none
    }

    /// Returns true if `windowRect` covers at least 95% of any screen frame.
    nonisolated static func isWindowFullscreen(_ windowRect: CGRect, on screens: [CGRect]) -> Bool {
        for screen in screens {
            let screenArea = screen.width * screen.height
            guard screenArea > 0 else { continue }
            let overlap = windowRect.intersection(screen)
            guard !overlap.isNull else { continue }
            let overlapArea = overlap.width * overlap.height
            if overlapArea >= screenArea * 0.95 {
                return true
            }
        }
        return false
    }

    // MARK: - Workspace observers

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                self?.refreshCinemaState(frontmostApp: app ?? NSWorkspace.shared.frontmostApplication)
            }
        }
        let spaceObserver = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCinemaState(frontmostApp: NSWorkspace.shared.frontmostApplication)
            }
        }
        workspaceObservers = [activateObserver, spaceObserver]
    }

    private func removeWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - CoreMediaIO camera monitoring

    private func installCameraListeners() {
        var devicesAddress = Self.devicesPropertyAddress()
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                self.syncDeviceRunningListeners()
                self.refreshCameraState()
            }
        }
        let status = CMIOObjectAddPropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject),
            &devicesAddress,
            cmioQueue,
            block
        )
        if status == noErr {
            devicesListener = block
        }
        syncDeviceRunningListeners()
    }

    private func removeCameraListeners() {
        if let block = devicesListener {
            var devicesAddress = Self.devicesPropertyAddress()
            CMIOObjectRemovePropertyListenerBlock(
                CMIOObjectID(kCMIOObjectSystemObject),
                &devicesAddress,
                cmioQueue,
                block
            )
            devicesListener = nil
        }
        var runningAddress = Self.deviceRunningPropertyAddress()
        for (deviceID, block) in deviceRunningListeners {
            CMIOObjectRemovePropertyListenerBlock(deviceID, &runningAddress, cmioQueue, block)
        }
        deviceRunningListeners.removeAll()
    }

    private func syncDeviceRunningListeners() {
        let currentDevices = Set(Self.cameraDeviceIDs())
        var runningAddress = Self.deviceRunningPropertyAddress()

        for (deviceID, block) in deviceRunningListeners where !currentDevices.contains(deviceID) {
            CMIOObjectRemovePropertyListenerBlock(deviceID, &runningAddress, cmioQueue, block)
            deviceRunningListeners.removeValue(forKey: deviceID)
        }

        for deviceID in currentDevices where deviceRunningListeners[deviceID] == nil {
            guard CMIOObjectHasProperty(deviceID, &runningAddress) else { continue }
            let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.started else { return }
                    self.refreshCameraState()
                }
            }
            let status = CMIOObjectAddPropertyListenerBlock(deviceID, &runningAddress, cmioQueue, block)
            if status == noErr {
                deviceRunningListeners[deviceID] = block
            }
        }
    }

    private func refreshCameraState() {
        let active = Self.anyCameraRunning()
        if isCameraActive != active {
            isCameraActive = active
        }
    }

    private static func devicesPropertyAddress() -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    private static func deviceRunningPropertyAddress() -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    private static func inputStreamsPropertyAddress() -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIODevicePropertyScopeInput),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    private static func cameraDeviceIDs() -> [CMIOObjectID] {
        var address = devicesPropertyAddress()
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.stride
        guard count > 0 else { return [] }
        var devices = [CMIOObjectID](repeating: 0, count: count)
        var dataUsed: UInt32 = 0
        let status = devices.withUnsafeMutableBytes { rawBuffer in
            CMIOObjectGetPropertyData(
                CMIOObjectID(kCMIOObjectSystemObject),
                &address,
                0,
                nil,
                dataSize,
                &dataUsed,
                rawBuffer.baseAddress
            )
        }
        guard status == noErr else { return [] }
        let actualCount = Int(dataUsed) / MemoryLayout<CMIOObjectID>.stride
        return devices.prefix(actualCount).filter { hasInputStreams($0) }
    }

    private static func hasInputStreams(_ deviceID: CMIOObjectID) -> Bool {
        var address = inputStreamsPropertyAddress()
        var dataSize: UInt32 = 0
        let status = CMIOObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        return status == noErr && dataSize > 0
    }

    private static func isDeviceRunning(_ deviceID: CMIOObjectID) -> Bool {
        var address = deviceRunningPropertyAddress()
        guard CMIOObjectHasProperty(deviceID, &address) else { return false }
        var isRunning: UInt32 = 0
        var dataUsed: UInt32 = 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutableBytes(of: &isRunning) { rawBuffer in
            CMIOObjectGetPropertyData(deviceID, &address, 0, nil, size, &dataUsed, rawBuffer.baseAddress)
        }
        return status == noErr && isRunning != 0
    }

    private static func anyCameraRunning() -> Bool {
        cameraDeviceIDs().contains { isDeviceRunning($0) }
    }

    /// Converts AppKit `NSScreen.frame` rectangles (bottom-left origin) into
    /// Quartz display coordinates (top-left origin of the primary display) to match
    /// `CGWindowListCopyWindowInfo` bounds.
    private static func quartzScreenRects() -> [CGRect] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? screens.first?.frame.height
        else {
            return []
        }
        return screens.map { screen in
            let frame = screen.frame
            return CGRect(
                x: frame.origin.x,
                y: primaryHeight - frame.maxY,
                width: frame.width,
                height: frame.height
            )
        }
    }

    private enum Keys {
        static let cameraSafeEnabled = "ember.context.cameraSafeEnabled"
        static let cinemaModeEnabled = "ember.context.cinemaModeEnabled"
        static let syncMacAppearance = "ember.context.syncMacAppearance"
        static let appProfiles = "ember.context.appProfiles"
    }
}
