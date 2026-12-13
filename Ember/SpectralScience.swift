import Foundation

/// Linear light leaving each primary, as a share of what it gives at display white. Not `RGBGains`: those scale the
/// encoded values in a gamma table.
struct LightGains: Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
}

extension LightGains {
    /// The light that gets through a gamma table scaled by `lut`.
    init(lut: RGBGains, gamma: Double = 2.2) {
        self.init(r: pow(max(0, lut.r), gamma), g: pow(max(0, lut.g), gamma), b: pow(max(0, lut.b), gamma))
    }
}

/// CIE S 026:2018 photometry in 81 bands, 380 to 780 nm every 5 nm.
///
/// Light adds, so the 81-band integral of any mix of three primaries is a dot product with three constants. Those are
/// integrated once per display profile, the first time it is seen. The kernel never integrates. Only `spectrum` does,
/// for drawing.
///
/// Every reading is relative to the display's own white: full daylight output has an `mDER` of 1 and cuts nothing.
/// Measured against real D65, the white of an LCD is nearer 0.81 (sRGB class) or 0.84 (P3). Two P3 OLEDs measure 1.03
/// and 1.06.
///
/// Sources: every fifth row of the CIE datasets for s_mel (doi.org/10.25039/CIE.DS.vqqhzp5a), V′
/// (doi.org/10.25039/CIE.DS.gr6w4b5g) and x̄ ȳ z̄ (doi.org/10.25039/CIE.DS.xvudnb9b), © CIE, CC BY-SA 4.0
/// (creativecommons.org/licenses/by-sa/4.0). Panel spectra are means of spectrometer readings from the public-domain
/// database at colorimetercorrections.displaycal.net.
enum SpectralScience {
    static let wavelengths: [Double] = (0 ..< 81).map { 380 + 5 * Double($0) }

    /// How much each primary contributes at display white. Each vector adds up to exactly 1. The red of an HDR monitor's
    /// BT.2020 profile is outside what its panel can emit and can count slightly below zero, so clamp results, not these.
    struct Weights: Equatable, Sendable {
        var melanopic: ColorScience.Vector3
        var rhodopic: ColorScience.Vector3
        var luminance: ColorScience.Vector3
    }

    struct Reading: Equatable, Sendable {
        /// Melanopic light per unit of luminance, 1 at display white. 0 when no light is left.
        var mDER: Double
        /// Share of display white's melanopic light that is gone, dimming included.
        var melanopicCut: Double
        /// The same for rods, which carry night vision.
        var rodCut: Double
    }

    /// Cached per display profile: one lookup.
    static func weights(for primaries: DisplayPrimaries) -> Weights {
        PrimaryOpticalCache.optics(for: primaries).spectral
    }

    static func reading(_ light: LightGains, _ weights: Weights) -> Reading {
        let melanopic = max(0, weights.melanopic.dot(light))
        let luminance = weights.luminance.dot(light)
        return Reading(
            mDER: luminance > 0 ? melanopic / luminance : 0,
            melanopicCut: min(1, max(0, 1 - melanopic)),
            rodCut: min(1, max(0, 1 - weights.rhodopic.dot(light)))
        )
    }

    /// 81 samples for drawing, on the scale where display white peaks at 1. Never called from the kernel.
    static func spectrum(_ light: LightGains, primaries: DisplayPrimaries) -> [Double] {
        let panel = PanelEmission.matching(primaries, rgbToXYZ: PrimaryOpticalCache.optics(for: primaries).rgbToXYZ)
        let white = wavelengths.indices.map { panel.red[$0] + panel.green[$0] + panel.blue[$0] }
        let peak = white.max() ?? 1
        return wavelengths.indices.map {
            let mix = panel.red[$0] * light.r + panel.green[$0] * light.g + panel.blue[$0] * light.b
            // The green of an HDR monitor's BT.2020 profile is negative in the reds. Less of it can't mean more light.
            return max(0, min(mix, white[$0])) / peak
        }
    }

