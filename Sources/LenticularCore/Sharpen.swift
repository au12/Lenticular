import Foundation

/// Capture sharpening for the merged image: Richardson-Lucy deconvolution of the luminance with a
/// Gaussian that stands in for what the merge itself blurs (each sensor pixel's footprint at the
/// output scale plus the merge kernel). The merge has the signal-to-noise to take it; a single frame
/// would mostly sharpen its noise.
///
/// Deconvolution brings back detail, but done bluntly it also rings: dark outlines beside bright
/// edges, bright ones beside dark edges, crunchy noise. What keeps it natural here:
/// - a total-variation term in the iterations (Dey et al. 2006), which damps oscillations without
///   softening edges;
/// - halo clamping: the result may not leave the original's local range (over a window as wide as
///   the blur) by more than a hair — less below the minimum than above the maximum, since dark rims
///   are what the eye picks up;
/// - edge protection: strong edges are already crisp and are where halos show, so they get less;
///   fine texture, where deconvolution pays off, gets the full amount;
/// - a noise mask (flat areas stay smooth), a support mask (where the merge had few frames to work
///   with it already carries demosaicing-like artefacts that sharpening would only amplify) and
///   clipped highlights left alone.
/// Colour ratios are kept: the luminance gain multiplies all three channels.
public enum CaptureSharpen {
    public struct Parameters: Sendable, Equatable {
        /// Gaussian sigma of the blur to undo, in output pixels.
        public var sigma: Float
        public var iterations: Int = 10
        /// 0...1.5: how much of the deconvolved luminance is used.
        public var amount: Float = 1
        /// Overshoot allowed above the local maximum and below the local minimum (fractions of the
        /// local range).
        public var brightOvershoot: Float = 0.05
        public var darkOvershoot: Float = 0.015
        /// How much the strongest edges are spared (0: not at all, 1: completely).
        public var edgeProtection: Float = 0.5
        /// Total-variation weight in the iterations.
        public var tv: Float = 0.004
        /// Channel value treated as clipped (the sensor's white level is 1).
        public var clipLevel: Float = 0.98

        public init(sigma: Float, iterations: Int = 10, amount: Float = 1) {
            self.sigma = sigma
            self.iterations = iterations
            self.amount = amount
        }

        /// What the merge blurs at this output scale. `strength` 1 is the natural setting: measured on
        /// simulated bursts with a known scene, it brings the response back to that of a sensor with
        /// the output's pixel count (flat to about two thirds of Nyquist) without overshoot. Higher
        /// strengths (Crisp is 1.35) undo a little more and protect edges a little less.
        public static func forMerge(scale: Double, strength: Float) -> Parameters {
            let s = min(max(scale, 1), 3) - 1
            let natural = Float(0.41 + 0.30 * s + 0.40 * s * s)
            let extra = max(0, strength - 1)
            var p = Parameters(sigma: natural * (1 + 0.3 * extra), iterations: 10, amount: min(1.5, strength))
            p.brightOvershoot = 0.05 + 0.1 * extra
            p.darkOvershoot = 0.015 + 0.04 * extra
            p.edgeProtection = max(0.2, 0.5 - 0.8 * extra)
            p.tv = 0.004
            return p
        }
    }

    /// How well the merge was supported at each output pixel: the trust that reached it, in frames
    /// (on a coarse grid of the reference), and how to find an output pixel on that grid.
    public struct Support: Sendable {
        public var trust: Plane
        /// Output pixels per grid cell, and the output image's origin in full-output pixels.
        public var outputPerCell: Double
        public var originX: Double, originY: Double
        /// Where the scene moves by itself and was blended like a long exposure: left smooth.
        public var smoothed: MotionMap? = nil
        /// Output pixels per reference-proxy pixel (for `smoothed`).
        public var outputPerProxy: Double
        public init(trust: Plane, outputPerCell: Double, originX: Double, originY: Double, outputPerProxy: Double? = nil) {
            self.trust = trust
            self.outputPerCell = outputPerCell
            self.originX = originX
            self.originY = originY
            self.outputPerProxy = outputPerProxy ?? outputPerCell / 2
        }
        @inlinable func value(_ x: Int, _ y: Int) -> Float {
            trust.sampleClamped((Double(x) + originX + 0.5) / outputPerCell, (Double(y) + originY + 0.5) / outputPerCell)
        }
        /// 1 where sharpening may act, 0 where the long exposure smoothed the scene.
        @inlinable func still(_ x: Int, _ y: Int) -> Float {
            guard let s = smoothed else { return 1 }
            return 1 - s.value((Double(x) + originX + 0.5) / outputPerProxy, (Double(y) + originY + 0.5) / outputPerProxy)
        }
        /// How much sharpening a pixel with this much support takes: full from 4 frames' worth of
        /// trust, easing to 35% where the reference was nearly alone.
        @inlinable static func factor(_ trust: Float) -> Float {
            var f = min(1, max(0, (trust - 1.25) / 2.75))
            f = f * f * (3 - 2 * f)
            return 0.35 + 0.65 * f
        }
    }

