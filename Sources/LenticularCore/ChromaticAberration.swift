import Foundation

/// Lateral chromatic aberration: the lens images red and blue at slightly different sizes than
/// green, so their edges land a fraction of a pixel to a couple of pixels away from green's,
/// growing towards the corners. RAW files keep it; it shows as yellow-green and magenta-blue
/// fringes along fine bright detail, and sharpening makes it pop.
///
/// Measured once per burst on the reference frame (all frames share the lens): the red and blue
/// planes are lined up against green in textured tiles across the frame, and a radial model is
/// fitted to the shifts. The merge then gathers each colour's samples where that colour actually
/// saw the scene, before anything is combined — the place to fix it, since nothing has been
/// interpolated yet (correcting after demosaicing smears the fringes instead of removing them).
public struct LateralCA: Sendable, Equatable, Codable {
    /// Per channel: where (relative to a point in green's geometry) that channel's samples saw the
    /// same piece of scene, in raw pixels: Δ(p) = t + (a + b·ρ²)·(p − c), ρ = |p − c| / halfDiagonal.
    public struct Radial: Sendable, Equatable, Codable {
        public var tx: Double, ty: Double, a: Double, b: Double
        public init(tx: Double = 0, ty: Double = 0, a: Double = 0, b: Double = 0) {
            self.tx = tx; self.ty = ty; self.a = a; self.b = b
        }
    }
    public var red: Radial
    public var blue: Radial
    /// Optical centre (raw pixels) and normalising radius.
    public var cx: Double, cy: Double, radius: Double

    public init(red: Radial, blue: Radial, cx: Double, cy: Double, radius: Double) {
        self.red = red; self.blue = blue; self.cx = cx; self.cy = cy; self.radius = radius
    }

    /// Offset to add to a green-geometry raw position to find `channel`'s samples (0 red, 2 blue).
    @inlinable public func offset(channel: Int, x: Double, y: Double) -> (Double, Double) {
        guard channel != 1 else { return (0, 0) }
        let m = channel == 0 ? red : blue
        let ux = x - cx, uy = y - cy
        let r2 = (ux * ux + uy * uy) / (radius * radius)
        let s = m.a + m.b * r2
        return (m.tx + s * ux, m.ty + s * uy)
    }

    /// Largest shift anywhere in the frame (raw pixels), per channel.
    public var maxShift: (red: Double, blue: Double) {
        func worst(_ c: Int) -> Double {
            var w = 0.0
            for (x, y) in [(0.0, 0.0), (2 * cx, 0), (0, 2 * cy), (2 * cx, 2 * cy), (cx, 0), (0, cy)] {
                let o = offset(channel: c, x: x, y: y)
                w = max(w, (o.0 * o.0 + o.1 * o.1).squareRoot())
            }
            return w
        }
        return (worst(0), worst(2))
    }

