import Dispatch
import Foundation

/// Runs `body` over `count` items split into bands, on all cores.
public enum Parallel {
    public static var cores: Int { max(1, ProcessInfo.processInfo.activeProcessorCount) }

    /// Calls `body(range)` for contiguous ranges covering 0..<count.
    public static func bands(_ count: Int, minBand: Int = 8, _ body: (Range<Int>) -> Void) {
        guard count > 0 else { return }
        let bandsWanted = min(count, cores * 4)
        let size = max(minBand, (count + bandsWanted - 1) / bandsWanted)
        let n = (count + size - 1) / size
        if n <= 1 { body(0..<count); return }
        DispatchQueue.concurrentPerform(iterations: n) { b in
            let lo = b * size
            let hi = min(count, lo + size)
            if lo < hi { body(lo..<hi) }
        }
    }

    /// Calls `body(i)` for every i in 0..<count, in parallel.
    public static func each(_ count: Int, _ body: (Int) -> Void) {
        guard count > 0 else { return }
        if count == 1 { body(0); return }
        DispatchQueue.concurrentPerform(iterations: count, execute: body)
    }
}

/// A single-channel float image.
public struct Plane: Sendable {
    public let width: Int
    public let height: Int
    public var data: [Float]

    public init(width: Int, height: Int, value: Float = 0) {
        self.width = max(0, width)
        self.height = max(0, height)
        self.data = [Float](repeating: value, count: self.width * self.height)
    }

    public init(width: Int, height: Int, data: [Float]) {
        precondition(data.count == width * height)
        self.width = width
        self.height = height
        self.data = data
    }

    @inlinable public subscript(x: Int, y: Int) -> Float {
        get { data[y * width + x] }
        set { data[y * width + x] = newValue }
    }

    /// Clamped pixel read.
    @inlinable public func at(_ x: Int, _ y: Int) -> Float {
        let cx = min(max(x, 0), width - 1), cy = min(max(y, 0), height - 1)
        return data[cy * width + cx]
    }

    /// Bilinear sample at continuous coordinates (pixel centres at +0.5). Returns nil outside.
    @inlinable public func sample(_ x: Double, _ y: Double) -> Float? {
        let fx = x - 0.5, fy = y - 0.5
        if fx < -0.5 || fy < -0.5 || fx > Double(width) - 0.5 || fy > Double(height) - 0.5 { return nil }
        let x0 = Int(floor(fx)), y0 = Int(floor(fy))
        let ax = Float(fx - Double(x0)), ay = Float(fy - Double(y0))
        let a = at(x0, y0), b = at(x0 + 1, y0), c = at(x0, y0 + 1), d = at(x0 + 1, y0 + 1)
        return (a * (1 - ax) + b * ax) * (1 - ay) + (c * (1 - ax) + d * ax) * ay
    }

    /// Bilinear sample with edge clamping (never nil).
    @inlinable public func sampleClamped(_ x: Double, _ y: Double) -> Float {
        let fx = min(max(x - 0.5, 0), Double(width - 1)), fy = min(max(y - 0.5, 0), Double(height - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let ax = Float(fx - Double(x0)), ay = Float(fy - Double(y0))
        let a = at(x0, y0), b = at(x0 + 1, y0), c = at(x0, y0 + 1), d = at(x0 + 1, y0 + 1)
        return (a * (1 - ax) + b * ax) * (1 - ay) + (c * (1 - ax) + d * ax) * ay
    }

    /// Per-pixel noise standard deviation, from the finest diagonal wavelet detail (median absolute
    /// deviation; texture barely moves the median).
    public func noiseSigma(maxSamples: Int = 250_000) -> Float {
        let bw = width / 2, bh = height / 2
        guard bw > 4, bh > 4 else { return 0 }
        let step = max(1, (bw * bh) / maxSamples)
        var v = [Float]()
        v.reserveCapacity(min(bw * bh, maxSamples) + 1)
        var i = 0
        while i < bw * bh {
            let x = 2 * (i % bw), y = 2 * (i / bw)
            let a = data[y * width + x], b = data[y * width + x + 1]
            let c = data[(y + 1) * width + x], d = data[(y + 1) * width + x + 1]
            let hh = (a - b - c + d) * 0.5
            if !hh.isNaN { v.append(abs(hh)) }
            i += step
        }
        guard v.count > 50 else { return 0 }
        return LinAlg.median(v) / 0.6745
    }

    /// 2×2 box downsample.
    public func downsampled2() -> Plane {
        let w = width / 2, h = height / 2
        var out = Plane(width: w, height: h)
        data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                let W = width
                Parallel.bands(h) { rows in
                    for y in rows {
                        let r0 = s + (2 * y) * W, r1 = s + (2 * y + 1) * W
                        let o = d + y * w
                        for x in 0..<w {
                            o[x] = 0.25 * (r0[2 * x] + r0[2 * x + 1] + r1[2 * x] + r1[2 * x + 1])
                        }
                    }
                }
            }
        }
        return out
    }