    /// Sharpens `image` in place (linear camera RGB). `wb` weights the channels for luminance.
    public static func apply(_ image: inout RGBImage, parameters p: Parameters, wb: [Float] = [1, 1, 1],
                             support: Support? = nil, cancelled: () -> Bool = { false }) {
        guard p.amount > 0, p.sigma > 0.1, image.width > 8, image.height > 8 else { return }
        let W = image.width, H = image.height
        let wr = wb.count == 3 ? wb[0] : 1, wg = wb.count == 3 ? wb[1] : 1, wbB = wb.count == 3 ? wb[2] : 1
        let norm = 1 / (wr + 2 * wg + wbB)
        // luminance and its noise
        var L = Plane(width: W, height: H)
        image.data.withUnsafeBufferPointer { ib in
            L.data.withUnsafeMutableBufferPointer { lb in
                let s = ib.baseAddress!, l = lb.baseAddress!
                Parallel.bands(H) { rows in
                    for y in rows {
                        for x in 0..<W {
                            let i = y * W + x
                            l[i] = max(0, (wr * s[3 * i] + 2 * wg * s[3 * i + 1] + wbB * s[3 * i + 2]) * norm)
                        }
                    }
                }
            }
        }
        let noise = max(1e-6, L.noiseSigma())
        // clipped highlights (any channel at the sensor's white level, 1.0): sharpening the edge of a
        // flat-topped plateau only rings
        var clipped = [UInt8](repeating: 0, count: W * H)
        image.data.withUnsafeBufferPointer { ib in
            clipped.withUnsafeMutableBufferPointer { cb in
                let s = ib.baseAddress!, c = cb.baseAddress!
                Parallel.bands(H) { rows in
                    for y in rows {
                        for x in 0..<W {
                            let i = y * W + x
                            if max(s[3 * i], max(s[3 * i + 1], s[3 * i + 2])) >= p.clipLevel { c[i] = 1 }
                        }
                    }
                }
            }
        }
        let tile = 384, margin = max(16, Int((p.sigma * 3).rounded(.up)) * 4 + 8)
        let tilesX = (W + tile - 1) / tile, tilesY = (H + tile - 1) / tile
        let kernel = gaussianKernel(p.sigma)
        let lo = 3 * noise, hi = 9 * noise            // contrast mask ramps over these local deviations
        let reach = p.sigma > 0.7 ? 2 : 1              // halo window as wide as the blur
        image.data.withUnsafeMutableBufferPointer { ib in
            let img = ib.baseAddress!
            clipped.withUnsafeBufferPointer { cb in
            let clip = cb.baseAddress!
            L.data.withUnsafeBufferPointer { lb in
                let lum = lb.baseAddress!
                Parallel.each(tilesX * tilesY) { t in
                    if cancelled() { return }
                    let tx = t % tilesX, ty = t / tilesX
                    let x0 = tx * tile, y0 = ty * tile
                    let x1 = min(W, x0 + tile), y1 = min(H, y0 + tile)
                    let ax = max(0, x0 - margin), ay = max(0, y0 - margin)
                    let bx = min(W, x1 + margin), by = min(H, y1 + margin)
                    let w = bx - ax, h = by - ay
                    var obs = [Float](repeating: 0, count: w * h)
                    for y in 0..<h { for x in 0..<w { obs[y * w + x] = lum[(ay + y) * W + ax + x] } }
                    let est = deconvolve(obs, w: w, h: h, kernel: kernel, iterations: p.iterations, tv: p.tv, noise: noise)
                    for y in (y0 - ay)..<(y1 - ay) {
                        for x in (x0 - ax)..<(x1 - ax) {
                            let i = y * w + x
                            let o = obs[i]
                            if o <= 0 { continue }
                            // local range (halo window) and local deviation (3×3, for the noise mask)
                            var mn = o, mx = o, s: Float = 0, s2: Float = 0
                            var nearClip = false
                            for dy in -reach...reach {
                                let yy = min(max(y + dy, 0), h - 1)
                                for dx in -reach...reach {
                                    let xx = min(max(x + dx, 0), w - 1)
                                    let v = obs[yy * w + xx]
                                    mn = min(mn, v); mx = max(mx, v)
                                    if abs(dx) <= 1 && abs(dy) <= 1 {
                                        s += v; s2 += v * v
                                        if clip[(ay + yy) * W + ax + xx] != 0 { nearClip = true }
                                    }
                                }
                            }
                            if nearClip { continue }
                            let sd = max(0, s2 / 9 - (s / 9) * (s / 9)).squareRoot()
                            var m = min(1, max(0, (sd - lo) / (hi - lo)))
                            m = m * m * (3 - 2 * m)
                            if m <= 0 { continue }
                            // strong edges: already crisp, and where halos would show
                            var c = min(1, max(0, ((mx - mn) / (mx + mn + 1e-5) - 0.15) / 0.45))
                            c = c * c * (3 - 2 * c)
                            m *= 1 - p.edgeProtection * c
                            if let sup = support { m *= Support.factor(sup.value(ax + x, ay + y)) * sup.still(ax + x, ay + y) }
                            // the result, whatever the amount, stays within a hair of the local range
                            let span = mx - mn
                            var value = o + p.amount * m * (est[i] - o)
                            value = min(max(value, mn - p.darkOvershoot * span), mx + p.brightOvershoot * span)
                            let g = min(max(max(0, value) / o, 0.4), 2.5)
                            let gi = ((ay + y) * W + ax + x) * 3
                            img[gi] *= g; img[gi + 1] *= g; img[gi + 2] *= g
                        }
                    }
                }
            }
            }
        }
    }

