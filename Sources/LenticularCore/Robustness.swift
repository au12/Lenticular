import Foundation

/// Local colour statistics per 2×2 quad, in the square-root domain (shot noise roughly constant).
/// Used to decide, pixel by pixel, whether a frame agrees with the reference.
public struct Guide: Sendable {
    public let width: Int
    public let height: Int
    public var y: [Float]
    public var cg: [Float]
    public var co: [Float]
    public var std: [Float]

    public init(mosaic m: Mosaic, gain: Float = 1) {
        width = m.proxyWidth
        height = m.proxyHeight
        let n = width * height
        var Y = [Float](repeating: 0, count: n), CG = Y, CO = Y, SD = Y
        let W = width, H = height
        Y.withUnsafeMutableBufferPointer { yb in
            CG.withUnsafeMutableBufferPointer { gb in
                CO.withUnsafeMutableBufferPointer { ob in
                    SD.withUnsafeMutableBufferPointer { sb in
                        let yp = yb.baseAddress!, gp = gb.baseAddress!, op = ob.baseAddress!, sp = sb.baseAddress!
                        Parallel.bands(H) { rows in
                            for qy in rows {
                                for qx in 0..<W {
                                    let s = Guide.stats(m, qx, qy, gain: gain)
                                    let i = qy * W + qx
                                    yp[i] = s.0; gp[i] = s.1; op[i] = s.2; sp[i] = s.3
                                }
                            }
                        }
                    }
                }
            }
        }
        y = Y; cg = CG; co = CO; std = SD
    }

    /// (Y, Cg, Co, std) over the 3×3 quads around (qx, qy), clamped at the edges.
    @inlinable public static func stats(_ m: Mosaic, _ qx: Int, _ qy: Int, gain: Float) -> (Float, Float, Float, Float) {
        let q = m.cfa.quadIndices
        let W = m.width
        let maxQX = m.proxyWidth - 1, maxQY = m.proxyHeight - 1
        var ar: Float = 0, ag: Float = 0, ab: Float = 0
        var m0r: Float = 0, m0g: Float = 0, m0b: Float = 0
        var m1r: Float = 0, m1g: Float = 0, m1b: Float = 0
        var within: Float = 0
        let offs = (0, 1, W, W + 1)
        func off(_ k: Int) -> Int { k == 0 ? offs.0 : (k == 1 ? offs.1 : (k == 2 ? offs.2 : offs.3)) }
        let oR = off(q.r), oG1 = off(q.g1), oG2 = off(q.g2), oB = off(q.b)
        return m.data.withUnsafeBufferPointer { buf -> (Float, Float, Float, Float) in
            let d = buf.baseAddress!
            for dy in -1...1 {
                let yy = min(max(qy + dy, 0), maxQY)
                let wy: Float = dy == 0 ? 0.5 : 0.25
                for dx in -1...1 {
                    let xx = min(max(qx + dx, 0), maxQX)
                    let p = d + 2 * yy * W + 2 * xx
                    let r = (max(0, Float(p[oR]) * gain)).squareRoot()
                    let g1 = (max(0, Float(p[oG1]) * gain)).squareRoot(), g2 = (max(0, Float(p[oG2]) * gain)).squareRoot()
                    let g = g1 + g2
                    let b = (max(0, Float(p[oB]) * gain)).squareRoot()
                    within += (g1 - g2) * (g1 - g2)
                    let w = wy * (dx == 0 ? 0.5 : 0.25)
                    ar += r * w; ag += g * w; ab += b * w
                    m0r += r; m0g += g; m0b += b
                    m1r += r * r; m1g += g * g; m1b += b * b
                }
            }
            m0r /= 9; m0g /= 9; m0b /= 9
            m1r /= 9; m1g /= 9; m1b /= 9
            let v = max(0, m1r - m0r * m0r) + max(0, m1g - m0g * m0g) + max(0, m1b - m0b * m0b)
            // Detail finer than a quad (where aliasing lives) shows as the two greens disagreeing;
            // counting it keeps fine texture from looking like motion.
            let sd = (v / 9 + within / 9).squareRoot()
            // YCoCg of the weighted average
            let Y = 0.25 * (ar + ag + ab)
            let Cg = 0.25 * (ag - ar - ab)
            let Co = 0.5 * (ar - ab)
            return (Y, Cg, Co, sd)
        }
    }
}

