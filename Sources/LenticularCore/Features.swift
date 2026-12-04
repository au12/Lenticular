import Foundation

/// A keypoint with a 256-bit rotated-BRIEF descriptor (ORB-style).
public struct Keypoint: Sendable {
    public var x: Float      // continuous coordinates in the feature image
    public var y: Float
    public var score: Float
    public var angle: Float
}

public struct FeatureSet: Sendable {
    public var keypoints: [Keypoint]
    public var descriptors: [UInt64]   // 4 words per keypoint
    /// Factor from feature-image coordinates to proxy coordinates.
    public var scaleToProxy: Double
    public var count: Int { keypoints.count }
}

public struct FeatureMatch: Sendable {
    public var a: Int
    public var b: Int
    public var distance: Int
}

/// FAST corners + Harris ranking + intensity-centroid orientation + rotated BRIEF.
public enum Features {
    static let circle: [(Int, Int)] = [(0, -3), (1, -3), (2, -2), (3, -1), (3, 0), (3, 1), (2, 2), (1, 3),
                                       (0, 3), (-1, 3), (-2, 2), (-3, 1), (-3, 0), (-3, -1), (-2, -2), (-1, -3)]
    static let border = 18
    static let angleSteps = 32

    /// 256 point pairs, rotated into `angleSteps` orientations: [step][pair] = (x1, y1, x2, y2).
    static let patterns: [[(Int8, Int8, Int8, Int8)]] = {
        var rng = SplitMix64(seed: 0x1E_47_1C_0A)
        var base = [(Double, Double, Double, Double)]()
        func gauss() -> Double {
            // Box-Muller, clipped to radius 12
            while true {
                let u1 = max(1e-12, rng.nextDouble()), u2 = rng.nextDouble()
                let r = (-2 * log(u1)).squareRoot() * 5.2
                let v = r * cos(2 * .pi * u2)
                if abs(v) <= 12 { return v }
            }
        }
        while base.count < 256 {
            let p = (gauss(), gauss(), gauss(), gauss())
            if p.0 * p.0 + p.1 * p.1 > 144 || p.2 * p.2 + p.3 * p.3 > 144 { continue }
            if abs(p.0 - p.2) < 1 && abs(p.1 - p.3) < 1 { continue }
            base.append(p)
        }
        var out = [[(Int8, Int8, Int8, Int8)]]()
        for s in 0..<angleSteps {
            let a = Double(s) * 2 * .pi / Double(angleSteps)
            let c = cos(a), sn = sin(a)
            out.append(base.map { p in
                (Int8((c * p.0 - sn * p.1).rounded()), Int8((sn * p.0 + c * p.1).rounded()),
                 Int8((c * p.2 - sn * p.3).rounded()), Int8((sn * p.2 + c * p.3).rounded()))
            })
        }
        return out
    }()

    /// Builds the feature image from a proxy: downsampled so its long side is about `targetSize`,
    /// normalised to roughly 0...1.
    public static func featureImage(from proxy: Plane, targetSize: Int = 1600) -> (Plane, Double) {
        let longSide = max(proxy.width, proxy.height)
        let f = max(1, Int((Double(longSide) / Double(targetSize)).rounded()))
        var img = proxy.downsampled(by: f)
        let hi = max(1e-4, img.quantile(0.995))
        let inv = 1 / hi
        for i in 0..<img.data.count { img.data[i] = min(1.2, img.data[i] * inv) }
        return (img, Double(f))
    }

    /// Detects and describes up to `maxCount` well-spread keypoints.
    public static func detect(_ img: Plane, maxCount: Int = 2200, scaleToProxy: Double) -> FeatureSet {
        var threshold: Float = 0.035
        var corners: [Keypoint] = []
        for _ in 0..<4 {
            corners = fast(img, threshold: threshold)
            if corners.count >= maxCount * 2 || threshold < 0.008 { break }
            threshold *= 0.6
        }
        let harris = harrisScores(img, corners)
        for i in 0..<corners.count { corners[i].score = harris[i] }
        corners = spread(corners, width: img.width, height: img.height, maxCount: maxCount)
        let smooth = img.blurred(sigma: 1.6)
        var descriptors = [UInt64](repeating: 0, count: corners.count * 4)
        let cornerCount = corners.count
        corners.withUnsafeMutableBufferPointer { cb in
            let c = cb.baseAddress!
            Parallel.bands(cornerCount, minBand: 64) { range in
                for i in range { c[i].angle = orientation(img, c[i]) }
            }
        }
        let finalCorners = corners
        descriptors.withUnsafeMutableBufferPointer { dp in
            let d = dp.baseAddress!
            Parallel.bands(cornerCount, minBand: 64) { range in
                for i in range {
                    describe(smooth, finalCorners[i], into: d + i * 4)
                }
            }
        }
        return FeatureSet(keypoints: corners, descriptors: descriptors, scaleToProxy: scaleToProxy)
    }