    /// Does the integrals behind `weights(for:)`. `PrimaryOptics` runs this once per display profile.
    static func integrateWeights(for primaries: DisplayPrimaries, rgbToXYZ: ColorScience.Matrix3x3) -> Weights {
        let panel = PanelEmission.matching(primaries, rgbToXYZ: rgbToXYZ)
        func shares(_ response: [Double]) -> ColorScience.Vector3 {
            let sum = panel.integrated(response)
            let total = sum.x + sum.y + sum.z
            let x = sum.x / total, y = sum.y / total
            return ColorScience.Vector3(x: x, y: y, z: 1 - (x + y))
        }
        return Weights(
            melanopic: shares(melanopicActionSpectrum),
            rhodopic: shares(scotopicActionSpectrum),
            luminance: shares(photopicEfficiency)
        )
    }

    /// Melanopsin, s_mel(λ). Peaks at 490 nm.
    static let melanopicActionSpectrum: [Double] = [
        0.000918165, 0.00166724, 0.00309442, 0.00588035, 0.0114277, 0.0228112, 0.046155, 0.0794766, 0.137237,
        0.187096, 0.253865, 0.320679, 0.401587, 0.474002, 0.553715, 0.629654, 0.708049, 0.785216,
        0.860291, 0.917734, 0.965605, 0.990621, 1, 0.992022, 0.965952, 0.922299, 0.862888,
        0.785233, 0.699628, 0.609422, 0.519309, 0.432533, 0.351707, 0.279135, 0.215722, 0.162056,
        0.118526, 0.0843457, 0.0587013, 0.0400089, 0.0268747, 0.0178624, 0.0117901, 0.0077343, 0.00506686,
        0.00331766, 0.00217698, 0.00143314, 0.000947313, 0.000627648, 0.000417955, 0.000279801, 0.000188341, 0.000127337,
        8.65751e-5, 5.91914e-5, 4.06945e-5, 2.8132e-5, 1.95535e-5, 1.3648e-5, 9.57637e-6, 6.75425e-6, 4.78804e-6,
        3.40841e-6, 2.43819e-6, 1.75252e-6, 1.2656e-6, 9.18078e-7, 6.68991e-7, 4.89531e-7, 3.59766e-7, 2.65493e-7,
        1.9674e-7, 1.4637e-7, 1.09332e-7, 8.19587e-8, 6.16749e-8, 4.65916e-8, 3.53272e-8, 2.68803e-8, 2.05258e-8,
    ]

    /// Rods, V′(λ) (CIE 1951). Peaks at 507 nm, between two samples.
    static let scotopicActionSpectrum: [Double] = [
        0.000589, 0.001108, 0.002209, 0.00453, 0.00929, 0.01852, 0.03484, 0.0604, 0.0966,
        0.1436, 0.1998, 0.2625, 0.3281, 0.3931, 0.455, 0.513, 0.567, 0.62,
        0.676, 0.734, 0.793, 0.851, 0.904, 0.949, 0.982, 0.998, 0.997,
        0.975, 0.935, 0.88, 0.811, 0.733, 0.65, 0.564, 0.481, 0.402,
        0.3288, 0.2639, 0.2076, 0.1602, 0.1212, 0.0899, 0.0655, 0.0469, 0.03315,
        0.02312, 0.01593, 0.01088, 0.00737, 0.00497, 0.003335, 0.002235, 0.001497, 0.001005,
        0.000677, 0.000459, 0.0003129, 0.0002146, 0.000148, 0.0001026, 7.15e-5, 5.01e-5, 3.533e-5,
        2.501e-5, 1.78e-5, 1.273e-5, 9.14e-6, 6.6e-6, 4.78e-6, 3.482e-6, 2.546e-6, 1.87e-6,
        1.379e-6, 1.022e-6, 7.6e-7, 5.67e-7, 4.25e-7, 3.196e-7, 2.413e-7, 1.829e-7, 1.39e-7,
    ]