public struct RobustnessParameters: Codable, Sendable {
    /// Scales the colour differences before the decision (higher rejects more).
    public var multiplier: Float = 1.0
    public var minFilter: Int = 2           // half size of the min filter (2 => 5×5)
    /// R = clamp(s · exp(-d²/σ²) - t, 0, 1). `lenient` applies where the local motion is smooth
    /// (aliasing and tiny misregistration are expected there and carry the super-resolution signal),
    /// `strict` where the motion field breaks up (something moved).
    public var lenient: Float = 12
    public var strict: Float = 2
    public var threshold: Float = 0.12
    /// Flow variation (proxy pixels) between neighbouring tiles that marks local motion.
    public var motionThreshold: Float = 0.8
    /// Smooth differences — light that changed during the burst, an overcast sky drifting, the sky
    /// in calm water — are averaged rather than rejected: rejecting them patch by patch leaves a
    /// patchwork of slightly different levels that shows as blotches and bands once the picture is
    /// edited. The part of a difference that is smooth over `smoothRadius` proxy pixels is
    /// forgiven up to `smoothTolerance` of the level (square-root domain, so about twice that in
    /// light), fading out by twice that; larger smooth differences (something moved) count in full.
    public var smoothRadius: Int = 8
    public var smoothTolerance: Float = 0.035
    /// The strict model applies where the flow breaks up *and* the reference has texture: in flat
    /// areas the flow has nothing to measure, and its wandering means nothing.
    /// (Local variance over the noise floor: strict from `strictTextureLow`, fully by `strictTextureHigh`.)
    public var strictTextureLow: Float = 2
    public var strictTextureHigh: Float = 6
    /// Rejected areas fade back in over this many proxy pixels beyond the min filter's spread,
    /// instead of ending in hard squares.
    public var feather: Int = 2
    public init() {}
}