    static func fast(_ img: Plane, threshold t: Float) -> [Keypoint] {
        let W = img.width, H = img.height
        guard W > 2 * border, H > 2 * border else { return [] }
        let offs = circle.map { $0.1 * W + $0.0 }
        var perBand = [[Keypoint]](repeating: [], count: Parallel.cores * 4)
        let rows = H - 2 * border
        let bandSize = max(8, (rows + perBand.count - 1) / perBand.count)
        let lock = NSLock()
        img.data.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            Parallel.each(perBand.count) { b in
                let y0 = border + b * bandSize
                let y1 = min(H - border, y0 + bandSize)
                guard y0 < y1 else { return }
                var local = [Keypoint]()
                var flags = [Int8](repeating: 0, count: 32)
                for y in y0..<y1 {
                    for x in border..<(W - border) {
                        let c = p + y * W + x
                        let v = c[0]
                        let hi = v + t, lo = v - t
                        // quick test on the four compass points
                        var nb = 0, nd = 0
                        for k in stride(from: 0, to: 16, by: 4) {
                            let q = c[offs[k]]
                            if q > hi { nb += 1 } else if q < lo { nd += 1 }
                        }
                        if nb < 2 && nd < 2 { continue }
                        for k in 0..<16 {
                            let q = c[offs[k]]
                            let f: Int8 = q > hi ? 1 : (q < lo ? -1 : 0)
                            flags[k] = f
                            flags[k + 16] = f
                        }
                        var run = 0, best = 0, last: Int8 = 0
                        for k in 0..<32 {
                            let f = flags[k]
                            if f != 0 && f == last { run += 1 } else { run = f != 0 ? 1 : 0 }
                            last = f
                            if run > best { best = run }
                        }
                        if best >= 9 {
                            local.append(Keypoint(x: Float(x) + 0.5, y: Float(y) + 0.5, score: 0, angle: 0))
                        }
                    }
                }
                lock.lock(); perBand[b] = local; lock.unlock()
            }
        }
        return perBand.flatMap { $0 }
    }

    static func harrisScores(_ img: Plane, _ kps: [Keypoint]) -> [Float] {
        var out = [Float](repeating: 0, count: kps.count)
        let W = img.width
        img.data.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            out.withUnsafeMutableBufferPointer { ob in
                let o = ob.baseAddress!
                Parallel.bands(kps.count, minBand: 128) { range in
                    for i in range {
                        let cx = Int(kps[i].x), cy = Int(kps[i].y)
                        var sxx: Float = 0, syy: Float = 0, sxy: Float = 0
                        for dy in -3...3 {
                            for dx in -3...3 {
                                let c = p + (cy + dy) * W + (cx + dx)
                                let gx = (c[1] - c[-1]) * 2 + (c[-W + 1] - c[-W - 1]) + (c[W + 1] - c[W - 1])
                                let gy = (c[W] - c[-W]) * 2 + (c[W - 1] - c[-W - 1]) + (c[W + 1] - c[-W + 1])
                                sxx += gx * gx; syy += gy * gy; sxy += gx * gy
                            }
                        }
                        let tr = sxx + syy
                        o[i] = sxx * syy - sxy * sxy - 0.04 * tr * tr
                    }
                }
            }
        }
        return out
    }

    /// Keeps the strongest corners per grid cell so matches cover the whole frame.
    static func spread(_ kps: [Keypoint], width: Int, height: Int, maxCount: Int) -> [Keypoint] {
        guard kps.count > maxCount else { return kps.filter { $0.score > 0 } }
        let gx = 24, gy = 16
        let perCell = max(2, maxCount / (gx * gy) * 2)
        var cells = [[Keypoint]](repeating: [], count: gx * gy)
        for k in kps where k.score > 0 {
            let cx = min(gx - 1, Int(k.x) * gx / width)
            let cy = min(gy - 1, Int(k.y) * gy / height)
            cells[cy * gx + cx].append(k)
        }
        var out = [Keypoint]()
        for c in cells {
            let top = c.sorted { $0.score > $1.score }.prefix(perCell)
            out.append(contentsOf: top)
        }
        if out.count > maxCount {
            out.sort { $0.score > $1.score }
            out = Array(out.prefix(maxCount))
        }
        return out
    }

    static func orientation(_ img: Plane, _ k: Keypoint) -> Float {
        let cx = Int(k.x), cy = Int(k.y)
        var m10: Float = 0, m01: Float = 0
        for dy in -14...14 {
            let span = Int((Double(14 * 14 - dy * dy)).squareRoot())
            for dx in -span...span {
                let v = img[cx + dx, cy + dy]
                m10 += Float(dx) * v
                m01 += Float(dy) * v
            }
        }
        return atan2(m01, m10)
    }

    static func describe(_ img: Plane, _ k: Keypoint, into d: UnsafeMutablePointer<UInt64>) {
        var a = Double(k.angle)
        if a < 0 { a += 2 * .pi }
        let step = Int((a / (2 * .pi) * Double(angleSteps)).rounded()) % angleSteps
        let pat = patterns[step]
        let cx = Int(k.x), cy = Int(k.y)
        let W = img.width
        img.data.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress! + cy * W + cx
            for w in 0..<4 {
                var word: UInt64 = 0
                for b in 0..<64 {
                    let q = pat[w * 64 + b]
                    let v1 = p[Int(q.1) * W + Int(q.0)]
                    let v2 = p[Int(q.3) * W + Int(q.2)]
                    if v1 < v2 { word |= (1 as UInt64) << UInt64(b) }
                }
                d[w] = word
            }
        }
    }

    /// Mutual nearest neighbours with Lowe's ratio test on Hamming distance.
    public static func match(_ a: FeatureSet, _ b: FeatureSet, ratio: Float = 0.82, maxDistance: Int = 70) -> [FeatureMatch] {
        let na = a.count, nb = b.count
        guard na > 0, nb > 0 else { return [] }
        var bestAB = [Int](repeating: -1, count: na)
        var distAB = [Int](repeating: 999, count: na)
        var bestBA = [Int](repeating: -1, count: nb)
        a.descriptors.withUnsafeBufferPointer { ap in
            b.descriptors.withUnsafeBufferPointer { bp in
                let A = ap.baseAddress!, B = bp.baseAddress!
                bestAB.withUnsafeMutableBufferPointer { bab in
                    distAB.withUnsafeMutableBufferPointer { dab in
                        Parallel.bands(na, minBand: 32) { range in
                            for i in range {
                                let x0 = A[i * 4], x1 = A[i * 4 + 1], x2 = A[i * 4 + 2], x3 = A[i * 4 + 3]
                                var best = 999, second = 999, bj = -1
                                for j in 0..<nb {
                                    let d = (x0 ^ B[j * 4]).nonzeroBitCount + (x1 ^ B[j * 4 + 1]).nonzeroBitCount
                                        + (x2 ^ B[j * 4 + 2]).nonzeroBitCount + (x3 ^ B[j * 4 + 3]).nonzeroBitCount
                                    if d < best { second = best; best = d; bj = j } else if d < second { second = d }
                                }
                                if best <= maxDistance && Float(best) < ratio * Float(second) {
                                    bab[i] = bj; dab[i] = best
                                }
                            }
                        }
                    }
                }
                bestBA.withUnsafeMutableBufferPointer { bba in
                    Parallel.bands(nb, minBand: 32) { range in
                        for j in range {
                            let y0 = B[j * 4], y1 = B[j * 4 + 1], y2 = B[j * 4 + 2], y3 = B[j * 4 + 3]
                            var best = 999, bi = -1
                            for i in 0..<na {
                                let d = (y0 ^ A[i * 4]).nonzeroBitCount + (y1 ^ A[i * 4 + 1]).nonzeroBitCount
                                    + (y2 ^ A[i * 4 + 2]).nonzeroBitCount + (y3 ^ A[i * 4 + 3]).nonzeroBitCount
                                if d < best { best = d; bi = i }
                            }
                            bba[j] = bi
                        }
                    }
                }
            }
        }
        var out = [FeatureMatch]()
        for i in 0..<na where bestAB[i] >= 0 && bestBA[bestAB[i]] == i {
            out.append(FeatureMatch(a: i, b: bestAB[i], distance: distAB[i]))
        }
        return out
    }
}

/// Small deterministic RNG (SplitMix64).
public struct SplitMix64: RandomNumberGenerator, Sendable {
    var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    public mutating func nextDouble() -> Double { Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0) }
    public mutating func gaussian() -> Double {
        let u1 = max(1e-12, nextDouble()), u2 = nextDouble()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}
