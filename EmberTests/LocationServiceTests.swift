import AppKit
import CoreLocation
import Combine
import XCTest
import Security
@testable import Ember

@MainActor
final class LocationServiceTests: XCTestCase {
    func testMissingPermissionCallbackDoesNotSpinForever() async throws {
        let suite = "EmberLocationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = SilentLocationManager()
        let service = LocationService(defaults: defaults, manager: manager, requestTimeout: 0.05)
        service.request()
        XCTAssertEqual(service.access, .asking)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotEqual(service.access, .asking, "Missing Core Location callback must offer recovery, not spin forever")
    }

    func testPermissionRequestWaitsForForegroundActivation() async throws {
        var active = false
        let manager = SilentLocationManager()
        let service = makeService(manager: manager, applicationIsActive: { active })
        service.request()
        XCTAssertEqual(manager.locationRequests, 0)
        active = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await Task.yield()
        XCTAssertEqual(manager.locationRequests, 1)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await Task.yield()
        XCTAssertEqual(manager.locationRequests, 1, "Do not repeat the permission dialog")
        XCTAssertEqual(manager.authorizationRequests, 0, "Native macOS prompts by starting the location service")
    }

    func testMissingFixCallbackCanRetryWithoutDuplicateFetches() async throws {
        let manager = SilentLocationManager()
        manager.status = .authorizedAlways
        let service = makeService(manager: manager, requestTimeout: 0.05)
        service.request()
        service.resumeIfAuthorized()
        service.refresh()
        XCTAssertEqual(manager.locationRequests, 1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(service.access, .unavailable)
        XCTAssertGreaterThan(manager.stops, 0)
        service.request()
        XCTAssertEqual(manager.locationRequests, 2)
        XCTAssertEqual(service.access, .locating)
    }

    func testValidFixCancelsTimeoutAndPersistsOnlyAfterSuccess() async throws {
        let suite = "EmberLocationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = SilentLocationManager()
        manager.status = .authorizedAlways
        let service = LocationService(defaults: defaults, manager: manager, requestTimeout: 0.05)
        service.request()
        XCTAssertNil(defaults.object(forKey: "locationFetchedAt"))
        let fix = CLLocation(latitude: 40, longitude: -70)
        service.locationManager(manager, didUpdateLocations: [fix])
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(service.access, .allowed)
        XCTAssertNotNil(defaults.object(forKey: "locationFetchedAt"))
        XCTAssertEqual(defaults.double(forKey: "locationLatitude"), 40)
    }

    func testDenialStopsSpinnerAndNeverRequestsAgain() {
        let manager = SilentLocationManager()
        let service = makeService(manager: manager)
        service.request()
        manager.status = .denied
        service.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(service.access, .denied)
        service.request()
        XCTAssertEqual(service.access, .denied)
        XCTAssertEqual(manager.locationRequests, 1, "Denial must not start another request")
    }

    func testCachedLocationDoesNotInvalidateScreensOnReopen() {
        let suite = "EmberCachedLocationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(40.0, forKey: "locationLatitude")
        defaults.set(-70.0, forKey: "locationLongitude")
        defaults.set(Date(), forKey: "locationFetchedAt")
        let manager = SilentLocationManager()
        manager.status = .authorizedAlways
        let service = LocationService(defaults: defaults, manager: manager)
        var invalidations = 0
        let observation = service.objectWillChange.sink { invalidations += 1 }
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<1_000 { service.resumeIfAuthorized() }
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        withExtendedLifetime(observation) {}
        print("EMBER_LOCATION_REOPEN 1000_calls_ms=\(elapsed) invalidations=\(invalidations)")
        XCTAssertEqual(service.access, .allowed)
        XCTAssertEqual(manager.locationRequests, 0)
        XCTAssertEqual(invalidations, 0, "A fresh saved location must not invalidate all screens on every open")
        manager.status = .denied
        service.resumeIfAuthorized()
        XCTAssertEqual(service.access, .denied)
        XCTAssertGreaterThan(invalidations, 0, "Real permission changes must still reach the screens")
    }

    func testEveryZoneOfThisMacHasAPlaceWithTheSunAboutWhereItsClockSays() throws {
        for (name, latitude, longitude) in [
            ("Europe/London", 51.5, -0.1), ("America/New_York", 40.7, -74.0), ("Asia/Tokyo", 35.7, 139.7), ("Australia/Sydney", -33.9, 151.2),
            ("Asia/Calcutta", 22.5, 88.4),
        ] {
            let place = LocationService.place(of: try XCTUnwrap(TimeZone(identifier: name)))
            XCTAssertEqual(place.latitude, latitude, accuracy: 0.1, name); XCTAssertEqual(place.longitude, longitude, accuracy: 0.1, name)
        }
        let gmt = LocationService.place(of: try XCTUnwrap(TimeZone(secondsFromGMT: 0)))
        XCTAssertEqual(gmt.latitude, 0); XCTAssertEqual(gmt.longitude, 0)
        let east = LocationService.place(of: try XCTUnwrap(TimeZone(secondsFromGMT: 5 * 3600)))
        XCTAssertEqual(east.longitude, 75)

        var placeless: [String] = []
        for name in TimeZone.knownTimeZoneIdentifiers {
            let zone = try XCTUnwrap(TimeZone(identifier: name)), place = LocationService.place(of: zone)
            XCTAssertTrue((-90 ... 90).contains(place.latitude) && (-180 ... 180).contains(place.longitude), name)
            if place.latitude == 0 { placeless.append(name) }
        }
        XCTAssertLessThan(placeless.count, 25, "\(placeless)")
    }

    func testThePlaceMovesWithTheTimeZoneUnlessThereIsAFix() async throws {
        var zone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        func makeService(latitude: Double?) -> LocationService {
            let suite = "EmberZones.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
            if let latitude {
                defaults.set(latitude, forKey: "locationLatitude"); defaults.set(-70.0, forKey: "locationLongitude")
            }
            return LocationService(defaults: defaults, manager: SilentLocationManager(), timeZone: { zone })
        }
        let free = makeService(latitude: nil), fixed = makeService(latitude: 40)
        XCTAssertEqual(free.latitude, 51.5, accuracy: 0.1); XCTAssertEqual(free.access, .unknown, "and nobody is asked")
        zone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        for _ in 0 ..< 100 where free.longitude < 100 { await Task.yield() }
        XCTAssertEqual(free.longitude, 139.7, accuracy: 0.1)
        XCTAssertEqual(fixed.latitude, 40)
    }

    func testSignedAppIncludesLocationResourceAccess() throws {
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code), errSecSuccess)
        var information: CFDictionary?
        XCTAssertEqual(SecCodeCopySigningInformation(try XCTUnwrap(code), SecCSFlags(rawValue: kSecCSSigningInformation), &information), errSecSuccess)
        let fields = try XCTUnwrap(information) as NSDictionary
        let entitlements = try XCTUnwrap(fields[kSecCodeInfoEntitlementsDict] as? [String: Any])
        XCTAssertEqual(entitlements["com.apple.security.personal-information.location"] as? Bool, true,
                       "Hardened Runtime requires the location entitlement before it can prompt")
    }

    private func makeService(manager: CLLocationManager, requestTimeout: TimeInterval = 20,
                             applicationIsActive: @escaping () -> Bool = { true }) -> LocationService {
        let suite = "EmberLocationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return LocationService(defaults: defaults, manager: manager, requestTimeout: requestTimeout,
                               applicationIsActive: applicationIsActive)
    }
}

private final class SilentLocationManager: CLLocationManager {
    var status: CLAuthorizationStatus = .notDetermined
    var authorizationRequests = 0
    var locationRequests = 0
    var stops = 0
    override var authorizationStatus: CLAuthorizationStatus { status }
    override func requestWhenInUseAuthorization() { authorizationRequests += 1 }
    override func requestLocation() { locationRequests += 1 }
    override func stopUpdatingLocation() { stops += 1 }
}
