import AppKit
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Per-quadrant spatial glare telemetry computed in the same single pass as `ScreenLuminanceSample`.
/// Ordered `[topLeft, topRight, bottomLeft, bottomRight]`, each in `0...1`.
struct SpatialGlareTelemetry: Equatable, Sendable {
    var quadrantGlare: [Double] = [0.25, 0.25, 0.25, 0.25]
    var peakQuadrantGlare: Double = 0.25

    static let neutral = SpatialGlareTelemetry()
}

/// A display that can be captured now. The app gets them from ScreenCaptureKit; tests bring their own.
struct CaptureSource {
    var displayID: CGDirectDisplayID
    /// Starts a stream and returns what ends it. `onStop` is for a stream that ends in any other way, and says whether that was the
    /// user.
    var start: @MainActor (
        _ onSample: @escaping @Sendable (ScreenLuminanceSample) -> Void,
        _ onStop: @escaping @Sendable (_ byUser: Bool) -> Void
    ) async throws -> @MainActor () async -> Void
}

/// Samples a tiny 32×18 downsampled framebuffer via ScreenCaptureKit (~1.5 Hz, <0.2 ms GPU)
/// to measure the real-time linear RGB and white-glare fraction emitted by each display.
/// Strictly opt-in: only starts when the user enables the Melanopic Photon Thermostat
/// and Screen Recording permission is already granted (or explicitly requested).
@MainActor
final class ScreenPhotonSampler: ObservableObject {
    /// Precomputed 256-entry sRGB byte (0...255) -> linear light (0...1) lookup table.
    /// Computed once at static initialization to eliminate `pow()` calls from pixel hot loops.
    nonisolated static let sRGBToLinearLUT: [Double] = (0 ..< 256).map { byte in
        sRGBToLinear(Double(byte) / 255.0)
    }

    /// How long to wait before each new try at a display that has no stream. Right after a wake ScreenCaptureKit may not list it yet,
    /// and while the screen is locked it lists none. The last delay goes on for as long as it takes.
    static let retryDelays: [TimeInterval] = [1, 2, 5, 15, 30, 60]

    @Published private(set) var samples: [CGDirectDisplayID: ScreenLuminanceSample] = [:]
    @Published private(set) var isRunning = false
    @Published private(set) var hasPermission: Bool

    private final class Stream {
        let size: CGSize
        var hasStopped = false
        var end: @MainActor () async -> Void = {}

        init(size: CGSize) {
            self.size = size
        }
    }

    private let sources: @MainActor () async throws -> [CaptureSource]
    private let isAllowed: () -> Bool
    private let desktop: @MainActor () -> [CGDirectDisplayID: CGSize]
    private let wait: (TimeInterval) async throws -> Void
    /// In tests only with sources of their own.
    private let canCapture: Bool
    private var streams: [CGDirectDisplayID: Stream] = [:]
    /// The displays that are to have a stream, and their sizes.
    private var layout: [CGDirectDisplayID: CGSize] = [:]
    /// The user has stopped these. They get a new stream with the next layout, or when the sampler starts again.
    private var declined: Set<CGDirectDisplayID> = []
    private var configureTask: Task<Void, Never>?
    private var delays = retryDelays[...]
    private var screenParamsObserver: NSObjectProtocol?

    init(
        sources: (@MainActor () async throws -> [CaptureSource])? = nil,
        isAllowed: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
        desktop: (@MainActor () -> [CGDirectDisplayID: CGSize])? = nil,
        wait: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.sources = sources ?? { try await ScreenPhotonSampler.capturableDisplays() }
        self.isAllowed = isAllowed
        self.desktop = desktop ?? { ScreenPhotonSampler.currentLayout() }
        self.wait = wait
        canCapture = sources != nil || !AppModel.isRunningTests
        hasPermission = isAllowed()
    }

