import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Samples a tiny 32×18 downsampled framebuffer via ScreenCaptureKit (~1.5 Hz, <0.2 ms GPU)
/// to measure the real-time linear RGB and white-glare fraction emitted by each display.
/// Strictly opt-in: only starts when the user enables the Melanopic Photon Thermostat
/// and Screen Recording permission is already granted (or explicitly requested).
@MainActor
final class ScreenPhotonSampler: ObservableObject {
    @Published private(set) var samples: [CGDirectDisplayID: ScreenLuminanceSample] = [:]
    @Published private(set) var isRunning = false
    @Published private(set) var hasPermission: Bool = CGPreflightScreenCaptureAccess()

    private var streams: [CGDirectDisplayID: SCStream] = [:]
    private var outputs: [CGDirectDisplayID: StreamOutput] = [:]
    private let sampleQueue = DispatchQueue(label: "com.cohen.ember.photon-sampler", qos: .utility)

    init() {}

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

        Task { [weak self] in
            await self?.configureStreams()
        }
    }

    func stop() {
        isRunning = false
        let activeStreams = streams.values
        streams.removeAll()
        outputs.removeAll()
        for stream in activeStreams {
            Task {
                try? await stream.stopCapture()
            }
        }
    }

    func injectSampleForTesting(_ sample: ScreenLuminanceSample, for displayID: CGDirectDisplayID) {
        samples[displayID] = sample
    }

    private func configureStreams() async {
        guard isRunning else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard isRunning else { return }

            for display in content.displays {
                let displayID = display.displayID
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                // 32×18 BGRA = 2,304 bytes per frame: negligible GPU/memory footprint.
                config.width = 32
                config.height = 18
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.minimumFrameInterval = CMTime(value: 2, timescale: 3) // 1.5 Hz
                config.queueDepth = 2
                config.showsCursor = false

                let output = StreamOutput(displayID: displayID) { [weak self] id, sample in
                    Task { @MainActor [weak self] in
                        self?.ingest(sample, for: id)
                    }
                }
                let stream = SCStream(filter: filter, configuration: config, delegate: nil)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
                try await stream.startCapture()
                streams[displayID] = stream
                outputs[displayID] = output
            }
        } catch {
            isRunning = false
        }
    }

    private func ingest(_ sample: ScreenLuminanceSample, for displayID: CGDirectDisplayID) {
        // Avoid triggering redundant publishes when screen content is steady.
        if let prev = samples[displayID] {
            let delta = abs(prev.meanLinearR - sample.meanLinearR)
                + abs(prev.meanLinearG - sample.meanLinearG)
                + abs(prev.meanLinearB - sample.meanLinearB)
                + abs(prev.brightPixelFraction - sample.brightPixelFraction)
            if delta < 0.025 {
                return
            }
        }
        samples[displayID] = sample
    }

    /// Pure, deterministic BGRA pixel-buffer summarizer (sRGB EOTF → linear RGB + bright-pixel fraction).
    nonisolated static func summarizeBGRA(
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> ScreenLuminanceSample {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            return .neutralDesktop
        }
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var brightCount = 0
        let total = width * height

        for y in 0 ..< height {
            let row = bytes.advanced(by: y * bytesPerRow)
            for x in 0 ..< width {
                let offset = x * 4
                let b = sRGBToLinear(Double(row[offset]) / 255.0)
                let g = sRGBToLinear(Double(row[offset + 1]) / 255.0)
                let r = sRGBToLinear(Double(row[offset + 2]) / 255.0)
                sumR += r
                sumG += g
                sumB += b
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if lum >= 0.48 { // ~0.72 sRGB white/light surface
                    brightCount += 1
                }
            }
        }

        let inv = 1.0 / Double(total)
        let meanR = sumR * inv
        let meanG = sumG * inv
        let meanB = sumB * inv
        let brightFrac = Double(brightCount) * inv
        let meanLum = 0.2126 * meanR + 0.7152 * meanG + 0.0722 * meanB
        let glare = min(1.0, max(0.0, 0.55 * meanLum + 0.45 * brightFrac))

        return ScreenLuminanceSample(
            meanLinearR: meanR,
            meanLinearG: meanG,
            meanLinearB: meanB,
            brightPixelFraction: brightFrac,
            glareScore: glare
        )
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
    private let onSample: @Sendable (CGDirectDisplayID, ScreenLuminanceSample) -> Void

    init(displayID: CGDirectDisplayID, onSample: @escaping @Sendable (CGDirectDisplayID, ScreenLuminanceSample) -> Void) {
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
        let sample = ScreenPhotonSampler.summarizeBGRA(
            bytes: bytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
        onSample(displayID, sample)
    }
}
