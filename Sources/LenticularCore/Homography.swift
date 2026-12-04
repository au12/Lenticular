import Foundation

public struct PointPair: Sendable {
    public var a: Vec2   // point in image A
    public var b: Vec2   // corresponding point in image B
    public init(_ a: Vec2, _ b: Vec2) { self.a = a; self.b = b }
}

public enum MotionModel: String, Codable, Sendable {
    case translation, similarity, affine, homography

    var minimalSample: Int {
        switch self {
        case .translation: return 1
        case .similarity: return 2
        case .affine: return 3
        case .homography: return 4
        }
    }
}

public struct RobustFit: Sendable {
    public var transform: Mat3          // maps A -> B
    public var model: MotionModel
    public var inliers: [Bool]
    public var inlierCount: Int
    public var rmse: Double
}

/// Model fitting: closed-form least squares for each motion model, plus RANSAC with model selection.
public enum Homography {
    /// Hartley normalisation: centroid to origin, mean distance sqrt(2).
    static func normalizer(_ pts: [Vec2]) -> Mat3 {
        guard !pts.isEmpty else { return .identity }
        var c = Vec2.zero
        for p in pts { c += p }
        c /= Double(pts.count)
        var d = 0.0
        for p in pts { d += (p - c).length }
        d /= Double(pts.count)
        let s = d > 1e-12 ? 2.0.squareRoot() / d : 1
        return Mat3([s, 0, -s * c.x, 0, s, -s * c.y, 0, 0, 1])
    }

    /// Direct linear transform on all pairs (least squares via the smallest eigenvector of AᵀA).
    public static func fitHomography(_ pairs: [PointPair], weights: [Double]? = nil) -> Mat3? {
        guard pairs.count >= 4 else { return nil }
        let Ta = normalizer(pairs.map { $0.a }), Tb = normalizer(pairs.map { $0.b })
        var ata = [Double](repeating: 0, count: 81)
        for (k, p) in pairs.enumerated() {
            let w = weights?[k] ?? 1
            if w <= 0 { continue }
            let a = Ta.apply(p.a), b = Tb.apply(p.b)
            let r1: [Double] = [-a.x, -a.y, -1, 0, 0, 0, b.x * a.x, b.x * a.y, b.x]
            let r2: [Double] = [0, 0, 0, -a.x, -a.y, -1, b.y * a.x, b.y * a.y, b.y]
            for i in 0..<9 {
                for j in i..<9 {
                    ata[i * 9 + j] += w * (r1[i] * r1[j] + r2[i] * r2[j])
                }
            }
        }
        for i in 0..<9 { for j in 0..<i { ata[i * 9 + j] = ata[j * 9 + i] } }
        let (_, vecs) = LinAlg.symmetricEigen(ata, n: 9)
        var h = [Double](repeating: 0, count: 9)
        for i in 0..<9 { h[i] = vecs[i * 9 + 0] }
        guard let TbInv = Tb.inverse else { return nil }
        let H = (TbInv * Mat3(h) * Ta).normalized
        return H.isFinite ? H : nil
    }

    /// Exact homography through four pairs (8×8 solve on normalised coordinates).
    static func minimalHomography(_ pairs: [PointPair]) -> Mat3? {
        let Ta = normalizer(pairs.map { $0.a }), Tb = normalizer(pairs.map { $0.b })
        var A = [Double](repeating: 0, count: 64)
        var rhs = [Double](repeating: 0, count: 8)
        for k in 0..<4 {
            let a = Ta.apply(pairs[k].a), b = Tb.apply(pairs[k].b)
            let r = 2 * k
            A[r * 8 + 0] = a.x; A[r * 8 + 1] = a.y; A[r * 8 + 2] = 1
            A[r * 8 + 6] = -b.x * a.x; A[r * 8 + 7] = -b.x * a.y
            rhs[r] = b.x
            A[(r + 1) * 8 + 3] = a.x; A[(r + 1) * 8 + 4] = a.y; A[(r + 1) * 8 + 5] = 1
            A[(r + 1) * 8 + 6] = -b.y * a.x; A[(r + 1) * 8 + 7] = -b.y * a.y
            rhs[r + 1] = b.y
        }
        guard let x = LinAlg.solve(A, rhs, n: 8), let TbInv = Tb.inverse else { return nil }
        return (TbInv * Mat3(x + [1]) * Ta).normalized
    }

