import Foundation

/// Synthetic handheld bursts with known ground truth. Used by the tests, the self-test and demo mode.
///
/// The scene is a sunset mountain lake (like the app icon) with resolution targets on top: a
/// Siemens star, bar groups and a zone plate, so super-resolution has something to prove.
public enum Synthetic {
    public struct Spec: Sendable {
        public var width = 640
        public var height = 428
        public var frames = 12
        public var maxShift = 8.0          // raw pixels
        public var maxRotation = 1.2       // degrees
        public var scaleJitter = 0.004
        public var shotNoise = 0.0004      // variance per unit signal
        public var readNoise = 0.00015     // standard deviation
        public var parallax = 0.0          // extra foreground shift, raw pixels
        public var movingObject = false
        public var exposureDrift = 0.0     // ±EV spread
        public var blurredFrames: [Int] = []
        public var foreignFrame: Int? = nil
        /// A patch of rough water (lower right of the lake) whose ripples are new in every frame.
        public var water = false
        /// Smooth brightness changes across the sky from frame to frame (drifting overcast), ±this.
        public var cloudDrift = 0.0
        public var seed: UInt64 = 1
        public init() {}
    }

    public struct Burst: Sendable {
        public var mosaics: [Mosaic]
        /// Reference raw -> frame raw (truth), frame 0 is the reference.
        public var truth: [Mat3]
        public var gains: [Double]
        public var spec: Spec
    }

    // MARK: scene