    /// Richardson-Lucy with a total-variation term: est ← est · K∗(obs / K∗est) / (1 − λ·div(∇est/|∇est|)).
    static func deconvolve(_ obs: [Float], w: Int, h: Int, kernel: [Float], iterations: Int, tv: Float, noise: Float) -> [Float] {
        let n = w * h
        let floor = max(noise, 1e-5)
        var est = obs
        var tmp = [Float](repeating: 0, count: n), blur = tmp
        var nx = tmp, ny = tmp
        let eps = max(noise, 1e-5)
        for _ in 0..<iterations {
            convolve(est, into: &blur, tmp: &tmp, w: w, h: h, kernel: kernel)
            for i in 0..<n { blur[i] = (obs[i] + floor) / (blur[i] + floor) }
            convolve(blur, into: &blur, tmp: &tmp, w: w, h: h, kernel: kernel)
            if tv > 0 {
                // unit gradient field of the estimate (forward differences)...
                for y in 0..<h {
                    for x in 0..<w {
                        let i = y * w + x
                        let gx = (x + 1 < w ? est[i + 1] : est[i]) - est[i]
                        let gy = (y + 1 < h ? est[i + w] : est[i]) - est[i]
                        let mag = (gx * gx + gy * gy + eps * eps).squareRoot()
                        nx[i] = gx / mag; ny[i] = gy / mag
                    }
                }
                // ...its divergence (backward differences), the curvature TV pulls against
                for y in 0..<h {
                    for x in 0..<w {
                        let i = y * w + x
                        let div = nx[i] - (x > 0 ? nx[i - 1] : 0) + ny[i] - (y > 0 ? ny[i - w] : 0)
                        let damp = max(0.5, 1 - tv * div)
                        est[i] *= blur[i] / damp
                    }
                }
            } else {
                for i in 0..<n { est[i] *= blur[i] }
            }
        }
        return est
    }

    static func gaussianKernel(_ sigma: Float) -> [Float] {
        let r = max(1, Int((sigma * 3).rounded(.up)))
        var k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let s = k.reduce(0, +)
        for i in 0..<k.count { k[i] /= s }
        return k
    }

    /// Separable convolution with clamped edges; `src` and `dst` may be the same array.
    static func convolve(_ src: [Float], into dst: inout [Float], tmp: inout [Float], w: Int, h: Int, kernel: [Float]) {
        let r = kernel.count / 2
        src.withUnsafeBufferPointer { sb in
            tmp.withUnsafeMutableBufferPointer { tb in
                let s = sb.baseAddress!, t = tb.baseAddress!
                for y in 0..<h {
                    let row = s + y * w, out = t + y * w
                    for x in 0..<w {
                        var acc: Float = 0
                        if x >= r && x < w - r {
                            for k in 0..<kernel.count { acc += kernel[k] * row[x + k - r] }
                        } else {
                            for k in 0..<kernel.count { acc += kernel[k] * row[min(max(x + k - r, 0), w - 1)] }
                        }
                        out[x] = acc
                    }
                }
            }
        }
        tmp.withUnsafeBufferPointer { tb in
            dst.withUnsafeMutableBufferPointer { db in
                let t = tb.baseAddress!, d = db.baseAddress!
                for y in 0..<h {
                    for x in 0..<w {
                        var acc: Float = 0
                        for k in 0..<kernel.count {
                            let yy = min(max(y + k - r, 0), h - 1)
                            acc += kernel[k] * t[yy * w + x]
                        }
                        d[y * w + x] = acc
                    }
                }
            }
        }
    }
}