    /// Measures the aberration on one frame. Nil when there's too little colour detail to tell or
    /// when it's negligible (under a tenth of a pixel everywhere).
    public static func estimate(_ m: Mosaic) -> LateralCA? {
        guard m.cfa.isBayer, m.width >= 256, m.height >= 256 else { return nil }
        let q = m.cfa.quadIndices
        let w = m.proxyWidth, h = m.proxyHeight
        // half-resolution colour planes and the raw position of each plane's samples within a quad
        func plane(_ idx: [Int]) -> Plane {
            var p = Plane(width: w, height: h)
            let MW = m.width
            m.data.withUnsafeBufferPointer { src in
                p.data.withUnsafeMutableBufferPointer { dst in
                    let s = src.baseAddress!, d = dst.baseAddress!
                    Parallel.bands(h) { rows in
                        for y in rows {
                            for x in 0..<w {
                                var acc: Float = 0
                                for i in idx { acc += Float(s[(2 * y + i / 2) * MW + 2 * x + i % 2]) }
                                d[y * w + x] = max(0, acc / Float(idx.count)).squareRoot()
                            }
                        }
                    }
                }
            }
            return p
        }
        func pos(_ idx: [Int]) -> (Double, Double) {
            (idx.map { Double($0 % 2) }.reduce(0, +) / Double(idx.count), idx.map { Double($0 / 2) }.reduce(0, +) / Double(idx.count))
        }
        let blur: Float = 1.0
        let G = plane([q.g1, q.g2]).blurred(sigma: blur)
        let pg = pos([q.g1, q.g2])
        let cx = Double(m.width) / 2, cy = Double(m.height) / 2
        let radius = (cx * cx + cy * cy).squareRoot()
        var fits = [Radial]()
        for idx in [[q.r], [q.b]] {
            let C = plane(idx).blurred(sigma: blur)
            let pc = pos(idx)
            // C's sample (x, y) sits at raw 2x + pc; green at the same raw spot is at half-res x + (pc − pg)/2
            let ox = (pc.0 - pg.0) / 2, oy = (pc.1 - pg.1) / 2
            let shifts = tileShifts(C, G, offsetX: ox, offsetY: oy)
            guard shifts.count >= 16 else { return nil }
            // shift (half-res px) where C(x) matches G(x + off + d): C saw at raw p what green saw at p + 2d,
            // so to find C's view of green's p, look at p − 2d
            let samples = shifts.map { s in (x: 2 * s.x + pc.0, y: 2 * s.y + pc.1, dx: -2 * s.dx, dy: -2 * s.dy, w: s.weight) }
            guard let f = fitRadial(samples, cx: cx, cy: cy, radius: radius) else { return nil }
            fits.append(f)
        }
        let ca = LateralCA(red: fits[0], blue: fits[1], cx: cx, cy: cy, radius: radius)
        let worst = ca.maxShift
        if max(worst.red, worst.blue) < 0.1 { return nil }
        // a lens doesn't push colours more than a few pixels; beyond that the fit has gone wrong
        if max(worst.red, worst.blue) > 6 { return nil }
        return ca
    }

    /// Shift of C against G in textured tiles: C(x) ≈ a·G(x + off + d) + b.
    static func tileShifts(_ C: Plane, _ G: Plane, offsetX ox: Double, offsetY oy: Double)
        -> [(x: Double, y: Double, dx: Double, dy: Double, weight: Double)] {
        let w = C.width, h = C.height
        let T = 40, step = 40
        var starts = [(Int, Int)]()
        var y = 8
        while y + T + 8 < h { var x = 8; while x + T + 8 < w { starts.append((x, y)); x += step }; y += step }
        let found = Locked([(x: Double, y: Double, dx: Double, dy: Double, weight: Double)]())
        DispatchQueue.concurrentPerform(iterations: starts.count) { k in
            let (x0, y0) = starts[k]
            // the green tile, resampled at C's positions, and its gradients
            var g = [Float](repeating: 0, count: T * T), gx = g, gy = g, c = g
            func gAt(_ x: Double, _ y: Double) -> Float { G.sampleClamped(x + 0.5, y + 0.5) }
            for j in 0..<T {
                for i in 0..<T {
                    let X = Double(x0 + i) + ox, Y = Double(y0 + j) + oy
                    g[j * T + i] = gAt(X, Y)
                    gx[j * T + i] = 0.5 * (gAt(X + 1, Y) - gAt(X - 1, Y))
                    gy[j * T + i] = 0.5 * (gAt(X, Y + 1) - gAt(X, Y - 1))
                    c[j * T + i] = C[x0 + i, y0 + j]
                }
            }
            func stats(_ v: [Float]) -> (Float, Float) {
                let n = Float(v.count), m = v.reduce(0, +) / n
                let s = (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / n).squareRoot()
                return (m, s)
            }
            let (gm, gs) = stats(g), (cm, cs) = stats(c)
            guard gs > 0.01, cs > 0.01 else { return }
            // structure: both directions, or the shift along an edge is unknowable
            var hxx: Float = 0, hxy: Float = 0, hyy: Float = 0, corr: Float = 0
            for i in 0..<(T * T) {
                hxx += gx[i] * gx[i]; hxy += gx[i] * gy[i]; hyy += gy[i] * gy[i]
                corr += (g[i] - gm) * (c[i] - cm)
            }
            corr /= Float(T * T) * gs * cs
            // colour planes that don't share the structure (saturated colours) can't be compared
            guard corr > 0.8 else { return }
            let tr = hxx + hyy, det = hxx * hyy - hxy * hxy
            let lmin = 0.5 * (tr - (tr * tr - 4 * det).squareRoot())
            guard lmin > Float(T * T) * 1e-5 * gs * gs * 100 else { return }
            // Lucas-Kanade on normalised tiles: (c − cm)/cs ≈ (g(x + d) − gm)/gs
            var dx = 0.0, dy = 0.0
            for _ in 0..<6 {
                var bx: Float = 0, by: Float = 0, sx: Float = 0, sy: Float = 0
                var vals = [Float](repeating: 0, count: T * T)
                var vm: Float = 0
                for j in 0..<T {
                    for i in 0..<T {
                        let v = gAt(Double(x0 + i) + ox + dx, Double(y0 + j) + oy + dy)
                        vals[j * T + i] = v; vm += v
                    }
                }
                vm /= Float(T * T)
                var vs: Float = 0
                for v in vals { vs += (v - vm) * (v - vm) }
                vs = max(1e-9, (vs / Float(T * T)).squareRoot())
                for i in 0..<(T * T) {
                    let e = (vals[i] - vm) / vs - (c[i] - cm) / cs      // in normalised units
                    let ax = gx[i] / gs, ay = gy[i] / gs
                    bx += ax * e; by += ay * e; sx += ax; sy += ay
                }
                let n = Float(T * T)
                let Hxx = (hxx - sx * sx * gs * gs / n) / (gs * gs), Hyy = (hyy - sy * sy * gs * gs / n) / (gs * gs)
                let Hxy = (hxy) / (gs * gs) - sx * sy / n
                let D = Hxx * Hyy - Hxy * Hxy
                guard D > 1e-9 else { return }
                let ux = Double((Hyy * bx - Hxy * by) / D), uy = Double((Hxx * by - Hxy * bx) / D)
                dx -= ux; dy -= uy
                if abs(ux) + abs(uy) < 0.002 { break }
            }
            guard abs(dx) < 3, abs(dy) < 3 else { return }
            let weight = Double(lmin) * Double(corr * corr) / Double(gs * gs)
            found.with { $0.append((Double(x0) + Double(T) / 2, Double(y0) + Double(T) / 2, dx, dy, weight)) }
        }
        return found.current
    }

