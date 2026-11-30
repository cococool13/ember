import Combine
import Foundation
import Network
import Security

enum RoomLightKind: String, Codable, CaseIterable, Sendable {
    case hue
    case wled
    case webhook

    var title: String {
        switch self {
        case .hue: return "Philips Hue"
        case .wled: return "WLED"
        case .webhook: return "Home Assistant / Webhook"
        }
    }
}

struct RoomLightEndpoint: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = .init()
    var name: String
    var kind: RoomLightKind
    var host: String
    var enabled: Bool = true
    var groupID: String = "0"
}

struct RoomLightCommand: Equatable, Sendable {
    var kelvin: Double
    var dim: Double
    var phase: Phase
    var darkroom: Bool

    /// Reciprocal megakelvin clamped to Philips Hue's supported 153...500 range.
    var mired: Int {
        guard kelvin.isFinite, kelvin > 0 else { return 500 }
        let raw = Int((1_000_000.0 / kelvin).rounded())
        return min(500, max(153, raw))
    }

    /// Brightness scaled to Hue/WLED's 1...254 range.
    var hueBrightness: Int {
        let clamped = dim.isFinite ? min(1.0, max(0.0, dim)) : 0.0
        let raw = Int((clamped * 254.0).rounded())
        return min(254, max(1, raw))
    }

    /// 8-bit sRGB channels; pure red when darkroom mode is active.
    var rgb255: (r: Int, g: Int, b: Int) {
        if darkroom {
            return (255, 0, 0)
        }
        let rgb = Temperature.rgb(kelvin: kelvin)
        return (
            r: min(255, max(0, Int((rgb.r * 255.0).rounded()))),
            g: min(255, max(0, Int((rgb.g * 255.0).rounded()))),
            b: min(255, max(0, Int((rgb.b * 255.0).rounded())))
        )
    }

    func huePayload() -> [String: Any] {
        [
            "on": true,
            "ct": mired,
            "bri": hueBrightness,
            "transitiontime": 4,
        ]
    }

    func wledPayload() -> [String: Any] {
        let c = rgb255
        return [
            "on": true,
            "bri": hueBrightness,
            "seg": [["col": [[c.r, c.g, c.b]]]],
        ]
    }

    func webhookPayload() -> [String: Any] {
        [
            "kelvin": Int(kelvin.rounded()),
            "mired": mired,
            "dim": dim,
            "phase": phase.rawValue,
            "darkroom": darkroom,
        ]
    }
}

enum RoomLightError: LocalizedError, Equatable {
    case invalidHost
    case linkButtonNotPressed
    case unexpectedResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "Enter a valid IP address or hostname."
        case .linkButtonNotPressed:
            return "Press the link button on your Hue Bridge, then try again."
        case let .unexpectedResponse(message):
            return message
        }
    }
}

/// Stores per-endpoint credentials (Hue username or webhook bearer token) in the
/// macOS Keychain. Safe no-op during tests.
enum RoomLightKeychain {
    static let service = "com.cohen.ember.roomlight"

