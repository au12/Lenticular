import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import LenticularCore
import LenticularRaw

/// Everything that turns pixels into CGImages and Apple image files.
public enum Imaging {
    public static let displaySpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    /// 8-bit RGB triplets -> CGImage (RGBX).
    public static func cgImage(rgb: [UInt8], width: Int, height: Int, space: CGColorSpace = displaySpace) -> CGImage? {
        guard width > 0, height > 0, rgb.count >= width * height * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4] = rgb[i * 3]; rgba[i * 4 + 1] = rgb[i * 3 + 1]; rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Rotates RGB triplets so EXIF orientation 3, 6 or 8 becomes upright (mirrored variants are rare and left alone).
    public static func upright(_ rgb: [UInt8], width w: Int, height h: Int, orientation: Int) -> ([UInt8], Int, Int) {
        switch orientation {
        case 3:
            var o = [UInt8](repeating: 0, count: rgb.count)
            for y in 0..<h { for x in 0..<w {
                let s = (y * w + x) * 3, d = ((h - 1 - y) * w + (w - 1 - x)) * 3
                o[d] = rgb[s]; o[d + 1] = rgb[s + 1]; o[d + 2] = rgb[s + 2]
            } }
            return (o, w, h)
        case 6, 8:
            var o = [UInt8](repeating: 0, count: rgb.count)
            let W = h, H = w
            for y in 0..<h { for x in 0..<w {
                // 6: displayed (xd, yd) = (h - 1 - y, x);  8: (y, w - 1 - x)
                let xd = orientation == 6 ? h - 1 - y : y
                let yd = orientation == 6 ? x : w - 1 - x
                let s = (y * w + x) * 3, d = (yd * W + xd) * 3
                o[d] = rgb[s]; o[d + 1] = rgb[s + 1]; o[d + 2] = rgb[s + 2]
            } }
            return (o, W, H)
        default:
            return (rgb, w, h)
        }
    }

    /// Normalised upright display position -> normalised sensor position.
    public static func sensorPoint(_ u: Double, _ v: Double, orientation: Int) -> (Double, Double) {
        switch orientation {
        case 3: return (1 - u, 1 - v)
        case 6: return (v, 1 - u)
        case 8: return (1 - v, u)
        default: return (u, v)
        }
    }

    /// Normalised sensor position -> normalised upright display position.
    public static func displayPoint(_ su: Double, _ sv: Double, orientation: Int) -> (Double, Double) {
        switch orientation {
        case 3: return (1 - su, 1 - sv)
        case 6: return (1 - sv, su)
        case 8: return (sv, 1 - su)
        default: return (su, sv)
        }
    }

    /// Where the image has the most fine detail (normalised sensor coordinates): the loupe starts there.
    public static func mostDetailed(_ img: RGBImage) -> (Double, Double) {
        let small = img.fitted(longSide: 512)
        let w = small.width, h = small.height
        guard w > 16, h > 16 else { return (0.5, 0.5) }
        let cell = max(8, min(w, h) / 10)
        var best = (0.5, 0.5), bestE: Float = -1
        var y0 = cell / 2
        while y0 + cell < h - cell / 2 {
            var x0 = cell / 2
            while x0 + cell < w - cell / 2 {
                var e: Float = 0
                for y in y0..<(y0 + cell) {
                    let below: Int = min(h - 1, y + 1)
                    for x in x0..<(x0 + cell - 1) {
                        let i0: Int = (y * w + x) * 3 + 1
                        let i1: Int = i0 + 3
                        let i2: Int = (below * w + x) * 3 + 1
                        let a: Float = max(0, small.data[i0]).squareRoot()
                        let b: Float = max(0, small.data[i1]).squareRoot()
                        let c: Float = max(0, small.data[i2]).squareRoot()
                        let dx: Float = a - b
                        let dy: Float = a - c
                        e += dx * dx
                        e += dy * dy
                    }
                }
                if e > bestE {
                    bestE = e
                    let u: Double = (Double(x0) + Double(cell) / 2) / Double(w)
                    let v: Double = (Double(y0) + Double(cell) / 2) / Double(h)
                    best = (u, v)
                }
                x0 += cell / 2
            }
            y0 += cell / 2
        }
        return best
    }

    /// Tone-mapped Display P3 rendering of camera RGB, upright.
    public static func render(_ img: RGBImage, color: CameraColor, exposure: Float?, orientation: Int) -> CGImage? {
        let rgb = ToneMap.render8(img, color: color, space: .displayP3, exposure: exposure)
        let (o, w, h) = upright(rgb, width: img.width, height: img.height, orientation: orientation)
        return cgImage(rgb: o, width: w, height: h)
    }

    /// A trust heat map (warm where frames were rejected), sized like `width`×`height`.
    public static func trustOverlay(_ plane: Plane, frames: Int, orientation: Int) -> CGImage? {
        guard plane.width > 0, plane.height > 0 else { return nil }
        var rgb = [UInt8](repeating: 0, count: plane.width * plane.height * 3)
        for i in 0..<(plane.width * plane.height) {
            let t = max(0, min(1, plane.data[i] / Float(max(1, frames))))
            // 1 → teal, 0.5 → amber, 0 → red
            let r = t > 0.5 ? (1 - t) * 2 * 255 : 255
            let g = t > 0.5 ? 180 + (t - 0.5) * 2 * 30 : t * 2 * 180
            let b = t > 0.5 ? (t - 0.5) * 2 * 200 : 0
            rgb[i * 3] = UInt8(max(0, min(255, r))); rgb[i * 3 + 1] = UInt8(max(0, min(255, g))); rgb[i * 3 + 2] = UInt8(max(0, min(255, b)))
        }
        let (o, w, h) = upright(rgb, width: plane.width, height: plane.height, orientation: orientation)
        return cgImage(rgb: o, width: w, height: h)
    }

