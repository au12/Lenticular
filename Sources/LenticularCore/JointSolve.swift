import Foundation

/// Matches between two frames, as inlier point pairs in proxy coordinates (a in frame i, b in frame j).
public struct MatchEdge: Sendable {
    public var i: Int
    public var j: Int
    public var pairs: [PointPair]
    public init(i: Int, j: Int, pairs: [PointPair]) { self.i = i; self.j = j; self.pairs = pairs }
}

/// Refines every frame's placement at once (a small bundle adjustment).
///
/// Each frame k has a homography G_k from its proxy coordinates to the reference's. A match
/// (a in frame i, b in frame j) says G_i(a) and G_j(b) are the same reference point, so frames
/// that barely overlap the reference are still placed through their neighbours.
public enum JointSolve {
    public struct Result: Sendable {
        public var toReference: [Mat3]     // G_k
        public var rmse: Double            // proxy pixels, over all inlier matches
        public var perFrameRMSE: [Double]
        public var iterations: Int
    }

    public static func solve(frameCount n: Int, reference r: Int, edges: [MatchEdge], initial: [Mat3],
                             width: Double, height: Double, huber: Double = 2.0, maxIterations: Int = 20) -> Result {
        precondition(initial.count == n)
        // normalised coordinates keep the eight parameters on comparable scales
        let s = 2.0 / max(width, height)
        let T = Mat3([s, 0, -s * width / 2, 0, s, -s * height / 2, 0, 0, 1])
        let Tinv = T.inverse!
        var G = initial.map { (T * $0 * Tinv).normalized }
        G[r] = .identity
        var index = [Int](repeating: -1, count: n)
        var m = 0
        for k in 0..<n where k != r { index[k] = m; m += 1 }
        let dim = 8 * m
        let delta = huber * s
        // normalised, subsampled pairs
        var E: [(Int, Int, [(Vec2, Vec2)])] = []
        for e in edges {
            var ps = e.pairs
            if ps.count > 400 {
                var rng = SplitMix64(seed: UInt64(e.i * 131 + e.j))
                ps.shuffle(using: &rng)
                ps = Array(ps.prefix(400))
            }
            E.append((e.i, e.j, ps.map { (T.apply($0.a), T.apply($0.b)) }))
        }

        func project(_ g: Mat3, _ p: Vec2) -> (Vec2, [Double], [Double]) {
            let x = p.x, y = p.y
            let u = g.m[0] * x + g.m[1] * y + g.m[2]
            let v = g.m[3] * x + g.m[4] * y + g.m[5]
            let w = g.m[6] * x + g.m[7] * y + 1
            let iw = 1 / w
            let px = u * iw, py = v * iw
            let jx: [Double] = [x * iw, y * iw, iw, 0, 0, 0, -px * x * iw, -px * y * iw]
            let jy: [Double] = [0, 0, 0, x * iw, y * iw, iw, -py * x * iw, -py * y * iw]
            return (Vec2(px, py), jx, jy)
        }

        func cost(_ G: [Mat3]) -> Double {
            var c = 0.0
            for (i, j, ps) in E {
                for (a, b) in ps {
                    let d = (G[i].apply(a) - G[j].apply(b)).length
                    c += d <= delta ? 0.5 * d * d : delta * (d - 0.5 * delta)
                }
            }
            return c
        }

        var lambda = 1e-3
        var current = cost(G)
        var iterations = 0
        if dim > 0 {
            for _ in 0..<maxIterations {
                iterations += 1
                var A = [Double](repeating: 0, count: dim * dim)
                var b = [Double](repeating: 0, count: dim)
                for (i, j, ps) in E {
                    let ii = index[i], jj = index[j]
                    for (pa, pb) in ps {
                        let (qi, jix, jiy) = project(G[i], pa)
                        let (qj, jjx, jjy) = project(G[j], pb)
                        let rx = qi.x - qj.x, ry = qi.y - qj.y
                        let d = (rx * rx + ry * ry).squareRoot()
                        let w = d <= delta ? 1.0 : delta / d
                        if ii >= 0 {
                            for p in 0..<8 {
                                b[ii * 8 + p] += w * (jix[p] * rx + jiy[p] * ry)
                                for q in 0..<8 {
                                    A[(ii * 8 + p) * dim + ii * 8 + q] += w * (jix[p] * jix[q] + jiy[p] * jiy[q])
                                }
                            }
                        }
                        if jj >= 0 {
                            for p in 0..<8 {
                                b[jj * 8 + p] -= w * (jjx[p] * rx + jjy[p] * ry)
                                for q in 0..<8 {
                                    A[(jj * 8 + p) * dim + jj * 8 + q] += w * (jjx[p] * jjx[q] + jjy[p] * jjy[q])
                                }
                            }
                        }
                        if ii >= 0 && jj >= 0 {
                            for p in 0..<8 {
                                for q in 0..<8 {
                                    let v = -w * (jix[p] * jjx[q] + jiy[p] * jjy[q])
                                    A[(ii * 8 + p) * dim + jj * 8 + q] += v
                                    A[(jj * 8 + q) * dim + ii * 8 + p] += v
                                }
                            }
                        }
                    }
                }
                var improved = false
                for _ in 0..<6 {
                    var Ad = A
                    for k in 0..<dim { Ad[k * dim + k] += lambda * max(A[k * dim + k], 1e-9) + 1e-12 }
                    guard let step = LinAlg.choleskySolve(Ad, b.map { -$0 }, n: dim) else { lambda *= 10; continue }
                    var trial = G
                    for k in 0..<n where index[k] >= 0 {
                        var g = trial[k].m
                        for p in 0..<8 { g[p] += step[index[k] * 8 + p] }
                        trial[k] = Mat3(g)
                    }
                    let c = cost(trial)
                    if c < current {
                        let rel = (current - c) / max(current, 1e-30)
                        G = trial
                        current = c
                        lambda = max(1e-7, lambda / 3)
                        improved = true
                        if rel < 1e-7 { break }
                        break
                    } else {
                        lambda *= 4
                    }
                }
                if !improved { break }
            }
        }
        // back to proxy coordinates and per-frame error
        let out = G.map { (Tinv * $0 * T).normalized }
        var se = 0.0, cnt = 0
        var perSE = [Double](repeating: 0, count: n), perCnt = [Int](repeating: 0, count: n)
        for e in edges {
            for p in e.pairs {
                let d2 = { () -> Double in let v = out[e.i].apply(p.a) - out[e.j].apply(p.b); return v.x * v.x + v.y * v.y }()
                if d2 < 25 * huber * huber {
                    se += d2; cnt += 1
                    perSE[e.i] += d2; perCnt[e.i] += 1
                    perSE[e.j] += d2; perCnt[e.j] += 1
                }
            }
        }
        let per = (0..<n).map { perCnt[$0] > 0 ? (perSE[$0] / Double(perCnt[$0])).squareRoot() : 0 }
        return Result(toReference: out, rmse: cnt > 0 ? (se / Double(cnt)).squareRoot() : 0, perFrameRMSE: per, iterations: iterations)
    }
}
