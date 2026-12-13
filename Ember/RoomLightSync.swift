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
    /// `false` once a Hue Bridge says these lamps take no `xy` color.
    var colorCapable: Bool? = nil
}

/// The triangle of colors a Hue lamp can make, in CIE 1931 xy (Signify gamuts A, B and C).
struct HueGamut: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        var x: Double
        var y: Double
    }

    var red: Point
    var green: Point
    var blue: Point

    static let a = HueGamut(red: Point(x: 0.704, y: 0.296), green: Point(x: 0.2151, y: 0.7106), blue: Point(x: 0.138, y: 0.08))
    static let b = HueGamut(red: Point(x: 0.675, y: 0.322), green: Point(x: 0.409, y: 0.518), blue: Point(x: 0.167, y: 0.04))
    static let c = HueGamut(red: Point(x: 0.6915, y: 0.3083), green: Point(x: 0.17, y: 0.7), blue: Point(x: 0.1532, y: 0.0475))

    /// `p` itself when the lamp can make it, otherwise the closest color on the edge.
    func clamp(_ p: Point) -> Point {
        guard p.x.isFinite, p.y.isFinite else { return red }
        let edges = [(red, green), (green, blue), (blue, red)]
        let sides = edges.map { a, b in (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) }
        if sides.allSatisfy({ $0 >= 0 }) || sides.allSatisfy({ $0 <= 0 }) { return p }
        return edges.map { a, b -> Point in
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            guard length > 1e-12 else { return a }
            let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
            return Point(x: a.x + t * dx, y: a.y + t * dy)
        }.min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) } ?? p
    }
}

struct RoomLightCommand: Equatable, Sendable {
    var kelvin: Double
    var dim: Double
    var phase: Phase
    var darkroom: Bool

    /// `kelvin` when it is usable, otherwise the warmest Hue white.
    private var usableKelvin: Double {
        kelvin.isFinite && kelvin > 0 ? min(40000, max(1000, kelvin)) : 2000
    }

    /// Reciprocal megakelvin clamped to Philips Hue's supported 153...500 range.
    var mired: Int {
        min(500, max(153, Int((1_000_000.0 / usableKelvin).rounded())))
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
        let rgb = Temperature.rgb(kelvin: usableKelvin)
        return (
            r: min(255, max(0, Int((rgb.r * 255.0).rounded()))),
            g: min(255, max(0, Int((rgb.g * 255.0).rounded()))),
            b: min(255, max(0, Int((rgb.b * 255.0).rounded())))
        )
    }

    /// Color temperature stops at 2000 K on Hue. Below that, and for Darkroom, only `xy` gets there.
    var needsColor: Bool {
        darkroom || usableKelvin < 2000
    }

    func huePayload(transition: TimeInterval = 0.4) -> [String: Any] {
        [
            "on": true,
            // A white-only lamp asked for Darkroom gets its warmest white.
            "ct": darkroom ? 500 : mired,
            "bri": hueBrightness,
            "transitiontime": Self.tenths(transition),
        ]
    }

    /// CIE 1931 `xy` in place of `ct`. Hue ignores `ct` when both are sent.
    func hueXYPayload(gamut: HueGamut = .c, transition: TimeInterval = 0.4) -> [String: Any] {
        let point: HueGamut.Point
        if darkroom {
            point = gamut.red
        } else {
            let white = ColorScience.planckianChromaticity(kelvin: usableKelvin)
            point = gamut.clamp(HueGamut.Point(x: white.x, y: white.y))
        }
        return [
            "on": true,
            "xy": [(point.x * 10000).rounded() / 10000, (point.y * 10000).rounded() / 10000],
            "bri": hueBrightness,
            "transitiontime": Self.tenths(transition),
        ]
    }

    func wledPayload(transition: TimeInterval = 0.4) -> [String: Any] {
        let c = rgb255
        return [
            "on": true,
            "bri": hueBrightness,
            "tt": Self.tenths(transition),
            "seg": [["col": [[c.r, c.g, c.b]]]],
        ]
    }

    func webhookPayload() -> [String: Any] {
        [
            "kelvin": Int(usableKelvin.rounded()),
            "mired": mired,
            // JSONSerialization raises on NaN and infinity.
            "dim": dim.isFinite ? min(1.0, max(0.0, dim)) : 0.0,
            "phase": phase.rawValue,
            "darkroom": darkroom,
        ]
    }