    // MARK: thumbnails

    /// The camera's embedded preview, scaled to `maxPixel` and turned upright.
    public static func thumbnail(for url: URL, orientation: Int, maxPixel: Int = 480) -> CGImage? {
        guard let jpeg = RawDecoder.previewJPEG(url), let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let embedded = props?[kCGImagePropertyOrientation] as? Int ?? 1
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        if embedded != 1 || orientation == 1 { return thumb }
        return rotate(thumb, orientation: orientation)
    }

    /// The scene fingerprint used to group files into bursts: the embedded preview, tiny and gray,
    /// in sensor orientation (frames with another orientation are a new burst anyway).
    public static func signature(for url: URL) -> SceneSignature? {
        guard let jpeg = RawDecoder.previewJPEG(url), let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 160,
                                     kCGImageSourceCreateThumbnailWithTransform: false]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let w = thumb.width, h = thumb.height
        guard w >= SceneSignature.width, h >= SceneSignature.height,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(thumb, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let bpr = ctx.bytesPerRow
        let buf = UnsafeBufferPointer(start: data.bindMemory(to: UInt8.self, capacity: bpr * h), count: bpr * h)
        return SceneSignature(gray: buf, width: w, height: h, bytesPerRow: bpr)
    }

    static func rotate(_ image: CGImage, orientation: Int) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: displaySpace,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return image }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { rgb[i * 3] = px[i * 4]; rgb[i * 3 + 1] = px[i * 4 + 1]; rgb[i * 3 + 2] = px[i * 4 + 2] }
        let (o, W, H) = upright(rgb, width: w, height: h, orientation: orientation)
        return cgImage(rgb: o, width: W, height: H)
    }

    // MARK: JPEG / HEIF

    public static func write(_ img: RGBImage, format: ExportFormat, context: ExportContext, to url: URL, quality: Double = 0.92) throws {
        let type: UTType = format == .heic ? .heic : .jpeg
        let exposure = ToneMap.autoExposure(img, wb: context.color.whiteBalance)
        let cg: CGImage?
        if format == .heic {
            cg = render16(img, color: context.color, exposure: exposure)
        } else {
            let rgb = ToneMap.render8(img, color: context.color, space: .displayP3, exposure: exposure)
            cg = cgImage(rgb: rgb, width: img.width, height: img.height)
        }
        guard let image = cg, let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let i = context.referenceInfo
        var exif: [CFString: Any] = [:]
        if let t = i.exposureTime { exif[kCGImagePropertyExifExposureTime] = t }
        if let f = i.fNumber { exif[kCGImagePropertyExifFNumber] = f }
        if let iso = i.iso { exif[kCGImagePropertyExifISOSpeedRatings] = [Int(iso)] }
        if let fl = i.focalLength { exif[kCGImagePropertyExifFocalLength] = fl }
        if !i.lens.isEmpty { exif[kCGImagePropertyExifLensModel] = i.lens }
        if let d = i.captureTime {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            exif[kCGImagePropertyExifDateTimeOriginal] = f.string(from: d)
        }
        let tiff: [CFString: Any] = [kCGImagePropertyTIFFMake: i.make, kCGImagePropertyTIFFModel: i.model,
                                     kCGImagePropertyTIFFSoftware: context.software]
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                      kCGImagePropertyOrientation: max(1, min(8, i.orientation)),
                                      kCGImagePropertyExifDictionary: exif,
                                      kCGImagePropertyTIFFDictionary: tiff]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
    }

    /// 16 bits per channel Display P3 (HEIF stores 10 of them).
    static func render16(_ img: RGBImage, color: CameraColor, exposure: Float) -> CGImage? {
        let M = color.cameraToRGB(.displayP3)
        let wb = color.whiteBalance
        let n = img.width * img.height
        var px = [UInt16](repeating: 65535, count: n * 4)
        img.data.withUnsafeBufferPointer { s in
            px.withUnsafeMutableBufferPointer { d in
                let src = s.baseAddress!, dst = d.baseAddress!
                Parallel.bands(n, minBand: 4096) { range in
                    for i in range {
                        let (r, g, b) = M.apply(src[i * 3] * wb[0] * exposure, src[i * 3 + 1] * wb[1] * exposure, src[i * 3 + 2] * wb[2] * exposure)
                        dst[i * 4] = UInt16(ToneMap.sRGBEncode(ToneMap.curve(r)) * 65535)
                        dst[i * 4 + 1] = UInt16(ToneMap.sRGBEncode(ToneMap.curve(g)) * 65535)
                        dst[i * 4 + 2] = UInt16(ToneMap.sRGBEncode(ToneMap.curve(b)) * 65535)
                    }
                }
            }
        }
        let data = px.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(width: img.width, height: img.height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: img.width * 8,
                       space: displaySpace, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