    /// Least-squares affine map.
    public static func fitAffine(_ pairs: [PointPair], weights: [Double]? = nil) -> Mat3? {
        guard pairs.count >= 3 else { return nil }
        var ata = [Double](repeating: 0, count: 9)
        var atbx = [Double](repeating: 0, count: 3), atby = [Double](repeating: 0, count: 3)
        let Ta = normalizer(pairs.map { $0.a })
        for (k, p) in pairs.enumerated() {
            let w = weights?[k] ?? 1
            if w <= 0 { continue }
            let a = Ta.apply(p.a)
            let r = [a.x, a.y, 1.0]
            for i in 0..<3 {
                for j in 0..<3 { ata[i * 3 + j] += w * r[i] * r[j] }
                atbx[i] += w * r[i] * p.b.x
                atby[i] += w * r[i] * p.b.y
            }
        }
        guard let px = LinAlg.solve(ata, atbx, n: 3), let py = LinAlg.solve(ata, atby, n: 3) else { return nil }
        return Mat3([px[0], px[1], px[2], py[0], py[1], py[2], 0, 0, 1]) * Ta
    }

    /// Least-squares similarity (rotation, uniform scale, translation).
    public static func fitSimilarity(_ pairs: [PointPair], weights: [Double]? = nil) -> Mat3? {
        guard pairs.count >= 2 else { return nil }
        var ca = Vec2.zero, cb = Vec2.zero, wsum = 0.0
        for (k, p) in pairs.enumerated() {
            let w = weights?[k] ?? 1
            ca += p.a * w; cb += p.b * w; wsum += w
        }
        guard wsum > 0 else { return nil }
        ca /= wsum; cb /= wsum
        var sxx = 0.0, sxy = 0.0, saa = 0.0
        for (k, p) in pairs.enumerated() {
            let w = weights?[k] ?? 1
            let a = p.a - ca, b = p.b - cb
            sxx += w * (a.x * b.x + a.y * b.y)
            sxy += w * (a.x * b.y - a.y * b.x)
            saa += w * (a.x * a.x + a.y * a.y)
        }
        guard saa > 1e-12 else { return nil }
        let c = sxx / saa, s = sxy / saa
        let tx = cb.x - (c * ca.x - s * ca.y)
        let ty = cb.y - (s * ca.x + c * ca.y)
        return Mat3([c, -s, tx, s, c, ty, 0, 0, 1])
    }

    public static func fitTranslation(_ pairs: [PointPair], weights: [Double]? = nil) -> Mat3? {
        guard !pairs.isEmpty else { return nil }
        var t = Vec2.zero, ws = 0.0
        for (k, p) in pairs.enumerated() { let w = weights?[k] ?? 1; t += (p.b - p.a) * w; ws += w }
        guard ws > 0 else { return nil }
        t /= ws
        return .translation(t.x, t.y)
    }

    public static func fit(_ model: MotionModel, _ pairs: [PointPair], weights: [Double]? = nil) -> Mat3? {
        switch model {
        case .translation: return fitTranslation(pairs, weights: weights)
        case .similarity: return fitSimilarity(pairs, weights: weights)
        case .affine: return fitAffine(pairs, weights: weights)
        case .homography: return pairs.count == 4 && weights == nil ? minimalHomography(pairs) : fitHomography(pairs, weights: weights)
        }
    }

    /// A transform is plausible for a handheld burst when it keeps the frame roughly the same
    /// size and shape.
    public static func isPlausible(_ H: Mat3, width: Double, height: Double) -> Bool {
        guard H.isFinite else { return false }
        let corners = [Vec2(0, 0), Vec2(width, 0), Vec2(width, height), Vec2(0, height)]
        let m = corners.map { H.apply($0) }
        // shoelace area and convexity
        var area = 0.0
        var sign = 0.0
        for i in 0..<4 {
            let p = m[i], q = m[(i + 1) % 4], r = m[(i + 2) % 4]
            area += p.x * q.y - q.x * p.y
            let cross = (q.x - p.x) * (r.y - q.y) - (q.y - p.y) * (r.x - q.x)
            if sign == 0 { sign = cross } else if sign * cross <= 0 { return false }
        }
        let ratio = abs(area) / 2 / (width * height)
        return ratio > 0.45 && ratio < 2.2
    }

