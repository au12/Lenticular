import Foundation

/// Where the scene moves by itself through the whole burst: flowing water, waves, spray, leaves
/// and grass in the wind, fast clouds. 0 (still) to 1 (moving), on a grid of `cell` reference-proxy
/// pixels.
///
/// The statistic is how far the frames stand from the burst's median at a point, judged at the
/// 35th percentile of their distances: it is only large when about two thirds of the frames
/// differ. Something passing through (a person, a car, a bird) covers a point for a minority of
/// the frames; where the scene keeps moving, nearly every frame differs from every other.
///
/// Fine detail is the trap: a pattern finer than the sensor resolves (fabric, a distant fence, a
/// resolution chart) aliases differently in every frame without anything moving. So the frames are
/// compared a little blurred (aliasing lives in the finest detail), against what that fine detail
/// could still leave over (each frame's own fine texture), against noise, and after the smooth
/// part of their difference is taken out (light that changed during the burst, a drifting overcast
/// sky). The parallax fixer has already lined up whatever stands still.
public struct MotionMap: Sendable {
    public var plane: Plane
    /// Reference-proxy pixels per cell.
    public let cell: Int

    public init(plane: Plane, cell: Int) {
        self.plane = plane
        self.cell = cell
    }

    /// Moving (0...1) at reference-proxy coordinates (pixel centres at +0.5).
    @inlinable public func value(_ x: Double, _ y: Double) -> Float {
        plane.sampleClamped(x / Double(cell), y / Double(cell))
    }

    /// Share of the frame that moves.
    public var coverage: Double {
        guard !plane.data.isEmpty else { return 0 }
        return Double(plane.data.reduce(0, +)) / Double(plane.data.count)
    }

    /// Nothing moves.
    public var isEmpty: Bool { plane.data.allSatisfy { $0 < 0.02 } }
}

public enum MotionAnalysis {
    /// Analysis grid: half the proxy (a quarter of the raw resolution) is plenty to find water.
    public static let cell = 2

    public struct Parameters: Sendable, Equatable {
        /// The frames are compared blurred by this much (cells): aliasing lives in the finest detail.
        public var blur: Float = 2.5
        /// Spread, in units of what still content could show, where a point starts to count as
        /// moving and where it fully does (still scenes sit below 0.15, rapids around 0.4–0.7).
        public var low: Float = 0.25
        public var high: Float = 0.45
        /// What still content could show: noise (one raw pixel's, scaled to the blurred grid)...
        public var noise: Float = 0.22
        /// ...plus this much of the median's local variation (edges and sub-pixel residue)...
        public var texture: Float = 0.5
        /// ...plus this fraction of the level (square-root domain)...
        public var relative: Float = 0.01
        /// ...plus this much of the frames' own fine texture (what aliasing can leave over).
        public var fine: Float = 0.2
        /// Smooth differences (light, haze, drifting overcast) are taken out over this radius
        /// (cells), up to `smoothTolerance` of the level; larger ones are something moving.
        public var smoothRadius: Int = 6
        public var smoothTolerance: Float = 0.03
        /// The spread is pooled over this radius (cells) before the ramp.
        public var poolSigma: Float = 2.0
        /// Specks smaller than about twice this (cells) are dropped: what flows covers areas.
        public var open: Int = 3
        /// Holes smaller than this (cells) inside moving water are closed.
        public var close: Int = 5
        /// The mask grows by this many cells, then its edge fades over `featherSigma`.
        public var grow: Int = 3
        public var featherSigma: Float = 2.5
        /// Last check, for whole areas: the frames must actually differ from the reference there.
        /// Per frame and point, a difference counts from `disagreeLow`, fully by `disagreeHigh` (same
        /// units as the spread); the share of frames that differ, pooled over `disagreeSigma`
        /// cells, must reach `areaLow`, fully `areaHigh`. Rough water sits at 0.25–0.6, fine
        /// detail that only aliases below 0.1.
        public var disagreeLow: Float = 0.4
        public var disagreeHigh: Float = 0.8
        public var disagreeSigma: Float = 4
        public var areaLow: Float = 0.1
        public var areaHigh: Float = 0.2
        public init() {}
    }

