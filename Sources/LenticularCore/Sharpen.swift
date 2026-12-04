import Foundation

/// Capture sharpening for the merged image: Richardson-Lucy deconvolution of the luminance with a
/// Gaussian that stands in for what the merge itself blurs (each sensor pixel's footprint at the
/// output scale plus the merge kernel). The merge has the signal-to-noise to take it; a single frame
/// would mostly sharpen its noise.
///
/// Only places with real contrast are sharpened (a noise-scaled mask keeps skies and skin smooth),
/// results are held near the local range of the original (no halos), and clipped highlights are
/// left alone. Colour ratios are kept: the luminance gain multiplies all three channels.
public enum CaptureSharpen {
    public struct Parameters: Sendable, Equatable {
        /// Gaussian sigma of the blur to undo, in output pixels.
        public var sigma: Float
        public var iterations: Int = 10
        /// 0...1+: how much of the deconvolved luminance is used.
        public var amount: Float = 1
        /// Allowed overshoot beyond the local 3×3 range (fraction of it).
        public var halo: Float = 0.12
        /// Channel value treated as clipped (the sensor's white level is 1).
        public var clipLevel: Float = 0.98
        public init(sigma: Float, iterations: Int = 10, amount: Float = 1) {
            self.sigma = sigma
            self.iterations = iterations
            self.amount = amount
        }

        /// What the merge blurs at this output scale. `strength` 1 is the natural setting: measured on
        /// simulated bursts with a known scene, it brings the response back to that of a sensor with
        /// the output's pixel count (flat to about two thirds of Nyquist) without overshoot.
        public static func forMerge(scale: Double, strength: Float) -> Parameters {
            let s = min(max(scale, 1), 3) - 1
            let natural = Float(0.35 + 0.26 * s + 0.36 * s * s)
            let push = min(1.25, max(0.75, 1 + 0.25 * (strength - 1)))
            return Parameters(sigma: natural * push, iterations: 10, amount: min(1.5, strength))
        }
    }

    /// Sharpens `image` in place (linear camera RGB). `wb` weights the channels for luminance.
    public static func apply(_ image: inout RGBImage, parameters p: Parameters, wb: [Float] = [1, 1, 1],
                             cancelled: () -> Bool = { false }) {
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
        let amount = p.amount, halo = p.halo, iterations = p.iterations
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
                    let floor = max(noise, 1e-5)
                    var est = obs
                    var tmp = [Float](repeating: 0, count: w * h), blur = tmp
                    for _ in 0..<iterations {
                        convolve(est, into: &blur, tmp: &tmp, w: w, h: h, kernel: kernel)
                        for i in 0..<(w * h) { blur[i] = (obs[i] + floor) / (blur[i] + floor) }
                        convolve(blur, into: &blur, tmp: &tmp, w: w, h: h, kernel: kernel)
                        for i in 0..<(w * h) { est[i] *= blur[i] }
                    }
                    // contrast mask: local deviation (3×3) against the noise
                    for y in (y0 - ay)..<(y1 - ay) {
                        for x in (x0 - ax)..<(x1 - ax) {
                            let i = y * w + x
                            let o = obs[i]
                            var mn = o, mx = o, s: Float = 0, s2: Float = 0
                            var nearClip = false
                            for dy in -1...1 {
                                let yy = min(max(y + dy, 0), h - 1)
                                for dx in -1...1 {
                                    let xx = min(max(x + dx, 0), w - 1)
                                    let v = obs[yy * w + xx]
                                    mn = min(mn, v); mx = max(mx, v); s += v; s2 += v * v
                                    if clip[(ay + yy) * W + ax + xx] != 0 { nearClip = true }
                                }
                            }
                            let sd = max(0, s2 / 9 - (s / 9) * (s / 9)).squareRoot()
                            var m = min(1, max(0, (sd - lo) / (hi - lo)))
                            m = m * m * (3 - 2 * m)
                            if nearClip { m = 0 }
                            if m <= 0 || o <= 0 { continue }
                            let span = (mx - mn) * halo
                            let target = min(max(est[i], mn - span), mx + span)
                            let gain = 1 + amount * m * (max(0, target) / o - 1)
                            let g = min(max(gain, 0.4), 2.5)
                            let gi = ((ay + y) * W + ax + x) * 3
                            img[gi] *= g; img[gi + 1] *= g; img[gi + 2] *= g
                        }
                    }
                }
            }
            }
        }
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
