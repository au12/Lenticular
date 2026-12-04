import Foundation

/// Dense residual alignment by patch-wise inverse search (in the spirit of Kroeger et al.'s DIS
/// optical flow): overlapping patches are each lined up with a few inverse-compositional
/// Lucas-Kanade steps, then every pixel takes the patches' answers weighted by how well each one
/// explains that pixel. Coarse-to-fine, starting from the tile flow.
///
/// The tile flow alone leaves a few tenths of a pixel of error wherever the residual motion changes
/// faster than its 32-pixel tiles (parallax in foliage, the edges of a subject in front of a distant
/// background, lens distortion far from the centre). Super-resolution needs better than a tenth:
/// anything worse either blurs the merge or gets rejected by the robustness model, and the result
/// falls back to the reference frame's own resolution.
///
/// A patch's answer has to earn its keep: the move must cut the patch's error by more than noise
/// and aliasing could (both scale with the patch's own contrast), and it may not wander far from the
/// tile flow, which is robust but coarse. Fine stripes and resolution charts, whose aliases move
/// differently from the scene, keep the tile answer.
public enum DenseAlign {
    public struct Options: Sendable, Equatable {
        /// Patch size per level, finest first.
        public var patch: [Int] = [12, 8, 8]
        public var stride: Int = 4
        public var iterations: Int = 8
        /// Cell size (proxy pixels) of the returned field; the merge interpolates between cells.
        public var cell: Int = 2
        /// Error drop a move must buy, in noise variances per pixel (the smoothing makes noise
        /// correlated, so a patch has few independent samples and a shift can fit some of it)...
        public var evidence: Float = 1.5
        /// ...and as a fraction of the patch's mean squared gradient (aliasing and interpolation
        /// residue): 0.0025 means a move under about 0.05 pixel isn't worth taking.
        public var contrastEvidence: Float = 0.0025
        /// Damping against the patch's variance (texture that aliasing could fake).
        public var contrastDamping: Float = 0.005
        /// How far (proxy pixels, finest level) the answer may stray from the tile flow. Real parallax
        /// and lens residue stay within it; beyond it is usually something moving on its own (leaves in
        /// the wind), which the robustness model should reject rather than the flow chase.
        public var leash: Float = 3
        /// Finest pyramid level searched (0: proxy resolution); finer levels take the upsampled answer.
        public var finest: Int = 0
        /// A move must leave at most this fraction of the patch's starting error (a real misalignment
        /// is mostly explained by a shift; an alias or a reflection is not).
        public var relative: Float = 1
        /// Patches whose area is aliased beyond this share keep the tile answer.
        public var aliasGuard: Float = 0.2
        /// Densification floor as a fraction of the patch's standard deviation.
        public var tauContrast: Float = 0.1
        /// Solve for a brightness offset per patch.
        public var normalize = true
        public init() {}

        /// The finest cell whose fields for `frames` frames stay within `budget` bytes (2, 3 or 4).
        public static func cell(frames: Int, proxyWidth: Int, proxyHeight: Int, budget: Int = 256 << 20) -> Int {
            for c in 2...3 {
                let cells = ((proxyWidth + c - 1) / c) * ((proxyHeight + c - 1) / c)
                if frames * cells * 8 <= budget { return c }
            }
            return 4
        }
    }

    /// Refines `initial` (the tile flow, reference proxy grid) against `frame` seen through `H`.
    /// `reference` supplies the smoothed reference pyramid (aliasing-safe) and its noise level.
    public static func refine(reference: FlowReference, frame: Plane, H: Mat3, initial: FlowField,
                              options o: Options = Options()) -> FlowField {
        let R0 = reference.levels[0]
        let W0 = LocalAlign.warp(frame.blurred(sigma: reference.blur), H: H, width: R0.width, height: R0.height,
                                 margin: Double(3 * reference.blur) + 1)
        let levels = min(reference.levels.count, o.patch.count)
        var W = [W0]
        for _ in 1..<levels { W.append(LocalAlign.nanDownsample(W.last!)) }

        // start at the coarsest level from the tile flow
        let top = levels - 1
        var (U, V) = sampleTiles(initial, level: top, size: reference.levels[top])
        for L in stride(from: top, through: 0, by: -1) {
            let R = reference.levels[L]
            if L != top { (U, V) = upsample(U, V, from: reference.levels[L + 1], to: R) }
            if L < o.finest { continue }
            let (TU, TV) = L == top ? (U, V) : sampleTiles(initial, level: L, size: R)
            let sigma = reference.noise(level: L)
            let alias = L < reference.aliased.count ? reference.aliased[L] : nil
            level(R: R, W: W[L], U: &U, V: &V, tileU: TU, tileV: TV, alias: alias, P: min(o.patch[L], min(R.width, R.height)), S: o.stride,
                  iterations: o.iterations, sigma: sigma, options: o, leash: o.leash / Float(1 << L))
        }
        return cells(U, V, width: R0.width, height: R0.height, cell: o.cell)
    }

