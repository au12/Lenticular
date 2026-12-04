import Foundation

/// A smooth brightness correction for one frame, frame → reference, on a coarse grid over the
/// reference proxy.
///
/// RAW files keep the lens's vignetting. When the hand moves the camera between shots, the dark
/// corners move with it, so the same piece of scene can be 10–20% darker in one frame than in
/// another (more in long bursts, where the light may change too). A single gain per frame can't
/// fix that, and the robustness model then rejects good pixels as "motion" and the merge mixes
/// brightness levels. The ratio between a frame and the reference, once aligned, is smooth: a
/// low-order surface fitted to it, robustly, takes the difference out.
public struct GainField: Sendable, Equatable {
    public let gridWidth: Int
    public let gridHeight: Int
    /// Proxy pixels per grid step; values sit at cell centres.
    public let cell: Float
    public var values: [Float]

    public init(gridWidth: Int, gridHeight: Int, cell: Float, values: [Float]) {
        precondition(values.count == gridWidth * gridHeight)
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        self.cell = cell
        self.values = values
    }

    /// No correction.
    public static func unit(proxyWidth pw: Int, proxyHeight ph: Int, cell: Float = 32) -> GainField {
        let gw = max(1, Int((Float(pw) / cell).rounded(.up))), gh = max(1, Int((Float(ph) / cell).rounded(.up)))
        return GainField(gridWidth: gw, gridHeight: gh, cell: cell, values: [Float](repeating: 1, count: gw * gh))
    }

