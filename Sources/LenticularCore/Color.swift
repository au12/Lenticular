import Foundation

/// 3×3 matrices for colour conversion (row-major, Double).
public struct Matrix3: Codable, Sendable, Equatable {
    public var m: [Double]
    public init(_ m: [Double]) { precondition(m.count == 9); self.m = m }
    public static let identity = Matrix3([1, 0, 0, 0, 1, 0, 0, 0, 1])

    public static func * (a: Matrix3, b: Matrix3) -> Matrix3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { r[i * 3 + j] += a.m[i * 3 + k] * b.m[k * 3 + j] } } }
        return Matrix3(r)
    }

    public var inverse: Matrix3? {
        let mm = Mat3(m)
        guard let inv = mm.inverse else { return nil }
        return Matrix3(inv.m)
    }

    @inlinable public func apply(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        (Float(m[0]) * r + Float(m[1]) * g + Float(m[2]) * b,
         Float(m[3]) * r + Float(m[4]) * g + Float(m[5]) * b,
         Float(m[6]) * r + Float(m[7]) * g + Float(m[8]) * b)
    }
}

public enum ColorSpace: String, Codable, Sendable, CaseIterable {
    case sRGB, displayP3, proPhoto, rec2020

    /// Linear RGB -> XYZ (D65 for sRGB/P3/Rec.2020, D50 for ProPhoto).
    public var toXYZ: Matrix3 {
        switch self {
        case .sRGB: return Matrix3([0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522, 0.0721750, 0.0193339, 0.1191920, 0.9503041])
        case .displayP3: return Matrix3([0.4865709, 0.2656677, 0.1982173, 0.2289746, 0.6917385, 0.0792869, 0.0000000, 0.0451134, 1.0439444])
        case .rec2020: return Matrix3([0.6369580, 0.1446169, 0.1688810, 0.2627002, 0.6779981, 0.0593017, 0.0000000, 0.0280727, 1.0609851])
        case .proPhoto: return Matrix3([0.7976749, 0.1351917, 0.0313534, 0.2880402, 0.7118741, 0.0000857, 0.0000000, 0.0000000, 0.8252100])
        }
    }

    public var isD50: Bool { self == .proPhoto }

    /// Chromaticities (x, y) of red, green, blue and white, for EXR headers.
    public var chromaticities: [Double] {
        switch self {
        case .sRGB: return [0.64, 0.33, 0.30, 0.60, 0.15, 0.06, 0.3127, 0.3290]
        case .displayP3: return [0.680, 0.320, 0.265, 0.690, 0.150, 0.060, 0.3127, 0.3290]
        case .rec2020: return [0.708, 0.292, 0.170, 0.797, 0.131, 0.046, 0.3127, 0.3290]
        case .proPhoto: return [0.7347, 0.2653, 0.1596, 0.8404, 0.0366, 0.0001, 0.3457, 0.3585]
        }
    }
}

/// Camera colour handling, following the DNG / dcraw convention: the camera's ColorMatrix maps
/// XYZ to camera RGB; white-balanced camera RGB goes to a working space through its inverse.
public struct CameraColor: Codable, Sendable {
    /// XYZ (D65) -> camera, rows = camera channels.
    public var xyzToCamera: Matrix3
    /// As-shot white balance multipliers (R, G, B), G = 1.
    public var whiteBalance: [Float]

    public init(xyzToCamera: Matrix3, whiteBalance: [Float]) {
        self.xyzToCamera = xyzToCamera
        self.whiteBalance = whiteBalance.count >= 3 ? Array(whiteBalance.prefix(3)) : [1, 1, 1]
    }

    /// A neutral stand-in when a file carries no matrix (synthetic bursts).
    public static let identity = CameraColor(xyzToCamera: ColorSpace.sRGB.toXYZ.inverse!, whiteBalance: [1, 1, 1])

    /// White-balanced camera RGB -> linear RGB in `space`.
    public func cameraToRGB(_ space: ColorSpace) -> Matrix3 {
        // camera <- sRGB(D65); normalise rows so white maps to white; invert
        let srgb = ColorSpace.sRGB.toXYZ
        let camRGB = xyzToCamera * srgb
        var n = camRGB.m
        for r in 0..<3 {
            let s = n[r * 3] + n[r * 3 + 1] + n[r * 3 + 2]
            if abs(s) > 1e-12 { for c in 0..<3 { n[r * 3 + c] /= s } }
        }
        guard let toSRGB = Matrix3(n).inverse else { return .identity }
        if space == .sRGB { return toSRGB }
        // sRGB -> XYZ D65 -> (Bradford to D50 for ProPhoto) -> target
        var xyz = srgb * toSRGB
        if space.isD50 { xyz = CameraColor.bradfordD65toD50 * xyz }
        guard let fromXYZ = space.toXYZ.inverse else { return toSRGB }
        return fromXYZ * xyz
    }