    /// Robust least squares for t + (a + b ρ²)(p − c), Huber at 0.15 px.
    static func fitRadial(_ s: [(x: Double, y: Double, dx: Double, dy: Double, w: Double)], cx: Double, cy: Double, radius: Double) -> Radial? {
        var robust = [Double](repeating: 1, count: s.count)
        var sol = [Double](repeating: 0, count: 4)
        let wmax = s.map(\.w).max() ?? 1
        for _ in 0..<8 {
            var A = [Double](repeating: 0, count: 16), b = [Double](repeating: 0, count: 4)
            for (k, p) in s.enumerated() {
                let ux = p.x - cx, uy = p.y - cy, r2 = (ux * ux + uy * uy) / (radius * radius)
                let rowX = [1, 0, ux, r2 * ux], rowY = [0, 1, uy, r2 * uy]
                let wt = min(1, p.w / wmax * 4) * robust[k]
                for i in 0..<4 {
                    b[i] += wt * (rowX[i] * p.dx + rowY[i] * p.dy)
                    for j in 0..<4 { A[i * 4 + j] += wt * (rowX[i] * rowX[j] + rowY[i] * rowY[j]) }
                }
            }
            for i in 0..<4 { A[i * 5] += 1e-9 * (A[i * 5] + 1) }
            guard let x = GainField.solve(A, b, n: 4) else { return nil }
            sol = x
            for (k, p) in s.enumerated() {
                let ux = p.x - cx, uy = p.y - cy, r2 = (ux * ux + uy * uy) / (radius * radius)
                let sc = sol[2] + sol[3] * r2
                let ex = p.dx - (sol[0] + sc * ux), ey = p.dy - (sol[1] + sc * uy)
                let e = (ex * ex + ey * ey).squareRoot()
                robust[k] = e < 0.15 ? 1 : 0.15 / e
            }
        }
        return Radial(tx: sol[0], ty: sol[1], a: sol[2], b: sol[3])
    }
}