/// Per-pixel trust in a frame: 1 where it agrees with the reference, falling to 0 where it shows
/// motion, occlusion or misalignment.
public enum Robustness {
    /// Robustness of one frame, on the reference's proxy grid, as 0...255.
    public static func map(reference: Guide, frame: Mosaic, H: Mat3, flow: FlowField, gain: Float, localGain: GainField? = nil,
                           noiseSigma: Float, parameters p: RobustnessParameters = RobustnessParameters()) -> [UInt8] {
        let W = reference.width, Hh = reference.height
        let n = W * Hh
        let fg = Guide(mosaic: frame, gain: gain)
        let fw = fg.width, fh = fg.height
        let h = H.m
        let s2 = noiseSigma * noiseSigma
        // noise variance of each guide channel's difference (two independent 3×3 weighted means)
        let nvY = 0.0704 * s2, nvCg = 0.0704 * s2, nvCo = 0.1406 * s2
        let floorVar = 2.4 * s2                     // the guide's local variance from noise alone
        // local motion: how much the flow changes between neighbouring tiles
        let gw = flow.gridWidth, gh = flow.gridHeight
        var irregular = [Bool](repeating: false, count: gw * gh)
        let reach = max(1, 16 / flow.tileSize)          // compare cells about 16 proxy pixels apart
        for ty in 0..<gh {
            for tx in 0..<gw {
                let i = ty * gw + tx
                var m: Float = 0
                for oy in -1...1 {
                    for ox in -1...1 {
                        let xx = tx + ox * reach, yy = ty + oy * reach
                        if xx < 0 || yy < 0 || xx >= gw || yy >= gh { continue }
                        let j = yy * gw + xx
                        m = max(m, abs(flow.dx[j] - flow.dx[i]) + abs(flow.dy[j] - flow.dy[i]))
                    }
                }
                irregular[i] = m > p.motionThreshold
            }
        }
        let ts = flow.tileSize
        // 1. the frame's colour statistics where it sees each reference quad, minus the reference's
        var dY = Plane(width: W, height: Hh, value: .nan), dG = dY, dO = dY
        dY.data.withUnsafeMutableBufferPointer { yb in
            dG.data.withUnsafeMutableBufferPointer { gb in
                dO.data.withUnsafeMutableBufferPointer { ob in
                    let py = yb.baseAddress!, pg = gb.baseAddress!, po = ob.baseAddress!
                    Parallel.bands(Hh) { rows in
                        for y in rows {
                            for x in 0..<W {
                                let px = Double(x) + 0.5, pyy = Double(y) + 0.5
                                let d = flow.displacement(px, pyy)
                                let ax = px + d.x, ay = pyy + d.y
                                let w = h[6] * ax + h[7] * ay + h[8]
                                let qx = (h[0] * ax + h[1] * ay + h[2]) / w - 0.5
                                let qy = (h[3] * ax + h[4] * ay + h[5]) / w - 0.5
                                if qx < 0 || qy < 0 || qx > Double(fw - 1) || qy > Double(fh - 1) { continue }
                                // bilinear read of the frame's statistics at the exact matching position
                                let x0 = min(Int(qx), fw - 2), y0 = min(Int(qy), fh - 2)
                                let fx = Float(qx - Double(x0)), fy = Float(qy - Double(y0))
                                let j00 = y0 * fw + x0, j10 = j00 + 1, j01 = j00 + fw, j11 = j01 + 1
                                let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy
                                // the guide is square-rooted, so a brightness factor enters as its root
                                let lg = localGain.map { $0.value(px, pyy).squareRoot() } ?? 1
                                let fY = (fg.y[j00] * w00 + fg.y[j10] * w10 + fg.y[j01] * w01 + fg.y[j11] * w11) * lg
                                let fCg = (fg.cg[j00] * w00 + fg.cg[j10] * w10 + fg.cg[j01] * w01 + fg.cg[j11] * w11) * lg
                                let fCo = (fg.co[j00] * w00 + fg.co[j10] * w10 + fg.co[j01] * w01 + fg.co[j11] * w11) * lg
                                let i = y * W + x
                                py[i] = reference.y[i] - fY; pg[i] = reference.cg[i] - fCg; po[i] = reference.co[i] - fCo
                            }
                        }
                    }
                }
            }
        }
        // 2. the smooth part of the difference
        let r = p.smoothRadius
        let sY = r > 0 ? MotionAnalysis.boxMean(dY, radius: r) : nil
        let sG = r > 0 ? MotionAnalysis.boxMean(dG, radius: r) : nil
        let sO = r > 0 ? MotionAnalysis.boxMean(dO, radius: r) : nil
        // 3. the decision
        var raw = [Float](repeating: 0, count: n)
        raw.withUnsafeMutableBufferPointer { rb in
            let out = rb.baseAddress!
            Parallel.bands(Hh) { rows in
                for y in rows {
                    for x in 0..<W {
                        let i = y * W + x
                        var a = dY.data[i], b = dG.data[i], c = dO.data[i]
                        if a.isNaN { out[i] = 0; continue }
                        if let sY, let sG, let sO {
                            // forgive what is smooth and small next to the level
                            let tol = max(1e-6, p.smoothTolerance * max(0, reference.y[i]))
                            @inline(__always) func forgive(_ v: Float, _ lo: Float) -> Float {
                                if lo.isNaN { return v }
                                let g = min(1, max(0, 2 - abs(lo) / tol))
                                return v - g * lo
                            }
                            a = forgive(a, sY.data[i]); b = forgive(b, sG.data[i]); c = forgive(c, sO.data[i])
                        }
                        var eY = a * a, eG = b * b, eO = c * c
                        // Wiener shrinkage: differences the size of the noise count for little
                        eY *= eY / max(eY + nvY, 1e-30)
                        eG *= eG / max(eG + nvCg, 1e-30)
                        eO *= eO / max(eO + nvCo, 1e-30)
                        let sd = reference.std[i]
                        let ratio = (eY + eG + eO) * p.multiplier / max(sd * sd + floorVar, 1e-30)
                        let tx = min(gw - 1, x / ts), ty = min(gh - 1, y / ts)
                        var sc = p.lenient
                        if irregular[ty * gw + tx] {
                            let texture = sd * sd / max(floorVar, 1e-30)
                            var t = min(1, max(0, (texture - p.strictTextureLow) / max(1e-3, p.strictTextureHigh - p.strictTextureLow)))
                            t = t * t * (3 - 2 * t)
                            sc = p.lenient + (p.strict - p.lenient) * t
                        }
                        out[i] = max(0, min(1, sc * exp(-ratio) - p.threshold))
                    }
                }
            }
        }
        return quantize(spread(raw, width: W, height: Hh, minRadius: p.minFilter, feather: p.feather))
    }

