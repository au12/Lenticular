import CTurboJPEG
import Foundation

struct JPEGError: Error, CustomStringConvertible {
    var description: String
}

/// 8-bit pixels, interleaved (1 = gray, 3 = RGB), rows packed.
struct Pixels: Sendable {
    var width: Int
    var height: Int
    var channels: Int
    var data: [UInt8]

    init(width: Int, height: Int, channels: Int, data: [UInt8]) {
        self.width = width
        self.height = height
        self.channels = channels
        self.data = data
    }

    init(width: Int, height: Int, channels: Int) {
        self.init(width: width, height: height, channels: channels, data: [UInt8](repeating: 0, count: width * height * channels))
    }
}

/// libjpeg-turbo, through its TurboJPEG API.
enum JPEG {
    /// Decodes `jpeg`, using libjpeg-turbo's DCT scaling to stop at the smallest size whose long
    /// side is still at least `minSide` (0: full size).
    static func decode(_ jpeg: Data, minSide: Int = 0, gray: Bool = false) throws -> Pixels {
        guard let handle = tjInitDecompress() else { throw JPEGError(description: "libjpeg-turbo could not start") }
        defer { tjDestroy(handle) }
        return try jpeg.withUnsafeBytes { raw -> Pixels in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 4 else {
                throw JPEGError(description: "empty JPEG")
            }
            var w: Int32 = 0, h: Int32 = 0, sub: Int32 = 0, space: Int32 = 0
            guard tjDecompressHeader3(handle, base, UInt(raw.count), &w, &h, &sub, &space) == 0, w > 0, h > 0,
                  Int(w) * Int(h) <= 200_000_000 else {
                throw JPEGError(description: "not a readable JPEG (\(String(cString: tjGetErrorStr2(handle))))")
            }
            var outW = Int(w), outH = Int(h)
            if minSide > 0 {
                var n: Int32 = 0
                if let factors = tjGetScalingFactors(&n) {
                    for i in 0..<Int(n) {
                        let f = factors[i]
                        guard f.num > 0, f.denom > 0, f.num <= f.denom else { continue }
                        let sw = (Int(w) * Int(f.num) + Int(f.denom) - 1) / Int(f.denom)
                        let sh = (Int(h) * Int(f.num) + Int(f.denom) - 1) / Int(f.denom)
                        if max(sw, sh) >= minSide, sw * sh < outW * outH { outW = sw; outH = sh }
                    }
                }
            }
            let channels = gray ? 1 : 3
            var out = [UInt8](repeating: 0, count: outW * outH * channels)
            let format = gray ? Int32(TJPF_GRAY.rawValue) : Int32(TJPF_RGB.rawValue)
            let rc = out.withUnsafeMutableBufferPointer { ob in
                tjDecompress2(handle, base, UInt(raw.count), ob.baseAddress, Int32(outW), 0, Int32(outH), format, TJFLAG_FASTDCT)
            }
            // A warning (a truncated or slightly damaged preview) still leaves usable pixels.
            if rc != 0 && tjGetErrorCode(handle) != Int32(TJERR_WARNING.rawValue) {
                throw JPEGError(description: "JPEG decode failed (\(String(cString: tjGetErrorStr2(handle))))")
            }
            return Pixels(width: outW, height: outH, channels: channels, data: out)
        }
    }

    /// Encodes gray or RGB pixels. `chroma444` keeps full colour resolution (for 100% views).
    static func encode(_ p: Pixels, quality: Int = 88, chroma444: Bool = false) throws -> Data {
        guard p.width > 0, p.height > 0, p.data.count >= p.width * p.height * p.channels, p.channels == 1 || p.channels == 3 else {
            throw JPEGError(description: "nothing to encode")
        }
        guard let handle = tjInitCompress() else { throw JPEGError(description: "libjpeg-turbo could not start") }
        defer { tjDestroy(handle) }
        var buffer: UnsafeMutablePointer<UInt8>? = nil
        var size: UInt = 0
        let format = p.channels == 1 ? Int32(TJPF_GRAY.rawValue) : Int32(TJPF_RGB.rawValue)
        let sampling = p.channels == 1 ? Int32(TJSAMP_GRAY.rawValue) : Int32((chroma444 ? TJSAMP_444 : TJSAMP_420).rawValue)
        let rc = p.data.withUnsafeBufferPointer { src in
            tjCompress2(handle, src.baseAddress, Int32(p.width), 0, Int32(p.height), format, &buffer, &size, sampling,
                        Int32(max(1, min(100, quality))), 0)
        }
        defer { if let b = buffer { tjFree(b) } }
        guard rc == 0, let b = buffer, size > 0 else {
            throw JPEGError(description: "JPEG encode failed (\(String(cString: tjGetErrorStr2(handle))))")
        }
        return Data(bytes: b, count: Int(size))
    }
}