    /// Luminance, V(λ) = ȳ(λ).
    static let photopicEfficiency: [Double] = [
        3.9e-5, 6.4e-5, 0.00012, 0.000217, 0.000396, 0.00064, 0.00121, 0.00218, 0.004,
        0.0073, 0.0116, 0.01684, 0.023, 0.0298, 0.038, 0.048, 0.06, 0.0739,
        0.09098, 0.1126, 0.13902, 0.1693, 0.20802, 0.2586, 0.323, 0.4073, 0.503,
        0.6082, 0.71, 0.7932, 0.862, 0.9148501, 0.954, 0.9803, 0.9949501, 1,
        0.995, 0.9786, 0.952, 0.9154, 0.87, 0.8163, 0.757, 0.6949, 0.631,
        0.5668, 0.503, 0.4412, 0.381, 0.321, 0.265, 0.217, 0.175, 0.1382,
        0.107, 0.0816, 0.061, 0.04458, 0.032, 0.0232, 0.017, 0.01192, 0.00821,
        0.005723, 0.004102, 0.002929, 0.002091, 0.001484, 0.001047, 0.00074, 0.00052, 0.0003611,
        0.0002492, 0.0001719, 0.00012, 8.48e-5, 6e-5, 4.24e-5, 3e-5, 2.12e-5, 1.499e-5,
    ]

    /// CIE 1931 color matching, x̄(λ).
    static let xBar: [Double] = [
        0.001368, 0.002236, 0.004243, 0.00765, 0.01431, 0.02319, 0.04351, 0.07763, 0.13438,
        0.21477, 0.2839, 0.3285, 0.34828, 0.34806, 0.3362, 0.3187, 0.2908, 0.2511,
        0.19536, 0.1421, 0.09564, 0.05795001, 0.03201, 0.0147, 0.0049, 0.0024, 0.0093,
        0.0291, 0.06327, 0.1096, 0.1655, 0.2257499, 0.2904, 0.3597, 0.4334499, 0.5120501,
        0.5945, 0.6784, 0.7621, 0.8425, 0.9163, 0.9786, 1.0263, 1.0567, 1.0622,
        1.0456, 1.0026, 0.9384, 0.8544499, 0.7514, 0.6424, 0.5419, 0.4479, 0.3608,
        0.2835, 0.2187, 0.1649, 0.1212, 0.0874, 0.0636, 0.04677, 0.0329, 0.0227,
        0.01584, 0.01135916, 0.008110916, 0.005790346, 0.004109457, 0.002899327, 0.00204919, 0.001439971, 0.0009999493,
        0.0006900786, 0.0004760213, 0.0003323011, 0.0002348261, 0.0001661505, 0.000117413, 8.307527e-5, 5.870652e-5, 4.150994e-5,
    ]

    /// CIE 1931 color matching, z̄(λ).
    static let zBar: [Double] = [
        0.006450001, 0.01054999, 0.02005001, 0.03621, 0.06785001, 0.1102, 0.2074, 0.3713, 0.6456,
        1.0390501, 1.3856, 1.62296, 1.74706, 1.7826, 1.77211, 1.7441, 1.6692, 1.5281,
        1.28764, 1.0419, 0.8129501, 0.6162, 0.46518, 0.3533, 0.272, 0.2123, 0.1582,
        0.1117, 0.07824999, 0.05725001, 0.04216, 0.02984, 0.0203, 0.0134, 0.008749999, 0.005749999,
        0.0039, 0.002749999, 0.0021, 0.0018, 0.001650001, 0.0014, 0.0011, 0.001, 0.0008,
        0.0006, 0.00034, 0.00024, 0.00019, 0.0001, 4.999999e-5, 3e-5, 2e-5, 1e-5,
        0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0,
    ]
}

extension ColorScience.Vector3 {
    func dot(_ light: LightGains) -> Double {
        x * light.r + y * light.g + z * light.b
    }
}

/// What the red, green and blue primaries of a panel emit, in the bands of `SpectralScience.wavelengths`.
struct PanelEmission: Sendable {
    var red: [Double]
    var green: [Double]
    var blue: [Double]

