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

    @Published private(set) var samples: [CGDirectDisplayID: ScreenLuminanceSample] = [:]
    @Published private(set) var spatialGlare: [CGDirectDisplayID: SpatialGlareTelemetry] = [:]
    @Published private(set) var isRunning = false
    @Published private(set) var hasPermission: Bool = CGPreflightScreenCaptureAccess()

    private var streams: [CGDirectDisplayID: SCStream] = [:]
    private var outputs: [CGDirectDisplayID: StreamOutput] = [:]
    private var configureTask: Task<Void, Never>?
    private var configurationGeneration: UInt64 = 0
    private var screenParamsObserver: NSObjectProtocol?
    private let sampleQueue = DispatchQueue(label: "com.cohen.ember.photon-sampler", qos: .utility)

    init() {}

    deinit {
        configureTask?.cancel()
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func requestPermissionAndStart() {
        guard !AppModel.isRunningTests else { return }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        hasPermission = CGPreflightScreenCaptureAccess()
        if hasPermission {
            start()
        }
    }

    func start() {
        guard !AppModel.isRunningTests, !isRunning else { return }
        hasPermission = CGPreflightScreenCaptureAccess()
        guard hasPermission else { return }
        isRunning = true
        installDisplayObserverIfNeeded()
        scheduleConfigureStreams()
    }

    /// Rebuilds ScreenCaptureKit capture streams cleanly after display hot-plug,
    /// mirroring, or resolution parameter changes.
    func reconfigureStreams() {
        guard !AppModel.isRunningTests, isRunning else { return }
        scheduleConfigureStreams()
    }

    func stop() {
        isRunning = false
        configurationGeneration &+= 1
        configureTask?.cancel()
        configureTask = nil
        removeDisplayObserver()

        let activeStreams = Array(streams.values)
        streams.removeAll()
        outputs.removeAll()
        for stream in activeStreams {
            Task {
                try? await stream.stopCapture()
            }
        }
    }

    func injectSampleForTesting(
        _ sample: ScreenLuminanceSample,
        for displayID: CGDirectDisplayID,
        spatial: SpatialGlareTelemetry? = nil
    ) {
        samples[displayID] = sample
        if let spatial {
            spatialGlare[displayID] = spatial
        }
    }

    private func installDisplayObserverIfNeeded() {
        guard screenParamsObserver == nil else { return }
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconfigureStreams()
            }
        }
    }

    private func removeDisplayObserver() {
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParamsObserver = nil
        }
    }

    private func scheduleConfigureStreams() {
        configureTask?.cancel()
        configurationGeneration &+= 1
        let generation = configurationGeneration
        configureTask = Task { [weak self] in
            await self?.configureStreams(generation: generation)
        }
    }

    private func configureStreams(generation: UInt64) async {
        guard isRunning, !Task.isCancelled, configurationGeneration == generation else { return }

        // Stop any existing streams cleanly before building replacements for the current display topology.
        let previousStreams = Array(streams.values)
        streams.removeAll()
        outputs.removeAll()
        for stream in previousStreams {
            try? await stream.stopCapture()
        }

        guard isRunning, !Task.isCancelled, configurationGeneration == generation else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard isRunning, !Task.isCancelled, configurationGeneration == generation else { return }

            let activeIDs = Set(content.displays.map(\.displayID))
            samples = samples.filter { activeIDs.contains($0.key) }
            spatialGlare = spatialGlare.filter { activeIDs.contains($0.key) }

            // Exclude Ember's own application (optical veil, halo, HUD overlays) so
            // ScreenCaptureKit measures true underlying desktop luminance without feedback loops.
            let myBundleID = Bundle.main.bundleIdentifier
            let myPID = ProcessInfo.processInfo.processIdentifier
            let emberApps = content.applications.filter { app in
                (myBundleID != nil && app.bundleIdentifier == myBundleID)
                    || app.processID == myPID
            }

            for display in content.displays {
                guard isRunning, !Task.isCancelled, configurationGeneration == generation else { return }
                let displayID = display.displayID
                let filter = SCContentFilter(
                    display: display,
                    excludingApplications: emberApps,
                    exceptingWindows: []
                )
                let config = SCStreamConfiguration()
                // 32×18 BGRA = 2,304 bytes per frame: negligible GPU/memory footprint.
                config.width = 32
                config.height = 18
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.minimumFrameInterval = CMTime(value: 2, timescale: 3) // 1.5 Hz
                config.queueDepth = 2
                config.showsCursor = false

                let output = StreamOutput(displayID: displayID) { [weak self] id, sample, spatial in
                    Task { @MainActor [weak self] in
                        self?.ingest(sample, spatial: spatial, for: id)
                    }
                }
                let stream = SCStream(filter: filter, configuration: config, delegate: nil)
                do {
                    try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
                    try await stream.startCapture()
                } catch {
                    continue
                }

                // Re-check actor state after suspension so superseded or stopped runs never leak a stream.
                guard isRunning, !Task.isCancelled, configurationGeneration == generation else {
                    try? await stream.stopCapture()
                    return
                }
                streams[displayID] = stream
                outputs[displayID] = output
            }

            if !content.displays.isEmpty, streams.isEmpty {
                isRunning = false
                removeDisplayObserver()
            }
        } catch {
            if configurationGeneration == generation {
                isRunning = false
                removeDisplayObserver()
            }
        }
    }

    private func ingest(
        _ sample: ScreenLuminanceSample,
        spatial: SpatialGlareTelemetry,
        for displayID: CGDirectDisplayID
    ) {
        guard isRunning else { return }
        // Avoid triggering redundant publishes when screen content is steady.
        if let prev = samples[displayID], let prevSpatial = spatialGlare[displayID] {
            let delta = abs(prev.meanLinearR - sample.meanLinearR)
                + abs(prev.meanLinearG - sample.meanLinearG)
                + abs(prev.meanLinearB - sample.meanLinearB)
                + abs(prev.brightPixelFraction - sample.brightPixelFraction)
                + abs(prevSpatial.peakQuadrantGlare - spatial.peakQuadrantGlare) * 0.5
            if delta < 0.025 {
                return
            }
        }
        samples[displayID] = sample
        spatialGlare[displayID] = spatial
    }

    /// Pure, deterministic BGRA pixel-buffer summarizer (precomputed 256-entry sRGB LUT ->
    /// linear RGB + bright-pixel fraction + single-pass 4-quadrant spatial glare).
    ///
    /// Note: `ScreenLuminanceSample` is declared in `Ember/PhotonKernel.swift`; once post-merge
    /// adds defaulted `quadrantGlare` and `peakQuadrantGlare` fields there, `summarizeBGRA` can
    /// forward `spatial.quadrantGlare` and `spatial.peakQuadrantGlare` directly into it.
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

private final class StreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let displayID: CGDirectDisplayID
    private let onSample: @Sendable (CGDirectDisplayID, ScreenLuminanceSample, SpatialGlareTelemetry) -> Void

    init(
        displayID: CGDirectDisplayID,
        onSample: @escaping @Sendable (CGDirectDisplayID, ScreenLuminanceSample, SpatialGlareTelemetry) -> Void
    ) {
        self.displayID = displayID
        self.onSample = onSample
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        let (sample, spatial) = ScreenPhotonSampler.summarizeBGRAWithSpatialGlare(
            bytes: bytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
        onSample(displayID, sample, spatial)
    }
}