    /// The tile flow at every pixel of a pyramid level, in that level's pixels.
    static func sampleTiles(_ f: FlowField, level L: Int, size R: Plane) -> ([Float], [Float]) {
        let s = Double(1 << L)
        var U = [Float](repeating: 0, count: R.width * R.height), V = U
        U.withUnsafeMutableBufferPointer { ub in
            V.withUnsafeMutableBufferPointer { vb in
                let pu = ub.baseAddress!, pv = vb.baseAddress!
                Parallel.bands(R.height) { rows in
                    for y in rows {
                        for x in 0..<R.width {
                            let d = f.displacement((Double(x) + 0.5) * s, (Double(y) + 0.5) * s)
                            pu[y * R.width + x] = Float(d.x / s); pv[y * R.width + x] = Float(d.y / s)
                        }
                    }
                }
            }
        }
        return (U, V)
    }

    /// One patch's inverse search. Residuals are taken about their mean, so a brightness change
    /// (vignetting, a passing cloud, an exposure step) is never read as motion along a gradient.
    /// Returns the accepted displacement, the patch's brightness offset there and the densification floor.
    @inline(__always)
    static func searchPatch(r: UnsafePointer<Float>, wp: UnsafePointer<Float>, GX: UnsafePointer<Float>, GY: UnsafePointer<Float>,
                            w: Int, h: Int, px: Int, py: Int, P: Int, start u0: Float, _ v0: Float, tile tu: Float, _ tv: Float,
                            iterations: Int, sigma: Float, options o: Options, leash: Float) -> (u: Float, v: Float, offset: Float, tau: Float) {
        let n2 = Float(P * P)
        let noiseVar = sigma * sigma
        var hxx: Float = 0, hxy: Float = 0, hyy: Float = 0, sgx: Float = 0, sgy: Float = 0
        var m: Float = 0, m2: Float = 0
        for y in py..<(py + P) {
            for x in px..<(px + P) {
                let a = GX[y * w + x], b = GY[y * w + x]
                hxx += a * a; hxy += a * b; hyy += b * b; sgx += a; sgy += b
                let rv = r[y * w + x]
                m += rv; m2 += rv * rv
            }
        }
        // gradients about their mean (the offset is solved for alongside the shift)
        if o.normalize { hxx -= sgx * sgx / n2; hxy -= sgx * sgy / n2; hyy -= sgy * sgy / n2 }
        let variance = max(0, m2 / n2 - (m / n2) * (m / n2))
        // damping: no texture (against noise, and against what aliasing could fake), no move
        let mu = n2 * (noiseVar + o.contrastDamping * variance)
        hxx += mu; hyy += mu
        let det = hxx * hyy - hxy * hxy
        // aliasing and interpolation residue scale with the patch's fine detail (its gradient energy)
        let gradEnergy = (hxx + hyy - 2 * mu) / n2
        let gate = max(o.evidence * noiseVar, o.contrastEvidence * gradEnergy)
        let tau = max(2 * sigma, o.tauContrast * variance.squareRoot())
        var u = u0, v = v0
        var startErr: Float = -1, err: Float = 0, offset: Float = 0
        var ok = det > 0
        var it = 0
        while ok && it <= iterations {
            var bx: Float = 0, by: Float = 0, e1: Float = 0, e2: Float = 0, gxs: Float = 0, gys: Float = 0
            var cnt = 0
            for y in py..<(py + P) {
                for x in px..<(px + P) {
                    let s = bilinear(wp, w, h, Float(x) + u, Float(y) + v)
                    if s.isNaN { continue }
                    let e = s - r[y * w + x]
                    let a = GX[y * w + x], b = GY[y * w + x]
                    bx += a * e; by += b * e; gxs += a; gys += b
                    e1 += e; e2 += e * e
                    cnt += 1
                }
            }
            if cnt * 2 < P * P { ok = false; break }
            let n = Float(cnt)
            offset = o.normalize ? e1 / n : 0
            err = max(0, e2 / n - offset * offset)
            if startErr < 0 { startErr = err }
            if it == iterations { break }       // the last pass only measures
            bx -= offset * gxs; by -= offset * gys
            let du = (hyy * bx - hxy * by) / det
            let dv = (hxx * by - hxy * bx) / det
            u -= du; v -= dv
            it += 1
            if abs(du) + abs(dv) < 0.002 { it = iterations }   // converged: measure once more
        }
        let moved = ((u - u0) * (u - u0) + (v - v0) * (v - v0)).squareRoot()
        let strayed = ((u - tu) * (u - tu) + (v - tv) * (v - tv)).squareRoot()
        if !ok || !u.isFinite || !v.isFinite || moved > Float(P) / 2 || strayed > leash || startErr - err < gate
            || err > o.relative * startErr {
            return (u0, v0, .nan, tau)
        }
        return (u, v, offset, tau)
    }

