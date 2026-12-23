import AppKit
import CoreLocation
import Foundation

enum LocationAccess: Equatable {
    case unknown
    case asking
    case locating
    case allowed
    case denied
    case unavailable
}

/// One saved place for sunrise and sunset. Without a fix, the city this Mac's time zone is named after: the sun is then off by
/// the hour or so a time zone is wide, and nobody has to be asked. A menu-bar app asks while a window
/// is visible, then keeps the coordinate instead of leaving location running.
@MainActor
final class LocationService: NSObject, CLLocationManagerDelegate, ObservableObject {
    @Published private(set) var latitude: Double
    @Published private(set) var longitude: Double
    @Published private(set) var access: LocationAccess = .unknown

    private let manager: CLLocationManager
    private let requestTimeout: TimeInterval
    private let applicationIsActive: @MainActor () -> Bool
    private let timeZone: () -> TimeZone
    private var activationObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var timeout: DispatchWorkItem?
    private var pendingLocationRequest = false
    private var fetching = false
    private let defaults: UserDefaults
    private var hasFix = false
    private var fixAt = Date.distantPast
    private var lastFetch = Date.distantPast
    private var failures = 0
    /// The first authorization callback arrives when the delegate is set.
    /// Fetching then would ask for a fix before the panel is ready.
    private var started = false