    /// RANSAC (MSAC scoring) for one model, with a local-optimisation refit on the inliers.
    public static func ransac(_ pairs: [PointPair], model: MotionModel, threshold: Double,
                              maxIterations: Int = 1500, seed: UInt64 = 1,
                              plausible: ((Mat3) -> Bool)? = nil) -> RobustFit? {
        let n = pairs.count
        let k = model.minimalSample
        guard n >= max(k, model == .homography ? 8 : k + 2) else { return nil }
        var rng = SplitMix64(seed: seed)
        let t2 = threshold * threshold
        var bestScore = Double.infinity
        var best: Mat3?
        var iterations = maxIterations
        var it = 0
        func score(_ H: Mat3) -> (Double, Int) {
            var s = 0.0, c = 0
            for p in pairs {
                let e = H.apply(p.a) - p.b
                let d2 = e.x * e.x + e.y * e.y
                if d2 < t2 { s += d2; c += 1 } else { s += t2 }
            }
            return (s, c)
        }
        while it < iterations {
            it += 1
            var idx = Set<Int>()
            while idx.count < k { idx.insert(Int(rng.next() % UInt64(n))) }
            let sample = idx.map { pairs[$0] }
            guard let H = fit(model, sample), H.isFinite else { continue }
            if let ok = plausible, !ok(H) { continue }
            let (s, c) = score(H)
            if s < bestScore {
                bestScore = s
                best = H
                // adaptive iteration count for 99.9 % confidence
                let w = Double(c) / Double(n)
                let denom = log(max(1e-12, 1 - pow(w, Double(k))))
                if denom < 0 {
                    iterations = min(maxIterations, max(50, Int(ceil(log(0.001) / denom))))
                }
            }
        }
        guard var H = best else { return nil }
        // local optimisation: refit on inliers with Cauchy weights, twice
        for _ in 0..<3 {
            var inl = [PointPair](), wts = [Double]()
            for p in pairs {
                let e = H.apply(p.a) - p.b
                let d2 = e.x * e.x + e.y * e.y
                if d2 < t2 * 4 {
                    inl.append(p)
                    wts.append(1 / (1 + d2 / t2))
                }
            }
            guard inl.count >= max(k, 4), let H2 = fit(model, inl, weights: wts), H2.isFinite else { break }
            if let ok = plausible, !ok(H2) { break }
            let (s2, _) = score(H2)
            if s2 <= bestScore { H = H2; bestScore = s2 } else { break }
        }
        var inliers = [Bool](repeating: false, count: n)
        var count = 0, se = 0.0
        for (i, p) in pairs.enumerated() {
            let e = H.apply(p.a) - p.b
            let d2 = e.x * e.x + e.y * e.y
            if d2 < t2 { inliers[i] = true; count += 1; se += d2 }
        }
        return RobustFit(transform: H, model: model, inliers: inliers, inlierCount: count,
                         rmse: count > 0 ? (se / Double(count)).squareRoot() : .infinity)
    }

    /// Fits the simplest model the matches support: homography when it explains clearly more
    /// matches than an affine or similarity map would, else the simpler one.
    public static func estimate(_ pairs: [PointPair], threshold: Double, width: Double, height: Double,
                                seed: UInt64 = 1) -> RobustFit? {
        let ok: (Mat3) -> Bool = { isPlausible($0, width: width, height: height) }
        let sim = ransac(pairs, model: .similarity, threshold: threshold, seed: seed, plausible: ok)
        let homo = pairs.count >= 16 ? ransac(pairs, model: .homography, threshold: threshold, seed: seed &+ 7, plausible: ok) : nil
        let aff = pairs.count >= 10 ? ransac(pairs, model: .affine, threshold: threshold, seed: seed &+ 3, plausible: ok) : nil
        var candidates = [RobustFit]()
        if let s = sim { candidates.append(s) }
        if let a = aff { candidates.append(a) }
        if let h = homo { candidates.append(h) }
        guard !candidates.isEmpty else { return nil }
        // penalise extra degrees of freedom: each extra DOF must earn about 1.5 % more inliers
        func value(_ f: RobustFit) -> Double {
            let dof: Double = f.model == .similarity ? 4 : (f.model == .affine ? 6 : 8)
            return Double(f.inlierCount) * (1 - 0.015 * (dof - 4))
        }
        return candidates.max { value($0) < value($1) }
    }
}
