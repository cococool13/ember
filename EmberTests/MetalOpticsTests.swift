import CoreGraphics
@testable import Ember
import Foundation
import Metal
import QuartzCore
import simd
import XCTest

final class MetalOpticsTests: XCTestCase {
    // MARK: - Portable IEEE-754 Half-Float (binary16 -> Float32) Decoder

    /// Architecture-independent IEEE-754 binary16 decoder (safe on both arm64 and x86_64 without Float16).
    private static func decodeHalfFloat(_ bits: UInt16) -> Float {
        let sign = UInt32((bits >> 15) & 0x1)
        let exp = UInt32((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)

        if exp == 0 {
            if mant == 0 {
                return Float(bitPattern: sign << 31)
            }
            // Subnormal: (-1)^sign * 2^-14 * (mant / 1024) = mant * 2^-24
            let magnitude = Float(mant) * 5.9604645e-8
            return sign == 0 ? magnitude : -magnitude
        }
        if exp == 31 {
            if mant == 0 {
                return Float(bitPattern: (sign << 31) | 0x7F80_0000)
            }
            return Float(bitPattern: (sign << 31) | 0x7FC0_0000 | (mant << 13))
        }
        let floatExp = exp + 112
        let floatMant = mant << 13
        return Float(bitPattern: (sign << 31) | (floatExp << 23) | floatMant)
    }

    private struct BGRA8Pixel {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        var rf: Float { Float(r) / 255.0 }
        var gf: Float { Float(g) / 255.0 }
        var bf: Float { Float(b) / 255.0 }
        var af: Float { Float(a) / 255.0 }
    }

    private struct RGBA16FPixel {
        let rawR: UInt16
        let rawG: UInt16
        let rawB: UInt16
        let rawA: UInt16
        let r: Float
        let g: Float
        let b: Float
        let a: Float

        var isBitExactZero: Bool {
            rawR == 0 && rawG == 0 && rawB == 0 && rawA == 0
        }
    }

    /// Reads a `.bgra8Unorm` texture pixel using AppKit bottom-left coordinates `(x, appKitY)`.
    private func readBGRA8Pixel(from texture: MTLTexture, x: Int, appKitY: Int) -> BGRA8Pixel {
        let metalY = texture.height - 1 - appKitY
        return readBGRA8PixelTopLeft(from: texture, x: x, y: metalY)
    }

    private func readBGRA8PixelTopLeft(from texture: MTLTexture, x: Int, y: Int) -> BGRA8Pixel {
        var bytes = [UInt8](repeating: 0, count: 4)
        let region = MTLRegionMake2D(x, y, 1, 1)
        texture.getBytes(&bytes, bytesPerRow: 4, from: region, mipmapLevel: 0)
        // BGRA8 layout: [0]=B, [1]=G, [2]=R, [3]=A
        return BGRA8Pixel(r: bytes[2], g: bytes[1], b: bytes[0], a: bytes[3])
    }

    /// Reads an `.rgba16Float` texture pixel using top-left coordinates `(x, y)`.
    private func readRGBA16FPixel(from texture: MTLTexture, x: Int, y: Int) -> RGBA16FPixel {
        var halfs = [UInt16](repeating: 0, count: 4)
        let region = MTLRegionMake2D(x, y, 1, 1)
        halfs.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                texture.getBytes(base, bytesPerRow: 8, from: region, mipmapLevel: 0)
            }
        }
        return RGBA16FPixel(
            rawR: halfs[0],
            rawG: halfs[1],
            rawB: halfs[2],
            rawA: halfs[3],
            r: Self.decodeHalfFloat(halfs[0]),
            g: Self.decodeHalfFloat(halfs[1]),
            b: Self.decodeHalfFloat(halfs[2]),
            a: Self.decodeHalfFloat(halfs[3])
        )
    }

    /// Exact W3C / CoreAnimation premultiplied `multiplyBlendMode` over an opaque backdrop `D`:
    /// `C_out = (1 - Sa) * D + S_rgb * D`.
    private static func compositeMultiply(source: BGRA8Pixel, over backdrop: SIMD3<Float>) -> SIMD3<Float> {
        let s = SIMD3<Float>(source.rf, source.gf, source.bf)
        let sa = source.af
        return (1.0 - sa) * backdrop + s * backdrop
    }

    // MARK: - 1. Uniform ABI Alignment & Stride

    func testUniformStructAlignmentAndStrideMatchMetalABI() {
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.size, 192)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.stride, 192)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.alignment, 16)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.gainsAndOpacity), 0)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.viewportAndFeather), 16)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.loupe), 32)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.config), 48)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.aperture0), 64)
        XCTAssertEqual(MemoryLayout<OpticalVeilUniforms>.offset(of: \.aperture7), 176)

        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.size, 48)
        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.stride, 48)
        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.alignment, 16)
        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.offset(of: \.emissionAndOpacity), 0)
        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.offset(of: \.geometry), 16)
        XCTAssertEqual(MemoryLayout<DawnBoostHaloUniforms>.offset(of: \.notchAndSky), 32)

        // Verify stationary determinism (no time-varying clock inside equality keys).
        let config = SurroundConfiguration(target: DisplayEngine.Target(kelvin: 2400, dim: 0.8), darkroom: false)
        let u1 = config.makeUniforms(
            viewportSize: CGSize(width: 1440, height: 900),
            viewportScale: 2.0,
            opacity: 1.0,
            apertures: [CGRect(x: 100, y: 120, width: 600, height: 400)]
        )
        let u2 = config.makeUniforms(
            viewportSize: CGSize(width: 1440, height: 900),
            viewportScale: 2.0,
            opacity: 1.0,
            apertures: [CGRect(x: 100, y: 120, width: 600, height: 400)]
        )
        XCTAssertEqual(u1, u2)
    }

    func testPortableHalfFloatDecoderSanity() {
        XCTAssertEqual(Self.decodeHalfFloat(0x0000), 0.0)
        XCTAssertEqual(Self.decodeHalfFloat(0x3C00), 1.0, accuracy: 1e-6)
        XCTAssertEqual(Self.decodeHalfFloat(0x4000), 2.0, accuracy: 1e-6)
        XCTAssertEqual(Self.decodeHalfFloat(0x3E00), 1.5, accuracy: 1e-6)
        XCTAssertEqual(Self.decodeHalfFloat(0xBC00), -1.0, accuracy: 1e-6)
        XCTAssertGreaterThan(Self.decodeHalfFloat(0x0001), 0.0)
        XCTAssertTrue(Self.decodeHalfFloat(0x7C00).isInfinite)
        XCTAssertTrue(Self.decodeHalfFloat(0x7E00).isNaN)
    }

    // MARK: - 2. Real GPU Optical Veil Shader Verification

    func testOpticalVeilApertureAndLoupePunchExactZeroHolesAndMatchLUTGains() throws {
        guard let renderer = OpticalVeilRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        let width = 256
        let height = 256
        let target = DisplayEngine.Target(kelvin: 2200, dim: 0.85)
        let config = SurroundConfiguration(
            target: target,
            darkroom: false,
            primaries: .displayP3,
            useBradford: true,
            cornerRadius: 12.0,
            featherPixels: 1.5,
            compositingMode: .multiplyBackdrop
        )

        // Asymmetric aperture rect in AppKit bottom-left points to verify exact Y-axis orientation.
        let aperture = CGRect(x: 40, y: 50, width: 80, height: 70)
        let loupeCenter = CGPoint(x: 190, y: 180)
        let loupeRadius: CGFloat = 32
        let uniforms = config.makeUniforms(
            viewportSize: CGSize(width: width, height: height),
            viewportScale: 1.0,
            opacity: 1.0,
            apertures: [aperture],
            loupeCenter: loupeCenter,
            loupeRadius: loupeRadius,
            loupeStrength: 1.0
        )

        let texture = try XCTUnwrap(renderer.renderOffscreen(uniforms: uniforms, width: width, height: height))

        // Inside aperture center (80, 85) -> exact (0, 0, 0, 0).
        let apertureCenter = readBGRA8Pixel(from: texture, x: 80, appKitY: 85)
        XCTAssertEqual(apertureCenter.r, 0)
        XCTAssertEqual(apertureCenter.g, 0)
        XCTAssertEqual(apertureCenter.b, 0)
        XCTAssertEqual(apertureCenter.a, 0)

        // Inside circular Loupe center (190, 180) -> exact (0, 0, 0, 0).
        let loupePixel = readBGRA8Pixel(from: texture, x: 190, appKitY: 180)
        XCTAssertEqual(loupePixel.r, 0)
        XCTAssertEqual(loupePixel.g, 0)
        XCTAssertEqual(loupePixel.b, 0)
        XCTAssertEqual(loupePixel.a, 0)

        // Bounding-box corner (41, 51) sits outside the 12 pt rounded-rect corner arc -> veiled!
        let roundedCornerOutside = readBGRA8Pixel(from: texture, x: 41, appKitY: 51)
        XCTAssertGreaterThan(roundedCornerOutside.a, 200, "Rounded-rect corner arc should veil outside the 12 pt radius")

        // 0.5 px outside right edge of aperture (x = 120, center at x = 120.5 -> sd = +0.5 inside 1.5 px feather).
        let edgePixel = readBGRA8Pixel(from: texture, x: 120, appKitY: 85)
        XCTAssertGreaterThan(edgePixel.a, 10, "Analytical SDF edge should have smooth non-zero AA feather")
        XCTAssertLessThan(edgePixel.a, 245, "Analytical SDF edge should smoothly transition across 1.5 px")

        // Outside both aperture & loupe -> matches ColorScience.lutGains within 8-bit quantization tolerance.
        let expected = ColorScience.lutGains(
            kelvin: target.kelvin,
            dim: target.dim,
            darkroom: false,
            darkroomMix: target.darkroomMix,
            primaries: .displayP3,
            useBradford: true
        )
        let outside = readBGRA8Pixel(from: texture, x: 10, appKitY: 10)
        print(
            String(
                format: "METAL_VEIL_2200K outside=(%.4f,%.4f,%.4f,%.4f) expected=(%.4f,%.4f,%.4f) aperture=(%u,%u,%u,%u) loupe=(%u,%u,%u,%u) edgeA=%u",
                outside.rf, outside.gf, outside.bf, outside.af,
                expected.r, expected.g, expected.b,
                apertureCenter.r, apertureCenter.g, apertureCenter.b, apertureCenter.a,
                loupePixel.r, loupePixel.g, loupePixel.b, loupePixel.a,
                edgePixel.a
            )
        )
        XCTAssertEqual(outside.a, 255)
        XCTAssertEqual(outside.rf, Float(expected.r), accuracy: 0.008)
        XCTAssertEqual(outside.gf, Float(expected.g), accuracy: 0.008)
        XCTAssertEqual(outside.bf, Float(expected.b), accuracy: 0.008)
        XCTAssertGreaterThan(outside.rf, outside.gf)
        XCTAssertGreaterThan(outside.gf, outside.bf)
    }

    func testOpticalVeilSupportsEightSimultaneousApertures() throws {
        guard let renderer = OpticalVeilRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        let width = 512
        let height = 256
        var rects: [CGRect] = []
        for idx in 0 ..< 8 {
            let col = idx % 4
            let row = idx / 4
            rects.append(CGRect(x: 20 + col * 120, y: 20 + row * 120, width: 80, height: 80))
        }

        let config = SurroundConfiguration(
            target: DisplayEngine.Target(kelvin: 2400, dim: 0.8),
            darkroom: false,
            primaries: .displayP3
        )
        let uniforms = config.makeUniforms(
            viewportSize: CGSize(width: width, height: height),
            viewportScale: 1.0,
            opacity: 1.0,
            apertures: rects
        )
        XCTAssertEqual(uniforms.apertureCount, 8)

        let texture = try XCTUnwrap(renderer.renderOffscreen(uniforms: uniforms, width: width, height: height))
        for (idx, rect) in rects.enumerated() {
            let center = readBGRA8Pixel(from: texture, x: Int(rect.midX), appKitY: Int(rect.midY))
            XCTAssertEqual(center.r, 0, "Aperture \(idx) center R must be 0")
            XCTAssertEqual(center.g, 0, "Aperture \(idx) center G must be 0")
            XCTAssertEqual(center.b, 0, "Aperture \(idx) center B must be 0")
            XCTAssertEqual(center.a, 0, "Aperture \(idx) center A must be 0")
        }

        // Gap between apertures stays veiled.
        let gap = readBGRA8Pixel(from: texture, x: 110, appKitY: 60)
        XCTAssertEqual(gap.a, 255)
    }

    func testOpticalVeilDarkroomHasZeroGreenAndBlueOutsideAperture() throws {
        guard let renderer = OpticalVeilRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        let width = 128
        let height = 128
        let aperture = CGRect(x: 32, y: 32, width: 64, height: 64)

        // Test both explicit darkroom=true and continuous darkroomMix=1.0.
        let cases: [(DisplayEngine.Target, Bool)] = [
            (DisplayEngine.Target(kelvin: 2200, dim: 0.72, darkroomMix: 0.0), true),
            (DisplayEngine.Target(kelvin: 2200, dim: 0.72, darkroomMix: 1.0), false)
        ]

        for (target, darkroom) in cases {
            let config = SurroundConfiguration(target: target, darkroom: darkroom, primaries: .displayP3)
            let uniforms = config.makeUniforms(
                viewportSize: CGSize(width: width, height: height),
                viewportScale: 1.0,
                opacity: 1.0,
                apertures: [aperture]
            )
            let texture = try XCTUnwrap(renderer.renderOffscreen(uniforms: uniforms, width: width, height: height))

            let outside = readBGRA8Pixel(from: texture, x: 8, appKitY: 8)
            XCTAssertEqual(outside.a, 255)
            XCTAssertEqual(outside.rf, 0.72, accuracy: 0.008)
            XCTAssertEqual(outside.g, 0, "Darkroom veil must emit exact zero green")
            XCTAssertEqual(outside.b, 0, "Darkroom veil must emit exact zero blue")

            let inside = readBGRA8Pixel(from: texture, x: 64, appKitY: 64)
            XCTAssertEqual(inside.r, 0)
            XCTAssertEqual(inside.g, 0)
            XCTAssertEqual(inside.b, 0)
            XCTAssertEqual(inside.a, 0)
        }
    }

    func testOpticalVeilMultiplyCompositionPreservesPureBlackAndFallbackDimsCleanly() throws {
        guard let renderer = OpticalVeilRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        let width = 128
        let height = 128
        let aperture = CGRect(x: 32, y: 32, width: 64, height: 64)
        let target = DisplayEngine.Target(kelvin: 1800, dim: 0.80)

        let multiplyConfig = SurroundConfiguration(
            target: target,
            darkroom: false,
            primaries: .displayP3,
            compositingMode: .multiplyBackdrop
        )
        let multiplyUniforms = multiplyConfig.makeUniforms(
            viewportSize: CGSize(width: width, height: height),
            viewportScale: 1.0,
            opacity: 1.0,
            apertures: [aperture]
        )
        let multiplyTex = try XCTUnwrap(renderer.renderOffscreen(uniforms: multiplyUniforms, width: width, height: height))
        let outsideMultiply = readBGRA8Pixel(from: multiplyTex, x: 8, appKitY: 8)
        let insideMultiply = readBGRA8Pixel(from: multiplyTex, x: 64, appKitY: 64)

        // Pure black #000000 stays exact #000000 under multiply veil!
        let blackResult = Self.compositeMultiply(source: outsideMultiply, over: SIMD3<Float>(0, 0, 0))
        XCTAssertEqual(blackResult.x, 0.0, accuracy: 1e-6)
        XCTAssertEqual(blackResult.y, 0.0, accuracy: 1e-6)
        XCTAssertEqual(blackResult.z, 0.0, accuracy: 1e-6)

        // Pure white #FFFFFF warms cleanly to calibrated Bradford LUT gains!
        let expectedGains = multiplyConfig.opticalGains()
        let whiteResult = Self.compositeMultiply(source: outsideMultiply, over: SIMD3<Float>(1, 1, 1))
        XCTAssertEqual(whiteResult.x, Float(expectedGains.r), accuracy: 0.008)
        XCTAssertEqual(whiteResult.y, Float(expectedGains.g), accuracy: 0.008)
        XCTAssertEqual(whiteResult.z, Float(expectedGains.b), accuracy: 0.008)

        // Pure blue #0000FF inside aperture stays 100% untouched!
        let insideBlue = Self.compositeMultiply(source: insideMultiply, over: SIMD3<Float>(0, 0, 1))
        XCTAssertEqual(insideBlue.x, 0.0, accuracy: 1e-6)
        XCTAssertEqual(insideBlue.y, 0.0, accuracy: 1e-6)
        XCTAssertEqual(insideBlue.z, 1.0, accuracy: 1e-6)

        // Fallback dim-only mode outputs premultiplied black (zero bogus warm lift).
        let fallbackConfig = SurroundConfiguration(
            target: target,
            darkroom: false,
            primaries: .displayP3,
            compositingMode: .fallbackDimOnly
        )
        let fallbackUniforms = fallbackConfig.makeUniforms(
            viewportSize: CGSize(width: width, height: height),
            viewportScale: 1.0,
            opacity: 1.0,
            apertures: [aperture]
        )
        let fallbackTex = try XCTUnwrap(renderer.renderOffscreen(uniforms: fallbackUniforms, width: width, height: height))
        let outsideFallback = readBGRA8Pixel(from: fallbackTex, x: 8, appKitY: 8)
        XCTAssertEqual(outsideFallback.r, 0)
        XCTAssertEqual(outsideFallback.g, 0)
        XCTAssertEqual(outsideFallback.b, 0)
        XCTAssertGreaterThan(outsideFallback.a, 20)

        let insideFallback = readBGRA8Pixel(from: fallbackTex, x: 64, appKitY: 64)
        XCTAssertEqual(insideFallback.r, 0)
        XCTAssertEqual(insideFallback.g, 0)
        XCTAssertEqual(insideFallback.b, 0)
        XCTAssertEqual(insideFallback.a, 0)
    }

    // MARK: - 3. Real GPU Static Notch-Aware Dawn Boost Halo Verification

    func testDawnBoostHaloEDREmissionFlowsBelowNotchAndKeepsCenterBitExactZero() throws {
        guard let renderer = DawnBoostHaloRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        let width = 512
        let height = 320
        let viewport = CGSize(width: width, height: height)
        let notch = DawnBoostNotchMetrics(inset: 36, width: 100, centerX: 256)

        let notchedUniforms = DawnBoostMath.makeUniforms(
            viewportSize: viewport,
            intensity: 0.85,
            maxHeadroom: 3.2,
            opacity: 1.0,
            notch: notch,
            skyBias: 1.0,
            thicknessOverride: 18
        )
        let notchedTex = try XCTUnwrap(renderer.renderOffscreen(uniforms: notchedUniforms, width: width, height: height))

        // Top bezel outside notch emits true EDR cyan-white (B > 1.0, B > R).
        let topBezel = readRGBA16FPixel(from: notchedTex, x: 60, y: 1)
        XCTAssertGreaterThan(topBezel.b, 1.0, "Top bezel must exceed SDR white (B > 1.0)")
        XCTAssertGreaterThan(topBezel.b, topBezel.r, "Melanopic Dawn Boost must stay cyan-weighted (B > R)")
        XCTAssertGreaterThan(topBezel.a, 0.5)

        // Left, right, and bottom bezels also emit EDR light.
        let leftBezel = readRGBA16FPixel(from: notchedTex, x: 1, y: 160)
        let rightBezel = readRGBA16FPixel(from: notchedTex, x: width - 2, y: 160)
        let bottomBezel = readRGBA16FPixel(from: notchedTex, x: 60, y: height - 2)
        XCTAssertGreaterThan(leftBezel.b, 1.0)
        XCTAssertGreaterThan(rightBezel.b, 1.0)
        XCTAssertGreaterThan(bottomBezel.b, 1.0)

        // Skyward bias: top bezel luminance strictly exceeds bottom bezel luminance.
        XCTAssertGreaterThan(topBezel.b, bottomBezel.b, "Sky bias should strengthen top bezel over bottom bezel")

        // Directly below the notch (y = 38, 2 pt below notchInset = 36) -> halo flows around notch with B > 1.0!
        let belowNotch = readRGBA16FPixel(from: notchedTex, x: 256, y: 38)
        print(
            String(
                format: "METAL_DAWN_HALO top=(%.3f,%.3f,%.3f,%.3f) belowNotch=(%.3f,%.3f,%.3f,%.3f) bottomB=%.3f leftB=%.3f",
                topBezel.r, topBezel.g, topBezel.b, topBezel.a,
                belowNotch.r, belowNotch.g, belowNotch.b, belowNotch.a,
                bottomBezel.b, leftBezel.b
            )
        )
        XCTAssertGreaterThan(belowNotch.b, 1.0, "Halo must flow cleanly beneath the MacBook notch")
        XCTAssertGreaterThan(belowNotch.b, belowNotch.r)

        // Contrast against non-notched render at the exact same pixel (256, 38):
        // With thickness=18, topThickness = 18 * 1.55 = 27.9 < 38, so without notch (256, 38) is bit-exact 0.0!
        let flatUniforms = DawnBoostMath.makeUniforms(
            viewportSize: viewport,
            intensity: 0.85,
            maxHeadroom: 3.2,
            opacity: 1.0,
            notch: .none,
            skyBias: 1.0,
            thicknessOverride: 18
        )
        let flatTex = try XCTUnwrap(renderer.renderOffscreen(uniforms: flatUniforms, width: width, height: height))
        let flatAtNotchY = readRGBA16FPixel(from: flatTex, x: 256, y: 38)
        XCTAssertTrue(flatAtNotchY.isBitExactZero, "Without a notch, pixel y=38 beyond top halo thickness must be bit-exact 0.0")

        // Central text/work area must be bit-exact (0, 0, 0, 0) across a grid of interior samples.
        for dx in stride(from: -80, through: 80, by: 40) {
            for dy in stride(from: -40, through: 40, by: 20) {
                let centerPixel = readRGBA16FPixel(from: notchedTex, x: width / 2 + dx, y: height / 2 + dy)
                XCTAssertTrue(
                    centerPixel.isBitExactZero,
                    "Central work area pixel (\(width / 2 + dx), \(height / 2 + dy)) must be bit-exact 0.0"
                )
            }
        }

        // Settled off (opacity = 0) produces bit-exact zero even on the bezel.
        let offUniforms = DawnBoostMath.makeUniforms(
            viewportSize: viewport,
            intensity: 0.85,
            maxHeadroom: 3.2,
            opacity: 0.0,
            notch: notch,
            thicknessOverride: 18
        )
        let offTex = try XCTUnwrap(renderer.renderOffscreen(uniforms: offUniforms, width: width, height: height))
        XCTAssertTrue(readRGBA16FPixel(from: offTex, x: 60, y: 1).isBitExactZero)
    }

    /// The halo window is above the menu bar. Whatever it draws there takes contrast away from the clock and the menus.
    func testDawnBoostHaloStartsBelowTheMenuBar() throws {
        guard let renderer = DawnBoostHaloRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }
        let size = CGSize(width: 512, height: 320)
        func render(menuBar: CGFloat, notch: DawnBoostNotchMetrics = .none) throws -> MTLTexture {
            let uniforms = DawnBoostMath.makeUniforms(
                viewportSize: size, intensity: 0.85, maxHeadroom: 3.2, opacity: 1.0, notch: notch, menuBarInset: menuBar, thicknessOverride: 18
            )
            XCTAssertEqual(uniforms.geometry.w, Float(menuBar))
            return try XCTUnwrap(renderer.renderOffscreen(uniforms: uniforms, width: 512, height: 320))
        }

        let bar = try render(menuBar: 24)
        XCTAssertTrue(readRGBA16FPixel(from: bar, x: 256, y: 12).isBitExactZero)
        XCTAssertGreaterThan(readRGBA16FPixel(from: bar, x: 256, y: 26).b, 1.0)
        // All of it, down to its last row and out to the Apple menu and the clock, where the light from the sides came in.
        for y in 0 ..< 24 {
            for x in [0, 1, 8, 60, 256, 450, 503, 510, 511] {
                XCTAssertTrue(readRGBA16FPixel(from: bar, x: x, y: y).isBitExactZero, "(\(x), \(y))")
            }
        }
        for x in [1, 60, 256, 510] {
            XCTAssertGreaterThan(readRGBA16FPixel(from: bar, x: x, y: 24).b, 1.0, "right below it, at x = \(x)")
        }
        XCTAssertTrue(readRGBA16FPixel(from: bar, x: 256, y: 160).isBitExactZero)

        // Where the notch is lower than the menu bar, the halo still goes around it.
        let notched = try render(menuBar: 24, notch: DawnBoostNotchMetrics(inset: 36, width: 100, centerX: 256))
        XCTAssertTrue(readRGBA16FPixel(from: notched, x: 256, y: 30).isBitExactZero)
        XCTAssertGreaterThan(readRGBA16FPixel(from: notched, x: 256, y: 38).b, 1.0)
        XCTAssertGreaterThan(readRGBA16FPixel(from: notched, x: 60, y: 26).b, 1.0)

        // A menu bar that hides itself leaves the whole screen to the halo.
        XCTAssertGreaterThan(readRGBA16FPixel(from: try render(menuBar: 0), x: 256, y: 1).b, 1.0)
        let frame = CGRect(x: -100, y: 200, width: 1920, height: 1080)
        XCTAssertEqual(DawnBoostMath.menuBarInset(frame: frame, visibleFrame: CGRect(x: -100, y: 270, width: 1920, height: 980)), 30)
        XCTAssertEqual(DawnBoostMath.menuBarInset(frame: frame, visibleFrame: frame), 0)
    }

    // MARK: - 4. OpticalLoupeSpring Stability & Zero Overshoot

    func testOpticalLoupeSpringConvergesSmoothlyWithoutOvershootOrNaN() {
        var spring = OpticalLoupeSpring(initial: 0, target: 132, response: 0.20, settleTolerance: 0.001)
        XCTAssertFalse(spring.isSettled)

        var previous = spring.current
        for _ in 0 ..< 180 {
            spring.step(dt: 1.0 / 120.0)
            XCTAssertTrue(spring.current.isFinite)
            XCTAssertTrue(spring.velocity.isFinite)
            XCTAssertGreaterThanOrEqual(spring.current, previous - 1e-12, "Opening spring must be monotonic")
            XCTAssertLessThanOrEqual(spring.current, 132.0 + 1e-12, "Critically damped spring must never overshoot")
            previous = spring.current
        }
        XCTAssertTrue(spring.isSettled)
        XCTAssertEqual(spring.current, 132.0, accuracy: 1e-9)
        XCTAssertEqual(spring.velocity, 0.0, accuracy: 1e-9)

        // Closing spring 132 -> 0: monotonic, never drops below 0.
        spring.setTarget(0)
        previous = spring.current
        for _ in 0 ..< 180 {
            spring.step(dt: 1.0 / 120.0)
            XCTAssertTrue(spring.current.isFinite)
            XCTAssertLessThanOrEqual(spring.current, previous + 1e-12)
            XCTAssertGreaterThanOrEqual(spring.current, -1e-12, "Closing spring must never undershoot below 0")
            previous = spring.current
        }
        XCTAssertTrue(spring.isSettled)
        XCTAssertEqual(spring.current, 0.0, accuracy: 1e-9)
        XCTAssertEqual(spring.velocity, 0.0, accuracy: 1e-9)

        // Pathological dt & NaN target inputs must never produce NaN or Inf.
        var edge = OpticalLoupeSpring(initial: 10, target: 100)
        edge.setTarget(.nan)
        XCTAssertEqual(edge.target, 100)
        edge.step(dt: 0)
        edge.step(dt: -1.0)
        edge.step(dt: .nan)
        edge.step(dt: .infinity)
        XCTAssertEqual(edge.current, 10)
        edge.step(dt: 500.0)
        XCTAssertTrue(edge.isSettled)
        XCTAssertEqual(edge.current, 100.0, accuracy: 1e-9)
        XCTAssertEqual(edge.velocity, 0.0, accuracy: 1e-9)
    }

    // MARK: - 5. DawnBoostMath Thermal Scale, Effective Headroom, Notch Metrics & Multi-Display Targeting

    func testDawnBoostThermalScaleAndEffectiveLiveHeadroomEdgeCases() {
        // Thermal & Low Power Mode gating.
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .nominal, lowPowerMode: false), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .fair, lowPowerMode: false), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .serious, lowPowerMode: false), 0.5, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .critical, lowPowerMode: false), 0.0, accuracy: 1e-9)

        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .nominal, lowPowerMode: true), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .fair, lowPowerMode: true), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .serious, lowPowerMode: true), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.thermalScale(thermalState: .critical, lowPowerMode: true), 0.0, accuracy: 1e-9)

        // Effective live headroom: SDR <= 1.01 must NOT be conflated with unknown (nil / .nan)!
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: 1.0, potential: 1.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: nil, potential: 1.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: .nan, potential: 1.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(
            DawnBoostMath.effectiveLiveHeadroom(live: 1.0, potential: 8.0),
            1.0,
            accuracy: 1e-9,
            "Explicit live=1.0 (SDR / zero headroom) must not be conflated with unknown headroom"
        )
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: 1.01, potential: 8.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: -1.0, potential: 8.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: nil, potential: 8.0), 8.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: .nan, potential: 8.0), 8.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: 2.6, potential: 8.0), 2.6, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: 10.0, potential: 8.0), 8.0, accuracy: 1e-9)
        XCTAssertEqual(DawnBoostMath.effectiveLiveHeadroom(live: 2.5, potential: .nan), 1.0, accuracy: 1e-9)
    }

    func testDawnBoostNotchMetricsAndMultiDisplayVeilTargeting() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let auxLeft = CGRect(x: 0, y: 1079, width: 760, height: 38)
        let auxRight = CGRect(x: 968, y: 1079, width: 760, height: 38)
        let notched = DawnBoostMath.notchMetrics(
            screenFrame: screenFrame,
            safeAreaTop: 38,
            auxiliaryTopLeft: auxLeft,
            auxiliaryTopRight: auxRight
        )
        XCTAssertEqual(notched.inset, 38, accuracy: 1e-6)
        XCTAssertEqual(notched.width, 208, accuracy: 1e-6)
        XCTAssertEqual(notched.centerX, 864, accuracy: 1e-6)

        let flat = DawnBoostMath.notchMetrics(
            screenFrame: screenFrame,
            safeAreaTop: 0,
            auxiliaryTopLeft: nil,
            auxiliaryTopRight: nil
        )
        XCTAssertEqual(flat.inset, 0, accuracy: 1e-6)
        XCTAssertEqual(flat.width, 0, accuracy: 1e-6)

        // Multi-display veil targeting: non-empty displayIDs must target ONLY bypassed displays.
        let primary = ApertureMaskGeometry.ScreenCandidate(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            holes: [CGRect(x: 100, y: 100, width: 800, height: 600)],
            containsCursor: true
        )
        let secondary = ApertureMaskGeometry.ScreenCandidate(
            displayID: 2,
            frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440),
            holes: [CGRect(x: 200, y: 200, width: 900, height: 700)],
            containsCursor: false
        )

        // Explicit bypassed display set [2] never double-tints display 1!
        let bypassedOnly = ApertureMaskGeometry.targetDisplayIDs(
            candidates: [primary, secondary],
            requestedDisplayIDs: [2],
            hasApertureApp: true,
            loupeActive: false,
            mainDisplayID: 1
        )
        XCTAssertEqual(bypassedOnly, [2])

        // Empty displayIDs with no aperture app targets only the active/main screen (cursor screen).
        let activeScreenOnly = ApertureMaskGeometry.targetDisplayIDs(
            candidates: [primary, secondary],
            requestedDisplayIDs: [],
            hasApertureApp: false,
            loupeActive: true,
            mainDisplayID: 2
        )
        XCTAssertEqual(activeScreenOnly, [1])
    }

    @MainActor
    func testOpticalVeilRetinaScaleAndBackdropLayerConfiguration() throws {
        guard let renderer = OpticalVeilRenderer() else {
            throw XCTSkip("No Metal GPU device available in test environment")
        }

        // Retina 2x: 256x256 pt viewport rendered into a 512x512 px texture.
        let aperturePts = CGRect(x: 40, y: 60, width: 100, height: 80)
        let config = SurroundConfiguration(
            target: DisplayEngine.Target(kelvin: 2400, dim: 0.8),
            darkroom: false,
            primaries: .displayP3,
            featherPixels: 1.5
        )
        let uniforms = config.makeUniforms(
            viewportSize: CGSize(width: 256, height: 256),
            viewportScale: 2.0,
            opacity: 1.0,
            apertures: [aperturePts]
        )
        let texture = try XCTUnwrap(renderer.renderOffscreen(uniforms: uniforms, width: 512, height: 512))

        // Aperture center in points = (90, 100) -> Retina 2x pixels = (180, 200) in AppKit coords.
        let insideRetina = readBGRA8Pixel(from: texture, x: 180, appKitY: 200)
        XCTAssertEqual(insideRetina.r, 0)
        XCTAssertEqual(insideRetina.g, 0)
        XCTAssertEqual(insideRetina.b, 0)
        XCTAssertEqual(insideRetina.a, 0)

        // 1 physical pixel outside right edge (x = 140 pt = 280 px -> pixel 280 center is 280.5 -> +0.5 px < 1.5 px).
        let retinaEdge = readBGRA8Pixel(from: texture, x: 280, appKitY: 200)
        XCTAssertGreaterThan(retinaEdge.a, 10)
        XCTAssertLessThan(retinaEdge.a, 245)

        // 4 physical pixels outside right edge (x = 284 px -> +4.5 px > 1.5 px) -> full veil.
        let outsideRetina = readBGRA8Pixel(from: texture, x: 284, appKitY: 200)
        XCTAssertEqual(outsideRetina.a, 255)

        // Verify CABackdropLayer factory configures without throwing when available on macOS.
        if OpticalApertureOverlay.isBackdropLayerAvailable {
            let backdrop = try XCTUnwrap(OpticalApertureOverlay.makeBackdropLayer(frame: CGRect(x: 0, y: 0, width: 256, height: 256)))
            XCTAssertFalse(backdrop.isOpaque)
            let metalLayer = CAMetalLayer()
            metalLayer.compositingFilter = "multiplyBlendMode"
            XCTAssertEqual(metalLayer.compositingFilter as? String, "multiplyBlendMode")
        }
    }

    @MainActor
    func testLiveOverlaysAreSafelyGatedDuringUnitTests() {
        // Must no-op cleanly under XCTest without spawning live borderless windows.
        OpticalApertureOverlay.shared.update(
            active: true,
            apertureAppPID: nil,
            target: DisplayEngine.Target(kelvin: 2200, dim: 0.7),
            darkroom: false,
            loupeActive: true,
            loupePoint: CGPoint(x: 200, y: 200)
        )
        OpticalApertureOverlay.shared.hideAll()

        XCTAssertEqual(DawnBoostEngine.currentEDRHeadroom(), 1.0, accuracy: 1e-9)
        DawnBoostEngine.shared.update(intensity: 0.85)
        DawnBoostEngine.shared.stop()
    }
}