    /// Hue and WLED count transitions in tenths of a second.
    private static func tenths(_ seconds: TimeInterval) -> Int {
        Int((min(60, max(0, seconds)) * 10).rounded())
    }
}

/// How the last request to one light went.
struct RoomLightHealth: Equatable, Sendable {
    /// `nil` when the light never answered.
    var lastLatencyMs: Double?
    var lastError: String?
    var lastSuccessAt: Date?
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
/// WLED, or Home Assistant / custom webhooks). Each light has its own queue.
@MainActor
final class RoomLightSync: ObservableObject {
    static let minSendInterval: TimeInterval = 0.125
    /// A Hue Bridge takes about one group command a second.
    static let hueSendInterval: TimeInterval = 1.0
    /// How long to wait before each new try at a command that didn't get through: a lamp without power, a router that restarts. After
    /// the last one the light stays as it is until there is a new command.
    static let retryDelays: [TimeInterval] = [2, 5, 15, 30, 60]
    private static let addressError = "Check the light's address and key."

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            if !enabled {
                for id in lanes.keys {
                    forgetCommand(for: id)
                }
                lastSyncStatus = "Paused"
            }
        }
    }

    @Published private(set) var endpoints: [RoomLightEndpoint]
    @Published private(set) var discoveredHosts: [String] = []
    @Published private(set) var lastSyncStatus: String = "Not connected"
    @Published private(set) var isDiscovering: Bool = false
    @Published private(set) var health: [UUID: RoomLightHealth] = [:]

    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    /// At most one request in flight and one command waiting. A newer command replaces the waiting one.
    private struct Lane {
        var pending: RoomLightCommand?
        var immediate = false
        var lastStart: TimeInterval?
        var worker: Task<Void, Never>?
        /// The last command, when it didn't get through.
        var missed: RoomLightCommand?
        /// Waits to send it once more.
        var retry: Task<Void, Never>?
        var retriesLeft = ArraySlice<TimeInterval>()
    }

    private let defaults: UserDefaults
    private let session: URLSession
    private let transport: Transport
    private let wait: (TimeInterval) async throws -> Void
    private let now: () -> TimeInterval
    /// In tests only with a transport of their own.
    private let canSend: Bool
    private var browsers: [NWBrowser] = []
    private var discoveredSet: Set<String> = []
    private var lanes: [UUID: Lane] = [:]

    init(
        defaults: UserDefaults = .standard,
        transport: Transport? = nil,
        wait: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.defaults = defaults
        self.wait = wait
        self.now = now
        canSend = transport != nil || !AppModel.isRunningTests
        enabled = defaults.bool(forKey: Keys.enabled)
        endpoints = Self.loadEndpoints(from: defaults)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        self.session = session
        self.transport = transport ?? { try await session.data(for: $0) }
    }

    func addEndpoint(_ endpoint: RoomLightEndpoint, token: String? = nil) {
        if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
            endpoints[index] = endpoint
            health[endpoint.id] = nil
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
        forgetCommand(for: id)
        health[id] = nil
        RoomLightKeychain.delete(for: id)
    }

    func toggleEndpoint(id: UUID) {
        guard let index = endpoints.firstIndex(where: { $0.id == id }) else { return }
        endpoints[index].enabled.toggle()
        persistEndpoints()
        if !endpoints[index].enabled {
            forgetCommand(for: id)
        }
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

    /// Queues `command` for every enabled light. Each light gets the newest
    /// command at the pace it can take; commands in between are dropped.
    /// `immediate` skips the pacing wait.
    func sync(_ command: RoomLightCommand, immediate: Bool = false) {
        guard canSend, enabled else { return }

        let activeEndpoints = endpoints.filter(\.enabled)
        guard !activeEndpoints.isEmpty else {
            lastSyncStatus = "No lights enabled"
            return
        }

        for endpoint in activeEndpoints {
            let id = endpoint.id
            forgetCommand(for: id)
            lanes[id, default: Lane()].retriesLeft = Self.retryDelays[...]
            send(command, to: id, immediate: immediate)
        }
    }

    /// Sends the last command once more to the lights that missed it, with all its tries. The others hear nothing: a command also
    /// switches a lamp on, and somebody may have switched it off since.
    func catchUp() {
        guard canSend, enabled else { return }
        for id in endpoints.filter(\.enabled).map(\.id) {
            guard let lane = lanes[id], lane.worker != nil || lane.missed != nil else { continue }
            cancelRetries(of: id)
            lanes[id]?.retriesLeft = Self.retryDelays[...]
            // One that is on its way has its tries back with that.
            if lane.worker == nil, let command = lane.missed {
                send(command, to: id)
            }
        }
    }

    /// Ember is off or nobody is looking. A command that is still in flight isn't tried again either.
    func cancelRetries() {
        for id in lanes.keys {
            cancelRetries(of: id)
        }
    }

    private func cancelRetries(of id: UUID) {
        lanes[id]?.retry?.cancel()
        lanes[id]?.retry = nil
        lanes[id]?.retriesLeft = []
    }

    private func forgetCommand(for id: UUID) {
        lanes[id]?.pending = nil
        lanes[id]?.missed = nil
        cancelRetries(of: id)
    }

    private func send(_ command: RoomLightCommand, to id: UUID, immediate: Bool = false) {
        var lane = lanes[id] ?? Lane()
        lane.pending = command
        lane.immediate = lane.immediate || immediate
        if lane.worker == nil {
            lane.worker = Task { [weak self] in await self?.drain(id) }
        }
        lanes[id] = lane
    }

    private func retry(_ command: RoomLightCommand, to id: UUID) {
        // A newer command is already waiting for its turn.
        guard enabled, lanes[id]?.pending == nil else { return }
        lanes[id]?.missed = command
        guard let delay = lanes[id]?.retriesLeft.popFirst() else { return }
        lanes[id]?.retry = Task { [weak self, wait] in
            try? await wait(delay)
            guard !Task.isCancelled, let self else { return }
            self.lanes[id]?.retry = nil
            // It has waited longer than any pace asks for.
            self.send(command, to: id, immediate: true)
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

    private func drain(_ id: UUID) async {
        while enabled, let lane = lanes[id], let command = lane.pending,
              let endpoint = endpoints.first(where: { $0.id == id && $0.enabled })
        {
            let now = self.now()
            let interval = endpoint.kind == .hue ? Self.hueSendInterval : Self.minSendInterval
            if !Self.shouldSend(lastSent: lane.lastStart, now: now, minInterval: interval, immediate: lane.immediate) {
                // Wake, then take whatever is newest by then.
                try? await wait(max(0.005, interval - (now - (lane.lastStart ?? now))))
                continue
            }
            lanes[id]?.pending = nil
            lanes[id]?.immediate = false
            lanes[id]?.lastStart = now
            if await deliver(command, to: endpoint) {
                lanes[id]?.missed = nil
            } else {
                retry(command, to: id)
            }
        }
        lanes[id]?.worker = nil
    }

    /// False when the same command is worth another try. A light that answers and refuses would refuse it again, and an address
    /// that isn't one won't turn into one.
    ///
    /// Request URLs carry the Hue key: never log them or put them in an error.
    private func deliver(_ command: RoomLightCommand, to endpoint: RoomLightEndpoint) async -> Bool {
        guard let request = Self.buildRequest(for: endpoint, command: command) else {
            record(endpoint.id, error: Self.addressError)
            return true
        }
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let (data, response) = try await transport(request)
            let latency = (ProcessInfo.processInfo.systemUptime - started) * 1000
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            guard (200 ... 299).contains(status) else {
                record(endpoint.id, latency: latency, error: "HTTP \(status)")
                // A server that is down, too busy or timed out hasn't refused anything.
                return status < 500 && status != 408 && status != 429
            }
            guard endpoint.kind == .hue else {
                record(endpoint.id, latency: latency)
                return true
            }
            guard let errors = Self.hueErrors(in: data) else {
                record(endpoint.id, latency: latency, error: "Unexpected response from Hue Bridge.")
                return false
            }
            if Self.sendsColor(command, to: endpoint),
               errors.contains(where: { $0.type == 6 && $0.description.contains("xy") })
            {
                // White Ambiance lamps: remember it, then send the same light as `ct`.
                markWhiteOnly(endpoint.id)
                if lanes[endpoint.id]?.pending == nil {
                    lanes[endpoint.id]?.pending = command
                }
                return true
            }
            record(endpoint.id, latency: latency, error: errors.first?.description)
            return true
        } catch {
            record(endpoint.id, error: error.localizedDescription)
            return false
        }
    }

    /// A Hue Bridge answers HTTP 200 even when it refuses part of a command.
    /// `nil` when the body is not a Hue reply.
    private static func hueErrors(in data: Data) -> [(type: Int, description: String)]? {
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return entries.compactMap { entry in
            guard let error = entry["error"] as? [String: Any] else { return nil }
            return (error["type"] as? Int ?? 0, error["description"] as? String ?? "Hue Bridge refused the command.")
        }
    }

    private func markWhiteOnly(_ id: UUID) {
        guard let index = endpoints.firstIndex(where: { $0.id == id }) else { return }
        endpoints[index].colorCapable = false
        persistEndpoints()
    }

    private func record(_ id: UUID, latency: Double? = nil, error: String? = nil) {
        guard endpoints.contains(where: { $0.id == id }) else { return }
        var entry = health[id] ?? RoomLightHealth()
        entry.lastLatencyMs = latency
        entry.lastError = error
        if error == nil {
            entry.lastSuccessAt = Date()
        }
        health[id] = entry
        refreshStatus()
    }

    private func refreshStatus() {
        guard enabled else { return }
        let active = endpoints.filter(\.enabled)
        let results = active.compactMap { health[$0.id] }
        // Wait until every light has answered once.
        guard !active.isEmpty, results.count == active.count else { return }
        let succeeded = results.filter { $0.lastError == nil }.count
        if succeeded == active.count {
            lastSyncStatus = succeeded == 1 ? "Synced 1 light" : "Synced \(succeeded) lights"
        } else if succeeded > 0 {
            lastSyncStatus = "Synced \(succeeded) of \(active.count) lights"
        } else if results.allSatisfy({ $0.lastError == Self.addressError }) {
            lastSyncStatus = "Check light addresses"
        } else {
            // A light that answered and refused is not unreachable.
            lastSyncStatus = results.first { $0.lastLatencyMs != nil }?.lastError ?? "Unreachable"
        }
    }

    private static func sendsColor(_ command: RoomLightCommand, to endpoint: RoomLightEndpoint) -> Bool {
        command.needsColor && endpoint.colorCapable != false
    }

    private static func buildRequest(for endpoint: RoomLightEndpoint, command: RoomLightCommand) -> URLRequest? {
        let token = RoomLightKeychain.read(for: endpoint.id)
        switch endpoint.kind {
        case .hue:
            let host = sanitizeHost(endpoint.host)
            let group = endpoint.groupID.isEmpty ? "0" : endpoint.groupID
            // Bridge keys can contain hyphens.
            guard !host.isEmpty, let token, isPathSegment(token, also: "-"), isPathSegment(group),
                  let url = URL(string: "http://\(host)/api/\(token)/groups/\(group)/action")
            else {
                return nil
            }
            let payload = sendsColor(command, to: endpoint) ? command.hueXYPayload() : command.huePayload()
            return jsonRequest(url, method: "PUT", body: payload)

        case .wled:
            let host = sanitizeHost(endpoint.host)
            guard !host.isEmpty, let url = URL(string: "http://\(host)/json/state") else {
                return nil
            }
            return jsonRequest(url, method: "POST", body: command.wledPayload())

        case .webhook:
            guard let url = webhookURL(endpoint.host) else { return nil }
            var request = jsonRequest(url, method: "POST", body: command.webhookPayload())
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            return request
        }
    }

    private static func jsonRequest(_ url: URL, method: String, body: [String: Any]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func isPathSegment(_ text: String, also extra: String = "") -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) || extra.contains($0) }
    }

    /// `host`, `host:port` or `[ipv6]:port`. Anything that could re-aim the request
    /// (userinfo, path, query, fragment) gives an empty string.
    private static func sanitizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = host.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) {
            host.removeSubrange(scheme)
        }
        while host.hasSuffix("/") {
            host.removeLast()
        }
        guard host.wholeMatch(of: #/(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_.-]+)(:[0-9]{1,5})?/#) != nil else { return "" }
        return host
    }

    /// `http` or `https` only, and no credentials in the address. Paths and queries belong to webhooks.
    private static func webhookURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed.contains("://") ? trimmed : "http://\(trimmed)"),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              url.user == nil, url.password == nil
        else {
            return nil
        }
        return url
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