    /// One level: inverse search per patch, then densification.
    static func level(R: Plane, W: Plane, U: inout [Float], V: inout [Float], tileU: [Float], tileV: [Float], alias: Plane?,
                      P: Int, S: Int, iterations: Int, sigma: Float, options o: Options, leash: Float) {
        let aliasData = alias.flatMap { $0.width == R.width && $0.height == R.height ? $0.data : nil } ?? []
        let w = R.width, h = R.height
        guard w >= P, h >= P, P >= 4 else { return }
        func starts(_ n: Int) -> [Int] {
            var s = Array(stride(from: 0, through: n - P, by: S))
            if s.last != n - P { s.append(n - P) }
            return s
        }
        let xs = starts(w), ys = starts(h)
        let nx = xs.count, ny = ys.count
        // central-difference gradients of the reference
        var gx = [Float](repeating: 0, count: w * h), gy = gx
        R.data.withUnsafeBufferPointer { rb in
            gx.withUnsafeMutableBufferPointer { gxb in
                gy.withUnsafeMutableBufferPointer { gyb in
                    let r = rb.baseAddress!, GX = gxb.baseAddress!, GY = gyb.baseAddress!
                    Parallel.bands(h) { rows in
                        for y in rows {
                            let ym = max(y - 1, 0), yp = min(y + 1, h - 1)
                            for x in 0..<w {
                                let xm = max(x - 1, 0), xp = min(x + 1, w - 1)
                                GX[y * w + x] = 0.5 * (r[y * w + xp] - r[y * w + xm])
                                GY[y * w + x] = 0.5 * (r[yp * w + x] - r[ym * w + x])
                            }
                        }
                    }
                }
            }
        }
        var pu = [Float](repeating: 0, count: nx * ny), pv = pu, ptau = pu, poff = pu
        R.data.withUnsafeBufferPointer { rb in
          W.data.withUnsafeBufferPointer { wb in
            gx.withUnsafeBufferPointer { gxb in
              gy.withUnsafeBufferPointer { gyb in
                U.withUnsafeBufferPointer { ub in
                  V.withUnsafeBufferPointer { vb in
                    tileU.withUnsafeBufferPointer { tub in
                      tileV.withUnsafeBufferPointer { tvb in
                        pu.withUnsafeMutableBufferPointer { pub in
                          pv.withUnsafeMutableBufferPointer { pvb in
                            ptau.withUnsafeMutableBufferPointer { ptb in
                              poff.withUnsafeMutableBufferPointer { pob in
                                let r = rb.baseAddress!, wp = wb.baseAddress!, GX = gxb.baseAddress!, GY = gyb.baseAddress!
                                let u0p = ub.baseAddress!, v0p = vb.baseAddress!, tu = tub.baseAddress!, tv = tvb.baseAddress!
                                let PU = pub.baseAddress!, PV = pvb.baseAddress!, PT = ptb.baseAddress!, PO = pob.baseAddress!
                                Parallel.bands(ny, minBand: 1) { prow in
                                    for j in prow {
                                        let py = ys[j]
                                        for i in 0..<nx {
                                            let px = xs[i]
                                            let c = (py + P / 2) * w + px + P / 2
                                            if !aliasData.isEmpty && aliasData[c] > o.aliasGuard {
                                                // aliased here: the tile answer stands
                                                PU[j * nx + i] = u0p[c]; PV[j * nx + i] = v0p[c]; PO[j * nx + i] = .nan
                                                PT[j * nx + i] = 2 * sigma
                                                continue
                                            }
                                            let res = searchPatch(r: r, wp: wp, GX: GX, GY: GY, w: w, h: h, px: px, py: py, P: P,
                                                                  start: u0p[c], v0p[c], tile: tu[c], tv[c],
                                                                  iterations: iterations, sigma: sigma, options: o, leash: leash)
                                            PU[j * nx + i] = res.u; PV[j * nx + i] = res.v; PT[j * nx + i] = res.tau
                                            PO[j * nx + i] = res.offset
                                        }
                                    }
                                }
                              }
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }

        // densification: each pixel takes the covering patches' flows, weighted by how well each
        // explains it (with a contrast-scaled floor, so near-ties average instead of flickering)
        func covers(_ starts: [Int], _ n: Int) -> [[Int32]] {
            var c = [[Int32]](repeating: [], count: n)
            for (k, s) in starts.enumerated() { for p in s..<(s + P) { c[p].append(Int32(k)) } }
            return c
        }
        let cx = covers(xs, w), cy = covers(ys, h)
        var NU = U, NV = V
        R.data.withUnsafeBufferPointer { rb in
          W.data.withUnsafeBufferPointer { wb in
            pu.withUnsafeBufferPointer { pub in
              pv.withUnsafeBufferPointer { pvb in
                ptau.withUnsafeBufferPointer { ptb in
                 poff.withUnsafeBufferPointer { pob in
                  NU.withUnsafeMutableBufferPointer { nub in
                    NV.withUnsafeMutableBufferPointer { nvb in
                        let r = rb.baseAddress!, wp = wb.baseAddress!, PU = pub.baseAddress!, PV = pvb.baseAddress!
                        let PT = ptb.baseAddress!, PO = pob.baseAddress!
                        let OU = nub.baseAddress!, OV = nvb.baseAddress!
                        Parallel.bands(h) { rows in
                            for y in rows {
                                let jy = cy[y]
                                for x in 0..<w {
                                    var su: Float = 0, sv: Float = 0, sw: Float = 0
                                    let rv = r[y * w + x]
                                    for j in jy {
                                        for i in cx[x] {
                                            let k = Int(j) * nx + Int(i)
                                            let u = PU[k], v = PV[k]
                                            let s = bilinear(wp, w, h, Float(x) + u, Float(y) + v)
                                            if s.isNaN { continue }
                                            let off = PO[k].isNaN ? 0 : PO[k]
                                            let wt = 1 / max(PT[k], abs(s - rv - off))
                                            su += wt * u; sv += wt * v; sw += wt
                                        }
                                    }
                                    if sw > 0 { OU[y * w + x] = su / sw; OV[y * w + x] = sv / sw }
                                }
                            }
                        }
                    }
                  }
                 }
                }
              }
            }
          }
        }
        U = NU; V = NV
    }

    /// Bilinear read at integer-centred coordinates (pixel x is at x); NaN outside or next to a hole.
    @inline(__always) static func bilinear(_ p: UnsafePointer<Float>, _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> Float {
        if !(x >= 0 && y >= 0 && x <= Float(w - 1) && y <= Float(h - 1)) { return .nan }
        let x0 = min(Int(x), w - 2), y0 = min(Int(y), h - 2)
        let ax = x - Float(x0), ay = y - Float(y0)
        let q = p + y0 * w + x0
        let a = q[0], b = q[1], c = q[w], d = q[w + 1]
        return (a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay
    }

    /// Flow from one level to the next finer one (twice the size, twice the displacement).
    static func upsample(_ U: [Float], _ V: [Float], from a: Plane, to b: Plane) -> ([Float], [Float]) {
        let pu = Plane(width: a.width, height: a.height, data: U), pv = Plane(width: a.width, height: a.height, data: V)
        var NU = [Float](repeating: 0, count: b.width * b.height), NV = NU
        NU.withUnsafeMutableBufferPointer { nub in
            NV.withUnsafeMutableBufferPointer { nvb in
                let OU = nub.baseAddress!, OV = nvb.baseAddress!
                Parallel.bands(b.height) { rows in
                    for y in rows {
                        for x in 0..<b.width {
                            // level pixel x covers finer pixels 2x and 2x+1
                            let qx = (Double(x) + 0.5) * 0.5, qy = (Double(y) + 0.5) * 0.5
                            OU[y * b.width + x] = 2 * pu.sampleClamped(qx, qy)
                            OV[y * b.width + x] = 2 * pv.sampleClamped(qx, qy)
                        }
                    }
                }
            }
        }
        return (NU, NV)
    }

    /// Per-pixel flow averaged into cells (no per-cell confidence: nothing downstream reads it).
    static func cells(_ U: [Float], _ V: [Float], width w: Int, height h: Int, cell: Int) -> FlowField {
        var f = FlowField.zero(proxyWidth: w, proxyHeight: h, tileSize: cell)
        f.confidence = []
        let gw = f.gridWidth
        for gy in 0..<f.gridHeight {
            for gx in 0..<gw {
                var su: Float = 0, sv: Float = 0, n: Float = 0
                for y in (gy * cell)..<min(h, (gy + 1) * cell) {
                    for x in (gx * cell)..<min(w, (gx + 1) * cell) {
                        su += U[y * w + x]; sv += V[y * w + x]; n += 1
                    }
                }
                if n > 0 { f.dx[gy * gw + gx] = su / n; f.dy[gy * gw + gx] = sv / n }
            }
        }
        return f
    }
}
