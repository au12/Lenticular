import Foundation

/// Everything the merge needs to know about one frame.
public struct MergeFrame: Sendable {
    public var mosaic: Mosaic
    /// Reference proxy coordinates -> this frame's proxy coordinates.
    public var H: Mat3
    /// Residual motion on the reference's proxy grid.
    public var flow: FlowField
    /// Exposure multiplier applied to this frame's samples.
    public var gain: Float
    /// Smooth brightness correction on the reference grid (moving vignetting, light changes).
    public var localGain: GainField? = nil
    /// Trust per reference-proxy pixel, 0...255 (robustness × local sharpness).
    public var robustness: [UInt8]
    public var isReference: Bool

    public init(mosaic: Mosaic, H: Mat3, flow: FlowField, gain: Float, robustness: [UInt8], isReference: Bool) {
        self.mosaic = mosaic
        self.H = H
        self.flow = flow
        self.gain = gain
        self.robustness = robustness
        self.isReference = isReference
    }

    /// Kernel distances are measured in this frame's raw pixels; the reference's precision matrix is
    /// turned into this frame's orientation with the local linear part of the mapping.
    public func precisionTransform(proxyWidth: Int, proxyHeight: Int) -> (Float, Float, Float, Float) {
        let c = Vec2(Double(proxyWidth) / 2, Double(proxyHeight) / 2)
        let (a, b, cc, d) = H.jacobian(at: c)       // frame <- reference, linear part
        let det = a * d - b * cc
        guard abs(det) > 1e-9 else { return (1, 0, 0, 1) }
        // inverse: reference offsets from frame offsets
        return (Float(d / det), Float(-b / det), Float(-cc / det), Float(a / det))
    }
}

public struct MergeSettings: Codable, Sendable {
    /// Output pixels per reference raw pixel (2 = twice the linear resolution).
    public var scale: Double = 2
    /// Below this much accumulated trust, the reference fills in with a wider kernel (the reference
    /// implementation's R_max).
    public var frameThreshold: Float = 4
    /// How much wider (in covariance) the reference's kernel gets where no frame helps at all; it
    /// eases in as trust drops below the threshold (the reference implementation's C, used there
    /// with a 5×5 neighbourhood). Few samples through a narrow kernel are what make colour
    /// speckles and zippers.
    public var referenceBoost: Float = 8
    /// Lateral chromatic aberration of the lens (raw pixels), corrected while gathering samples.
    public var chromaticAberration: LateralCA? = nil
    public init() {}

    /// The reference's covariance factor for a given accumulated trust (1 = no change).
    @inlinable public func fallbackBoost(trust: Float) -> Float {
        guard trust < frameThreshold, frameThreshold > 0 else { return 1 }
        let deficit = min(1, max(0, 1 - trust / frameThreshold))
        return 1 + (referenceBoost - 1) * deficit
    }
}