    /// The emission of a display with these primaries, scaled to its white.
    ///
    /// No measured panel has exactly the primaries of a given profile, so the closer of the two below is mixed until it
    /// does: S′ = S · M_panel⁻¹ · M_profile. The colors are then exact and only the shape of the spectrum is assumed.
    static func matching(_ primaries: DisplayPrimaries, rgbToXYZ: ColorScience.Matrix3x3) -> PanelEmission {
        let panel = primaries.difference(from: .displayP3) < primaries.difference(from: .sRGB) ? p3Phosphor : whiteLED
        let x = panel.integrated(SpectralScience.xBar)
        let y = panel.integrated(SpectralScience.photopicEfficiency)
        let z = panel.integrated(SpectralScience.zBar)
        let panelToXYZ = ColorScience.Matrix3x3(
            m00: x.x, m01: x.y, m02: x.z,
            m10: y.x, m11: y.y, m12: y.z,
            m20: z.x, m21: z.y, m22: z.z
        )
        guard let mix = panelToXYZ.inverted().map({ $0 * rgbToXYZ }) else { return panel }
        func channel(_ r: Double, _ g: Double, _ b: Double) -> [Double] {
            panel.red.indices.map { panel.red[$0] * r + panel.green[$0] * g + panel.blue[$0] * b }
        }
        return PanelEmission(
            red: channel(mix.m00, mix.m10, mix.m20),
            green: channel(mix.m01, mix.m11, mix.m21),
            blue: channel(mix.m02, mix.m12, mix.m22)
        )
    }

    /// One integral per primary.
    func integrated(_ response: [Double]) -> ColorScience.Vector3 {
        func sum(_ emission: [Double]) -> Double {
            zip(emission, response).reduce(0) { $0 + $1.0 * $1.1 }
        }
        return ColorScience.Vector3(x: sum(red), y: sum(green), z: sum(blue))
    }

    /// Display P3, red and green phosphor: iMac 5K, MacBook Pro M1 Max and M3, MacBook Air M4 and M5, Pro Display XDR.
    static let p3Phosphor = PanelEmission(
        red: [
            0, 0, 0, 0, 0, 3e-5, 8e-5, 6e-5, 6e-5,
            0.0001, 0.00019, 0.00035, 0.00061, 0.00093, 0.00105, 0.00081, 0.0005, 0.00028,
            0.00017, 0.00011, 9e-5, 0.00013, 0.00016, 0.00024, 0.00038, 0.00061, 0.00095,
            0.00138, 0.00183, 0.0022, 0.00244, 0.00252, 0.00245, 0.00224, 0.00192, 0.00158,
            0.00128, 0.00108, 0.00143, 0.00409, 0.01201, 0.02527, 0.03841, 0.04921, 0.06571,
            0.12207, 0.22745, 0.25563, 0.20691, 0.3313, 0.60201, 0.55983, 0.24971, 0.11687,
            0.09432, 0.05, 0.02199, 0.01329, 0.01099, 0.00814, 0.00493, 0.00351, 0.0029,
            0.00244, 0.002, 0.00165, 0.00141, 0.00122, 0.00105, 0.00091, 0.00051, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ],
        green: [
            0, 0, 0, 0, 0, 1e-5, 1e-5, 1e-5, 2e-5,
            4e-5, 8e-5, 0.00016, 0.00033, 0.00056, 0.00067, 0.00057, 0.00042, 0.00035,
            0.00043, 0.00084, 0.00181, 0.00329, 0.00518, 0.00831, 0.01431, 0.02502, 0.04105,
            0.06059, 0.08033, 0.09838, 0.11154, 0.11714, 0.11506, 0.10558, 0.09197, 0.07706,
            0.06199, 0.04777, 0.03496, 0.02417, 0.01588, 0.01008, 0.00609, 0.00358, 0.00228,
            0.00215, 0.0029, 0.00283, 0.00201, 0.00296, 0.00526, 0.00482, 0.00213, 0.00099,
            0.00079, 0.00044, 0.00022, 0.00015, 0.00013, 0.00012, 0.00011, 0.00011, 0.00011,
            0.0001, 0.0001, 9e-5, 0.0001, 0.00011, 0.00013, 0.00016, 0.00011, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ],
        blue: [
            0, 0, 0, 0, 1e-5, 0.00032, 0.00175, 0.00682, 0.02298,
            0.0643, 0.15869, 0.3725, 0.79144, 1.35455, 1.64461, 1.37832, 0.92609, 0.59551,
            0.36484, 0.21527, 0.13323, 0.08829, 0.0636, 0.05767, 0.06683, 0.08521, 0.10464,
            0.11552, 0.11252, 0.09851, 0.07847, 0.05737, 0.03952, 0.0264, 0.01779, 0.01252,
            0.00912, 0.0067, 0.0048, 0.00336, 0.0023, 0.00161, 0.00116, 0.00089, 0.00078,
            0.00097, 0.00139, 0.00145, 0.00121, 0.00191, 0.00343, 0.00337, 0.00183, 0.00138,
            0.0015, 0.00152, 0.00178, 0.00203, 0.00183, 0.00142, 0.00116, 0.0009, 0.00068,
            0.00065, 0.00065, 0.00054, 0.0006, 0.00073, 0.0007, 0.00069, 0.00053, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]
    )

