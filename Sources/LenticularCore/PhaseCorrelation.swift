import Foundation

/// Whole-frame shift estimation by phase correlation. The fallback for scenes with too little
/// texture for keypoints (fog, sky, snow): it uses every pixel, not corners.
public enum PhaseCorrelation {
    /// In-place radix-2 FFT.
    static func fft(_ re: inout [Double], _ im: inout [Double], inverse: Bool) {
        let n = re.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var len = 2
        while len <= n {
            let ang = 2 * Double.pi / Double(len) * (inverse ? 1 : -1)
            let wr = cos(ang), wi = sin(ang)
            var i = 0
            while i < n {
                var cr = 1.0, ci = 0.0
                for k in 0..<(len / 2) {
                    let ur = re[i + k], ui = im[i + k]
                    let xr = re[i + k + len / 2], xi = im[i + k + len / 2]
                    let vr = xr * cr - xi * ci, vi = xr * ci + xi * cr
                    re[i + k] = ur + vr; im[i + k] = ui + vi
                    re[i + k + len / 2] = ur - vr; im[i + k + len / 2] = ui - vi
                    let ncr = cr * wr - ci * wi
                    ci = cr * wi + ci * wr
                    cr = ncr
                }
                i += len
            }
            len <<= 1
        }
        if inverse {
            let s = 1.0 / Double(n)
            for i in 0..<n { re[i] *= s; im[i] *= s }
        }
    }

    static func fft2(_ re: inout [Double], _ im: inout [Double], size n: Int, inverse: Bool) {
        var rr = [Double](repeating: 0, count: n), ri = [Double](repeating: 0, count: n)
        for y in 0..<n {
            for x in 0..<n { rr[x] = re[y * n + x]; ri[x] = im[y * n + x] }
            fft(&rr, &ri, inverse: inverse)
            for x in 0..<n { re[y * n + x] = rr[x]; im[y * n + x] = ri[x] }
        }
        for x in 0..<n {
            for y in 0..<n { rr[y] = re[y * n + x]; ri[y] = im[y * n + x] }
            fft(&rr, &ri, inverse: inverse)
            for y in 0..<n { re[y * n + x] = rr[y]; im[y * n + x] = ri[y] }
        }
    }

    /// Estimates the translation t with frame(x) ≈ reference(x - t)... i.e. reference point p
    /// appears at p + t in the frame. Both images must be the same size; works on a centred
    /// square window of side `size` (power of two). Returns the shift and a confidence (peak ratio).
    public static func shift(reference: Plane, frame: Plane, size: Int = 256) -> (Vec2, Double) {
        let n = size
        let scale = max(1, max(reference.width, reference.height) / (n * 2))
        let r = scale > 1 ? reference.downsampled(by: scale) : reference
        let f = scale > 1 ? frame.downsampled(by: scale) : frame
        let ox = max(0, (r.width - n) / 2), oy = max(0, (r.height - n) / 2)
        var ar = [Double](repeating: 0, count: n * n), ai = ar
        var br = ar, bi = ar
        // Hann window and mean removal
        var meanA = 0.0, meanB = 0.0
        for y in 0..<n { for x in 0..<n { meanA += Double(r.at(ox + x, oy + y)); meanB += Double(f.at(ox + x, oy + y)) } }
        meanA /= Double(n * n); meanB /= Double(n * n)
        for y in 0..<n {
            let wy = 0.5 - 0.5 * cos(2 * Double.pi * Double(y) / Double(n - 1))
            for x in 0..<n {
                let w = wy * (0.5 - 0.5 * cos(2 * Double.pi * Double(x) / Double(n - 1)))
                ar[y * n + x] = (Double(r.at(ox + x, oy + y)) - meanA) * w
                br[y * n + x] = (Double(f.at(ox + x, oy + y)) - meanB) * w
            }
        }
        fft2(&ar, &ai, size: n, inverse: false)
        fft2(&br, &bi, size: n, inverse: false)
        // normalised cross-power spectrum: B * conj(A)
        var cr = [Double](repeating: 0, count: n * n), ci = cr
        for k in 0..<(n * n) {
            let re = br[k] * ar[k] + bi[k] * ai[k]
            let im = bi[k] * ar[k] - br[k] * ai[k]
            let mag = max(1e-12, (re * re + im * im).squareRoot())
            cr[k] = re / mag; ci[k] = im / mag
        }
        fft2(&cr, &ci, size: n, inverse: true)
        var best = -Double.infinity, bx = 0, by = 0, sum = 0.0
        for y in 0..<n {
            for x in 0..<n {
                let v = cr[y * n + x]
                sum += abs(v)
                if v > best { best = v; bx = x; by = y }
            }
        }
        // sub-pixel peak by parabola fit
        func at(_ x: Int, _ y: Int) -> Double { cr[((y + n) % n) * n + ((x + n) % n)] }
        let dxp = at(bx + 1, by), dxm = at(bx - 1, by), dyp = at(bx, by + 1), dym = at(bx, by - 1)
        let sx = (dxm - dxp) / (2 * (dxm - 2 * best + dxp) - 1e-12)
        let sy = (dym - dyp) / (2 * (dym - 2 * best + dyp) - 1e-12)
        var tx = Double(bx) + (sx.isFinite ? max(-0.5, min(0.5, sx)) : 0)
        var ty = Double(by) + (sy.isFinite ? max(-0.5, min(0.5, sy)) : 0)
        if tx > Double(n / 2) { tx -= Double(n) }
        if ty > Double(n / 2) { ty -= Double(n) }
        let confidence = best / max(1e-12, sum / Double(n * n))
        return (Vec2(tx * Double(scale), ty * Double(scale)), confidence)
    }
}