    public static let bradfordD65toD50 = Matrix3([1.0478112, 0.0228866, -0.0501270, 0.0295424, 0.9904844, -0.0170491, -0.0092345, 0.0150436, 0.7521316])

    /// Neutral in camera space (1 / white balance), for DNG AsShotNeutral.
    public var asShotNeutral: [Double] {
        whiteBalance.map { $0 > 0 ? 1 / Double($0) : 1 }
    }
}

/// A gentle filmic tone curve for previews and JPEG/HEIF exports.
public enum ToneMap {
    /// Linear scene value (after white balance and exposure) -> display-referred 0...1 (before OETF).
    @inlinable public static func curve(_ x: Float) -> Float {
        if x <= 0 { return 0 }
        // Reinhard-style shoulder with a soft toe, pinned so 0.18 stays near 0.18
        let a: Float = 1.6
        let y = (x * a) / (1 + x * a) * 1.18
        return min(1, y)
    }

    @inlinable public static func sRGBEncode(_ x: Float) -> Float {
        let c = min(max(x, 0), 1)
        return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    /// Automatic exposure: brings the image's median to mid-grey-ish, within ±2 EV.
    public static func autoExposure(_ img: RGBImage, wb: [Float]) -> Float {
        var lum = [Float]()
        let step = max(1, (img.width * img.height) / 60_000)
        var i = 0
        while i < img.width * img.height {
            let r = img.data[i * 3] * wb[0], g = img.data[i * 3 + 1] * wb[1], b = img.data[i * 3 + 2] * wb[2]
            lum.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            i += step
        }
        let med = max(1e-5, LinAlg.quantile(lum, 0.5))
        return min(4, max(0.25, 0.16 / med))
    }

    /// Renders camera RGB to 8-bit interleaved RGB for display (previews, JPEG).
    ///
    /// A merge is far cleaner than a single frame: smooth skies and calm water have too little noise
    /// left to hide 8-bit steps, so they would show as bands. A dither of about one step (triangular,
    /// tied to the pixel's position so every render of a pixel matches) breaks them up.
    public static func render8(_ img: RGBImage, color: CameraColor, space: ColorSpace = .sRGB, exposure: Float? = nil,
                               dither: Bool = true) -> [UInt8] {
        let M = color.cameraToRGB(space)
        let wb = color.whiteBalance
        let e = exposure ?? autoExposure(img, wb: wb)
        var out = [UInt8](repeating: 0, count: img.width * img.height * 3)
        let n = img.width * img.height
        img.data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                Parallel.bands(n, minBand: 4096) { range in
                    for i in range {
                        let (r, g, b) = M.apply(s[i * 3] * wb[0] * e, s[i * 3 + 1] * wb[1] * e, s[i * 3 + 2] * wb[2] * e)
                        let vr = sRGBEncode(curve(r)) * 255, vg = sRGBEncode(curve(g)) * 255, vb = sRGBEncode(curve(b)) * 255
                        if dither {
                            d[i * 3] = quantize(vr + triangular(i, 0))
                            d[i * 3 + 1] = quantize(vg + triangular(i, 1))
                            d[i * 3 + 2] = quantize(vb + triangular(i, 2))
                        } else {
                            d[i * 3] = quantize(vr); d[i * 3 + 1] = quantize(vg); d[i * 3 + 2] = quantize(vb)
                        }
                    }
                }
            }
        }
        return out
    }

    @inlinable static func quantize(_ v: Float) -> UInt8 { UInt8(max(0, min(255, (v + 0.5).rounded(.down)))) }

    /// Triangular noise in (-1, 1) from a pixel index and channel (a stateless hash).
    @inlinable static func triangular(_ i: Int, _ c: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: i &* 3 &+ c) &* 0x9E37_79B1
        h ^= h >> 15; h = h &* 0x85EB_CA77; h ^= h >> 13; h = h &* 0xC2B2_AE3D; h ^= h >> 16
        return Float(h & 0xFFFF) / 65536 + Float(h >> 16) / 65536 - 1
    }
}