    /// A min filter spreads every rejection a little (`minRadius`), so partly moving pixels never
    /// leak through; it reaches `feather` further, and a box blur that wide lets the rejection fade
    /// out over that margin instead of ending in a hard square.
    public static func spread(_ raw: [Float], width W: Int, height Hh: Int, minRadius: Int, feather f: Int) -> [Float] {
        guard minRadius > 0 else { return raw }
        let k = minRadius + max(0, f)
        var tmp = raw, out = raw
        raw.withUnsafeBufferPointer { rb in
            tmp.withUnsafeMutableBufferPointer { tb in
                let r = rb.baseAddress!, t = tb.baseAddress!
                Parallel.bands(Hh) { rows in
                    for y in rows {
                        for x in 0..<W {
                            var m: Float = 1
                            for xx in max(0, x - k)...min(W - 1, x + k) { m = min(m, r[y * W + xx]) }
                            t[y * W + x] = m
                        }
                    }
                }
            }
        }
        tmp.withUnsafeBufferPointer { tb in
            out.withUnsafeMutableBufferPointer { ob in
                let t = tb.baseAddress!, o = ob.baseAddress!
                Parallel.bands(Hh) { rows in
                    for y in rows {
                        for x in 0..<W {
                            var m: Float = 1
                            for yy in max(0, y - k)...min(Hh - 1, y + k) { m = min(m, t[yy * W + x]) }
                            o[y * W + x] = m
                        }
                    }
                }
            }
        }
        guard f > 0 else { return out }
        return MotionAnalysis.boxMean(Plane(width: W, height: Hh, data: out), radius: f).data
    }

    static func quantize(_ v: [Float]) -> [UInt8] {
        v.map { $0.isNaN ? 0 : UInt8(max(0, min(255, ($0 * 255).rounded()))) }
    }
}

public struct KernelParameters: Codable, Sendable, Equatable {
    public var sigmaDetail: Float
    public var kDenoise: Float
    public var dTh: Float
    public var dTr: Float
    public var kStretch: Float
    public var kShrink: Float

    public init(sigmaDetail: Float, kDenoise: Float, dTh: Float, dTr: Float, kStretch: Float, kShrink: Float) {
        self.sigmaDetail = sigmaDetail
        self.kDenoise = kDenoise
        self.dTh = dTh
        self.dTr = dTr
        self.kStretch = kStretch
        self.kShrink = kShrink
    }

    /// Parameters that follow the burst's signal-to-noise ratio (from the reference implementation's
    /// tuning: wider, smoother kernels in noisy bursts, finer ones in clean bursts).
    public static func forSNR(_ snr: Float) -> KernelParameters {
        func interp(_ knots: [(Float, Float)]) -> Float {
            if snr <= knots.first!.0 { return knots.first!.1 }
            if snr >= knots.last!.0 { return knots.last!.1 }
            for i in 1..<knots.count where snr <= knots[i].0 {
                let (x0, y0) = knots[i - 1], (x1, y1) = knots[i]
                return y0 + (y1 - y0) * (snr - x0) / (x1 - x0)
            }
            return knots.last!.1
        }
        return KernelParameters(
            sigmaDetail: interp([(8, 0.33), (16, 0.25)]),
            kDenoise: interp([(6, 5.0), (12, 4.0), (30, 3.0)]),
            dTh: interp([(1, 0.01), (4, 0.002), (14, 0.001), (30, 0.001)]),
            dTr: interp([(1, 0.02), (3, 0.015), (12, 0.009), (30, 0.006)]),
            kStretch: 4.0,
            kShrink: 2.2)
    }
}

/// The merge kernel's shape per quad: a 2×2 precision (inverse covariance) matrix in raw-pixel units.
/// Narrow across edges, long along them, wide and smooth in flat areas.
public struct PrecisionMap: Sendable {
    public let width: Int
    public let height: Int
    public var xx: [Float]
    public var yy: [Float]
    public var xy: [Float]