    /// Downsample by an integer factor (box filter).
    public func downsampled(by f: Int) -> Plane {
        guard f > 1 else { return self }
        let w = width / f, h = height / f
        var out = Plane(width: w, height: h)
        let inv = 1.0 / Float(f * f)
        data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                let W = width
                Parallel.bands(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var acc: Float = 0
                            for dy in 0..<f {
                                let row = s + (y * f + dy) * W + x * f
                                for dx in 0..<f { acc += row[dx] }
                            }
                            d[y * w + x] = acc * inv
                        }
                    }
                }
            }
        }
        return out
    }

    /// Separable Gaussian blur.
    public func blurred(sigma: Float) -> Plane {
        guard sigma > 0.05, width > 0, height > 0 else { return self }
        let r = max(1, Int(ceil(sigma * 3)))
        var k = [Float](repeating: 0, count: 2 * r + 1)
        var sum: Float = 0
        for i in -r...r { let v = exp(-Float(i * i) / (2 * sigma * sigma)); k[i + r] = v; sum += v }
        for i in 0..<k.count { k[i] /= sum }
        var tmp = Plane(width: width, height: height)
        var out = Plane(width: width, height: height)
        let W = width, H = height
        data.withUnsafeBufferPointer { src in
            tmp.data.withUnsafeMutableBufferPointer { t in
                let s = src.baseAddress!, tp = t.baseAddress!
                Parallel.bands(H) { rows in
                    for y in rows {
                        let row = s + y * W
                        for x in 0..<W {
                            var acc: Float = 0
                            for i in -r...r {
                                let xx = min(max(x + i, 0), W - 1)
                                acc += row[xx] * k[i + r]
                            }
                            tp[y * W + x] = acc
                        }
                    }
                }
            }
        }
        tmp.data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { o in
                let s = src.baseAddress!, op = o.baseAddress!
                Parallel.bands(H) { rows in
                    for y in rows {
                        for x in 0..<W {
                            var acc: Float = 0
                            for i in -r...r {
                                let yy = min(max(y + i, 0), H - 1)
                                acc += s[yy * W + x] * k[i + r]
                            }
                            op[y * W + x] = acc
                        }
                    }
                }
            }
        }
        return out
    }

    /// Resample to a new size (bilinear).
    public func resized(width w: Int, height h: Int) -> Plane {
        var out = Plane(width: w, height: h)
        let sx = Double(width) / Double(w), sy = Double(height) / Double(h)
        out.data.withUnsafeMutableBufferPointer { o in
            let op = o.baseAddress!
            Parallel.bands(h) { rows in
                for y in rows {
                    for x in 0..<w {
                        op[y * w + x] = self.sampleClamped((Double(x) + 0.5) * sx, (Double(y) + 0.5) * sy)
                    }
                }
            }
        }
        return out
    }

    /// Value at the given quantile (0...1), estimated from a subsample.
    public func quantile(_ q: Double, maxSamples: Int = 200_000) -> Float {
        guard !data.isEmpty else { return 0 }
        let step = max(1, data.count / maxSamples)
        var s = [Float]()
        s.reserveCapacity(data.count / step + 1)
        var i = 0
        while i < data.count { if data[i].isFinite { s.append(data[i]) }; i += step }
        return LinAlg.quantile(s, q)
    }
}

/// Three float planes, interleaved RGB, in camera colour (linear). The merge's output.
public struct RGBImage: Sendable {
    public let width: Int
    public let height: Int
    public var data: [Float]     // interleaved r, g, b

    public init(width: Int, height: Int, value: Float = 0) {
        self.width = width
        self.height = height
        self.data = [Float](repeating: value, count: width * height * 3)
    }

    public init(width: Int, height: Int, data: [Float]) {
        precondition(data.count == width * height * 3)
        self.width = width
        self.height = height
        self.data = data
    }

    @inlinable public func pixel(_ x: Int, _ y: Int) -> (Float, Float, Float) {
        let i = (y * width + x) * 3
        return (data[i], data[i + 1], data[i + 2])
    }

    /// A box-filtered smaller copy (for previews).
    public func downsampled(by f: Int) -> RGBImage {
        guard f > 1 else { return self }
        let w = max(1, width / f), h = max(1, height / f)
        var out = RGBImage(width: w, height: h)
        let inv = 1.0 / Float(f * f)
        let W = width
        data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                Parallel.bands(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            var r: Float = 0, g: Float = 0, b: Float = 0
                            for dy in 0..<f {
                                let row = s + ((y * f + dy) * W + x * f) * 3
                                for dx in 0..<f { r += row[dx * 3]; g += row[dx * 3 + 1]; b += row[dx * 3 + 2] }
                            }
                            let o = (y * w + x) * 3
                            d[o] = r * inv; d[o + 1] = g * inv; d[o + 2] = b * inv
                        }
                    }
                }
            }
        }
        return out
    }

    /// Crops to a rectangle (clamped).
    public func cropped(_ r: PixelRect) -> RGBImage {
        let x0 = max(0, r.x), y0 = max(0, r.y)
        let x1 = min(width, r.maxX), y1 = min(height, r.maxY)
        let w = max(0, x1 - x0), h = max(0, y1 - y0)
        var out = RGBImage(width: w, height: h)
        for y in 0..<h {
            let srcStart = ((y + y0) * width + x0) * 3
            let dstStart = y * w * 3
            out.data.replaceSubrange(dstStart..<(dstStart + w * 3), with: data[srcStart..<(srcStart + w * 3)])
        }
        return out
    }
}

/// A value guarded by a lock, for collecting results from parallel work.
public final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    public init(_ value: Value) { self.value = value }
    @discardableResult
    public func with<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
    public var current: Value { lock.lock(); defer { lock.unlock() }; return value }
}
