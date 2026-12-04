import Foundation

/// Residual motion left after the global homography: one displacement per tile, in proxy pixels,
/// interpolated bilinearly between tile centres. This is what absorbs parallax, rolling-shutter
/// skew and lens residue.
public struct FlowField: Sendable {
    public let tileSize: Int
    public let gridWidth: Int
    public let gridHeight: Int
    public var dx: [Float]
    public var dy: [Float]
    public var confidence: [Float]

    public init(tileSize: Int, gridWidth: Int, gridHeight: Int) {
        self.tileSize = tileSize
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        dx = [Float](repeating: 0, count: gridWidth * gridHeight)
        dy = dx
        confidence = [Float](repeating: 1, count: gridWidth * gridHeight)
    }

    public static func zero(proxyWidth: Int, proxyHeight: Int, tileSize: Int = 16) -> FlowField {
        FlowField(tileSize: tileSize, gridWidth: max(1, (proxyWidth + tileSize - 1) / tileSize),
                  gridHeight: max(1, (proxyHeight + tileSize - 1) / tileSize))
    }

    /// Displacement at continuous proxy coordinates.
    @inlinable public func displacement(_ x: Double, _ y: Double) -> Vec2 {
        let gx = x / Double(tileSize) - 0.5, gy = y / Double(tileSize) - 0.5
        let cx = min(max(gx, 0), Double(gridWidth - 1)), cy = min(max(gy, 0), Double(gridHeight - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(x0 + 1, gridWidth - 1), y1 = min(y0 + 1, gridHeight - 1)
        let ax = cx - Double(x0), ay = cy - Double(y0)
        let i00 = y0 * gridWidth + x0, i10 = y0 * gridWidth + x1, i01 = y1 * gridWidth + x0, i11 = y1 * gridWidth + x1
        let vx = (Double(dx[i00]) * (1 - ax) + Double(dx[i10]) * ax) * (1 - ay) + (Double(dx[i01]) * (1 - ax) + Double(dx[i11]) * ax) * ay
        let vy = (Double(dy[i00]) * (1 - ax) + Double(dy[i10]) * ax) * (1 - ay) + (Double(dy[i01]) * (1 - ax) + Double(dy[i11]) * ax) * ay
        return Vec2(vx, vy)
    }

    /// Root-mean-square displacement (how much the global fit left over).
    public var rms: Double {
        guard !dx.isEmpty else { return 0 }
        var s = 0.0
        for i in 0..<dx.count { s += Double(dx[i] * dx[i] + dy[i] * dy[i]) }
        return (s / Double(dx.count)).squareRoot()
    }

    /// Largest displacement magnitude.
    public var maxMagnitude: Double {
        var m: Float = 0
        for i in 0..<dx.count { m = max(m, (dx[i] * dx[i] + dy[i] * dy[i]).squareRoot()) }
        return Double(m)
    }
}

/// The reference side of local alignment, computed once per burst.
public struct FlowReference: Sendable {
    public let levels: [Plane]          // pyramid of the (smoothed) reference proxy, finest first
    /// Noise of the finest level (same units as the proxy).
    public let noise: Float
    /// Gaussian smoothing applied before matching. It removes the near-Nyquist detail whose aliases
    /// move differently from the scene (bricks, fabric, resolution charts) and would fool the matcher.
    public let blur: Float
    /// Per level, the share of each pixel's neighbourhood where the proxy carries aliases (content
    /// that doesn't move with the scene); empty when unknown.
    public let aliased: [Plane]

    /// Noise per pixel of pyramid level `L`. The smoothing makes neighbouring pixels' noise alike, so
    /// halving the resolution barely lowers it (white noise would halve): the blur and the box filters
    /// add up to one wider Gaussian, and a Gaussian of width s keeps 1/(2·sqrt(pi)·s) of white noise.
    public func noise(level L: Int) -> Float {
        guard L > 0 else { return noise }
        let b = max(blur, 0.5)
        let wide = (b * b + (Float(1 << (2 * L)) - 1) / 12).squareRoot()
        return noise * b / wide
    }

    /// `shifted`: the reference's proxy built half a pixel over (`Mosaic.shiftedProxy`), which
    /// reveals where the proxy is aliased.
    public init(proxy: Plane, shifted: Plane? = nil, levels n: Int = 3, blur: Float = 1.5, aliasRatio: Float = 0.08) {
        self.blur = blur
        var l = [proxy.blurred(sigma: blur)]
        for _ in 1..<n { l.append(l.last!.downsampled2()) }
        levels = l
        // white noise through a 2D Gaussian keeps 1/(2·sqrt(pi)·sigma) of its deviation
        let keep: Float = blur > 0.05 ? 1 / (2 * Float.pi.squareRoot() * blur) : 1
        noise = max(1e-5, proxy.noiseSigma() * keep)
        guard let sh = shifted, sh.width == proxy.width, sh.height == proxy.height else { aliased = []; return }
        // Compare the shifted proxy with the proxy interpolated half a pixel over, both as the
        // matcher sees them (blurred). What's left that the local gradient can't account for is alias.
        let A = l[0], B = sh.blurred(sigma: blur)
        let w = A.width, h = A.height
        var diff = Plane(width: w, height: h), grad = Plane(width: w, height: h)
        A.data.withUnsafeBufferPointer { ab in
            B.data.withUnsafeBufferPointer { bb in
                diff.data.withUnsafeMutableBufferPointer { db in
                    grad.data.withUnsafeMutableBufferPointer { gb in
                        let a = ab.baseAddress!, b = bb.baseAddress!, d = db.baseAddress!, g = gb.baseAddress!
                        Parallel.bands(h) { rows in
                            for y in rows {
                                let y1 = min(y + 1, h - 1), ym = max(y - 1, 0)
                                for x in 0..<w {
                                    let x1 = min(x + 1, w - 1), xm = max(x - 1, 0)
                                    let half = 0.25 * (a[y * w + x] + a[y * w + x1] + a[y1 * w + x] + a[y1 * w + x1])
                                    let e = b[y * w + x] - half
                                    d[y * w + x] = e * e
                                    let gx = 0.5 * (a[y * w + x1] - a[y * w + xm]), gy = 0.5 * (a[y1 * w + x] - a[ym * w + x])
                                    g[y * w + x] = gx * gx + gy * gy
                                }
                            }
                        }
                    }
                }
            }
        }
        let ds = diff.blurred(sigma: 4), gs = grad.blurred(sigma: 4)
        let floor = 4 * noise * noise
        var mask = Plane(width: w, height: h)
        for i in 0..<(w * h) { mask.data[i] = ds.data[i] > aliasRatio * gs.data[i] + floor ? 1 : 0 }
        var m = [mask.blurred(sigma: 2)]
        for _ in 1..<n { m.append(m.last!.downsampled2()) }
        aliased = m
    }
}

/// Displacements on a regular grid of tile centres at one pyramid level.
struct LevelGrid {
    let spacing: Int
    let gw: Int
    let gh: Int
    var dx: [Float]
    var dy: [Float]

    init(spacing: Int, width: Int, height: Int) {
        self.spacing = spacing
        gw = max(1, (width + spacing - 1) / spacing)
        gh = max(1, (height + spacing - 1) / spacing)
        dx = [Float](repeating: 0, count: gw * gh)
        dy = dx
    }

    func displacement(_ x: Double, _ y: Double) -> Vec2 {
        let gx = x / Double(spacing) - 0.5, gy = y / Double(spacing) - 0.5
        let cx = min(max(gx, 0), Double(gw - 1)), cy = min(max(gy, 0), Double(gh - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
        let ax = Float(cx - Double(x0)), ay = Float(cy - Double(y0))
        let i00 = y0 * gw + x0, i10 = y0 * gw + x1, i01 = y1 * gw + x0, i11 = y1 * gw + x1
        let vx = (dx[i00] * (1 - ax) + dx[i10] * ax) * (1 - ay) + (dx[i01] * (1 - ax) + dx[i11] * ax) * ay
        let vy = (dy[i00] * (1 - ax) + dy[i10] * ax) * (1 - ay) + (dy[i01] * (1 - ax) + dy[i11] * ax) * ay
        return Vec2(Double(vx), Double(vy))
    }

    /// Replaces displacements that disagree with their 3×3 neighbourhood's median by more than `limit`.
    mutating func removeOutliers(limit: Float) {
        guard gw * gh > 1 else { return }
        var ndx = dx, ndy = dy
        var vx = [Float](repeating: 0, count: 9), vy = vx
        for y in 0..<gh {
            for x in 0..<gw {
                var n = 0
                for oy in -1...1 {
                    for ox in -1...1 {
                        let xx = min(max(x + ox, 0), gw - 1), yy = min(max(y + oy, 0), gh - 1)
                        vx[n] = dx[yy * gw + xx]; vy[n] = dy[yy * gw + xx]; n += 1
                    }
                }
                vx.sort(); vy.sort()
                let i = y * gw + x
                if abs(dx[i] - vx[4]) + abs(dy[i] - vy[4]) > limit { ndx[i] = vx[4]; ndy[i] = vy[4] }
            }
        }
        dx = ndx; dy = ndy
    }
}

public enum LocalAlign {
    /// Warps `frame` (proxy) into the reference's geometry through `H` (reference -> frame).
    /// Pixels that fall outside the frame, or within `margin` pixels of its edge (where a blur
    /// applied to the frame saw clamped borders instead of the scene), are NaN.
    public static func warp(_ frame: Plane, H: Mat3, width: Int, height: Int, margin: Double = 0) -> Plane {
        var out = Plane(width: width, height: height)
        let h = H.m
        let x0 = margin, y0 = margin, x1 = Double(frame.width) - margin, y1 = Double(frame.height) - margin
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(height) { rows in
                for y in rows {
                    let py = Double(y) + 0.5
                    for x in 0..<width {
                        let px = Double(x) + 0.5
                        let w = h[6] * px + h[7] * py + h[8]
                        let qx = (h[0] * px + h[1] * py + h[2]) / w
                        let qy = (h[3] * px + h[4] * py + h[5]) / w
                        if margin > 0 && (qx < x0 || qy < y0 || qx > x1 || qy > y1) { o[y * width + x] = .nan; continue }
                        o[y * width + x] = frame.sample(qx, qy) ?? .nan
                    }
                }
            }
        }
        return out
    }

    /// Residual motion left after the global fit, per tile: coarse-to-fine block matching on a
    /// noise-aware cost (a move must beat the noise to be taken, so flat sky and stripes stay put),
    /// then damped Lucas-Kanade for sub-pixel accuracy, then regularisation.
    /// - Parameters:
    ///   - extraSearch: added search radius (top level) when the caller expects big residuals.
    ///   - seed: optional initial flow (e.g. from Vision's optical flow), in proxy pixels.
    public static func align(reference: FlowReference, frame: Plane, H: Mat3, tileSize: Int = 16,
                             extraSearch: Int = 0, seed: FlowField? = nil, deadband: Bool = true) -> FlowField {
        let R0 = reference.levels[0]
        let W0 = warp(frame.blurred(sigma: reference.blur), H: H, width: R0.width, height: R0.height)
        var wl = [W0]
        for _ in 1..<reference.levels.count { wl.append(nanDownsample(wl.last!)) }
        let top = reference.levels.count - 1
        let sigma0 = reference.noise

        var grid: LevelGrid? = nil
        for L in stride(from: top, through: 0, by: -1) {
            let R = reference.levels[L], W = wl[L]
            let f = pow(2.0, Double(L))
            var g = LevelGrid(spacing: tileSize, width: R.width, height: R.height)
            let hw = L == 0 ? tileSize / 2 : tileSize / 2 + 2
            let radius = L == top ? 4 + extraSearch : 2
            let sigmaL = sigma0 / Float(f)
            let penalty = 0.5 * sigmaL * sigmaL
            let parent = grid
            let gw = g.gw
            g.dx.withUnsafeMutableBufferPointer { dxb in
                g.dy.withUnsafeMutableBufferPointer { dyb in
                    let DX = dxb.baseAddress!, DY = dyb.baseAddress!
                    Parallel.bands(gw * g.gh, minBand: 32) { range in
                        for t in range {
                            let tx = t % gw, ty = t / gw
                            let c = Vec2((Double(tx) + 0.5) * Double(tileSize), (Double(ty) + 0.5) * Double(tileSize))
                            var prior = Vec2.zero
                            var candidates = [Vec2]()
                            if let p = parent {
                                prior = p.displacement(c.x / 2, c.y / 2) * 2
                                candidates.append(prior)
                                // the parent's neighbours too, so a tile on a motion boundary can follow either side
                                let px = Int(c.x / 2 / Double(p.spacing)), py = Int(c.y / 2 / Double(p.spacing))
                                for (ox, oy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                                    let xx = min(max(px + ox, 0), p.gw - 1), yy = min(max(py + oy, 0), p.gh - 1)
                                    candidates.append(Vec2(Double(p.dx[yy * p.gw + xx]) * 2, Double(p.dy[yy * p.gw + xx]) * 2))
                                }
                            } else if let s = seed {
                                prior = s.displacement(c.x * f, c.y * f) / f
                                candidates.append(prior)
                            } else {
                                candidates.append(.zero)
                            }
                            var bestCost = Float.infinity
                            var best = prior
                            var tried = Set<Int>()
                            for cand in candidates {
                                let key = Int(cand.x.rounded()) &* 8191 &+ Int(cand.y.rounded())
                                if tried.contains(key) { continue }
                                tried.insert(key)
                                if let r = searchInteger(R, W, center: c, halfWindow: hw, start: cand, radius: radius,
                                                         prior: prior, penalty: penalty), r.cost < bestCost {
                                    bestCost = r.cost; best = r.d
                                }
                            }
                            DX[t] = Float(best.x); DY[t] = Float(best.y)
                        }
                    }
                }
            }
            g.removeOutliers(limit: 1.5)
            grid = g
        }

        // sub-pixel refinement at full resolution
        let g0 = grid!
        var field = FlowField.zero(proxyWidth: R0.width, proxyHeight: R0.height, tileSize: tileSize)
        let gw = field.gridWidth, gh = field.gridHeight
        var dxs = [Float](repeating: 0, count: gw * gh), dys = dxs, conf = dxs
        let damping = sigma0 * sigma0
        dxs.withUnsafeMutableBufferPointer { dxb in
            dys.withUnsafeMutableBufferPointer { dyb in
                conf.withUnsafeMutableBufferPointer { cb in
                    let DX = dxb.baseAddress!, DY = dyb.baseAddress!, CF = cb.baseAddress!
                    Parallel.bands(gw * gh, minBand: 32) { range in
                        for t in range {
                            let tx = t % gw, ty = t / gw
                            let gi = min(ty, g0.gh - 1) * g0.gw + min(tx, g0.gw - 1)
                            let start = Vec2(Double(g0.dx[gi]), Double(g0.dy[gi]))
                            let c = Vec2((Double(tx) + 0.5) * Double(tileSize), (Double(ty) + 0.5) * Double(tileSize))
                            if let r = lucasKanade(R0, W0, center: c, halfWindow: tileSize / 2, start: start, damping: damping) {
                                DX[t] = Float(r.d.x); DY[t] = Float(r.d.y); CF[t] = r.confidence
                            } else {
                                DX[t] = Float(start.x); DY[t] = Float(start.y); CF[t] = 0
                            }
                        }
                    }
                }
            }
        }
        field.dx = dxs
        field.dy = dys
        field.confidence = conf
        regularize(&field, deadband: deadband)
        return field
    }

    static func nanDownsample(_ p: Plane) -> Plane {
        let w = p.width / 2, h = p.height / 2
        var out = Plane(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                var s: Float = 0, n: Float = 0
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                    let v = p[2 * x + dx, 2 * y + dy]
                    if !v.isNaN { s += v; n += 1 }
                }
                out[x, y] = n > 0 ? s / n : .nan
            }
        }
        return out
    }

    /// Integer search around `start` minimising the mean squared difference over a window, plus a
    /// cost for moving away from `prior` that only real image structure can pay for.
    static func searchInteger(_ R: Plane, _ W: Plane, center: Vec2, halfWindow hw: Int, start: Vec2, radius: Int,
                              prior: Vec2, penalty: Float) -> (d: Vec2, cost: Float)? {
        let cx = Int(center.x), cy = Int(center.y)
        let sx = Int(start.x.rounded()), sy = Int(start.y.rounded())
        var best = Float.infinity, bx = sx, by = sy
        let w = R.width, h = R.height
        let x0 = max(0, cx - hw), x1 = min(w, cx + hw), y0 = max(0, cy - hw), y1 = min(h, cy + hw)
        guard x1 > x0, y1 > y0 else { return nil }
        let minN = max(8, (x1 - x0) * (y1 - y0) / 3)
        R.data.withUnsafeBufferPointer { rb in
            W.data.withUnsafeBufferPointer { wb in
                let r = rb.baseAddress!, wp = wb.baseAddress!
                // Moving must also beat small systematic differences (interpolation, aliasing), which
                // scale with the window's own contrast rather than with the noise.
                var m: Float = 0, m2: Float = 0
                for y in y0..<y1 { for x in x0..<x1 { let v = r[y * w + x]; m += v; m2 += v * v } }
                let cnt = Float((x1 - x0) * (y1 - y0))
                let variance = max(0, m2 / cnt - (m / cnt) * (m / cnt))
                let movePenalty = penalty + 0.03 * variance
                for oy in -radius...radius {
                    for ox in -radius...radius {
                        let dx = sx + ox, dy = sy + oy
                        var s: Float = 0, n = 0
                        for y in y0..<y1 {
                            let wy = y + dy
                            if wy < 0 || wy >= h { continue }
                            let rr = r + y * w, wr = wp + wy * w
                            let xa = max(x0, -dx), xb = min(x1, w - dx)
                            if xb <= xa { continue }
                            for x in xa..<xb {
                                let v = wr[x + dx]
                                if v.isNaN { continue }
                                let e = rr[x] - v
                                s += e * e
                                n += 1
                            }
                        }
                        if n < minN { continue }
                        let move = Float(abs(Double(dx) - prior.x) + abs(Double(dy) - prior.y))
                        let cost = s / Float(n) + movePenalty * move
                        if cost < best { best = cost; bx = dx; by = dy }
                    }
                }
            }
        }
        return best.isFinite ? (Vec2(Double(bx), Double(by)), best) : nil
    }

    /// Damped Lucas-Kanade for a translation. The damping is the gradient noise, so a direction
    /// without texture (along a stripe, across flat sky) gets no update instead of a random one.
    /// Confidence is the weakest direction's texture relative to the noise.
    static func lucasKanade(_ R: Plane, _ W: Plane, center: Vec2, halfWindow hw: Int, start: Vec2,
                            damping: Float) -> (d: Vec2, confidence: Float)? {
        let cx = Int(center.x), cy = Int(center.y)
        var hxx: Double = 0, hxy: Double = 0, hyy: Double = 0
        var pts = [(Int, Int, Float, Float)]()
        pts.reserveCapacity(4 * hw * hw)
        for y in (cy - hw)..<(cy + hw) {
            for x in (cx - hw)..<(cx + hw) {
                if x < 1 || y < 1 || x >= R.width - 1 || y >= R.height - 1 { continue }
                let gx = 0.5 * (R[x + 1, y] - R[x - 1, y])
                let gy = 0.5 * (R[x, y + 1] - R[x, y - 1])
                hxx += Double(gx * gx); hxy += Double(gx * gy); hyy += Double(gy * gy)
                pts.append((x, y, gx, gy))
            }
        }
        guard pts.count > 16 else { return nil }
        let n = Double(pts.count)
        let tr = hxx + hyy
        let lmin = 0.5 * (tr - ((hxx - hyy) * (hxx - hyy) + 4 * hxy * hxy).squareRoot())
        let gradNoise = Double(damping) * 0.5            // variance of a central difference
        let confidence = Float(lmin / (n * gradNoise))
        let mu = n * Double(damping)
        let a = hxx + mu, b = hxy, c = hyy + mu
        let det = a * c - b * b
        var d = start
        guard det > 0 else { return (d, confidence) }
        for _ in 0..<4 {
            var bx = 0.0, by = 0.0, used = 0
            for (x, y, gx, gy) in pts {
                guard let v = W.sample(Double(x) + 0.5 + d.x, Double(y) + 0.5 + d.y), !v.isNaN else { continue }
                let e = Double(v - R[x, y])
                bx += Double(gx) * e; by += Double(gy) * e; used += 1
            }
            if used < pts.count / 2 { return nil }
            let ux = (c * bx - b * by) / det
            let uy = (a * by - b * bx) / det
            if !ux.isFinite || !uy.isFinite { break }
            d.x -= ux; d.y -= uy
            if abs(ux) + abs(uy) < 0.004 { break }
        }
        // a sub-pixel step that ran away means the window had no usable texture
        if (d - start).length > 1.5 { return (start, confidence * 0.2) }
        // Texture that no shift can explain (aliasing, motion inside the tile, a reflection) makes
        // the estimate unreliable even when the window is busy: compare what is left with what was there.
        var mean = 0.0
        for (x, y, _, _) in pts { mean += Double(R[x, y]) }
        mean /= n
        var variance = 0.0, residual = 0.0, used = 0.0
        for (x, y, _, _) in pts {
            let r = Double(R[x, y])
            variance += (r - mean) * (r - mean)
            if let v = W.sample(Double(x) + 0.5 + d.x, Double(y) + 0.5 + d.y), !v.isNaN {
                residual += (Double(v) - r) * (Double(v) - r); used += 1
            }
        }
        variance /= n
        residual /= max(1, used)
        let unexplained = max(0, residual - 2 * Double(damping)) / max(variance, 1e-12)
        let trust = Float(max(0, min(1, (0.35 - unexplained) / 0.2)))
        return (d, confidence * trust)
    }

    /// Turns per-tile measurements into a field: each tile is pulled toward its own estimate by
    /// how certain that estimate is (texture against noise, minus anything unexplained) and toward
    /// its neighbours by a robust smoothness term that lets real parallax edges stay sharp.
    public static func regularize(_ f: inout FlowField, deadband: Bool = true) {
        let gw = f.gridWidth, gh = f.gridHeight
        guard gw * gh > 1 else { return }
        var g = LevelGrid(spacing: f.tileSize, width: gw * f.tileSize, height: gh * f.tileSize)
        g.dx = f.dx; g.dy = f.dy
        g.removeOutliers(limit: 1.25)
        let samples = Float(f.tileSize * f.tileSize)
        // inverse variance of each measurement, in 1/px²
        var w = f.confidence.map { min(4000, max(0, $0) * samples / 4) }
        // Coherence: real motion (parallax, a moving subject, lens distortion) moves whole regions
        // together. A tile that disagrees with nearly all of its neighbours is measuring something
        // else (an alias, a reflection, noise) and only keeps a token vote.
        for y in 0..<gh {
            for x in 0..<gw {
                let i = y * gw + x
                if abs(g.dx[i]) + abs(g.dy[i]) < 0.2 { continue }
                var agree = 0, total = 0
                for oy in -1...1 {
                    for ox in -1...1 where ox != 0 || oy != 0 {
                        let xx = x + ox, yy = y + oy
                        if xx < 0 || yy < 0 || xx >= gw || yy >= gh { continue }
                        let j = yy * gw + xx
                        total += 1
                        if abs(g.dx[j] - g.dx[i]) + abs(g.dy[j] - g.dy[i]) < 0.4 { agree += 1 }
                    }
                }
                if agree < min(2, total) { w[i] = min(w[i], 2) }
            }
        }
        let mx = g.dx, my = g.dy
        var cx = mx, cy = my
        let lambda: Float = 12, prior: Float = 2, delta: Float = 0.8
        for _ in 0..<40 {
            var nx = cx, ny = cy
            for y in 0..<gh {
                for x in 0..<gw {
                    let i = y * gw + x
                    var sx = w[i] * mx[i], sy = w[i] * my[i], sw = w[i] + prior
                    for oy in -1...1 {
                        for ox in -1...1 where ox != 0 || oy != 0 {
                            let xx = x + ox, yy = y + oy
                            if xx < 0 || yy < 0 || xx >= gw || yy >= gh { continue }
                            let j = yy * gw + xx
                            let ddx = cx[j] - cx[i], ddy = cy[j] - cy[i]
                            let r2 = (ddx * ddx + ddy * ddy) / (delta * delta)
                            let ws = lambda / (1 + r2) * (ox == 0 || oy == 0 ? 1 : 0.7)
                            sx += ws * cx[j]; sy += ws * cy[j]; sw += ws
                        }
                    }
                    nx[i] = sx / sw; ny[i] = sy / sw
                }
            }
            cx = nx; cy = ny
        }
        // The global fit already explains everything that moves together; what is left must stand
        // clear of the measurement noise to be worth applying (sub-0.2-pixel wiggles cost more than they fix).
        for i in 0..<cx.count where deadband {
            let m = (cx[i] * cx[i] + cy[i] * cy[i]).squareRoot()
            let keep = max(0, min(1, (m - 0.25) / 0.25))
            cx[i] *= keep; cy[i] *= keep
        }
        f.dx = cx; f.dy = cy
    }

    /// Zeroes residual motion too small to stand clear of the measurement noise.
    static func regularizeDeadband(_ f: inout FlowField, width: Float) {
        guard width > 0 else { return }
        for i in 0..<f.dx.count {
            let m = (f.dx[i] * f.dx[i] + f.dy[i] * f.dy[i]).squareRoot()
            let keep = max(0, min(1, (m - width) / width))
            f.dx[i] *= keep; f.dy[i] *= keep
        }
    }

    /// Two passes: measure the residual flow, use the confident part of it to sharpen the global
    /// homography (a dense, sub-pixel refinement of the keypoint fit), then measure again.
    public static func refine(reference: FlowReference, frame: Plane, H: Mat3, tileSize: Int = 16,
                              extraSearch: Int = 0, seed: FlowField? = nil, deadband: Float = 0.25) -> (H: Mat3, flow: FlowField) {
        var first = align(reference: reference, frame: frame, H: H, tileSize: tileSize, extraSearch: extraSearch, seed: seed,
                          deadband: false)
        func finished(_ f: FlowField) -> FlowField {
            var g = f
            regularizeDeadband(&g, width: deadband)
            return g
        }
        var pairs = [PointPair]()
        var weights = [Double]()
        for ty in 0..<first.gridHeight {
            for tx in 0..<first.gridWidth {
                let i = ty * first.gridWidth + tx
                let c = Double(first.confidence[i])
                if c < 2 { continue }
                let p = Vec2((Double(tx) + 0.5) * Double(tileSize), (Double(ty) + 0.5) * Double(tileSize))
                let q = H.apply(Vec2(p.x + Double(first.dx[i]), p.y + Double(first.dy[i])))
                pairs.append(PointPair(p, q))
                weights.append(min(c, 200))
            }
        }
        guard pairs.count >= 40 else { return (H, finished(first)) }
        func robustError(_ M: Mat3) -> Double {
            var s = 0.0, ws = 0.0
            for (k, pr) in pairs.enumerated() {
                let r = (M.apply(pr.a) - pr.b).length
                s += weights[k] * min(r, 1.0); ws += weights[k]
            }
            return s / max(ws, 1e-12)
        }
        var best = H
        var bestErr = robustError(H)
        var current = H
        var w = weights
        for _ in 0..<4 {
            guard let fit = Homography.fitHomography(pairs, weights: w),
                  Homography.isPlausible(fit, width: Double(reference.levels[0].width), height: Double(reference.levels[0].height))
            else { break }
            current = fit
            let e = robustError(current)
            if e < bestErr { best = current; bestErr = e }
            for (k, pr) in pairs.enumerated() {
                let r = (current.apply(pr.a) - pr.b).length
                w[k] = weights[k] * min(1, 0.25 / max(r, 1e-9))
            }
        }
        if best == H { first = finished(first); return (H, first) }
        let second = align(reference: reference, frame: frame, H: best, tileSize: tileSize, extraSearch: 0, seed: nil, deadband: false)
        return (best, finished(second))
    }
}