    public init(reference m: Mosaic, parameters k: KernelParameters, noiseSigma: Float) {
        width = m.proxyWidth
        height = m.proxyHeight
        let n = width * height
        var XX = [Float](repeating: 0, count: n), YY = XX, XY = XX
        let invShrink = k.kShrink / k.sigmaDetail
        let invStretch = 1 / (k.kStretch * k.sigmaDetail)
        let invBase = 1 / k.sigmaDetail
        let invBlur = 1 / (k.sigmaDetail * k.kDenoise)
        let gradClip = k.dTh
        let transition = 1 / k.dTr
        let varNoise = noiseSigma * noiseSigma * 0.5
        let W = width, Hh = height
        let q = m.cfa.quadIndices
        let MW = m.width
        let offs = [0, 1, MW, MW + 1]
        let oR = offs[q.r], oG1 = offs[q.g1], oG2 = offs[q.g2], oB = offs[q.b]
        m.data.withUnsafeBufferPointer { buf in
            let d = buf.baseAddress!
            XX.withUnsafeMutableBufferPointer { xb in
                YY.withUnsafeMutableBufferPointer { yb in
                    XY.withUnsafeMutableBufferPointer { cb in
                        let px = xb.baseAddress!, py = yb.baseAddress!, pc = cb.baseAddress!
                        Parallel.bands(Hh) { rows in
                            var luma = [Float](repeating: 0, count: 9)
                            for qy in rows {
                                for qx in 0..<W {
                                    var greenDiff: Float = 0
                                    for dy in -1...1 {
                                        let yy = min(max(qy + dy, 0), Hh - 1)
                                        for dx in -1...1 {
                                            let xx = min(max(qx + dx, 0), W - 1)
                                            let p = d + 2 * yy * MW + 2 * xx
                                            let r = max(0, Float(p[oR])).squareRoot()
                                            let g1 = max(0, Float(p[oG1])).squareRoot()
                                            let g2 = max(0, Float(p[oG2])).squareRoot()
                                            let b = max(0, Float(p[oB])).squareRoot()
                                            luma[(dy + 1) * 3 + dx + 1] = 0.25 * (r + g1 + g2 + b)
                                            let w: Float = (dx == 0 ? 2 : 1) * (dy == 0 ? 2 : 1) / 16
                                            greenDiff += abs(g1 - g2) * w
                                        }
                                    }
                                    var tne: Float = 0, tse: Float = 0, tnese: Float = 0
                                    for y in 0...1 {
                                        for x in 0...1 {
                                            let gne = luma[y * 3 + x + 1] - luma[(y + 1) * 3 + x]
                                            let gse = luma[(y + 1) * 3 + x + 1] - luma[y * 3 + x]
                                            tne += gne * gne; tse += gse * gse; tnese += gse * gne
                                        }
                                    }
                                    tne /= 8; tse /= 8; tnese /= 8
                                    // rotate the diagonal tensor to x/y axes
                                    let trace0 = tne + tse
                                    let txx = 0.5 * trace0 + tnese
                                    let tyy = 0.5 * trace0 - tnese
                                    let txy = 0.5 * (tse - tne)
                                    let trace = txx + tyy
                                    let delta = txx - tyy
                                    let gap = (delta * delta + 4 * txy * txy).squareRoot()
                                    var l1 = max(0, 0.5 * (trace + gap))
                                    let l2 = max(0, 0.5 * (trace - gap))
                                    var e1x: Float = 1, e1y: Float = 0
                                    if gap > 0 {
                                        var vx: Float, vy: Float
                                        if delta >= 0 { vx = gap + delta; vy = 2 * txy } else { vx = 2 * txy; vy = gap - delta }
                                        let len = max((vx * vx + vy * vy).squareRoot(), 1e-20)
                                        vx /= len; vy /= len
                                        e1x = vx; e1y = vy
                                    }
                                    let e2x = -e1y, e2y = e1x
                                    let s1 = l1.squareRoot(), s2 = l2.squareRoot()
                                    let coherence = (s1 - s2) / (s1 + s2 + 1e-6)
                                    if l1 > 0 { l1 *= l1 / (l1 + varNoise) }
                                    var strength = l1.squareRoot()
                                    var gd = greenDiff
                                    if gd > 0 { gd *= gd / (gd + varNoise) }
                                    strength = max(strength, gd)
                                    let tBlur = min(max(1 - transition * (strength - gradClip), 0), 1)
                                    let tShrink = min(coherence, 5 * strength)
                                    let a1 = invBase + (invShrink - invBase) * tShrink
                                    let a2 = invBase + (invStretch - invBase) * coherence
                                    let k1 = a1 + (invBlur - a1) * tBlur
                                    let k2 = a2 + (invBlur - a2) * tBlur
                                    let i = qy * W + qx
                                    px[i] = k1 * k1 * e1x * e1x + k2 * k2 * e2x * e2x
                                    py[i] = k1 * k1 * e1y * e1y + k2 * k2 * e2y * e2y
                                    pc[i] = k1 * k1 * e1x * e1y + k2 * k2 * e2x * e2y
                                }
                            }
                        }
                    }
                }
            }
        }
        xx = XX; yy = YY; xy = XY
    }

    public init(width: Int, height: Int, isotropic sigma: Float) {
        self.width = width
        self.height = height
        let p = 1 / (sigma * sigma)
        xx = [Float](repeating: p, count: width * height)
        yy = xx
        xy = [Float](repeating: 0, count: width * height)
    }
}