    /// sRGB class, white LED: MacBook 2017 and a 2018 Color LCD.
    static let whiteLED = PanelEmission(
        red: [
            0, 0, 0, 0, 0, 3e-5, 0.00011, 0.00033, 0.00081,
            0.00162, 0.00284, 0.00456, 0.00666, 0.00825, 0.00803, 0.00581, 0.00337, 0.00183,
            0.00103, 0.00061, 0.00038, 0.00028, 0.00025, 0.00023, 0.00026, 0.00032, 0.0004,
            0.00047, 0.00052, 0.00055, 0.00056, 0.00056, 0.00057, 0.00062, 0.00077, 0.00111,
            0.00167, 0.00264, 0.00474, 0.01051, 0.02451, 0.05173, 0.09183, 0.13747, 0.17786,
            0.20388, 0.21433, 0.21284, 0.20425, 0.19356, 0.18295, 0.17241, 0.1598, 0.14638,
            0.13321, 0.11993, 0.10619, 0.09403, 0.08387, 0.07501, 0.06739, 0.06041, 0.05359,
            0.04711, 0.04112, 0.0355, 0.03053, 0.02638, 0.02292, 0.02005, 0.01093, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ],
        green: [
            0, 0, 0, 0, 0, 0, 1e-5, 3e-5, 0.00012,
            0.00031, 0.00072, 0.0018, 0.00402, 0.00682, 0.00813, 0.007, 0.00552, 0.00547,
            0.00654, 0.00765, 0.00831, 0.00906, 0.01095, 0.01486, 0.02113, 0.02984, 0.04088,
            0.05329, 0.06427, 0.072, 0.07699, 0.07983, 0.08169, 0.0826, 0.08191, 0.07937,
            0.07459, 0.06806, 0.06048, 0.05204, 0.04293, 0.03342, 0.0244, 0.01682, 0.01081,
            0.0063, 0.00326, 0.00157, 0.00075, 0.00039, 0.00024, 0.00018, 0.00015, 0.00014,
            0.00013, 0.00013, 0.00012, 0.00012, 0.00012, 0.00014, 0.00016, 0.00019, 0.00024,
            0.00028, 0.00032, 0.00035, 0.00038, 0.0004, 0.0004, 0.00041, 0.00025, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ],
        blue: [
            0, 0, 0, 0, 2e-5, 0.00093, 0.00541, 0.02034, 0.06016,
            0.14526, 0.30249, 0.57756, 0.99216, 1.42541, 1.57915, 1.29232, 0.85448, 0.5388,
            0.34463, 0.21915, 0.14193, 0.10293, 0.08991, 0.09342, 0.10296, 0.1097, 0.11024,
            0.10293, 0.0902, 0.07672, 0.06474, 0.05297, 0.04025, 0.02798, 0.01833, 0.01189,
            0.00781, 0.00559, 0.00465, 0.00448, 0.0045, 0.00426, 0.00368, 0.00316, 0.00289,
            0.0028, 0.00296, 0.00303, 0.00321, 0.0036, 0.00408, 0.00469, 0.00541, 0.00639,
            0.00732, 0.00809, 0.00885, 0.00916, 0.00847, 0.00731, 0.00662, 0.00614, 0.00582,
            0.00498, 0.00443, 0.00411, 0.0037, 0.00323, 0.00267, 0.00218, 0.00139, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]
    )
}

private extension DisplayPrimaries {
    /// Sum of squared distances between matching primaries in CIE xy.
    func difference(from other: DisplayPrimaries) -> Double {
        zip([red, green, blue], [other.red, other.green, other.blue]).reduce(0) { sum, pair in
            let dx = pair.0.x - pair.1.x, dy = pair.0.y - pair.1.y
            return sum + dx * dx + dy * dy
        }
    }
}