    deinit {
        configureTask?.cancel()
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func requestPermissionAndStart() {
        guard canCapture else { return }
        if !isAllowed() {
            _ = CGRequestScreenCaptureAccess()
        }
        start()
    }

    func start() {
        guard canCapture, !isRunning else { return }
        hasPermission = isAllowed()
        guard hasPermission else { return }
        isRunning = true
        installDisplayObserverIfNeeded()
        displaysChanged()
    }

    /// Does nothing until a display has come, gone or changed its size. macOS says that screen parameters changed whenever the HDR
    /// headroom moves too, for a video or Ember's own halo.
    func displaysChanged() {
        guard isRunning else { return }
        let current = desktop()
        guard current != layout else { return }
        layout = current
        declined = []
        delays = Self.retryDelays[...]
        if samples.keys.contains(where: { current[$0] == nil }) {
            samples = samples.filter { current[$0.key] != nil }
        }
        configureStreams()
    }

    private static func currentLayout() -> [CGDirectDisplayID: CGSize] {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return Dictionary(NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[key] as? CGDirectDisplayID).map { ($0, screen.frame.size) }
        }, uniquingKeysWith: { first, _ in first })
    }

    func stop() {
        isRunning = false
        configureTask?.cancel()
        configureTask = nil
        layout = [:]
        removeDisplayObserver()

        let activeStreams = Array(streams.values)
        streams.removeAll()
        Task {
            for stream in activeStreams {
                await stream.end()
            }
        }
    }

    func injectSampleForTesting(_ sample: ScreenLuminanceSample, for displayID: CGDirectDisplayID) {
        samples[displayID] = sample
    }

    private func installDisplayObserverIfNeeded() {
        guard screenParamsObserver == nil else { return }
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.displaysChanged()
            }
        }
    }

    private func removeDisplayObserver() {
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParamsObserver = nil
        }
    }

    // MARK: - Streams

    /// Keeps at it until every display has a stream. One that can't have one now gets another try later, and the rest go on.
    private func configureStreams(after delay: TimeInterval? = nil) {
        configureTask?.cancel()
        configureTask = Task { [weak self, wait] in
            var delay = delay
            var tries = 0
            repeat {
                if let delay {
                    try? await wait(delay)
                }
                await self?.matchLayout()
                tries += 1
                delay = Task.isCancelled ? nil : self?.delayBeforeNextTry(after: tries)
            } while delay != nil
        }
    }

    /// Nil once every display has a stream.
    private func delayBeforeNextTry(after tries: Int) -> TimeInterval? {
        guard !missing.isEmpty else {
            configureTask = nil
            return nil
        }
        // What was on a display a second ago, or before it slept, is a fair guess at first. Later it isn't, and without a sample the
        // thermostat leaves that display alone.
        if tries > 1, samples.keys.contains(where: { streams[$0] == nil }) {
            samples = samples.filter { streams[$0.key] != nil }
        }
        return nextDelay()
    }

    private func nextDelay() -> TimeInterval? {
        delays.count > 1 ? delays.popFirst() : delays.first
    }

    /// Ends the streams of displays that are gone or have another size, and starts the ones that are missing, where it can.
    private func matchLayout() async {
        guard !Task.isCancelled else { return }
        let outdated = streams.filter { layout[$0.key] != $0.value.size }
        for displayID in outdated.keys {
            streams[displayID] = nil
        }
        for stream in outdated.values {
            await stream.end()
        }
        guard !Task.isCancelled, !missing.isEmpty else { return }
        do {
            for source in try await sources() where !Task.isCancelled && missing.contains(source.displayID) {
                await startStream(from: source)
            }
        } catch SCStreamError.userDeclined where !Task.isCancelled {
            stop()
            hasPermission = false
        } catch {}
    }

    private var missing: Set<CGDirectDisplayID> {
        Set(layout.keys).subtracting(streams.keys).subtracting(declined)
    }

    private func startStream(from source: CaptureSource) async {
        let displayID = source.displayID
        guard let size = layout[displayID] else { return }
        let stream = Stream(size: size)
        do {
            stream.end = try await source.start(
                { [weak self] sample in
                    Task { @MainActor [weak self] in self?.ingest(sample, for: displayID) }
                },
                // Not `stream` itself, which holds on to this closure through `end`.
                { [weak self, weak stream] byUser in
                    Task { @MainActor [weak self, weak stream] in
                        guard let stream else { return }
                        self?.streamStopped(stream, on: displayID, byUser: byUser)
                    }
                }
            )
        } catch {
            return
        }
        // Switched off or overtaken by a newer layout in the meantime, or over before it began.
        guard !Task.isCancelled, !stream.hasStopped else {
            await stream.end()
            return
        }
        streams[displayID] = stream
    }

    /// The user stopped it, its display is gone, or macOS gave up on it, as it does when the screen is locked.
    private func streamStopped(_ stream: Stream, on displayID: CGDirectDisplayID, byUser: Bool) {
        stream.hasStopped = true
        // Not the one that has taken its place since.
        guard streams[displayID] === stream else { return }
        streams[displayID] = nil
        samples[displayID] = nil
        if byUser {
            declined.insert(displayID)
        } else if configureTask == nil {
            configureStreams(after: nextDelay())
        }
    }

    private static func capturableDisplays() async throws -> [CaptureSource] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Exclude Ember's own application (optical veil, halo, HUD overlays) so
        // ScreenCaptureKit measures true underlying desktop luminance without feedback loops.
        let myBundleID = Bundle.main.bundleIdentifier
        let myPID = ProcessInfo.processInfo.processIdentifier
        let emberApps = content.applications.filter { app in
            (myBundleID != nil && app.bundleIdentifier == myBundleID)
                || app.processID == myPID
        }
        return content.displays.map { display in
            CaptureSource(displayID: display.displayID) { onSample, onStop in
                let config = SCStreamConfiguration()
                // 32×18 BGRA = 2,304 bytes per frame: negligible GPU/memory footprint.
                config.width = 32
                config.height = 18
                config.preservesAspectRatio = false
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.minimumFrameInterval = CMTime(value: 2, timescale: 3) // 1.5 Hz
                config.queueDepth = 2
                config.showsCursor = false

                let output = StreamOutput(onSample: onSample, onStop: onStop)
                let stream = SCStream(
                    filter: SCContentFilter(display: display, excludingApplications: emberApps, exceptingWindows: []),
                    configuration: config,
                    delegate: output
                )
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
                try await stream.startCapture()
                return {
                    try? await stream.stopCapture()
                    withExtendedLifetime(output) {}
                }
            }
        }
    }

    private static let sampleQueue = DispatchQueue(label: "com.cohen.ember.photon-sampler", qos: .utility)

    private func ingest(_ sample: ScreenLuminanceSample, for displayID: CGDirectDisplayID) {
        guard isRunning else { return }
        // Avoid triggering redundant publishes when screen content is steady.
        if let prev = samples[displayID] {
            let delta = abs(prev.meanLinearR - sample.meanLinearR)
                + abs(prev.meanLinearG - sample.meanLinearG)
                + abs(prev.meanLinearB - sample.meanLinearB)
                + abs(prev.brightPixelFraction - sample.brightPixelFraction)
                + abs(prev.peakQuadrantGlare - sample.peakQuadrantGlare) * 0.5
            if delta < 0.025 {
                return
            }
        }
        samples[displayID] = sample
    }

    /// Pure, deterministic BGRA pixel-buffer summarizer (precomputed 256-entry sRGB LUT ->
    /// linear RGB + bright-pixel fraction + single-pass 4-quadrant spatial glare).
    nonisolated static func summarizeBGRA(
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> ScreenLuminanceSample {
        summarizeBGRAWithSpatialGlare(
            bytes: bytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        ).sample
    }

    /// Single-pass BGRA summarizer returning both `ScreenLuminanceSample` and 4-quadrant
    /// `[TL, TR, BL, BR]` spatial glare telemetry using the precomputed 256-entry `sRGBToLinearLUT`.
    nonisolated static func summarizeBGRAWithSpatialGlare(
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> (sample: ScreenLuminanceSample, spatial: SpatialGlareTelemetry) {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            return (.neutralDesktop, .neutral)
        }

        let halfW = width >> 1
        let halfH = height >> 1

        var tlR = 0.0, tlG = 0.0, tlB = 0.0
        var trR = 0.0, trG = 0.0, trB = 0.0
        var blR = 0.0, blG = 0.0, blB = 0.0
        var brR = 0.0, brG = 0.0, brB = 0.0
        var tlBright = 0, trBright = 0, blBright = 0, brBright = 0

        let halfWBytes = halfW &* 4
        let fullWBytes = width &* 4

        sRGBToLinearLUT.withUnsafeBufferPointer { lutBuf in
            guard let lut = lutBuf.baseAddress else { return }

            // Top band (TL + TR)
            var y = 0
            while y < halfH {
                var px = bytes.advanced(by: y &* bytesPerRow)
                let mid = px.advanced(by: halfWBytes)
                let end = px.advanced(by: fullWBytes)
                while px < mid {
                    let b = lut[Int(px[0])]
                    let g = lut[Int(px[1])]
                    let r = lut[Int(px[2])]
                    tlR += r
                    tlG += g
                    tlB += b
                    if 0.2126 * r + 0.7152 * g + 0.0722 * b >= 0.48 {
                        tlBright &+= 1
                    }
                    px = px.advanced(by: 4)
                }
                while px < end {
                    let b = lut[Int(px[0])]
                    let g = lut[Int(px[1])]
                    let r = lut[Int(px[2])]
                    trR += r
                    trG += g
                    trB += b
                    if 0.2126 * r + 0.7152 * g + 0.0722 * b >= 0.48 {
                        trBright &+= 1
                    }
                    px = px.advanced(by: 4)
                }
                y &+= 1
            }

            // Bottom band (BL + BR)
            while y < height {
                var px = bytes.advanced(by: y &* bytesPerRow)
                let mid = px.advanced(by: halfWBytes)
                let end = px.advanced(by: fullWBytes)
                while px < mid {
                    let b = lut[Int(px[0])]
                    let g = lut[Int(px[1])]
                    let r = lut[Int(px[2])]
                    blR += r
                    blG += g
                    blB += b
                    if 0.2126 * r + 0.7152 * g + 0.0722 * b >= 0.48 {
                        blBright &+= 1
                    }
                    px = px.advanced(by: 4)
                }
                while px < end {
                    let b = lut[Int(px[0])]
                    let g = lut[Int(px[1])]
                    let r = lut[Int(px[2])]
                    brR += r
                    brG += g
                    brB += b
                    if 0.2126 * r + 0.7152 * g + 0.0722 * b >= 0.48 {
                        brBright &+= 1
                    }
                    px = px.advanced(by: 4)
                }
                y &+= 1
            }
        }

        let total = width * height
        let inv = 1.0 / Double(total)
        let sumR = tlR + trR + blR + brR
        let sumG = tlG + trG + blG + brG
        let sumB = tlB + trB + blB + brB
        let brightCount = tlBright + trBright + blBright + brBright

        let meanR = sumR * inv
        let meanG = sumG * inv
        let meanB = sumB * inv
        let brightFrac = Double(brightCount) * inv
        let meanLum = 0.2126 * meanR + 0.7152 * meanG + 0.0722 * meanB
        let glare = min(1.0, max(0.0, 0.55 * meanLum + 0.45 * brightFrac))

        let rightW = width - halfW
        let bottomH = height - halfH
        let tlGlare = quadrantGlareScore(r: tlR, g: tlG, b: tlB, bright: tlBright, count: halfW * halfH, fallback: glare)
        let trGlare = quadrantGlareScore(r: trR, g: trG, b: trB, bright: trBright, count: rightW * halfH, fallback: glare)
        let blGlare = quadrantGlareScore(r: blR, g: blG, b: blB, bright: blBright, count: halfW * bottomH, fallback: glare)
        let brGlare = quadrantGlareScore(r: brR, g: brG, b: brB, bright: brBright, count: rightW * bottomH, fallback: glare)
        let peakGlare = max(max(tlGlare, trGlare), max(blGlare, brGlare))

        let sample = ScreenLuminanceSample(
            meanLinearR: meanR,
            meanLinearG: meanG,
            meanLinearB: meanB,
            brightPixelFraction: brightFrac,
            glareScore: glare,
            quadrantGlare: [tlGlare, trGlare, blGlare, brGlare],
            peakQuadrantGlare: peakGlare
        )
        let spatial = SpatialGlareTelemetry(
            quadrantGlare: [tlGlare, trGlare, blGlare, brGlare],
            peakQuadrantGlare: peakGlare
        )
        return (sample, spatial)
    }

    @inline(__always)
    private nonisolated static func quadrantGlareScore(
        r: Double,
        g: Double,
        b: Double,
        bright: Int,
        count: Int,
        fallback: Double
    ) -> Double {
        guard count > 0 else { return fallback }
        let inv = 1.0 / Double(count)
        let lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) * inv
        let brightFrac = Double(bright) * inv
        return min(1.0, max(0.0, 0.55 * lum + 0.45 * brightFrac))
    }

    nonisolated static func sRGBToLinear(_ c: Double) -> Double {
        let clamped = min(1.0, max(0.0, c))
        if clamped <= 0.04045 {
            return clamped / 12.92
        }
        return pow((clamped + 0.055) / 1.055, 2.4)
    }
}

/// Frames and the end of one stream, both off the main thread.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let onSample: @Sendable (ScreenLuminanceSample) -> Void
    private let onStop: @Sendable (_ byUser: Bool) -> Void

    init(
        onSample: @escaping @Sendable (ScreenLuminanceSample) -> Void,
        onStop: @escaping @Sendable (_ byUser: Bool) -> Void
    ) {
        self.onSample = onSample
        self.onStop = onStop
    }

    /// `stopCapture()` doesn't come by here.
    func stream(_: SCStream, didStopWithError error: Error) {
        onStop((error as? SCStreamError)?.code == .userStopped)
    }

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return
        }
        onSample(ScreenPhotonSampler.summarizeBGRA(
            bytes: baseAddress.assumingMemoryBound(to: UInt8.self),
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer)
        ))
    }
}
