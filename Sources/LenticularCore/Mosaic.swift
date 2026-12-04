import Foundation

/// A 2×2 colour filter array pattern. colors[(y % 2) * 2 + (x % 2)]: 0 = red, 1 = green, 2 = blue.
public struct CFAPattern: Codable, Sendable, Equatable, CustomStringConvertible {
    public var colors: [UInt8]

    public init(colors: [UInt8]) {
        precondition(colors.count == 4)
        self.colors = colors
    }

    public static let rggb = CFAPattern(colors: [0, 1, 1, 2])
    public static let bggr = CFAPattern(colors: [2, 1, 1, 0])
    public static let grbg = CFAPattern(colors: [1, 0, 2, 1])
    public static let gbrg = CFAPattern(colors: [1, 2, 0, 1])

    @inlinable public func color(_ x: Int, _ y: Int) -> Int {
        Int(colors[(y & 1) * 2 + (x & 1)])
    }

    /// The pattern as seen from a crop starting at (dx, dy).
    public func shifted(dx: Int, dy: Int) -> CFAPattern {
        var c = [UInt8](repeating: 0, count: 4)
        for y in 0..<2 { for x in 0..<2 { c[y * 2 + x] = UInt8(color(x + dx, y + dy)) } }
        return CFAPattern(colors: c)
    }

    /// Index (0...3) within the quad of the red, first green, second green and blue samples.
    public var quadIndices: (r: Int, g1: Int, g2: Int, b: Int) {
        var r = 0, b = 3, g = [Int]()
        for i in 0..<4 {
            switch colors[i] {
            case 0: r = i
            case 2: b = i
            default: g.append(i)
            }
        }
        if g.count < 2 { g = [1, 2] }
        return (r, g[0], g[1], b)
    }

    public var isBayer: Bool { colors.filter { $0 == 1 }.count == 2 && colors.contains(0) && colors.contains(2) }

    public var description: String { colors.map { ["R", "G", "B"][Int(min($0, 2))] }.joined() }
}

/// A Bayer frame: black-subtracted, white-normalised sensor samples (0 = black, 1 = clip).
/// Kept as Float16; values may dip slightly below zero (noise), which keeps dark averages honest.
public struct Mosaic: Sendable {
    public let width: Int
    public let height: Int
    public var data: [Float16]
    public let cfa: CFAPattern

    public init(width: Int, height: Int, data: [Float16], cfa: CFAPattern) {
        precondition(data.count == width * height)
        self.width = width
        self.height = height
        self.data = data
        self.cfa = cfa
    }

    public init(width: Int, height: Int, cfa: CFAPattern) {
        self.width = width
        self.height = height
        self.data = [Float16](repeating: 0, count: width * height)
        self.cfa = cfa
    }

    @inlinable public func value(_ x: Int, _ y: Int) -> Float { Float(data[y * width + x]) }

    public var proxyWidth: Int { width / 2 }
    public var proxyHeight: Int { height / 2 }