/// Kernel-regression merge on the CPU. The GPU version (LenticularKit) mirrors it exactly.
///
/// For every output pixel and every frame: map the pixel into the frame, gather each colour's
/// samples from the 3×3 raw pixels around where that colour saw the point (red and blue are moved by
/// the lens's lateral chromatic aberration), weight each by an anisotropic Gaussian (the precision
/// map) times the frame's trust, and accumulate per colour. Output is linear camera RGB in the
/// mosaic's units.
public enum CPUMerge {
    /// Renders `rect` (in output pixels) of the merged image.
    public static func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings,
                              rect: PixelRect, defects: DefectMap? = nil,
                              progress: ((Double) -> Void)? = nil, cancelled: (() -> Bool)? = nil) -> RGBImage {
        var out = RGBImage(width: rect.width, height: rect.height)
        guard let refIndex = frames.firstIndex(where: { $0.isReference }) else { return out }
        let refMosaic = frames[refIndex].mosaic
        let pw = refMosaic.proxyWidth, ph = refMosaic.proxyHeight
        let s = settings.scale
        let transforms = frames.map { $0.precisionTransform(proxyWidth: pw, proxyHeight: ph) }
        let rowsDone = AtomicCounter()
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(rect.height, minBand: 2) { rows in
                for oy in rows {
                    if cancelled?() == true { return }
                    for ox in 0..<rect.width {
                        // reference raw coordinates of this output pixel's centre
                        let X = (Double(ox + rect.x) + 0.5) / s
                        let Y = (Double(oy + rect.y) + 0.5) / s
                        let rgb = mergePixel(X: X, Y: Y, frames: frames, refIndex: refIndex, precision: precision,
                                             transforms: transforms, settings: settings, defects: defects)
                        let i = (oy * rect.width + ox) * 3
                        o[i] = rgb.0; o[i + 1] = rgb.1; o[i + 2] = rgb.2
                    }
                    let done = rowsDone.increment()
                    if let p = progress, done % 16 == 0 { p(Double(done) / Double(rect.height)) }
                }
            }
        }
        return out
    }

    @inline(__always)
    static func mergePixel(X: Double, Y: Double, frames: [MergeFrame], refIndex: Int, precision: PrecisionMap,
                           transforms: [(Float, Float, Float, Float)], settings: MergeSettings,
                           defects: DefectMap?) -> (Float, Float, Float) {
        let P = Vec2(X / 2, Y / 2)
        let pw = precision.width, ph = precision.height
        // Kernel shape and trust live on the proxy grid (one value per 2×2 raw quad). Read them
        // bilinearly: looked up per cell, they would change in steps every two raw pixels.
        let gx = min(max(P.x - 0.5, 0), Double(pw - 1)), gy = min(max(P.y - 0.5, 0), Double(ph - 1))
        let x0 = Int(gx), y0 = Int(gy)
        let x1 = min(x0 + 1, pw - 1), y1 = min(y0 + 1, ph - 1)
        let ax = Float(gx - Double(x0)), ay = Float(gy - Double(y0))
        let i00 = y0 * pw + x0, i10 = y0 * pw + x1, i01 = y1 * pw + x0, i11 = y1 * pw + x1
        let w00 = (1 - ax) * (1 - ay), w10 = ax * (1 - ay), w01 = (1 - ax) * ay, w11 = ax * ay
        @inline(__always) func lerp(_ v: [Float]) -> Float { v[i00] * w00 + v[i10] * w10 + v[i01] * w01 + v[i11] * w11 }
        @inline(__always) func lerp(_ v: [UInt8]) -> Float {
            (Float(v[i00]) * w00 + Float(v[i10]) * w10 + Float(v[i01]) * w01 + Float(v[i11]) * w11) / 255
        }
        let pxx = lerp(precision.xx), pyy = lerp(precision.yy), pxy = lerp(precision.xy)
        // accumulated trust, to decide whether the reference must fill in
        var trust: Float = 0
        for f in frames { trust += lerp(f.robustness) }
        var num: (Float, Float, Float) = (0, 0, 0)
        var den: (Float, Float, Float) = (0, 0, 0)
        for (k, f) in frames.enumerated() {
            var r = lerp(f.robustness)
            var boost: Float = 1
            if f.isReference && trust < settings.frameThreshold {
                r = max(r, 0.5)
                boost = settings.fallbackBoost(trust: trust)
            }
            if r < 0.004 { continue }
            let d = f.flow.displacement(P.x, P.y)
            let Q = f.H.apply(Vec2(P.x + d.x, P.y + d.y))
            let fx = 2 * Q.x, fy = 2 * Q.y                     // frame raw coordinates
            let m = f.mosaic
            if fx < 0 || fy < 0 || fx >= Double(m.width) || fy >= Double(m.height) { continue }
            let gain = f.gain * (f.localGain?.value(P.x, P.y) ?? 1)
            // precision in this frame's orientation: Mᵀ P M with M = reference <- frame
            let (a, b, c, dd) = transforms[k]
            let t11 = pxx * a + pxy * c, t12 = pxx * b + pxy * dd
            let t21 = pxy * a + pyy * c, t22 = pxy * b + pyy * dd
            let fxx = (a * t11 + c * t21) / boost
            let fxy = (a * t12 + c * t22) / boost
            let fyy = (b * t12 + dd * t22) / boost
            let rad = boost > 2 ? 2 : 1          // the widened fallback kernel needs a 5×5 neighbourhood
            // each colour is gathered around where that colour saw this point (lateral CA)
            for channel in 0..<3 {
                var px = fx, py = fy
                if let ca = settings.chromaticAberration, channel != 1 {
                    let o = ca.offset(channel: channel, x: fx, y: fy)
                    px += o.0; py += o.1
                }
                let cx = Int((px - 0.5).rounded()), cy = Int((py - 0.5).rounded())
                var n: Float = 0, dsum: Float = 0
                for dy in -rad...rad {
                    let iy = cy + dy
                    if iy < 0 || iy >= m.height { continue }
                    let ddy = Float(Double(iy) + 0.5 - py)
                    for dx in -rad...rad {
                        let ix = cx + dx
                        if ix < 0 || ix >= m.width || m.cfa.color(ix, iy) != channel { continue }
                        if let def = defects, def.isDefect(ix, iy) { continue }
                        let ddx = Float(Double(ix) + 0.5 - px)
                        let dist2 = max(0, fxx * ddx * ddx + 2 * fxy * ddx * ddy + fyy * ddy * ddy)
                        let w = r * exp(-0.5 * dist2)
                        if w < 1e-7 { continue }
                        n += w * m.value(ix, iy) * gain; dsum += w
                    }
                }
                switch channel {
                case 0: num.0 += n; den.0 += dsum
                case 1: num.1 += n; den.1 += dsum
                default: num.2 += n; den.2 += dsum
                }
            }
        }
        return (den.0 > 1e-9 ? num.0 / den.0 : 0, den.1 > 1e-9 ? num.1 / den.1 : 0, den.2 > 1e-9 ? num.2 / den.2 : 0)
    }
}