    @inline(__always) static func smooth(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Scene radiance at normalised coordinates (u across 0...1, v down 0...~0.67). Linear RGB.
    public static func scene(_ u: Double, _ v: Double) -> (Double, Double, Double) {
        let horizon = 0.40
        var r = 0.0, g = 0.0, b = 0.0
        if v < horizon {
            let t = v / horizon
            r = 0.05 + 0.75 * t * t; g = 0.06 + 0.42 * t * t; b = 0.22 + 0.10 * t
            // sun
            let du = u - 0.64, dv = (v - 0.28) * 1.1
            let d = (du * du + dv * dv).squareRoot()
            let glow = exp(-pow(d / 0.16, 2)) * 0.35
            r += glow; g += glow * 0.7; b += glow * 0.3
            if d < 0.035 { r = 1.1; g = 1.0; b = 0.8 }
        } else {
            let t = (v - horizon) / 0.27
            r = 0.30 - 0.18 * t; g = 0.22 - 0.12 * t; b = 0.32 - 0.14 * t
            r += 0.03 * sin(v * 900)
        }
        // mountains
        let ridge = horizon - 0.06 - 0.07 * (0.5 + 0.5 * sin(u * 13.0 + 1.2)) * (0.6 + 0.4 * abs(sin(u * 37.0)))
            - 0.012 * sin(u * 91.0) - 0.005 * sin(u * 251.0)
        if v > ridge && v < horizon {
            let depth = (v - ridge) / (horizon - ridge)
            r = 0.16 + 0.10 * (1 - depth); g = 0.10 + 0.06 * (1 - depth); b = 0.20 + 0.05 * (1 - depth)
            if v < ridge + 0.012 && ridge < horizon - 0.1 { r = 0.85; g = 0.78; b = 0.8 }   // snow line
        }
        // Siemens star
        do {
            let cx = 0.80, cy = 0.17, rad = 0.11
            let dx = u - cx, dy = v - cy
            let d = (dx * dx + dy * dy).squareRoot()
            if d < rad {
                let a = atan2(dy, dx)
                let s = sin(a * 36) > 0 ? 1.0 : 0.0
                let edge = smooth(rad, rad - 0.004, d)
                let val = 0.05 + 0.85 * s
                r = r * (1 - edge) + val * edge; g = g * (1 - edge) + val * edge; b = b * (1 - edge) + val * edge
            }
        }
        // bar groups (resolution chart)
        do {
            let x0 = 0.06, y0 = 0.46, h = 0.06
            if v > y0 && v < y0 + h && u > x0 && u < x0 + 0.40 {
                let group = Int((u - x0) / 0.08)
                let local = (u - x0) - Double(group) * 0.08
                let period = 0.012 / pow(1.45, Double(group))
                if local < 0.065 {
                    let s = sin(local / period * 2 * .pi) > 0 ? 0.92 : 0.04
                    r = s; g = s; b = s
                }
            }
        }
        // zone plate
        do {
            let cx = 0.62, cy = 0.55, rad = 0.09
            let dx = u - cx, dy = v - cy
            let d2 = dx * dx + dy * dy
            if d2 < rad * rad {
                let s = 0.5 + 0.45 * cos(d2 * 2600)
                r = s * 0.9; g = s * 0.85; b = s * 0.95
            }
        }
        // a coloured sign with sharp edges and small text-like marks
        if u > 0.30 && u < 0.46 && v > 0.08 && v < 0.20 {
            r = 0.75; g = 0.15; b = 0.12
            let gx = Int((u - 0.30) * 160), gy = Int((v - 0.08) * 160)
            if (gx + gy * 3) % 5 == 0 && gx % 3 != 0 { r = 0.95; g = 0.92; b = 0.85 }
        }
        return (r, g, b)
    }

    /// Foreground rock for parallax tests (true inside).
    static func foreground(_ u: Double, _ v: Double) -> Bool {
        let dx = (u - 0.16) / 0.13, dy = (v - 0.60) / 0.07
        return dx * dx + dy * dy < 1 || (u > 0.05 && u < 0.27 && v > 0.62)
    }

    // MARK: bursts

    public static func makeBurst(_ spec: Spec) -> Burst {
        var rng = SplitMix64(seed: spec.seed)
        let W = spec.width, H = spec.height
        let center = Vec2(Double(W) / 2, Double(H) / 2)
        var truth = [Mat3]()
        var gains = [Double]()
        var parallaxShifts = [Vec2]()
        for k in 0..<spec.frames {
            if k == 0 {
                truth.append(.identity); gains.append(1); parallaxShifts.append(.zero)
                continue
            }
            let t = Vec2((rng.nextDouble() * 2 - 1) * spec.maxShift, (rng.nextDouble() * 2 - 1) * spec.maxShift)
            let a = (rng.nextDouble() * 2 - 1) * spec.maxRotation * .pi / 180
            let s = 1 + (rng.nextDouble() * 2 - 1) * spec.scaleJitter
            truth.append(Mat3.similarity(angle: a, scale: s, translation: t, center: center))
            gains.append(pow(2, (rng.nextDouble() * 2 - 1) * spec.exposureDrift))
            parallaxShifts.append(Vec2((rng.nextDouble() * 2 - 1) * spec.parallax, (rng.nextDouble() * 2 - 1) * spec.parallax * 0.5))
        }
        var mosaics = [Mosaic]()
        let cfa = CFAPattern.rggb
        for k in 0..<spec.frames {
            guard let inv = truth[k].inverse else { continue }
            var m = Mosaic(width: W, height: H, cfa: cfa)
            let foreign = spec.foreignFrame == k
            let blurred = spec.blurredFrames.contains(k)
            let gain = gains[k]
            let ps = parallaxShifts[k]
            let objectCenter = Self.objectCenter(frame: k)
            var noiseRng = SplitMix64(seed: spec.seed &* 977 &+ UInt64(k) &* 7919)
            var noise = [Double](repeating: 0, count: W * H)
            for i in 0..<(W * H) { noise[i] = noiseRng.gaussian() }
            var subs: [(Double, Double)] = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)]
            if blurred {
                // 6 px horizontal motion blur
                subs = []
                for i in 0..<8 {
                    let dx: Double = Double(i) / 7.0 * 6.0 - 2.5
                    subs.append((dx, 0.5))
                }
            }
            m.data.withUnsafeMutableBufferPointer { db in
                let d = db.baseAddress!
                Parallel.bands(H) { rows in
                    for iy in rows {
                        for ix in 0..<W {
                            let c = cfa.color(ix, iy)
                            var acc = 0.0
                            for (sx, sy) in subs {
                                var X = inv.apply(Vec2(Double(ix) + sx, Double(iy) + sy))
                                if foreign { X = Vec2(Double(W) - X.x, X.y * 0.9 + 20) }
                                let rgb = radiance(spec, X.x, X.y, parallaxShift: ps, objectCenter: objectCenter, frame: k)
                                acc += c == 0 ? rgb.0 : (c == 1 ? rgb.1 : rgb.2)
                            }
                            var val = acc / Double(subs.count) * gain * 0.85
                            let sd = (spec.shotNoise * max(val, 0) + spec.readNoise * spec.readNoise).squareRoot()
                            val += sd * noise[iy * W + ix]
                            d[iy * W + ix] = Float16(Float(min(val, 1.0)))
                        }
                    }
                }
            }
            mosaics.append(m)
        }
        return Burst(mosaics: mosaics, truth: truth, gains: gains, spec: spec)
    }

    static func objectCenter(frame k: Int) -> Vec2 { Vec2(0.30 + 0.025 * Double(k), 0.30) }

    /// The rough-water patch (normalised scene coordinates).
    public static func inWater(_ u: Double, _ v: Double) -> Bool { u > 0.75 && u < 0.97 && v > 0.45 && v < 0.64 }

    /// Rough water as frame `k` caught it: swells, foam and ripples in new places every time.
    static func water(_ u: Double, _ v: Double, frame k: Int) -> (Double, Double, Double) {
        var rng = SplitMix64(seed: UInt64(k) &* 104_729 &+ 17)
        let p = (0..<6).map { _ in rng.nextDouble() * 2 * .pi }
        let ripple = sin(u * 520 + p[0] + 3 * sin(v * 210 + p[1])) * sin(v * 330 + p[2])
        let swell = sin(u * 80 + p[3] + 2 * sin(v * 60 + p[4])) * sin(v * 95 + p[5])
        var t = 0.5 + 0.3 * ripple + 0.25 * swell
        t = min(1, max(0, t))
        t = t * t
        let foam = t > 0.62 ? 0.3 * (t - 0.62) / 0.38 : 0
        return (0.08 + 0.22 * t + foam, 0.13 + 0.25 * t + foam, 0.17 + 0.23 * t + foam)
    }

    /// Radiance at scene coordinates (raw pixels of the reference) in frame `k`, with the optional
    /// foreground rock (shifted by `ps` for parallax), moving object, rough water and drifting sky.
    static func radiance(_ spec: Spec, _ X: Double, _ Y: Double, parallaxShift ps: Vec2, objectCenter: Vec2,
                         frame k: Int = 0) -> (Double, Double, Double) {
        let W = Double(spec.width)
        let u = X / W, v = Y / W
        var rgb = scene(u, v)
        if spec.cloudDrift > 0 && v < 0.33 {
            let f = 1 + spec.cloudDrift * sin(u * 9 + v * 5 + 0.7 * Double(k)) * cos(v * 7 - 0.4 * Double(k))
            rgb = (rgb.0 * f, rgb.1 * f, rgb.2 * f)
        }
        if spec.water && inWater(u, v) { rgb = water(u, v, frame: k) }
        if spec.parallax > 0 {
            let uf = (X - ps.x) / W, vf = (Y - ps.y) / W
            if foreground(uf, vf) {
                let tex = 0.5 + 0.5 * sin(uf * 700) * sin(vf * 650)
                rgb = (0.10 + 0.06 * tex, 0.08 + 0.05 * tex, 0.06 + 0.03 * tex)
            }
        }
        if spec.movingObject {
            let du = u - objectCenter.x, dv = v - objectCenter.y
            if du * du + dv * dv < 0.035 * 0.035 { rgb = (0.95, 0.85, 0.1) }
        }
        return rgb
    }

    /// The ideal result for the burst's first frame (foreground and moving object included).
    public static func groundTruth(spec: Spec, scale: Double, rect: PixelRect, toScene: Mat3 = .identity, frame: Int = 0) -> RGBImage {
        var out = RGBImage(width: rect.width, height: rect.height)
        let oc = objectCenter(frame: frame)
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(rect.height) { rows in
                for oy in rows {
                    for ox in 0..<rect.width {
                        let X = (Double(ox + rect.x) + 0.5) / scale, Y = (Double(oy + rect.y) + 0.5) / scale
                        var r = 0.0, g = 0.0, b = 0.0
                        for sy in 0..<3 {
                            for sx in 0..<3 {
                                let S = toScene.apply(Vec2(X + (Double(sx) - 1) / 3, Y + (Double(sy) - 1) / 3))
                                let c = radiance(spec, S.x, S.y, parallaxShift: .zero, objectCenter: oc, frame: frame)
                                r += c.0; g += c.1; b += c.2
                            }
                        }
                        let i = (oy * rect.width + ox) * 3
                        o[i] = Float(r / 9 * 0.85); o[i + 1] = Float(g / 9 * 0.85); o[i + 2] = Float(b / 9 * 0.85)
                    }
                }
            }
        }
        return out
    }

    /// The ideal result: the scene as a sensor with `scale`× the pixels would see it (each output
    /// pixel integrates one reference raw pixel's area, so this is the best reconstruction possible).
    public static func groundTruth(width W: Int, scale: Double, rect: PixelRect) -> RGBImage {
        var out = RGBImage(width: rect.width, height: rect.height)
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(rect.height) { rows in
                for oy in rows {
                    for ox in 0..<rect.width {
                        let X = (Double(ox + rect.x) + 0.5) / scale, Y = (Double(oy + rect.y) + 0.5) / scale
                        var r = 0.0, g = 0.0, b = 0.0
                        for sy in 0..<3 {
                            for sx in 0..<3 {
                                let px = X + (Double(sx) - 1) / 3, py = Y + (Double(sy) - 1) / 3
                                let c = scene(px / Double(W), py / Double(W))
                                r += c.0; g += c.1; b += c.2
                            }
                        }
                        let i = (oy * rect.width + ox) * 3
                        o[i] = Float(r / 9 * 0.85); o[i + 1] = Float(g / 9 * 0.85); o[i + 2] = Float(b / 9 * 0.85)
                    }
                }
            }
        }
        return out
    }

    /// Peak signal-to-noise ratio between two images of the same size (peak 1.0), ignoring a border.
    public static func psnr(_ a: RGBImage, _ b: RGBImage, border: Int = 4) -> Double {
        precondition(a.width == b.width && a.height == b.height)
        var se = 0.0, n = 0
        for y in border..<(a.height - border) {
            for x in border..<(a.width - border) {
                for c in 0..<3 {
                    let i = (y * a.width + x) * 3 + c
                    let d = Double(min(a.data[i], 1) - min(b.data[i], 1))
                    se += d * d; n += 1
                }
            }
        }
        let mse = se / Double(max(1, n))
        return mse > 0 ? 10 * log10(1 / mse) : 99
    }

    /// A naive baseline: bilinear demosaic of one frame, upscaled bilinearly.
    public static func baseline(_ m: Mosaic, scale: Double, rect: PixelRect) -> RGBImage {
        // simple bilinear demosaic at native resolution
        let W = m.width, H = m.height
        var native = RGBImage(width: W, height: H)
        for y in 0..<H {
            for x in 0..<W {
                var acc: [Float] = [0, 0, 0], cnt: [Float] = [0, 0, 0]
                for dy in -1...1 {
                    for dx in -1...1 {
                        let xx = min(max(x + dx, 0), W - 1), yy = min(max(y + dy, 0), H - 1)
                        let c = m.cfa.color(xx, yy)
                        let w: Float = (dx == 0 && dy == 0) ? 4 : ((dx == 0 || dy == 0) ? 2 : 1)
                        acc[c] += m.value(xx, yy) * w; cnt[c] += w
                    }
                }
                let i = (y * W + x) * 3
                for c in 0..<3 { native.data[i + c] = cnt[c] > 0 ? acc[c] / cnt[c] : 0 }
            }
        }
        var out = RGBImage(width: rect.width, height: rect.height)
        for oy in 0..<rect.height {
            for ox in 0..<rect.width {
                let X = (Double(ox + rect.x) + 0.5) / scale - 0.5, Y = (Double(oy + rect.y) + 0.5) / scale - 0.5
                let x0 = min(max(Int(floor(X)), 0), W - 2), y0 = min(max(Int(floor(Y)), 0), H - 2)
                let ax = Float(min(max(X - Double(x0), 0), 1)), ay = Float(min(max(Y - Double(y0), 0), 1))
                for c in 0..<3 {
                    let a = native.data[(y0 * W + x0) * 3 + c], b = native.data[(y0 * W + x0 + 1) * 3 + c]
                    let cc = native.data[((y0 + 1) * W + x0) * 3 + c], d = native.data[((y0 + 1) * W + x0 + 1) * 3 + c]
                    out.data[(oy * rect.width + ox) * 3 + c] = (a * (1 - ax) + b * ax) * (1 - ay) + (cc * (1 - ax) + d * ax) * ay
                }
            }
        }
        return out
    }
}