    private static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil
        {
            return true
        }
        return ProcessInfo.processInfo.arguments.contains { $0 == "-UITesting" || $0.contains("xctest") }
    }

    @discardableResult
    static func save(token: String, for endpointID: UUID) -> Bool {
        guard !isRunningTests else { return true }
        guard let data = token.data(using: .utf8) else { return false }

        delete(for: endpointID)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: endpointID.uuidString,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func read(for endpointID: UUID) -> String? {
        guard !isRunningTests else { return nil }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: endpointID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func delete(for endpointID: UUID) {
        guard !isRunningTests else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: endpointID.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Synchronizes Ember's current light state to local room lights (Philips Hue,
/// WLED, or Home Assistant / custom webhooks) with 8 Hz throttling.
@MainActor
final class RoomLightSync: ObservableObject {
    static let minSendInterval: TimeInterval = 0.125

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            if !enabled {
                inFlightTask?.cancel()
                pendingFlushTask?.cancel()
                lastSyncStatus = "Paused"
            }
        }
    }

    @Published private(set) var endpoints: [RoomLightEndpoint]
    @Published private(set) var discoveredHosts: [String] = []
    @Published private(set) var lastSyncStatus: String = "Not connected"
    @Published private(set) var isDiscovering: Bool = false

    private let defaults: UserDefaults
    private let session: URLSession
    private var browsers: [NWBrowser] = []
    private var discoveredSet: Set<String> = []
    private var lastSentTime: TimeInterval?
    private var pendingCommand: RoomLightCommand?
    private var inFlightTask: Task<Void, Never>?
    private var pendingFlushTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Keys.enabled)
        endpoints = Self.loadEndpoints(from: defaults)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func addEndpoint(_ endpoint: RoomLightEndpoint, token: String? = nil) {
        if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
            endpoints[index] = endpoint
        } else {
            endpoints.append(endpoint)
        }
        persistEndpoints()
        if let token, !token.isEmpty {
            RoomLightKeychain.save(token: token, for: endpoint.id)
        }
    }

    func removeEndpoint(id: UUID) {
        endpoints.removeAll { $0.id == id }
        persistEndpoints()
        RoomLightKeychain.delete(for: id)
    }

    func toggleEndpoint(id: UUID) {
        guard let index = endpoints.firstIndex(where: { $0.id == id }) else { return }
        endpoints[index].enabled.toggle()
        persistEndpoints()
    }

    func startDiscovery() {
        guard !AppModel.isRunningTests else { return }
        stopDiscovery()

        isDiscovering = true
        discoveredSet.removeAll()
        discoveredHosts = []

        let queue = DispatchQueue(label: "com.cohen.ember.roomlight.discovery", qos: .utility)
        for serviceType in ["_hue._tcp", "_wled._tcp"] {
            let descriptor = NWBrowser.Descriptor.bonjour(type: serviceType, domain: nil)
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let names = results.compactMap { result -> String? in
                    if case let .service(name, _, _, _) = result.endpoint {
                        return name
                    }
                    return nil
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for name in names {
                        self.discoveredSet.insert(name)
                    }
                    self.discoveredHosts = self.discoveredSet.sorted()
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }
    }

    func stopDiscovery() {
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        isDiscovering = false
    }

    /// Pairs with a Philips Hue Bridge on the local network and returns the
    /// newly issued API username.
    func pairHueBridge(host: String) async throws -> String {
        let cleaned = Self.sanitizeHost(host)
        guard !cleaned.isEmpty, let url = URL(string: "http://\(cleaned)/api") else {
            throw RoomLightError.invalidHost
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 6.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["devicetype": "ember#mac"])

        let (data, _) = try await session.data(for: request)

        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = entries.first
        else {
            throw RoomLightError.unexpectedResponse("Unexpected response from Hue Bridge.")
        }

        if let success = first["success"] as? [String: Any],
           let username = success["username"] as? String,
           !username.isEmpty
        {
            return username
        }

        if let error = first["error"] as? [String: Any] {
            if let type = error["type"] as? Int, type == 101 {
                throw RoomLightError.linkButtonNotPressed
            }
            if let description = error["description"] as? String, !description.isEmpty {
                if description.localizedCaseInsensitiveContains("link button") {
                    throw RoomLightError.linkButtonNotPressed
                }
                throw RoomLightError.unexpectedResponse(description)
            }
        }

        throw RoomLightError.linkButtonNotPressed
    }

    /// Sends `command` to all enabled endpoints, throttled to 8 Hz during live
    /// scrubbing so LAN devices glide smoothly without flooding.
    func sync(_ command: RoomLightCommand, immediate: Bool = false) {
        guard !AppModel.isRunningTests, enabled else { return }

        let activeEndpoints = endpoints.filter(\.enabled)
        guard !activeEndpoints.isEmpty else {
            lastSyncStatus = "No lights enabled"
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if Self.shouldSend(lastSent: lastSentTime, now: now, minInterval: Self.minSendInterval, immediate: immediate) {
            pendingCommand = nil
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            dispatch(command, to: activeEndpoints, at: now)
        } else {
            pendingCommand = command
            if pendingFlushTask == nil {
                let elapsed = now - (lastSentTime ?? now)
                let delay = max(0.005, Self.minSendInterval - elapsed)
                pendingFlushTask = Task { [weak self] in
                    let nanos = UInt64(delay * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                    guard !Task.isCancelled, let self, let pending = self.pendingCommand else { return }
                    self.pendingFlushTask = nil
                    self.pendingCommand = nil
                    self.sync(pending, immediate: true)
                }
            }
        }
    }

    /// Pure throttle check: allows a send immediately if `immediate` is set, if
    /// nothing has been sent yet, or if `minInterval` seconds have elapsed.
    static func shouldSend(
        lastSent: TimeInterval?,
        now: TimeInterval,
        minInterval: TimeInterval = 0.125,
        immediate: Bool
    ) -> Bool {
        if immediate {
            return true
        }
        guard let lastSent else {
            return true
        }
        return (now - lastSent) >= minInterval
    }

    // MARK: - Private dispatch & persistence

    private func dispatch(_ command: RoomLightCommand, to targets: [RoomLightEndpoint], at now: TimeInterval) {
        lastSentTime = now
        inFlightTask?.cancel()

        let requests: [(RoomLightEndpoint, URLRequest)] = targets.compactMap { endpoint in
            guard let request = Self.buildRequest(for: endpoint, command: command) else {
                return nil
            }
            return (endpoint, request)
        }
        guard !requests.isEmpty else {
            lastSyncStatus = "Check light addresses"
            return
        }

        let session = self.session
        inFlightTask = Task { [weak self] in
            var succeeded = 0
            let total = requests.count

            await withTaskGroup(of: Bool.self) { group in
                for (_, request) in requests {
                    group.addTask {
                        do {
                            let (_, response) = try await session.data(for: request)
                            if let http = response as? HTTPURLResponse {
                                return (200 ... 299).contains(http.statusCode)
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                }
                for await ok in group {
                    if ok {
                        succeeded += 1
                    }
                }
            }

            guard !Task.isCancelled, let self else { return }
            if succeeded == total {
                self.lastSyncStatus = total == 1 ? "Synced 1 light" : "Synced \(total) lights"
            } else if succeeded > 0 {
                self.lastSyncStatus = "Synced \(succeeded) of \(total) lights"
            } else {
                self.lastSyncStatus = "Unreachable"
            }
        }
    }

    private static func buildRequest(for endpoint: RoomLightEndpoint, command: RoomLightCommand) -> URLRequest? {
        let token = RoomLightKeychain.read(for: endpoint.id)
        switch endpoint.kind {
        case .hue:
            let host = sanitizeHost(endpoint.host)
            guard !host.isEmpty, let token, !token.isEmpty else { return nil }
            let group = endpoint.groupID.isEmpty ? "0" : endpoint.groupID
            guard let url = URL(string: "http://\(host)/api/\(token)/groups/\(group)/action") else {
                return nil
            }
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: command.huePayload())
            return request

        case .wled:
            let host = sanitizeHost(endpoint.host)
            guard !host.isEmpty, let url = URL(string: "http://\(host)/json/state") else {
                return nil
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: command.wledPayload())
            return request

        case .webhook:
            let trimmed = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let urlString = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
            guard let url = URL(string: urlString) else { return nil }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try? JSONSerialization.data(withJSONObject: command.webhookPayload())
            return request
        }
    }

    private static func sanitizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("https://") {
            host.removeFirst("https://".count)
        } else if host.hasPrefix("http://") {
            host.removeFirst("http://".count)
        }
        while host.hasSuffix("/") {
            host.removeLast()
        }
        return host
    }

    private func persistEndpoints() {
        if let data = try? JSONEncoder().encode(endpoints) {
            defaults.set(data, forKey: Keys.endpoints)
        }
    }

    private static func loadEndpoints(from defaults: UserDefaults) -> [RoomLightEndpoint] {
        guard let data = defaults.data(forKey: Keys.endpoints),
              let decoded = try? JSONDecoder().decode([RoomLightEndpoint].self, from: data)
        else {
            return []
        }
        return decoded
    }

    private enum Keys {
        static let enabled = "roomLightSync.enabled"
        static let endpoints = "roomLightSync.endpoints"
    }
}
