import Foundation

/// Simple per-channel bilinear interpolation straight from the mosaic, at any position. Used for
/// the "before" side of comparisons and for previews, never for the merge itself.
public enum Demosaic {
    @inline(__always)
    static func channel(_ m: Mosaic, ox: Int, oy: Int, _ X: Double, _ Y: Double) -> Float {
        let u = (X - 0.5 - Double(ox)) / 2, v = (Y - 0.5 - Double(oy)) / 2
        let i0 = Int(floor(u)), j0 = Int(floor(v))
        let au = Float(u - Double(i0)), av = Float(v - Double(j0))
        let maxI = (m.width - 1 - ox) / 2, maxJ = (m.height - 1 - oy) / 2
        func s(_ i: Int, _ j: Int) -> Float {
            let ci = min(max(i, 0), maxI), cj = min(max(j, 0), maxJ)
            return Float(m.data[(2 * cj + oy) * m.width + 2 * ci + ox])
        }
        return (s(i0, j0) * (1 - au) + s(i0 + 1, j0) * au) * (1 - av) + (s(i0, j0 + 1) * (1 - au) + s(i0 + 1, j0 + 1) * au) * av
    }

    /// Camera RGB at raw coordinates (pixel centres at +0.5).
    public static func sample(_ m: Mosaic, _ X: Double, _ Y: Double) -> (Float, Float, Float) {
        let q = m.cfa.quadIndices
        let r = channel(m, ox: q.r & 1, oy: q.r >> 1, X, Y)
        let b = channel(m, ox: q.b & 1, oy: q.b >> 1, X, Y)
        let g = 0.5 * (channel(m, ox: q.g1 & 1, oy: q.g1 >> 1, X, Y) + channel(m, ox: q.g2 & 1, oy: q.g2 >> 1, X, Y))
        return (r, g, b)
    }

    /// `rect` of an image at `scale`× the mosaic (output pixel o covers raw (o + 0.5) / scale).
    public static func render(_ m: Mosaic, scale: Double, rect: PixelRect) -> RGBImage {
        var out = RGBImage(width: rect.width, height: rect.height)
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(rect.height) { rows in
                for y in rows {
                    let Y = (Double(y + rect.y) + 0.5) / scale
                    for x in 0..<rect.width {
                        let X = (Double(x + rect.x) + 0.5) / scale
                        let (r, g, b) = sample(m, X, Y)
                        let i = (y * rect.width + x) * 3
                        o[i] = r; o[i + 1] = g; o[i + 2] = b
                    }
                }
            }
        }
        return out
    }

    /// The whole mosaic at `longSide` pixels on its longer edge.
    public static func preview(_ m: Mosaic, longSide: Int) -> RGBImage {
        let s = Double(longSide) / Double(max(m.width, m.height))
        return render(m, scale: s, rect: PixelRect(x: 0, y: 0, width: max(1, Int(Double(m.width) * s)), height: max(1, Int(Double(m.height) * s))))
    }
}

extension RGBImage {
    /// Resampled to fit `longSide` (box filter when shrinking).
    public func fitted(longSide: Int) -> RGBImage {
        let f = max(1, Int(ceil(Double(max(width, height)) / Double(max(1, longSide)))))
        return f > 1 ? downsampled(by: f) : self
    }
}

/// False-colour suppression: a 3×3 median on the colour differences (R−G, B−G), the classic raw
/// converter pass. Real colour edges barely move at this resolution; moiré colour fringes in fine
/// repeating detail (fabric, feathers, distant brickwork) disappear.
public enum FalseColor {
    public static func suppress(_ img: inout RGBImage, passes: Int = 1) {
        let w = img.width, h = img.height
        guard w > 4, h > 4, passes > 0 else { return }
        for _ in 0..<passes {
            var rg = [Float](repeating: 0, count: w * h), bg = rg
            img.data.withUnsafeBufferPointer { src in
                let s = src.baseAddress!
                for i in 0..<(w * h) { rg[i] = s[i * 3] - s[i * 3 + 1]; bg[i] = s[i * 3 + 2] - s[i * 3 + 1] }
            }
            rg.withUnsafeBufferPointer { rgb in
                bg.withUnsafeBufferPointer { bgb in
                    img.data.withUnsafeMutableBufferPointer { out in
                        let R = rgb.baseAddress!, B = bgb.baseAddress!, o = out.baseAddress!
                        Parallel.bands(h - 2) { rows in
                            var a = [Float](repeating: 0, count: 9), b = a
                            for yy in rows {
                                let y = yy + 1
                                for x in 1..<(w - 1) {
                                    var k = 0
                                    for dy in -1...1 {
                                        let row = (y + dy) * w + x
                                        for dx in -1...1 { a[k] = R[row + dx]; b[k] = B[row + dx]; k += 1 }
                                    }
                                    let i = y * w + x
                                    let g = o[i * 3 + 1]
                                    o[i * 3] = g + median9(&a)
                                    o[i * 3 + 2] = g + median9(&b)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always) static func median9(_ v: inout [Float]) -> Float {
        // partial selection: the 5th smallest of nine
        for i in 0..<5 {
            var m = i
            for j in (i + 1)..<9 where v[j] < v[m] { m = j }
            if m != i { v.swapAt(i, m) }
        }
        return v[4]
    }
}