    /// Multiplier at proxy coordinates (pixel centres at +0.5).
    @inlinable public func value(_ x: Double, _ y: Double) -> Float {
        let gx = Float(x) / cell - 0.5, gy = Float(y) / cell - 0.5
        let cx = min(max(gx, 0), Float(gridWidth - 1)), cy = min(max(gy, 0), Float(gridHeight - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(x0 + 1, gridWidth - 1), y1 = min(y0 + 1, gridHeight - 1)
        let ax = cx - Float(x0), ay = cy - Float(y0)
        let a = values[y0 * gridWidth + x0], b = values[y0 * gridWidth + x1]
        let c = values[y1 * gridWidth + x0], d = values[y1 * gridWidth + x1]
        return (a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay
    }

    /// Smallest and largest correction.
    public var range: (min: Float, max: Float) { (values.min() ?? 1, values.max() ?? 1) }

    /// Fits the correction that makes `warped` (a frame's proxy, aligned and globally gain-matched)
    /// look like `reference`. Proxies are square-rooted, white-balanced luminance. Returns nil when
    /// there's too little overlap to tell, or when the frames already match.
    public static func estimate(reference R: Plane, warped F: Plane, cell: Float = 32) -> GainField? {
        let w = R.width, h = R.height
        guard F.width == w, F.height == h, w >= 64, h >= 64 else { return nil }
        // median log ratio per block, from mid-tones (dark pixels are noise, bright ones may clip)
        let nb = 16
        let bw = max(8, w / (nb * 3 / 2)), bh = max(8, h / nb)
        let bx = w / bw, by = h / bh
        var samples = [(u: Double, v: Double, value: Double, weight: Double)]()
        var logs = [Float]()
        logs.reserveCapacity(bw * bh / 4 + 1)
        let cxn = Double(w) / 2, cyn = Double(h) / 2
        for j in 0..<by {
            for i in 0..<bx {
                logs.removeAll(keepingCapacity: true)
                var y = j * bh
                while y < (j + 1) * bh {
                    var x = i * bw
                    while x < (i + 1) * bw {
                        let r = R[x, y], f = F[x, y]
                        let r2 = r * r, f2 = f * f
                        if f.isFinite && r2 > 0.015 && r2 < 0.8 && f2 > 0.008 && f2 < 0.85 {
                            logs.append(2 * (log(f) - log(r)))
                        }
                        x += 2
                    }
                    y += 2
                }
                let possible = ((bw + 1) / 2) * ((bh + 1) / 2)
                guard logs.count > possible / 4 else { continue }
                let med = Double(LinAlg.median(logs))
                // spread inside the block says how much it can be trusted (motion, texture changes)
                let dev = logs.map { abs($0 - Float(med)) }
                let mad = Double(LinAlg.median(dev))
                let u = ((Double(i) + 0.5) * Double(bw) - cxn) / cxn, v = ((Double(j) + 0.5) * Double(bh) - cyn) / cyn
                samples.append((u, v, med, Double(logs.count) / Double(possible) / (0.01 + mad)))
            }
        }
        guard samples.count >= 24 else { return nil }
        // cubic surface in normalised coordinates, iteratively reweighted (Huber, 2%)
        func basis(_ u: Double, _ v: Double) -> [Double] { [1, u, v, u * u, u * v, v * v, u * u * u, u * u * v, u * v * v, v * v * v] }
        var robust = [Double](repeating: 1, count: samples.count)
        var coef = [Double](repeating: 0, count: 10)
        for _ in 0..<6 {
            var A = [Double](repeating: 0, count: 100), b = [Double](repeating: 0, count: 10)
            for (k, s) in samples.enumerated() {
                let phi = basis(s.u, s.v), wt = s.weight * robust[k]
                for r in 0..<10 {
                    b[r] += wt * phi[r] * s.value
                    for c in 0..<10 { A[r * 10 + c] += wt * phi[r] * phi[c] }
                }
            }
            for r in 0..<10 { A[r * 11] += 1e-6 * (A[0] + 1e-12) }     // a whisper of ridge for stability
            guard let x = solve(A, b, n: 10) else { return nil }
            coef = x
            for (k, s) in samples.enumerated() {
                let phi = basis(s.u, s.v)
                var fit = 0.0
                for r in 0..<10 { fit += coef[r] * phi[r] }
                let e = abs(s.value - fit)
                robust[k] = e < 0.02 ? 1 : 0.02 / e
            }
        }
        // the correction is the inverse of the frame/reference ratio
        let gw = max(1, Int((Float(w) / cell).rounded(.up))), gh = max(1, Int((Float(h) / cell).rounded(.up)))
        var values = [Float](repeating: 1, count: gw * gh)
        var lo: Float = 10, hi: Float = 0
        for gy in 0..<gh {
            for gx in 0..<gw {
                let u = ((Double(gx) + 0.5) * Double(cell) - cxn) / cxn, v = ((Double(gy) + 0.5) * Double(cell) - cyn) / cyn
                // beyond the measured area the cubic can run away: hold it at the edge
                let cu = min(max(u, -1), 1), cv = min(max(v, -1), 1)
                let phi = basis(cu, cv)
                var fit = 0.0
                for r in 0..<10 { fit += coef[r] * phi[r] }
                let g = Float(exp(-fit))
                let c = min(max(g, 0.5), 2)
                values[gy * gw + gx] = c
                lo = min(lo, c); hi = max(hi, c)
            }
        }
        // under half a percent everywhere: not worth carrying
        if hi < 1.005 && lo > 0.995 { return nil }
        return GainField(gridWidth: gw, gridHeight: gh, cell: cell, values: values)
    }

    /// Gaussian elimination with partial pivoting (small dense systems).
    static func solve(_ Ain: [Double], _ bin: [Double], n: Int) -> [Double]? {
        var A = Ain, b = bin
        for c in 0..<n {
            var p = c
            for r in (c + 1)..<n where abs(A[r * n + c]) > abs(A[p * n + c]) { p = r }
            guard abs(A[p * n + c]) > 1e-15 else { return nil }
            if p != c {
                for k in 0..<n { A.swapAt(c * n + k, p * n + k) }
                b.swapAt(c, p)
            }
            for r in (c + 1)..<n {
                let f = A[r * n + c] / A[c * n + c]
                if f == 0 { continue }
                for k in c..<n { A[r * n + k] -= f * A[c * n + k] }
                b[r] -= f * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = b[r]
            for k in (r + 1)..<n { s -= A[r * n + k] * x[k] }
            x[r] = s / A[r * n + r]
        }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }
}