/// Hot and dead pixels: fixed on the sensor, so they appear in every frame at the same raw position.
public struct DefectMap: Sendable {
    public let width: Int
    public let height: Int
    public var bits: [UInt64]
    public var count: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
        bits = [UInt64](repeating: 0, count: (width * height + 63) / 64)
        count = 0
    }

    @inlinable public func isDefect(_ x: Int, _ y: Int) -> Bool {
        let i = y * width + x
        return bits[i >> 6] & (1 << UInt64(i & 63)) != 0
    }

    public mutating func set(_ x: Int, _ y: Int) {
        let i = y * width + x
        if bits[i >> 6] & (1 << UInt64(i & 63)) == 0 { count += 1 }
        bits[i >> 6] |= 1 << UInt64(i & 63)
    }

    /// A pixel is a defect when it stands far out from its same-colour neighbours in most of the
    /// sampled frames (the scene moves between frames; a hot pixel does not).
    public static func detect(_ mosaics: [Mosaic], threshold: Float = 0.08) -> DefectMap {
        guard let first = mosaics.first else { return DefectMap(width: 0, height: 0) }
        let W = first.width, H = first.height
        var map = DefectMap(width: W, height: H)
        let sample = mosaics.count <= 3 ? mosaics : [mosaics[0], mosaics[mosaics.count / 2], mosaics[mosaics.count - 1]]
        let need = sample.count >= 3 ? 2 : sample.count
        var votes = [UInt8](repeating: 0, count: W * H)
        for m in sample {
            votes.withUnsafeMutableBufferPointer { vb in
                let v = vb.baseAddress!
                m.data.withUnsafeBufferPointer { db in
                    let d = db.baseAddress!
                    Parallel.bands(H - 4) { rows in
                        for yy in rows {
                            let y = yy + 2
                            for x in 2..<(W - 2) {
                                let c = Float(d[y * W + x])
                                // same-colour neighbours sit two pixels away
                                let n1 = Float(d[y * W + x - 2]), n2 = Float(d[y * W + x + 2])
                                let n3 = Float(d[(y - 2) * W + x]), n4 = Float(d[(y + 2) * W + x])
                                let hi = max(max(n1, n2), max(n3, n4)), lo = min(min(n1, n2), min(n3, n4))
                                if c > hi + threshold + 0.5 * hi || c < lo * 0.2 - threshold {
                                    v[y * W + x] &+= 1
                                }
                            }
                        }
                    }
                }
            }
        }
        for i in 0..<(W * H) where votes[i] >= need {
            map.set(i % W, i / W)
        }
        return map
    }
}

/// A lock-free counter for progress reporting from parallel loops.
public final class AtomicCounter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()
    public init() {}
    @discardableResult public func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}