    /// The proxy built from quads that start one raw pixel right and down (it samples the scene
    /// half a proxy pixel away). Where the scene is well sampled, it is the proxy shifted by half a
    /// pixel; where they disagree, the proxy carries aliases (or colour fringes) that move unlike the scene.
    public func shiftedProxy(whiteBalance wb: [Float], gain: Float = 1) -> Plane {
        let w = proxyWidth, h = proxyHeight
        var out = Plane(width: w, height: h)
        let wR = wb.count > 0 ? wb[0] : 1, wB = wb.count > 2 ? wb[2] : 1
        let norm = gain / (wR + 2 + wB)
        let W = width, H = height
        var weights = [Float](repeating: 1, count: 4)
        for k in 0..<4 {
            let c = cfa.color(1 + k % 2, 1 + k / 2)
            weights[k] = c == 0 ? wR : (c == 2 ? wB : 1)
        }
        data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                Parallel.bands(h) { rows in
                    for y in rows {
                        let y0 = min(2 * y + 1, H - 1), y1 = min(2 * y + 2, H - 1)
                        for x in 0..<w {
                            let x0 = min(2 * x + 1, W - 1), x1 = min(2 * x + 2, W - 1)
                            let v = (Float(s[y0 * W + x0]) * weights[0] + Float(s[y0 * W + x1]) * weights[1]
                                   + Float(s[y1 * W + x0]) * weights[2] + Float(s[y1 * W + x1]) * weights[3]) * norm
                            d[y * w + x] = v > 0 ? v.squareRoot() : 0
                        }
                    }
                }
            }
        }
        return out
    }

    /// Half-resolution grey image: one value per 2×2 quad, white-balanced and square-rooted.
    /// The square root roughly equalises shot noise, so thresholds work at every brightness.
    public func proxy(whiteBalance wb: [Float], gain: Float = 1) -> Plane {
        let w = proxyWidth, h = proxyHeight
        var out = Plane(width: w, height: h)
        let q = cfa.quadIndices
        let wR = wb.count > 0 ? wb[0] : 1, wB = wb.count > 2 ? wb[2] : 1
        // normalise so a neutral grey keeps its level
        let norm = gain / (wR + 2 + wB)
        let W = width
        let offs = [0, 1, W, W + 1]
        let oR = offs[q.r], oG1 = offs[q.g1], oG2 = offs[q.g2], oB = offs[q.b]
        data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                Parallel.bands(h) { rows in
                    for y in rows {
                        let base = s + 2 * y * W
                        for x in 0..<w {
                            let p = base + 2 * x
                            let v = (Float(p[oR]) * wR + Float(p[oG1]) + Float(p[oG2]) + Float(p[oB]) * wB) * norm
                            d[y * w + x] = v > 0 ? v.squareRoot() : 0
                        }
                    }
                }
            }
        }
        return out
    }

    /// Noise in the square-root domain, from the two greens of each quad (flat areas dominate the
    /// median, so edges barely matter). Returns the per-sample standard deviation.
    public func sqrtNoiseSigma() -> Float {
        let q = cfa.quadIndices
        let W = width
        let offs = [0, 1, W, W + 1]
        let oG1 = offs[q.g1], oG2 = offs[q.g2]
        var diffs = [Float]()
        let step = max(1, (proxyWidth * proxyHeight) / 150_000)
        diffs.reserveCapacity(150_000)
        var i = 0
        let total = proxyWidth * proxyHeight
        data.withUnsafeBufferPointer { src in
            let s = src.baseAddress!
            while i < total {
                let y = i / proxyWidth, x = i % proxyWidth
                let p = s + 2 * y * W + 2 * x
                let a = Float(p[oG1]), b = Float(p[oG2])
                if a > 0.002 && b > 0.002 && a < 0.9 && b < 0.9 {
                    diffs.append(abs(a.squareRoot() - b.squareRoot()))
                }
                i += step
            }
        }
        guard diffs.count > 100 else { return 0.004 }
        // |a - b| for two samples with std s: median = 0.6745 * sqrt(2) * s
        return max(1e-4, LinAlg.median(diffs) / (0.6745 * 2.0.squareRoot().float))
    }

    /// Linear luminance-ish mean of a quad (white-balanced), for exposure matching.
    @inlinable public func quadLinear(_ qx: Int, _ qy: Int, wb: (Float, Float)) -> Float {
        let q = cfa.quadIndices
        let base = 2 * qy * width + 2 * qx
        let offs = [0, 1, width, width + 1]
        let r = Float(data[base + offs[q.r]]) * wb.0
        let g = Float(data[base + offs[q.g1]]) + Float(data[base + offs[q.g2]])
        let b = Float(data[base + offs[q.b]]) * wb.1
        return (r + g + b) * 0.25
    }
}

extension Double {
    @inlinable var float: Float { Float(self) }
}