/// Small image operations for previews and tiles.
enum PixelOps {
    /// Applies an EXIF orientation (1...8) so the pixels display upright.
    static func upright(_ p: Pixels, orientation: Int) -> Pixels {
        guard (2...8).contains(orientation) else { return p }
        let w = p.width, h = p.height, c = p.channels
        let swap = orientation >= 5
        let W = swap ? h : w, H = swap ? w : h
        var out = Pixels(width: W, height: H, channels: c)
        p.data.withUnsafeBufferPointer { sb in
            out.data.withUnsafeMutableBufferPointer { db in
                let s = sb.baseAddress!, d = db.baseAddress!
                for yd in 0..<H {
                    for xd in 0..<W {
                        let x: Int, y: Int
                        switch orientation {
                        case 2: x = w - 1 - xd; y = yd
                        case 3: x = w - 1 - xd; y = h - 1 - yd
                        case 4: x = xd; y = h - 1 - yd
                        case 5: x = yd; y = xd
                        case 6: x = yd; y = h - 1 - xd
                        case 7: x = w - 1 - yd; y = h - 1 - xd
                        default: x = w - 1 - yd; y = xd          // 8
                        }
                        let si = (y * w + x) * c, di = (yd * W + xd) * c
                        for k in 0..<c { d[di + k] = s[si + k] }
                    }
                }
            }
        }
        return out
    }

    /// Area-average resize so the long side is at most `longSide` (never enlarges).
    static func fit(_ p: Pixels, longSide: Int) -> Pixels {
        let side = max(p.width, p.height)
        guard side > longSide, longSide > 0 else { return p }
        let s = Double(longSide) / Double(side)
        let W = max(1, Int((Double(p.width) * s).rounded())), H = max(1, Int((Double(p.height) * s).rounded()))
        return resize(p, width: W, height: H)
    }

    /// Area-average resize (for shrinking).
    static func resize(_ p: Pixels, width W: Int, height H: Int) -> Pixels {
        let w = p.width, h = p.height, c = p.channels
        var out = Pixels(width: W, height: H, channels: c)
        p.data.withUnsafeBufferPointer { sb in
            out.data.withUnsafeMutableBufferPointer { db in
                let s = sb.baseAddress!, d = db.baseAddress!
                var acc = [Int](repeating: 0, count: c)
                for yd in 0..<H {
                    let y0 = yd * h / H, y1 = max(y0 + 1, (yd + 1) * h / H)
                    for xd in 0..<W {
                        let x0 = xd * w / W, x1 = max(x0 + 1, (xd + 1) * w / W)
                        for k in 0..<c { acc[k] = 0 }
                        for y in y0..<y1 {
                            var i = (y * w + x0) * c
                            for _ in x0..<x1 {
                                for k in 0..<c { acc[k] += Int(s[i + k]) }
                                i += c
                            }
                        }
                        let n = (y1 - y0) * (x1 - x0)
                        let di = (yd * W + xd) * c
                        for k in 0..<c { d[di + k] = UInt8((acc[k] + n / 2) / n) }
                    }
                }
            }
        }
        return out
    }

    /// Half size, 2×2 box (odd edges keep their last row or column).
    static func half(_ p: Pixels) -> Pixels {
        let W = max(1, (p.width + 1) / 2), H = max(1, (p.height + 1) / 2)
        let w = p.width, h = p.height, c = p.channels
        var out = Pixels(width: W, height: H, channels: c)
        p.data.withUnsafeBufferPointer { sb in
            out.data.withUnsafeMutableBufferPointer { db in
                let s = sb.baseAddress!, d = db.baseAddress!
                DispatchQueue.concurrentPerform(iterations: H) { y in
                    let ya = min(2 * y, h - 1), yb = min(2 * y + 1, h - 1)
                    for x in 0..<W {
                        let xa = min(2 * x, w - 1), xb = min(2 * x + 1, w - 1)
                        for k in 0..<c {
                            let v = Int(s[(ya * w + xa) * c + k]) + Int(s[(ya * w + xb) * c + k])
                                + Int(s[(yb * w + xa) * c + k]) + Int(s[(yb * w + xb) * c + k])
                            d[(y * W + x) * c + k] = UInt8((v + 2) >> 2)
                        }
                    }
                }
            }
        }
        return out
    }

    /// A rectangle copied out (clamped to the image).
    static func crop(_ p: Pixels, x: Int, y: Int, width: Int, height: Int) -> Pixels {
        let x0 = max(0, min(p.width, x)), y0 = max(0, min(p.height, y))
        let w = max(0, min(width, p.width - x0)), h = max(0, min(height, p.height - y0))
        var out = Pixels(width: w, height: h, channels: p.channels)
        let c = p.channels
        p.data.withUnsafeBufferPointer { sb in
            out.data.withUnsafeMutableBufferPointer { db in
                for row in 0..<h {
                    let si = ((y0 + row) * p.width + x0) * c
                    (db.baseAddress! + row * w * c).update(from: sb.baseAddress! + si, count: w * c)
                }
            }
        }
        return out
    }

    /// Rec. 601 luma of an RGB image.
    static func gray(_ p: Pixels) -> Pixels {
        guard p.channels == 3 else { return p }
        var out = Pixels(width: p.width, height: p.height, channels: 1)
        for i in 0..<(p.width * p.height) {
            let r = Int(p.data[i * 3]), g = Int(p.data[i * 3 + 1]), b = Int(p.data[i * 3 + 2])
            out.data[i] = UInt8((r * 299 + g * 587 + b * 114 + 500) / 1000)
        }
        return out
    }
}
