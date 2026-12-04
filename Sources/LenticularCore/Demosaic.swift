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
    /// Takes out colour that comes from sampling (moiré, speckles where the sparse red and blue
    /// samples ran out) and leaves luminance alone: a median of the colour differences (R−G, B−G)
    /// over the 3×3 neighbours of similar brightness. A plain median lets a thin line take the
    /// colour of whatever surrounds it (a pale spine over green turns green in spots); counting only
    /// neighbours of similar brightness keeps the line's own colour. At output scales of 1.5× and
    /// more a speckle spans more pixels, so a second pass follows.
    public static func suppress(_ img: inout RGBImage, scale: Double, wb: [Float] = [1, 1, 1]) {
        suppress(&img, passes: scale >= 1.5 ? 2 : 1, wb: wb)
    }

    public static func suppress(_ img: inout RGBImage, passes: Int = 1, wb: [Float] = [1, 1, 1]) {
        let w = img.width, h = img.height
        guard w > 4, h > 4, passes > 0 else { return }
        let wr = wb.count == 3 ? wb[0] : 1, wg = wb.count == 3 ? wb[1] : 1, wbb = wb.count == 3 ? wb[2] : 1
        let norm = 1 / (wr + 2 * wg + wbb)
        let n = w * h
        // luminance (white-balanced weights) doesn't change from pass to pass: it's what we keep
        var L = [Float](repeating: 0, count: n), rg = L, bg = L
        img.data.withUnsafeBufferPointer { src in
            L.withUnsafeMutableBufferPointer { lb in
                let s = src.baseAddress!, l = lb.baseAddress!
                Parallel.bands(h) { rows in
                    for i in (rows.lowerBound * w)..<(rows.upperBound * w) {
                        l[i] = (wr * s[i * 3] + 2 * wg * s[i * 3 + 1] + wbb * s[i * 3 + 2]) * norm
                    }
                }
            }
        }
        let noise = Plane(width: w, height: h, data: L).noiseSigma()
        for _ in 0..<passes {
            img.data.withUnsafeBufferPointer { src in
                rg.withUnsafeMutableBufferPointer { rb in
                    bg.withUnsafeMutableBufferPointer { bb in
                        let s = src.baseAddress!, r = rb.baseAddress!, b = bb.baseAddress!
                        Parallel.bands(h) { rows in
                            for i in (rows.lowerBound * w)..<(rows.upperBound * w) {
                                r[i] = s[i * 3] - s[i * 3 + 1]; b[i] = s[i * 3 + 2] - s[i * 3 + 1]
                            }
                        }
                    }
                }
            }
            L.withUnsafeBufferPointer { lb in
            rg.withUnsafeBufferPointer { rgb in
            bg.withUnsafeBufferPointer { bgb in
            img.data.withUnsafeMutableBufferPointer { out in
                let Lp = lb.baseAddress!, R = rgb.baseAddress!, B = bgb.baseAddress!, o = out.baseAddress!
                Parallel.bands(h) { rows in
                    var a = [Float](repeating: 0, count: 9), b = a
                    for y in rows {
                        let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
                        for x in 0..<w {
                            let i = y * w + x
                            let l0 = Lp[i]
                            let tol = 0.15 * max(l0, 0) + 3 * noise
                            var k = 0
                            let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
                            for yy in y0...y1 {
                                for xx in x0...x1 {
                                    let j = yy * w + xx
                                    if abs(Lp[j] - l0) <= tol { a[k] = R[j]; b[k] = B[j]; k += 1 }
                                }
                            }
                            if k < 3 { continue }     // a lone pixel of its own brightness: leave it
                            let cr = median(&a, k), cb = median(&b, k)
                            // new colour differences, same weighted luminance (keeping green instead
                            // would push green's detail into red and blue, which is where a plain
                            // median made ladders along thin lines)
                            let r0 = o[i * 3], g0 = o[i * 3 + 1], b0 = o[i * 3 + 2]
                            let g1 = g0 + (wr * (r0 - g0 - cr) + wbb * (b0 - g0 - cb)) * norm
                            o[i * 3] = g1 + cr
                            o[i * 3 + 1] = g1
                            o[i * 3 + 2] = g1 + cb
                        }
                    }
                }
            }
            }
            }
            }
        }
    }

    /// Median of the first `n` values (2 ≤ n ≤ 9), by partial selection sort.
    @inline(__always) static func median(_ v: inout [Float], _ n: Int) -> Float {
        let mid = n / 2
        for i in 0...mid {
            var m = i
            for j in (i + 1)..<n where v[j] < v[m] { m = j }
            if m != i { v.swapAt(i, m) }
        }
        return n % 2 == 1 ? v[mid] : 0.5 * (v[mid - 1] + v[mid])
    }
}