    init(
        defaults: UserDefaults = .standard,
        manager: CLLocationManager = CLLocationManager(),
        requestTimeout: TimeInterval = 20,
        applicationIsActive: @escaping @MainActor () -> Bool = { @MainActor in NSApp.isActive },
        timeZone: @escaping () -> TimeZone = { .current }
    ) {
        self.defaults = defaults
        self.manager = manager
        self.requestTimeout = requestTimeout
        self.applicationIsActive = applicationIsActive
        self.timeZone = timeZone
        (latitude, longitude) = Self.place(of: timeZone())
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.requestLocationIfActive() }
        }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.timeZoneChanged() }
        }
        if let lat = defaults.object(forKey: Keys.latitude) as? Double,
           let lon = defaults.object(forKey: Keys.longitude) as? Double
        {
            latitude = lat
            longitude = lon
            hasFix = true
        }
        lastFetch = defaults.object(forKey: Keys.fetchedAt) as? Date ?? .distantPast
        switch manager.authorizationStatus {
        case .denied, .restricted:
            applyDenied()
        case .authorizedAlways, .authorizedWhenInUse:
            access = hasFix ? .allowed : .locating
        default:
            access = .unknown
        }
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocationServices") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The coordinates macOS lists for the zone. One that isn't a place, such as GMT, gets the equator and the meridian its clock is
    /// set by: 12-hour days, at the right time.
    static func place(of timeZone: TimeZone, at date: Date = Date()) -> (latitude: Double, longitude: Double) {
        let name = renamedZones[timeZone.identifier] ?? timeZone.identifier
        let table = (try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8)) ?? ""
        for line in table.split(separator: "\n") where !line.hasPrefix("#") {
            let columns = line.split(separator: "\t")
            if columns.count > 2, columns[2] == name, let place = coordinates(String(columns[1])) {
                return place
            }
        }
        // Daylight saving moves the clock, not the sun.
        let offset = timeZone.secondsFromGMT(for: date) - Int(timeZone.daylightSavingTimeOffset(for: date))
        // Past the date line UTC+13 is 165° west.
        return (0, remainder(Double(offset) / 240, 360))
    }

    /// macOS still uses the old names. The table only has the new ones.
    private static let renamedZones = [
        "Asia/Calcutta": "Asia/Kolkata",
        "Asia/Katmandu": "Asia/Kathmandu",
        "Asia/Rangoon": "Asia/Yangon",
        "Asia/Saigon": "Asia/Ho_Chi_Minh",
        "Europe/Kiev": "Europe/Kyiv",
        "Pacific/Enderbury": "Pacific/Kanton",
    ]

    /// ISO 6709: `+5230+01322` or `+404251-0740023`, in degrees, minutes and maybe seconds.
    private static func coordinates(_ text: String) -> (latitude: Double, longitude: Double)? {
        guard let split = text.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        func degrees(_ part: Substring, digits: Int) -> Double? {
            let number = part.dropFirst()
            guard let whole = Double(number.prefix(digits)), let minutes = Double(number.dropFirst(digits).prefix(2)) else { return nil }
            let seconds = Double(number.dropFirst(digits + 2)) ?? 0
            return (part.hasPrefix("-") ? -1 : 1) * (whole + minutes / 60 + seconds / 3600)
        }
        guard let latitude = degrees(text[..<split], digits: 2), let longitude = degrees(text[split...], digits: 3) else { return nil }
        return (latitude, longitude)
    }

    private func timeZoneChanged() {
        guard !hasFix else { return }
        let place = Self.place(of: timeZone())
        if (latitude, longitude) != place {
            (latitude, longitude) = place
        }
    }

    /// Activation is asynchronous: requesting before it completes is ignored by macOS.
    func request() {
        started = true
        NSApp.activate()
        switch manager.authorizationStatus {
        case .notDetermined:
            guard access != .asking else { return }
            access = .asking
            pendingLocationRequest = true
            armTimeout()
            requestLocationIfActive()
        case .denied, .restricted:
            applyDenied()
        default:
            fetch()
        }
    }

    /// A wake can mean a new city. One fix, and no prompt.
    func refresh() {
        started = true
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            fetch()
        case .denied, .restricted:
            if access != .denied {
                applyDenied()
            }
        default:
            break
        }
    }

    /// Refresh a place we are already allowed to use. Does not prompt.
    func resumeIfAuthorized() {
        started = true
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            if access == .denied || access == .unknown || !hasFix {
                fetch()
                return
            }
            if Date().timeIntervalSince(lastFetch) < 12 * 3600 {
                if access != .allowed {
                    access = .allowed
                }
                return
            }
            fetch()
        case .denied, .restricted:
            if access != .denied {
                applyDenied()
            }
        default:
            if access != .unknown, access != .asking {
                access = .unknown
            }
        }
    }

    // CLLocationManager calls its delegate on the thread that made it, which is
    // the main thread. Stay synchronous there; hop only if that ever changes.
    // The argument is always our own `manager`, so it never crosses actors.
    nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { authorizationChanged() }
        } else {
            Task { @MainActor [weak self] in self?.authorizationChanged() }
        }
    }

    nonisolated func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { apply(loc) }
        } else {
            Task { @MainActor [weak self] in self?.apply(loc) }
        }
    }

    nonisolated func locationManager(_: CLLocationManager, didFailWithError error: Error) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { fail(with: error) }
        } else {
            Task { @MainActor [weak self] in self?.fail(with: error) }
        }
    }

    private func authorizationChanged() {
        switch manager.authorizationStatus {
        case .notDetermined:
            if access != .asking {
                access = .unknown
            }
        case .denied, .restricted:
            applyDenied()
        default:
            pendingLocationRequest = false
            guard started else {
                access = hasFix ? .allowed : .locating
                return
            }
            if fetching {
                access = hasFix ? .allowed : .locating
            } else {
                fetch()
            }
        }
    }

    private func fail(with error: Error) {
        if (error as? CLError)?.code == .denied {
            applyDenied()
            return
        }
        guard fetching else { return }
        guard !hasFix else { finishRequest(); return }
        failures += 1
        if failures < 2 {
            manager.requestLocation()
            return
        }
        finishRequest()
        access = .unavailable
    }

    private func requestLocationIfActive() {
        guard pendingLocationRequest, applicationIsActive() else { return }
        pendingLocationRequest = false
        fetching = true
        failures = 0
        // Native macOS prompts when a location service starts, unlike iOS.
        manager.requestLocation()
    }

    private func armTimeout() {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finishRequest()
            self.access = self.hasFix ? .allowed : .unavailable
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout, execute: work)
    }

    private func finishRequest() {
        timeout?.cancel()
        timeout = nil
        pendingLocationRequest = false
        fetching = false
        manager.stopUpdatingLocation()
    }

    private func fetch() {
        guard !fetching else { return }
        fetching = true
        failures = 0
        access = hasFix ? .allowed : .locating
        armTimeout()
        manager.requestLocation()
    }

    private func apply(_ loc: CLLocation) {
        guard loc.horizontalAccuracy >= 0, loc.timestamp >= fixAt else { return }
        finishRequest()
        fixAt = loc.timestamp
        lastFetch = Date()
        defaults.set(lastFetch, forKey: Keys.fetchedAt)
        latitude = loc.coordinate.latitude
        longitude = loc.coordinate.longitude
        hasFix = true
        access = .allowed
        defaults.set(latitude, forKey: Keys.latitude)
        defaults.set(longitude, forKey: Keys.longitude)
    }

    private func applyDenied() {
        finishRequest()
        hasFix = false
        fixAt = .distantPast
        (latitude, longitude) = Self.place(of: timeZone())
        access = .denied
        defaults.removeObject(forKey: Keys.latitude)
        defaults.removeObject(forKey: Keys.longitude)
        defaults.removeObject(forKey: Keys.fetchedAt)
    }

    deinit {
        timeout?.cancel()
        for observer in [activationObserver, timeZoneObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private enum Keys {
        static let latitude = "locationLatitude"
        static let longitude = "locationLongitude"
        static let fetchedAt = "locationFetchedAt"
    }
}