    /// One frame's aligned luma (reference proxy grid, square-root domain), reduced to the analysis
    /// grid and evened by its brightness correction. NaN where the frame doesn't reach.
    public static func sample(_ warped: Plane, localGain: GainField? = nil) -> [Float16] {
        let w = warped.width / cell, h = warped.height / cell
        var out = [Float16](repeating: .nan, count: w * h)
        let c = cell
        warped.data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                let W = warped.width
                Parallel.bands(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var acc: Float = 0, n: Float = 0
                            for dy in 0..<c {
                                for dx in 0..<c {
                                    let v = s[(y * c + dy) * W + x * c + dx]
                                    if !v.isNaN { acc += v; n += 1 }
                                }
                            }
                            guard n == Float(c * c) else { continue }
                            var v = acc / n
                            if let g = localGain {
                                v *= g.value((Double(x) + 0.5) * Double(c), (Double(y) + 0.5) * Double(c)).squareRoot()
                            }
                            d[y * w + x] = Float16(v)
                        }
                    }
                }
            }
        }
        return out
    }

    /// The motion map from every frame's sample (input index -> sample; the reference's included).
    /// `noiseSigma` is one raw pixel's noise in the square-root domain (`Mosaic.sqrtNoiseSigma`).
    public static func map(_ samples: [Int: [Float16]], reference: Int, width w: Int, height h: Int, noiseSigma: Float,
                           parameters p: Parameters = Parameters()) -> MotionMap {
        let n = w * h
        let keys = samples.keys.sorted()
        let count = keys.count
        guard count >= 5, n > 0, samples[reference] != nil, keys.allSatisfy({ samples[$0]!.count == n }) else {
            return MotionMap(plane: Plane(width: max(1, w), height: max(1, h)), cell: cell)
        }
        if Diagnostics.planeDump != nil {
            for k in keys { Diagnostics.dump("msample-\(k)", width: w, height: h, samples[k]!.map { Float($0) }) }
            Diagnostics.dump("msigma", width: 1, height: 1, [noiseSigma])
        }
        // every frame a little blurred, and the fine texture the blur took away
        var blurred = [[Float16]](), fine = [[Float16]]()
        blurred.reserveCapacity(count); fine.reserveCapacity(count)
        for k in keys {
            let s = Plane(width: w, height: h, data: samples[k]!.map { Float($0) })
            let b = nanBlur(s, sigma: p.blur)
            var r2 = Plane(width: w, height: h, value: .nan)
            for i in 0..<n where !s.data[i].isNaN && !b.data[i].isNaN { let d = s.data[i] - b.data[i]; r2.data[i] = d * d }
            let f = nanBlur(r2, sigma: p.blur)
            blurred.append(b.data.map { Float16($0) })
            fine.append(f.data.map { $0.isNaN ? Float16.nan : Float16($0.squareRoot()) })
        }
        let median = perPixelMedian(blurred, count: n)
        let fineTexture = perPixelMedian(fine, count: n)
        fine.removeAll()
        let localSD = localDeviation(Plane(width: w, height: h, data: median))
        let noise = p.noise * noiseSigma / (2 * Float.pi.squareRoot() * max(0.5, p.blur))
        var tolerance = [Float](repeating: .nan, count: n)
        for i in 0..<n where !median[i].isNaN {
            tolerance[i] = max(1e-6, noise + p.texture * localSD.data[i] + p.relative * max(0, median[i])
                                     + p.fine * (fineTexture[i].isNaN ? 0 : fineTexture[i]))
        }
        /// `a - b` with its smooth part forgiven where that part is small next to the level.
        func structural(_ a: [Float16], _ b: [Float]) -> Plane {
            var diff = Plane(width: w, height: h, value: .nan)
            for i in 0..<n {
                let x = Float(a[i]), y = b[i]
                if !x.isNaN && !y.isNaN { diff.data[i] = x - y }
            }
            let smooth = boxMean(diff, radius: p.smoothRadius)
            for i in 0..<n where !diff.data[i].isNaN {
                let s = smooth.data[i]
                if s.isNaN { continue }
                let tol = max(1e-6, p.smoothTolerance * max(0, median[i]))
                let g = min(1, max(0, 2 - abs(s) / tol))
                diff.data[i] -= g * s
            }
            return diff
        }
        // how far each frame stands from the median: the typical distance is the spread
        var distances = [[Float16]]()
        distances.reserveCapacity(count)
        for b in blurred {
            let d = structural(b, median)
            distances.append(d.data.map { $0.isNaN ? Float16.nan : Float16(abs($0)) })
        }
        // (35th percentile of |noise| is 0.454 σ; near the edges, where only some frames reach, the
        // few left can't tell)
        let spread = perPixelMedian(distances, count: n, quantile: 0.35, minimum: max(5, (count * 3 + 4) / 5))
        distances.removeAll()
        var score = Plane(width: w, height: h)
        for i in 0..<n where !spread[i].isNaN && !tolerance[i].isNaN { score.data[i] = spread[i] / 0.4538 / tolerance[i] }
        // pooled, ramped, holes closed, grown and feathered
        let pooled = score.blurred(sigma: p.poolSigma)
        var mask = Plane(width: w, height: h)
        let span = max(1e-3, p.high - p.low)
        for i in 0..<n {
            var t = min(1, max(0, (pooled.data[i] - p.low) / span))
            t = t * t * (3 - 2 * t)
            mask.data[i] = t
        }
        if p.open > 0 { mask = maxFilter(minFilter(mask, radius: p.open), radius: p.open) }
        if p.close > 0 { mask = minFilter(maxFilter(mask, radius: p.close), radius: p.close) }
        var feathered = maxFilter(mask, radius: p.grow).blurred(sigma: p.featherSigma)
        for i in 0..<n { feathered.data[i] = min(1, max(0, feathered.data[i])) }
        // where it moves, do the frames really differ from the reference? (aliasing that survived the
        // blur looks alike once compared frame by frame against the reference and pooled)
        if !feathered.data.allSatisfy({ $0 < 0.02 }) {
            let refBlurred = blurred[keys.firstIndex(of: reference)!].map { Float($0) }
            let dspan = max(1e-3, p.disagreeHigh - p.disagreeLow)
            var share = Plane(width: w, height: h)
            var others: Float = 0
            for (j, k) in keys.enumerated() where k != reference {
                let d = structural(blurred[j], refBlurred)
                for i in 0..<n {
                    var v: Float = 1
                    if !d.data[i].isNaN && !tolerance[i].isNaN {
                        v = min(1, max(0, (abs(d.data[i]) / tolerance[i] - p.disagreeLow) / dspan))
                        v = v * v * (3 - 2 * v)
                    }
                    share.data[i] += v
                }
                others += 1
            }
            for i in 0..<n { share.data[i] /= max(1, others) }
            let pooledShare = share.blurred(sigma: p.disagreeSigma)
            let aspan = max(1e-3, p.areaHigh - p.areaLow)
            for i in 0..<n where feathered.data[i] > 0 {
                var t = min(1, max(0, (pooledShare.data[i] - p.areaLow) / aspan))
                t = t * t * (3 - 2 * t)
                feathered.data[i] *= t
            }
            Diagnostics.dump("motion-share", width: w, height: h, pooledShare.data)
        }
        Diagnostics.dump("motion-score", width: w, height: h, score.data)
        Diagnostics.dump("motion-map", width: w, height: h, feathered.data)
        return MotionMap(plane: feathered, cell: cell)
    }

    /// Median (or another quantile) over the arrays at every index (NaN ignored; NaN where fewer
    /// than three values).
    static func perPixelMedian(_ arrays: [[Float16]], count n: Int, quantile q: Float = 0.5, minimum: Int = 3) -> [Float] {
        var out = [Float](repeating: .nan, count: n)
        let m = arrays.count
        out.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(n, minBand: 4096) { range in
                var v = [Float](repeating: 0, count: m)
                for i in range {
                    var k = 0
                    for a in arrays { let x = Float(a[i]); if !x.isNaN { v[k] = x; k += 1 } }
                    guard k >= max(3, minimum) else { continue }
                    v[0..<k].sort()
                    if q == 0.5 {
                        o[i] = k % 2 == 1 ? v[k / 2] : 0.5 * (v[k / 2 - 1] + v[k / 2])
                    } else {
                        let pos = q * Float(k - 1)
                        let a = Int(pos), b = min(a + 1, k - 1)
                        o[i] = v[a] + (v[b] - v[a]) * (pos - Float(a))
                    }
                }
            }
        }
        return out
    }

    /// Gaussian blur that ignores NaN (normalised by the weight of the valid pixels). NaN where
    /// less than `minWeight` of the kernel was valid: near the edge of a frame the blur would mix
    /// in a different neighbourhood than in the other frames.
    static func nanBlur(_ p: Plane, sigma: Float, minWeight: Float = 0.9) -> Plane {
        var v = Plane(width: p.width, height: p.height), m = v
        for i in 0..<p.data.count where !p.data[i].isNaN { v.data[i] = p.data[i]; m.data[i] = 1 }
        let bv = v.blurred(sigma: sigma), bm = m.blurred(sigma: sigma)
        var out = Plane(width: p.width, height: p.height, value: .nan)
        for i in 0..<p.data.count where bm.data[i] > minWeight { out.data[i] = bv.data[i] / bm.data[i] }
        return out
    }

    /// Standard deviation over each 3×3 neighbourhood (NaN-aware).
    static func localDeviation(_ p: Plane) -> Plane {
        let w = p.width, h = p.height
        var out = Plane(width: w, height: h)
        p.data.withUnsafeBufferPointer { sb in
            out.data.withUnsafeMutableBufferPointer { ob in
                let s = sb.baseAddress!, o = ob.baseAddress!
                Parallel.bands(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var a: Float = 0, a2: Float = 0, k: Float = 0
                            for yy in max(0, y - 1)...min(h - 1, y + 1) {
                                for xx in max(0, x - 1)...min(w - 1, x + 1) {
                                    let v = s[yy * w + xx]
                                    if v.isNaN { continue }
                                    a += v; a2 += v * v; k += 1
                                }
                            }
                            o[y * w + x] = k > 1 ? max(0, a2 / k - (a / k) * (a / k)).squareRoot() : 0
                        }
                    }
                }
            }
        }
        return out
    }

    /// Mean over a (2r+1)² box, ignoring NaN (NaN where the box holds nothing).
    public static func boxMean(_ p: Plane, radius r: Int) -> Plane {
        let w = p.width, h = p.height
        guard r > 0, w > 0, h > 0 else { return p }
        // horizontal running sums of values and counts, then vertical
        var hs = [Float](repeating: 0, count: w * h), hc = hs
        p.data.withUnsafeBufferPointer { sb in
            hs.withUnsafeMutableBufferPointer { hb in
                hc.withUnsafeMutableBufferPointer { cb in
                    let s = sb.baseAddress!, hsp = hb.baseAddress!, hcp = cb.baseAddress!
                    Parallel.bands(h) { rows in
                        for y in rows {
                            let row = s + y * w
                            var acc: Float = 0, cnt: Float = 0
                            // window [x - r, x + r]
                            for x in 0..<min(w, r) { let v = row[x]; if !v.isNaN { acc += v; cnt += 1 } }
                            for x in 0..<w {
                                let add = x + r
                                if add < w { let v = row[add]; if !v.isNaN { acc += v; cnt += 1 } }
                                let drop = x - r - 1
                                if drop >= 0 { let v = row[drop]; if !v.isNaN { acc -= v; cnt -= 1 } }
                                hsp[y * w + x] = acc; hcp[y * w + x] = cnt
                            }
                        }
                    }
                }
            }
        }
        var out = Plane(width: w, height: h)
        hs.withUnsafeBufferPointer { hb in
            hc.withUnsafeBufferPointer { cb in
                out.data.withUnsafeMutableBufferPointer { ob in
                    let hsp = hb.baseAddress!, hcp = cb.baseAddress!, o = ob.baseAddress!
                    // columns in parallel bands
                    Parallel.bands(w) { cols in
                        for x in cols {
                            var acc: Float = 0, cnt: Float = 0
                            for y in 0..<min(h, r) { acc += hsp[y * w + x]; cnt += hcp[y * w + x] }
                            for y in 0..<h {
                                let add = y + r
                                if add < h { acc += hsp[add * w + x]; cnt += hcp[add * w + x] }
                                let drop = y - r - 1
                                if drop >= 0 { acc -= hsp[drop * w + x]; cnt -= hcp[drop * w + x] }
                                o[y * w + x] = cnt > 0.5 ? acc / cnt : .nan
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Minimum over a (2r+1)² box (separable).
    static func minFilter(_ p: Plane, radius r: Int) -> Plane {
        guard r > 0 else { return p }
        let w = p.width, h = p.height
        var tmp = Plane(width: w, height: h), out = Plane(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 1
                for xx in max(0, x - r)...min(w - 1, x + r) { m = min(m, p.data[y * w + xx]) }
                tmp.data[y * w + x] = m
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 1
                for yy in max(0, y - r)...min(h - 1, y + r) { m = min(m, tmp.data[yy * w + x]) }
                out.data[y * w + x] = m
            }
        }
        return out
    }

    /// Maximum over a (2r+1)² box (separable).
    static func maxFilter(_ p: Plane, radius r: Int) -> Plane {
        guard r > 0 else { return p }
        let w = p.width, h = p.height
        var tmp = Plane(width: w, height: h), out = Plane(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 0
                for xx in max(0, x - r)...min(w - 1, x + r) { m = max(m, p.data[y * w + xx]) }
                tmp.data[y * w + x] = m
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 0
                for yy in max(0, y - r)...min(h - 1, y + r) { m = max(m, tmp.data[yy * w + x]) }
                out.data[y * w + x] = m
            }
        }
        return out
    }
}

/// The long-exposure look for what moves by itself. The merge has already averaged every frame
/// there; what is left of each frame's moment (a speckle of foam here, a glint there) is smoothed
/// away with a small blur that stays inside the moving area (still rocks and banks don't bleed in).
public enum LongExposure {
    /// Blur radius (output pixels) for a merge at `scale`.
    public static func sigma(scale: Double) -> Float { Float(max(1, 0.9 * scale)) }

    /// Smooths `image` (the merge, output pixels `outRect`) where `motion` says the scene moves.
    public static func smooth(_ image: inout RGBImage, motion: MotionMap, scale: Double, outRect: PixelRect,
                              sigma: Float, cancelled: () -> Bool = { false }) {
        let W = image.width, H = image.height
        guard W > 0, H > 0, !motion.isEmpty else { return }
        let r = max(1, Int((sigma * 3).rounded(.up)))
        var kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let ksum = kernel.reduce(0, +)
        for i in kernel.indices { kernel[i] /= ksum }
        let toProxy = 1 / (2 * scale)
        @inline(__always) func m(_ ox: Int, _ oy: Int) -> Float {
            motion.value((Double(ox + outRect.x) + 0.5) * toProxy, (Double(oy + outRect.y) + 0.5) * toProxy)
        }
        // Bands top to bottom, each read from the original pixels: the rows above a band have been
        // smoothed already, so their originals are kept aside for the band's upper margin.
        let band = 128
        var above = [Float]()           // original rows [y0 - r, y0), interleaved RGB
        var aboveStart = 0
        var y0 = 0
        while y0 < H {
            if cancelled() { return }
            let y1 = min(H, y0 + band)
            let top = max(0, y0 - r), bottom = min(H, y1 + r)
            // does anything move here? (the motion map is coarse: probe it)
            var moves = false
            var py = top
            while py < bottom && !moves {
                var px = 0
                while px < W { if m(px, py) > 0.002 { moves = true; break }; px += 8 }
                py += 4
            }
            // keep the originals the next band needs before this band's rows change
            let keepFrom = max(y0, y1 - r)
            let nextAbove = Array(image.data[(keepFrom * W * 3)..<(y1 * W * 3)])
            if moves {
                let rows = bottom - top
                // weights and weighted colour, then the horizontal pass
                var hw = [Float](repeating: 0, count: rows * W), hr = hw, hg = hw, hb = hw
                image.data.withUnsafeBufferPointer { ib in
                    above.withUnsafeBufferPointer { ab in
                        let img = ib.baseAddress!
                        let ab0 = ab.baseAddress
                        hw.withUnsafeMutableBufferPointer { wb in
                            hr.withUnsafeMutableBufferPointer { rb in
                                hg.withUnsafeMutableBufferPointer { gb in
                                    hb.withUnsafeMutableBufferPointer { bb in
                                        let ow = wb.baseAddress!, orr = rb.baseAddress!, og = gb.baseAddress!, ob = bb.baseAddress!
                                        Parallel.bands(rows, minBand: 4) { rr in
                                            var mw = [Float](repeating: 0, count: W), mr = mw, mg = mw, mb = mw
                                            for j in rr {
                                                let y = top + j
                                                // original pixel row
                                                let src: UnsafePointer<Float>
                                                if y < y0, let a = ab0 { src = a + (y - aboveStart) * W * 3 } else { src = img + y * W * 3 }
                                                for x in 0..<W {
                                                    let mm = m(x, y)
                                                    mw[x] = mm; mr[x] = mm * src[3 * x]; mg[x] = mm * src[3 * x + 1]; mb[x] = mm * src[3 * x + 2]
                                                }
                                                for x in 0..<W {
                                                    var a: Float = 0, b: Float = 0, c: Float = 0, d: Float = 0
                                                    for t in -r...r {
                                                        let xx = min(max(x + t, 0), W - 1)
                                                        let k = kernel[t + r]
                                                        a += k * mw[xx]; b += k * mr[xx]; c += k * mg[xx]; d += k * mb[xx]
                                                    }
                                                    let i = j * W + x
                                                    ow[i] = a; orr[i] = b; og[i] = c; ob[i] = d
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // vertical pass and the blend, for the band's own rows
                let originalBand = Array(image.data[(y0 * W * 3)..<(y1 * W * 3)])
                image.data.withUnsafeMutableBufferPointer { ib in
                    let img = ib.baseAddress!
                    Parallel.bands(y1 - y0, minBand: 4) { rr in
                        for j in rr {
                            let y = y0 + j
                            for x in 0..<W {
                                let mm = m(x, y)
                                if mm <= 0.002 { continue }
                                var a: Float = 0, b: Float = 0, c: Float = 0, d: Float = 0
                                for t in -r...r {
                                    let yy = min(max(y + t, top), bottom - 1) - top
                                    let k = kernel[t + r]
                                    let i = yy * W + x
                                    a += k * hw[i]; b += k * hr[i]; c += k * hg[i]; d += k * hb[i]
                                }
                                guard a > 1e-6 else { continue }
                                let o = (j * W + x) * 3
                                let p = (y * W + x) * 3
                                img[p] = originalBand[o] + mm * (b / a - originalBand[o])
                                img[p + 1] = originalBand[o + 1] + mm * (c / a - originalBand[o + 1])
                                img[p + 2] = originalBand[o + 2] + mm * (d / a - originalBand[o + 2])
                            }
                        }
                    }
                }
            }
            above = nextAbove
            aboveStart = keepFrom
            y0 = y1
        }
    }
}
